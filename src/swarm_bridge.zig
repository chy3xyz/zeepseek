//! Bridge wiring SwarmFlow `engine` to real subagent runners (`profile_runner`),
//! shared tool execution, and inline shell progress output.

const std = @import("std");
const engine = @import("swarm/engine.zig");
const templates = @import("swarm/templates.zig");
const journal = @import("swarm/journal.zig");
const profiles = @import("agent/profiles.zig");
const runner = @import("agent/profile_runner.zig");
const ask_mod = @import("cli/ask.zig");
const cli_bridge = @import("cli_bridge.zig");

pub const SWARM_TOOL_SCHEMA =
    "{\"type\": \"function\", \"function\": {\"name\": \"swarm\", \"description\": \"Run a deterministic multi-agent workflow (parallel agents + synthesis). Use 'template' with vars for built-in proven flows, or 'plan' for a custom JSON workflow. Completed nodes are journaled — pass run_id from an interrupted run to resume without re-running finished steps.\", \"parameters\": {\"type\": \"object\", \"properties\": {\"template\": {\"type\": \"string\", \"enum\": [\"code-review\", \"research\", \"module-audit\", \"feature-design\", \"quick-scan\"], \"description\": \"Built-in workflow template name\"}, \"vars\": {\"type\": \"object\", \"description\": \"Template variables (e.g. scope, topic, language, extra_focus, max_items)\"}, \"plan\": {\"type\": \"object\", \"description\": \"Custom workflow JSON: {name, budget_tokens, max_concurrency, steps:[{kind:'parallel'|'agent', ...}]}\"}, \"budget_tokens\": {\"type\": \"integer\", \"description\": \"Workflow token budget cap\"}, \"run_id\": {\"type\": \"string\", \"description\": \"Run ID to resume from journal (or resume=true to use latest run)\"}, \"resume\": {\"type\": \"boolean\", \"description\": \"Resume from an existing run journal (pass run_id or omit to resume most recent run)\"}}}}}";

var g_swarm_perm_mode: []const u8 = "auto";

pub fn setPermissionMode(mode: []const u8) void {
    g_swarm_perm_mode = mode;
}

fn subagentToolExec(alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!runner.ToolExecOut {
    const out = try cli_bridge.execToolBridge(alloc, cwd, name, args_json);
    return .{ .success = out.success, .output = out.output };
}

const WorkerContext = struct {
    io: std.Io,
    cwd: []const u8,
    api_key: []const u8,
    endpoint: []const u8,
    perm_mode: []const u8,
};

fn runWorker(ctx_ptr: ?*anyopaque, alloc: std.mem.Allocator, task: engine.TaskSpec) anyerror!engine.TaskOutcome {
    const wctx: *WorkerContext = @ptrCast(@alignCast(ctx_ptr.?));
    const io = wctx.io;
    const model = task.model orelse "deepseek-chat";

    var profile: profiles.Profile = undefined;
    if (task.profile) |pname| {
        profile = try profiles.find(alloc, io, wctx.cwd, homeStr(), pname, .{});
    } else {
        // Default parallel worker: inherit all base tools; permission mode
        // is constrained by the session's current permission mode.
        profile = try profiles.Profile.builtinMain(alloc);
    }
    defer profile.deinit(alloc);

    var rr = try runner.runWithCallbacks(alloc, io, &profile, .{
        .task = task.prompt,
        .model = model,
        .endpoint = wctx.endpoint,
        .api_key = wctx.api_key,
        .parent_permission_mode = wctx.perm_mode,
        .cwd = wctx.cwd,
        .parent_depth = 0, // workers do not nest further subagents (all_tools_json lacks subagent)
        .max_steps = 14,
        .all_tools_json = ask_mod.TOOLS_JSON,
    }, runner.defaultSend, subagentToolExec);
    defer rr.deinit(alloc);

    return .{
        .success = rr.success,
        .output = try alloc.dupe(u8, rr.output),
        .input_tokens = rr.input_tokens,
        .output_tokens = rr.output_tokens,
    };
}

fn homeStr() ?[]const u8 {
    if (std.c.getenv("HOME")) |h| return std.mem.span(h);
    return null;
}

fn progressToStdout(io: std.Io, text: []const u8) void {
    // Progress goes to stderr so stdout (especially `ask --json`) stays pure.
    std.Io.File.stderr().writeStreamingAll(io, text) catch {};
}

/// Entry used by shell / `ask` bridge to execute the `swarm` tool.
/// Returns allocated text for the model (final deliverable or clear error/resume guidance).
pub fn executeSwarmTool(alloc: std.mem.Allocator, io: std.Io, args_json: []const u8, perm_mode: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch {
        return alloc.dupe(u8, "Invalid JSON arguments for swarm tool. Provide 'template' + 'vars' or 'plan'.");
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return alloc.dupe(u8, "swarm arguments must be a JSON object.");
    }
    const obj = parsed.value.object;

    // Resolve plan JSON from either `plan` object/string or `template` + `vars`.
    var plan_json: []u8 = undefined;
    if (obj.get("plan")) |pv| {
        if (pv == .object) {
            plan_json = try std.json.Stringify.valueAlloc(alloc, pv, .{});
        } else if (pv == .string) {
            plan_json = try alloc.dupe(u8, pv.string);
        } else {
            return alloc.dupe(u8, "'plan' must be a workflow JSON object.");
        }
    } else if (obj.get("template")) |tv| {
        if (tv != .string) return alloc.dupe(u8, "'template' must be a string name.");
        const tname = tv.string;
        if (templates.find(tname) == null) {
            var names = std.ArrayList(u8).empty;
            defer names.deinit(alloc);
            try names.appendSlice(alloc, "Unknown swarm template '");
            try names.appendSlice(alloc, tname);
            try names.appendSlice(alloc, "'. Available templates: ");
            for (templates.list(), 0..) |tm, i| {
                if (i > 0) try names.appendSlice(alloc, ", ");
                try names.appendSlice(alloc, tm.name);
            }
            return names.toOwnedSlice(alloc);
        }
        var vars = std.ArrayList(templates.TemplateVar).empty;
        defer vars.deinit(alloc);
        if (obj.get("vars")) |vv| {
            if (vv == .object) {
                var it = vv.object.iterator();
                while (it.next()) |e| {
                    if (e.value_ptr.* == .string) {
                        try vars.append(alloc, .{ .key = e.key_ptr.*, .value = e.value_ptr.string });
                    }
                }
            }
        }
        plan_json = templates.buildPlanJson(alloc, tname, vars.items) catch |err| {
            const meta = templates.find(tname).?;
            return std.fmt.allocPrint(alloc, "Template '{s}' could not be built ({s}). Required/optional variables: {s}. Please supply the missing variable(s) in 'vars' and retry.", .{ tname, @errorName(err), meta.description });
        };
    } else {
        return alloc.dupe(u8, "swarm requires either 'template' (with 'vars') or 'plan'. Use templates like 'code-review', 'research', 'module-audit', 'feature-design', 'quick-scan', or pass a custom plan JSON with 'steps'.");
    }
    defer alloc.free(plan_json);

    const state_dir = if (homeStr()) |h|
        try std.fmt.allocPrint(alloc, "{s}/.zeepseek/swarm_runs", .{h})
    else
        try alloc.dupe(u8, ".zeepseek/swarm_runs");
    defer alloc.free(state_dir);

    var run_id_opt: ?[]u8 = null;
    defer if (run_id_opt) |r| alloc.free(r);

    var budget_tokens: ?u64 = null;
    if (obj.get("budget_tokens")) |bv| {
        if (bv == .integer and bv.integer > 0) budget_tokens = @intCast(bv.integer);
    }

    var resume_requested = false;
    if (obj.get("resume")) |rv| {
        if (rv == .bool) resume_requested = rv.bool;
    }
    if (obj.get("run_id")) |rv| {
        if (rv == .string and rv.string.len > 0) run_id_opt = try alloc.dupe(u8, rv.string);
    }
    if (run_id_opt == null and resume_requested) {
        // Pick most recent run directory lexicographically.
        run_id_opt = try latestRunId(alloc, io, state_dir);
    }

    const api_key_owned = (try cli_bridge.resolveReviewerApiKey(alloc, io)) orelse
        return alloc.dupe(u8, "Cannot run swarm: DeepSeek API key not found. Set DEEPSEEK_API_KEY or ~/.zeepseek/apikey.");
    defer alloc.free(api_key_owned);
    var endpoint: []const u8 = "https://api.deepseek.com";
    if (std.c.getenv("ZEEPSEEK_ENDPOINT")) |ep| endpoint = std.mem.span(ep);
    const cwd_z = try std.process.currentPathAlloc(io, alloc);
    defer alloc.free(cwd_z);
    const cwd_copy = try alloc.dupe(u8, cwd_z);
    defer alloc.free(cwd_copy);

    var wctx = WorkerContext{
        .io = io,
        .cwd = cwd_copy,
        .api_key = api_key_owned,
        .endpoint = endpoint,
        .perm_mode = perm_mode,
    };

    const started_ns = std.Io.Clock.real.now(io).nanoseconds;
    const progress_ctx_ptr = try alloc.create(ProgBridge);
    defer alloc.destroy(progress_ctx_ptr);
    progress_ctx_ptr.* = .{ .wctx = &wctx, .started_ns = started_ns };

    var summary = try engine.runWorkflow(alloc, io, plan_json, .{
        .state_dir = state_dir,
        .run_id = if (run_id_opt) |r| r else null,
        .budget_tokens = budget_tokens,
        .stop_flag = null,
        .on_progress = swarmProgressCallback,
        .progress_ctx = progress_ctx_ptr,
    }, .{
        .worker_fn = runWorker,
        .worker_ctx = &wctx,
    });
    defer summary.deinit(alloc);

    if (summary.success) {
        return std.fmt.allocPrint(alloc, "{s}\n\n[swarm 完成：run_id={s}，步骤 {d}/{d}，缓存命中 {d}，本次新耗 tokens 输入 {d}/输出 {d}]", .{
            summary.final_output, summary.run_id, summary.steps_completed, summary.steps_total, summary.cache_hits, summary.input_tokens, summary.output_tokens,
        });
    } else {
        const err_text = summary.error_msg orelse "unknown error";
        return std.fmt.allocPrint(alloc, "Swarm run incomplete: {s}\nRun ID: {s}（已完成节点已写入 journal；重新调用 swarm 并传 run_id=\"{s}\" 即可断点续跑，已完成且输入未变的步骤不会重复执行）", .{
            err_text, summary.run_id, summary.run_id,
        });
    }
}

const ProgBridge = struct {
    wctx: *WorkerContext,
    started_ns: i128,
};

fn swarmProgressCallback(ctx: ?*anyopaque, kind: engine.ProgressKind, phase: []const u8, label: []const u8, detail: []const u8) void {
    const pb: *ProgBridge = @ptrCast(@alignCast(ctx.?));
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(std.heap.page_allocator);
    const a = std.heap.page_allocator;
    switch (kind) {
        .step_start => buf.print(a, "\n\x1b[36m▸ [swarm 阶段] {s}\x1b[0m\n", .{phase}) catch return,
        .step_done => {
            if (detail.len > 0) buf.print(a, "\x1b[32m  ✓ 阶段完成\x1b[0m \x1b[90m({s})\x1b[0m\n", .{detail}) catch return else return;
        },
        .task_start => buf.print(a, "\x1b[90m  ● {s} 执行中…\x1b[0m\n", .{label}) catch return,
        .task_done => buf.print(a, "\x1b[32m  ✓ {s}\x1b[0m \x1b[90m({s})\x1b[0m\n", .{ label, detail }) catch return,
        .task_failed => buf.print(a, "\x1b[33m  ✗ {s} 未完成 ({s})\x1b[0m\n", .{ label, detail }) catch return,
        .skipped => buf.print(a, "\x1b[90m  – {s} 已跳过\x1b[0m\n", .{label}) catch return,
    }
    progressToStdout(pb.wctx.io, buf.items);
}

fn latestRunId(alloc: std.mem.Allocator, io: std.Io, state_dir: []const u8) !?[]u8 {
    var d = std.Io.Dir.cwd().openDir(io, state_dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?[]u8 = null;
    errdefer if (best) |b| alloc.free(b);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (best) |b| {
            if (std.mem.lessThan(u8, b, entry.name)) {
                alloc.free(b);
                best = try alloc.dupe(u8, entry.name);
            }
        } else {
            best = try alloc.dupe(u8, entry.name);
        }
    }
    return best;
}

test "SWARM_TOOL_SCHEMA is valid JSON with expected tool name" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, SWARM_TOOL_SCHEMA, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expectEqualStrings("swarm", parsed.value.object.get("function").?.object.get("name").?.string);
}

test "executeSwarmTool rejects unknown template with available names listed" {
    const alloc = std.testing.allocator;
    const out = try executeSwarmTool(alloc, std.testing.io, "{\"template\":\"no-such-template\"}", "auto");
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "code-review") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "research") != null);
}

test "executeSwarmTool without template or plan explains usage without running workers" {
    const alloc = std.testing.allocator;
    const out = try executeSwarmTool(alloc, std.testing.io, "{}", "auto");
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "template") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "plan") != null);
}
