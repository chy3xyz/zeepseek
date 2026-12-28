//! Project `AGENTS.md` discovery and incremental per-subdirectory loading.
//!
//! Startup priority (and section output order) is:
//! 1. Personal global `<home>/.zeepseek/AGENTS.md` (symlink target must stay under `home`).
//! 2. `<cwd>/AGENTS.md`.
//! 3. Ancestors of `cwd` strictly below `home` (or all ancestors up to `/` when `home`
//!    is null), ordered closest-to-cwd first, farthest last. `<home>/AGENTS.md` itself
//!    is never loaded as a project ancestor.
//!
//! Budgets are applied in that priority order so the highest-priority instructions
//! claim `total_bytes` first. `total_bytes` measures instruction content bytes (section
//! framing and the `# Project instructions` banner do not consume content budget);
//! files that do not fit whole in the remaining budget are skipped individually.

const std = @import("std");

pub const Limits = struct {
    per_file_bytes: usize = 64 * 1024,
    total_bytes: usize = 128 * 1024,
    max_dirs: usize = 32,
};

const max_file_bytes: u64 = 64 * 1024 * 1024;
const instructions_banner = "\n# Project instructions\n";
const path_sep = std.fs.path.sep;

fn isPathWithin(parent: []const u8, candidate: []const u8) bool {
    if (std.mem.eql(u8, parent, candidate)) return true;
    if (parent.len == 0 or !std.mem.startsWith(u8, candidate, parent)) return false;
    if (parent[parent.len - 1] == path_sep) return true;
    return candidate.len > parent.len and candidate[parent.len] == path_sep;
}

fn resolveAbsolute(alloc: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) {
        return std.fs.path.resolveAlloc(alloc, &.{path});
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPath(io, &buf);
    return std.fs.path.resolveAlloc(alloc, &.{ buf[0..n], path });
}

fn realPathAllocOrNull(alloc: std.mem.Allocator, io: std.Io, abs_path: []const u8) !?[]u8 {
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, abs_path, alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return real;
}

fn validUtf8PrefixLen(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return i;
        if (i + seq_len > bytes.len) return i;
        _ = std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch return i;
        i += seq_len;
    }
    return i;
}

fn validOrIncompleteTail(raw: []const u8) bool {
    if (std.unicode.utf8ValidateSlice(raw)) return true;
    const prefix_len = validUtf8PrefixLen(raw);
    if (prefix_len >= raw.len) return false;
    const seq_len = std.unicode.utf8ByteSequenceLength(raw[prefix_len]) catch return false;
    if (seq_len <= 1 or raw.len - prefix_len >= seq_len) return false;
    for (raw[prefix_len + 1 ..]) |b| {
        if (b & 0xc0 != 0x80) return false;
    }
    return true;
}

fn truncateContent(raw: []const u8, per_file_bytes: usize, was_capped: bool) []const u8 {
    if (per_file_bytes == 0 or raw.len == 0) return "";
    if (!was_capped or raw.len < per_file_bytes) {
        if (!std.unicode.utf8ValidateSlice(raw)) return "";
        return raw;
    }
    if (!validOrIncompleteTail(raw)) return "";
    const capped = raw[0..per_file_bytes];
    if (std.mem.lastIndexOfScalar(u8, capped, '\n')) |nl| {
        const candidate = capped[0..nl];
        if (candidate.len == 0 or !std.unicode.utf8ValidateSlice(candidate)) return "";
        return candidate;
    }
    return capped[0..validUtf8PrefixLen(capped)];
}

fn readCappedFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, stat_size: u64, per_file_bytes: usize) !?[]const u8 {
    if (per_file_bytes == 0 or stat_size == 0 or stat_size > max_file_bytes) return null;
    const want: usize = @intCast(@min(stat_size, @as(u64, per_file_bytes)));
    const buf = try alloc.alloc(u8, want);
    errdefer alloc.free(buf);

    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return null;
    defer file.close(io);

    const n = try file.readPositionalAll(io, buf, 0);
    if (n == 0) return null;
    const content = truncateContent(buf[0..n], per_file_bytes, stat_size > per_file_bytes);
    if (content.len == 0) return null;
    return content;
}

const LoadedFile = struct {
    content: []const u8,
};

fn loadAgentsInDir(
    arena_alloc: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    is_personal: bool,
    home_real: ?[]const u8,
    per_file_bytes: usize,
) !?LoadedFile {
    const file_path = try std.fs.path.join(arena_alloc, &.{ dir_path, "AGENTS.md" });
    const stat = std.Io.Dir.cwd().statFile(io, file_path, .{}) catch return null;
    if (stat.kind != .file or stat.size == 0 or stat.size > max_file_bytes) return null;

    const real_file = (try realPathAllocOrNull(arena_alloc, io, file_path)) orelse return null;
    if (is_personal) {
        const base = home_real orelse return null;
        if (!isPathWithin(base, real_file)) return null;
    } else {
        const real_dir = (try realPathAllocOrNull(arena_alloc, io, dir_path)) orelse return null;
        if (!isPathWithin(real_dir, real_file)) return null;
    }

    const content = (try readCappedFile(arena_alloc, io, file_path, stat.size, per_file_bytes)) orelse return null;
    return .{ .content = content };
}

fn appendStartupSection(out: *std.ArrayList(u8), alloc: std.mem.Allocator, file_path: []const u8, content: []const u8) !void {
    if (out.items.len == 0) try out.appendSlice(alloc, instructions_banner);
    try out.print(alloc, "\n## Instructions from {s}\n\n{s}\n", .{ file_path, content });
}

pub fn collectStartup(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, limits: Limits) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();

    const norm_cwd = try resolveAbsolute(scratch, io, cwd);
    const norm_home: ?[]const u8 = if (home) |h| try resolveAbsolute(scratch, io, h) else null;
    const home_real: ?[]const u8 = if (norm_home) |nh| (try realPathAllocOrNull(scratch, io, nh)) orelse nh else null;

    var used_content: usize = 0;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(alloc);

    if (norm_home) |nh| {
        const global_dir = try std.fs.path.join(scratch, &.{ nh, ".zeepseek" });
        if (try loadAgentsInDir(scratch, io, global_dir, true, home_real, limits.per_file_bytes)) |loaded| {
            if (loaded.content.len <= limits.total_bytes - used_content) {
                const global_file = try std.fs.path.join(scratch, &.{ global_dir, "AGENTS.md" });
                try appendStartupSection(&result, alloc, global_file, loaded.content);
                used_content += loaded.content.len;
            }
        }
    }

    var cwd_dir_list: std.ArrayList([]const u8) = .empty;
    try cwd_dir_list.append(scratch, norm_cwd);
    var cur: ?[]const u8 = std.fs.path.dirname(norm_cwd);
    while (cur) |dir| {
        if (norm_home) |nh| {
            if (!isPathWithin(nh, dir) or std.mem.eql(u8, nh, dir)) break;
        }
        try cwd_dir_list.append(scratch, dir);
        cur = std.fs.path.dirname(dir);
    }

    for (cwd_dir_list.items) |dir| {
        if (try loadAgentsInDir(scratch, io, dir, false, home_real, limits.per_file_bytes)) |loaded| {
            if (loaded.content.len > limits.total_bytes - used_content) continue;
            const file_path = try std.fs.path.join(scratch, &.{ dir, "AGENTS.md" });
            try appendStartupSection(&result, alloc, file_path, loaded.content);
            used_content += loaded.content.len;
        }
    }

    if (result.items.len == 0) return alloc.dupe(u8, "");
    return result.toOwnedSlice(alloc);
}

pub const Tracker = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    cwd: []u8,
    loaded: std.StringHashMapUnmanaged(void),
    session_dirs_loaded: usize,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, cwd: []const u8) !Tracker {
        var self = blk: {
            const norm_cwd = try resolveAbsolute(alloc, io, cwd);
            errdefer alloc.free(norm_cwd);
            break :blk Tracker{
                .alloc = alloc,
                .io = io,
                .cwd = norm_cwd,
                .loaded = .empty,
                .session_dirs_loaded = 0,
            };
        };
        errdefer self.deinit();

        var cur: ?[]const u8 = self.cwd;
        while (cur) |dir| {
            try self.markDirLoaded(dir);
            cur = std.fs.path.dirname(dir);
        }
        return self;
    }

    pub fn deinit(self: *Tracker) void {
        var it = self.loaded.keyIterator();
        while (it.next()) |key| self.alloc.free(key.*);
        self.loaded.deinit(self.alloc);
        self.alloc.free(self.cwd);
        self.* = undefined;
    }

    fn markDirLoaded(self: *Tracker, dir: []const u8) !void {
        if (self.loaded.contains(dir)) return;
        const owned = try self.alloc.dupe(u8, dir);
        errdefer self.alloc.free(owned);
        try self.loaded.put(self.alloc, owned, {});
    }

    /// Returns newly discovered subdirectory instructions (outermost to deepest).
    /// `limits.max_dirs` caps the cumulative number of AGENTS.md directories loaded
    /// by this Tracker session; `limits.total_bytes` caps content bytes per call.
    /// Caller owns the returned slice and must free it with `alloc`.
    pub fn instructionsForPath(self: *Tracker, alloc: std.mem.Allocator, target_path: []const u8, limits: Limits) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const scratch = arena.allocator();

        const norm_target = try std.fs.path.resolveAlloc(scratch, &.{ self.cwd, target_path });
        if (!isPathWithin(self.cwd, norm_target)) return null;

        const real_cwd = (try realPathAllocOrNull(scratch, self.io, self.cwd)) orelse self.cwd;
        if (try realPathAllocOrNull(scratch, self.io, norm_target)) |real_target| {
            if (!isPathWithin(real_cwd, real_target)) return null;
        } else if (std.fs.path.dirname(norm_target)) |parent| {
            if (try realPathAllocOrNull(scratch, self.io, parent)) |real_parent| {
                if (!isPathWithin(real_cwd, real_parent)) return null;
            }
        }

        const target_dir: []const u8 = blk: {
            if (std.Io.Dir.cwd().statFile(self.io, norm_target, .{})) |st| {
                if (st.kind == .directory) break :blk norm_target;
            } else |_| {}
            break :blk std.fs.path.dirname(norm_target) orelse self.cwd;
        };
        if (!isPathWithin(self.cwd, target_dir)) return null;

        if (try realPathAllocOrNull(scratch, self.io, target_dir)) |real_target_dir| {
            if (!isPathWithin(real_cwd, real_target_dir)) return null;
        }

        var dirs: std.ArrayList([]const u8) = .empty;
        var cur: ?[]const u8 = target_dir;
        while (cur) |dir| {
            if (!isPathWithin(self.cwd, dir)) break;
            if (!self.loaded.contains(dir)) try dirs.append(scratch, dir);
            cur = std.fs.path.dirname(dir);
        }

        var order: std.ArrayList([]const u8) = .empty;
        var i = dirs.items.len;
        while (i > 0) {
            i -= 1;
            try order.append(scratch, dirs.items[i]);
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        var used_content: usize = 0;

        for (order.items) |dir| {
            if (self.loaded.contains(dir)) continue;
            if (self.session_dirs_loaded >= limits.max_dirs) break;
            if (used_content >= limits.total_bytes) break;

            const loaded = (try loadAgentsInDir(scratch, self.io, dir, false, null, limits.per_file_bytes)) orelse continue;
            if (loaded.content.len > limits.total_bytes - used_content) continue;

            const rel_dir = try std.fs.path.relativeAlloc(scratch, self.cwd, null, self.cwd, dir);
            const display_dir = if (rel_dir.len == 0) "." else rel_dir;
            try out.print(alloc, "\n\n---\n# Project instructions for subdirectory {s} (from AGENTS.md)\n\n{s}\n", .{ display_dir, loaded.content });
            try self.markDirLoaded(dir);
            self.session_dirs_loaded += 1;
            used_content += loaded.content.len;
        }

        if (out.items.len == 0) return null;
        return try out.toOwnedSlice(alloc);
    }
};

fn testWriteAbs(io: std.Io, base: []const u8, rel: []const u8, data: []const u8) !void {
    const alloc = std.testing.allocator;
    const path = try std.fs.path.join(alloc, &.{ base, rel });
    defer alloc.free(path);
    if (std.fs.path.dirname(rel)) |parent| {
        const abs_parent = try std.fs.path.join(alloc, &.{ base, parent });
        defer alloc.free(abs_parent);
        try std.Io.Dir.cwd().createDirPath(io, abs_parent);
    }
    const file = try std.Io.Dir.createFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

fn testMakeAbsDir(io: std.Io, base: []const u8, rel: []const u8) !void {
    const alloc = std.testing.allocator;
    const path = try std.fs.path.join(alloc, &.{ base, rel });
    defer alloc.free(path);
    try std.Io.Dir.cwd().createDirPath(io, path);
}

test "collectStartup loads personal, cwd, and strict home-below ancestors in priority order" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];

    try testMakeAbsDir(io, base, "home/.zeepseek");
    try testWriteAbs(io, base, "home/AGENTS.md", "HOME_ROOT_MUST_NOT_APPEAR");
    try testWriteAbs(io, base, "home/.zeepseek/AGENTS.md", "personal-rule");
    try testWriteAbs(io, base, "home/work/AGENTS.md", "ancestor-rule");
    try testWriteAbs(io, base, "home/work/sub/AGENTS.md", "cwd-rule");

    const home = try std.fs.path.join(alloc, &.{ base, "home" });
    defer alloc.free(home);
    const cwd = try std.fs.path.join(alloc, &.{ base, "home/work/sub" });
    defer alloc.free(cwd);

    const out = try collectStartup(alloc, io, cwd, home, .{});
    defer alloc.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, "\n# Project instructions\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "HOME_ROOT_MUST_NOT_APPEAR") == null);
    const p_idx = std.mem.indexOf(u8, out, "personal-rule").?;
    const c_idx = std.mem.indexOf(u8, out, "cwd-rule").?;
    const a_idx = std.mem.indexOf(u8, out, "ancestor-rule").?;
    try std.testing.expect(p_idx < c_idx and c_idx < a_idx);

    const empty_home = try collectStartup(alloc, io, cwd, null, .{ .total_bytes = 0 });
    defer alloc.free(empty_home);
    try std.testing.expectEqualStrings("", empty_home);
}

test "collectStartup handles personal symlink, escaping non-personal symlink, and invalid UTF-8" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];

    try testWriteAbs(io, base, "home/personal_source.md", "linked-personal");
    try testMakeAbsDir(io, base, "home/.zeepseek");
    try testMakeAbsDir(io, base, "home/proj/sub");

    const home = try std.fs.path.join(alloc, &.{ base, "home" });
    defer alloc.free(home);
    const cwd = try std.fs.path.join(alloc, &.{ base, "home/proj/sub" });
    defer alloc.free(cwd);

    const global_link = try std.fs.path.join(alloc, &.{ home, ".zeepseek/AGENTS.md" });
    defer alloc.free(global_link);
    const personal_target = try std.fs.path.join(alloc, &.{ home, "personal_source.md" });
    defer alloc.free(personal_target);
    try std.Io.Dir.symLinkAbsolute(io, personal_target, global_link, .{});

    try testWriteAbs(io, base, "outside_shared.md", "ESCAPING_SYMLINK");
    const sub_link = try std.fs.path.join(alloc, &.{ cwd, "AGENTS.md" });
    defer alloc.free(sub_link);
    const escaping_target = try std.fs.path.join(alloc, &.{ base, "outside_shared.md" });
    defer alloc.free(escaping_target);
    try std.Io.Dir.symLinkAbsolute(io, escaping_target, sub_link, .{});

    try testWriteAbs(io, base, "home/proj/AGENTS.md", "valid-project");
    try testWriteAbs(io, base, "home/proj/sub/deep/AGENTS.md", "SHOULD_NOT_LOAD_NOT_CWD");
    const bad_utf8 = [_]u8{ 0xff, 0xfe, 0x80 };
    try testWriteAbs(io, base, "home/proj/sub2/AGENTS.md", &bad_utf8);

    const cwd2 = try std.fs.path.join(alloc, &.{ base, "home/proj/sub2" });
    defer alloc.free(cwd2);
    const out = try collectStartup(alloc, io, cwd, home, .{});
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "linked-personal") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "valid-project") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ESCAPING_SYMLINK") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "SHOULD_NOT_LOAD_NOT_CWD") == null);

    const out2 = try collectStartup(alloc, io, cwd2, home, .{});
    defer alloc.free(out2);
    try std.testing.expect(std.mem.indexOf(u8, out2, "sub2/AGENTS.md") == null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "valid-project") != null);

    // Personal symlink escaping home is rejected.
    try std.Io.Dir.deleteFileAbsolute(io, global_link);
    try std.Io.Dir.symLinkAbsolute(io, escaping_target, global_link, .{});
    const out3 = try collectStartup(alloc, io, cwd, home, .{});
    defer alloc.free(out3);
    try std.testing.expect(std.mem.indexOf(u8, out3, "linked-personal") == null);
}

test "collectStartup enforces per-file newline and UTF-8 boundaries plus total budget" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];

    try testWriteAbs(io, base, "proj/AGENTS.md", "alpha\nbeta\ngamma\n");
    try testWriteAbs(io, base, "proj/child/AGENTS.md", "ééé");
    try testMakeAbsDir(io, base, "proj/empty");
    try testWriteAbs(io, base, "proj/empty/AGENTS.md", "");

    const proj = try std.fs.path.join(alloc, &.{ base, "proj" });
    defer alloc.free(proj);
    const child = try std.fs.path.join(alloc, &.{ base, "proj/child" });
    defer alloc.free(child);

    const out = try collectStartup(alloc, io, proj, null, .{ .per_file_bytes = 8, .total_bytes = 5 });
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "beta") == null);

    const out_utf8 = try collectStartup(alloc, io, child, null, .{ .per_file_bytes = 5 });
    defer alloc.free(out_utf8);
    try std.testing.expect(std.mem.indexOf(u8, out_utf8, "éé") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out_utf8));

    const empty_out = try collectStartup(alloc, io, base, null, .{ .per_file_bytes = 0 });
    defer alloc.free(empty_out);
    try std.testing.expectEqualStrings("", empty_out);
}

test "Tracker loads nested instructions once, respects max_dirs, and skips preloaded cwd" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    try testWriteAbs(io, base, "AGENTS.md", "cwd-startup-rule");
    try testWriteAbs(io, base, "a/AGENTS.md", "level-a");
    try testWriteAbs(io, base, "a/b/AGENTS.md", "level-b");

    const cwd = try std.fs.path.join(alloc, &.{ base, "." });
    defer alloc.free(cwd);
    var tracker = try Tracker.init(alloc, io, cwd);
    defer tracker.deinit();

    const in_cwd = try tracker.instructionsForPath(alloc, "main.zig", .{});
    try std.testing.expect(in_cwd == null);

    const first = (try tracker.instructionsForPath(alloc, "a/b/file.zig", .{})).?;
    defer alloc.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "# Project instructions for subdirectory a (from AGENTS.md)\n\nlevel-a\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "subdirectory a/b (from AGENTS.md)\n\nlevel-b\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "cwd-startup-rule") == null);

    const second = try tracker.instructionsForPath(alloc, "a/b/other.zig", .{});
    try std.testing.expect(second == null);

    try testWriteAbs(io, base, "x/AGENTS.md", "level-x");
    try testWriteAbs(io, base, "x/y/AGENTS.md", "level-y");
    var limited_tracker = try Tracker.init(alloc, io, cwd);
    defer limited_tracker.deinit();
    const limited = (try limited_tracker.instructionsForPath(alloc, "x/y/file", .{ .max_dirs = 1 })).?;
    defer alloc.free(limited);
    try std.testing.expect(std.mem.indexOf(u8, limited, "level-x") != null);
    try std.testing.expect(std.mem.indexOf(u8, limited, "level-y") == null);

    const capped_again = try limited_tracker.instructionsForPath(alloc, "x/y/file", .{ .max_dirs = 1 });
    try std.testing.expect(capped_again == null);
}

test "Tracker rejects lexical and symlink escapes without marking anything loaded and handles missing files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(io, &buf)];
    try testWriteAbs(io, base, "outside/AGENTS.md", "outside-rule");
    try testWriteAbs(io, base, "proj/nested/deep/AGENTS.md", "deep-rule");
    try testWriteAbs(io, base, "proj/nested/AGENTS.md", "nested-rule");

    const cwd = try std.fs.path.join(alloc, &.{ base, "proj" });
    defer alloc.free(cwd);
    var tracker = try Tracker.init(alloc, io, cwd);
    defer tracker.deinit();

    const esc1 = try tracker.instructionsForPath(alloc, "../outside/file.txt", .{});
    try std.testing.expect(esc1 == null);
    const esc2 = try tracker.instructionsForPath(alloc, "nested/../../outside/file.txt", .{});
    try std.testing.expect(esc2 == null);
    const esc3 = try tracker.instructionsForPath(alloc, base, .{});
    try std.testing.expect(esc3 == null);

    const link_dir = try std.fs.path.join(alloc, &.{ cwd, "link_out" });
    defer alloc.free(link_dir);
    const outside_dir = try std.fs.path.join(alloc, &.{ base, "outside" });
    defer alloc.free(outside_dir);
    try std.Io.Dir.symLinkAbsolute(io, outside_dir, link_dir, .{ .is_directory = true });
    const esc4 = try tracker.instructionsForPath(alloc, "link_out/file.txt", .{});
    try std.testing.expect(esc4 == null);

    const found = (try tracker.instructionsForPath(alloc, "nested/nonexistent_dir/new_file.zig", .{})).?;
    defer alloc.free(found);
    try std.testing.expect(std.mem.indexOf(u8, found, "nested-rule") != null);

    try testWriteAbs(io, base, "proj/fresh/deep/AGENTS.md", "fresh-deep");
    const fresh = (try tracker.instructionsForPath(alloc, "fresh/deep/brand_new_file.zig", .{})).?;
    defer alloc.free(fresh);
    try std.testing.expect(std.mem.indexOf(u8, fresh, "fresh-deep") != null);
}
