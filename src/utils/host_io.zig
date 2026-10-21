//! File and clock helpers that stay valid when Zig's `std.c` POSIX
//! bindings collapse to `void` on Windows.
//!
//! macOS and Linux keep using `std.c.open` and `clock_gettime`. Windows
//! uses the C runtime `_open` plus kernel32 for the clock and directory walk.

const std = @import("std");
const builtin = @import("builtin");

pub const Accmode = enum { rdonly, wronly, rdwr };

pub const Open = struct {
    accmode: Accmode = .rdonly,
    creat: bool = false,
    trunc: bool = false,
    append: bool = false,
    directory: bool = false,
};

pub fn open(path: [*:0]const u8, how: Open, mode: u32) c_int {
    if (comptime builtin.os.tag == .windows) {
        return openWindows(path, how, mode);
    } else {
        var flags: std.c.O = .{};
        flags.ACCMODE = switch (how.accmode) {
            .rdonly => .RDONLY,
            .wronly => .WRONLY,
            .rdwr => .RDWR,
        };
        flags.CREAT = how.creat;
        flags.TRUNC = how.trunc;
        flags.APPEND = how.append;
        flags.DIRECTORY = how.directory;
        return std.c.open(path, flags, @as(std.c.mode_t, @intCast(mode)));
    }
}

pub fn close(fd: c_int) c_int {
    if (comptime builtin.os.tag == .windows) {
        return windows._close(fd);
    } else {
        return std.c.close(fd);
    }
}

pub fn read(fd: c_int, buf: [*]u8, nbyte: usize) isize {
    if (comptime builtin.os.tag == .windows) {
        if (nbyte == 0) return 0;
        return windows._read(fd, buf, @intCast(@min(nbyte, std.math.maxInt(c_uint))));
    } else {
        return std.c.read(fd, buf, nbyte);
    }
}

pub fn write(fd: c_int, buf: [*]const u8, nbyte: usize) isize {
    if (comptime builtin.os.tag == .windows) {
        if (nbyte == 0) return 0;
        return windows._write(fd, buf, @intCast(@min(nbyte, std.math.maxInt(c_uint))));
    } else {
        return std.c.write(fd, buf, nbyte);
    }
}

pub fn seekEnd(fd: c_int) i64 {
    if (comptime builtin.os.tag == .windows) {
        return windows._lseeki64(fd, 0, 2);
    } else {
        return std.c.lseek(fd, 0, std.c.SEEK.END);
    }
}

pub fn truncate(fd: c_int, length: i64) c_int {
    if (comptime builtin.os.tag == .windows) {
        return windows._chsize_s(fd, length);
    } else {
        return std.c.ftruncate(fd, length);
    }
}

pub fn sync(fd: c_int) c_int {
    if (comptime builtin.os.tag == .windows) {
        return windows._commit(fd);
    } else {
        return std.c.fsync(fd);
    }
}

pub fn isDirectory(path: [*:0]const u8) bool {
    if (comptime builtin.os.tag == .windows) {
        const attrs = windows.GetFileAttributesA(path);
        if (attrs == windows.invalid_attributes) return false;
        return attrs & windows.file_attribute_directory != 0;
    } else {
        const fd = open(path, .{ .directory = true }, 0);
        if (fd < 0) return false;
        _ = std.c.close(fd);
        return true;
    }
}

pub fn wallMillis() i64 {
    if (comptime builtin.os.tag == .windows) {
        var tv: std.c.timeval = undefined;
        if (std.c.gettimeofday(&tv, null) != 0) return 0;
        return @as(i64, tv.sec) * 1000 + @divTrunc(@as(i64, tv.usec), 1000);
    } else {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }
}

pub fn wallSeconds() i64 {
    return @divTrunc(wallMillis(), 1000);
}

pub fn monoSeconds() i64 {
    if (comptime builtin.os.tag == .windows) {
        var freq: i64 = 0;
        var counter: i64 = 0;
        if (windows.QueryPerformanceFrequency(&freq) == 0 or freq == 0) return wallSeconds();
        if (windows.QueryPerformanceCounter(&counter) == 0) return wallSeconds();
        return @divTrunc(counter, freq);
    } else {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC_RAW, &ts);
        return ts.sec;
    }
}

pub fn sleepMs(ms: u64) void {
    if (comptime builtin.os.tag == .windows) {
        windows.Sleep(@intCast(@min(ms, std.math.maxInt(u32))));
    } else {
        const ts = std.c.timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * 1_000_000),
        };
        _ = std.c.nanosleep(&ts, null);
    }
}

pub const DirIter = struct {
    inner: Inner,

    const Inner = if (builtin.os.tag == .windows)
        struct {
            handle: ?*anyopaque = null,
            data: windows.FindDataA = undefined,
            first: bool = true,
        }
    else
        struct {
            dir: ?*std.c.DIR = null,
        };

    pub fn open(path: [*:0]const u8) ?DirIter {
        if (comptime builtin.os.tag == .windows) {
            var pattern: [520:0]u8 = undefined;
            const slice = std.mem.sliceTo(path, 0);
            _ = std.fmt.bufPrintSentinel(&pattern, "{s}\\*", .{slice}, 0) catch return null;
            var iter = DirIter{ .inner = .{} };
            iter.inner.handle = windows.FindFirstFileA(&pattern, &iter.inner.data);
            if (windows.isInvalidHandle(iter.inner.handle)) return null;
            return iter;
        } else {
            const dir = std.c.opendir(path) orelse return null;
            return .{ .inner = .{ .dir = dir } };
        }
    }

    pub fn next(self: *DirIter) ?[]const u8 {
        if (comptime builtin.os.tag == .windows) {
            while (true) {
                if (self.inner.first) {
                    self.inner.first = false;
                } else if (windows.FindNextFileA(self.inner.handle, &self.inner.data) == 0) {
                    return null;
                }
                const name = std.mem.sliceTo(&self.inner.data.cFileName, 0);
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                return name;
            }
        } else {
            const entry = std.c.readdir(self.inner.dir orelse return null) orelse return null;
            const name = std.mem.sliceTo(&entry.name, 0);
            if (name.len == 0) return null;
            return name;
        }
    }

    pub fn close(self: *DirIter) void {
        if (comptime builtin.os.tag == .windows) {
            if (!windows.isInvalidHandle(self.inner.handle)) _ = windows.FindClose(self.inner.handle);
            self.inner.handle = null;
        } else {
            if (self.inner.dir) |dir| _ = std.c.closedir(dir);
            self.inner.dir = null;
        }
    }
};

fn openWindows(path: [*:0]const u8, how: Open, mode: u32) c_int {
    var flags: c_int = windows.o_binary;
    flags |= switch (how.accmode) {
        .rdonly => windows.o_rdonly,
        .wronly => windows.o_wronly,
        .rdwr => windows.o_rdwr,
    };
    if (how.creat) flags |= windows.o_creat;
    if (how.trunc) flags |= windows.o_trunc;
    if (how.append) flags |= windows.o_append;
    return windows._open(path, flags, @as(c_int, @intCast(mode)));
}

const windows = struct {
    const o_rdonly: c_int = 0x0000;
    const o_wronly: c_int = 0x0001;
    const o_rdwr: c_int = 0x0002;
    const o_append: c_int = 0x0008;
    const o_creat: c_int = 0x0100;
    const o_trunc: c_int = 0x0200;
    const o_binary: c_int = 0x8000;
    const file_attribute_directory: u32 = 0x10;
    const invalid_attributes: u32 = 0xFFFFFFFF;

    const FileTime = extern struct { low: u32, high: u32 };

    const FindDataA = extern struct {
        file_attributes: u32,
        creation_time: FileTime,
        last_access_time: FileTime,
        last_write_time: FileTime,
        file_size_high: u32,
        file_size_low: u32,
        reserved0: u32,
        reserved1: u32,
        cFileName: [260]u8,
        cAlternateFileName: [14]u8,
    };

    extern "c" fn _open(path: [*:0]const u8, oflag: c_int, ...) c_int;
    extern "c" fn _close(fd: c_int) c_int;
    extern "c" fn _read(fd: c_int, buf: [*]u8, count: c_uint) c_int;
    extern "c" fn _write(fd: c_int, buf: [*]const u8, count: c_uint) c_int;
    extern "c" fn _lseeki64(fd: c_int, offset: i64, origin: c_int) i64;
    extern "c" fn _chsize_s(fd: c_int, size: i64) c_int;
    extern "c" fn _commit(fd: c_int) c_int;
    extern "kernel32" fn GetFileAttributesA(path: [*:0]const u8) u32;
    extern "kernel32" fn QueryPerformanceCounter(lp: *i64) i32;
    extern "kernel32" fn QueryPerformanceFrequency(lp: *i64) i32;
    extern "kernel32" fn Sleep(ms: u32) void;
    extern "kernel32" fn FindFirstFileA(name: [*:0]const u8, data: *FindDataA) ?*anyopaque;
    extern "kernel32" fn FindNextFileA(handle: ?*anyopaque, data: *FindDataA) i32;
    extern "kernel32" fn FindClose(handle: ?*anyopaque) i32;

    fn isInvalidHandle(handle: ?*anyopaque) bool {
        return handle == null or handle == @as(?*anyopaque, @ptrFromInt(std.math.maxInt(usize)));
    }
};

test "wall clock moves forward" {
    const a = wallMillis();
    const b = wallMillis();
    try std.testing.expect(a > 0);
    try std.testing.expect(b >= a);
}
