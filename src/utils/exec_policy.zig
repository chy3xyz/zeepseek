const std = @import("std");
const ZeepError = @import("error.zig").ZeepError;
const dangerous_patterns = @import("dangerous_patterns.zig");

pub const ApprovalMode = enum {
    prompt,
    auto_allow,
    auto_deny,

    pub fn fromString(s: []const u8) ?ApprovalMode {
        if (std.mem.eql(u8, s, "auto_allow")) return .auto_allow;
        if (std.mem.eql(u8, s, "auto_deny")) return .auto_deny;
        if (std.mem.eql(u8, s, "prompt")) return .prompt;
        return null;
    }

    pub fn toString(self: ApprovalMode) []const u8 {
        return switch (self) {
            .auto_allow => "auto_allow",
            .auto_deny => "auto_deny",
            .prompt => "prompt",
        };
    }
};

pub const ToolPermission = struct {
    name: []const u8,
    mode: ApprovalMode = .prompt,
    last_approved_ts: i64 = 0,
    deny_count: u32 = 0,
};

pub const ExecPolicy = struct {
    arena: std.heap.ArenaAllocator,
    backing_alloc: std.mem.Allocator,
    permissions: std.StringHashMap(ToolPermission),
    config_entries: std.StringHashMap(ApprovalMode),

    pub fn init(alloc: std.mem.Allocator) !*ExecPolicy {
        const policy = try alloc.create(ExecPolicy);
        errdefer alloc.destroy(policy);

        policy.arena = std.heap.ArenaAllocator.init(alloc);
        errdefer policy.arena.deinit();
        policy.backing_alloc = alloc;

        const a = policy.arena.allocator();
        policy.permissions = std.StringHashMap(ToolPermission).init(a);
        policy.config_entries = std.StringHashMap(ApprovalMode).init(a);

        try policy.initDefaults();

        return policy;
    }

    fn initDefaults(self: *ExecPolicy) !void {
        const a = self.arena.allocator();
        const default_tools = [_][]const u8{
            "shell",
            "file_read",
            "file_write",
            "file_edit",
            "git_status",
            "git_log",
            "git_diff",
            "git_commit",
            "glob",
            "grep",
            "web_search",
            "web_scrape",
        };

        for (default_tools) |name| {
            const owned = try a.dupe(u8, name);
            try self.permissions.put(owned, .{
                .name = owned,
                .mode = .prompt,
                .last_approved_ts = 0,
                .deny_count = 0,
            });
            try self.config_entries.put(owned, .prompt);
        }
    }

    pub fn deinit(self: *ExecPolicy) void {
        const alloc = self.backing_alloc;
        self.arena.deinit();
        alloc.destroy(self);
    }

    pub fn canExecute(self: *ExecPolicy, tool_name: []const u8) ApprovalMode {
        if (self.permissions.get(tool_name)) |perm| {
            return perm.mode;
        }
        return .prompt;
    }

    pub fn approve(self: *ExecPolicy, tool_name: []const u8) void {
        var tv: std.c.timeval = undefined;
        _ = std.c.gettimeofday(&tv, null);
        const now: i64 = @intCast(tv.sec);
        if (self.permissions.getPtr(tool_name)) |perm| {
            perm.mode = .auto_allow;
            perm.last_approved_ts = now;
        } else {
            const a = self.arena.allocator();
            const owned = a.dupe(u8, tool_name) catch return;
            self.permissions.put(owned, .{
                .name = owned,
                .mode = .auto_allow,
                .last_approved_ts = now,
                .deny_count = 0,
            }) catch return;
        }
        self.config_entries.put(tool_name, .auto_allow) catch return;
    }

    pub fn deny(self: *ExecPolicy, tool_name: []const u8) void {
        if (self.permissions.getPtr(tool_name)) |perm| {
            perm.mode = .auto_deny;
            perm.deny_count += 1;
        } else {
            const a = self.arena.allocator();
            const owned = a.dupe(u8, tool_name) catch return;
            self.permissions.put(owned, .{
                .name = owned,
                .mode = .auto_deny,
                .last_approved_ts = 0,
                .deny_count = 1,
            }) catch return;
        }
        self.config_entries.put(tool_name, .auto_deny) catch return;
    }

    pub fn setMode(self: *ExecPolicy, tool_name: []const u8, mode: ApprovalMode) void {
        if (self.permissions.getPtr(tool_name)) |perm| {
            perm.mode = mode;
        } else {
            const a = self.arena.allocator();
            const owned = a.dupe(u8, tool_name) catch return;
            self.permissions.put(owned, .{
                .name = owned,
                .mode = mode,
                .last_approved_ts = 0,
                .deny_count = 0,
            }) catch return;
        }
        self.config_entries.put(tool_name, mode) catch return;
    }

    pub fn loadFromConfig(self: *ExecPolicy, entries: []const ToolConfigEntry) void {
        for (entries) |entry| {
            self.setMode(entry.name, entry.mode);
        }
    }

    pub fn persistToConfig(self: *ExecPolicy, alloc: std.mem.Allocator) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);

        try buf.appendSlice(alloc, "# Tool execution policies\n");
        var iter = self.config_entries.iterator();
        while (iter.next()) |entry| {
            try buf.print(alloc, "tool.{s}.mode={s}\n", .{ entry.key_ptr.*, entry.value_ptr.toString() });
        }

        return try buf.toOwnedSlice(alloc);
    }

    pub fn listPermissions(self: *const ExecPolicy) []const ToolPermission {
        const a = @constCast(&self.arena).allocator();
        const result = a.alloc(ToolPermission, self.permissions.count()) catch return &.{};
        var iter = self.permissions.iterator();
        var i: usize = 0;
        while (iter.next()) |entry| : (i += 1) {
            result[i] = entry.value_ptr.*;
        }
        return result;
    }

    pub fn checkDangerous(self: *ExecPolicy, command: []const u8) ?dangerous_patterns.DangerousPattern {
        _ = self;
        return dangerous_patterns.checkDangerousCommand(command);
    }
};

pub const ToolConfigEntry = struct {
    name: []const u8,
    mode: ApprovalMode,
};

test "exec policy default is prompt" {
    const alloc = std.testing.allocator;
    var policy = try ExecPolicy.init(alloc);
    defer policy.deinit();

    try std.testing.expect(policy.canExecute("shell") == .prompt);
    try std.testing.expect(policy.canExecute("file_read") == .prompt);
    try std.testing.expect(policy.canExecute("unknown_tool") == .prompt);
}

test "exec policy approve" {
    const alloc = std.testing.allocator;
    var policy = try ExecPolicy.init(alloc);
    defer policy.deinit();

    policy.approve("shell");
    try std.testing.expect(policy.canExecute("shell") == .auto_allow);
}

test "exec policy deny" {
    const alloc = std.testing.allocator;
    var policy = try ExecPolicy.init(alloc);
    defer policy.deinit();

    policy.deny("shell");
    try std.testing.expect(policy.canExecute("shell") == .auto_deny);

    const perm = policy.permissions.get("shell");
    try std.testing.expect(perm.?.deny_count == 1);
}

test "exec policy setMode" {
    const alloc = std.testing.allocator;
    var policy = try ExecPolicy.init(alloc);
    defer policy.deinit();

    policy.setMode("shell", .auto_allow);
    try std.testing.expect(policy.canExecute("shell") == .auto_allow);

    policy.setMode("shell", .prompt);
    try std.testing.expect(policy.canExecute("shell") == .prompt);
}

test "exec policy persistToConfig" {
    const alloc = std.testing.allocator;
    var policy = try ExecPolicy.init(alloc);
    defer policy.deinit();

    policy.setMode("shell", .auto_allow);
    const config = try policy.persistToConfig(alloc);
    defer alloc.free(config);

    try std.testing.expect(std.mem.indexOf(u8, config, "tool.shell.mode=auto_allow") != null);
}

test "approval mode fromString" {
    try std.testing.expect(ApprovalMode.fromString("auto_allow") == .auto_allow);
    try std.testing.expect(ApprovalMode.fromString("auto_deny") == .auto_deny);
    try std.testing.expect(ApprovalMode.fromString("prompt") == .prompt);
    try std.testing.expect(ApprovalMode.fromString("invalid") == null);
}

test "approval mode toString" {
    try std.testing.expect(std.mem.eql(u8, ApprovalMode.toString(.auto_allow), "auto_allow"));
    try std.testing.expect(std.mem.eql(u8, ApprovalMode.toString(.auto_deny), "auto_deny"));
    try std.testing.expect(std.mem.eql(u8, ApprovalMode.toString(.prompt), "prompt"));
}
