//! Deterministic multi-agent workflow engine (SwarmFlow / jiuwenswarm inspired).
//!
//! Step kinds:
//! - `agent`: single agent call; optional `session` reuses multi-turn history across calls.
//! - `parallel`: bounded parallel fan-out with failure isolation inside the step.
//! - `pipeline`: item-major fan-out — each item independently flows through all stages
//!   without a barrier between stages.
//! - `verify`: parallel multi-reviewer quality gate with verdict aggregation and bounded
//!   rework via a reviser agent. Reviewer errors or missing verdicts never count as PASS.
//! - `human`: interactive human-in-the-loop input node (journaled for resume).
//!
//! Cross-cutting guarantees:
//! - Fail-fast strict plan validation before any model call.
//! - Deterministic structural `node_key` + input/model signature journal replay cache.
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
    session: ?[]const u8 = null,
    session_max_messages: usize = 0,
    /// Borrowed JSON array of prior non-system chat messages (for `session` calls).
    /// Valid only for the duration of the `worker_fn` call.
    history: ?[]const u8 = null,
};

pub const TaskOutcome = struct {
    success: bool,
    output: []u8,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// Owned JSON array of non-system messages after this turn (for `session` calls).
    history: ?[]u8 = null,

    pub fn deinit(self: *TaskOutcome, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        if (self.history) |h| alloc.free(h);
        self.* = undefined;
    }
};

pub const WorkerFn = *const fn (ctx: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome;

/// Interactive human prompt handler. Returns an allocated answer (freed by engine
/// via `alloc`), or `null` when cancelled / unavailable in this environment.
pub const HumanHandler = *const fn (ctx: ?*anyopaque, question: []const u8, alloc: std.mem.Allocator) anyerror!?[]u8;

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
    human_handler: ?HumanHandler = null,
    human_ctx: ?*anyopaque = null,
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
const MAX_STAGES: usize = 8;
const MAX_REVIEWERS: usize = 16;
const MAX_REWORK_LIMIT: usize = 5;

const PLAN_FORMAT_HINT =
    \\Expected plan JSON:
    \\{"name":"...","budget_tokens":200000,"max_concurrency":4,"steps":[
    \\  {"kind":"parallel","title":"scan","compact":true,"tasks":[{"id":"a","prompt":"...","session":"optional"}]},
    \\  {"kind":"pipeline","title":"pipe","items":["x","y"],"stages":[{"id":"s1","prompt":"Analyze {{item}}"}]},
    \\  {"kind":"verify","title":"gate","prompt":"Quality rubric","reviewers":[{"id":"r1","prompt":"Review {{target}} and end with VERDICT: PASS or VERDICT: FAIL"}],"threshold":1.0,"max_rework":2},
    \\  {"kind":"human","id":"ok","prompt":"Approve?\n{{prev}}"},
    \\  {"kind":"agent","id":"sum","title":"summarize","prompt":"Summarize:\n{{results}}"}
    \\]}
    \\Notes: step kinds: agent, parallel, pipeline, verify, human. parallel tasks 1..32; pipeline items 1..32 & stages 1..8; verify reviewers 1..16; max_concurrency 1..16.
;

const StepKind = enum { agent, parallel, pipeline, verify, human };

const TaskDef = struct {
    id: []const u8,
    prompt: []const u8,
    model: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    session: ?[]const u8 = null,
    session_max_messages: usize = 0,
};

const StageDef = struct {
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
    prompt: ?[]const u8 = null,
    items: [][]const u8,
    stages: []StageDef,
    target: ?[]const u8 = null,
    reviewers: []TaskDef,
    threshold: f64 = 1.0,
    max_rework: usize = 2,
    strict: bool = false,
    revise_prompt: ?[]const u8 = null,
    revise_model: ?[]const u8 = null,

    fn freeOwned(self: *const StepDef, alloc: std.mem.Allocator) void {
        alloc.free(self.tasks);
        alloc.free(self.items);
        alloc.free(self.stages);
        alloc.free(self.reviewers);
    }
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
        for (steps[0..initialized]) |*st| st.freeOwned(alloc);
        alloc.free(steps);
    };

    for (steps_items, 0..) |sv, si| {
        if (sv != .object) {
            out_err.* = try planError(alloc, "step {d}: step must be a JSON object", .{si});
            return null;
        }
        const sobj = sv.object;
        const kind_v = sobj.get("kind") orelse {
            out_err.* = try planError(alloc, "step {d}: missing required 'kind' (agent, parallel, pipeline, verify, human)", .{si});
            return null;
        };
        if (kind_v != .string) {
            out_err.* = try planError(alloc, "step {d}: 'kind' must be a string", .{si});
            return null;
        }
        const kind: StepKind = if (std.mem.eql(u8, kind_v.string, "agent"))
            .agent
        else if (std.mem.eql(u8, kind_v.string, "parallel"))
            .parallel
        else if (std.mem.eql(u8, kind_v.string, "pipeline"))
            .pipeline
        else if (std.mem.eql(u8, kind_v.string, "verify"))
            .verify
        else if (std.mem.eql(u8, kind_v.string, "human"))
            .human
        else {
            out_err.* = try planError(alloc, "step {d}: unknown kind '{s}' (expected agent, parallel, pipeline, verify, or human)", .{ si, kind_v.string });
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
        if (sobj.get("profile")) |pv| {
            if (fieldTypeErr(pv)) {
                out_err.* = try planError(alloc, "step {d}: 'profile' must be a string", .{si});
                return null;
            }
        }
        const step_profile = optString(sobj, "profile");

        var st = StepDef{
            .kind = kind,
            .id = "",
            .title = "",
            .model = step_model,
            .profile = step_profile,
            .tasks = try alloc.alloc(TaskDef, 0),
            .items = try alloc.alloc([]const u8, 0),
            .stages = try alloc.alloc(StageDef, 0),
            .reviewers = try alloc.alloc(TaskDef, 0),
        };
        var st_ok = false;
        defer if (!st_ok) st.freeOwned(alloc);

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
                var session: ?[]const u8 = null;
                if (sobj.get("session")) |sv_s| {
                    if (sv_s != .string or sv_s.string.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (agent '{s}'): 'session' must be a non-empty string when provided", .{ si, id });
                        return null;
                    }
                    session = sv_s.string;
                }
                const smm = (try parseSessionMaxMessages(sobj, si, id, alloc, out_err)) orelse return null;
                alloc.free(st.tasks);
                st.tasks = try alloc.alloc(TaskDef, 1);
                st.tasks[0] = .{ .id = id, .prompt = prompt, .model = step_model, .profile = step_profile, .session = session, .session_max_messages = smm };
                st.id = id;
                st.title = title;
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
                if (sobj.get("compact")) |cv| {
                    if (cv == .bool) {
                        st.compact = cv.bool;
                    } else if (cv != .null) {
                        out_err.* = try planError(alloc, "step {d} (parallel '{s}'): 'compact' must be a boolean", .{ si, title });
                        return null;
                    }
                }
                const t_items = try requireArray(alloc, sobj, "tasks", 1, _MAX_FANOUT, si, title, out_err) orelse return null;
                alloc.free(st.tasks);
                st.tasks = try alloc.alloc(TaskDef, t_items.len);
                for (t_items, 0..) |tv, ti| {
                    st.tasks[ti] = .{ .id = "", .prompt = "" };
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
                        if (mv == .string and mv.string.len == 0) {
                            out_err.* = try planError(alloc, "step {d} task '{s}': 'model' must be non-empty", .{ si, tid });
                            return null;
                        }
                    }
                    const tmodel = optString(tobj, "model") orelse step_model;
                    var tsession: ?[]const u8 = null;
                    if (tobj.get("session")) |sv_s| {
                        if (sv_s != .string or sv_s.string.len == 0) {
                            out_err.* = try planError(alloc, "step {d} task '{s}': 'session' must be a non-empty string when provided", .{ si, tid });
                            return null;
                        }
                        tsession = sv_s.string;
                    }
                    for (st.tasks[0..ti]) |prev_t| {
                        if (std.mem.eql(u8, prev_t.id, tid)) {
                            out_err.* = try planError(alloc, "step {d} (parallel '{s}'): duplicate task id '{s}'", .{ si, title, tid });
                            return null;
                        }
                    }
                    const tsmm = (try parseSessionMaxMessages(tobj, si, tid, alloc, out_err)) orelse return null;
                    st.tasks[ti] = .{ .id = tid, .prompt = tprompt, .model = tmodel, .profile = optString(tobj, "profile"), .session = tsession, .session_max_messages = tsmm };
                }
                st.id = title;
                st.title = title;
            },
            .pipeline => {
                const title = optString(sobj, "title") orelse {
                    out_err.* = try planError(alloc, "step {d} (pipeline): 'title' is required and must be a non-empty string", .{si});
                    return null;
                };
                if (title.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (pipeline): 'title' must be non-empty", .{si});
                    return null;
                }
                if (sobj.get("compact")) |cv| {
                    if (cv == .bool) {
                        st.compact = cv.bool;
                    } else if (cv != .null) {
                        out_err.* = try planError(alloc, "step {d} (pipeline '{s}'): 'compact' must be a boolean", .{ si, title });
                        return null;
                    }
                }
                const ivals = try requireArray(alloc, sobj, "items", 1, _MAX_FANOUT, si, title, out_err) orelse return null;
                alloc.free(st.items);
                st.items = try alloc.alloc([]const u8, ivals.len);
                for (ivals, 0..) |iv, ii| {
                    if (iv != .string or iv.string.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (pipeline '{s}') item {d}: must be a non-empty string", .{ si, title, ii });
                        return null;
                    }
                    st.items[ii] = iv.string;
                }
                const svals = try requireArray(alloc, sobj, "stages", 1, MAX_STAGES, si, title, out_err) orelse return null;
                alloc.free(st.stages);
                st.stages = try alloc.alloc(StageDef, svals.len);
                for (svals, 0..) |stage_v, sgi| {
                    st.stages[sgi] = .{ .id = "", .prompt = "" };
                    if (stage_v != .object) {
                        out_err.* = try planError(alloc, "step {d} (pipeline '{s}') stage {d}: must be an object", .{ si, title, sgi });
                        return null;
                    }
                    const gobj = stage_v.object;
                    const gid = optString(gobj, "id") orelse {
                        out_err.* = try planError(alloc, "step {d} (pipeline '{s}') stage {d}: 'id' required non-empty string", .{ si, title, sgi });
                        return null;
                    };
                    const gprompt = optString(gobj, "prompt") orelse {
                        out_err.* = try planError(alloc, "step {d} (pipeline '{s}') stage '{s}': 'prompt' required non-empty string", .{ si, title, gid });
                        return null;
                    };
                    if (gid.len == 0 or gprompt.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (pipeline '{s}') stage {d}: 'id' and 'prompt' must be non-empty", .{ si, title, sgi });
                        return null;
                    }
                    var gmodel: ?[]const u8 = step_model;
                    if (gobj.get("model")) |mv| {
                        if (mv != .string or mv.string.len == 0) {
                            out_err.* = try planError(alloc, "step {d} (pipeline '{s}') stage '{s}': 'model' must be a non-empty string", .{ si, title, gid });
                            return null;
                        }
                        gmodel = mv.string;
                    }
                    for (st.stages[0..sgi]) |prev_s| {
                        if (std.mem.eql(u8, prev_s.id, gid)) {
                            out_err.* = try planError(alloc, "step {d} (pipeline '{s}'): duplicate stage id '{s}'", .{ si, title, gid });
                            return null;
                        }
                    }
                    var gprofile: ?[]const u8 = step_profile;
                    if (gobj.get("profile")) |pv| {
                        if (pv != .string or pv.string.len == 0) {
                            out_err.* = try planError(alloc, "step {d} (pipeline '{s}') stage '{s}': 'profile' must be a non-empty string", .{ si, title, gid });
                            return null;
                        }
                        gprofile = pv.string;
                    }
                    st.stages[sgi] = .{ .id = gid, .prompt = gprompt, .model = gmodel, .profile = gprofile };
                }
                st.id = title;
                st.title = title;
            },
            .verify => {
                const title = optString(sobj, "title") orelse {
                    out_err.* = try planError(alloc, "step {d} (verify): 'title' is required and must be a non-empty string", .{si});
                    return null;
                };
                if (title.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (verify): 'title' must be non-empty", .{si});
                    return null;
                }
                const vprompt = optString(sobj, "prompt") orelse {
                    out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'prompt' (quality rubric) is required non-empty string", .{ si, title });
                    return null;
                };
                if (vprompt.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'prompt' must be non-empty", .{ si, title });
                    return null;
                }
                st.prompt = vprompt;
                if (sobj.get("target")) |tv| {
                    if (tv != .string or tv.string.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'target' must be a non-empty string when provided", .{ si, title });
                        return null;
                    }
                    st.target = tv.string;
                }
                if (sobj.get("threshold")) |tv| {
                    switch (tv) {
                        .float => |f| st.threshold = f,
                        .integer => |n| st.threshold = @floatFromInt(n),
                        else => {
                            out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'threshold' must be a number in 0..1", .{ si, title });
                            return null;
                        },
                    }
                    if (st.threshold < 0 or st.threshold > 1) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'threshold' must be between 0 and 1", .{ si, title });
                        return null;
                    }
                }
                if (sobj.get("max_rework")) |mv| {
                    if (mv != .integer or mv.integer < 0 or mv.integer > MAX_REWORK_LIMIT) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'max_rework' must be an integer in 0..{d}", .{ si, title, MAX_REWORK_LIMIT });
                        return null;
                    }
                    st.max_rework = @intCast(mv.integer);
                }
                if (sobj.get("strict")) |sv_b| {
                    if (sv_b != .bool) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'strict' must be a boolean", .{ si, title });
                        return null;
                    }
                    st.strict = sv_b.bool;
                }
                if (sobj.get("revise_prompt")) |rv| {
                    if (rv != .string or rv.string.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'revise_prompt' must be a non-empty string", .{ si, title });
                        return null;
                    }
                    st.revise_prompt = rv.string;
                }
                if (sobj.get("revise_model")) |rmv| {
                    if (rmv != .string or rmv.string.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}'): 'revise_model' must be a non-empty string", .{ si, title });
                        return null;
                    }
                    st.revise_model = rmv.string;
                }
                const rvals = try requireArray(alloc, sobj, "reviewers", 1, MAX_REVIEWERS, si, title, out_err) orelse return null;
                alloc.free(st.reviewers);
                st.reviewers = try alloc.alloc(TaskDef, rvals.len);
                for (rvals, 0..) |rv_v, ri| {
                    st.reviewers[ri] = .{ .id = "", .prompt = "" };
                    if (rv_v != .object) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}') reviewer {d}: must be an object", .{ si, title, ri });
                        return null;
                    }
                    const robj = rv_v.object;
                    const rid = optString(robj, "id") orelse {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}') reviewer {d}: 'id' required non-empty string", .{ si, title, ri });
                        return null;
                    };
                    const rprompt = optString(robj, "prompt") orelse {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}') reviewer '{s}': 'prompt' required non-empty string", .{ si, title, rid });
                        return null;
                    };
                    if (rid.len == 0 or rprompt.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (verify '{s}') reviewer {d}: 'id' and 'prompt' must be non-empty", .{ si, title, ri });
                        return null;
                    }
                    var rmodel: ?[]const u8 = step_model;
                    if (robj.get("model")) |mv| {
                        if (mv != .string or mv.string.len == 0) {
                            out_err.* = try planError(alloc, "step {d} (verify '{s}') reviewer '{s}': 'model' must be non-empty string", .{ si, title, rid });
                            return null;
                        }
                        rmodel = mv.string;
                    }
                    for (st.reviewers[0..ri]) |prev_r| {
                        if (std.mem.eql(u8, prev_r.id, rid)) {
                            out_err.* = try planError(alloc, "step {d} (verify '{s}'): duplicate reviewer id '{s}'", .{ si, title, rid });
                            return null;
                        }
                    }
                    st.reviewers[ri] = .{ .id = rid, .prompt = rprompt, .model = rmodel };
                }
                st.id = title;
                st.title = title;
            },
            .human => {
                const id = optString(sobj, "id") orelse {
                    out_err.* = try planError(alloc, "step {d} (human): 'id' is required and must be a non-empty string", .{si});
                    return null;
                };
                if (id.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (human): 'id' must be non-empty", .{si});
                    return null;
                }
                var title: []const u8 = id;
                if (sobj.get("title")) |tv| {
                    if (tv != .string or tv.string.len == 0) {
                        out_err.* = try planError(alloc, "step {d} (human '{s}'): 'title' must be non-empty string when provided", .{ si, id });
                        return null;
                    }
                    title = tv.string;
                }
                const hprompt = optString(sobj, "prompt") orelse {
                    out_err.* = try planError(alloc, "step {d} (human '{s}'): 'prompt' is required and must be a non-empty string", .{ si, id });
                    return null;
                };
                if (hprompt.len == 0) {
                    out_err.* = try planError(alloc, "step {d} (human '{s}'): 'prompt' must be non-empty", .{ si, id });
                    return null;
                }
                st.id = id;
                st.title = title;
                st.prompt = hprompt;
            },
        }

        steps[si] = st;
        initialized += 1;
        st_ok = true;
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

fn requireArray(
    alloc: std.mem.Allocator,
    sobj: std.json.ObjectMap,
    key: []const u8,
    min_len: usize,
    max_len: usize,
    si: usize,
    title: []const u8,
    out_err: *?RunSummary,
) !?[]std.json.Value {
    const v = sobj.get(key) orelse {
        out_err.* = try planError(alloc, "step {d} ('{s}'): missing required '{s}' array ({d}..{d})", .{ si, title, key, min_len, max_len });
        return null;
    };
    if (v != .array) {
        out_err.* = try planError(alloc, "step {d} ('{s}'): '{s}' must be an array", .{ si, title, key });
        return null;
    }
    const items = v.array.items;
    if (items.len < min_len or items.len > max_len) {
        out_err.* = try planError(alloc, "step {d} ('{s}'): '{s}' count must be in {d}..{d} (got {d})", .{ si, title, key, min_len, max_len, items.len });
        return null;
    }
    return items;
}

fn parseSessionMaxMessages(obj: std.json.ObjectMap, si: usize, label: []const u8, alloc: std.mem.Allocator, out_err: *?RunSummary) !?usize {
    const mv = obj.get("session_max_messages") orelse return @as(usize, 0);
    if (mv != .integer or mv.integer < 0 or mv.integer > 2000) {
        out_err.* = try planError(alloc, "step {d} task '{s}': 'session_max_messages' must be an integer in 0..2000", .{ si, label });
        return null;
    }
    return @as(usize, @intCast(mv.integer));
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

pub const SubToken = struct { key: []const u8, val: []const u8 };

/// Single-pass `{{key}}` substitution for arbitrary token names. Unknown tokens are
/// preserved verbatim and inserted values are never rescanned.
fn substituteTokens(alloc: std.mem.Allocator, input: []const u8, tokens: []const SubToken) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (pos < input.len) {
        const open = std.mem.indexOfPos(u8, input, pos, "{{") orelse break;
        const close = std.mem.indexOfPos(u8, input, open + 2, "}}") orelse break;
        const key = input[open + 2 .. close];
        var matched: ?[]const u8 = null;
        for (tokens) |t| {
            if (std.mem.eql(u8, t.key, key)) {
                matched = t.val;
                break;
            }
        }
        try out.appendSlice(alloc, input[pos..open]);
        if (matched) |val| {
            try out.appendSlice(alloc, val);
            pos = close + 2;
        } else {
            try out.appendSlice(alloc, input[open .. close + 2]);
            pos = close + 2;
        }
    }
    try out.appendSlice(alloc, input[pos..]);
    return out.toOwnedSlice(alloc);
}

/// Substitute `{{results}}` and `{{prev}}` in one pass so replacement text is not re-scanned.
fn substitutePrompt(alloc: std.mem.Allocator, input: []const u8, prev: []const u8) ![]u8 {
    return substituteTokens(alloc, input, &.{ .{ .key = "results", .val = prev }, .{ .key = "prev", .val = prev } });
}

// ═══════════════════════════════════════════════════════════════════════
// Execution context & session state
// ═══════════════════════════════════════════════════════════════════════

const SessionSlot = struct {
    mutex: std.Io.Mutex = .init,
    history: ?[]u8 = null, // owned by ExecCtx.alloc; accessed under mutex
};

const ExecCtx = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    j: *journal.Journal,
    journal_mutex: std.Io.Mutex = .init,
    guard: *journal.BudgetGuard,
    opts: RunOptions,
    deps: Deps,
    plan_model: ?[]const u8 = null,
    // Map is mutated only on the main thread outside parallel execution.
    sessions: std.StringHashMap(*SessionSlot),
    total_in: std.atomic.Value(u64) = .init(0),
    total_out: std.atomic.Value(u64) = .init(0),

    fn deinit(self: *ExecCtx) void {
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            const slot = e.value_ptr.*;
            if (slot.history) |h| self.alloc.free(h);
            self.alloc.destroy(slot);
            self.alloc.free(e.key_ptr.*);
        }
        self.sessions.deinit();
    }

    /// Main thread only: call during pre-population or outside parallel execution.
    fn getOrCreateSlot(self: *ExecCtx, label: []const u8) !*SessionSlot {
        if (self.sessions.get(label)) |slot| return slot;
        const slot = try self.alloc.create(SessionSlot);
        errdefer self.alloc.destroy(slot);
        slot.* = .{};
        const key_copy = try self.alloc.dupe(u8, label);
        errdefer self.alloc.free(key_copy);
        try self.sessions.put(key_copy, slot);
        return slot;
    }

    fn resolvedModel(self: *const ExecCtx, m: ?[]const u8) []const u8 {
        return m orelse self.plan_model orelse self.opts.default_model;
    }

    fn recordTokens(self: *ExecCtx, phase: []const u8, in_tok: u64, out_tok: u64) void {
        const tok = in_tok + out_tok;
        if (self.guard.session) |s| s.addTokens(tok);
        if (self.guard.workflow) |w| w.addTokens(tok);
        addPhaseOnly(self.guard, phase, tok);
        _ = self.total_in.fetchAdd(in_tok, .monotonic);
        _ = self.total_out.fetchAdd(out_tok, .monotonic);
    }
};

/// Caller must hold `slot.mutex` (or be on the main thread with no workers running).
fn updateSlotHistory(alloc: std.mem.Allocator, slot: *SessionSlot, hist_json: []const u8) !void {
    const val_copy = try alloc.dupe(u8, hist_json);
    if (slot.history) |old| alloc.free(old);
    slot.history = val_copy;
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

/// Shared worker-pool state for `agent` and `parallel` steps.
const WorkerShared = struct {
    ctx: *ExecCtx,
    specs: []const TaskSpec,
    from_cache: []const bool,
    results: []?TaskOutcome,
    next_idx: std.atomic.Value(usize),
};

fn workerLoop(w: *WorkerShared) void {
    const ctx = w.ctx;
    while (true) {
        const i = w.next_idx.fetchAdd(1, .monotonic);
        if (i >= w.specs.len) break;
        if (isStopped(ctx.opts.stop_flag)) break;
        if (ctx.guard.check() != null) break;
        if (w.from_cache[i]) continue;

        const spec = w.specs[i];
        const slot: ?*SessionSlot = if (spec.session) |label| ctx.sessions.get(label).? else null;
        if (slot) |s| s.mutex.lockUncancelable(ctx.io);
        defer if (slot) |s| s.mutex.unlock(ctx.io);

        var task_spec = spec;
        task_spec.session_max_messages = spec.session_max_messages;
        if (slot) |s| task_spec.history = s.history;

        const outcome_opt: ?TaskOutcome = blk: {
            const res = ctx.deps.worker_fn(ctx.deps.worker_ctx, ctx.alloc, task_spec) catch |err| {
                const msg = std.fmt.allocPrint(ctx.alloc, "worker error: {s}", .{@errorName(err)}) catch break :blk null;
                break :blk TaskOutcome{ .success = false, .output = msg };
            };
            break :blk res;
        };

        if (outcome_opt) |out| {
            const tok = out.input_tokens + out.output_tokens;
            if (ctx.guard.session) |s| s.addTokens(tok);
            if (ctx.guard.workflow) |wf| wf.addTokens(tok);
            if (slot != null and out.success) {
                if (out.history) |h| updateSlotHistory(ctx.alloc, slot.?, h) catch {};
            }
            w.results[i] = out;
        }
    }
}

fn spawnAndJoinWorkers(ctx: *ExecCtx, shared: *WorkerShared, max_concurrency: usize, n_uncached: usize) !void {
    _ = ctx;
    const worker_count = @min(n_uncached, max_concurrency);
    if (worker_count == 0) return;
    if (worker_count == 1) {
        workerLoop(shared);
        return;
    }
    var threads: [_MAX_CONCURRENCY]std.Thread = undefined;
    var spawned: usize = 0;
    var spawn_err: ?anyerror = null;
    while (spawned < worker_count) {
        const t = std.Thread.spawn(.{}, workerLoop, .{shared}) catch |err| {
            spawn_err = err;
            break;
        };
        threads[spawned] = t;
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    if (spawn_err) |err| return err;
}

/// Run `agent` and `parallel` steps (original semantics preserved).
fn runAgentOrParallelStep(
    ctx: *ExecCtx,
    max_concurrency: usize,
    si: usize,
    step: StepDef,
    prev_agg: []const u8,
) !StepRunResult {
    const alloc = ctx.alloc;
    const j = ctx.j;
    const guard = ctx.guard;
    const opts = ctx.opts;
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
        const model_str = ctx.resolvedModel(td.model);
        specs[i] = .{
            .id = td.id,
            .prompt = prompts[i],
            .model = model_str,
            .profile = td.profile,
            .phase = phase,
            .session = td.session,
            .session_max_messages = td.session_max_messages,
        };
        var sig = journal.signature(prompts[i], model_str);
        if (td.session) |slabel| {
            sig = std.hash.Wyhash.hash(sig, slabel);
            // Bind session context snapshot into signature on cache lookup below.
        }
        sigs[i] = sig;
    }

    emit(opts, .step_start, phase, step.id, switch (step.kind) {
        .agent => "agent",
        .parallel => "parallel",
        else => unreachable,
    });

    // Main thread only before workers spawn: hash and update per-session history.
    for (0..n) |i| {
        var sig = sigs[i];
        const slot: ?*SessionSlot = if (specs[i].session) |slabel|
            try ctx.getOrCreateSlot(slabel)
        else
            null;
        if (slot) |s| {
            s.mutex.lockUncancelable(ctx.io);
            if (s.history) |h| sig = std.hash.Wyhash.hash(sig, h);
            s.mutex.unlock(ctx.io);
            sigs[i] = sig;
        }
        if (j.lookup(node_keys[i], sig)) |c| {
            results[i] = TaskOutcome{
                .success = true,
                .output = c.output,
                .input_tokens = c.input_tokens,
                .output_tokens = c.output_tokens,
                .history = c.history,
            };
            from_cache[i] = true;
            guard.record(phase, c.input_tokens, c.output_tokens);
            if (slot) |s| {
                if (c.history) |h| {
                    s.mutex.lockUncancelable(ctx.io);
                    defer s.mutex.unlock(ctx.io);
                    try updateSlotHistory(alloc, s, h);
                }
            }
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
        var shared = WorkerShared{
            .ctx = ctx,
            .specs = specs,
            .from_cache = from_cache,
            .results = results,
            .next_idx = std.atomic.Value(usize).init(0),
        };
        try spawnAndJoinWorkers(ctx, &shared, max_concurrency, n_uncached);

        // All threads joined. Phase breakdown on main thread only (workers already
        // atomically charged spent_tokens via addTokens).
        const stopped_now = isStopped(opts.stop_flag);
        var uncached_missing: usize = 0;
        for (0..n) |i| {
            if (from_cache[i]) continue;
            if (results[i]) |*out| {
                const tok = out.input_tokens + out.output_tokens;
                addPhaseOnly(guard, phase, tok);
                _ = ctx.total_in.fetchAdd(out.input_tokens, .monotonic);
                _ = ctx.total_out.fetchAdd(out.output_tokens, .monotonic);

                if (out.success and !stopped_now) {
                    try j.recordSuccessWithHistory(node_keys[i], sigs[i], phase, out.output, out.input_tokens, out.output_tokens, out.history);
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

// ═══════════════════════════════════════════════════════════════════════
// Pipeline step (item-major, no barrier between stages)
// ═══════════════════════════════════════════════════════════════════════

const PipeShared = struct {
    ctx: *ExecCtx,
    si: usize,
    step: StepDef,
    prev_agg: []const u8,
    max_concurrency: usize,
    next_item: std.atomic.Value(usize) = .init(0),
    item_outputs: []?[]u8, // owned per item on success; protected by mutex only on write of distinct slots (safe)

    fn runItem(self: *PipeShared, ii: usize) void {
        const ctx = self.ctx;
        const alloc = ctx.alloc;
        const item_val = self.step.items[ii];
        const phase = self.step.title;
        var stage_prev: ?[]u8 = null;
        defer if (stage_prev) |sp| alloc.free(sp);

        for (self.step.stages, 0..) |stg, sgi| {
            if (isStopped(ctx.opts.stop_flag) or ctx.guard.check() != null) return;
            const prev_for_item = if (stage_prev) |sp| sp else self.prev_agg;
            const prompt = substituteTokens(alloc, stg.prompt, &.{
                .{ .key = "item", .val = item_val },
                .{ .key = "prev", .val = prev_for_item },
                .{ .key = "results", .val = self.prev_agg },
            }) catch return;
            defer alloc.free(prompt);

            const model_str = ctx.resolvedModel(stg.model orelse self.step.model);
            const node_key = std.fmt.allocPrint(alloc, "s{d}:pipe{d}:st{d}", .{ self.si, ii, sgi }) catch return;
            defer alloc.free(node_key);
            var sig = journal.signature(prompt, model_str);
            sig = std.hash.Wyhash.hash(sig, item_val);

            var label_buf: [96]u8 = undefined;
            const label = std.fmt.bufPrint(&label_buf, "{d}:{s}", .{ ii + 1, stg.id }) catch stg.id;

            var final_out: []u8 = undefined;
            var hit_cache = false;

            ctx.journal_mutex.lockUncancelable(ctx.io);
            const cached_opt = ctx.j.lookup(node_key, sig);
            ctx.journal_mutex.unlock(ctx.io);
            if (cached_opt) |c| {
                const c_var = c;
                final_out = c_var.output;
                const h = c_var.history;
                if (h) |hh| alloc.free(hh);
                ctx.guard.record(phase, c_var.input_tokens, c_var.output_tokens);
                hit_cache = true;
                emit(ctx.opts, .task_done, phase, label, "cache hit");
            }

            if (!hit_cache) {
                emit(ctx.opts, .task_start, phase, label, model_str);
                var outcome = ctx.deps.worker_fn(ctx.deps.worker_ctx, alloc, .{
                    .id = stg.id,
                    .prompt = prompt,
                    .model = model_str,
                    .profile = stg.profile orelse self.step.profile,
                    .phase = phase,
                }) catch |err| TaskOutcome{
                    .success = false,
                    .output = std.fmt.allocPrint(alloc, "worker error: {s}", .{@errorName(err)}) catch return,
                };
                ctx.recordTokens(phase, outcome.input_tokens, outcome.output_tokens);

                if (outcome.success and !isStopped(ctx.opts.stop_flag)) {
                    ctx.journal_mutex.lockUncancelable(ctx.io);
                    ctx.j.recordSuccessWithHistory(node_key, sig, phase, outcome.output, outcome.input_tokens, outcome.output_tokens, outcome.history) catch {};
                    ctx.journal_mutex.unlock(ctx.io);
                }

                const tok = outcome.input_tokens + outcome.output_tokens;
                if (!outcome.success) {
                    emit(ctx.opts, .task_failed, phase, label, "failed");
                    outcome.deinit(alloc);
                    return;
                }
                var dbuf: [64]u8 = undefined;
                const detail = std.fmt.bufPrint(&dbuf, "{d} tok", .{tok}) catch "done";
                emit(ctx.opts, .task_done, phase, label, detail);
                final_out = outcome.output;
                if (outcome.history) |h| alloc.free(h);
            }

            if (sgi + 1 == self.step.stages.len) {
                self.item_outputs[ii] = final_out;
            } else {
                if (stage_prev) |old| alloc.free(old);
                stage_prev = final_out;
            }
        }
    }

    fn threadMain(self: *PipeShared) void {
        while (true) {
            const ii = self.next_item.fetchAdd(1, .monotonic);
            if (ii >= self.step.items.len) break;
            if (isStopped(self.ctx.opts.stop_flag) or self.ctx.guard.check() != null) break;
            self.runItem(ii);
        }
    }
};

fn runPipelineStep(ctx: *ExecCtx, max_concurrency: usize, si: usize, step: StepDef, prev_agg: []const u8) !StepRunResult {
    const alloc = ctx.alloc;
    const phase = step.title;
    if (isStopped(ctx.opts.stop_flag)) {
        emit(ctx.opts, .skipped, phase, step.id, "aborted");
        return .{ .failed = try alloc.dupe(u8, AbortMsg) };
    }
    if (ctx.guard.check()) |ex| {
        const msg = try ctx.guard.formatExhaustion(ex);
        emit(ctx.opts, .skipped, phase, step.id, "budget exhausted");
        return .{ .failed = msg };
    }

    emit(ctx.opts, .step_start, phase, step.id, "pipeline");
    const n_items = step.items.len;
    const item_outputs = try alloc.alloc(?[]u8, n_items);
    defer {
        for (item_outputs) |io_opt| if (io_opt) |s| alloc.free(s);
        alloc.free(item_outputs);
    }
    for (item_outputs) |*slot| slot.* = null;

    var shared = PipeShared{
        .ctx = ctx,
        .si = si,
        .step = step,
        .prev_agg = prev_agg,
        .max_concurrency = max_concurrency,
        .item_outputs = item_outputs,
    };
    const worker_count = @min(n_items, max_concurrency);
    if (worker_count <= 1) {
        shared.threadMain();
    } else {
        var threads: [_MAX_CONCURRENCY]std.Thread = undefined;
        var spawned: usize = 0;
        var spawn_err: ?anyerror = null;
        while (spawned < worker_count) {
            const t = std.Thread.spawn(.{}, PipeShared.threadMain, .{&shared}) catch |err| {
                spawn_err = err;
                break;
            };
            threads[spawned] = t;
            spawned += 1;
        }
        for (threads[0..spawned]) |t| t.join();
        if (spawn_err) |err| return err;
    }

    if (isStopped(ctx.opts.stop_flag)) {
        return .{ .failed = try alloc.dupe(u8, AbortMsg) };
    }

    var agg = std.ArrayList(u8).empty;
    errdefer agg.deinit(alloc);
    var success_count: usize = 0;
    for (step.items, 0..) |item_str, ii| {
        if (item_outputs[ii]) |out_s| {
            if (success_count > 0) try agg.appendSlice(alloc, "\n\n");
            try agg.print(alloc, "### {s}\n{s}", .{ item_str, out_s });
            success_count += 1;
        } else if (!step.compact) {
            if (agg.items.len > 0) try agg.appendSlice(alloc, "\n\n");
            try agg.print(alloc, "[failed item: {s}]", .{item_str});
        }
    }

    if (success_count == 0) {
        agg.deinit(alloc);
        if (ctx.guard.check() != null) return .{ .failed = try gateErrorMessage(alloc, ctx.guard) };
        return .{ .failed = try std.fmt.allocPrint(alloc, "All items failed in pipeline step {d} ('{s}')", .{ si, step.title }) };
    }

    return .{ .ok = try agg.toOwnedSlice(alloc) };
}

// ═══════════════════════════════════════════════════════════════════════
// Verify step (parallel multi-reviewer quality gate + bounded rework)
// ═══════════════════════════════════════════════════════════════════════

/// Parse verdict from reviewer output. Returns `true` = PASS, `false` = FAIL,
/// `null` = undecided (never treated as PASS).
fn verdictFromWord(word: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(word, "pass") or
        std.ascii.eqlIgnoreCase(word, "passed") or
        std.ascii.eqlIgnoreCase(word, "approve") or
        std.ascii.eqlIgnoreCase(word, "approved")) return true;
    if (std.ascii.eqlIgnoreCase(word, "fail") or
        std.ascii.eqlIgnoreCase(word, "failed") or
        std.ascii.eqlIgnoreCase(word, "reject") or
        std.ascii.eqlIgnoreCase(word, "rejected")) return false;
    return null;
}

pub fn parseVerdict(output: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, output, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        const parsed_opt: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, trimmed, .{}) catch null;
        if (parsed_opt) |p| {
            defer p.deinit();
            if (p.value == .object) {
                if (p.value.object.get("verdict")) |vv| {
                    if (vv == .string) return verdictFromWord(vv.string);
                }
                return null;
            }
        }
    }

    // Embedded JSON fragment fallback (e.g. prose followed by {"verdict": "..."}).
    const tail = if (output.len > 400) output[output.len - 400 ..] else output;
    const json_key = "\"verdict\"";
    var last_key: ?usize = null;
    var search_pos: usize = 0;
    while (std.mem.indexOfPos(u8, tail, search_pos, json_key)) |kp| {
        last_key = kp;
        search_pos = kp + json_key.len;
    }
    if (last_key) |kp| {
        const after = tail[kp + json_key.len ..];
        var ci: usize = 0;
        while (ci < after.len and std.ascii.isWhitespace(after[ci])) : (ci += 1) {}
        if (ci < after.len and after[ci] == ':') {
            var start: usize = 0;
            const after_colon = after[ci + 1 ..];
            while (start < after_colon.len and (std.ascii.isWhitespace(after_colon[start]) or after_colon[start] == '"' or after_colon[start] == '\'')) : (start += 1) {}
            var rest = after_colon[start..];
            var end: usize = 0;
            while (end < rest.len and std.ascii.isAlphabetic(rest[end])) : (end += 1) {}
            rest = rest[0..end];
            if (rest.len > 0) return verdictFromWord(rest);
        }
    }

    const window = if (output.len > 600) output[output.len - 600 ..] else output;
    // 1. Look for "verdict:" (last occurrence) case-insensitively.
    var last_pos: ?usize = null;
    var i: usize = 0;
    while (i + 8 <= window.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(window[i .. i + 8], "verdict:")) last_pos = i;
    }
    if (last_pos) |vp| {
        var rest = std.mem.trim(u8, window[vp + 8 ..], " \t:*_#");
        // Strip trailing markdown bold markers / punctuation and scan leading word.
        var end: usize = 0;
        while (end < rest.len and std.ascii.isAlphabetic(rest[end])) : (end += 1) {}
        rest = rest[0..end];
        if (std.ascii.eqlIgnoreCase(rest, "pass") or std.ascii.eqlIgnoreCase(rest, "passed")) return true;
        if (std.ascii.eqlIgnoreCase(rest, "fail") or std.ascii.eqlIgnoreCase(rest, "failed")) return false;
        return null;
    }
    // 2. Fallback: last non-empty trimmed line equals PASS or FAIL.
    var lines = std.mem.splitScalar(u8, output, '\n');
    var last_line: []const u8 = "";
    while (lines.next()) |ln| {
        const t = std.mem.trim(u8, ln, " \t\r*_#");
        if (t.len > 0) last_line = t;
    }
    if (std.ascii.eqlIgnoreCase(last_line, "pass")) return true;
    if (std.ascii.eqlIgnoreCase(last_line, "fail")) return false;
    return null;
}

/// Run a single model call on the main thread with journal + budget accounting.
/// Returns owned output on success, or null (sets `err_msg` to owned message) on failure/skip.
fn runMainThreadCall(
    ctx: *ExecCtx,
    node_key: []const u8,
    prompt: []const u8,
    model: []const u8,
    profile: ?[]const u8,
    task_id: []const u8,
    phase: []const u8,
    err_out: *?[]u8,
) !?[]u8 {
    const alloc = ctx.alloc;
    if (isStopped(ctx.opts.stop_flag)) {
        err_out.* = try alloc.dupe(u8, AbortMsg);
        return null;
    }
    if (ctx.guard.check()) |ex| {
        err_out.* = try ctx.guard.formatExhaustion(ex);
        return null;
    }
    var sig = journal.signature(prompt, model);
    sig = std.hash.Wyhash.hash(sig, task_id);
    if (ctx.j.lookup(node_key, sig)) |c| {
        const c_var = c;
        if (c_var.history) |h| alloc.free(h);
        ctx.guard.record(phase, c_var.input_tokens, c_var.output_tokens);
        emit(ctx.opts, .task_done, phase, task_id, "cache hit");
        return c_var.output;
    }

    emit(ctx.opts, .task_start, phase, task_id, model);
    var outcome = ctx.deps.worker_fn(ctx.deps.worker_ctx, alloc, .{
        .id = task_id,
        .prompt = prompt,
        .model = model,
        .profile = profile,
        .phase = phase,
    }) catch |err| TaskOutcome{
        .success = false,
        .output = try std.fmt.allocPrint(alloc, "worker error: {s}", .{@errorName(err)}),
    };
    ctx.recordTokens(phase, outcome.input_tokens, outcome.output_tokens);
    defer outcome.deinit(alloc);

    if (!outcome.success or isStopped(ctx.opts.stop_flag)) {
        err_out.* = try alloc.dupe(u8, if (isStopped(ctx.opts.stop_flag)) AbortMsg else outcome.output);
        emit(ctx.opts, .task_failed, phase, task_id, "failed");
        return null;
    }
    try ctx.j.recordSuccess(node_key, sig, phase, outcome.output, outcome.input_tokens, outcome.output_tokens);
    emit(ctx.opts, .task_done, phase, task_id, "done");
    return try alloc.dupe(u8, outcome.output);
}

fn runVerifyStep(ctx: *ExecCtx, max_concurrency: usize, si: usize, step: StepDef, prev_agg: []const u8) !StepRunResult {
    const alloc = ctx.alloc;
    const phase = step.title;
    if (isStopped(ctx.opts.stop_flag)) {
        emit(ctx.opts, .skipped, phase, step.id, "aborted");
        return .{ .failed = try alloc.dupe(u8, AbortMsg) };
    }
    if (ctx.guard.check()) |ex| {
        return .{ .failed = try ctx.guard.formatExhaustion(ex) };
    }

    emit(ctx.opts, .step_start, phase, step.id, "verify");
    const goal = try substitutePrompt(alloc, step.prompt.?, prev_agg);
    defer alloc.free(goal);
    const target_tmpl = step.target orelse "{{prev}}";
    var draft = try substituteTokens(alloc, target_tmpl, &.{
        .{ .key = "prev", .val = prev_agg },
        .{ .key = "results", .val = prev_agg },
    });
    defer alloc.free(draft);

    var round: usize = 0;
    while (true) {
        const n_rev = step.reviewers.len;
        const r_prompts = try alloc.alloc([]u8, n_rev);
        defer {
            for (r_prompts) |p| alloc.free(p);
            alloc.free(r_prompts);
        }
        const r_nodes = try alloc.alloc([]u8, n_rev);
        defer {
            for (r_nodes) |k| alloc.free(k);
            alloc.free(r_nodes);
        }
        const r_specs = try alloc.alloc(TaskSpec, n_rev);
        defer alloc.free(r_specs);
        const r_sigs = try alloc.alloc(u64, n_rev);
        defer alloc.free(r_sigs);
        const r_results = try alloc.alloc(?TaskOutcome, n_rev);
        defer {
            for (r_results) |*r| if (r.*) |*out| out.deinit(alloc);
            alloc.free(r_results);
        }
        const r_cached = try alloc.alloc(bool, n_rev);
        defer alloc.free(r_cached);

        for (0..n_rev) |i| {
            r_results[i] = null;
            r_cached[i] = false;
        }

        for (step.reviewers, 0..) |rev, ri| {
            const base_p = try substituteTokens(alloc, rev.prompt, &.{
                .{ .key = "target", .val = draft },
                .{ .key = "prev", .val = draft },
                .{ .key = "results", .val = draft },
            });
            defer alloc.free(base_p);
            r_prompts[ri] = try std.fmt.allocPrint(alloc, "{s}\n\n## Quality rubric / goal\n{s}", .{ base_p, goal });
            r_nodes[ri] = try std.fmt.allocPrint(alloc, "s{d}:v{d}:r{d}:{s}", .{ si, round, ri, rev.id });
            r_specs[ri] = .{
                .id = rev.id,
                .prompt = r_prompts[ri],
                .model = ctx.resolvedModel(rev.model),
                .profile = step.profile,
                .phase = phase,
            };
            r_sigs[ri] = journal.signature(r_prompts[ri], r_specs[ri].model.?);
        }

        var n_uncached: usize = 0;
        for (0..n_rev) |i| {
            if (ctx.j.lookup(r_nodes[i], r_sigs[i])) |c| {
                r_results[i] = TaskOutcome{
                    .success = true,
                    .output = c.output,
                    .input_tokens = c.input_tokens,
                    .output_tokens = c.output_tokens,
                    .history = c.history,
                };
                r_cached[i] = true;
                ctx.guard.record(phase, c.input_tokens, c.output_tokens);
            } else {
                n_uncached += 1;
            }
        }

        if (n_uncached > 0) {
            var shared = WorkerShared{
                .ctx = ctx,
                .specs = r_specs,
                .from_cache = r_cached,
                .results = r_results,
                .next_idx = std.atomic.Value(usize).init(0),
            };
            try spawnAndJoinWorkers(ctx, &shared, max_concurrency, n_uncached);

            const stopped_now = isStopped(ctx.opts.stop_flag);
            for (0..n_rev) |i| {
                if (r_cached[i]) continue;
                if (r_results[i]) |*out| {
                    addPhaseOnly(ctx.guard, phase, out.input_tokens + out.output_tokens);
                    _ = ctx.total_in.fetchAdd(out.input_tokens, .monotonic);
                    _ = ctx.total_out.fetchAdd(out.output_tokens, .monotonic);
                    if (out.success and !stopped_now) {
                        try ctx.j.recordSuccess(r_nodes[i], r_sigs[i], phase, out.output, out.input_tokens, out.output_tokens);
                    }
                }
            }
        }

        // Aggregate verdicts deterministically in reviewer order.
        var pass_count: usize = 0;
        var undecided_count: usize = 0;
        var feedback = std.ArrayList(u8).empty;
        defer feedback.deinit(alloc);
        for (0..n_rev) |ri| {
            if (r_results[ri]) |out| {
                const verdict: ?bool = if (out.success) parseVerdict(out.output) else null;
                if (verdict) |v| {
                    if (v) {
                        pass_count += 1;
                        emit(ctx.opts, .task_done, phase, step.reviewers[ri].id, "VERDICT: PASS");
                    } else {
                        try feedback.print(alloc, "- {s} [FAIL]: {s}\n\n", .{ step.reviewers[ri].id, out.output });
                        emit(ctx.opts, .task_done, phase, step.reviewers[ri].id, "VERDICT: FAIL (request rework)");
                    }
                } else {
                    undecided_count += 1;
                    try feedback.print(alloc, "- {s} [UNDECIDED/no verdict]: {s}\n\n", .{ step.reviewers[ri].id, out.output });
                    emit(ctx.opts, .task_failed, phase, step.reviewers[ri].id, "undecided");
                }
            } else {
                undecided_count += 1;
                try feedback.print(alloc, "- {s} [NOT RUN]: reviewer did not complete\n\n", .{step.reviewers[ri].id});
            }
        }

        const pass_fraction = @as(f64, @floatFromInt(pass_count)) / @as(f64, @floatFromInt(n_rev));
        const passed = (undecided_count == 0 and pass_fraction + 1e-9 >= step.threshold);

        if (isStopped(ctx.opts.stop_flag)) {
            return .{ .failed = try alloc.dupe(u8, AbortMsg) };
        }
        if (ctx.guard.check()) |ex| {
            return .{ .failed = try ctx.guard.formatExhaustion(ex) };
        }

        if (passed) {
            var label_buf: [64]u8 = undefined;
            const detail = std.fmt.bufPrint(&label_buf, "passed round {d} ({d}/{d})", .{ round + 1, pass_count, n_rev }) catch "passed";
            emit(ctx.opts, .step_done, phase, step.id, detail);
            return .{ .ok = try alloc.dupe(u8, draft) };
        }

        if (round >= step.max_rework) {
            if (step.strict) {
                return .{ .failed = try std.fmt.allocPrint(alloc, "Verify gate '{s}' failed after {d} rework rounds ({d}/{d} PASS).\nFeedback:\n{s}", .{ step.title, step.max_rework, pass_count, n_rev, feedback.items }) };
            }
            emit(ctx.opts, .step_done, phase, step.id, "max_rework reached (returning best draft)");
            return .{ .ok = try alloc.dupe(u8, draft) };
        }

        // Rework round: run reviser with aggregated feedback.
        const rev_prompt = if (step.revise_prompt) |rp|
            try substituteTokens(alloc, rp, &.{
                .{ .key = "goal", .val = goal },
                .{ .key = "draft", .val = draft },
                .{ .key = "feedback", .val = feedback.items },
                .{ .key = "prev", .val = draft },
                .{ .key = "results", .val = draft },
            })
        else
            try std.fmt.allocPrint(alloc, "You are the reviser for the following goal:\n{s}\n\nCurrent draft:\n{s}\n\nReviewer feedback to address:\n{s}\nProduce the complete revised deliverable only, without meta-commentary.", .{ goal, draft, feedback.items });
        defer alloc.free(rev_prompt);

        const rev_key = try std.fmt.allocPrint(alloc, "s{d}:v{d}:reviser", .{ si, round });
        defer alloc.free(rev_key);
        var call_err: ?[]u8 = null;
        defer if (call_err) |e| alloc.free(e);
        const new_draft_opt = try runMainThreadCall(ctx, rev_key, rev_prompt, ctx.resolvedModel(step.revise_model orelse step.model), step.profile, "reviser", phase, &call_err);
        if (new_draft_opt) |nd| {
            alloc.free(draft);
            draft = nd;
        } else {
            return .{ .failed = try alloc.dupe(u8, call_err orelse "verify reviser failed") };
        }

        round += 1;
    }
}

// ═══════════════════════════════════════════════════════════════════════
// Human step (interactive HITL, journaled)
// ═══════════════════════════════════════════════════════════════════════

fn runHumanStep(ctx: *ExecCtx, si: usize, step: StepDef, prev_agg: []const u8) !StepRunResult {
    const alloc = ctx.alloc;
    const phase = step.title;
    if (isStopped(ctx.opts.stop_flag)) {
        emit(ctx.opts, .skipped, phase, step.id, "aborted");
        return .{ .failed = try alloc.dupe(u8, AbortMsg) };
    }
    const question = try substitutePrompt(alloc, step.prompt.?, prev_agg);
    defer alloc.free(question);

    const node_key = try std.fmt.allocPrint(alloc, "s{d}:h:{s}", .{ si, step.id });
    defer alloc.free(node_key);
    const sig = journal.signature(question, "human");

    if (ctx.j.lookup(node_key, sig)) |c| {
        const c_var = c;
        if (c_var.history) |h| alloc.free(h);
        emit(ctx.opts, .step_start, phase, step.id, "human");
        emit(ctx.opts, .task_done, phase, step.id, "answered (cache hit)");
        return .{ .ok = c_var.output };
    }

    emit(ctx.opts, .step_start, phase, step.id, "human");
    emit(ctx.opts, .task_start, phase, step.id, "waiting for user input");

    const handler = ctx.opts.human_handler orelse {
        emit(ctx.opts, .skipped, phase, step.id, "no human handler");
        return .{ .failed = try std.fmt.allocPrint(alloc, "Human step '{s}' requires interactive user input, but no human handler is available (non-interactive mode). Run this plan in the interactive shell or remove the human step.", .{step.id}) };
    };

    const ans_opt = handler(ctx.opts.human_ctx, question, alloc) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(alloc, "Human step '{s}' input failed: {s}", .{ step.id, @errorName(err) }) };
    };
    const answer = ans_opt orelse {
        return .{ .failed = try std.fmt.allocPrint(alloc, "Human step '{s}' was cancelled (no input provided)", .{step.id}) };
    };
    defer alloc.free(answer);

    if (isStopped(ctx.opts.stop_flag)) {
        return .{ .failed = try alloc.dupe(u8, AbortMsg) };
    }
    try ctx.j.recordSuccess(node_key, sig, phase, answer, 0, 0);
    emit(ctx.opts, .task_done, phase, step.id, "answered");
    return .{ .ok = try alloc.dupe(u8, answer) };
}

// ═══════════════════════════════════════════════════════════════════════
// Entry point
// ═══════════════════════════════════════════════════════════════════════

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
    defer {
        for (plan.steps) |*s| s.freeOwned(alloc);
        alloc.free(plan.steps);
    }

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

    var ectx = ExecCtx{
        .io = io,
        .alloc = alloc,
        .j = &j,
        .guard = &guard,
        .opts = opts,
        .deps = deps,
        .plan_model = plan.model,
        .sessions = std.StringHashMap(*SessionSlot).init(alloc),
    };
    defer ectx.deinit();

    // Pre-populate all session slots on the main thread before any workers run.
    for (plan.steps) |step| {
        switch (step.kind) {
            .agent, .parallel => {
                for (step.tasks) |td| {
                    if (td.session) |label| _ = try ectx.getOrCreateSlot(label);
                }
            },
            else => {},
        }
    }

    const steps_total = plan.steps.len;
    var steps_completed: usize = 0;

    var prev_agg: []u8 = try alloc.dupe(u8, "");
    defer alloc.free(prev_agg);

    for (plan.steps, 0..) |step, si| {
        const res = switch (step.kind) {
            .agent, .parallel => try runAgentOrParallelStep(&ectx, plan.max_concurrency, si, step, prev_agg),
            .pipeline => try runPipelineStep(&ectx, plan.max_concurrency, si, step, prev_agg),
            .verify => try runVerifyStep(&ectx, plan.max_concurrency, si, step, prev_agg),
            .human => try runHumanStep(&ectx, si, step, prev_agg),
        };
        switch (res) {
            .ok => |agg| {
                alloc.free(prev_agg);
                prev_agg = agg;
                steps_completed += 1;
                emit(opts, .step_done, step.title, step.id, "done");
            },
            .failed => |msg| {
                defer alloc.free(msg);
                return runFail(
                    alloc,
                    run_id_str,
                    steps_completed,
                    steps_total,
                    j.cache_hits, // all journal access for agent/parallel joined; pipeline/verify done here
                    ectx.total_in.load(.monotonic),
                    ectx.total_out.load(.monotonic),
                    msg,
                );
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
        .input_tokens = ectx.total_in.load(.monotonic),
        .output_tokens = ectx.total_out.load(.monotonic),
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

// ═══════════════════════════════════════════════════════════════════════
// New-kind tests: pipeline, verify, human, session
// ═══════════════════════════════════════════════════════════════════════

test "substituteTokens handles multiple keys without rescanning replacements" {
    const alloc = std.testing.allocator;
    const out = try substituteTokens(alloc, "{{item}}|{{prev}}|{{unknown}}|{{item}}", &.{
        .{ .key = "item", .val = "A-{{prev}}" },
        .{ .key = "prev", .val = "P" },
    });
    defer alloc.free(out);
    try std.testing.expectEqualStrings("A-{{prev}}|P|{{unknown}}|A-{{prev}}", out);
}

test "plan validation rejects malformed pipeline verify human and session fields with zero calls" {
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
    const cases = [_][]const u8{
        "{\"steps\":[{\"kind\":\"pipeline\",\"title\":\"p\",\"items\":[],\"stages\":[{\"id\":\"s\",\"prompt\":\"x\"}]}]}",
        "{\"steps\":[{\"kind\":\"pipeline\",\"title\":\"p\",\"items\":[\"a\"],\"stages\":[]}]}",
        "{\"steps\":[{\"kind\":\"pipeline\",\"title\":\"p\",\"items\":[\"a\"],\"stages\":[{\"id\":\"s\",\"prompt\":\"1\"},{\"id\":\"s\",\"prompt\":\"2\"}]}]}",
        "{\"steps\":[{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"rubric\",\"reviewers\":[]}]}",
        "{\"steps\":[{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"rubric\",\"reviewers\":[{\"id\":\"r\",\"prompt\":\"p\"},{\"id\":\"r\",\"prompt\":\"q\"}]}]}",
        "{\"steps\":[{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"rubric\",\"threshold\":1.5,\"reviewers\":[{\"id\":\"r\",\"prompt\":\"p\"}]}]}",
        "{\"steps\":[{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"rubric\",\"max_rework\":6,\"reviewers\":[{\"id\":\"r\",\"prompt\":\"p\"}]}]}",
        "{\"steps\":[{\"kind\":\"human\",\"id\":\"h\",\"prompt\":\"\"}]}",
        "{\"steps\":[{\"kind\":\"human\",\"prompt\":\"hi\"}]}",
        "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"session\":\"\",\"prompt\":\"x\"}]}",
    };
    for (cases) |cj| {
        var s = try runWorkflow(alloc, io, cj, .{ .state_dir = dir, .run_id = "val2" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
        defer s.deinit(alloc);
        try std.testing.expect(!s.success);
        try std.testing.expect(s.error_msg != null and std.mem.indexOf(u8, s.error_msg.?, "Plan invalid") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), m.callCount());
}

const PipeMock = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    events: std.ArrayList(struct { label: []u8, start_ms: i64, end_ms: i64 }) = .empty,
    t0: i64,
    fail_item: ?[]const u8 = null,

    fn deinit(self: *PipeMock) void {
        for (self.events.items) |e| self.alloc.free(e.label);
        self.events.deinit(self.alloc);
    }

    fn nowRel(self: *PipeMock) i64 {
        return std.Io.Clock.awake.now(self.io).toMilliseconds() - self.t0;
    }
};

fn pipeWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const pm: *PipeMock = @ptrCast(@alignCast(ctx_ptr.?));
    const start_ms = pm.nowRel();
    // Stage 1 prompt has "S1::" marker. Slow item sleeps 250ms in stage 1 only.
    if (std.mem.startsWith(u8, task.prompt, "S1::") and std.mem.indexOf(u8, task.prompt, "slow-item") != null) {
        sleepMs(pm.io, 250);
    } else {
        sleepMs(pm.io, 15);
    }
    const end_ms = pm.nowRel();

    pm.mutex.lockUncancelable(pm.io);
    const lbl = try alloc.dupe(u8, task.prompt);
    pm.events.append(pm.alloc, .{ .label = lbl, .start_ms = start_ms, .end_ms = end_ms }) catch {};
    pm.mutex.unlock(pm.io);

    if (pm.fail_item) |fid| {
        if (std.mem.indexOf(u8, task.prompt, fid) != null) {
            return .{ .success = false, .output = try alloc.dupe(u8, "item boom"), .input_tokens = 5, .output_tokens = 5 };
        }
    }
    const out = try std.fmt.allocPrint(alloc, "res({s})", .{task.prompt});
    return .{ .success = true, .output = out, .input_tokens = 10, .output_tokens = 10 };
}

test "pipeline item B reaches stage 2 before slow item A finishes stage 1 (no barrier)" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var pm = PipeMock{ .io = io, .alloc = alloc, .t0 = std.Io.Clock.awake.now(io).toMilliseconds() };
    defer pm.deinit();

    const plan =
        \\{"max_concurrency":2,"steps":[
        \\  {"kind":"pipeline","title":"pipe","items":["slow-item","fast-item"],"stages":[
        \\    {"id":"s1","prompt":"S1::{{item}}"},
        \\    {"id":"s2","prompt":"S2::{{item}}::{{prev}}"}
        \\  ]}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "pipe-nobarrier" }, .{ .worker_fn = pipeWorker, .worker_ctx = &pm });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expect(std.mem.indexOf(u8, s.final_output, "### slow-item") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.final_output, "### fast-item") != null);

    var slow_s1_end: i64 = -1;
    var fast_s2_end: i64 = -1;
    for (pm.events.items) |e| {
        if (std.mem.eql(u8, e.label, "S1::slow-item")) slow_s1_end = e.end_ms;
        if (std.mem.startsWith(u8, e.label, "S2::fast-item")) fast_s2_end = e.end_ms;
    }
    try std.testing.expect(slow_s1_end > 0 and fast_s2_end > 0);
    try std.testing.expect(fast_s2_end < slow_s1_end);
}

test "pipeline failure isolation skips failed item and downstream receives only good item" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var pm = PipeMock{ .io = io, .alloc = alloc, .t0 = std.Io.Clock.awake.now(io).toMilliseconds(), .fail_item = "bad-item" };
    defer pm.deinit();

    const plan =
        \\{"max_concurrency":2,"steps":[
        \\  {"kind":"pipeline","title":"pipe","compact":true,"items":["good-item","bad-item"],"stages":[
        \\    {"id":"s1","prompt":"S1::{{item}}"}
        \\  ]},
        \\  {"kind":"agent","id":"sum","prompt":"Combine:\n{{results}}"}
        \\]}
    ;
    // mockWorker for downstream 'sum' would need same ctx type -> use pipeWorker for all (works fine).
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "pipe-iso" }, .{ .worker_fn = pipeWorker, .worker_ctx = &pm });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqual(@as(usize, 2), s.steps_completed);
    try std.testing.expect(std.mem.indexOf(u8, s.final_output, "good-item") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.final_output, "bad-item") == null);
}

const VerifyMock = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    r1_calls: usize = 0,
    r2_calls: usize = 0,
    revise_calls: usize = 0,
    pass_from_call: usize = 2, // reviewers PASS starting from their Nth call (1-indexed)
    omit_verdict: bool = false,
};

fn verifyWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const vm: *VerifyMock = @ptrCast(@alignCast(ctx_ptr.?));
    vm.mutex.lockUncancelable(vm.io);
    defer vm.mutex.unlock(vm.io);

    if (std.mem.eql(u8, task.id, "reviser")) {
        vm.revise_calls += 1;
        try std.testing.expect(std.mem.indexOf(u8, task.prompt, "Reviewer feedback") != null);
        return .{ .success = true, .output = try alloc.dupe(u8, "IMPROVED DRAFT v2"), .input_tokens = 10, .output_tokens = 10 };
    }
    if (std.mem.eql(u8, task.id, "r1")) vm.r1_calls += 1;
    if (std.mem.eql(u8, task.id, "r2")) vm.r2_calls += 1;
    const my_call = if (std.mem.eql(u8, task.id, "r1")) vm.r1_calls else vm.r2_calls;

    const text: []const u8 = if (vm.omit_verdict)
        "I have some vague thoughts with no verdict at all."
    else if (my_call < vm.pass_from_call)
        "Found issues that must be fixed.\nVERDICT: FAIL"
    else
        "Looks solid now.\nVERDICT: PASS";

    return .{ .success = true, .output = try alloc.dupe(u8, text), .input_tokens = 10, .output_tokens = 10 };
}

test "parseVerdict handles bold, case-insensitive, last-line fallback, and undecided" {
    try std.testing.expectEqual(@as(?bool, true), parseVerdict("Analysis...\n**VERDICT: PASS**"));
    try std.testing.expectEqual(@as(?bool, false), parseVerdict("analysis\nverdict: fail"));
    try std.testing.expectEqual(@as(?bool, true), parseVerdict("All good\nPASS"));
    try std.testing.expectEqual(@as(?bool, false), parseVerdict("Bad\nFAIL"));
    try std.testing.expectEqual(@as(?bool, null), parseVerdict("I am unsure and provide no verdict."));
    try std.testing.expectEqual(@as(?bool, null), parseVerdict(""));
}

test "verify passes immediately when reviewers return PASS and runs no reviser" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var vm = VerifyMock{ .io = io, .alloc = alloc, .pass_from_call = 1 };
    const plan =
        \\{"steps":[
        \\  {"kind":"agent","id":"d","prompt":"draft"},
        \\  {"kind":"verify","title":"gate","prompt":"Be good","reviewers":[
        \\    {"id":"r1","prompt":"Review {{target}}"},
        \\    {"id":"r2","prompt":"Review {{target}}"}
        \\  ],"max_rework":2}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "v-pass1" }, .{ .worker_fn = struct {
        fn w(ctx: ?*anyopaque, a: std.mem.Allocator, t: TaskSpec) anyerror!TaskOutcome {
            if (std.mem.eql(u8, t.id, "d")) return .{ .success = true, .output = try a.dupe(u8, "DRAFT0"), .input_tokens = 5, .output_tokens = 5 };
            return verifyWorker(ctx, a, t);
        }
    }.w, .worker_ctx = &vm });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqualStrings("DRAFT0", s.final_output);
    try std.testing.expectEqual(@as(usize, 0), vm.revise_calls);
    try std.testing.expectEqual(@as(usize, 1), vm.r1_calls);
}

test "verify reworks with feedback on FAIL then passes, and undecided never passes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var vm = VerifyMock{ .io = io, .alloc = alloc, .pass_from_call = 2 };
    const plan =
        \\{"steps":[
        \\  {"kind":"verify","title":"gate","prompt":"Goal X","target":"INITIAL DRAFT","reviewers":[
        \\    {"id":"r1","prompt":"Review {{target}}"},
        \\    {"id":"r2","prompt":"Review {{target}}"}
        \\  ],"threshold":1.0,"max_rework":3}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "v-rework" }, .{ .worker_fn = verifyWorker, .worker_ctx = &vm });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqualStrings("IMPROVED DRAFT v2", s.final_output);
    try std.testing.expectEqual(@as(usize, 1), vm.revise_calls);
    try std.testing.expectEqual(@as(usize, 2), vm.r1_calls);

    // Undecided reviewer with strict=true and max_rework=0 must fail the run, never pass.
    var vm2 = VerifyMock{ .io = io, .alloc = alloc, .omit_verdict = true };
    const plan2 =
        \\{"steps":[{"kind":"verify","title":"gate2","prompt":"Goal","reviewers":[{"id":"r1","prompt":"Review {{target}}"}],"strict":true,"max_rework":0}]}
    ;
    var s2 = try runWorkflow(alloc, io, plan2, .{ .state_dir = dir, .run_id = "v-undecided" }, .{ .worker_fn = verifyWorker, .worker_ctx = &vm2 });
    defer s2.deinit(alloc);
    try std.testing.expect(!s2.success);
    try std.testing.expect(s2.error_msg != null and std.mem.indexOf(u8, s2.error_msg.?, "UNDECIDED") != null);
}

const SessionMock = struct {
    mutex: std.Io.Mutex = .init,
    io: std.Io,
    calls: usize = 0,
    turn2_saw_turn1: bool = false,
};

fn sessionWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const sm: *SessionMock = @ptrCast(@alignCast(ctx_ptr.?));
    sm.mutex.lockUncancelable(sm.io);
    defer sm.mutex.unlock(sm.io);
    sm.calls += 1;
    if (task.history) |h| {
        if (std.mem.indexOf(u8, h, "ANSWER-TURN-1") != null) sm.turn2_saw_turn1 = true;
    }
    const out_text = if (sm.calls == 1) "ANSWER-TURN-1" else "ANSWER-TURN-2";
    const out = try alloc.dupe(u8, out_text);
    const hist = try std.fmt.allocPrint(alloc, "[{{\"role\":\"user\",\"content\":\"{s}\"}},{{\"role\":\"assistant\",\"content\":\"{s}\"}}]", .{ task.prompt, out_text });
    return .{ .success = true, .output = out, .history = hist, .input_tokens = 12, .output_tokens = 8 };
}

test "session reuses prior turn history across steps and replays cleanly from journal cache" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var sm = SessionMock{ .io = io };
    const plan =
        \\{"steps":[
        \\  {"kind":"agent","id":"t1","prompt":"first question","session":"writer"},
        \\  {"kind":"agent","id":"t2","prompt":"follow-up question","session":"writer"}
        \\]}
    ;
    var s1 = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "sess-run" }, .{ .worker_fn = sessionWorker, .worker_ctx = &sm });
    defer s1.deinit(alloc);
    try std.testing.expect(s1.success);
    try std.testing.expectEqual(@as(usize, 2), sm.calls);
    try std.testing.expect(sm.turn2_saw_turn1);
    try std.testing.expectEqualStrings("ANSWER-TURN-2", s1.final_output);

    // Resume identical plan: zero worker calls, both from journal cache.
    var sm2 = SessionMock{ .io = io };
    var s2 = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "sess-run" }, .{ .worker_fn = sessionWorker, .worker_ctx = &sm2 });
    defer s2.deinit(alloc);
    try std.testing.expect(s2.success);
    try std.testing.expectEqual(@as(usize, 0), sm2.calls);
    try std.testing.expectEqual(@as(usize, 2), s2.cache_hits);
    try std.testing.expectEqualStrings("ANSWER-TURN-2", s2.final_output);
}

const HumanMock = struct {
    calls: usize = 0,
};

fn fakeHuman(ctx_ptr: ?*anyopaque, question: []const u8, alloc: std.mem.Allocator) anyerror!?[]u8 {
    const hm: *HumanMock = @ptrCast(@alignCast(ctx_ptr.?));
    hm.calls += 1;
    try std.testing.expect(std.mem.indexOf(u8, question, "Approve this?") != null and std.mem.indexOf(u8, question, "OUT[d:") != null);
    return try alloc.dupe(u8, "approved by human");
}

test "human step invokes handler once then replays from journal, and fails clearly without handler" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    const plan =
        \\{"steps":[
        \\  {"kind":"agent","id":"d","prompt":"draft"},
        \\  {"kind":"human","id":"approve","prompt":"Approve this?\n{{prev}}"},
        \\  {"kind":"agent","id":"final","prompt":"Final based on {{prev}}"}
        \\]}
    ;
    var m = makeMock(io, alloc);
    defer {
        freeMockModels(&m);
        m.deinit();
    }
    var hm = HumanMock{};
    var s1 = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "human-1", .human_handler = fakeHuman, .human_ctx = &hm }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
    defer s1.deinit(alloc);
    try std.testing.expect(s1.success);
    try std.testing.expectEqual(@as(usize, 1), hm.calls);

    // Resume: handler not called again.
    var hm2 = HumanMock{};
    var m2 = makeMock(io, alloc);
    defer {
        freeMockModels(&m2);
        m2.deinit();
    }
    var s2 = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "human-1", .human_handler = fakeHuman, .human_ctx = &hm2 }, .{ .worker_fn = mockWorker, .worker_ctx = &m2 });
    defer s2.deinit(alloc);
    try std.testing.expect(s2.success);
    try std.testing.expectEqual(@as(usize, 0), hm2.calls);
    try std.testing.expectEqual(@as(usize, 0), m2.callCount());

    // Non-interactive (no handler): fails cleanly with helpful error.
    var s3 = try runWorkflow(alloc, io, "{\"steps\":[{\"kind\":\"human\",\"id\":\"ask\",\"prompt\":\"OK?\"}]}", .{ .state_dir = dir, .run_id = "human-ni" }, .{ .worker_fn = mockWorker, .worker_ctx = &m2 });
    defer s3.deinit(alloc);
    try std.testing.expect(!s3.success);
    try std.testing.expect(s3.error_msg != null and std.mem.indexOf(u8, s3.error_msg.?, "interactive") != null);
}


test "plan validation rejects invalid session_max_messages revise_model and stage profile with zero calls" {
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
    const cases = [_]struct { json: []const u8, field: []const u8 }{
        .{ .json = "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"x\",\"session_max_messages\":-1}]}", .field = "session_max_messages" },
        .{ .json = "{\"steps\":[{\"kind\":\"agent\",\"id\":\"a\",\"prompt\":\"x\",\"session_max_messages\":\"x\"}]}", .field = "session_max_messages" },
        .{ .json = "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"p\",\"tasks\":[{\"id\":\"t\",\"prompt\":\"x\",\"session_max_messages\":2001}]}]}", .field = "session_max_messages" },
        .{ .json = "{\"steps\":[{\"kind\":\"parallel\",\"title\":\"p\",\"tasks\":[{\"id\":\"t\",\"prompt\":\"x\",\"session_max_messages\":null}]}]}", .field = "session_max_messages" },
        .{ .json = "{\"steps\":[{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"r\",\"revise_model\":\"\",\"reviewers\":[{\"id\":\"r\",\"prompt\":\"p\"}]}]}", .field = "revise_model" },
        .{ .json = "{\"steps\":[{\"kind\":\"verify\",\"title\":\"v\",\"prompt\":\"r\",\"revise_model\":42,\"reviewers\":[{\"id\":\"r\",\"prompt\":\"p\"}]}]}", .field = "revise_model" },
        .{ .json = "{\"steps\":[{\"kind\":\"pipeline\",\"title\":\"p\",\"profile\":\"step-p\",\"items\":[\"x\"],\"stages\":[{\"id\":\"s\",\"prompt\":\"p\",\"profile\":\"\"}]}]}", .field = "profile" },
        .{ .json = "{\"steps\":[{\"kind\":\"pipeline\",\"title\":\"p\",\"items\":[\"x\"],\"stages\":[{\"id\":\"s\",\"prompt\":\"p\",\"profile\":null}]}]}", .field = "profile" },
    };
    for (cases) |c| {
        var s = try runWorkflow(alloc, io, c.json, .{ .state_dir = dir, .run_id = "smm-val" }, .{ .worker_fn = mockWorker, .worker_ctx = &m });
        defer s.deinit(alloc);
        try std.testing.expect(!s.success);
        try std.testing.expect(s.error_msg != null);
        try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, "Plan invalid") != null);
        try std.testing.expect(std.mem.indexOf(u8, s.error_msg.?, c.field) != null);
    }
    try std.testing.expectEqual(@as(usize, 0), m.callCount());
}

const ParallelSessionMock = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    sleep_ms: u64 = 100,
    turns_a: usize = 0,
    turns_b: usize = 0,
    active_a: usize = 0,
    max_active_a: usize = 0,
    active_total: usize = 0,
    max_active_total: usize = 0,
    inconsistent_history: bool = false,
};

fn parallelSessionWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const m: *ParallelSessionMock = @ptrCast(@alignCast(ctx_ptr.?));
    m.mutex.lockUncancelable(m.io);
    const label = task.session orelse "";
    const is_a = std.mem.eql(u8, label, "A");
    const prev_turn = if (is_a) m.turns_a else m.turns_b;
    if (prev_turn == 0) {
        if (task.history != null) m.inconsistent_history = true;
    } else {
        var marker_buf: [32]u8 = undefined;
        const marker = std.fmt.bufPrint(&marker_buf, "\"turn\":{d}", .{prev_turn}) catch "";
        if (task.history == null or std.mem.indexOf(u8, task.history.?, marker) == null) {
            m.inconsistent_history = true;
        }
    }
    m.active_total += 1;
    if (m.active_total > m.max_active_total) m.max_active_total = m.active_total;
    if (is_a) {
        m.active_a += 1;
        if (m.active_a > m.max_active_a) m.max_active_a = m.active_a;
    }
    m.mutex.unlock(m.io);

    sleepMs(m.io, m.sleep_ms);

    m.mutex.lockUncancelable(m.io);
    if (is_a) {
        m.turns_a += 1;
        m.active_a -= 1;
    } else {
        m.turns_b += 1;
    }
    const next_turn = if (is_a) m.turns_a else m.turns_b;
    m.active_total -= 1;
    m.mutex.unlock(m.io);

    const out = try alloc.dupe(u8, "ok");
    errdefer alloc.free(out);
    const hist = try std.fmt.allocPrint(alloc, "[{{\"turn\":{d}}}]", .{next_turn});
    return .{ .success = true, .output = out, .history = hist, .input_tokens = 5, .output_tokens = 5 };
}

test "different session labels run concurrently while same session label serializes with sequential history" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var conc_m = ParallelSessionMock{ .io = io, .sleep_ms = 150 };
    const conc_plan =
        \\{"max_concurrency":2,"steps":[{"kind":"parallel","title":"conc","tasks":[
        \\  {"id":"a1","prompt":"p1","session":"A"},
        \\  {"id":"b1","prompt":"p2","session":"B"}
        \\]}]}
    ;
    const t0 = std.Io.Clock.awake.now(io);
    var s1 = try runWorkflow(alloc, io, conc_plan, .{ .state_dir = dir, .run_id = "sess-conc" }, .{ .worker_fn = parallelSessionWorker, .worker_ctx = &conc_m });
    const conc_ms = t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    defer s1.deinit(alloc);
    try std.testing.expect(s1.success);
    try std.testing.expect(conc_ms < 270);
    try std.testing.expect(conc_m.max_active_total >= 2);
    try std.testing.expect(!conc_m.inconsistent_history);

    var ser_m = ParallelSessionMock{ .io = io, .sleep_ms = 100 };
    const ser_plan =
        \\{"max_concurrency":2,"steps":[{"kind":"parallel","title":"ser","tasks":[
        \\  {"id":"a1","prompt":"p1","session":"A"},
        \\  {"id":"a2","prompt":"p2","session":"A"}
        \\]}]}
    ;
    const t1 = std.Io.Clock.awake.now(io);
    var s2 = try runWorkflow(alloc, io, ser_plan, .{ .state_dir = dir, .run_id = "sess-ser" }, .{ .worker_fn = parallelSessionWorker, .worker_ctx = &ser_m });
    const ser_ms = t1.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    defer s2.deinit(alloc);
    try std.testing.expect(s2.success);
    try std.testing.expect(ser_ms >= 190);
    try std.testing.expectEqual(@as(usize, 1), ser_m.max_active_a);
    try std.testing.expectEqual(@as(usize, 2), ser_m.turns_a);
    try std.testing.expect(!ser_m.inconsistent_history);
}

const MaxMsgMock = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    seen: [4]usize = .{ 0, 0, 0, 0 },
    count: usize = 0,
};

fn maxMsgWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const m: *MaxMsgMock = @ptrCast(@alignCast(ctx_ptr.?));
    m.mutex.lockUncancelable(m.io);
    if (m.count < m.seen.len) {
        m.seen[m.count] = task.session_max_messages;
        m.count += 1;
    }
    m.mutex.unlock(m.io);
    return .{ .success = true, .output = try alloc.dupe(u8, "ok"), .input_tokens = 1, .output_tokens = 1 };
}

test "session_max_messages is forwarded into TaskSpec for agent and parallel steps" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var m = MaxMsgMock{ .io = io };
    const plan =
        \\{"max_concurrency":1,"steps":[
        \\  {"kind":"agent","id":"a","prompt":"x","session":"S","session_max_messages":42},
        \\  {"kind":"parallel","title":"p","tasks":[
        \\    {"id":"t1","prompt":"1","session":"S","session_max_messages":77},
        \\    {"id":"t2","prompt":"2","session":"S"}
        \\  ]}
        \\]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "smm-forward" }, .{ .worker_fn = maxMsgWorker, .worker_ctx = &m });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqual(@as(usize, 3), m.count);
    try std.testing.expectEqual(@as(usize, 42), m.seen[0]);
    try std.testing.expectEqual(@as(usize, 77), m.seen[1]);
    try std.testing.expectEqual(@as(usize, 0), m.seen[2]);
}

const ReviseModelMock = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    alloc: std.mem.Allocator,
    revise_model_seen: ?[]u8 = null,
    revise_calls: usize = 0,
    r1_calls: usize = 0,

    fn deinit(self: *ReviseModelMock) void {
        if (self.revise_model_seen) |s| self.alloc.free(s);
    }
};

fn reviseModelWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const rm: *ReviseModelMock = @ptrCast(@alignCast(ctx_ptr.?));
    rm.mutex.lockUncancelable(rm.io);
    defer rm.mutex.unlock(rm.io);
    if (std.mem.eql(u8, task.id, "reviser")) {
        rm.revise_calls += 1;
        if (rm.revise_model_seen) |old| rm.alloc.free(old);
        rm.revise_model_seen = try rm.alloc.dupe(u8, task.model orelse "");
        return .{ .success = true, .output = try alloc.dupe(u8, "DRAFT V2"), .input_tokens = 5, .output_tokens = 5 };
    }
    rm.r1_calls += 1;
    const verdict: []const u8 = if (rm.r1_calls == 1) "VERDICT: FAIL" else "VERDICT: PASS";
    return .{ .success = true, .output = try alloc.dupe(u8, verdict), .input_tokens = 5, .output_tokens = 5 };
}

test "verify revise_model is used for reviser and parseVerdict accepts JSON verdicts" {
    try std.testing.expectEqual(@as(?bool, true), parseVerdict("{\"verdict\": \"pass\"}"));
    try std.testing.expectEqual(@as(?bool, false), parseVerdict("{\"verdict\": \"failed\"}"));
    try std.testing.expectEqual(@as(?bool, null), parseVerdict("{\"verdict\": \"maybe\"}"));
    try std.testing.expectEqual(@as(?bool, true), parseVerdict("  {\"verdict\":\"APPROVED\"}\n"));
    try std.testing.expectEqual(@as(?bool, false), parseVerdict("Result follows: {\"verdict\": \"rejected\"}"));

    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var rm = ReviseModelMock{ .io = io, .alloc = alloc };
    defer rm.deinit();
    const plan =
        \\{"steps":[{"kind":"verify","title":"gate","prompt":"rubric","model":"reviewer-model","revise_model":"custom-reviser-model",
        \\  "target":"INITIAL","reviewers":[{"id":"r1","prompt":"Review {{target}}"}],"max_rework":2}]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "rev-model" }, .{ .worker_fn = reviseModelWorker, .worker_ctx = &rm });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqualStrings("DRAFT V2", s.final_output);
    try std.testing.expectEqual(@as(usize, 1), rm.revise_calls);
    try std.testing.expect(rm.revise_model_seen != null and std.mem.eql(u8, rm.revise_model_seen.?, "custom-reviser-model"));
}

const StageProfileMock = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    alloc: std.mem.Allocator,
    profiles: std.ArrayList(?[]u8) = .empty,

    fn deinit(self: *StageProfileMock) void {
        for (self.profiles.items) |p| if (p) |s| self.alloc.free(s);
        self.profiles.deinit(self.alloc);
    }
};

fn stageProfileWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: TaskSpec) anyerror!TaskOutcome {
    const pm: *StageProfileMock = @ptrCast(@alignCast(ctx_ptr.?));
    const p_copy: ?[]u8 = if (task.profile) |p| try pm.alloc.dupe(u8, p) else null;
    pm.mutex.lockUncancelable(pm.io);
    pm.profiles.append(pm.alloc, p_copy) catch {
        pm.mutex.unlock(pm.io);
        if (p_copy) |pc| pm.alloc.free(pc);
        return error.OutOfMemory;
    };
    pm.mutex.unlock(pm.io);
    return .{ .success = true, .output = try alloc.dupe(u8, "stage-out"), .input_tokens = 1, .output_tokens = 1 };
}

test "pipeline stage profile overrides step profile in TaskSpec" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try makeTmpPath(io, &tmp, alloc);
    defer alloc.free(dir);

    var pm = StageProfileMock{ .io = io, .alloc = alloc };
    defer pm.deinit();
    const plan =
        \\{"steps":[{"kind":"pipeline","title":"pipe","profile":"step-prof","items":["item1"],"stages":[
        \\  {"id":"s1","prompt":"S1 {{item}}","profile":"stage-prof"},
        \\  {"id":"s2","prompt":"S2 {{prev}}"}
        \\]}]}
    ;
    var s = try runWorkflow(alloc, io, plan, .{ .state_dir = dir, .run_id = "stage-prof" }, .{ .worker_fn = stageProfileWorker, .worker_ctx = &pm });
    defer s.deinit(alloc);
    try std.testing.expect(s.success);
    try std.testing.expectEqual(@as(usize, 2), pm.profiles.items.len);
    try std.testing.expect(pm.profiles.items[0] != null and std.mem.eql(u8, pm.profiles.items[0].?, "stage-prof"));
    try std.testing.expect(pm.profiles.items[1] != null and std.mem.eql(u8, pm.profiles.items[1].?, "step-prof"));
}
