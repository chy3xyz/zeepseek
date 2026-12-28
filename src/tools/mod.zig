const std = @import("std");
const sandbox_mod = @import("../utils/sandbox.zig");
const Sandbox = sandbox_mod.Sandbox;
const ApprovalMode = sandbox_mod.ApprovalMode;

pub const shell = @import("shell.zig");
pub const file = @import("file.zig");
pub const git = @import("git.zig");
pub const web = @import("web.zig");

pub const ToolCall = struct {
    index: usize,
    name: []const u8,
    arguments: []const u8,
};

pub const ToolResult = struct {
    success: bool,
    output: []const u8,
    err_msg: ?[]const u8 = null,
    sandbox_violation: bool = false,
    execution_denied: bool = false,

    pub fn formatResult(self: *const ToolResult, alloc: std.mem.Allocator) ![]const u8 {
        if (self.success) {
            return alloc.dupe(u8, self.output);
        }
        if (self.sandbox_violation) {
            return std.fmt.allocPrint(alloc, "[sandbox violation] {s}", .{self.err_msg orelse "blocked"});
        }
        if (self.execution_denied) {
            return std.fmt.allocPrint(alloc, "[denied] {s}", .{self.err_msg orelse "user denied"});
        }
        return std.fmt.allocPrint(alloc, "[error] {s}", .{self.err_msg orelse "unknown error"});
    }
};

pub const ExecutionEvent = union(enum) {
    tool_call: ToolCall,
    tool_result: struct {
        call: ToolCall,
        result: ToolResult,
    },
    approval_request: struct {
        call: ToolCall,
        description: []const u8,
    },
};

/// Parse JSON arguments into a string hashmap for easy access.
/// Caller must free the returned HashMap.
/// Parse JSON arguments into a string hashmap for easy access.
/// Values are properly JSON-unescaped (`\n`, `\"`, `\uXXXX`, etc.) via `std.json`.
/// Ownership: each entry stores key+value in one contiguous allocation;
/// release the map with `freeArgs` (never free `map.get(...)` directly).
pub fn parseArgs(alloc: std.mem.Allocator, json_args: []const u8) !std.StringHashMap([]const u8) {
    var map = std.StringHashMap([]const u8).init(alloc);
    var blocks = std.ArrayList([]u8).empty;
    defer blocks.deinit(alloc);
    errdefer {
        for (blocks.items) |b| alloc.free(b);
        map.deinit();
    }

    const trimmed = std.mem.trim(u8, json_args, " \t\r\n");
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch blk: {
        // Tolerate models wrapping JSON in ```json ... ``` fences.
        var unfenced = trimmed;
        if (std.mem.startsWith(u8, unfenced, "```")) {
            if (std.mem.indexOfScalar(u8, unfenced, '\n')) |nl| {
                unfenced = std.mem.trim(u8, unfenced[nl + 1 ..], " \t\r\n");
                if (std.mem.endsWith(u8, unfenced, "```")) unfenced = unfenced[0 .. unfenced.len - 3];
            }
        }
        break :blk std.json.parseFromSlice(std.json.Value, alloc, unfenced, .{}) catch return error.InvalidArguments;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidArguments;

    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;

        var val_bytes: []const u8 = "";
        var temp_val: ?[]u8 = null;
        defer if (temp_val) |tv| alloc.free(tv);
        switch (val) {
            .string => |s| val_bytes = s,
            .integer => |n| {
                temp_val = try std.fmt.allocPrint(alloc, "{d}", .{n});
                val_bytes = temp_val.?;
            },
            .float => |f| {
                temp_val = try std.fmt.allocPrint(alloc, "{d}", .{f});
                val_bytes = temp_val.?;
            },
            .bool => |b| val_bytes = if (b) "true" else "false",
            .null => val_bytes = "",
            .object, .array => {
                temp_val = std.json.Stringify.valueAlloc(alloc, val, .{}) catch return error.InvalidArguments;
                val_bytes = temp_val.?;
            },
            else => val_bytes = "",
        }

        const block = try alloc.alloc(u8, key.len + val_bytes.len);
        @memcpy(block[0..key.len], key);
        @memcpy(block[key.len..], val_bytes);
        blocks.append(alloc, block) catch |err| {
            alloc.free(block);
            return err;
        };
        try map.put(block[0..key.len], block[key.len..]);
    }

    return map;
}

pub fn freeArgs(alloc: std.mem.Allocator, map: *std.StringHashMap([]const u8)) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        const v = entry.value_ptr.*;
        const start: [*]const u8 = v.ptr - k.len;
        alloc.free(start[0 .. k.len + v.len]);
    }
    map.deinit();
}

/// Check if a tool call requires approval based on sandbox policy.
pub fn requiresApproval(sandbox: ?*Sandbox, call: ToolCall) bool {
    const sb = sandbox orelse return false;
    if (std.mem.eql(u8, call.name, "shell")) {
        return sb.shell_mode == .prompt;
    }
    if (std.mem.eql(u8, call.name, "file_write") or std.mem.eql(u8, call.name, "file_edit")) {
        return sb.file_write_mode == .prompt;
    }
    if (std.mem.eql(u8, call.name, "git_commit")) {
        return sb.git_mode == .prompt;
    }
    return false;
}

/// Build a human-readable description of a tool call for approval UI.
pub fn describeToolCall(alloc: std.mem.Allocator, call: ToolCall) ![]const u8 {
    var map = parseArgs(alloc, call.arguments) catch {
        return std.fmt.allocPrint(alloc, "{s}({s})", .{ call.name, call.arguments });
    };
    defer freeArgs(alloc, &map);

    if (std.mem.eql(u8, call.name, "shell")) {
        const cmd = map.get("command") orelse "(unknown)";
        return std.fmt.allocPrint(alloc, "Run shell command: {s}", .{cmd});
    }
    if (std.mem.eql(u8, call.name, "file_read")) {
        const path = map.get("path") orelse "(unknown)";
        return std.fmt.allocPrint(alloc, "Read file: {s}", .{path});
    }
    if (std.mem.eql(u8, call.name, "file_write")) {
        const path = map.get("path") orelse "(unknown)";
        return std.fmt.allocPrint(alloc, "Write file: {s}", .{path});
    }
    if (std.mem.eql(u8, call.name, "file_edit")) {
        const path = map.get("path") orelse "(unknown)";
        return std.fmt.allocPrint(alloc, "Edit file: {s}", .{path});
    }
    if (std.mem.eql(u8, call.name, "git_status")) {
        return alloc.dupe(u8, "Check git status");
    }
    if (std.mem.eql(u8, call.name, "git_commit")) {
        const msg = map.get("message") orelse "(unknown)";
        return std.fmt.allocPrint(alloc, "Git commit: {s}", .{msg});
    }
    if (std.mem.eql(u8, call.name, "web_search")) {
        const query = map.get("query") orelse "(unknown)";
        return std.fmt.allocPrint(alloc, "Web search: {s}", .{query});
    }
    if (std.mem.eql(u8, call.name, "web_scrape")) {
        const url = map.get("url") orelse "(unknown)";
        return std.fmt.allocPrint(alloc, "Fetch URL: {s}", .{url});
    }
    if (std.mem.eql(u8, call.name, "read_tool_result")) {
        const id = map.get("id") orelse "";
        if (id.len > 0) return std.fmt.allocPrint(alloc, "Read stored tool result {s}", .{id});
        const q = map.get("query") orelse "";
        return std.fmt.allocPrint(alloc, "Search stored tool results for '{s}'", .{q});
    }

    return std.fmt.allocPrint(alloc, "{s}({s})", .{ call.name, call.arguments });
}

/// Execute a tool call. Returns the result.
/// Does NOT handle approval — caller should check requiresApproval first.
pub fn executeTool(
    alloc: std.mem.Allocator,
    sandbox: ?*Sandbox,
    cwd: []const u8,
    call: ToolCall,
) !ToolResult {
    if (std.mem.eql(u8, call.name, "shell")) {
        return shell.execute(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "file_read")) {
        return file.executeRead(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "file_write")) {
        return file.executeWrite(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "file_edit")) {
        return file.executeEdit(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "glob")) {
        return file.executeGlob(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "grep")) {
        return file.executeGrep(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "git_status")) {
        return git.executeStatus(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "git_log")) {
        return git.executeLog(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "git_diff")) {
        return git.executeDiff(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "git_commit")) {
        return git.executeCommit(alloc, sandbox, cwd, call);
    }
    if (std.mem.eql(u8, call.name, "web_search")) {
        return web.executeSearch(alloc, sandbox, call);
    }
    if (std.mem.eql(u8, call.name, "web_scrape")) {
        return web.executeScrape(alloc, sandbox, call);
    }

    return ToolResult{
        .success = false,
        .output = "",
        .err_msg = "Unknown tool",
    };
}

test "parseArgs simple object" {
    const alloc = std.testing.allocator;
    var map = try parseArgs(alloc, "{\"command\":\"ls -la\",\"path\":\"/tmp\"}");
    defer freeArgs(alloc, &map);

    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqualSlices(u8, "ls -la", map.get("command").?);
    try std.testing.expectEqualSlices(u8, "/tmp", map.get("path").?);
}

test "parseArgs nested string" {
    const alloc = std.testing.allocator;
    var map = try parseArgs(alloc, "{\"message\":\"hello world\"}");
    defer freeArgs(alloc, &map);

    try std.testing.expectEqualSlices(u8, "hello world", map.get("message").?);
}

test "describeToolCall shell" {
    const alloc = std.testing.allocator;
    const desc = try describeToolCall(alloc, .{
        .index = 0,
        .name = "shell",
        .arguments = "{\"command\":\"ls -la\"}",
    });
    defer alloc.free(desc);
    try std.testing.expectEqualSlices(u8, "Run shell command: ls -la", desc);
}

test "parseArgs unescapes newlines, quotes, unicode and supports numbers" {
    const alloc = std.testing.allocator;
    var map = try parseArgs(alloc, "{\"content\":\"line1\\nline2 \\\"quoted\\\" \\u4e2d\\u6587\",\"count\":42,\"flag\":true}");
    defer freeArgs(alloc, &map);

    try std.testing.expectEqualStrings("line1\nline2 \"quoted\" 中文", map.get("content").?);
    try std.testing.expectEqualStrings("42", map.get("count").?);
    try std.testing.expectEqualStrings("true", map.get("flag").?);
}
