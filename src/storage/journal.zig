//! Persistent note and memory journal.
//!
//! `journal.log` is a UTF-8 file inside the directory passed to `open`.
//! Each record is one line:
//!
//! ```
//! id\tkind\ttext-with-newlines-escaped\n
//! ```
//!
//! `kind` is `note` or `memory`. `\\`, `\n`, and `\t` in the text are escaped.
//! Ids are monotonic, starting at 1, and recovered by scanning the file.

const std = @import("std");
const host_io = @import("../utils/host_io.zig");

pub const Kind = enum { note, memory };

pub const Entry = struct {
    id: u64,
    kind: Kind,
    text: []const u8, // owned by the Journal until deinit or until the caller copies it
};

const max_text_len: usize = 4096;
const log_name = "journal.log";

pub const Journal = struct {
    allocator: std.mem.Allocator,
    dir_path: []u8,
    next_id: u64,

    pub fn open(allocator: std.mem.Allocator, dir_path: []const u8) !Journal {
        if (dir_path.len == 0) return error.Io;
        const owned = try allocator.dupe(u8, dir_path);
        errdefer allocator.free(owned);

        try ensureDir(allocator, owned);
        const path_z = try logPathAlloc(allocator, owned);
        defer allocator.free(path_z);

        const next_id = try recoverNextId(allocator, path_z);
        return .{
            .allocator = allocator,
            .dir_path = owned,
            .next_id = next_id,
        };
    }

    pub fn deinit(self: *Journal) void {
        self.allocator.free(self.dir_path);
    }

    pub fn add(self: *Journal, kind: Kind, text: []const u8) !u64 {
        if (text.len == 0) return error.Empty;
        if (text.len > max_text_len) return error.TooLong;

        const id = self.next_id;
        try self.appendRecord(id, kind, text);
        if (self.next_id != std.math.maxInt(u64)) self.next_id += 1;
        return id;
    }

    /// Records of `kind`, oldest first. Caller frees each `text` and the slice
    /// with `freeList`.
    pub fn list(self: *Journal, kind: Kind) ![]Entry {
        return self.collect(kind, null);
    }

    pub fn freeList(self: *Journal, entries: []Entry) void {
        for (entries) |entry| self.allocator.free(entry.text);
        self.allocator.free(entries);
    }

    /// Case-sensitive substring match on the unescaped text. Caller frees
    /// the result with `freeList`.
    pub fn search(self: *Journal, kind: Kind, query: []const u8) ![]Entry {
        return self.collect(kind, query);
    }

    fn appendRecord(self: *Journal, id: u64, kind: Kind, text: []const u8) !void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);

        var id_buf: [20]u8 = undefined;
        const id_s = std.fmt.bufPrint(&id_buf, "{d}", .{id}) catch return error.Io;
        try line.appendSlice(self.allocator, id_s);
        try line.append(self.allocator, '\t');
        try line.appendSlice(self.allocator, @tagName(kind));
        try line.append(self.allocator, '\t');
        for (text) |byte| {
            switch (byte) {
                '\\' => try line.appendSlice(self.allocator, "\\\\"),
                '\n' => try line.appendSlice(self.allocator, "\\n"),
                '\t' => try line.appendSlice(self.allocator, "\\t"),
                else => try line.append(self.allocator, byte),
            }
        }
        try line.append(self.allocator, '\n');

        const path_z = try logPathAlloc(self.allocator, self.dir_path);
        defer self.allocator.free(path_z);

        const fd = host_io.open(path_z.ptr, .{ .accmode = .wronly, .creat = true, .append = true }, 0o644);
        if (fd < 0) return error.Io;
        defer _ = host_io.close(fd);

        const end = host_io.seekEnd(fd);
        if (end < 0) return error.Io;
        writeAll(fd, line.items) catch |err| {
            _ = host_io.truncate(fd, end);
            return err;
        };
        fsyncFd(fd) catch |err| {
            _ = host_io.truncate(fd, end);
            return err;
        };
    }

    fn collect(self: *Journal, kind: Kind, query: ?[]const u8) ![]Entry {
        const path_z = try logPathAlloc(self.allocator, self.dir_path);
        defer self.allocator.free(path_z);

        const fd = host_io.open(path_z.ptr, .{}, 0);
        if (fd < 0) return error.Io;
        defer _ = host_io.close(fd);

        const bytes = try readAll(self.allocator, fd);
        defer self.allocator.free(bytes);

        var entries: std.ArrayList(Entry) = .empty;
        errdefer {
            for (entries.items) |entry| self.allocator.free(entry.text);
            entries.deinit(self.allocator);
        }

        var start: usize = 0;
        while (start < bytes.len) {
            const rel = std.mem.indexOfScalar(u8, bytes[start..], '\n') orelse break;
            const line = bytes[start .. start + rel];
            start += rel + 1;
            if (line.len == 0) continue;

            const rec = try splitRecord(line);
            if (rec.kind != kind) continue;
            const text = try unescape(self.allocator, rec.escaped);
            if (query) |q| {
                if (std.mem.indexOf(u8, text, q) == null) {
                    self.allocator.free(text);
                    continue;
                }
            }
            entries.append(self.allocator, .{
                .id = rec.id,
                .kind = rec.kind,
                .text = text,
            }) catch |err| {
                self.allocator.free(text);
                return err;
            };
        }
        return entries.toOwnedSlice(self.allocator);
    }
};

const Record = struct {
    id: u64,
    kind: Kind,
    escaped: []const u8,
};

fn splitRecord(line: []const u8) !Record {
    const tab1 = std.mem.indexOfScalar(u8, line, '\t') orelse return error.Corrupt;
    if (tab1 == 0) return error.Corrupt;
    const rest = line[tab1 + 1 ..];
    const tab2 = std.mem.indexOfScalar(u8, rest, '\t') orelse return error.Corrupt;
    const id = std.fmt.parseInt(u64, line[0..tab1], 10) catch return error.Corrupt;
    const kind = std.meta.stringToEnum(Kind, rest[0..tab2]) orelse return error.Corrupt;
    return .{
        .id = id,
        .kind = kind,
        .escaped = rest[tab2 + 1 ..],
    };
}

fn unescape(allocator: std.mem.Allocator, escaped: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var i: usize = 0;
    while (i < escaped.len) {
        if (escaped[i] != '\\') {
            try out.append(allocator, escaped[i]);
            i += 1;
            continue;
        }
        if (i + 1 >= escaped.len) return error.Corrupt;
        switch (escaped[i + 1]) {
            '\\' => try out.append(allocator, '\\'),
            'n' => try out.append(allocator, '\n'),
            't' => try out.append(allocator, '\t'),
            else => return error.Corrupt,
        }
        i += 2;
    }
    return try out.toOwnedSlice(allocator);
}

fn logPathAlloc(allocator: std.mem.Allocator, dir_path: []const u8) ![:0]u8 {
    return allocator.printSentinel("{s}/{s}", .{ dir_path, log_name }, 0);
}

fn ensureDir(allocator: std.mem.Allocator, dir_path: []const u8) !void {
    const path_z = try allocator.printSentinel("{s}", .{dir_path}, 0);
    defer allocator.free(path_z);

    if (std.c.mkdir(path_z.ptr, 0o755) == 0) return;
    if (!isErrno(.EXIST)) return error.Io;

    if (!host_io.isDirectory(path_z.ptr)) return error.Io;
}

fn recoverNextId(allocator: std.mem.Allocator, path_z: [:0]const u8) !u64 {
    const fd = host_io.open(path_z.ptr, .{ .accmode = .rdwr, .creat = true }, 0o644);
    if (fd < 0) return error.Io;
    defer _ = host_io.close(fd);

    const bytes = try readAll(allocator, fd);
    defer allocator.free(bytes);

    const keep = if (std.mem.lastIndexOfScalar(u8, bytes, '\n')) |nl| nl + 1 else 0;
    if (keep != bytes.len) {
        if (host_io.truncate(fd, @intCast(keep)) != 0) return error.Io;
        try fsyncFd(fd);
    }

    var next_id: u64 = 1;
    var start: usize = 0;
    const body = bytes[0..keep];
    while (start < body.len) {
        const rel = std.mem.indexOfScalar(u8, body[start..], '\n') orelse break;
        const line = body[start .. start + rel];
        start += rel + 1;
        if (line.len == 0) continue;
        const rec = try splitRecord(line);
        if (rec.id >= next_id) {
            if (rec.id == std.math.maxInt(u64)) return error.Io;
            next_id = rec.id + 1;
        }
    }
    return next_id;
}

fn readAll(allocator: std.mem.Allocator, fd: c_int) ![]u8 {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (true) {
        const nread = host_io.read(fd, &buf, buf.len);
        if (nread == 0) break;
        if (nread < 0) {
            if (isErrno(.INTR)) continue;
            return error.Io;
        }
        try data.appendSlice(allocator, buf[0..@intCast(nread)]);
    }
    return try data.toOwnedSlice(allocator);
}

fn writeAll(fd: c_int, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = host_io.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n < 0) {
            if (isErrno(.INTR)) continue;
            return error.Io;
        }
        if (n == 0) return error.Io;
        off += @intCast(n);
    }
}

fn fsyncFd(fd: c_int) !void {
    while (host_io.sync(fd) != 0) {
        if (isErrno(.INTR)) continue;
        return error.Io;
    }
}

fn isErrno(err: std.c.E) bool {
    return std.c._errno().* == @as(c_int, @intFromEnum(err));
}

// ── Tests ─────────────────────────────────────────────────────────────

const TestDir = struct {
    tmp: std.testing.TmpDir,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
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

fn childDir(parent: []const u8, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/journal-dir", .{parent});
}

test "journal add and list roundtrip" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    var child_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = try childDir(td.path(), &child_buf);

    var journal = try Journal.open(alloc, dir_path);
    defer journal.deinit();

    const text = "hello\nworld\t\\x";
    const id1 = try journal.add(.note, text);
    const id2 = try journal.add(.note, "second");
    try std.testing.expectEqual(@as(u64, 1), id1);
    try std.testing.expectEqual(@as(u64, 2), id2);

    const entries = try journal.list(.note);
    defer journal.freeList(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqual(@as(u64, 1), entries[0].id);
    try std.testing.expectEqual(Kind.note, entries[0].kind);
    try std.testing.expectEqualStrings(text, entries[0].text);
    try std.testing.expectEqual(@as(u64, 2), entries[1].id);
    try std.testing.expectEqualStrings("second", entries[1].text);
}

test "journal persists across two open calls" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();
    const dir_path = td.path();

    const id1 = blk: {
        var journal = try Journal.open(alloc, dir_path);
        defer journal.deinit();
        break :blk try journal.add(.memory, "keep me");
    };

    var journal = try Journal.open(alloc, dir_path);
    defer journal.deinit();
    const id2 = try journal.add(.memory, "second");
    try std.testing.expectEqual(id1 + 1, id2);

    const entries = try journal.list(.memory);
    defer journal.freeList(entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqual(id1, entries[0].id);
    try std.testing.expectEqualStrings("keep me", entries[0].text);
    try std.testing.expectEqual(id2, entries[1].id);
    try std.testing.expectEqualStrings("second", entries[1].text);
}

test "journal search is a case-sensitive substring" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    var journal = try Journal.open(alloc, td.path());
    defer journal.deinit();

    _ = try journal.add(.note, "Alpha beta");
    _ = try journal.add(.note, "hello\nworld");
    _ = try journal.add(.memory, "beta secret");

    const hit = try journal.search(.note, "beta");
    defer journal.freeList(hit);
    try std.testing.expectEqual(@as(usize, 1), hit.len);
    try std.testing.expectEqualStrings("Alpha beta", hit[0].text);

    const miss = try journal.search(.note, "Beta");
    defer journal.freeList(miss);
    try std.testing.expectEqual(@as(usize, 0), miss.len);

    const across_newline = try journal.search(.note, "o\nw");
    defer journal.freeList(across_newline);
    try std.testing.expectEqual(@as(usize, 1), across_newline.len);
    try std.testing.expectEqualStrings("hello\nworld", across_newline[0].text);

    const other_kind = try journal.search(.note, "secret");
    defer journal.freeList(other_kind);
    try std.testing.expectEqual(@as(usize, 0), other_kind.len);
}

test "journal rejects empty text" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    var journal = try Journal.open(alloc, td.path());
    defer journal.deinit();

    try std.testing.expectError(error.Empty, journal.add(.note, ""));
    try std.testing.expectError(error.Empty, journal.add(.memory, ""));

    const entries = try journal.list(.note);
    defer journal.freeList(entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

test "journal notes do not appear in memory list" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    var journal = try Journal.open(alloc, td.path());
    defer journal.deinit();

    _ = try journal.add(.note, "only-note");
    _ = try journal.add(.memory, "only-memory");

    const notes = try journal.list(.note);
    defer journal.freeList(notes);
    const memories = try journal.list(.memory);
    defer journal.freeList(memories);

    try std.testing.expectEqual(@as(usize, 1), notes.len);
    try std.testing.expectEqual(Kind.note, notes[0].kind);
    try std.testing.expectEqualStrings("only-note", notes[0].text);
    try std.testing.expectEqual(@as(usize, 1), memories.len);
    try std.testing.expectEqual(Kind.memory, memories[0].kind);
    try std.testing.expectEqualStrings("only-memory", memories[0].text);
}

test "journal rejects text longer than 4096 bytes" {
    const alloc = std.testing.allocator;
    var td = try TestDir.init();
    defer td.deinit();

    var journal = try Journal.open(alloc, td.path());
    defer journal.deinit();

    const too_long = try alloc.alloc(u8, 4097);
    defer alloc.free(too_long);
    @memset(too_long, 'a');
    try std.testing.expectError(error.TooLong, journal.add(.note, too_long));

    const at_cap = try alloc.alloc(u8, 4096);
    defer alloc.free(at_cap);
    @memset(at_cap, 'b');
    const id = try journal.add(.memory, at_cap);
    try std.testing.expectEqual(@as(u64, 1), id);

    const entries = try journal.list(.memory);
    defer journal.freeList(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(@as(usize, 4096), entries[0].text.len);
}
