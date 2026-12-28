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

var g_io: std.Io = undefined;
var g_io_ready: bool = false;

pub fn installBridge(io: std.Io) void {
    g_io = io;
    g_io_ready = true;
    ask_mod.tool_exec_bridge = execToolBridge;
    ask_mod.reviewer_bridge = reviewBridge;
}

fn execToolBridge(alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!ask_mod.ToolExecOut {
    var threaded = std.Io.Threaded.init(alloc, .{ .argv0 = .empty, .environ = .empty });
    defer threaded.deinit();
    const io = if (g_io_ready) g_io else threaded.io();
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

    // Route through the repo's shared tool implementations (file/git/shell/web).
    // Note: `ToolResult.output` / `err_msg` may be static literals or arena-owned
    // per repo convention (TUI callers do not free them either); we copy what we
    // return and never free the originals to avoid double-free / free-of-literal.
    const res = tools_mod.executeTool(alloc, null, cwd, .{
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

fn resolveReviewerApiKey(alloc: std.mem.Allocator, io: std.Io) !?[]u8 {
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
    if (parsed) |*p| {
        defer p.deinit();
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
