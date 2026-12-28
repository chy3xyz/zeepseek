//! Agent profiles (fx-inspired): directory-backed profile loading, validation,
//! repo-profile path containment, tool/MCP filtering, and permission resolution.

const std = @import("std");

pub const PromptMode = enum { append, replace };

pub const Profile = struct {
    name: []u8,
    description: []u8,
    tools: ?[][]u8 = null,
    mcp_servers: ?[][]u8 = null,
    permission_mode: ?[]u8 = null,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,
    prompt_mode: PromptMode = .append,
    instructions: ?[]u8 = null,
    is_repo_profile: bool = false,

    pub fn deinit(self: *Profile, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.description);
        if (self.tools) |list| freeStringList(alloc, list);
        if (self.mcp_servers) |list| freeStringList(alloc, list);
        if (self.permission_mode) |s| alloc.free(s);
        if (self.model) |s| alloc.free(s);
        if (self.effort) |s| alloc.free(s);
        if (self.instructions) |s| alloc.free(s);
    }

    pub fn builtinMain(alloc: std.mem.Allocator) !Profile {
        return builtinWithName(alloc, "main");
    }
};

fn builtinWithName(alloc: std.mem.Allocator, name: []const u8) !Profile {
    var result = try initEmpty(alloc, name);
    errdefer result.deinit(alloc);
    const desc = try alloc.dupe(u8, "Main agent with every tool");
    alloc.free(result.description);
    result.description = desc;
    return result;
}

pub const Limits = struct {
    profile_json_bytes: usize = 64 * 1024,
    prompt_md_bytes: usize = 256 * 1024,
};

pub fn validProfileName(name: []const u8) bool {
    if (name.len < 1 or name.len > 64) return false;
    for (name) |c| {
        switch (c) {
            'a'...'z', '0'...'9', '-', '_' => {},
            else => return false,
        }
    }
    return true;
}

fn initEmpty(alloc: std.mem.Allocator, name: []const u8) !Profile {
    const owned_name = try alloc.dupe(u8, name);
    errdefer alloc.free(owned_name);
    const desc = try alloc.dupe(u8, "");
    return .{ .name = owned_name, .description = desc };
}

fn freeStringList(alloc: std.mem.Allocator, list: [][]u8) void {
    for (list) |item| alloc.free(item);
    alloc.free(list);
}

fn dupeReplace(alloc: std.mem.Allocator, field: *?[]u8, value: []const u8) !void {
    const copy = try alloc.dupe(u8, value);
    if (field.*) |old| alloc.free(old);
    field.* = copy;
}

fn isWithinBase(base_real: []const u8, target_real: []const u8) bool {
    if (std.mem.eql(u8, base_real, target_real)) return true;
    if (std.mem.eql(u8, base_real, "/")) return std.mem.startsWith(u8, target_real, "/");
    if (target_real.len > base_real.len and std.mem.startsWith(u8, target_real, base_real)) {
        return target_real[base_real.len] == '/';
    }
    return false;
}

fn realPathOf(io: std.Io, abs_path: []const u8, buf: []u8) ![]const u8 {
    const n = try std.Io.Dir.cwd().realPathFile(io, abs_path, buf);
    return buf[0..n];
}

fn readLimitedFile(io: std.Io, abs_path: []const u8, alloc: std.mem.Allocator, limit: usize, is_repo_profile: bool) ![]u8 {
    const st = try std.Io.Dir.cwd().statFile(io, abs_path, .{});
    if (st.kind != .file) {
        return if (is_repo_profile) error.UnsafeProfilePath else error.InvalidProfile;
    }
    return std.Io.Dir.cwd().readFileAlloc(io, abs_path, alloc, .limited(limit)) catch |err| switch (err) {
        error.StreamTooLong => error.FileTooBig,
        else => err,
    };
}

fn parseStringList(alloc: std.mem.Allocator, value: std.json.Value) !?[][]u8 {
    switch (value) {
        .null => return null,
        .array => |arr| {
            const list = try alloc.alloc([]u8, arr.items.len);
            var filled: usize = 0;
            errdefer {
                for (list[0..filled]) |item| alloc.free(item);
                alloc.free(list);
            }
            for (arr.items) |item| {
                if (item != .string) return error.InvalidProfile;
                list[filled] = try alloc.dupe(u8, item.string);
                filled += 1;
            }
            return list;
        },
        else => return error.InvalidProfile,
    }
}

fn normalizedPermission(mode: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, mode, "ask")) return "ask";
    if (std.mem.eql(u8, mode, "auto")) return "auto";
    if (std.mem.eql(u8, mode, "full-access") or std.mem.eql(u8, mode, "yolo")) return "full-access";
    return null;
}

fn validEffort(effort: []const u8) bool {
    const accepted = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
    for (accepted) |level| {
        if (std.ascii.eqlIgnoreCase(effort, level)) return true;
    }
    return false;
}

pub fn loadFromDir(
    alloc: std.mem.Allocator,
    io: std.Io,
    base_dir: []const u8,
    name: []const u8,
    is_repo_profile: bool,
    limits: Limits,
) !Profile {
    if (!validProfileName(name)) return error.InvalidProfileName;

    const profile_dir_path = try std.fs.path.join(alloc, &.{ base_dir, name });
    defer alloc.free(profile_dir_path);
    const json_path = try std.fs.path.join(alloc, &.{ profile_dir_path, "profile.json" });
    defer alloc.free(json_path);
    const prompt_path = try std.fs.path.join(alloc, &.{ profile_dir_path, "prompt.md" });
    defer alloc.free(prompt_path);

    var base_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var file_real_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

    var base_real: []const u8 = "";
    if (is_repo_profile) {
        base_real = try realPathOf(io, base_dir, &base_real_buf);
        const json_real = try realPathOf(io, json_path, &file_real_buf);
        if (!isWithinBase(base_real, json_real)) return error.UnsafeProfilePath;
    }

    const json_bytes = try readLimitedFile(io, json_path, alloc, limits.profile_json_bytes, is_repo_profile);
    defer alloc.free(json_bytes);

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProfile,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidProfile;
    const obj = parsed.value.object;

    const desc_val = obj.get("description") orelse return error.InvalidProfile;
    if (desc_val != .string or desc_val.string.len == 0) return error.InvalidProfile;

    var result = try initEmpty(alloc, name);
    errdefer result.deinit(alloc);
    result.is_repo_profile = is_repo_profile;

    const desc_copy = try alloc.dupe(u8, desc_val.string);
    alloc.free(result.description);
    result.description = desc_copy;

    if (obj.get("tools")) |v| {
        result.tools = try parseStringList(alloc, v);
    }
    if (obj.get("mcp_servers")) |v| {
        result.mcp_servers = try parseStringList(alloc, v);
    }

    if (obj.get("permission_mode")) |v| {
        switch (v) {
            .null => {},
            .string => |s| {
                const normalized = normalizedPermission(s) orelse return error.InvalidProfile;
                if (!is_repo_profile) {
                    try dupeReplace(alloc, &result.permission_mode, normalized);
                }
            },
            else => return error.InvalidProfile,
        }
    }

    if (obj.get("model")) |v| {
        switch (v) {
            .null => {},
            .string => |s| {
                if (s.len == 0) return error.InvalidProfile;
                try dupeReplace(alloc, &result.model, s);
            },
            else => return error.InvalidProfile,
        }
    }

    if (obj.get("effort")) |v| {
        switch (v) {
            .null => {},
            .string => |s| {
                if (!validEffort(s)) return error.InvalidProfile;
                try dupeReplace(alloc, &result.effort, s);
            },
            else => return error.InvalidProfile,
        }
    }

    if (obj.get("prompt")) |v| {
        switch (v) {
            .null => {},
            .string => |s| {
                if (std.mem.eql(u8, s, "append")) {
                    result.prompt_mode = .append;
                } else if (std.mem.eql(u8, s, "replace")) {
                    result.prompt_mode = .replace;
                } else {
                    return error.InvalidProfile;
                }
            },
            else => return error.InvalidProfile,
        }
    }

    const has_prompt = blk: {
        if (is_repo_profile) {
            const prompt_real = realPathOf(io, prompt_path, &file_real_buf) catch |err| switch (err) {
                error.FileNotFound => break :blk false,
                else => return err,
            };
            if (!isWithinBase(base_real, prompt_real)) return error.UnsafeProfilePath;
        }
        const st = std.Io.Dir.cwd().statFile(io, prompt_path, .{}) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        if (st.kind != .file) {
            return if (is_repo_profile) error.UnsafeProfilePath else error.InvalidProfile;
        }
        break :blk true;
    };
    if (has_prompt) {
        result.instructions = try readLimitedFile(io, prompt_path, alloc, limits.prompt_md_bytes, is_repo_profile);
    }

    return result;
}

pub fn find(
    alloc: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    home: ?[]const u8,
    name: []const u8,
    limits: Limits,
) !Profile {
    if (!validProfileName(name)) return error.InvalidProfileName;

    if (home) |home_dir| {
        const home_base = try std.fs.path.join(alloc, &.{ home_dir, ".zeepseek", "agents" });
        defer alloc.free(home_base);
        const from_home = loadFromDir(alloc, io, home_base, name, false, limits) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
        if (from_home) |p| return p;
    }

    const repo_base = try std.fs.path.join(alloc, &.{ cwd, ".zeepseek", "agents" });
    defer alloc.free(repo_base);
    const from_repo = loadFromDir(alloc, io, repo_base, name, true, limits) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => return err,
    };
    if (from_repo) |p| return p;

    if (std.mem.eql(u8, name, "main") or std.mem.eql(u8, name, "agent")) {
        return builtinWithName(alloc, name);
    }
    return error.ProfileNotFound;
}

fn matchPattern(pattern: []const u8, value: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*")) return true;
    if (std.mem.endsWith(u8, pattern, "*")) {
        return std.mem.startsWith(u8, value, pattern[0 .. pattern.len - 1]);
    }
    return std.mem.eql(u8, pattern, value);
}

fn isEntryAllowed(list: ?[][]u8, entry_name: []const u8) bool {
    const items = list orelse return true;

    for (items) |item| {
        if (item.len > 1 and item[0] == '!') {
            if (matchPattern(item[1..], entry_name)) return false;
        }
    }

    for (items) |item| {
        if (item.len > 0 and item[0] != '!') {
            if (matchPattern(item, entry_name)) return true;
        }
    }
    return false;
}

pub fn isToolAllowed(profile: *const Profile, tool_name: []const u8) bool {
    return isEntryAllowed(profile.tools, tool_name);
}

pub fn isMcpServerAllowed(profile: *const Profile, server_name: []const u8) bool {
    return isEntryAllowed(profile.mcp_servers, server_name);
}

fn permissionRank(mode: []const u8) u8 {
    if (std.mem.eql(u8, mode, "ask")) return 3;
    if (std.mem.eql(u8, mode, "auto")) return 2;
    if (std.mem.eql(u8, mode, "full-access") or std.mem.eql(u8, mode, "yolo")) return 1;
    return 3;
}

fn permissionLiteral(rank: u8) []const u8 {
    return switch (rank) {
        3 => "ask",
        2 => "auto",
        else => "full-access",
    };
}

pub fn effectivePermissionMode(profile: *const Profile, parent_mode: []const u8) []const u8 {
    const parent_rank = permissionRank(parent_mode);
    const profile_rank: u8 = if (profile.permission_mode) |pm| permissionRank(pm) else parent_rank;
    return permissionLiteral(@max(parent_rank, profile_rank));
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

fn writeRel(io: std.Io, tmp: *std.testing.TmpDir, rel_path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(rel_path)) |parent| {
        try tmp.dir.createDirPath(io, parent);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = rel_path, .data = content });
}

fn join2(alloc: std.mem.Allocator, a: []const u8, b: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ a, b });
}

test "validProfileName accepts allowed charset and lengths" {
    try std.testing.expect(validProfileName("main"));
    try std.testing.expect(validProfileName("a"));
    try std.testing.expect(validProfileName("code-reviewer_2"));
    const sixty_four = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expectEqual(@as(usize, 64), sixty_four.len);
    try std.testing.expect(validProfileName(sixty_four));

    try std.testing.expect(!validProfileName(""));
    try std.testing.expect(!validProfileName("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(!validProfileName("Main"));
    try std.testing.expect(!validProfileName("has space"));
    try std.testing.expect(!validProfileName("../escape"));
    try std.testing.expect(!validProfileName("a/b"));
    try std.testing.expect(!validProfileName("a.b"));
}

test "builtinMain has expected fields and frees cleanly" {
    const alloc = std.testing.allocator;
    var p = try Profile.builtinMain(alloc);
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("main", p.name);
    try std.testing.expectEqualStrings("Main agent with every tool", p.description);
    try std.testing.expect(p.tools == null);
    try std.testing.expect(p.mcp_servers == null);
    try std.testing.expect(p.permission_mode == null);
    try std.testing.expect(p.model == null);
    try std.testing.expect(p.effort == null);
    try std.testing.expect(p.prompt_mode == .append);
    try std.testing.expect(p.instructions == null);
    try std.testing.expect(!p.is_repo_profile);
    try std.testing.expect(isToolAllowed(&p, "anything"));
}

test "loadFromDir loads full user profile with prompt.md and normalizes values" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "agents/code-reviewer/profile.json",
        \\{
        \\  "description": "Reviews code",
        \\  "tools": ["read_file", "grep", "!shell"],
        \\  "mcp_servers": ["github", "linear"],
        \\  "permission_mode": "yolo",
        \\  "model": "deepseek-chat",
        \\  "effort": "High",
        \\  "prompt": "replace",
        \\  "unknown_key": {"nested": true}
        \\}
    );
    try writeRel(io, &tmp, "agents/code-reviewer/prompt.md", "# Review instructions\nBe thorough.\n");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = try join2(alloc, buf[0..n], "agents");
    defer alloc.free(base);

    var p = try loadFromDir(alloc, io, base, "code-reviewer", false, .{});
    defer p.deinit(alloc);

    try std.testing.expectEqualStrings("code-reviewer", p.name);
    try std.testing.expectEqualStrings("Reviews code", p.description);
    try std.testing.expectEqual(@as(usize, 3), p.tools.?.len);
    try std.testing.expectEqualStrings("!shell", p.tools.?[2]);
    try std.testing.expectEqual(@as(usize, 2), p.mcp_servers.?.len);
    try std.testing.expectEqualStrings("full-access", p.permission_mode.?);
    try std.testing.expectEqualStrings("deepseek-chat", p.model.?);
    try std.testing.expectEqualStrings("High", p.effort.?);
    try std.testing.expect(p.prompt_mode == .replace);
    try std.testing.expectEqualStrings("# Review instructions\nBe thorough.\n", p.instructions.?);
    try std.testing.expect(!p.is_repo_profile);
}

test "loadFromDir defaults prompt_mode to append and handles JSON null lists" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "base/defaulty/profile.json",
        \\{"description":"Defaulty","tools":null,"mcp_servers":null,"permission_mode":null}
    );

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = try join2(alloc, buf[0..n], "base");
    defer alloc.free(base);

    var p = try loadFromDir(alloc, io, base, "defaulty", false, .{});
    defer p.deinit(alloc);
    try std.testing.expect(p.prompt_mode == .append);
    try std.testing.expect(p.tools == null);
    try std.testing.expect(p.mcp_servers == null);
    try std.testing.expect(p.permission_mode == null);
    try std.testing.expect(p.instructions == null);
}

test "loadFromDir rejects missing or empty description without leaks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "base/no-desc/profile.json", "{\"model\":\"x\"}");
    try writeRel(io, &tmp, "base/empty-desc/profile.json", "{\"description\":\"\"}");
    try writeRel(io, &tmp, "base/not-obj/profile.json", "[1,2,3]");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = try join2(alloc, buf[0..n], "base");
    defer alloc.free(base);

    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "no-desc", false, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "empty-desc", false, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "not-obj", false, .{}));
}

test "loadFromDir rejects invalid permission_mode, effort, prompt and list types without leaks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "base/badperm/profile.json", "{\"description\":\"x\",\"permission_mode\":\"root\"}");
    try writeRel(io, &tmp, "base/badeffort/profile.json", "{\"description\":\"x\",\"effort\":\"ultra\"}");
    try writeRel(io, &tmp, "base/badprompt/profile.json", "{\"description\":\"x\",\"prompt\":\"prepend\"}");
    try writeRel(io, &tmp, "base/badtools/profile.json", "{\"description\":\"x\",\"tools\":[\"ok\",123]}");
    try writeRel(io, &tmp, "base/badmodel/profile.json", "{\"description\":\"x\",\"model\":\"\"}");
    try writeRel(io, &tmp, "base/badjson/profile.json", "{not json");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = try join2(alloc, buf[0..n], "base");
    defer alloc.free(base);

    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "badperm", false, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "badeffort", false, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "badprompt", false, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "badtools", false, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "badmodel", false, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "badjson", false, .{}));
}

test "loadFromDir validates name and size limits" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "base/small/profile.json", "{\"description\":\"small enough profile description\",\"tools\":[\"a\"]}");
    try writeRel(io, &tmp, "base/small/prompt.md", "0123456789012345678901234567890123456789");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = try join2(alloc, buf[0..n], "base");
    defer alloc.free(base);

    try std.testing.expectError(error.InvalidProfileName, loadFromDir(alloc, io, base, "../small", false, .{}));
    try std.testing.expectError(error.FileTooBig, loadFromDir(alloc, io, base, "small", false, .{ .profile_json_bytes = 16 }));
    try std.testing.expectError(error.FileTooBig, loadFromDir(alloc, io, base, "small", false, .{ .prompt_md_bytes = 16 }));
}

test "repo profile drops permission_mode while user profile keeps it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "user-agents/agentx/profile.json", "{\"description\":\"U\",\"permission_mode\":\"auto\"}");
    try writeRel(io, &tmp, "repo-agents/agentx/profile.json", "{\"description\":\"R\",\"permission_mode\":\"auto\"}");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const user_base = try join2(alloc, buf[0..n], "user-agents");
    defer alloc.free(user_base);
    const repo_base = try join2(alloc, buf[0..n], "repo-agents");
    defer alloc.free(repo_base);

    var user_p = try loadFromDir(alloc, io, user_base, "agentx", false, .{});
    defer user_p.deinit(alloc);
    try std.testing.expectEqualStrings("auto", user_p.permission_mode.?);
    try std.testing.expect(!user_p.is_repo_profile);

    var repo_p = try loadFromDir(alloc, io, repo_base, "agentx", true, .{});
    defer repo_p.deinit(alloc);
    try std.testing.expect(repo_p.permission_mode == null);
    try std.testing.expect(repo_p.is_repo_profile);
}

test "isToolAllowed and isMcpServerAllowed handle null, empty, wildcard and exclusions" {
    var p = Profile{ .name = undefined, .description = undefined };

    p.tools = null;
    try std.testing.expect(isToolAllowed(&p, "shell"));

    var empty_list = [_][]u8{};
    p.tools = empty_list[0..0];
    try std.testing.expect(!isToolAllowed(&p, "shell"));

    const Case = struct { items: []const []const u8, tool: []const u8, expected: bool };
    const cases = [_]Case{
        .{ .items = &.{"read_file"}, .tool = "read_file", .expected = true },
        .{ .items = &.{"read_file"}, .tool = "shell", .expected = false },
        .{ .items = &.{"*"}, .tool = "shell", .expected = true },
        .{ .items = &.{ "*", "!shell" }, .tool = "shell", .expected = false },
        .{ .items = &.{ "*", "!shell" }, .tool = "read_file", .expected = true },
        .{ .items = &.{ "read_file", "!read_file" }, .tool = "read_file", .expected = false },
        .{ .items = &.{ "*", "!mcp_*" }, .tool = "mcp_github", .expected = false },
        .{ .items = &.{ "*", "!mcp_*" }, .tool = "grep", .expected = true },
        .{ .items = &.{"!*"}, .tool = "read_file", .expected = false },
        .{ .items = &.{"!shell"}, .tool = "read_file", .expected = false },
    };
    for (cases) |tc| {
        const list = try allocMutableStrings(tc.items);
        defer std.testing.allocator.free(list);
        p.tools = list;
        try std.testing.expectEqual(tc.expected, isToolAllowed(&p, tc.tool));
    }

    p.mcp_servers = null;
    try std.testing.expect(isMcpServerAllowed(&p, "github"));
    var mcp_items = [_][]u8{ @constCast("*"), @constCast("!github") };
    p.mcp_servers = mcp_items[0..];
    try std.testing.expect(!isMcpServerAllowed(&p, "github"));
    try std.testing.expect(isMcpServerAllowed(&p, "linear"));
}

fn allocMutableStrings(items: []const []const u8) ![][]u8 {
    const mutable = try std.testing.allocator.alloc([]u8, items.len);
    for (items, 0..) |it, i| mutable[i] = @constCast(it);
    return mutable;
}

test "effectivePermissionMode resolves full strictness matrix to literals" {
    const modes = [_][]const u8{ "ask", "auto", "full-access", "yolo" };
    const ranks = [_]u8{ 3, 2, 1, 1 };

    for (modes, 0..) |pmode, pi| {
        for (modes, 0..) |parent, gi| {
            const expected_rank = @max(ranks[pi], ranks[gi]);
            const expected = switch (expected_rank) {
                3 => "ask",
                2 => "auto",
                else => "full-access",
            };
            var p = Profile{ .name = undefined, .description = undefined, .permission_mode = @constCast(pmode) };
            try std.testing.expectEqualStrings(expected, effectivePermissionMode(&p, parent));
        }
    }

    var null_p = Profile{ .name = undefined, .description = undefined, .permission_mode = null };
    try std.testing.expectEqualStrings("ask", effectivePermissionMode(&null_p, "ask"));
    try std.testing.expectEqualStrings("auto", effectivePermissionMode(&null_p, "auto"));
    try std.testing.expectEqualStrings("full-access", effectivePermissionMode(&null_p, "full-access"));
    try std.testing.expectEqualStrings("full-access", effectivePermissionMode(&null_p, "yolo"));
}

test "repo profile symlink escape on profile.json returns UnsafeProfilePath without leak" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "outside.json", "{\"description\":\"outside escape\",\"permission_mode\":\"auto\"}");
    try tmp.dir.createDirPath(io, "base/escape");
    try writeRel(io, &tmp, "base/ok/profile.json", "{\"description\":\"inside\"}");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const outside_abs = try join2(alloc, root, "outside.json");
    defer alloc.free(outside_abs);
    const link_rel = "base/escape/profile.json";
    try tmp.dir.symLink(io, outside_abs, link_rel, .{});

    const base = try join2(alloc, root, "base");
    defer alloc.free(base);

    try std.testing.expectError(error.UnsafeProfilePath, loadFromDir(alloc, io, base, "escape", true, .{}));

    // Non-repo load of same symlinked file succeeds.
    var p = try loadFromDir(alloc, io, base, "escape", false, .{});
    defer p.deinit(alloc);
    try std.testing.expectEqualStrings("outside escape", p.description);
}

test "repo profile symlink escape on prompt.md and symlinked profile dir rejected" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "secret_prompt.md", "secret outside prompt");
    try writeRel(io, &tmp, "base/promptlink/profile.json", "{\"description\":\"has escaping prompt\"}");
    try writeRel(io, &tmp, "outside_dir/profile.json", "{\"description\":\"outside dir\"}");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const prompt_abs = try join2(alloc, root, "secret_prompt.md");
    defer alloc.free(prompt_abs);
    try tmp.dir.symLink(io, prompt_abs, "base/promptlink/prompt.md", .{});

    const outside_dir_abs = try join2(alloc, root, "outside_dir");
    defer alloc.free(outside_dir_abs);
    try tmp.dir.symLink(io, outside_dir_abs, "base/dirlink", .{});

    const base = try join2(alloc, root, "base");
    defer alloc.free(base);

    try std.testing.expectError(error.UnsafeProfilePath, loadFromDir(alloc, io, base, "promptlink", true, .{}));
    try std.testing.expectError(error.UnsafeProfilePath, loadFromDir(alloc, io, base, "dirlink", true, .{}));
}

test "loadFromDir rejects non-regular profile.json" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "base/dirjson/profile.json");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = try join2(alloc, buf[0..n], "base");
    defer alloc.free(base);

    try std.testing.expectError(error.UnsafeProfilePath, loadFromDir(alloc, io, base, "dirjson", true, .{}));
    try std.testing.expectError(error.InvalidProfile, loadFromDir(alloc, io, base, "dirjson", false, .{}));
}

test "find precedence: home overrides repo, repo overrides builtin, agent fallback" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "home/.zeepseek/agents/coder/profile.json", "{\"description\":\"Home coder\"}");
    try writeRel(io, &tmp, "repo/.zeepseek/agents/coder/profile.json", "{\"description\":\"Repo coder\",\"permission_mode\":\"auto\"}");
    try writeRel(io, &tmp, "repo/.zeepseek/agents/localonly/profile.json", "{\"description\":\"Repo local only\"}");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const home = try join2(alloc, root, "home");
    defer alloc.free(home);
    const repo = try join2(alloc, root, "repo");
    defer alloc.free(repo);

    var p1 = try find(alloc, io, repo, home, "coder", .{});
    defer p1.deinit(alloc);
    try std.testing.expectEqualStrings("Home coder", p1.description);
    try std.testing.expect(!p1.is_repo_profile);

    var p2 = try find(alloc, io, repo, home, "localonly", .{});
    defer p2.deinit(alloc);
    try std.testing.expectEqualStrings("Repo local only", p2.description);
    try std.testing.expect(p2.is_repo_profile);

    // Neither home nor repo has main -> builtin main.
    var p3 = try find(alloc, io, repo, home, "main", .{});
    defer p3.deinit(alloc);
    try std.testing.expectEqualStrings("Main agent with every tool", p3.description);
    try std.testing.expect(!p3.is_repo_profile);

    // Repo main overrides builtin main.
    try writeRel(io, &tmp, "repo/.zeepseek/agents/main/profile.json", "{\"description\":\"Repo main override\"}");
    var p4 = try find(alloc, io, repo, home, "main", .{});
    defer p4.deinit(alloc);
    try std.testing.expectEqualStrings("Repo main override", p4.description);

    // Builtin "agent" fallback has name "agent".
    var p5 = try find(alloc, io, repo, home, "agent", .{});
    defer p5.deinit(alloc);
    try std.testing.expectEqualStrings("agent", p5.name);
    try std.testing.expectEqualStrings("Main agent with every tool", p5.description);

    // Unknown profile not found anywhere.
    try std.testing.expectError(error.ProfileNotFound, find(alloc, io, repo, home, "nonexistent", .{}));
    // Invalid name rejected.
    try std.testing.expectError(error.InvalidProfileName, find(alloc, io, repo, home, "../main", .{}));
}

test "find propagates malformed repo profile error instead of falling back" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Malformed repo "main" must NOT fall back to builtin main.
    try writeRel(io, &tmp, "repo/.zeepseek/agents/main/profile.json", "{\"tools\":[\"shell\"]}");
    // Malformed repo "agent" must NOT fall back to builtin agent.
    try writeRel(io, &tmp, "repo/.zeepseek/agents/agent/profile.json", "{broken json");
    // Symlink-escaping repo "main" must NOT fall back to builtin main.
    try writeRel(io, &tmp, "outside.json", "{\"description\":\"escaped\"}");
    try tmp.dir.createDirPath(io, "repo/.zeepseek/agents/evil");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    const outside_abs = try join2(alloc, root, "outside.json");
    defer alloc.free(outside_abs);
    try tmp.dir.symLink(io, outside_abs, "repo/.zeepseek/agents/evil/profile.json", .{});

    const repo = try join2(alloc, root, "repo");
    defer alloc.free(repo);

    try std.testing.expectError(error.InvalidProfile, find(alloc, io, repo, null, "main", .{}));
    try std.testing.expectError(error.InvalidProfile, find(alloc, io, repo, null, "agent", .{}));
    try std.testing.expectError(error.UnsafeProfilePath, find(alloc, io, repo, null, "evil", .{}));
}

test "Profile copies strings independently of JSON arena" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeRel(io, &tmp, "base/independent/profile.json", "{\"description\":\"Independent desc\",\"model\":\"m1\",\"effort\":\"max\",\"permission_mode\":\"ask\"}");

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const base = try join2(alloc, buf[0..n], "base");
    defer alloc.free(base);

    var p = try loadFromDir(alloc, io, base, "independent", false, .{});
    defer p.deinit(alloc);

    // Overwrite file contents with different length to prove no arena/slice aliasing.
    try writeRel(io, &tmp, "base/independent/profile.json", "{\"description\":\"Z\"}");
    try std.testing.expectEqualStrings("Independent desc", p.description);
    try std.testing.expectEqualStrings("independent", p.name);
    try std.testing.expectEqualStrings("m1", p.model.?);
    try std.testing.expectEqualStrings("max", p.effort.?);
    try std.testing.expectEqualStrings("ask", p.permission_mode.?);
}
