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
    "{\"type\":\"function\",\"function\":{\"name\":\"swarm\",\"description\":\"Run a deterministic multi-agent workflow (paralle" ++
    "l agents, pipelines, quality-gate verify loops, multi-turn agent sessions, and optional human-in-the-loop step" ++
    "s). Use 'template' with vars for built-in proven flows, or 'plan' for a custom JSON workflow. Completed nodes " ++
    "are journaled \\u2014 pass run_id from an interrupted run to resume without re-running finished steps. In inter" ++
    "active shell, user can press Esc/Ctrl+C to stop.\",\"parameters\":{\"type\":\"object\",\"properties\":{\"template\":{\"typ" ++
    "e\":\"string\",\"enum\":[\"code-review\",\"research\",\"module-audit\",\"feature-design\",\"quick-scan\",\"batch-audit\",\"verif" ++
    "ied-design\"],\"description\":\"Built-in workflow template name\"},\"vars\":{\"type\":\"object\",\"description\":\"Template " ++
    "variables (e.g. scope, topic, language, extra_focus, max_items; batch-audit takes comma-separated scope)\"},\"pl" ++
    "an\":{\"type\":\"object\",\"description\":\"Custom workflow JSON: {name, budget_tokens, max_concurrency, steps:[...]}." ++
    " Step kinds: agent {kind,id,title?,prompt,session?,session_max_messages?}; parallel {kind,title,tasks:[{id,pro" ++
    "mpt,model?,profile?,session?,session_max_messages?}],compact?}; pipeline {kind,title,items:[str],stages:[{id,p" ++
    "rompt,model?,profile?}],compact?} (no barrier between items; {{item}}=item, {{prev}}=prior stage output, first" ++
    " stage {{prev}}=prior step output); verify {kind,title,prompt(rubric),target?,reviewers:[{id,prompt,model?}],t" ++
    "hreshold?(0..1,default 1),max_rework?(0..5,default 2),strict?,revise_prompt?,revise_model?,model?} (reviewers " ++
    "see {{target}} draft and must end with 'VERDICT: PASS' or 'VERDICT: FAIL' or return JSON {'verdict':'pass'}; r" ++
    "evise_prompt uses {{goal}},{{draft}},{{feedback}}); human {kind,id,prompt,title?} (interactive user input; onl" ++
    "y in interactive shell TTY, supports {{prev}}). Prompts support {{prev}} and {{results}} for prior step output" ++
    ". Different session labels run concurrently; same label serializes and shares history (auto-sanitized against " ++
    "orphan tool calls).\"},\"budget_tokens\":{\"type\":\"integer\",\"description\":\"Workflow token budget cap\"},\"run_id\":{\"" ++
    "type\":\"string\",\"description\":\"Run ID to resume from journal (or resume=true to use latest run)\"},\"resume\":{\"ty" ++
    "pe\":\"boolean\",\"description\":\"Resume from an existing run journal (pass run_id or omit to resume most recent ru" ++
    "n)\"}}}}}";

fn isStdinTty() bool {
    _ = std.posix.tcgetattr(std.posix.STDIN_FILENO) catch return false;
    return true;
}

var g_swarm_perm_mode: []const u8 = "auto";

pub const HumanPromptFn = *const fn (alloc: std.mem.Allocator, io: std.Io, question: []const u8) anyerror!?[]u8;
var g_human_prompt_fn: ?HumanPromptFn = null;
var g_enable_interrupt: bool = false;

/// Called by the interactive shell setup (never by non-interactive `ask`).
pub fn setHumanPromptFn(f: ?HumanPromptFn) void {
    g_human_prompt_fn = f;
    g_enable_interrupt = f != null;
}

const InterruptMonitor = struct {
    io: std.Io,
    done: std.atomic.Value(bool) = .init(false),
    human_active: std.atomic.Value(bool) = .init(false),
    stop_flag: std.atomic.Value(bool) = .init(false),
    notified: std.atomic.Value(bool) = .init(false),
};

fn triggerInterrupt(m: *InterruptMonitor) void {
    m.stop_flag.store(true, .release);
    if (!m.notified.swap(true, .monotonic)) {
        std.Io.File.stderr().writeStreamingAll(m.io, "\n\x1b[33m⚡ 收到中断指令，正在停止 Swarm（已完成节点已写入 journal，可按 run_id 续跑）…\x1b[0m\n") catch {};
    }
}

fn sleepMs(m: *InterruptMonitor, ms: u64) void {
    std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(@intCast(ms)), .clock = .awake }, m.io) catch {};
}

/// Monitors stdin ONLY during interactive Swarm runs to catch Esc / Ctrl+C.
/// Uses allocation-free reads and yields completely while human prompts read stdin.
fn interruptMonitorMain(m: *InterruptMonitor) void {
    while (!m.done.load(.acquire)) {
        if (m.human_active.load(.acquire)) {
            sleepMs(m, 50);
            continue;
        }
        var pfd = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        const n = std.posix.poll(&pfd, 100) catch continue;
        if (n == 0 or m.done.load(.acquire) or m.human_active.load(.acquire)) continue;
        if ((pfd[0].revents & std.posix.POLL.IN) == 0) continue;

        var one: [1]u8 = undefined;
        const rn = std.posix.read(std.posix.STDIN_FILENO, &one) catch continue;
        if (rn == 0) continue;
        if (one[0] == 0x03) {
            triggerInterrupt(m);
        } else if (one[0] == 0x1b) {
            // Distinguish lone Esc from escape sequences (arrow keys, etc.).
            var seq_pfd = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
            const n2 = std.posix.poll(&seq_pfd, 25) catch 0;
            if (n2 > 0 and (seq_pfd[0].revents & std.posix.POLL.IN) != 0) {
                var rest: [32]u8 = undefined;
                _ = std.posix.read(std.posix.STDIN_FILENO, &rest) catch 0;
                continue; // escape sequence, not a cancel key
            }
            if (!m.human_active.load(.acquire)) triggerInterrupt(m);
        }
    }
}

const HumanBridgeCtx = struct {
    io: std.Io,
    fn_ptr: HumanPromptFn,
    mon: *InterruptMonitor,
};

var g_human_mutex: std.Io.Mutex = .init;

fn humanBridge(ctx_ptr: ?*anyopaque, question: []const u8, alloc: std.mem.Allocator) anyerror!?[]u8 {
    const hctx: *HumanBridgeCtx = @ptrCast(@alignCast(ctx_ptr.?));
    if (!isStdinTty()) return null;
    g_human_mutex.lockUncancelable(hctx.io);
    defer g_human_mutex.unlock(hctx.io);

    hctx.mon.human_active.store(true, .release);
    defer hctx.mon.human_active.store(false, .release);

    const ans = try hctx.fn_ptr(alloc, hctx.io, question);
    if (ans == null) {
        // User cancelled at the human prompt: stop the whole workflow cleanly.
        triggerInterrupt(hctx.mon);
    }
    return ans;
}

var g_session_ledger: ?*journal.BudgetLedger = null;
var g_session_ledger_mutex: std.Io.Mutex = .init;

fn getSessionLedger(io: std.Io) *journal.BudgetLedger {
    g_session_ledger_mutex.lockUncancelable(io);
    defer g_session_ledger_mutex.unlock(io);
    if (g_session_ledger) |l| return l;
    // Process-lifetime singleton backed by page_allocator (never leaks into caller GPA).
    const a = std.heap.page_allocator;
    const l = a.create(journal.BudgetLedger) catch unreachable;
    var total: ?u64 = null;
    if (std.c.getenv("ZEEPSEEK_SWARM_SESSION_BUDGET")) |env| {
        total = std.fmt.parseInt(u64, std.mem.span(env), 10) catch null;
        if (total != null and total.? == 0) total = null;
    }
    l.* = journal.BudgetLedger.init(io, a, total);
    g_session_ledger = l;
    return l;
}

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
        .history_in = task.history,
        .max_history_messages = task.session_max_messages,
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

    const hist_out = rr.history;
    rr.history = null; // transfer ownership to TaskOutcome

    return .{
        .success = rr.success,
        .output = try alloc.dupe(u8, rr.output),
        .input_tokens = rr.input_tokens,
        .output_tokens = rr.output_tokens,
        .history = hist_out,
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
        return alloc.dupe(u8, "swarm requires either 'template' (with 'vars') or 'plan'. Use templates like 'code-review', 'research', 'module-audit', 'feature-design', 'quick-scan', 'batch-audit', 'verified-design', or pass a custom plan JSON with 'steps' (kinds: agent, parallel, pipeline, verify, human).");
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

    var mon = InterruptMonitor{ .io = io };
    const enable_mon = g_enable_interrupt and isStdinTty();
    var mon_thread: ?std.Thread = null;
    if (enable_mon) {
        mon_thread = std.Thread.spawn(.{}, interruptMonitorMain, .{&mon}) catch null;
    }
    defer if (mon_thread) |t| {
        mon.done.store(true, .release);
        t.join();
    };

    const has_human = g_human_prompt_fn != null and isStdinTty();
    var hctx = HumanBridgeCtx{ .io = io, .fn_ptr = g_human_prompt_fn orelse undefined, .mon = &mon };
    const sess_ledger = getSessionLedger(io);

    var summary = try engine.runWorkflow(alloc, io, plan_json, .{
        .state_dir = state_dir,
        .run_id = if (run_id_opt) |r| r else null,
        .budget_tokens = budget_tokens,
        .session_ledger = sess_ledger,
        .stop_flag = &mon.stop_flag,
        .on_progress = swarmProgressCallback,
        .progress_ctx = progress_ctx_ptr,
        .human_handler = if (has_human) humanBridge else null,
        .human_ctx = &hctx,
    }, .{
        .worker_fn = runWorker,
        .worker_ctx = &wctx,
    });
    defer summary.deinit(alloc);

    // Stop and join monitor thread BEFORE returning or touching stack locals it uses.
    if (mon_thread) |t| {
        mon.done.store(true, .release);
        t.join();
        mon_thread = null;
    }

    if (summary.success) {
        return std.fmt.allocPrint(alloc, "{s}\n\n[swarm 完成：run_id={s}，步骤 {d}/{d}，缓存命中 {d}，本次新耗 tokens 输入 {d}/输出 {d}]", .{
            summary.final_output, summary.run_id, summary.steps_completed, summary.steps_total, summary.cache_hits, summary.input_tokens, summary.output_tokens,
        });
    } else {
        const err_text = summary.error_msg orelse "unknown error";
        const interrupt_note = if (mon.stop_flag.load(.acquire))
            "\n注意：本次中断由用户主动触发（Esc/Ctrl+C 或人工取消）。请勿自动重试或再次调用 swarm，除非用户明确要求；请直接向用户简短说明已中断并提供 run_id。"
        else
            "";
        return std.fmt.allocPrint(alloc, "Swarm run incomplete: {s}\nRun ID: {s}（已完成节点已写入 journal；重新调用 swarm 并传 run_id=\"{s}\" 即可断点续跑，已完成且输入未变的步骤不会重复执行）{s}", .{
            err_text, summary.run_id, summary.run_id, interrupt_note,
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
        .task_done => {
            if (std.mem.startsWith(u8, detail, "VERDICT: FAIL")) {
                buf.print(a, "\x1b[33m  ↺ {s} 建议返工\x1b[0m \x1b[90m({s})\x1b[0m\n", .{ label, detail }) catch return;
            } else {
                buf.print(a, "\x1b[32m  ✓ {s}\x1b[0m \x1b[90m({s})\x1b[0m\n", .{ label, detail }) catch return;
            }
        },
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

test "all built-in templates build plans that engine.runWorkflow executes end-to-end" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir: [:0]u8 = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const MockW = struct {
        fn run(_: ?*anyopaque, a: std.mem.Allocator, task: engine.TaskSpec) anyerror!engine.TaskOutcome {
            const out = if (std.mem.indexOf(u8, task.prompt, "VERDICT: PASS") != null)
                try a.dupe(u8, "ok\nVERDICT: PASS")
            else
                try std.fmt.allocPrint(a, "mock out for {s}", .{task.id});
            return .{ .success = true, .output = out, .input_tokens = 5, .output_tokens = 5 };
        }
    };

    const Case = struct { name: []const u8, vars: []const templates.TemplateVar };
    const cases = [_]Case{
        .{ .name = "code-review", .vars = &.{.{ .key = "scope", .value = "src/cli" }} },
        .{ .name = "research", .vars = &.{.{ .key = "topic", .value = "SSE" }} },
        .{ .name = "module-audit", .vars = &.{.{ .key = "scope", .value = "src/net" }} },
        .{ .name = "feature-design", .vars = &.{.{ .key = "topic", .value = "plugin" }} },
        .{ .name = "quick-scan", .vars = &.{.{ .key = "scope", .value = "src/utils" }} },
        .{ .name = "batch-audit", .vars = &.{.{ .key = "scope", .value = "src/a.zig, src/b.zig, src/c.zig" }} },
        .{ .name = "verified-design", .vars = &.{.{ .key = "topic", .value = "cache" }} },
    };

    for (cases) |c| {
        const pj = try templates.buildPlanJson(alloc, c.name, c.vars);
        defer alloc.free(pj);
        var summary = try engine.runWorkflow(alloc, io, pj, .{ .state_dir = dir, .run_id = null }, .{ .worker_fn = MockW.run });
        defer summary.deinit(alloc);
        try std.testing.expect(summary.success);
        try std.testing.expect(summary.final_output.len > 0);
        try std.testing.expectEqual(summary.steps_total, summary.steps_completed);
    }
}
