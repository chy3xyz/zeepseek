//! Deterministic multi-agent workflow engine (SwarmFlow-style).
//!
//! - Fail-fast strict plan validation before any model call.
//! - Deterministic structural `node_key` + input/model signature journal replay cache.
//! - Bounded parallel fan-out with failure isolation inside parallel steps.
//! - Two-level token budgets (session first, then workflow) and global stop flag.
//!
//! Token accounting:
//! - `RunSummary.input_tokens` / `output_tokens` report NEWLY spent tokens by worker
//!   calls executed during this run (excluding cache hits).
//! - Budget ledgers are charged for cache hits too (replay matches replayed spend),
//!   and finished worker calls are always charged even if budget becomes exhausted.

const std = @import("std");
const journal = @import("journal.zig");

pub const ProgressKind = enum { step_start, step_done, task_start, task_done, task_failed, skipped };
pub const ProgressFn = *const fn (ctx: ?*anyopaque, kind: ProgressKind, phase: []const u8, label: []const u8, detail: []const u8) void;

pub const TaskSpec = struct {
    id: []const u8,
    prompt: []const u8,
    model: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    phase: []const u8,
};

pub const TaskOutcome = struct {
    success: bool,
    output: []u8,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,

    pub fn deinit(self: *TaskOutcome, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        self.* = undefined;
    }
};

pub const WorkerFn = *const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome;

pub const Deps = struct {
    worker_fn: WorkerFn,
    worker_ctx: ?*anyopaque = null,
};

pub const RunOptions = struct {
    state_dir: []const u8,
    run_id: ?[]const u8 = null,
    budget_tokens: ?u64 = null,
    session_ledger: ?*journal.BudgetLedger = null,
    stop_flag: ?*std.atomic.Value(bool) = null,
    default_model: []const u8 = "deepseek-chat",
    on_progress: ?ProgressFn = null,
    progress_ctx: ?*anyopaque = null,
};

pub const RunSummary = struct {
    run_id: []u8, // owned by alloc
    success: bool,
    final_output: []u8, // owned by alloc: last completed step's deliverable only, or "" on failure
    error_msg: ?[]u8, // owned by alloc when non-null
    steps_completed: usize = 0,
    steps_total: usize = 0,
    cache_hits: usize = 0,
    input_tokens: u64 = 0, // newly spent input tokens this run (excludes cache hits)
    output_tokens: u64 = 0, // newly spent output tokens this run (excludes cache hits)

    pub fn deinit(self: *RunSummary, alloc: std.mem.Allocator) void {
        alloc.free(self.run_id);
        alloc.free(self.final_output);
        if (self.error_msg) |e| alloc.free(e);
        self.* = undefined;
    }
};

pub const _MAX_FANOUT: usize = 32;
const _MAX_CONCURRENCY: usize = 16;
const DEFAULT_CONCURRENCY: usize = 4;

const PLAN_FORMAT_HINT =
    \\Expected plan JSON:
    \\{"name":"...","budget_tokens":200000,"max_concurrency":4,"steps":[
    \\  {"kind":"parallel","title":"scan","compact":true,"tasks":[{"id":"a","prompt":"..."}]},
    \\  {"kind":"agent","id":"sum","title":"summarize","prompt":"Summarize:\n{{results}}"}
    \\]}
    \\Notes: step kinds are "agent" or "parallel"; tasks per parallel step: 1..32; max_concurrency: 1..16.
;

const StepKind = enum { agent, parallel };

const TaskDef = struct {
    id: []const u8,
    prompt: []const u8,
    model: ?[]const u8 = null,
    profile: ?[]const u8 = null,
};

const StepDef = struct {
    kind: StepKind,
    id: []const u8,
    title: []const u8,
    model: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    compact: bool = true,
    tasks: []TaskDef,
};

const ParsedPlan = struct {
    parsed: std.json.Parsed(std.json.Value),
    steps: []StepDef,
    budget_tokens: ?u64 = null,
    max_concurrency: usize = DEFAULT_CONCURRENCY,
    model: ?[]const u8 = null,
};

const AbortMsg = "Workflow aborted by user (partial results kept in journal for resume)";

fn emit(opts: RunOptions, kind: ProgressKind, phase: []const u8, label: []const u8, detail: []const u8) void {
    if (opts.on_progress) |f| f(opts.progress_ctx, kind, phase, label, detail);
}

fn isStopped(flag: ?*std.atomic.Value(bool)) bool {
    if (flag) |f| return f.load(.acquire);
    return false;
}

fn validRunId(id: []const u8) bool {
    if (id.len < 1 or id.len > 64) return false;
    for (id) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

fn planError(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !RunSummary {
    var buf: [1024]u8 = undefined;
    const detail = std.fmt.bufPrint(&buf, fmt, args) catch "plan validation failed";
    const msg = try std.fmt.allocPrint(alloc, "Plan invalid: {s}\n{s}", .{ detail, PLAN_FORMAT_HINT });
    errdefer alloc.free(msg);
    const rid = try alloc.dupe(u8, "");
    errdefer alloc.free(rid);
    const fout = try alloc.dupe(u8, "");
    return .{
        .run_id = rid,
        .success = false,
        .final_output = fout,
        .error_msg = msg,
    };
}

fn runFail(
    alloc: std.mem.Allocator,
    run_id: []const u8,
    steps_completed: usize,
    steps_total: usize,
    cache_hits: usize,
    in_tok: u64,
    out_tok: u64,
    msg: []const u8,
) !RunSummary {
    const msg_copy = try alloc.dupe(u8, msg);
    errdefer alloc.free(msg_copy);
    const rid = try alloc.dupe(u8, run_id);
    errdefer alloc.free(rid);
    const fout = try alloc.dupe(u8, "");
    return .{
        .run_id = rid,
        .success = false,
        .final_output = fout,
        .error_msg = msg_copy,
        .steps_completed = steps_completed,
        .steps_total = steps_total,
        .cache_hits = cache_hits,
        .input_tokens = in_tok,
        .output_tokens = out_tok,
    };
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

fn fieldTypeErr(v: std.json.Value) bool {
    return v != .null and v != .string;
}

fn parsePlan(alloc: std.mem.Allocator, plan_json: []const u8, out_err: *?RunSummary) !?ParsedPlan {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, plan_json, .{}) catch |err| {
        out_err.* = try planError(alloc, "invalid JSON ({s})", .{@errorName(err)});
        return null;
    };
    var keep_parsed = false;
    defer if (!keep_parsed) parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => {
            out_err.* = try planError(alloc, "root must be a JSON object", .{});
            return null;
        },
    };

    if (root.get("name")) |nv| {
        if (fieldTypeErr(nv)) {
            out_err.* = try planError(alloc, "'name' must be a string", .{});
            return null;
        }
    }

    var plan_model: ?[]const u8 = null;
    if (root.get("model")) |mv| {
        if (mv == .string) {
            if (mv.string.len == 0) {
                out_err.* = try planError(alloc, "'model' must be non-empty when provided", .{});
                return null;
            }
            plan_model = mv.string;
        } else if (mv != .null) {
            out_err.* = try planError(alloc, "'model' must be a string", .{});
            return null;
        }
    }

    var plan_budget: ?u64 = null;
    if (root.get("budget_tokens")) |bv| {
        if (bv == .integer and bv.integer >= 0) {
            plan_budget = @intCast(bv.integer);
        } else if (bv != .null) {
            out_err.* = try planError(alloc, "'budget_tokens' must be a non-negative integer", .{});
            return null;
        }
    }

    var max_conc: usize = DEFAULT_CONCURRENCY;
    if (root.get("max_concurrency")) |cv| {
        if (cv != .null) {
            if (cv == .integer) {
                if (cv.integer < 1 or cv.integer > _MAX_CONCURRENCY) {
                    out_err.* = try planError(alloc, "'max_concurrency' must be an integer in 1..16 (got {d})", .{cv.integer});
                    return null;
                }
            } else {
                out_err.* = try planError(alloc, "'max_concurrency' must be an integer in 1..16 (got {s})", .{planValueDesc(cv)});
                return null;
            }
            max_conc = @intCast(cv.integer);
        }
    }

    const steps_v = root.get("steps") orelse {
        out_err.* = try planError(alloc, "missing required 'steps' array", .{});
        return null;
    };
    if (steps_v != .array or steps_v.array.items.len == 0) {
        out_err.* = try planError(alloc, "'steps' must be a non-empty array", .{});
        return null;
    }

    const steps_items = steps_v.array.items;
    const steps = try alloc.alloc(StepDef, steps_items.len);
    var initialized: usize = 0;
    var plan_ok = false;
    defer if (!plan_ok) {
        for (steps[0..initialized]) |st| alloc.free(st.tasks);
        alloc.free(steps);
    };

    for (steps_items, 0..) |sv, si| {
        if (sv != .object) {
            out_err.* = try planError(alloc, "step {d}: step must be a JSON object", .{si});
            return null;
        }
        const sobj = sv.object;
        const kind_v = sobj.get("kind") orelse {
            out_err.* = try planError(alloc, "step {d}: missing required 'kind' (\"agent\" or \"parallel\")", .{si});
            return null;
        };
        if (kind_v != .string) {
            out_err.* = try planError(alloc, "step {d}: 'kind' must be a string (\"agent\" or \"parallel\")", .{si});
            return null;
        }
        const kind: StepKind = if (std.mem.eql(u8, kind_v.string, "agent"))
            .agent
        else if (std.mem.eql(u8, kind_v.string, "parallel"))
            .parallel
        else {
            out_err.* = try planError(alloc, "step {d}: unknown kind '{s}' (expected \"agent\" or \"parallel\")", .{ si, kind_v.string });
            return null;
        };

        if (sobj.get("model")) |mv| {
            if (fieldTypeErr(mv)) {
                out_err.* = try planError(alloc, "step {d}: 'model' must be a string", .{si});
                return null;
            }
        }
        const step_model = optString(sobj, "model");
        if (step_model != null and step_model.?.len == 0) {
            out_err.* = try planError(alloc, "step {d}: 'model' must be non-empty when provided", .{si});
            return null;
        }

        switch (kind) {
            .agent => {
                const id = optString(sobj, "id") orelse {
                    out_err.* = try planError(alloc, "step {d} (agent): 'id' is required and must be a non-empty string", .{si});
                    return null;
                };
                if (id.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (agent): 'id' must be non-empty", .{si});
                    return null;
                }
                const prompt = optString(sobj, "prompt") orelse {
                    out_err.* = try planError(alloc, "step {d} (agent '{s}'): 'prompt' is required and must be a non-empty string", .{ si, id });
                    return null;
                };
                if (prompt.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (agent '{s}'): 'prompt' must be non-empty", .{ si, id });
                    return null;
                }
                var title: []const u8 = id;
                if (sobj.get("title")) |tv| {
                    if (tv == .string) {
                        if (tv.string.len == 0) {
                            out_err.* = try planError(alloc, "step {d} (agent '{s}'): 'title' must be non-empty when provided", .{ si, id });
                            return null;
                        }
                        title = tv.string;
                    } else if (tv != .null) {
                        out_err.* = try planError(alloc, "step {d} (agent '{s}'): 'title' must be a string", .{ si, id });
                        return null;
                    }
                }
                const profile = optString(sobj, "profile");
                const tasks = try alloc.alloc(TaskDef, 1);
                tasks[0] = .{ .id = id, .prompt = prompt, .model = step_model, .profile = profile };
                steps[si] = .{ .kind = .agent, .id = id, .title = title, .model = step_model, .profile = profile, .tasks = tasks };
                initialized += 1;
            },
            .parallel => {
                const title = optString(sobj, "title") orelse {
                    out_err.* = try planError(alloc, "step {d} (parallel): 'title' is required and must be a non-empty string", .{si});
                    return null;
                };
                if (title.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (parallel): 'title' must be non-empty", .{si});
                    return null;
                }
                var compact = true;
                if (sobj.get("compact")) |cv| {
                    if (cv == .bool) {
                        compact = cv.bool;
                    } else if (cv != .null) {
                        out_err.* = try planError(alloc, "step {d} (parallel '{s}'): 'compact' must be a boolean", .{ si, title });
                        return null;
                    }
                }
                const tasks_v = sobj.get("tasks") orelse {
                    out_err.* = try planError(alloc, "step {d} (parallel '{s}'): missing required 'tasks' array (1..32 items)", .{ si, title });
                    return null;
                };
                if (tasks_v != .array) {
                    out_err.* = try planError(alloc, "step {d} (parallel '{s}'): 'tasks' must be an array", .{ si, title });
                    return null;
                }
                const t_items = tasks_v.array.items;
                if (t_items.len == 0 or t_items.len > _MAX_FANOUT) {
                    out_err.* = try planError(alloc, "step {d} (parallel '{s}'): 'tasks' count must be in 1..32 (got {d})", .{ si, title, t_items.len });
                    return null;
                }
                const tasks = try alloc.alloc(TaskDef, t_items.len);
                steps[si] = .{ .kind = .parallel, .id = title, .title = title, .model = step_model, .profile = null, .compact = compact, .tasks = tasks };
                initialized += 1;
                for (t_items, 0..) |tv, ti| {
                    if (tv != .object) {
                        out_err.* = try planError(alloc, "step {d} task {d}: task must be a JSON object", .{ si, ti });
                        return null;
                    }
                    const tobj = tv.object;
                    const tid = optString(tobj, "id") orelse {
                        out_err.* = try planError(alloc, "step {d} (parallel '{s}') task {d}: 'id' is required and must be a non-empty string", .{ si, title, ti });
                        return null;
                    };
                    if (tid.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (parallel '{s}') task {d}: 'id' must be non-empty", .{ si, title, ti });
                        return null;
                    }
                    const tprompt = optString(tobj, "prompt") orelse {
                        out_err.* = try planError(alloc, "step {d} (parallel '{s}') task '{s}': 'prompt' is required and must be a non-empty string", .{ si, title, tid });
                        return null;
                    };
                    if (tprompt.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (parallel '{s}') task '{s}': 'prompt' must be non-empty", .{ si, title, tid });
                        return null;
                    }
                    if (tobj.get("model")) |mv| {
                        if (fieldTypeErr(mv)) {
                            out_err.* = try planError(alloc, "step {d} task '{s}': 'model' must be a string", .{ si, tid });
                            return null;
                        }
                    }
                    const tmodel = optString(tobj, "model") orelse step_model;
                    if (tobj.get("model")) |mv| {
                        if (mv == .string and mv.string.len == 0) {
                            out_err.* = try planError(alloc, "step {d} task '{s}': 'model' must be non-empty", .{ si, tid });
                            return null;
                        }
                    }
                    for (tasks[0..ti], 0..) |prev_t, prev_idx| {
                        if (std.mem.eql(u8, prev_t.id, tid)) {
                            out_err.* = try planError(alloc, "step {d} (parallel '{s}'): duplicate task id '{s}' (task indices {d} and {d}); task ids must be unique within a parallel step", .{ si, title, tid, prev_idx, ti });
                            return null;
                        }
                    }
                    tasks[ti] = .{ .id = tid, .prompt = tprompt, .model = tmodel, .profile = optString(tobj, "profile") };
                }
            },
        }
    }

    plan_ok = true;
    keep_parsed = true;
    return ParsedPlan{
        .parsed = parsed,
        .steps = steps,
        .budget_tokens = plan_budget,
        .max_concurrency = max_conc,
        .model = plan_model,
    };
}

fn planValueDesc(v: std.json.Value) []const u8 {
    return switch (v) {
        .integer => "non-integer or out-of-range number",
        .float => "float",
        .string => "string",
        .bool => "boolean",
        else => "non-integer value",
    };
}

/// Replace all non-overlapping occurrences of `needle` in `input` with `replacement`.
/// Does not recursively re-expand `needle` inside `replacement`.
fn replaceAll(alloc: std.mem.Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    if (needle.len == 0) return alloc.dupe(u8, input);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, input, pos, needle)) |idx| {
        try out.appendSlice(alloc, input[pos..idx]);
        try out.appendSlice(alloc, replacement);
        pos = idx + needle.len;
    }
    try out.appendSlice(alloc, input[pos..]);
    return out.toOwnedSlice(alloc);
}

/// Substitute `{{results}}` and `{{prev}}` in one pass so replacement text is not re-scanned.
fn substitutePrompt(alloc: std.mem.Allocator, input: []const u8, prev: []const u8) ![]u8 {
    const n1 = "{{results}}";
    const n2 = "{{prev}}";
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (pos < input.len) {
        const idx_results = std.mem.indexOfPos(u8, input, pos, n1);
        const idx_prev = std.mem.indexOfPos(u8, input, pos, n2);
        const next_idx: ?usize = if (idx_results) |a| (if (idx_prev) |b| @min(a, b) else a) else idx_prev;
        const idx = next_idx orelse break;
        try out.appendSlice(alloc, input[pos..idx]);
        try out.appendSlice(alloc, prev);
        pos = if (std.mem.eql(u8, input[idx..][0..@min(n1.len, input.len - idx)], n1)) idx + n1.len else idx + n2.len;
    }
    try out.appendSlice(alloc, input[pos..]);
    return out.toOwnedSlice(alloc);
}

const WorkerShared = struct {
    alloc: std.mem.Allocator,
    deps: Deps,
    guard: *journal.BudgetGuard,
    stop_flag: ?*std.atomic.Value(bool),
    specs: []const TaskSpec,
    from_cache: []const bool,
    results: []?TaskOutcome,
    next_idx: std.atomic.Value(usize),
};

fn workerLoop(w: *WorkerShared) void {
    while (true) {
        const i = w.next_idx.fetchAdd(1, .monotonic);
        if (i >= w.specs.len) break;
        if (isStopped(w.stop_flag)) break;
        if (w.guard.check() != null) break;
        if (w.from_cache[i]) continue;

        const outcome_opt: ?TaskOutcome = blk: {
            const res = w.deps.worker_fn(w.deps.worker_ctx, w.alloc, w.specs[i]) catch |err| {
                const msg = std.fmt.allocPrint(w.alloc, "worker error: {s}", .{@errorName(err)}) catch break :blk null;
                break :blk TaskOutcome{ .success = false, .output = msg };
            };
            break :blk res;
        };

        if (outcome_opt) |out| {
            const tok = out.input_tokens + out.output_tokens;
            if (w.guard.session) |s| s.addTokens(tok);
            if (w.guard.workflow) |wf| wf.addTokens(tok);
            w.results[i] = out;
        }
    }
}

fn addPhaseOnly(guard: *journal.BudgetGuard, phase: []const u8, tokens: u64) void {
    if (guard.session) |s| s.addPhaseTokens(phase, tokens);
    if (guard.workflow) |w| w.addPhaseTokens(phase, tokens);
}

const StepRunResult = union(enum) {
    ok: []u8,
    failed: []u8,
};

fn gateErrorMessage(alloc: std.mem.Allocator, guard: *journal.BudgetGuard) ![]u8 {
    if (guard.check()) |ex| {
        return try guard.formatExhaustion(ex);
    }
    return try alloc.dupe(u8, "step stopped");
}

fn runStep(
    alloc: std.mem.Allocator,
    j: *journal.Journal,
    guard: *journal.BudgetGuard,
    opts: RunOptions,
    deps: Deps,
    plan_model: ?[]const u8,
    max_concurrency: usize,
    si: usize,
    step: StepDef,
    prev_agg: []const u8,
    summary_in: *u64,
    summary_out: *u64,
) !StepRunResult {
    const n = step.tasks.len;
    const phase = step.title;

    if (isStopped(opts.stop_flag)) {
        emit(opts, .skipped, phase, step.id, "aborted");
        return .{ .failed = try alloc.dupe(u8, AbortMsg) };
    }
    if (guard.check()) |ex| {
        const msg = try guard.formatExhaustion(ex);
        emit(opts, .skipped, phase, step.id, "budget exhausted");
        return .{ .failed = msg };
    }

    const node_keys = try alloc.alloc([]u8, n);
    defer {
        for (node_keys) |k| alloc.free(k);
        alloc.free(node_keys);
    }
    const prompts = try alloc.alloc([]u8, n);
    defer {
        for (prompts) |p| alloc.free(p);
        alloc.free(prompts);
    }
    const specs = try alloc.alloc(TaskSpec, n);
    defer alloc.free(specs);
    const sigs = try alloc.alloc(u64, n);
    defer alloc.free(sigs);
    const results = try alloc.alloc(?TaskOutcome, n);
    defer {
        for (results) |*r| if (r.*) |*out| out.deinit(alloc);
        alloc.free(results);
    }
    const from_cache = try alloc.alloc(bool, n);
    defer alloc.free(from_cache);

    for (0..n) |i| {
        results[i] = null;
        from_cache[i] = false;
    }

    for (step.tasks, 0..) |td, i| {
        node_keys[i] = if (step.kind == .agent)
            try std.fmt.allocPrint(alloc, "s{d}:{s}", .{ si, td.id })
        else
            try std.fmt.allocPrint(alloc, "s{d}:p{d}:{s}", .{ si, i, td.id });
        prompts[i] = try substitutePrompt(alloc, td.prompt, prev_agg);
        const model_str = td.model orelse step.model orelse plan_model orelse opts.default_model;
        specs[i] = .{
            .id = td.id,
            .prompt = prompts[i],
            .model = model_str,
            .profile = td.profile,
            .phase = phase,
        };
        sigs[i] = journal.signature(prompts[i], model_str);
    }

    emit(opts, .step_start, phase, step.id, switch (step.kind) {
        .agent => "agent",
        .parallel => "parallel",
    });

    // Journal lookups happen strictly on main thread before spawning workers.
    for (0..n) |i| {
        if (j.lookup(node_keys[i], sigs[i])) |c| {
            results[i] = TaskOutcome{
                .success = true,
                .output = c.output,
                .input_tokens = c.input_tokens,
                .output_tokens = c.output_tokens,
            };
            from_cache[i] = true;
            guard.record(phase, c.input_tokens, c.output_tokens);
        }
    }

    var n_uncached: usize = 0;
    for (0..n) |i| {
        if (from_cache[i]) {
            emit(opts, .task_done, phase, step.tasks[i].id, "cache hit");
        } else {
            n_uncached += 1;
            emit(opts, .task_start, phase, step.tasks[i].id, specs[i].model orelse opts.default_model);
        }
    }

    if (n_uncached > 0) {
        const worker_count = @min(n_uncached, max_concurrency);
        var shared = WorkerShared{
            .alloc = alloc,
            .deps = deps,
            .guard = guard,
            .stop_flag = opts.stop_flag,
            .specs = specs,
            .from_cache = from_cache,
            .results = results,
            .next_idx = std.atomic.Value(usize).init(0),
        };

        if (worker_count == 1) {
            workerLoop(&shared);
        } else {
            var threads: [_MAX_CONCURRENCY]std.Thread = undefined;
            var spawned: usize = 0;
            var spawn_err: ?anyerror = null;
            while (spawned < worker_count) {
                const t = std.Thread.spawn(.{}, workerLoop, .{&shared}) catch |err| {
                    spawn_err = err;
                    break;
                };
                threads[spawned] = t;
                spawned += 1;
            }
            for (threads[0..spawned]) |t| t.join();
            if (spawn_err) |err| return err;
        }

        // All threads joined. Phase breakdown on main thread only (workers already
        // atomically charged spent_tokens via addTokens).
        const stopped_now = isStopped(opts.stop_flag);
        var uncached_missing: usize = 0;
        for (0..n) |i| {
            if (from_cache[i]) continue;
            if (results[i]) |*out| {
                const tok = out.input_tokens + out.output_tokens;
                addPhaseOnly(guard, phase, tok);
                summary_in.* += out.input_tokens;
                summary_out.* += out.output_tokens;

                if (out.success and !stopped_now) {
                    try j.recordSuccess(node_keys[i], sigs[i], phase, out.output, out.input_tokens, out.output_tokens);
                }

                var dbuf: [64]u8 = undefined;
                if (out.success) {
                    const detail = std.fmt.bufPrint(&dbuf, "{d} tok", .{tok}) catch "done";
                    emit(opts, .task_done, phase, specs[i].id, detail);
                } else {
                    const detail = std.fmt.bufPrint(&dbuf, "failed ({d} tok)", .{tok}) catch "failed";
                    emit(opts, .task_failed, phase, specs[i].id, detail);
                }
            } else {
                uncached_missing += 1;
                emit(opts, .skipped, phase, specs[i].id, if (stopped_now) "aborted" else "not run");
            }
        }
        if (isStopped(opts.stop_flag) or (uncached_missing > 0 and guard.check() != null)) {
            if (isStopped(opts.stop_flag)) {
                return .{ .failed = try alloc.dupe(u8, AbortMsg) };
            }
            return .{ .failed = try gateErrorMessage(alloc, guard) };
        }
    }
    // Aggregate output deterministically in task order.
    var agg = std.ArrayList(u8).empty;
    errdefer agg.deinit(alloc);

    if (step.kind == .agent) {
        if (results[0]) |out| {
            if (out.success) {
                try agg.appendSlice(alloc, out.output);
            } else {
                const snippet = if (out.output.len > 0) out.output[0..@min(out.output.len, 120)] else "unsuccessful result";
                return .{ .failed = try std.fmt.allocPrint(alloc, "Step {d} (agent '{s}', phase '{s}') failed: {s}", .{ si, step.id, phase, snippet }) };
            }
        } else {
            if (guard.check() != null) {
                return .{ .failed = try gateErrorMessage(alloc, guard) };
            }
            if (isStopped(opts.stop_flag)) {
                return .{ .failed = try alloc.dupe(u8, AbortMsg) };
            }
            const msg = try std.fmt.allocPrint(alloc, "Step {d} (agent '{s}') did not execute", .{ si, step.id });
            return .{ .failed = msg };
        }
    } else {
        var success_count: usize = 0;
        for (0..n) |i| {
            if (results[i]) |out| {
                if (out.success) {
                    if (success_count > 0) try agg.appendSlice(alloc, "\n\n");
                    try agg.print(alloc, "### {s}\n{s}", .{ step.tasks[i].id, out.output });
                    success_count += 1;
                } else if (!step.compact) {
                    if (agg.items.len > 0) try agg.appendSlice(alloc, "\n\n");
                    try agg.print(alloc, "[failed: {s}]", .{step.tasks[i].id});
                }
            } else if (!step.compact) {
                if (agg.items.len > 0) try agg.appendSlice(alloc, "\n\n");
                try agg.print(alloc, "[failed: {s}]", .{step.tasks[i].id});
            }
        }

        if (success_count == 0) {
            agg.deinit(alloc);
            if (guard.check() != null) {
                return .{ .failed = try gateErrorMessage(alloc, guard) };
            }
            if (isStopped(opts.stop_flag)) {
                return .{ .failed = try alloc.dupe(u8, AbortMsg) };
            }
            var msg = std.ArrayList(u8).empty;
            errdefer msg.deinit(alloc);
            try msg.print(alloc, "All tasks failed in parallel step {d} ('{s}'):", .{ si, step.title });
            for (step.tasks) |td| try msg.print(alloc, " {s}", .{td.id});
            return .{ .failed = try msg.toOwnedSlice(alloc) };
        }
    }

    return .{ .ok = try agg.toOwnedSlice(alloc) };
}

/// Execute a validated workflow plan.
///
/// `summary.input_tokens` / `summary.output_tokens` count only NEW tokens spent by
/// worker calls in this run; cache hits add their recorded tokens to budget ledgers
/// (SwarmFlow replay-spend semantics) but not to those summary counters.
pub fn runWorkflow(alloc: std.mem.Allocator, io: std.Io, plan_json: []const u8, opts: RunOptions, deps: Deps) !RunSummary {
    var parse_err: ?RunSummary = null;
    const plan_opt = try parsePlan(alloc, plan_json, &parse_err);
    if (parse_err) |pe| return pe;
    const plan = plan_opt.?;

    defer plan.parsed.deinit();
    defer alloc.free(plan.steps);
    defer for (plan.steps) |s| alloc.free(s.tasks);

    const run_id_str: []u8 = if (opts.run_id) |rid| blk: {
        if (!validRunId(rid)) {
            return planError(alloc, "'run_id' must be 1..64 chars of [a-zA-Z0-9_-] (got '{s}'); path separators and dots are forbidden", .{rid});
        }
        break :blk try alloc.dupe(u8, rid);
    } else blk: {
        const ns = std.Io.Clock.real.now(io).nanoseconds;
        const u_ns: u64 = @intCast(if (ns > 0) ns else 1);
        break :blk try std.fmt.allocPrint(alloc, "run-{x}", .{u_ns});
    };
    defer alloc.free(run_id_str);

    const budget_limit = opts.budget_tokens orelse plan.budget_tokens;
    var wf_ledger = journal.BudgetLedger.init(io, alloc, budget_limit);
    defer wf_ledger.deinit();
    var guard = journal.BudgetGuard.init(io, alloc);
    guard.session = opts.session_ledger;
    guard.workflow = &wf_ledger;

    const run_dir = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ opts.state_dir, run_id_str });
    defer alloc.free(run_dir);
    var j = try journal.Journal.open(io, alloc, run_dir);
    defer j.deinit();

    const steps_total = plan.steps.len;
    var steps_completed: usize = 0;
    var total_in: u64 = 0;
    var total_out: u64 = 0;

    var prev_agg: []u8 = try alloc.dupe(u8, "");
    defer alloc.free(prev_agg);

    for (plan.steps, 0..) |step, si| {
        const res = try runStep(alloc, &j, &guard, opts, deps, plan.model, plan.max_concurrency, si, step, prev_agg, &total_in, &total_out);
        switch (res) {
            .ok => |agg| {
                alloc.free(prev_agg);
                prev_agg = agg;
                steps_completed += 1;
                emit(opts, .step_done, step.title, step.id, "done");
            },
            .failed => |msg| {
                defer alloc.free(msg);
                return runFail(alloc, run_id_str, steps_completed, steps_total, j.cache_hits, total_in, total_out, msg);
            },
        }
    }

    const final_copy = try alloc.dupe(u8, prev_agg);
    errdefer alloc.free(final_copy);
    const rid_copy = try alloc.dupe(u8, run_id_str);
    return .{
        .run_id = rid_copy,
        .success = true,
        .final_output = final_copy,
        .error_msg = null,
        .steps_completed = steps_completed,
        .steps_total = steps_total,
        .cache_hits = j.cache_hits,
        .input_tokens = total_in,
        .output_tokens = total_out,
    };
}

// ═══════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════

test {
    std.testing.refAllDecls(@This());
}

const Mock = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    calls: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    called_ids: std.ArrayList([]u8) = .empty,
    prompts: std.ArrayList([]u8) = .empty,
    models: std.ArrayList(?[]const u8) = .empty,
    fail_ids: []const []const u8 = &.{},
    soft_fail_ids: []const []const u8 = &.{},
    sleep_ms: u64 = 0,
    in_tok: u64 = 60,
    out_tok: u64 = 40,

    fn deinit(self: *Mock) void {
        for (self.called_ids.items) |id_copy| self.alloc.free(id_copy);
        for (self.prompts.items) |p| self.alloc.free(p);
        self.prompts.deinit(self.alloc);
        self.called_ids.deinit(self.alloc);
        self.models.deinit(self.alloc);
    }

    fn inList(list: []const []const u8, id: []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, x, id)) return true;
        return false;
    }

    fn containsId(self: *Mock, id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.called_ids.items) |x| if (std.mem.eql(u8, x, id)) return true;
        return false;
    }

    fn callCount(self: *Mock) usize {
        return self.calls.load(.monotonic);
    }
};

fn sleepMs(io: std.Io, ms: u64) void {
    std.Io.Clock.Duration.sleep(.{
        .raw = .fromMilliseconds(@intCast(ms)),
        .clock = .awake,
    }, io) catch {};
}

fn mockWorker(ctx: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const m: *Mock = @ptrCast(@alignCast(ctx.?));
    _ = m.calls.fetchAdd(1, .monotonic);

    if (m.sleep_ms > 0) sleepMs(m.io, m.sleep_ms);

    const id_copy = m.alloc.dupe(u8, task.id) catch null;
    m.mutex.lockUncancelable(m.io);
    if (id_copy) |ic| m.called_ids.append(m.alloc, ic) catch m.alloc.free(ic);
    const p_copy = m.alloc.dupe(u8, task.prompt) catch null;
    if (p_copy) |pc| m.prompts.append(m.alloc, pc) catch m.alloc.free(pc);
    m.models.append(m.alloc, if (task.model) |md| m.alloc.dupe(u8, md) catch null else null) catch {};
    m.mutex.unlock(m.io);

    if (Mock.inList(m.fail_ids, task.id)) return error.InjectedWorkerError;
    if (Mock.inList(m.soft_fail_ids, task.id)) {
        return .{
            .success = false,
            .output = try alloc.dupe(u8, "soft failure"),
            .input_tokens = m.in_tok,
            .output_tokens = m.out_tok,
        };
    }

    const h = std.hash.Wyhash.hash(0, task.prompt);
    const out = try std.fmt.allocPrint(alloc, "OUT[{s}:{x}]", .{ task.id, h });
    return .{
        .success = true,
        .output = out,
        .input_tokens = m.in_tok,
        .output_tokens = m.out_tok,
    };
}

fn makeMock(io: std.Io, alloc: std.mem.Allocator) Mock {
    return .{ .io = io, .alloc = alloc };
}

fn freeMockModels(m: *Mock) void {
    for (m.models.items) |mm| if (mm) |s| m.alloc.free(s);
}

const ProgressLog = struct {
    kinds: std.ArrayList(ProgressKind) = .empty,
    labels: std.ArrayList([]u8) = .empty,
    alloc: std.mem.Allocator,

    fn deinit(self: *ProgressLog) void {
        for (self.labels.items) |l| self.alloc.free(l);
        self.labels.deinit(self.alloc);
        self.kinds.deinit(self.alloc);
    }

    fn record(ctx: ?*anyopaque, kind: ProgressKind, phase: []const u8, label: []const u8, detail: []const u8) void {
        _ = phase;
        _ = detail;
        const self: *ProgressLog = @ptrCast(@alignCast(ctx.?));
        self.kinds.append(self.alloc, kind) catch {};
        self.labels.append(self.alloc, self.alloc.dupe(u8, label) catch return) catch {};
    }
};

fn makeTmpPath(io: std.Io, tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) ![:0]u8 {
    return try tmp.dir.realPathFileAlloc(io, ".", alloc);
}

test "replaceAll and substitutePrompt replace all occurrences without expanding replacements" {
    const alloc = std.testing.allocator;
    const a = try replaceAll(alloc, "x {{results}} y {{results}}", "{{results}}", "R");
    defer alloc.free(a);
    try std.testing.expectEqualStrings("x R y R", a);

    const b = try substitutePrompt(alloc, "{{results}}|{{prev}}|{{results}}", "has {{prev}} inside");
    defer alloc.free(b);
    try std.testing.expectEqualStrings("has {{prev}} inside|has {{prev}} inside|has {{prev}} inside", b);

    const empty = try substitutePrompt(alloc, "plain prompt", "anything");
    defer alloc.free(empty);
    try std.testing.expectEqualStrings("plain prompt", empty);
}

test "plan validation rejects invalid JSON, missing steps, unknown kind, empty prompt, fanout and duplicates with zero calls" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    const deps = Deps{ .worker_fn = mockWorker, .worker_ctx = &m };

    var list = std.ArrayList(u8).empty;
    defer list.deinit(alloc);
    try list.appendSlice(alloc, "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"p\",\"tasks\":[");
    for (0..33) |i| {
        if (i > 0) try list.appendSlice(alloc, ",");
        try list.print(alloc, "{{\"id\":\"t{d}\",\"prompt\":\"x\"}}", .{i});
    }
    try list.appendSlice(alloc, "]}]}");
    const fanout_json = try list.toOwnedSlice(alloc);
    defer alloc.free(fanout_json);

    const cases = [_][]const u8{
        "{not valid json",
        "[]",
        "{\"name\":\"x\"}",
        "{\"steps\":[]}",
        "{\"steps\":[{\"kind\":\"loop\",\"id\":\"a\",\"prompt\":\"x\"}]}",
        "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"\"}]}",
        "{\"steps\":[{\"kind\":\"agent\",\"prompt\":\"x\"}]}",
        "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"p\",\"tasks\":[]}]}",
        "{\"max_concurrency\":0,\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"x\"}]}",
        "{\"max_concurrency\":17,\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"x\"}]}",
        "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"p\",\"tasks\":[{\"id\":\"same\",\"prompt\":\"1\"},{\"id\":\"same\",\"prompt\":\"2\"}]}]}",
        fanout_json,
    };

    for (cases) |cj| {
        var s = try runWorkflow(alloc, io, cj, .{ .state_dir = dir, .run_id = "val-run" }, deps);
        defer s.deinit(alloc);
        try std.testing.expect(!s.success);
        try std.testing.expectEqualStrings("", s.run_id);
        try std.testing.expectEqualStrings("", s.final_output);
        try std.testing.expect(s.error_msg != null and s.error_msg.?.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "Plan invalid") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), m.callCount());
}

test "duplicate task ids error mentions step index and duplicate id" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    var s = try runWorkflow(alloc, io, "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"scan\",\"tasks\":[{\"id\":\"dup\",\"prompt\":\"a\"},{\"id\":\"dup\",\"prompt\":\"b\"}]}]}", .{ .state_dir = dir }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(!s.success);
    try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "step 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "dup") != null);
}

test "run_id path traversal and invalid characters rejected without directory creation" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    for ([_][]const u8{ "../evil", "a/b", "", "x", "bad run id with spaces!" }) |bad| {
        if (std.mem.eql(u8, bad, "x")) continue;
        var s = try runWorkflow(alloc, io, "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"hi\"}]}", .{ .state_dir = dir, .run_id = bad }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
        defer s.deinit(alloc);
        try std.testing.expect(!s.success);
        try std.testing.expect(s.error_msg != null);
        try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "run_id") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), m.callCount());
}

test "single serial agent step succeeds, writes journal, resolves default model" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    var s = try runWorkflow(alloc, io, "{\"steps\":[{\"kind\":\"agent\",\"id\":\"plan\",\"prompt\":\"Make plan\"}]}", .{ .state_dir = dir, .run_id = "single-1", .default_model = "deepseek-reasoner" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expect(std.mem.indexOf(u8, s.final_output, "OUT[plan:") == 0);
    try std.testing.expectEqual(@as(usize, 1), m.callCount());
    try std.testing.expectEqual(@as(usize, 1), s.steps_completed);
    try std.testing.expectEqual(@as(u64, 60), s.input_tokens);
    try std.testing.expectEqual(@as(u64, 40), s.output_tokens);
    try std.testing.expect(m.models.items[0] != null and std.mem.eql(u8, m.models.items[0].?, "deepseek-reasoner"));

    const jpath = try std.fmt.allocPrint(alloc, "{s}/single-1/journal.jsonl", .{dir});
    defer alloc.free(jpath);
    const st = try std.Io.Dir.cwd().statFile(io, jpath, .{});
    try std.testing.expect(st.size > 0);
}

test "two serial steps substitute results and previous into next prompt" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    const plan =
        \\{"steps":[
        \\  {"kind":"agent","id":"one","prompt":"first"},
        \\  {"kind":"agent","id":"two","prompt":"A={{results}} B={{prev}}"}
        \\]}
    ;
    var s1 = try runWorkflow(alloc, io, "{\"steps\":[{\"kind\":\"agent\",\"id\":\"one\",\"prompt\":\"first\"}]}", .{ .state_dir = dir, .run_id = "serial-one-only" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s1.deinit(alloc);
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "serial2" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqual(@as(usize, 3), m.callCount());
    const p2 = m.prompts.items[2];
    try std.testing.expect(std.mem.indexOf(u8, p2, "{{results}}") == null);
    try std.testing.expect(std.mem.indexOf(u8, p2, "{{prev}}") == null);
    // prompt passed to two should contain OUT[one:...] twice (one per placeholder)
    const count = blk: {
        var c: usize = 0;
        var idx: usize = 0;
        while (std.mem.indexOfPos(u8, p2, idx, s1.final_output)) |found| {
            c += 1;
            idx = found + 1;
        }
        break :blk c;
    };
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "parallel step runs 4 tasks concurrently with max_concurrency=4" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    m.sleep_ms = 120;
    const plan =
        \\{"max_concurrency":4,"steps":[
        \\  {"kind":"parallel","title":"par","tasks":[
        \\    {"id":"t0","prompt":"a"},{"id":"t1","prompt":"b"},
        \\    {"id":"t2","prompt":"c"},{"id":"t3","prompt":"d"}
        \\  ]}
        \\]}
    ;
    const t0 = std.Io.Clock.awake.now(io);
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "par-timing" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    const elapsed = t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqual(@as(usize, 4), m.callCount());
    try std.testing.expect(std.mem.indexOf(u8, s.final_output, "### t0") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.final_output, "### t3") != null);
    try std.testing.expect(elapsed < 350);
}

test "parallel failure isolation: compact true omits failures and run completes next step" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    m.fail_ids = &.{"boom"};
    m.soft_fail_ids = &.{"soft"};
    const plan =
        \\{"steps":[
        \\  {"kind":"parallel","title":"mix","compact":true,"tasks":[
        \\    {"id":"ok","prompt":"okp"},{"id":"boom","prompt":"boomp"},{"id":"soft","prompt":"softp"}
        \\  ]},
        \\  {"kind":"agent","id":"after","prompt":"Next:\n{{results}}"}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "fail-iso-compact" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqual(@as(usize, 2), s.steps_completed);
    try std.testing.expectEqual(@as(usize, 4), m.callCount());
    const next_prompt = m.prompts.items[3];
    try std.testing.expect(std.mem.indexOf(u8, next_prompt, "### ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, next_prompt, "boom") == null);
    try std.testing.expect(std.mem.indexOf(u8, next_prompt, "soft") == null);
}

test "parallel failure isolation: compact false includes failed notes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    m.fail_ids = &.{"boom"};
    const plan =
        \\{"steps":[
        \\  {"kind":"parallel","title":"mix","compact":false,"tasks":[
        \\    {"id":"ok","prompt":"okp"},{"id":"boom","prompt":"boomp"}
        \\  ]},
        \\  {"kind":"agent","id":"after","prompt":"Next:\n{{results}}"}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "fail-iso-nocompact" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    const next_prompt = m.prompts.items[2];
    try std.testing.expect(std.mem.indexOf(u8, next_prompt, "### ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, next_prompt, "[failed: boom]") != null);
}

test "parallel all-fail step fails run cleanly without leaks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    m.fail_ids = &.{" f1", "f2"};
    const plan =
        \\{"max_concurrency":2,"steps":[
        \\  {"kind":"parallel","title":"allbad","tasks":[{"id":"f1","prompt":"a"},{"id":"f2","prompt":"b"}]},
        \\  {"kind":"agent","id":"never","prompt":"{{results}}"}
        \\]}
    ;
    m.fail_ids = &.{"f1", "f2"};
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "all-fail" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(!s.success);
    try std.testing.expectEqualStrings("", s.final_output);
    try std.testing.expectEqual(@as(usize, 0), s.steps_completed);
    try std.testing.expect(s.error_msg != null and s.error_msg.?.len > 0);
    try std.testing.expectEqual(@as(usize, 2), m.callCount());
}

test "cache resume: identical plan runs zero workers, changed task invalidates self and downstream summary" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    const plan1 =
        \\{"steps":[
        \\  {"kind":"parallel","title":"gather","tasks":[
        \\    {"id":"t1","prompt":"P1"},{"id":"t2","prompt":"P2"},{"id":"t3","prompt":"P3"}
        \\  ]},
        \\  {"kind":"agent","id":"sum","title":"summary","prompt":"Combine:\n{{results}}"}
        \\]}
    ;

    var m1 = makeMock(io, alloc);
    defer {
        freeMockModels(&m1);
        m1.deinit();
    }
    var s1 = try runWorkflow(alloc, io, plan1, .{ .state_dir = dir, .run_id = "resume-1" }, .{ .worker_fn = mockWorker, .worker_ctx = &m1 });
    defer s1.deinit(alloc);
    try std.testing.expect(s1.success);
    try std.testing.expectEqual(@as(usize, 4), m1.callCount());
    try std.testing.expectEqual(@as(usize, 0), s1.cache_hits);

    var m2 = makeMock(io, alloc);
    defer {
        freeMockModels(&m2);
        m2.deinit();
    }
    var s2 = try runWorkflow(alloc, io, plan1, .{ .state_dir = dir, .run_id = "resume-1" }, .{ .worker_fn = mockWorker, .worker_ctx = &m2 });
    defer s2.deinit(alloc);
    try std.testing.expect(s2.success);
    try std.testing.expectEqual(@as(usize, 0), m2.callCount());
    try std.testing.expectEqual(@as(usize, 4), s2.cache_hits);
    try std.testing.expectEqualStrings(s1.final_output, s2.final_output);
    try std.testing.expectEqual(@as(u64, 0), s2.input_tokens);
    try std.testing.expectEqual(@as(u64, 0), s2.output_tokens);

    const plan3 =
        \\{"steps":[
        \\  {"kind":"parallel","title":"gather","tasks":[
        \\    {"id":"t1","prompt":"P1"},{"id":"t2","prompt":"P2-EDITED"},{"id":"t3","prompt":"P3"}
        \\  ]},
        \\  {"kind":"agent","id":"sum","title":"summary","prompt":"Combine:\n{{results}}"}
        \\]}
    ;
    var m3 = makeMock(io, alloc);
    defer {
        freeMockModels(&m3);
        m3.deinit();
    }
    var s3 = try runWorkflow(alloc, io, plan3, .{ .state_dir = dir, .run_id = "resume-1" }, .{ .worker_fn = mockWorker, .worker_ctx = &m3 });
    defer s3.deinit(alloc);
    try std.testing.expect(s3.success);
    try std.testing.expectEqual(@as(usize, 2), m3.callCount());
    try std.testing.expectEqual(@as(usize, 2), s3.cache_hits);
    try std.testing.expect(m3.containsId("t2"));
    try std.testing.expect(m3.containsId("sum"));
    try std.testing.expect(!m3.containsId("t1"));
    try std.testing.expect(!m3.containsId("t3"));
    try std.testing.expect(!std.mem.eql(u8, s1.final_output, s3.final_output));
}

test "model change invalidates cache signature" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    const plan = "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"hi\"}]}";
    var m1 = makeMock(io, alloc);
    defer {
        freeMockModels(&m1);
        m1.deinit();
    }
    var s1 = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "model-cache" }, .{ .worker_fn = mockWorker, .worker_ctx = &m1 });
    defer s1.deinit(alloc);
    try std.testing.expect(s1.success);

    var m2 = makeMock(io, alloc);
    defer {
        freeMockModels(&m2);
        m2.deinit();
    }
    var s2 = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "model-cache", .default_model = "deepseek-reasoner" }, .{ .worker_fn = mockWorker, .worker_ctx = &m2 });
    defer s2.deinit(alloc);
    try std.testing.expect(s2.success);
    try std.testing.expectEqual(@as(usize, 1), m2.callCount());
    try std.testing.expectEqual(@as(usize, 0), s2.cache_hits);
}

test "workflow budget exhaustion stops before next step and reports top phase" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    const plan =
        \\{"budget_tokens":150,"steps":[
        \\  {"kind":"parallel","title":"heavy-scan","tasks":[{"id":"a","prompt":"a"},{"id":"b","prompt":"b"}]},
        \\  {"kind":"agent","id":"next","title":"next-phase","prompt":"{{results}}"}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "budget-wf" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(!s.success);
    try std.testing.expectEqual(@as(usize, 1), s.steps_completed);
    try std.testing.expectEqual(@as(usize, 2), m.callCount());
    try std.testing.expect(!m.containsId("next"));
    try std.testing.expect(s.error_msg != null);
    try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "workflow token budget exhausted") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "heavy-scan") != null);
}

test "budget gate inside parallel fanout prevents launching remaining tasks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    m.in_tok = 80;
    m.out_tok = 40; // 120 per task, budget 100 => 1 task runs, rest gated
    const plan =
        \\{"budget_tokens":100,"max_concurrency":1,"steps":[
        \\  {"kind":"parallel","title":"budgeted-par","tasks":[
        \\    {"id":"p0","prompt":"0"},{"id":"p1","prompt":"1"},{"id":"p2","prompt":"2"},{"id":"p3","prompt":"3"}
        \\  ]}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "budget-par" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(!s.success);
    try std.testing.expectEqual(@as(usize, 1), m.callCount());
    try std.testing.expect(s.error_msg != null and std.mem.indexOf(u8, s.error_msg.?, "workflow token budget exhausted") != null);
}

test "external session ledger budget exhaustion is reported as session scope" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    var session = journal.BudgetLedger.init(io, alloc, 500);
    defer session.deinit();
    session.addPhaseTokens("earlier-work", 500);
    session.addTokens(500);

    var s = try runWorkflow(alloc, io, "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"hi\"}]}", .{ .state_dir = dir, .run_id = "sess-budget", .session_ledger = &session }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(!s.success);
    try std.testing.expectEqual(@as(usize, 0), m.callCount());
    try std.testing.expect(s.error_msg != null);
    try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "session token budget exhausted") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "earlier-work") != null);
}

test "pre-set stop_flag aborts with zero worker calls and emits skipped progress" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    var flag = std.atomic.Value(bool).init(true);
    var plog = ProgressLog{ .alloc = alloc };
    defer plog.deinit();

    var s = try runWorkflow(alloc, io, "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"title\":\"phase-a\",\"prompt\":\"hi\"}]}", .{ .state_dir = dir, .run_id = "stop-pre", .stop_flag = &flag, .on_progress = ProgressLog.record, .progress_ctx = &plog }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(!s.success);
    try std.testing.expectEqual(@as(usize, 0), m.callCount());
    try std.testing.expect(s.error_msg != null and std.mem.indexOf(u8, s.error_msg.?, "aborted") != null);
    var has_skipped = false;
    for (plog.kinds.items) |k| if (k == .skipped) {
        has_skipped = true;
    };
    try std.testing.expect(has_skipped);
}

const StopTrigger = struct {
    flag: *std.atomic.Value(bool),
    target: []const u8,
    inner: *Mock,
};

fn stopWorker(ctx: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const st: *StopTrigger = @ptrCast(@alignCast(ctx.?));
    const out = try mockWorker(st.inner, alloc, task);
    if (std.mem.eql(u8, task.id, st.target)) {
        st.flag.store(true, .release);
    }
    return out;
}

test "stop_flag set during run aborts remaining steps and global stop is not swallowed" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var flag = std.atomic.Value(bool).init(false);
    var inner = makeMock(io, alloc);
    defer {
        freeMockModels(&inner);
        inner.deinit();
    }
    var st = StopTrigger{ .flag = &flag, .target = "first", .inner = &inner };
    const plan =
        \\{"steps":[
        \\  {"kind":"agent","id":"first","prompt":"go"},
        \\  {"kind":"agent","id":"second","prompt":"{{results}}"}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "stop-mid", .stop_flag = &flag }, .{ .worker_fn = stopWorker, .worker_ctx = &st });
    defer s.deinit(alloc);
    try std.testing.expect(!s.success);
    try std.testing.expectEqual(@as(usize, 1), inner.callCount());
    try std.testing.expect(!inner.containsId("second"));
    try std.testing.expect(s.error_msg != null and std.mem.indexOf(u8, s.error_msg.?, "aborted") != null);
    // Aborted step's completed call must NOT be journaled so resume re-runs it.
    try std.testing.expectEqual(@as(usize, 0), s.cache_hits);
}

test "partial parallel cache hit runs only uncached tasks and aggregates in plan order" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    const plan_a = "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"g\",\"tasks\":[{\"id\":\"t1\",\"prompt\":\"P1\"}]}]}";
    var m1 = makeMock(io, alloc);
    defer {
        freeMockModels(&m1);
        m1.deinit();
    }
    var s1 = try runWorkflow(alloc, io, plan_a, .{ .state_dir = dir, .run_id = "partial-cache" }, .{ .worker_fn = mockWorker, .worker_ctx = &m1 });
    defer s1.deinit(alloc);
    try std.testing.expect(s1.success);

    // t1 sits at position 0 in both plans -> same node_key s0:p0:t1 and same prompt+model sig.
    const plan_b = "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"g\",\"tasks\":[{\"id\":\"t1\",\"prompt\":\"P1\"},{\"id\":\"t2\",\"prompt\":\"P2\"}]}]}";
    var m2 = makeMock(io, alloc);
    defer {
        freeMockModels(&m2);
        m2.deinit();
    }
    var s2 = try runWorkflow(alloc, io, plan_b, .{ .state_dir = dir, .run_id = "partial-cache" }, .{ .worker_fn = mockWorker, .worker_ctx = &m2 });
    defer s2.deinit(alloc);
    try std.testing.expect(s2.success);
    try std.testing.expectEqual(@as(usize, 1), m2.callCount());
    try std.testing.expectEqual(@as(usize, 1), s2.cache_hits);
    try std.testing.expect(m2.containsId("t2"));
    try std.testing.expect(!m2.containsId("t1"));
    try std.testing.expect(std.mem.indexOf(u8, s2.final_output, "### t1\nOUT[t1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2.final_output, "### t2\nOUT[t2:") != null);
    // Plan order t1 then t2 in aggregate despite t1 coming from cache.
    const p1_idx = std.mem.indexOf(u8, s2.final_output, "### t1").?;
    const p2_idx = std.mem.indexOf(u8, s2.final_output, "### t2").?;
    try std.testing.expect(p1_idx < p2_idx);
}

test "progress events are emitted in deterministic task order" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    var plog = ProgressLog{ .alloc = alloc };
    defer plog.deinit();
    const plan =
        \\{"max_concurrency":4,"steps":[{"kind":"parallel","title":"ph","tasks":[
        \\  {"id":"z1","prompt":"1"},{"id":"z2","prompt":"2"},{"id":"z3","prompt":"3"}
        \\]}]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "prog-det", .on_progress = ProgressLog.record, .progress_ctx = &plog }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    var done_labels = std.ArrayList([]const u8).empty;
    defer done_labels.deinit(alloc);
    for (plog.kinds.items, 0..) |k, i| {
        if (k == .task_done) try done_labels.append(alloc, plog.labels.items[i]);
    }
    try std.testing.expectEqual(@as(usize, 3), done_labels.items.len);
    try std.testing.expectEqualStrings("z1", done_labels.items[0]);
    try std.testing.expectEqualStrings("z2", done_labels.items[1]);
    try std.testing.expectEqualStrings("z3", done_labels.items[2]);
}
