//! CLI bridge — wires `cli/ask.zig` to repo tools, result store, and safety reviewer.
//!
//! Kept at `src/` root so relative imports of `tools/`, `utils/`, and `cli/` all
//! resolve inside one module root. `cli/ask.zig` stays self-contained so it can
//! also be tested standalone.

const std = @import("std");
const tools_mod = @import("tools/mod.zig");
const store_mod = @import("tools/tool_result_store.zig");
const reviewer_mod = @import("utils/action_reviewer.zig");
const config_mod = @import("utils/config.zig");
const rules_mod = @import("utils/permission_rules.zig");
const ask_mod = @import("cli/ask.zig");
const mcp_manager = @import("mcp/manager.zig");
const toolbox_catalog = @import("toolbox_catalog.zig");
const profiles_mod = @import("agent/profiles.zig");
const profile_runner = @import("agent/profile_runner.zig");

var g_io: std.Io = undefined;
var g_io_ready: bool = false;
var g_current_perm_mode: []const u8 = "auto";

// Process-lifetime capability holders for `ask` sessions (freed by cleanup).
var g_alloc: ?std.mem.Allocator = null;
var g_mcp: ?mcp_manager.Manager = null;
var g_catalog: ?*toolbox_catalog.Catalog = null;
var g_extra_tools_items: ?[]u8 = null;
var g_menu_text: ?[]u8 = null;

pub fn installBridge(io: std.Io) void {
    g_io = io;
    g_io_ready = true;
    ask_mod.tool_exec_bridge = execToolBridge;
    ask_mod.reviewer_bridge = reviewBridge;
}

const SUBAGENT_TOOL_SCHEMA =
    "{\"type\":\"function\",\"function\":{\"name\":\"subagent\",\"description\":\"Delegate a self-contained task to a subagent (optionally using a named agent profile). Returns the subagent's final report.\",\"parameters\":{\"type\":\"object\",\"properties\":{\"task\":{\"type\":\"string\",\"description\":\"Task instructions for the subagent\"},\"profile\":{\"type\":\"string\",\"description\":\"Optional agent profile name (e.g. reviewer). Defaults to 'main'.\"},\"model\":{\"type\":\"string\",\"description\":\"Optional model override for the subagent\"}},\"required\":[\"task\"]}}}";

/// Installs toolbox (skills discovery), MCP servers (from mcp.json), and the
/// `subagent` tool for non-interactive `ask` runs. Call AFTER `installBridge`.
pub fn installAskCapabilities(alloc: std.mem.Allocator, io: std.Io) void {
    installBridge(io);
    g_alloc = alloc;

    // 1. Toolbox catalog (skills from .zeepseek/.claude/.agents skill dirs + builtins).
    const cat = alloc.create(toolbox_catalog.Catalog) catch return;
    cat.* = toolbox_catalog.Catalog.init(alloc);
    g_catalog = cat;

    const cwd_alloc: [:0]u8 = std.process.currentPathAlloc(io, alloc) catch alloc.dupeSentinel(u8, ".", 0) catch return;
    defer alloc.free(cwd_alloc);
    var home: ?[]const u8 = null;
    if (std.c.getenv("HOME")) |h| home = std.mem.span(h);

    cat.loadDefaults(io, cwd_alloc, home) catch {};
    if (cat.menuText(alloc)) |m| {
        const prefix = "# Toolbox menu\nSkills and on-demand tools are listed below. Use the `toolbox` tool with action=\"open\" to read full skill instructions, or action=\"search\" to find capabilities.\n\n";
        if (std.mem.concat(alloc, u8, &.{ prefix, m })) |combined| {
            alloc.free(m);
            g_menu_text = combined;
        } else |_| {
            g_menu_text = m;
        }
        ask_mod.system_prompt_extra = g_menu_text.?;
    } else |_| {}

    // 2. MCP servers (optional ~/.zeepseek/mcp.json + <cwd>/.zeepseek/mcp.json).
    const mcp = mcp_manager.Manager.loadDefault(alloc, io) catch null;
    var mcp_items: ?[]u8 = null;
    defer if (mcp_items) |mi| alloc.free(mi);
    if (mcp) |mgr| {
        g_mcp = mgr;
        const mcp_tools = mgr.toolsJson(alloc) catch null;
        if (mcp_tools) |mt| {
            defer alloc.free(mt);
            const trimmed = std.mem.trim(u8, mt, " \t\r\n");
            if (trimmed.len >= 2) {
                const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
                if (inner.len > 0) mcp_items = alloc.dupe(u8, inner) catch null;
            }
        }
        }

    // 3. Combine extra tool JSON items (comma-separated) for ask.buildRequestBody.
    const extra = std.fmt.allocPrint(alloc, "{s}{s}{s}{s}{s}{s}{s}", .{
        if (mcp_items) |mi| mi else "",
        if (mcp_items != null) "," else "",
        toolbox_catalog.TOOLBOX_TOOL_SCHEMA,
        ",",
        SUBAGENT_TOOL_SCHEMA,
        ",",
        swarm_bridge.SWARM_TOOL_SCHEMA,
    }) catch return;
    g_extra_tools_items = extra;
    ask_mod.extra_tools_json_items = extra;
}

pub fn cleanupAskCapabilities() void {
    if (g_alloc) |alloc| {
        if (g_extra_tools_items) |s| alloc.free(s);
        if (g_menu_text) |s| alloc.free(s);
        if (g_catalog) |cat| {
            cat.deinit();
            alloc.destroy(cat);
        }
        if (g_mcp) |*mgr| {
            mgr.deinit();
        }
    }
    g_extra_tools_items = null;
    g_menu_text = null;
    g_catalog = null;
    g_mcp = null;
    ask_mod.extra_tools_json_items = null;
    ask_mod.system_prompt_extra = null;
}

pub fn execToolBridge(alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!ask_mod.ToolExecOut {
    var threaded = std.Io.Threaded.init(alloc, .{ .argv0 = .empty, .environ = .empty });
    defer threaded.deinit();
    const io = if (g_io_ready) g_io else threaded.io();

    if (std.mem.eql(u8, name, "toolbox")) {
        return execToolboxTool(alloc, io, cwd, args_json);
    }
    if (std.mem.startsWith(u8, name, "mcp__")) {
        if (g_mcp) |*mgr| {
            var content = mgr.callTool(name, args_json) catch |err| {
                return .{ .success = false, .output = try std.fmt.allocPrint(alloc, "MCP tool call failed: {s}", .{@errorName(err)}) };
            };
            defer content.deinit(alloc);
            return .{ .success = !content.is_error, .output = try alloc.dupe(u8, content.text) };
        }
        return .{ .success = false, .output = try alloc.dupe(u8, "No MCP servers configured (create ~/.zeepseek/mcp.json or .zeepseek/mcp.json)") };
    }
    if (std.mem.eql(u8, name, "subagent")) {
        return execSubagentTool(alloc, io, cwd, args_json);
    }
    if (std.mem.eql(u8, name, "swarm")) {
        const text = swarm_bridge.executeSwarmTool(alloc, io, args_json, g_current_perm_mode) catch |err| {
            return .{ .success = false, .output = try std.fmt.allocPrint(alloc, "swarm execution failed: {s}", .{@errorName(err)}) };
        };
        return .{ .success = true, .output = text };
    }

    if (std.mem.eql(u8, name, "read_tool_result")) {
        const dir = try store_mod.defaultStoreDir(alloc);
        defer alloc.free(dir);
        var sr = try store_mod.executeReadToolResult(alloc, io, dir, args_json);
        defer sr.deinit(alloc);
        const text: []const u8 = if (sr.success) sr.output else (sr.err_msg orelse "unknown error");
        return .{
            .success = sr.success,
            .output = try alloc.dupe(u8, text),
        };
    }

    // Route through the repo's shared tool implementations using a temporary
    // arena so all heap buffers allocated inside tools (output strings, err_msg
    // allocations, arg maps) are reclaimed by `arena.deinit()`. Returned output
    // is duplicated into `alloc` before the arena is freed, and string literals
    // are never passed to free.
    var temp_arena = std.heap.ArenaAllocator.init(alloc);
    defer temp_arena.deinit();
    const ta = temp_arena.allocator();
    const res = tools_mod.executeTool(ta, null, cwd, .{
        .index = 0,
        .name = name,
        .arguments = args_json,
    }) catch {
        return .{
            .success = false,
            .output = try alloc.dupe(u8, "Error: tool execution failed"),
        };
    };

    const text: []const u8 = if (res.output.len > 0) res.output else (res.err_msg orelse "unknown error");
    if (res.success and text.len > store_mod.default_max_inline_bytes) {
        const dir = store_mod.defaultStoreDir(alloc) catch null;
        if (dir) |d| {
            defer alloc.free(d);
            if (store_mod.offloadIfLarge(alloc, io, d, name, text, store_mod.default_max_inline_bytes)) |off_res| {
                var off = off_res;
                defer off.deinit(alloc);
                return .{
                    .success = true,
                    .output = try alloc.dupe(u8, off.text),
                };
            } else |_| {}
        }
    }
    return .{
        .success = res.success,
        .output = try alloc.dupe(u8, text),
    };
}

pub fn resolveReviewerApiKey(alloc: std.mem.Allocator, io: std.Io) !?[]u8 {
    if (config_mod.resolveApiKey()) |k| {
        return try alloc.dupe(u8, k);
    } else |_| {}
    if (std.c.getenv("HOME")) |h| {
        const home = std.mem.span(h);
        const path = try std.fmt.allocPrint(alloc, "{s}/.zeepseek/apikey", .{home});
        defer alloc.free(path);
        if (std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024))) |raw| {
            defer alloc.free(raw);
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len > 0) return try alloc.dupe(u8, trimmed);
        } else |_| {}
    }
    return null;
}

/// Loads `~/.zeepseek/permissions.json` rules of the form:
/// `{"rules":[{"tool":"shell","pattern":"git *","mode":"allow"}, ...]}`.
pub fn loadRuleSetFromFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8) !rules_mod.RuleSet {
    var rs = rules_mod.RuleSet.init(alloc);
    errdefer rs.deinit();
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(256 * 1024)) catch return rs;
    defer alloc.free(data);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, data, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return rs;
    const rules_val = parsed.value.object.get("rules") orelse return rs;
    if (rules_val != .array) return rs;
    for (rules_val.array.items) |item| {
        if (item != .object) continue;
        const tool_v = item.object.get("tool") orelse continue;
        const pat_v = item.object.get("pattern") orelse continue;
        const mode_v = item.object.get("mode") orelse continue;
        if (tool_v != .string or pat_v != .string or mode_v != .string) continue;
        const mode = rules_mod.Mode.fromString(mode_v.string) orelse continue;
        try rs.addRule(tool_v.string, pat_v.string, mode);
    }
    return rs;
}

/// Evaluate pre-model rules against `tool_name` + raw `args_json`.
/// Returns `true` (rule decision final) and writes `allow_out` when final;
/// returns `false` when action should fall through to model review.
pub fn evaluateRuleSet(rs: *const rules_mod.RuleSet, tool_name: []const u8, args_json: []const u8, allow_out: *bool) bool {
    var target: []const u8 = args_json;

    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, args_json, .{}) catch null;
    defer if (parsed) |*p| p.deinit();
    if (parsed) |*p| {
        if (p.value == .object) {
            for ([_][]const u8{ "command", "path", "url" }) |key| {
                if (p.value.object.get(key)) |kv| {
                    if (kv == .string) {
                        target = kv.string;
                        break;
                    }
                }
            }
        }
    }
    const decision = rs.evaluate(tool_name, target);
    switch (decision) {
        .allow => {
            allow_out.* = true;
            return true;
        },
        .deny => {
            allow_out.* = false;
            return true;
        },
        .ask => return false,
    }
}

fn reviewBridge(alloc: std.mem.Allocator, io: std.Io, action_desc: []const u8, evidence: []const u8) anyerror!?[]u8 {
    // Pre-model rule check: parse "name({...})" back into tool name and args JSON.
    var tool_name: []const u8 = action_desc;
    var args_json: []const u8 = "{}";
    if (std.mem.indexOfScalar(u8, action_desc, '(')) |open_idx| {
        if (std.mem.lastIndexOfScalar(u8, action_desc, ')')) |close_idx| {
            if (close_idx > open_idx) {
                tool_name = action_desc[0..open_idx];
                args_json = action_desc[open_idx + 1 .. close_idx];
            }
        }
    }
    if (std.c.getenv("HOME")) |h| {
        const home = std.mem.span(h);
        const rules_path = try std.fmt.allocPrint(alloc, "{s}/.zeepseek/permissions.json", .{home});
        defer alloc.free(rules_path);
        var rs = try loadRuleSetFromFile(alloc, io, rules_path);
        defer rs.deinit();
        if (rs.ruleCount() > 0) {
            var allow = false;
            if (evaluateRuleSet(&rs, tool_name, args_json, &allow)) {
                if (allow) return null;
                return try alloc.dupe(u8, "Blocked by a deny rule in ~/.zeepseek/permissions.json");
            }
        }
    }

    const api_key_owned = (try resolveReviewerApiKey(alloc, io)) orelse
        return try alloc.dupe(u8, "Safety review skipped: API key unavailable to reviewer");
    defer alloc.free(api_key_owned);
    const api_key: []const u8 = api_key_owned;
    var endpoint: []const u8 = "https://api.deepseek.com";
    if (std.c.getenv("ZEEPSEEK_ENDPOINT")) |ep| endpoint = std.mem.span(ep);
    var model: []const u8 = "deepseek-chat";
    if (std.c.getenv("ZEEPSEEK_REVIEW_MODEL")) |m| model = std.mem.span(m);

    var decision = try reviewer_mod.reviewAction(alloc, io, .{
        .api_key = api_key,
        .endpoint = endpoint,
        .model = model,
    }, action_desc, evidence);
    switch (decision) {
        .allow => {
            decision.deinit(alloc);
            return null;
        },
        .hold => |reason| {
            // Transfer ownership of `reason` to the caller; do not free again.
            return reason;
        },
    }
}

test "loadRuleSetFromFile + evaluateRuleSet enforces shell chain protection and last-match-wins" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const file_path = try std.fmt.allocPrint(alloc, "{s}/permissions.json", .{dir_path});
    defer alloc.free(file_path);

    const content =
        \\{"rules":[
        \\  {"tool":"shell","pattern":"git *","mode":"allow"},
        \\  {"tool":"shell","pattern":"git push *","mode":"deny"}
        \\]}
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = content });
    var rs = try loadRuleSetFromFile(alloc, io, file_path);
    defer rs.deinit();
    try std.testing.expectEqual(@as(usize, 2), rs.ruleCount());

    var allow = false;
    try std.testing.expect(evaluateRuleSet(&rs, "shell", "{\"command\":\"git status\"}", &allow));
    try std.testing.expect(allow);

    // Chain command: allow git * must NOT allow git status && git push (deny matches chain too!)
    try std.testing.expect(evaluateRuleSet(&rs, "shell", "{\"command\":\"git status && git push origin main\"}", &allow));
    try std.testing.expect(!allow);

    // Unrecognized non-chained command falls through to model review (returns false).
    try std.testing.expect(!evaluateRuleSet(&rs, "shell", "{\"command\":\"npm test\"}", &allow));
}

fn execToolboxTool(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, args_json: []const u8) anyerror!ask_mod.ToolExecOut {
    _ = io;
    const cat = g_catalog orelse
        return .{ .success = false, .output = try alloc.dupe(u8, "Toolbox catalog unavailable") };
    const res = try cat.handleToolCall(alloc, args_json);
    switch (res) {
        .reply => |text| {
            defer alloc.free(text);
            return .{ .success = true, .output = try alloc.dupe(u8, text) };
        },
        .run_tool => |rt| {
            defer alloc.free(rt.name);
            defer alloc.free(rt.args_json);
            // Restrict `run` to read-only tools so it can never bypass write/shell
            // permission approval; tell the model to call write tools directly.
            const read_only = [_][]const u8{ "file_read", "glob", "grep", "git_status", "git_log", "git_diff", "web_search", "web_scrape", "read_tool_result" };
            for (read_only) |ro| {
                if (std.mem.eql(u8, rt.name, ro)) {
                    return execToolBridge(alloc, cwd, rt.name, rt.args_json);
                }
            }
            const msg = try std.fmt.allocPrint(alloc, "Call the `{s}` tool directly so it goes through its own permission check.", .{rt.name});
            defer alloc.free(msg);
            return .{ .success = false, .output = try alloc.dupe(u8, msg) };
        },
    }
}

fn subagentExecWrapper(alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!profile_runner.ToolExecOut {
    // Never let subagents recursively invoke MCP/subagent via unbridged paths;
    // route standard tools through the shared executor (with offload).
    const out = try execToolBridge(alloc, cwd, name, args_json);
    return .{ .success = out.success, .output = out.output };
}

fn execSubagentTool(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, args_json: []const u8) anyerror!ask_mod.ToolExecOut {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch {
        return .{ .success = false, .output = try alloc.dupe(u8, "Invalid arguments for subagent") };
    };
    defer parsed.deinit();
    if (parsed.value != .object)
        return .{ .success = false, .output = try alloc.dupe(u8, "subagent arguments must be an object") };
    const obj = parsed.value.object;
    const task_val = obj.get("task") orelse return .{ .success = false, .output = try alloc.dupe(u8, "subagent requires 'task'") };
    if (task_val != .string or task_val.string.len == 0)
        return .{ .success = false, .output = try alloc.dupe(u8, "subagent requires non-empty 'task'") };

    const profile_name: []const u8 = if (obj.get("profile")) |pv| (if (pv == .string and pv.string.len > 0) pv.string else "main") else "main";
    const model: []const u8 = if (obj.get("model")) |mv| (if (mv == .string and mv.string.len > 0) mv.string else "deepseek-chat") else "deepseek-chat";

    var home: ?[]const u8 = null;
    if (std.c.getenv("HOME")) |h| home = std.mem.span(h);

    var profile = profiles_mod.find(alloc, io, cwd, home, profile_name, .{}) catch |err| {
        return .{ .success = false, .output = try std.fmt.allocPrint(alloc, "Cannot load agent profile '{s}': {s}", .{ profile_name, @errorName(err) }) };
    };
    defer profile.deinit(alloc);

    const api_key_owned = (try resolveReviewerApiKey(alloc, io)) orelse
        return .{ .success = false, .output = try alloc.dupe(u8, "Subagent cannot run: API key missing") };
    defer alloc.free(api_key_owned);

    var endpoint: []const u8 = "https://api.deepseek.com";
    if (std.c.getenv("ZEEPSEEK_ENDPOINT")) |ep| endpoint = std.mem.span(ep);

    var rr = profile_runner.runWithCallbacks(alloc, io, &profile, .{
        .task = task_val.string,
        .model = model,
        .endpoint = endpoint,
        .api_key = api_key_owned,
        .parent_permission_mode = "auto",
        .cwd = cwd,
        .max_steps = 12,
        .all_tools_json = ask_mod.TOOLS_JSON,
    }, profile_runner.defaultSend, subagentExecWrapper) catch |err| {
        return .{ .success = false, .output = try std.fmt.allocPrint(alloc, "Subagent failed: {s}", .{@errorName(err)}) };
    };
    defer rr.deinit(alloc);

    return .{ .success = rr.success, .output = try alloc.dupe(u8, rr.output) };
}


test "tool schemas added by bridge are valid JSON objects" {
    const alloc = std.testing.allocator;
    var p1 = try std.json.parseFromSlice(std.json.Value, alloc, SUBAGENT_TOOL_SCHEMA, .{});
    defer p1.deinit();
    try std.testing.expect(p1.value == .object);
    var p2 = try std.json.parseFromSlice(std.json.Value, alloc, toolbox_catalog.TOOLBOX_TOOL_SCHEMA, .{});
    defer p2.deinit();
    try std.testing.expect(p2.value == .object);
}

const shell_mod = @import("cli/shell.zig");
const swarm_bridge = @import("swarm_bridge.zig");
const clipboard_mod = @import("utils/clipboard.zig");
const doctor_mod = @import("utils/doctor.zig");
const instructions_mod = @import("utils/project_instructions.zig");

fn copyBridge(alloc: std.mem.Allocator, io: std.Io, text: []const u8) anyerror!void {
    try clipboard_mod.copyText(alloc, io, text);
}

fn doctorBridge(alloc: std.mem.Allocator, io: std.Io, model: []const u8, endpoint: []const u8) anyerror![]u8 {
    const api_key_owned = (try resolveReviewerApiKey(alloc, io)) orelse try alloc.dupe(u8, "");
    defer alloc.free(api_key_owned);
    const home = std.c.getenv("HOME");
    const data_dir = if (home) |h| try std.fmt.allocPrint(alloc, "{s}/.zeepseek", .{std.mem.span(h)}) else try alloc.dupe(u8, ".zeepseek");
    defer alloc.free(data_dir);
    var report = doctor_mod.runAll(&.{
        .allocator = alloc,
        .io = io,
        .api_key = api_key_owned,
        .provider = "deepseek",
        .model = model,
        .endpoint = endpoint,
        .data_dir = data_dir,
    });
    defer report.deinit(alloc);
    return try report.render(alloc);
}

/// Build the full tools JSON array (built-in + MCP + toolbox + subagent) for `Shell`.
pub fn buildFullToolsJson(alloc: std.mem.Allocator) ![]u8 {
    if (ask_mod.extra_tools_json_items) |items| {
        if (items.len > 0) {
            return std.fmt.allocPrint(alloc, "[{s},{s}]", .{ ask_mod.TOOLS_JSON[1 .. ask_mod.TOOLS_JSON.len - 1], items });
        }
    }
    return alloc.dupe(u8, ask_mod.TOOLS_JSON);
}

/// Build combined extra instructions (AGENTS.md + toolbox menu) for inline shell.
pub fn buildShellExtraInstructions(alloc: std.mem.Allocator, io: std.Io) []u8 {
    var parts = std.ArrayList(u8).empty;
    const cwd_z: [:0]u8 = std.process.currentPathAlloc(io, alloc) catch alloc.dupeSentinel(u8, ".", 0) catch return alloc.dupe(u8, "") catch unreachable;
    defer alloc.free(cwd_z);
    var home: ?[]const u8 = null;
    if (std.c.getenv("HOME")) |h| home = std.mem.span(h);
    if (instructions_mod.collectStartup(alloc, io, cwd_z, home, .{})) |instr| {
        parts.appendSlice(alloc, instr) catch {};
        alloc.free(instr);
    } else |_| {}
    if (ask_mod.system_prompt_extra) |menu| {
        parts.appendSlice(alloc, "\n\n") catch {};
        parts.appendSlice(alloc, menu) catch {};
    }
    return parts.toOwnedSlice(alloc) catch alloc.dupe(u8, "") catch unreachable;
}

fn beforeBatchPerm(mode: []const u8) void {
    g_current_perm_mode = mode;
    swarm_bridge.setPermissionMode(mode);
}

fn shellSwarmBridge(alloc: std.mem.Allocator, io: std.Io, args: []const u8, perm_mode: []const u8) anyerror![]u8 {
    return swarm_bridge.executeSwarmTool(alloc, io, args, perm_mode);
}

pub fn makeShellHooks(tools_json: ?[]const u8) shell_mod.Hooks {
    swarm_bridge.setHumanPromptFn(shell_mod.interactiveHumanPrompt);
    return .{
        .exec_tool_fn = execToolBridge,
        .review_fn = reviewBridge,
        .copy_fn = copyBridge,
        .doctor_fn = doctorBridge,
        .swarm_fn = shellSwarmBridge,
        .before_tool_batch = beforeBatchPerm,
        .tools_json = tools_json,
    };
}
