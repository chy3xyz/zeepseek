//! Offload large tool results to disk and retrieve them via `read_tool_result`.

const std = @import("std");

pub const default_max_inline_bytes: usize = 8 * 1024;

const preview_bytes: usize = 2048;
const tail_bytes: usize = 1024;
const max_read_limit: usize = 32768;
const default_read_limit: usize = 8192;
const max_stored_file_bytes: usize = 128 * 1024 * 1024;
const max_query_files_scanned: usize = 100;
const max_query_files_matched: usize = 20;
const max_query_snippets_per_file: usize = 3;
const max_query_line_bytes: usize = 300;
const max_query_lines_with_id: usize = 200;

var offload_counter = std.atomic.Value(u32).init(0);

pub const OffloadResult = struct {
    text: []u8,
    offloaded: bool,

    pub fn deinit(self: *OffloadResult, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        self.* = .{ .text = &.{}, .offloaded = false };
    }
};

pub fn offloadIfLarge(
    alloc: std.mem.Allocator,
    io: std.Io,
    store_dir: []const u8,
    tool_name: []const u8,
    output: []const u8,
    max_inline_bytes: usize,
) !OffloadResult {
    if (output.len == 0 or output.len <= max_inline_bytes) {
        return .{ .text = try alloc.dupe(u8, output), .offloaded = false };
    }

    try std.Io.Dir.createDirPath(.cwd(), io, store_dir);

    var id_buf: [32]u8 = undefined;
    var file_path: []u8 = undefined;
    var id: []const u8 = undefined;
    var attempts: usize = 0;
    while (true) {
        const now_ms: u64 = @intCast(@max(0, std.Io.Timestamp.now(io, .real).toMilliseconds()));
        const count = offload_counter.fetchAdd(1, .monotonic);
        id = std.fmt.bufPrint(&id_buf, "{x}-{x}", .{ now_ms, count }) catch unreachable;
        const file_name = try std.fmt.allocPrint(alloc, "{s}.txt", .{id});
        defer alloc.free(file_name);
        file_path = try std.fs.path.join(alloc, &.{ store_dir, file_name });
        std.Io.Dir.writeFile(.cwd(), io, .{
            .sub_path = file_path,
            .data = output,
            .flags = .{ .exclusive = true },
        }) catch |err| {
            alloc.free(file_path);
            if (err == error.PathAlreadyExists and attempts < 8) {
                attempts += 1;
                continue;
            }
            return err;
        };
        break;
    }
    defer alloc.free(file_path);
    _ = tool_name;

    var preview_end = @min(preview_bytes, output.len);
    while (preview_end > 0 and isContinuationByte(output[preview_end - 1])) {
        preview_end -= 1;
    }
    if (preview_end < preview_bytes and preview_end < output.len) {
        var b = preview_end;
        while (b < output.len and isContinuationByte(output[b])) : (b += 1) {}
        if (b <= preview_bytes + 4) preview_end = b;
    }

    var tail_start = if (output.len > tail_bytes) output.len - tail_bytes else 0;
    while (tail_start < output.len and isContinuationByte(output[tail_start])) {
        tail_start += 1;
    }

    const head_slice = output[0..preview_end];
    const tail_slice = output[tail_start..];
    const text = try std.fmt.allocPrint(
        alloc,
        "{s}\n...[truncated: {d} bytes stored under id={s} — use read_tool_result with id=\"{s}\", optional query, offset, limit to inspect]...\n{s}",
        .{ head_slice, output.len, id, id, tail_slice },
    );

    return .{ .text = text, .offloaded = true };
}

pub fn defaultStoreDir(alloc: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("HOME")) |home_ptr| {
        const home = std.mem.span(home_ptr);
        if (home.len > 0) {
            return std.fs.path.join(alloc, &.{ home, ".zeepseek", "tool_results" });
        }
    }
    return alloc.dupe(u8, ".zeepseek/tool_results");
}

pub const StoredToolResult = struct {
    success: bool,
    output: []u8,
    err_msg: ?[]u8,

    pub fn deinit(self: *StoredToolResult, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        if (self.err_msg) |msg| alloc.free(msg);
        self.* = .{ .success = false, .output = &.{}, .err_msg = null };
    }
};

fn okResult(alloc: std.mem.Allocator, text: []const u8) !StoredToolResult {
    return .{ .success = true, .output = try alloc.dupe(u8, text), .err_msg = null };
}

fn failResult(alloc: std.mem.Allocator, msg: []const u8) !StoredToolResult {
    return .{
        .success = false,
        .output = try alloc.dupe(u8, ""),
        .err_msg = try alloc.dupe(u8, msg),
    };
}

fn failFmt(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !StoredToolResult {
    const msg = try std.fmt.allocPrint(alloc, fmt, args);
    defer alloc.free(msg);
    return failResult(alloc, msg);
}

fn isContinuationByte(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

fn isValidId(id: []const u8) bool {
    if (id.len < 1 or id.len > 64) return false;
    for (id) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '_' or ch == '-';
        if (!ok) return false;
    }
    return true;
}

fn hasTxtSuffix(name: []const u8) bool {
    return name.len > 4 and std.mem.endsWith(u8, name, ".txt");
}

fn lessThanStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn listStoredIds(alloc: std.mem.Allocator, io: std.Io, store_dir: []const u8, max_count: usize) ![][]u8 {
    var ids: std.ArrayList([]u8) = .empty;
    errdefer {
        for (ids.items) |item| alloc.free(item);
        ids.deinit(alloc);
    }
    if (store_dir.len == 0) return try ids.toOwnedSlice(alloc);

    var dir = std.Io.Dir.openDir(.cwd(), io, store_dir, .{ .iterate = true }) catch {
        return try ids.toOwnedSlice(alloc);
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (ids.items.len < max_count) {
        const entry = (it.next(io) catch null) orelse break;
        if (entry.kind != .file) continue;
        if (!hasTxtSuffix(entry.name)) continue;
        const stem = entry.name[0 .. entry.name.len - 4];
        if (!isValidId(stem)) continue;
        try ids.append(alloc, try alloc.dupe(u8, stem));
    }

    std.mem.sort([]u8, ids.items, {}, lessThanStr);
    return try ids.toOwnedSlice(alloc);
}

fn freeIds(alloc: std.mem.Allocator, ids: [][]u8) void {
    for (ids) |id| alloc.free(id);
    alloc.free(ids);
}

fn joinIds(alloc: std.mem.Allocator, ids: []const []u8) ![]u8 {
    if (ids.len == 0) return alloc.dupe(u8, "(none)");
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (ids, 0..) |id, idx| {
        if (idx > 0) try buf.appendSlice(alloc, ", ");
        try buf.appendSlice(alloc, id);
    }
    return try buf.toOwnedSlice(alloc);
}

fn readStoredFile(alloc: std.mem.Allocator, io: std.Io, store_dir: []const u8, id: []const u8) ![]u8 {
    const file_name = try std.fmt.allocPrint(alloc, "{s}.txt", .{id});
    defer alloc.free(file_name);
    const path = try std.fs.path.join(alloc, &.{ store_dir, file_name });
    defer alloc.free(path);
    return std.Io.Dir.readFileAlloc(.cwd(), io, path, alloc, .limited(max_stored_file_bytes));
}

fn formatMissingIdMessage(alloc: std.mem.Allocator, ids: [][]u8) ![]u8 {
    if (ids.len == 0) return alloc.dupe(u8, "no stored results");
    const joined = try joinIds(alloc, ids);
    defer alloc.free(joined);
    return std.fmt.allocPrint(alloc, "missing id parameter; available ids: {s}", .{joined});
}

fn formatNotFoundMessage(alloc: std.mem.Allocator, id: []const u8, ids: [][]u8) ![]u8 {
    if (ids.len == 0) {
        return std.fmt.allocPrint(alloc, "stored result not found for id '{s}'; no stored results available", .{id});
    }
    const joined = try joinIds(alloc, ids);
    defer alloc.free(joined);
    return std.fmt.allocPrint(alloc, "stored result not found for id '{s}'; available ids: {s}", .{ id, joined });
}

const LineRange = struct { start: usize, end: usize };

fn buildMatchRanges(ranges: []LineRange, matches: []const usize, total_lines: usize) usize {
    var range_count: usize = 0;
    for (matches) |m| {
        const start = if (m > 1) m - 1 else 1;
        const end = @min(m + 1, total_lines);
        if (range_count > 0 and start <= ranges[range_count - 1].end + 1) {
            ranges[range_count - 1].end = @max(ranges[range_count - 1].end, end);
        } else if (range_count < ranges.len) {
            ranges[range_count] = .{ .start = start, .end = end };
            range_count += 1;
        }
    }
    return range_count;
}

fn sliceToValidUtf8End(line: []const u8, max_len: usize) []const u8 {
    var end = @min(line.len, max_len);
    while (end > 0 and isContinuationByte(line[end - 1])) end -= 1;
    if (end < @min(line.len, max_len) and end < line.len) {
        var b = end;
        while (b < line.len and isContinuationByte(line[b])) b += 1;
        if (b <= max_len) return line[0..b];
    }
    return line[0..end];
}

fn queryWithinFile(
    alloc: std.mem.Allocator,
    io: std.Io,
    store_dir: []const u8,
    id: []const u8,
    query: []const u8,
) !StoredToolResult {
    const content = readStoredFile(alloc, io, store_dir, id) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            const ids = try listStoredIds(alloc, io, store_dir, 30);
            defer freeIds(alloc, ids);
            const msg = try formatNotFoundMessage(alloc, id, ids);
            defer alloc.free(msg);
            return failResult(alloc, msg);
        },
        else => return err,
    };
    defer alloc.free(content);

    var matches: std.ArrayList(usize) = .empty;
    defer matches.deinit(alloc);

    var total_lines: usize = 0;
    var line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw_line| {
        const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
        total_lines += 1;
        if (matches.items.len < 256 and std.mem.indexOf(u8, line, query) != null) {
            try matches.append(alloc, total_lines);
        }
    }

    if (matches.items.len == 0) {
        return okResult(alloc, "no matches");
    }

    var ranges_buf: [256]LineRange = undefined;
    const range_count = buildMatchRanges(&ranges_buf, matches.items, total_lines);
    const ranges = ranges_buf[0..range_count];
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    try buf.print(alloc, "Matches in id={s} for \"{s}\":\n", .{ id, query });

    var range_idx: usize = 0;
    var emitted: usize = 0;
    var line_no: usize = 0;
    line_it = std.mem.splitScalar(u8, content, '\n');
    while (line_it.next()) |raw_line| {
        line_no += 1;
        while (range_idx < ranges.len and line_no > ranges[range_idx].end) range_idx += 1;
        if (range_idx >= ranges.len) break;
        const r = ranges[range_idx];
        if (line_no < r.start) continue;
        if (emitted >= max_query_lines_with_id) break;
        const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
        try buf.print(alloc, "{d}: {s}\n", .{ line_no, line });
        emitted += 1;
    }

    return .{ .success = true, .output = try buf.toOwnedSlice(alloc), .err_msg = null };
}

fn queryAcrossFiles(
    alloc: std.mem.Allocator,
    io: std.Io,
    store_dir: []const u8,
    query: []const u8,
) !StoredToolResult {
    if (store_dir.len == 0) return okResult(alloc, "no matches");

    var ids: std.ArrayList([]u8) = .empty;
    defer {
        for (ids.items) |item| alloc.free(item);
        ids.deinit(alloc);
    }

    var dir = std.Io.Dir.openDir(.cwd(), io, store_dir, .{ .iterate = true }) catch {
        return okResult(alloc, "no matches");
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (ids.items.len < max_query_files_scanned) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .file) continue;
        if (!hasTxtSuffix(entry.name)) continue;
        const stem = entry.name[0 .. entry.name.len - 4];
        if (!isValidId(stem)) continue;
        try ids.append(alloc, try alloc.dupe(u8, stem));
    }
    std.mem.sort([]u8, ids.items, {}, lessThanStr);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var files_matched: usize = 0;
    for (ids.items) |id| {
        if (files_matched >= max_query_files_matched) break;
        const content = readStoredFile(alloc, io, store_dir, id) catch continue;
        defer alloc.free(content);

        var snippets: std.ArrayList([]u8) = .empty;
        defer {
            for (snippets.items) |s| alloc.free(s);
            snippets.deinit(alloc);
        }

        var line_no: usize = 0;
        var line_it = std.mem.splitScalar(u8, content, '\n');
        while (line_it.next()) |raw_line| {
            line_no += 1;
            if (snippets.items.len >= max_query_snippets_per_file) break;
            if (std.mem.indexOf(u8, raw_line, query) == null) continue;
            const line = if (std.mem.endsWith(u8, raw_line, "\r")) raw_line[0 .. raw_line.len - 1] else raw_line;
            const trimmed = sliceToValidUtf8End(line, max_query_line_bytes);
            const entry_str = try std.fmt.allocPrint(alloc, "  {d}: {s}\n", .{ line_no, trimmed });
            try snippets.append(alloc, entry_str);
        }

        if (snippets.items.len == 0) continue;
        files_matched += 1;
        try out.print(alloc, "id={s}:\n", .{id});
        for (snippets.items) |s| try out.appendSlice(alloc, s);
    }

    if (files_matched == 0) {
        out.deinit(alloc);
        return okResult(alloc, "no matches");
    }

    return .{ .success = true, .output = try out.toOwnedSlice(alloc), .err_msg = null };
}

pub fn executeReadToolResult(
    alloc: std.mem.Allocator,
    io: std.Io,
    store_dir: []const u8,
    args_json: []const u8,
) !StoredToolResult {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch {
        return failResult(alloc, "invalid JSON arguments");
    };
    defer parsed.deinit();

    if (parsed.value != .object) return failResult(alloc, "invalid arguments: expected JSON object");
    const obj = parsed.value.object;

    var id: ?[]const u8 = null;
    if (obj.get("id")) |id_val| {
        switch (id_val) {
            .string => |s| {
                if (!isValidId(s)) return failResult(alloc, "invalid id");
                id = s;
            },
            .null => {},
            else => return failResult(alloc, "invalid id"),
        }
    }

    var query: ?[]const u8 = null;
    if (obj.get("query")) |q_val| {
        switch (q_val) {
            .string => |s| if (s.len > 0) {
                query = s;
            },
            .null => {},
            else => {},
        }
    }

    var offset: usize = 0;
    if (obj.get("offset")) |o_val| {
        if (o_val == .integer and o_val.integer > 0) offset = @intCast(o_val.integer);
    }
    var limit: usize = default_read_limit;
    if (obj.get("limit")) |l_val| {
        if (l_val == .integer and l_val.integer >= 0) limit = @intCast(l_val.integer);
    }
    if (limit > max_read_limit) limit = max_read_limit;

    if (query) |q| {
        if (store_dir.len == 0) return okResult(alloc, "no matches");
        if (id) |valid_id| {
            var probe_dir = std.Io.Dir.openDir(.cwd(), io, store_dir, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => return okResult(alloc, "no matches"),
                else => return err,
            };
            probe_dir.close(io);
            return queryWithinFile(alloc, io, store_dir, valid_id, q);
        }
        return queryAcrossFiles(alloc, io, store_dir, q);
    }

    if (id == null) {
        const ids = try listStoredIds(alloc, io, store_dir, 30);
        defer freeIds(alloc, ids);
        const msg = try formatMissingIdMessage(alloc, ids);
        defer alloc.free(msg);
        return failResult(alloc, msg);
    }

    const content = readStoredFile(alloc, io, store_dir, id.?) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            const ids = try listStoredIds(alloc, io, store_dir, 30);
            defer freeIds(alloc, ids);
            const msg = try formatNotFoundMessage(alloc, id.?, ids);
            defer alloc.free(msg);
            return failResult(alloc, msg);
        },
        else => return err,
    };
    defer alloc.free(content);

    if (offset >= content.len) {
        const msg = try std.fmt.allocPrint(
            alloc,
            "offset beyond end of stored result (total {d} bytes)",
            .{content.len},
        );
        defer alloc.free(msg);
        return okResult(alloc, msg);
    }

    var start = offset;
    const raw_end = @min(offset +| limit, content.len);
    while (start < raw_end and isContinuationByte(content[start])) start += 1;
    var end = raw_end;
    while (end > start and end < content.len and isContinuationByte(content[end])) end -= 1;

    const slice = content[start..end];
    return .{
        .success = true,
        .output = try std.fmt.allocPrint(
            alloc,
            "{s}\n[read_tool_result: returned bytes {d}..{d} of {d} total]",
            .{ slice, start, end, content.len },
        ),
        .err_msg = null,
    };
}

// ── Tests ─────────────────────────────────────────────────────────────

const TestDir = struct {
    tmp: std.testing.TmpDir,
    path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,

    fn init() !TestDir {
        var self = TestDir{ .tmp = std.testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        self.path_len = try self.tmp.dir.realPath(std.testing.io, &self.path_buf);
        return self;
    }

    fn path(self: *const TestDir) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn deinit(self: *TestDir) void {
        self.tmp.cleanup();
    }
};

fn extractIdFromOffload(text: []const u8) ![]const u8 {
    const marker = "id=\"";
    const start_pos = std.mem.indexOf(u8, text, marker) orelse return error.TestIdNotFound;
    const after = text[start_pos + marker.len ..];
    const end_pos = std.mem.indexOfScalar(u8, after, '"') orelse return error.TestIdNotFound;
    return after[0..end_pos];
}

fn readArgs(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]u8 {
    return std.fmt.allocPrint(alloc, fmt, args);
}

test "small output stays inline" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    var res = try offloadIfLarge(alloc, std.testing.io, td.path(), "shell", "hello world", default_max_inline_bytes);
    defer res.deinit(alloc);
    try std.testing.expect(!res.offloaded);
    try std.testing.expectEqualStrings("hello world", res.text);

    var empty = try offloadIfLarge(alloc, std.testing.io, td.path(), "shell", "", default_max_inline_bytes);
    defer empty.deinit(alloc);
    try std.testing.expect(!empty.offloaded);
    try std.testing.expectEqualStrings("", empty.text);
}

test "large output offloaded to disk with preview tail and valid id" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    const big = try alloc.alloc(u8, 20_000);
    defer alloc.free(big);
    @memset(big, 'A');
    @memcpy(big[big.len - 10 ..], "0123456789");

    const nested = try std.fs.path.join(alloc, &.{ td.path(), "nested", "store" });
    defer alloc.free(nested);

    var res = try offloadIfLarge(alloc, std.testing.io, nested, "shell", big, 8192);
    defer res.deinit(alloc);
    try std.testing.expect(res.offloaded);
    try std.testing.expect(std.mem.startsWith(u8, res.text, big[0..100]));
    try std.testing.expect(std.mem.endsWith(u8, res.text, "0123456789"));
    try std.testing.expect(std.mem.indexOf(u8, res.text, "[truncated: 20000 bytes stored under id=") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "read_tool_result") != null);

    const id = try extractIdFromOffload(res.text);
    try std.testing.expect(isValidId(id));
    for (id) |ch| {
        try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f') or ch == '-');
    }

    const read_args = try readArgs(alloc, "{{\"id\":\"{s}\",\"offset\":0,\"limit\":32768}}", .{id});
    defer alloc.free(read_args);
    var read_res = try executeReadToolResult(alloc, std.testing.io, nested, read_args);
    defer read_res.deinit(alloc);
    try std.testing.expect(read_res.success);
    try std.testing.expect(std.mem.startsWith(u8, read_res.output, big));
    try std.testing.expect(std.mem.endsWith(u8, read_res.output, "returned bytes 0..20000 of 20000 total]"));
}

test "unique ids and UTF-8 boundary safety on preview and tail" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    const big = try alloc.alloc(u8, 12_000);
    defer alloc.free(big);
    // Fill with 3-byte UTF-8 chars so 2048 and len-1024 land mid-character.
    var idx: usize = 0;
    while (idx + 3 <= big.len) : (idx += 3) {
        big[idx] = 0xE4;
        big[idx + 1] = 0xB8;
        big[idx + 2] = 0xAD;
    }

    var r1 = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", big, 100);
    defer r1.deinit(alloc);
    var r2 = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", big, 100);
    defer r2.deinit(alloc);

    const id1 = try extractIdFromOffload(r1.text);
    const id2 = try extractIdFromOffload(r2.text);
    try std.testing.expect(!std.mem.eql(u8, id1, id2));

    const marker = "\n...[truncated:";
    const mpos = std.mem.indexOf(u8, r1.text, marker).?;
    try std.testing.expect(std.unicode.utf8ValidateSlice(r1.text[0..mpos]));
    try std.testing.expect(std.unicode.utf8ValidateSlice(r1.text));
}

test "pagination offset limit and UTF-8 boundaries" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    const big = try alloc.alloc(u8, 20_000);
    defer alloc.free(big);
    for (big, 0..) |*b, i| b.* = @intCast('a' + (i % 26));

    var off = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", big, 100);
    defer off.deinit(alloc);
    const id = try extractIdFromOffload(off.text);

    const args1 = try readArgs(alloc, "{{\"id\":\"{s}\",\"offset\":100,\"limit\":250}}", .{id});
    defer alloc.free(args1);
    var r1 = try executeReadToolResult(alloc, std.testing.io, td.path(), args1);
    defer r1.deinit(alloc);
    try std.testing.expect(r1.success);
    const expected1 = try std.fmt.allocPrint(alloc, "{s}\n[read_tool_result: returned bytes 100..350 of 20000 total]", .{big[100..350]});
    defer alloc.free(expected1);
    try std.testing.expectEqualStrings(expected1, r1.output);

    const args2 = try readArgs(alloc, "{{\"id\":\"{s}\",\"offset\":19900,\"limit\":999999}}", .{id});
    defer alloc.free(args2);
    var r2 = try executeReadToolResult(alloc, std.testing.io, td.path(), args2);
    defer r2.deinit(alloc);
    try std.testing.expect(r2.success);
    try std.testing.expect(std.mem.endsWith(u8, r2.output, "returned bytes 19900..20000 of 20000 total]"));

    const args3 = try readArgs(alloc, "{{\"id\":\"{s}\",\"offset\":25000}}", .{id});
    defer alloc.free(args3);
    var r3 = try executeReadToolResult(alloc, std.testing.io, td.path(), args3);
    defer r3.deinit(alloc);
    try std.testing.expect(r3.success);
    try std.testing.expectEqualStrings("offset beyond end of stored result (total 20000 bytes)", r3.output);

    const utf8_big = try alloc.alloc(u8, 9000);
    defer alloc.free(utf8_big);
    var uidx: usize = 0;
    while (uidx + 3 <= utf8_big.len) : (uidx += 3) {
        utf8_big[uidx] = 0xE4;
        utf8_big[uidx + 1] = 0xB8;
        utf8_big[uidx + 2] = 0xAD;
    }
    var uoff = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", utf8_big, 100);
    defer uoff.deinit(alloc);
    const uid = try extractIdFromOffload(uoff.text);
    const uargs = try readArgs(alloc, "{{\"id\":\"{s}\",\"offset\":100,\"limit\":101}}", .{uid});
    defer alloc.free(uargs);
    var ur = try executeReadToolResult(alloc, std.testing.io, td.path(), uargs);
    defer ur.deinit(alloc);
    try std.testing.expect(ur.success);
    const marker_pos = std.mem.lastIndexOf(u8, ur.output, "\n[read_tool_result:").?;
    try std.testing.expect(std.unicode.utf8ValidateSlice(ur.output[0..marker_pos]));
}

test "query within a specific id returns line numbers and context" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    const content = "line1\nline2\nline3 needle here\nline4\nline5\nline6\nline7 needle\nline8\n";
    const big = try alloc.alloc(u8, 9000);
    defer alloc.free(big);
    @memcpy(big[0..content.len], content);
    @memset(big[content.len..], '.');

    var off = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", big, 100);
    defer off.deinit(alloc);
    const id = try extractIdFromOffload(off.text);

    const args = try readArgs(alloc, "{{\"id\":\"{s}\",\"query\":\"needle\"}}", .{id});
    defer alloc.free(args);
    var res = try executeReadToolResult(alloc, std.testing.io, td.path(), args);
    defer res.deinit(alloc);
    try std.testing.expect(res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "2: line2") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "3: line3 needle here") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "4: line4") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "7: line7 needle") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "6: line6") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "5: line5") == null);

    const none_args = try readArgs(alloc, "{{\"id\":\"{s}\",\"query\":\"zzznotfound\"}}", .{id});
    defer alloc.free(none_args);
    var none_res = try executeReadToolResult(alloc, std.testing.io, td.path(), none_args);
    defer none_res.deinit(alloc);
    try std.testing.expect(none_res.success);
    try std.testing.expect(std.mem.indexOf(u8, none_res.output, "no matches") != null);
}

test "query across all stored ids finds files and snippets" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    const c1 = try alloc.alloc(u8, 9000);
    defer alloc.free(c1);
    @memset(c1, '\n');
    @memcpy(c1[5000..5011], "UNIQUE_QQ_1");
    var r1 = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", c1, 100);
    defer r1.deinit(alloc);
    const id1 = try extractIdFromOffload(r1.text);

    const c2 = try alloc.alloc(u8, 9000);
    defer alloc.free(c2);
    @memset(c2, '\n');
    @memcpy(c2[6000..6011], "UNIQUE_QQ_2");
    var r2 = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", c2, 100);
    defer r2.deinit(alloc);
    const id2 = try extractIdFromOffload(r2.text);

    var cross = try executeReadToolResult(alloc, std.testing.io, td.path(), "{\"query\":\"UNIQUE_QQ_\"}");
    defer cross.deinit(alloc);
    try std.testing.expect(cross.success);
    try std.testing.expect(std.mem.indexOf(u8, cross.output, id1) != null);
    try std.testing.expect(std.mem.indexOf(u8, cross.output, id2) != null);
    try std.testing.expect(std.mem.indexOf(u8, cross.output, "UNIQUE_QQ_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, cross.output, "UNIQUE_QQ_2") != null);

    var missing_dir = try executeReadToolResult(alloc, std.testing.io, "", "{\"query\":\"foo\"}");
    defer missing_dir.deinit(alloc);
    try std.testing.expect(missing_dir.success);
    try std.testing.expectEqualStrings("no matches", missing_dir.output);

    var nonexistent_dir = try executeReadToolResult(alloc, std.testing.io, "/nonexistent/zeepseek/store/dir/xyz", "{\"query\":\"foo\"}");
    defer nonexistent_dir.deinit(alloc);
    try std.testing.expect(nonexistent_dir.success);
    try std.testing.expectEqualStrings("no matches", nonexistent_dir.output);
}

test "traversal and malformed ids rejected cleanly" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    const outside_file = try std.fs.path.join(alloc, &.{ td.path(), "secret.txt" });
    defer alloc.free(outside_file);
    try std.Io.Dir.writeFile(.cwd(), std.testing.io, .{ .sub_path = outside_file, .data = "secret" });

    const bad_ids = [_][]const u8{
        "../secret",
        "../../etc/passwd",
        "..\\\\secret",
        "a/b",
        "",
        "id with space",
        "semi;colon",
        "null!byte",
        "中文id",
    };
    for (bad_ids) |bad| {
        const args = try std.fmt.allocPrint(alloc, "{{\"id\":\"{s}\"}}", .{bad});
        defer alloc.free(args);
        var res = try executeReadToolResult(alloc, std.testing.io, td.path(), args);
        defer res.deinit(alloc);
        try std.testing.expect(!res.success);
        try std.testing.expectEqualStrings("invalid id", res.err_msg.?);
    }

    // Long id > 64 and non-string id
    const long_id: [65]u8 = @splat('a');
    const long_args = try std.fmt.allocPrint(alloc, "{{\"id\":\"{s}\"}}", .{long_id});
    defer alloc.free(long_args);
    var long_res = try executeReadToolResult(alloc, std.testing.io, td.path(), long_args);
    defer long_res.deinit(alloc);
    try std.testing.expect(!long_res.success);

    var type_res = try executeReadToolResult(alloc, std.testing.io, td.path(), "{\"id\":123}");
    defer type_res.deinit(alloc);
    try std.testing.expect(!type_res.success);
    try std.testing.expectEqualStrings("invalid id", type_res.err_msg.?);

    var bad_json = try executeReadToolResult(alloc, std.testing.io, td.path(), "{not json");
    defer bad_json.deinit(alloc);
    try std.testing.expect(!bad_json.success);

    var arr_json = try executeReadToolResult(alloc, std.testing.io, td.path(), "[1,2,3]");
    defer arr_json.deinit(alloc);
    try std.testing.expect(!arr_json.success);
}

test "missing id and nonexistent id report available ids" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    var res = try executeReadToolResult(alloc, std.testing.io, td.path(), "{}");
    defer res.deinit(alloc);
    try std.testing.expect(!res.success);
    try std.testing.expectEqualStrings("no stored results", res.err_msg.?);

    const qbuf: [9000]u8 = @splat('q');
    var off1 = try offloadIfLarge(alloc, std.testing.io, td.path(), "t", &qbuf, 100);
    defer off1.deinit(alloc);
    const id1 = try extractIdFromOffload(off1.text);

    var missing = try executeReadToolResult(alloc, std.testing.io, td.path(), "{}");
    defer missing.deinit(alloc);
    try std.testing.expect(!missing.success);
    try std.testing.expect(std.mem.indexOf(u8, missing.err_msg.?, id1) != null);

    var nonexist = try executeReadToolResult(alloc, std.testing.io, td.path(), "{\"id\":\"deadbeef-1234\"}");
    defer nonexist.deinit(alloc);
    try std.testing.expect(!nonexist.success);
    try std.testing.expect(std.mem.indexOf(u8, nonexist.err_msg.?, "deadbeef-1234") != null);
    try std.testing.expect(std.mem.indexOf(u8, nonexist.err_msg.?, id1) != null);
}

test "offload write failure returns clean error without leaks" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    const blocker_file = try std.fs.path.join(alloc, &.{ td.path(), "blocker" });
    defer alloc.free(blocker_file);
    try std.Io.Dir.writeFile(.cwd(), std.testing.io, .{ .sub_path = blocker_file, .data = "file not dir" });

    const bad_store = try std.fs.path.join(alloc, &.{ blocker_file, "sub" });
    defer alloc.free(bad_store);

    const big_arr: [9000]u8 = @splat('z');
    const big: []const u8 = &big_arr;
    const result = offloadIfLarge(alloc, std.testing.io, bad_store, "t", big, 100);
    try std.testing.expectError(error.NotDir, result);
}

test "defaultStoreDir returns path" {
    const alloc = std.testing.allocator;
    const dir = try defaultStoreDir(alloc);
    defer alloc.free(dir);
    try std.testing.expect(dir.len > 0);
    try std.testing.expect(std.mem.endsWith(u8, dir, "tool_results"));
}
