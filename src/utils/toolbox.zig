//! Decoupled capability menu for skills, MCP servers, and tools.
//!
//! Keeps the provider tool list constant (prompt-cache friendly) by exposing a
//! single toolbox interface that formats a menu, searches entries, and opens
//! individual capability descriptions on demand.

const std = @import("std");

pub const Kind = enum {
    skill,
    mcp_server,
    tool,

    pub fn toString(self: Kind) []const u8 {
        return switch (self) {
            .skill => "skill",
            .mcp_server => "mcp_server",
            .tool => "tool",
        };
    }

    pub fn fromString(s: []const u8) ?Kind {
        if (std.mem.eql(u8, s, "skill")) return .skill;
        if (std.mem.eql(u8, s, "mcp_server")) return .mcp_server;
        if (std.mem.eql(u8, s, "tool")) return .tool;
        return null;
    }
};

pub const Entry = struct {
    kind: Kind,
    name: []const u8,
    summary: []const u8,
    full_text: ?[]const u8 = null,
    server: ?[]const u8 = null,
};

pub const ToolEntry = struct {
    name: []const u8,
    description: []const u8,
    schema_json: []const u8,
};

pub const MenuOptions = struct {
    max_bytes: usize = 4096,
    max_summary_bytes: usize = 160,
};

fn utf8Prefix(s: []const u8, max_bytes: usize) []const u8 {
    var i: usize = 0;
    while (i < s.len and i < max_bytes) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + len > max_bytes or i + len > s.len) break;
        i += len;
    }
    return s[0..i];
}

fn utf8Suffix(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var start = s.len - max_bytes;
    while (start < s.len and (s[start] & 0xC0) == 0x80) {
        start += 1;
    }
    return s[start..];
}

fn sectionHeader(kind: Kind) []const u8 {
    return switch (kind) {
        .skill => "## Skills\n",
        .mcp_server => "## MCP servers\n",
        .tool => "## Tools\n",
    };
}

fn renderMenuWithCap(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    max_summary_bytes: usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const kinds = [_]Kind{ .skill, .mcp_server, .tool };
    for (kinds) |k| {
        var wrote_header = false;
        for (entries) |e| {
            if (e.kind != k) continue;
            if (!wrote_header) {
                try out.appendSlice(alloc, sectionHeader(k));
                wrote_header = true;
            }
            const summary = utf8Prefix(e.summary, max_summary_bytes);
            try out.print(alloc, "- {s}: {s}\n", .{ e.name, summary });
        }
    }
    return out.toOwnedSlice(alloc);
}

fn appendMenuLine(
    buf: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    e: Entry,
    max_summary_bytes: usize,
    include_header: bool,
) !void {
    if (include_header) {
        try buf.appendSlice(alloc, sectionHeader(e.kind));
    }
    try buf.print(alloc, "- {s}: {s}\n", .{ e.name, utf8Prefix(e.summary, max_summary_bytes) });
}

pub fn formatMenu(alloc: std.mem.Allocator, entries: []const Entry, opts: MenuOptions) ![]u8 {
    var cap = opts.max_summary_bytes;
    var rendered = try renderMenuWithCap(alloc, entries, cap);
    if (rendered.len <= opts.max_bytes) return rendered;

    while (cap > 32) {
        const next_cap = @max(@divFloor(cap, 2), 32);
        if (next_cap == cap) break;
        cap = next_cap;
        alloc.free(rendered);
        rendered = try renderMenuWithCap(alloc, entries, cap);
        if (rendered.len <= opts.max_bytes) return rendered;
    }
    defer alloc.free(rendered);

    if (opts.max_bytes < 64) {
        return alloc.dupe(u8, utf8Prefix(rendered, opts.max_bytes));
    }

    var max_footer_buf: [128]u8 = undefined;
    const max_footer = try std.fmt.bufPrint(&max_footer_buf, "\n[{d} more items omitted — use toolbox search]\n", .{entries.len});
    const reserve = max_footer.len + 8;
    if (opts.max_bytes <= reserve) {
        return alloc.dupe(u8, utf8Prefix(rendered, opts.max_bytes));
    }
    const body_budget = opts.max_bytes - reserve;

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);

    const kinds = [_]Kind{ .skill, .mcp_server, .tool };
    var added: usize = 0;
    outer: for (kinds) |k| {
        var wrote_header = false;
        for (entries) |e| {
            if (e.kind != k) continue;
            const header_len: usize = if (wrote_header) 0 else sectionHeader(k).len;
            const summary = utf8Prefix(e.summary, cap);
            const line_len = "- : \n".len + e.name.len + summary.len;
            if (body.items.len + header_len + line_len > body_budget) break :outer;
            try appendMenuLine(&body, alloc, e, cap, !wrote_header);
            wrote_header = true;
            added += 1;
        }
    }

    const omitted = entries.len - added;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, body.items);
    if (omitted > 0) {
        try out.print(alloc, "\n[{d} more items omitted — use toolbox search]\n", .{omitted});
    }
    const result = try out.toOwnedSlice(alloc);
    if (result.len > opts.max_bytes) {
        alloc.free(result);
        return alloc.dupe(u8, utf8Prefix(rendered, opts.max_bytes));
    }
    return result;
}

pub const SearchResult = struct {
    text: []u8,
    total_matches: usize,
    next_cursor: ?usize,

    pub fn deinit(self: *SearchResult, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        self.* = .{ .text = &.{}, .total_matches = 0, .next_cursor = null };
    }
};

const RankedMatch = struct {
    index: usize,
    rank: u8,
};

fn rankLessThan(_: void, a: RankedMatch, b: RankedMatch) bool {
    if (a.rank != b.rank) return a.rank < b.rank;
    return a.index < b.index;
}

pub fn search(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    query: []const u8,
    server: ?[]const u8,
    limit: usize,
    cursor: ?usize,
) !SearchResult {
    var matches: std.ArrayList(RankedMatch) = .empty;
    defer matches.deinit(alloc);

    for (entries, 0..) |e, idx| {
        if (server) |srv| {
            if (e.kind == .skill) continue;
            const srv_match = (e.server != null and std.ascii.eqlIgnoreCase(e.server.?, srv)) or
                (e.kind == .mcp_server and std.ascii.eqlIgnoreCase(e.name, srv));
            if (!srv_match) continue;
        }

        const name_eq = std.ascii.eqlIgnoreCase(e.name, query);
        const name_pre = std.ascii.startsWithIgnoreCase(e.name, query);
        const name_sub = std.ascii.findIgnoreCase(e.name, query) != null;
        const summary_sub = std.ascii.findIgnoreCase(e.summary, query) != null;
        const srv_sub = if (e.server) |es| std.ascii.findIgnoreCase(es, query) != null else false;

        const rank: u8 = if (query.len == 0)
            3
        else if (name_eq)
            0
        else if (name_pre)
            1
        else if (name_sub)
            2
        else if (summary_sub or srv_sub)
            3
        else
            continue;

        try matches.append(alloc, .{ .index = idx, .rank = rank });
    }

    std.sort.insertion(RankedMatch, matches.items, {}, rankLessThan);

    const total_matches = matches.items.len;
    const effective_limit = @min(@max(limit, 1), 20);
    const start = @min(cursor orelse 0, total_matches);
    const end = @min(start + effective_limit, total_matches);
    const next_cursor: ?usize = if (end < total_matches) end else null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.print(alloc, "[found {d} of {d} matches]\n", .{ end - start, total_matches });
    for (matches.items[start..end]) |m| {
        const e = entries[m.index];
        try out.print(alloc, "- [{s}] {s}", .{ e.kind.toString(), e.name });
        if (e.server) |srv| {
            try out.print(alloc, " (server: {s})", .{srv});
        }
        try out.print(alloc, ": {s}\n", .{e.summary});
        if (e.kind == .tool) {
            if (e.full_text) |ft| {
                try out.print(alloc, "  args: {s}\n", .{utf8Prefix(ft, 512)});
            }
        }
    }
    if (next_cursor) |nc| {
        try out.print(alloc, "more results: pass cursor={d}\n", .{nc});
    }

    return .{
        .text = try out.toOwnedSlice(alloc),
        .total_matches = total_matches,
        .next_cursor = next_cursor,
    };
}

fn openMcpServer(
    alloc: std.mem.Allocator,
    server_name: []const u8,
    server_tools: []const ToolEntry,
) ![]u8 {
    const header_len = "##  tools\n".len + server_name.len;
    var full_size = header_len;
    for (server_tools) |t| {
        // "- " + name + ": " + desc + "\n  schema: " + schema + "\n"
        full_size += 11 + t.name.len + t.description.len + t.schema_json.len;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.print(alloc, "## {s} tools\n", .{server_name});

    if (server_tools.len <= 10 and full_size <= 8192) {
        for (server_tools) |t| {
            try out.print(alloc, "- {s}: {s}\n  schema: {s}\n", .{ t.name, t.description, t.schema_json });
        }
    } else {
        for (server_tools) |t| {
            try out.print(alloc, "- {s}: {s}\n", .{ t.name, utf8Prefix(t.description, 120) });
        }
        try out.print(alloc, "\nUse toolbox search with server=\"{s}\" to find argument schemas.\n", .{server_name});
    }
    return out.toOwnedSlice(alloc);
}

pub fn open(
    alloc: std.mem.Allocator,
    entries: []const Entry,
    server_tools: []const ToolEntry,
    name: []const u8,
    kind_filter: ?Kind,
) !?[]u8 {
    var found: ?Entry = null;
    var kinds_seen: [3]bool = .{ false, false, false };
    var distinct_kinds: usize = 0;

    for (entries) |e| {
        if (!std.mem.eql(u8, e.name, name)) continue;
        if (kind_filter) |kf| {
            if (e.kind != kf) continue;
        }
        const k_idx = @backingInt(e.kind);
        if (!kinds_seen[k_idx]) {
            kinds_seen[k_idx] = true;
            distinct_kinds += 1;
        }
        if (found == null) found = e;
    }

    if (kind_filter == null and distinct_kinds > 1) {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        try out.print(alloc, "Multiple entries named \"{s}\" found; disambiguate with one of: ", .{name});
        const kinds = [_]Kind{ .skill, .mcp_server, .tool };
        var first = true;
        for (kinds) |k| {
            if (!kinds_seen[@backingInt(k)]) continue;
            try out.print(alloc, "{s}use kind=\"{s}\"", .{ if (first) "" else ", ", k.toString() });
            first = false;
        }
        try out.append(alloc, '\n');
        return try out.toOwnedSlice(alloc);
    }

    const e = found orelse return null;
    return switch (e.kind) {
        .skill => try std.fmt.allocPrint(alloc, "# Skill: {s}\n\n{s}\n", .{ e.name, e.full_text orelse e.summary }),
        .tool => try std.fmt.allocPrint(alloc, "# Tool: {s}\n\n{s}\n", .{ e.name, e.full_text orelse e.summary }),
        .mcp_server => try openMcpServer(alloc, e.name, server_tools),
    };
}

pub const ParsedArgs = struct {
    action: []u8,
    name: ?[]u8,
    kind: ?Kind,
    query: ?[]u8,
    server: ?[]u8,
    limit: usize = 5,
    cursor: ?usize = null,

    pub fn deinit(self: *ParsedArgs, alloc: std.mem.Allocator) void {
        alloc.free(self.action);
        if (self.name) |v| alloc.free(v);
        if (self.query) |v| alloc.free(v);
        if (self.server) |v| alloc.free(v);
        self.* = .{ .action = &.{}, .name = null, .kind = null, .query = null, .server = null };
    }
};

fn dupeJsonString(alloc: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| try alloc.dupe(u8, s),
        else => null,
    };
}

pub fn parseArgs(alloc: std.mem.Allocator, json_args: []const u8) !ParsedArgs {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_args, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.ExpectedObject;
    const obj = parsed.value.object;

    const action_slice: []u8 = blk: {
        if (obj.get("action")) |v| {
            if (v == .string) break :blk try std.ascii.allocLowerString(alloc, v.string);
        }
        break :blk try alloc.dupe(u8, "");
    };
    errdefer alloc.free(action_slice);

    const name = try dupeJsonString(alloc, obj, "name");
    errdefer if (name) |v| alloc.free(v);
    const query = try dupeJsonString(alloc, obj, "query");
    errdefer if (query) |v| alloc.free(v);
    const server = try dupeJsonString(alloc, obj, "server");
    errdefer if (server) |v| alloc.free(v);

    var kind: ?Kind = null;
    if (obj.get("kind")) |v| {
        if (v == .string) kind = Kind.fromString(v.string);
    }

    var limit: usize = 5;
    if (obj.get("limit")) |v| {
        if (v == .integer and v.integer >= 0) limit = @intCast(v.integer);
    }

    var cursor: ?usize = null;
    if (obj.get("cursor")) |v| {
        if (v == .integer and v.integer >= 0) cursor = @intCast(v.integer);
    }

    return .{
        .action = action_slice,
        .name = name,
        .kind = kind,
        .query = query,
        .server = server,
        .limit = limit,
        .cursor = cursor,
    };
}

test "Kind toString and fromString roundtrip" {
    try std.testing.expectEqual(Kind.skill, Kind.fromString("skill").?);
    try std.testing.expectEqual(Kind.mcp_server, Kind.fromString("mcp_server").?);
    try std.testing.expectEqual(Kind.tool, Kind.fromString("tool").?);
    try std.testing.expect(Kind.fromString("other") == null);
    try std.testing.expectEqualStrings("mcp_server", Kind.mcp_server.toString());
}

test "utf8Prefix and utf8Suffix handle Chinese boundaries" {
    const s = "中文测试字符";
    for (0..s.len + 1) |n| {
        const p = utf8Prefix(s, n);
        const suf = utf8Suffix(s, n);
        try std.testing.expect(std.unicode.utf8ValidateSlice(p));
        try std.testing.expect(std.unicode.utf8ValidateSlice(suf));
        try std.testing.expect(p.len <= n);
        try std.testing.expect(suf.len <= n);
    }
    try std.testing.expectEqualStrings("中文", utf8Prefix(s, 7));
    try std.testing.expectEqualStrings("中文测试字符", utf8Suffix(s, 100));
}

test "formatMenu omits empty sections and stays deterministic" {
    const alloc = std.testing.allocator;
    const entries = [_]Entry{
        .{ .kind = .tool, .name = "read", .summary = "read a file" },
        .{ .kind = .skill, .name = "review", .summary = "review code" },
    };
    const a = try formatMenu(alloc, &entries, .{});
    defer alloc.free(a);
    const b = try formatMenu(alloc, &entries, .{});
    defer alloc.free(b);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(std.mem.indexOf(u8, a, "## Skills\n- review: review code\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, "## Tools\n- read: read a file\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, a, "MCP servers") == null);

    const empty = try formatMenu(alloc, &.{}, .{});
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "formatMenu huge summaries and many entries fit max_bytes with valid UTF-8" {
    const alloc = std.testing.allocator;
    var entries: [80]Entry = undefined;
    for (&entries, 0..) |*e, i| {
        e.* = .{
            .kind = if (i % 3 == 0) .skill else if (i % 3 == 1) .mcp_server else .tool,
            .name = "entry",
            .summary = "中文测试字符中文测试字符中文测试字符中文测试字符中文测试字符中文测试字符",
        };
    }
    for ([_]usize{ 4096, 1024, 300, 64 }) |max_bytes| {
        const out = try formatMenu(alloc, &entries, .{ .max_bytes = max_bytes });
        defer alloc.free(out);
        try std.testing.expect(out.len <= max_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    }
}

test "formatMenu pass 3 emits omitted footer and stays within tiny budget" {
    const alloc = std.testing.allocator;
    var entries: [40]Entry = undefined;
    for (&entries, 0..) |*e, i| {
        e.* = .{ .kind = .tool, .name = "very_long_tool_name_for_budget_testing", .summary = "summary text here" };
        _ = i;
    }
    const out = try formatMenu(alloc, &entries, .{ .max_bytes = 256, .max_summary_bytes = 64 });
    defer alloc.free(out);
    try std.testing.expect(out.len <= 256);
    try std.testing.expect(std.mem.indexOf(u8, out, "more items omitted — use toolbox search") != null);
}

test "search ranking order exact then prefix then substring" {
    const alloc = std.testing.allocator;
    const entries = [_]Entry{
        .{ .kind = .tool, .name = "git_log", .summary = "git log" },
        .{ .kind = .tool, .name = "git", .summary = "git command" },
        .{ .kind = .tool, .name = "my_git_tool", .summary = "wrapper" },
        .{ .kind = .skill, .name = "notes", .summary = "how to use git" },
    };
    var res = try search(alloc, &entries, "git", null, 10, null);
    defer res.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 4), res.total_matches);
    try std.testing.expect(res.next_cursor == null);
    const p_git = std.mem.indexOf(u8, res.text, "- [tool] git:").?;
    const p_log = std.mem.indexOf(u8, res.text, "- [tool] git_log:").?;
    const p_wrap = std.mem.indexOf(u8, res.text, "- [tool] my_git_tool:").?;
    const p_skill = std.mem.indexOf(u8, res.text, "- [skill] notes:").?;
    try std.testing.expect(p_git < p_log);
    try std.testing.expect(p_log < p_wrap);
    try std.testing.expect(p_wrap < p_skill);
}

test "search server filter and empty query lists server tools" {
    const alloc = std.testing.allocator;
    const entries = [_]Entry{
        .{ .kind = .skill, .name = "deploy", .summary = "deploy", .server = "srv" },
        .{ .kind = .mcp_server, .name = "srv", .summary = "server" },
        .{ .kind = .tool, .name = "ping", .summary = "ping", .server = "srv" },
        .{ .kind = .tool, .name = "other", .summary = "other", .server = "other_srv" },
    };
    var res = try search(alloc, &entries, "", "SRV", 5, null);
    defer res.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), res.total_matches);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "ping") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "deploy") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "other") == null);
}

test "search pagination cursor and limit clamp" {
    const alloc = std.testing.allocator;
    var entries: [25]Entry = undefined;
    for (&entries, 0..) |*e, i| {
        e.* = .{ .kind = .tool, .name = "tool", .summary = "common" };
        _ = i;
    }

    var r1 = try search(alloc, &entries, "", null, 0, null);
    defer r1.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 25), r1.total_matches);
    try std.testing.expect(r1.next_cursor == 1);
    try std.testing.expect(std.mem.indexOf(u8, r1.text, "more results: pass cursor=1") != null);

    var r2 = try search(alloc, &entries, "", null, 100, 20);
    defer r2.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 25), r2.total_matches);
    try std.testing.expect(std.mem.indexOf(u8, r2.text, "[found 5 of 25 matches]") != null);
    try std.testing.expect(r2.next_cursor == null);

    var r3 = try search(alloc, &entries, "", null, 10, 100);
    defer r3.deinit(alloc);
    try std.testing.expectEqualStrings("[found 0 of 25 matches]\n", r3.text);
}

test "search tool full_text schema truncation at 512 UTF-8 bytes" {
    const alloc = std.testing.allocator;
    var big_buf: [601]u8 = undefined;
    big_buf[0] = '{';
    for (0..200) |i| {
        @memcpy(big_buf[1 + i * 3 .. 4 + i * 3], "中");
    }
    const big: []const u8 = &big_buf;
    const entries = [_]Entry{
        .{ .kind = .tool, .name = "t", .summary = "s", .full_text = big },
        .{ .kind = .tool, .name = "t2", .summary = "s2", .full_text = null },
    };
    var res = try search(alloc, &entries, "", null, 5, null);
    defer res.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "  args: ") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(res.text));
}

test "open ambiguity lists kinds and kind_filter resolves skill" {
    const alloc = std.testing.allocator;
    const entries = [_]Entry{
        .{ .kind = .skill, .name = "kit", .summary = "s", .full_text = "skill body here" },
        .{ .kind = .mcp_server, .name = "kit", .summary = "mcp" },
    };
    const ambig = (try open(alloc, &entries, &.{}, "kit", null)).?;
    defer alloc.free(ambig);
    try std.testing.expect(std.mem.indexOf(u8, ambig, "use kind=\"skill\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ambig, "use kind=\"mcp_server\"") != null);

    const sk = (try open(alloc, &entries, &.{}, "kit", .skill)).?;
    defer alloc.free(sk);
    try std.testing.expectEqualStrings("# Skill: kit\n\nskill body here\n", sk);

    try std.testing.expect((try open(alloc, &entries, &.{}, "missing", null)) == null);
}

test "open mcp_server small shows schemas and large omits full schemas" {
    const alloc = std.testing.allocator;
    const entries = [_]Entry{
        .{ .kind = .mcp_server, .name = "fs", .summary = "filesystem" },
    };
    const small_tools = [_]ToolEntry{
        .{ .name = "read_file", .description = "read a file", .schema_json = "{\"type\":\"object\"}" },
        .{ .name = "write_file", .description = "write a file", .schema_json = "{\"type\":\"object\",\"props\":1}" },
    };
    const s = (try open(alloc, &entries, &small_tools, "fs", null)).?;
    defer alloc.free(s);
    try std.testing.expect(std.mem.indexOf(u8, s, "## fs tools\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "{\"type\":\"object\",\"props\":1}") != null);

    var big_tools: [12]ToolEntry = undefined;
    for (&big_tools, 0..) |*t, i| {
        t.* = .{ .name = "tool_x", .description = "does something useful", .schema_json = "{\"expensive_schema\":true}" };
        _ = i;
    }
    const b = (try open(alloc, &entries, &big_tools, "fs", null)).?;
    defer alloc.free(b);
    try std.testing.expect(std.mem.indexOf(u8, b, "{\"expensive_schema\":true}") == null);
    try std.testing.expect(std.mem.indexOf(u8, b, "Use toolbox search with server=\"fs\" to find argument schemas.") != null);
}

test "parseArgs full JSON, defaults, lowercase normalization and zero leaks" {
    const alloc = std.testing.allocator;
    var p1 = try parseArgs(alloc, "{\"action\":\"OPEN\",\"name\":\"kit\",\"kind\":\"skill\",\"query\":\"foo\",\"server\":\"srv\",\"limit\":12,\"cursor\":4}");
    defer p1.deinit(alloc);
    try std.testing.expectEqualStrings("open", p1.action);
    try std.testing.expectEqualStrings("kit", p1.name.?);
    try std.testing.expectEqual(Kind.skill, p1.kind.?);
    try std.testing.expectEqualStrings("foo", p1.query.?);
    try std.testing.expectEqualStrings("srv", p1.server.?);
    try std.testing.expectEqual(@as(usize, 12), p1.limit);
    try std.testing.expectEqual(@as(usize, 4), p1.cursor.?);

    var p2 = try parseArgs(alloc, "{\"action\":\"Search\"}");
    defer p2.deinit(alloc);
    try std.testing.expectEqualStrings("search", p2.action);
    try std.testing.expect(p2.name == null);
    try std.testing.expect(p2.kind == null);
    try std.testing.expect(p2.query == null);
    try std.testing.expect(p2.server == null);
    try std.testing.expectEqual(@as(usize, 5), p2.limit);
    try std.testing.expect(p2.cursor == null);
}
