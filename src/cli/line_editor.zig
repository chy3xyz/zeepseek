//! Minimal raw-mode single-line editor for inline scrollback shells.
//!
//! Redraw contract: `renderLine` ONLY rewrites the current terminal line using
//! `\r\x1b[K` (carriage return + erase to end of line) and moves the cursor back
//! with `\x1b[<N>D`. Multi-line input is NEVER re-rendered: on `Action.newline`
//! the caller writes the current line to scrollback (`\r\n`), appends
//! `editor.text() ++ "\n"` to its own `pending_prefix` buffer, and calls
//! `editor.clear()`. On `Action.submit` the caller joins
//! `pending_prefix ++ editor.text()`, calls `editor.pushHistory(full)` and
//! `editor.clear()`. `apply(.enter)` never clears `buf` automatically.
//!
//! Control-character safety: C0 control bytes (`< 0x20`) and DEL (`0x7f`) are
//! rejected by `apply`/`insertText`/`setText` and replaced with `'?'` by
//! `renderLine`, so pasted escape sequences cannot inject terminal commands.

const std = @import("std");

pub const Key = union(enum) {
    byte: u8,
    backspace,
    delete,
    left,
    right,
    home,
    end,
    up,
    down,
    enter,
    newline,
    ctrl_j,
    tab,
    ctrl_c,
    ctrl_d,
    ctrl_a,
    ctrl_e,
    ctrl_u,
    ctrl_k,
    ctrl_w,
    ctrl_l,
    esc,
    unknown,
};

pub const Action = enum {
    none,
    submit,
    newline,
    interrupt,
    eof,
    redraw_only,
    complete_tab,
    clear_screen,
    escape,
};

pub fn parseKey(seq: []const u8) Key {
    if (seq.len == 0) return .unknown;
    if (seq.len == 1) {
        return switch (seq[0]) {
            '\r' => .enter,
            '\n' => .newline,
            0x7f, 0x08 => .backspace,
            '\t' => .tab,
            0x03 => .ctrl_c,
            0x04 => .ctrl_d,
            0x01 => .ctrl_a,
            0x05 => .ctrl_e,
            0x15 => .ctrl_u,
            0x0b => .ctrl_k,
            0x17 => .ctrl_w,
            0x0c => .ctrl_l,
            0x1b => .esc,
            0x20...0x7e => .{ .byte = seq[0] },
            0x80...0xff => .{ .byte = seq[0] },
            else => .unknown,
        };
    }
    if (std.mem.eql(u8, seq, "\x1b[A")) return .up;
    if (std.mem.eql(u8, seq, "\x1b[B")) return .down;
    if (std.mem.eql(u8, seq, "\x1b[C")) return .right;
    if (std.mem.eql(u8, seq, "\x1b[D")) return .left;
    if (std.mem.eql(u8, seq, "\x1bOA")) return .up;
    if (std.mem.eql(u8, seq, "\x1bOB")) return .down;
    if (std.mem.eql(u8, seq, "\x1bOC")) return .right;
    if (std.mem.eql(u8, seq, "\x1bOD")) return .left;
    if (std.mem.eql(u8, seq, "\x1b[H") or std.mem.eql(u8, seq, "\x1b[1~") or std.mem.eql(u8, seq, "\x1bOH")) return .home;
    if (std.mem.eql(u8, seq, "\x1b[F") or std.mem.eql(u8, seq, "\x1b[4~") or std.mem.eql(u8, seq, "\x1bOF")) return .end;
    if (std.mem.eql(u8, seq, "\x1b[3~")) return .delete;
    if (std.mem.eql(u8, seq, "\x1b\r") or std.mem.eql(u8, seq, "\x1b\n")) return .newline;
    return .unknown;
}

fn isContinuation(b: u8) bool {
    return (b & 0xC0) == 0x80;
}

fn prevCodepointStart(buf: []const u8, cursor: usize) usize {
    var i = @min(cursor, buf.len);
    if (i == 0) return 0;
    i -= 1;
    while (i > 0 and isContinuation(buf[i])) : (i -= 1) {}
    return i;
}

fn nextCodepointEnd(buf: []const u8, cursor: usize) usize {
    if (cursor >= buf.len) return buf.len;
    const seq_len = std.unicode.utf8ByteSequenceLength(buf[cursor]) catch 1;
    var next = @min(buf.len, cursor + @as(usize, seq_len));
    while (next < buf.len and isContinuation(buf[next])) : (next += 1) {}
    return next;
}

fn isWordSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

fn isCombining(cp: u21) bool {
    return (cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x0483 and cp <= 0x0489) or
        (cp >= 0x0591 and cp <= 0x05BD) or
        (cp >= 0x0610 and cp <= 0x061A) or
        (cp >= 0x064B and cp <= 0x065F) or
        (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or
        (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0xFE00 and cp <= 0xFE0F) or
        (cp >= 0xFE20 and cp <= 0xFE2F);
}

pub fn codepointWidth(cp: u21) usize {
    if (cp == 0) return 0;
    if (cp < 0x20 or (cp >= 0x7F and cp < 0xA0)) return 1;
    if (isCombining(cp)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2329 and cp <= 0x232A) or
        (cp >= 0x2E80 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE30 and cp <= 0xFE4F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x3FFFD)) return 2;
    return 1;
}

pub fn displayWidth(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x20 or s[i] == 0x7f) {
            cols += 1;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            cols += 1;
            i += 1;
            continue;
        };
        const end = @min(s.len, i + @as(usize, seq_len));
        const cp = std.unicode.utf8Decode(s[i..end]) catch {
            cols += 1;
            i += 1;
            continue;
        };
        cols += codepointWidth(cp);
        i = end;
    }
    return cols;
}

fn isInsertableByte(b: u8) bool {
    return b >= 0x20 and b != 0x7f;
}

pub fn renderLine(alloc: std.mem.Allocator, prompt: []const u8, text: []const u8, cursor: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\r\x1b[K");
    try out.appendSlice(alloc, prompt);

    for (text) |b| {
        try out.append(alloc, if (isInsertableByte(b)) b else '?');
    }

    const cur = @min(cursor, text.len);
    const after_cols = displayWidth(text[cur..]);
    if (after_cols > 0) {
        try out.print(alloc, "\x1b[{d}D", .{after_cols});
    }
    return out.toOwnedSlice(alloc);
}

pub const Editor = struct {
    alloc: std.mem.Allocator,
    buf: std.ArrayList(u8),
    cursor: usize,
    prompt: []const u8,
    history: std.ArrayList([]u8),
    history_index: ?usize,
    draft: std.ArrayList(u8),

    pub fn init(alloc: std.mem.Allocator, prompt: []const u8) Editor {
        return .{
            .alloc = alloc,
            .buf = .empty,
            .cursor = 0,
            .prompt = prompt,
            .history = .empty,
            .history_index = null,
            .draft = .empty,
        };
    }

    pub fn deinit(self: *Editor) void {
        self.buf.deinit(self.alloc);
        for (self.history.items) |item| self.alloc.free(item);
        self.history.deinit(self.alloc);
        self.draft.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn setPrompt(self: *Editor, prompt: []const u8) void {
        self.prompt = prompt;
    }

    pub fn clear(self: *Editor) void {
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.history_index = null;
        self.draft.clearRetainingCapacity();
    }

    pub fn text(self: *const Editor) []const u8 {
        return self.buf.items;
    }

    pub fn pushHistory(self: *Editor, entry: []const u8) !void {
        self.history_index = null;
        self.draft.clearRetainingCapacity();
        const trimmed = std.mem.trim(u8, entry, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.history.items.len > 0) {
            const last = self.history.items[self.history.items.len - 1];
            if (std.mem.eql(u8, last, entry)) return;
        }
        const copy = try self.alloc.dupe(u8, entry);
        errdefer self.alloc.free(copy);
        try self.history.append(self.alloc, copy);
    }

    pub fn setText(self: *Editor, s: []const u8) !void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.alloc);
        for (s) |b| {
            if (isInsertableByte(b)) try clean.append(self.alloc, b);
        }
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.alloc, clean.items);
        self.cursor = self.buf.items.len;
        self.history_index = null;
    }

    pub fn insertText(self: *Editor, s: []const u8) !void {
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(self.alloc);
        for (s) |b| {
            if (isInsertableByte(b)) try clean.append(self.alloc, b);
        }
        if (clean.items.len == 0) return;
        try self.buf.insertSlice(self.alloc, self.cursor, clean.items);
        self.cursor += clean.items.len;
        self.history_index = null;
    }

    fn replaceBuffer(self: *Editor, s: []const u8) !void {
        self.buf.clearRetainingCapacity();
        try self.buf.appendSlice(self.alloc, s);
        self.cursor = self.buf.items.len;
    }

    fn historyOlder(self: *Editor) !void {
        if (self.history.items.len == 0) return;
        if (self.history_index) |idx| {
            if (idx == 0) return;
            self.history_index = idx - 1;
        } else {
            self.draft.clearRetainingCapacity();
            try self.draft.appendSlice(self.alloc, self.buf.items);
            self.history_index = self.history.items.len - 1;
        }
        try self.replaceBuffer(self.history.items[self.history_index.?]);
    }

    fn historyNewer(self: *Editor) !void {
        if (self.history_index) |idx| {
            if (idx + 1 < self.history.items.len) {
                self.history_index = idx + 1;
                try self.replaceBuffer(self.history.items[idx + 1]);
            } else {
                self.history_index = null;
                try self.replaceBuffer(self.draft.items);
            }
        }
    }

    pub fn apply(self: *Editor, key: Key) Action {
        switch (key) {
            .byte => |b| {
                if (!isInsertableByte(b)) return .none;
                self.buf.insert(self.alloc, self.cursor, b) catch return .none;
                self.cursor += 1;
                self.history_index = null;
                return .redraw_only;
            },
            .backspace => {
                if (self.cursor == 0) return .none;
                const prev = prevCodepointStart(self.buf.items, self.cursor);
                self.buf.replaceRange(self.alloc, prev, self.cursor - prev, &.{}) catch return .none;
                self.cursor = prev;
                return .redraw_only;
            },
            .delete => {
                if (self.cursor >= self.buf.items.len) return .none;
                const next = nextCodepointEnd(self.buf.items, self.cursor);
                self.buf.replaceRange(self.alloc, self.cursor, next - self.cursor, &.{}) catch return .none;
                return .redraw_only;
            },
            .left => {
                if (self.cursor == 0) return .none;
                self.cursor = prevCodepointStart(self.buf.items, self.cursor);
                return .redraw_only;
            },
            .right => {
                if (self.cursor >= self.buf.items.len) return .none;
                self.cursor = nextCodepointEnd(self.buf.items, self.cursor);
                return .redraw_only;
            },
            .home, .ctrl_a => {
                self.cursor = 0;
                return .redraw_only;
            },
            .end, .ctrl_e => {
                self.cursor = self.buf.items.len;
                return .redraw_only;
            },
            .ctrl_u => {
                if (self.cursor == 0) return .none;
                self.buf.replaceRange(self.alloc, 0, self.cursor, &.{}) catch return .none;
                self.cursor = 0;
                return .redraw_only;
            },
            .ctrl_k => {
                if (self.cursor >= self.buf.items.len) return .none;
                self.buf.shrinkRetainingCapacity(self.cursor);
                return .redraw_only;
            },
            .ctrl_w => {
                if (self.cursor == 0) return .none;
                var start = self.cursor;
                while (start > 0 and isWordSpace(self.buf.items[start - 1])) : (start -= 1) {}
                while (start > 0 and !isWordSpace(self.buf.items[start - 1])) {
                    start = prevCodepointStart(self.buf.items, start);
                }
                self.buf.replaceRange(self.alloc, start, self.cursor - start, &.{}) catch return .none;
                self.cursor = start;
                return .redraw_only;
            },
            .up => {
                self.historyOlder() catch return .none;
                return .redraw_only;
            },
            .down => {
                self.historyNewer() catch return .none;
                return .redraw_only;
            },
            .enter => return .submit,
            .newline, .ctrl_j => return .newline,
            .tab => return .complete_tab,
            .ctrl_c => return .interrupt,
            .ctrl_d => {
                if (self.buf.items.len == 0) return .eof;
                return self.apply(.delete);
            },
            .ctrl_l => return .clear_screen,
            .esc => return .escape,
            .unknown => return .none,
        }
    }
};

pub const RawMode = struct {
    fd: std.posix.fd_t,
    original: std.posix.termios,
    active: bool,

    pub fn enable() !RawMode {
        return enableOnFd(std.posix.STDIN_FILENO);
    }

    pub fn enableOnFd(fd: std.posix.fd_t) !RawMode {
        const orig = std.posix.tcgetattr(fd) catch return error.NotATerminal;
        var raw = orig;

        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        raw.cc[@intFromEnum(std.posix.V.MIN)] = 1;
        raw.cc[@intFromEnum(std.posix.V.TIME)] = 0;

        try std.posix.tcsetattr(fd, .NOW, raw);
        return .{
            .fd = fd,
            .original = orig,
            .active = true,
        };
    }

    pub fn restore(self: *RawMode) void {
        if (!self.active) return;
        std.posix.tcsetattr(self.fd, .NOW, self.original) catch {};
        self.active = false;
    }

    pub fn deinit(self: *RawMode) void {
        self.restore();
    }
};

pub fn readInputByte(buf: []u8) !usize {
    return std.posix.read(std.posix.STDIN_FILENO, buf);
}

fn pollReadable(fd: std.posix.fd_t, timeout_ms: i32) !bool {
    var fds = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const n = try std.posix.poll(&fds, timeout_ms);
    if (n == 0) return false;
    return (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) != 0;
}

pub fn readKeyPosix(poll_timeout_ms: i32) !?Key {
    return readKeyPosixFd(std.posix.STDIN_FILENO, poll_timeout_ms);
}

pub fn readKeyPosixFd(fd: std.posix.fd_t, poll_timeout_ms: i32) !?Key {
    var seq: [8]u8 = undefined;
    const n = try std.posix.read(fd, seq[0..1]);
    if (n == 0) return null;

    const b0 = seq[0];
    if (b0 != 0x1b) {
        return parseKey(seq[0..1]);
    }

    if (!try pollReadable(fd, poll_timeout_ms)) return .esc;
    const n2 = try std.posix.read(fd, seq[1..2]);
    if (n2 == 0) return .esc;
    const b1 = seq[1];

    if (b1 == '\r' or b1 == '\n') return .newline;
    if (b1 != '[' and b1 != 'O') return .unknown;

    var len: usize = 2;
    while (len < seq.len) {
        if (!try pollReadable(fd, 10)) break;
        const rn = try std.posix.read(fd, seq[len .. len + 1]);
        if (rn == 0) break;
        const b = seq[len];
        len += 1;
        if (b >= 0x40 and b <= 0x7E) break;
    }
    return parseKey(seq[0..len]);
}

test "refAllDecls semantically analyzes every public declaration" {
    std.testing.refAllDecls(@This());
}

test "parseKey maps control bytes and escape sequences" {
    try std.testing.expectEqual(Key.enter, parseKey("\r"));
    try std.testing.expectEqual(Key{ .newline = {} }, parseKey("\n"));
    try std.testing.expectEqual(Key.backspace, parseKey("\x7f"));
    try std.testing.expectEqual(Key.backspace, parseKey("\x08"));
    try std.testing.expectEqual(Key.tab, parseKey("\t"));
    try std.testing.expectEqual(Key.ctrl_c, parseKey("\x03"));
    try std.testing.expectEqual(Key.ctrl_d, parseKey("\x04"));
    try std.testing.expectEqual(Key.ctrl_a, parseKey("\x01"));
    try std.testing.expectEqual(Key.ctrl_e, parseKey("\x05"));
    try std.testing.expectEqual(Key.ctrl_u, parseKey("\x15"));
    try std.testing.expectEqual(Key.ctrl_k, parseKey("\x0b"));
    try std.testing.expectEqual(Key.ctrl_w, parseKey("\x17"));
    try std.testing.expectEqual(Key.ctrl_l, parseKey("\x0c"));
    try std.testing.expectEqual(Key.esc, parseKey("\x1b"));

    try std.testing.expectEqual(Key.up, parseKey("\x1b[A"));
    try std.testing.expectEqual(Key.down, parseKey("\x1b[B"));
    try std.testing.expectEqual(Key.right, parseKey("\x1b[C"));
    try std.testing.expectEqual(Key.left, parseKey("\x1b[D"));
    try std.testing.expectEqual(Key.home, parseKey("\x1b[H"));
    try std.testing.expectEqual(Key.home, parseKey("\x1b[1~"));
    try std.testing.expectEqual(Key.end, parseKey("\x1b[F"));
    try std.testing.expectEqual(Key.end, parseKey("\x1b[4~"));
    try std.testing.expectEqual(Key.delete, parseKey("\x1b[3~"));
    try std.testing.expectEqual(Key{ .newline = {} }, parseKey("\x1b\r"));
    try std.testing.expectEqual(Key{ .newline = {} }, parseKey("\x1b\n"));
    try std.testing.expectEqual(Key{ .byte = 'a' }, parseKey("a"));
    try std.testing.expectEqual(Key{ .byte = 0xe4 }, parseKey("\xe4"));
    try std.testing.expectEqual(Key.unknown, parseKey("\x1b[99z"));
    try std.testing.expectEqual(Key.unknown, parseKey(""));
}

test "insert ASCII and Chinese with UTF-8 safe cursor movement" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();

    for ("ab") |b| _ = ed.apply(.{ .byte = b });
    for ("你好") |b| _ = ed.apply(.{ .byte = b });
    try std.testing.expectEqualStrings("ab你好", ed.text());
    try std.testing.expect(std.unicode.utf8ValidateSlice(ed.text()));
    try std.testing.expectEqual(@as(usize, 8), ed.cursor);

    _ = ed.apply(.left);
    try std.testing.expectEqual(@as(usize, 5), ed.cursor);
    _ = ed.apply(.left);
    try std.testing.expectEqual(@as(usize, 2), ed.cursor);
    _ = ed.apply(.right);
    try std.testing.expectEqual(@as(usize, 5), ed.cursor);

    _ = ed.apply(.backspace);
    try std.testing.expectEqualStrings("ab好", ed.text());
    try std.testing.expect(std.unicode.utf8ValidateSlice(ed.text()));
    _ = ed.apply(.end);
    _ = ed.apply(.backspace);
    try std.testing.expectEqualStrings("ab", ed.text());
    try std.testing.expect(std.unicode.utf8ValidateSlice(ed.text()));

    _ = ed.apply(.home);
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    _ = ed.apply(.left);
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);

    _ = ed.apply(.delete);
    try std.testing.expectEqualStrings("b", ed.text());
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    try std.testing.expect(std.unicode.utf8ValidateSlice(ed.text()));
}

test "delete forward removes whole Chinese character mid-string" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();
    try ed.setText("你好吗");
    try std.testing.expectEqual(@as(usize, 9), ed.cursor);

    _ = ed.apply(.home);
    _ = ed.apply(.right);
    try std.testing.expectEqual(@as(usize, 3), ed.cursor);
    _ = ed.apply(.delete);
    try std.testing.expectEqualStrings("你吗", ed.text());
    try std.testing.expectEqual(@as(usize, 3), ed.cursor);
    try std.testing.expect(std.unicode.utf8ValidateSlice(ed.text()));
}

test "home end ctrl_a ctrl_e and ctrl_u ctrl_k ctrl_w" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();

    try ed.setText("hello 世界 foo");
    _ = ed.apply(.ctrl_w);
    try std.testing.expectEqualStrings("hello 世界 ", ed.text());

    _ = ed.apply(.ctrl_w);
    try std.testing.expectEqualStrings("hello ", ed.text());
    try std.testing.expectEqual(@as(usize, 6), ed.cursor);

    try ed.setText("hello 世界 foo");
    _ = ed.apply(.ctrl_u);
    try std.testing.expectEqualStrings("", ed.text());
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);

    try ed.setText("abc中文def");
    _ = ed.apply(.home);
    for (0..4) |_| _ = ed.apply(.right);
    try std.testing.expectEqual(@as(usize, 6), ed.cursor);
    _ = ed.apply(.ctrl_k);
    try std.testing.expectEqualStrings("abc中", ed.text());
    try std.testing.expectEqual(@as(usize, 6), ed.cursor);

    _ = ed.apply(.ctrl_e);
    try std.testing.expectEqual(@as(usize, 6), ed.cursor);
    _ = ed.apply(.end);
    try std.testing.expectEqual(@as(usize, 6), ed.cursor);
}

test "control bytes and ESC are stripped from input" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();

    try std.testing.expectEqual(Action.none, ed.apply(.{ .byte = 0x1b }));
    try std.testing.expectEqual(Action.none, ed.apply(.{ .byte = 0x07 }));
    try std.testing.expectEqual(Action.none, ed.apply(.{ .byte = 0x01 }));
    try std.testing.expectEqual(Action.none, ed.apply(.{ .byte = 0x7f }));
    try std.testing.expectEqual(Action.none, ed.apply(.{ .byte = 0x00 }));
    try std.testing.expectEqualStrings("", ed.text());

    try ed.insertText("a\x1b[31mred\x07\nb");
    try std.testing.expectEqualStrings("a[31mredb", ed.text());
    try std.testing.expect(std.mem.indexOfScalar(u8, ed.text(), 0x1b) == null);

    const rendered = try renderLine(alloc, "› ", "x\x1b[2Jy", 0);
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\x1b[2J") == null);
}

test "history up down restores draft and prior entries" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();

    try ed.pushHistory("first");
    try ed.pushHistory("second");
    try ed.pushHistory("second");
    try ed.pushHistory("   ");
    try std.testing.expectEqual(@as(usize, 2), ed.history.items.len);

    try ed.setText("draft in progress");
    _ = ed.apply(.up);
    try std.testing.expectEqualStrings("second", ed.text());
    try std.testing.expectEqual(@as(usize, 6), ed.cursor);

    _ = ed.apply(.up);
    try std.testing.expectEqualStrings("first", ed.text());
    _ = ed.apply(.up);
    try std.testing.expectEqualStrings("first", ed.text());

    _ = ed.apply(.down);
    try std.testing.expectEqualStrings("second", ed.text());
    _ = ed.apply(.down);
    try std.testing.expectEqualStrings("draft in progress", ed.text());
    try std.testing.expectEqual(ed.history_index, null);
    _ = ed.apply(.down);
    try std.testing.expectEqualStrings("draft in progress", ed.text());
}

test "editing a recalled history entry detaches history_index" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();
    try ed.pushHistory("abc");
    _ = ed.apply(.up);
    try std.testing.expectEqualStrings("abc", ed.text());
    _ = ed.apply(.{ .byte = '!' });
    try std.testing.expectEqualStrings("abc!", ed.text());
    try std.testing.expectEqual(ed.history_index, null);
    _ = ed.apply(.up);
    try std.testing.expectEqualStrings("abc", ed.text());
}

test "enter submit does not clear buffer and caller clears and pushes history" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();
    _ = ed.apply(.{ .byte = 'h' });
    try std.testing.expectEqual(Action.submit, ed.apply(.enter));
    try std.testing.expectEqualStrings("h", ed.text());
    try ed.pushHistory(ed.text());
    ed.clear();
    try std.testing.expectEqualStrings("", ed.text());
    try std.testing.expectEqual(@as(usize, 0), ed.cursor);
    try std.testing.expectEqual(@as(usize, 1), ed.history.items.len);
}

test "ctrl_d ctrl_c newline tab ctrl_l esc action mapping" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();

    try std.testing.expectEqual(Action.eof, ed.apply(.ctrl_d));
    _ = ed.apply(.{ .byte = 'x' });
    try std.testing.expectEqual(Action.none, ed.apply(.ctrl_d));
    try std.testing.expectEqualStrings("x", ed.text());
    _ = ed.apply(.left);
    try std.testing.expectEqual(Action.redraw_only, ed.apply(.ctrl_d));
    try std.testing.expectEqualStrings("", ed.text());

    _ = ed.apply(.{ .byte = 'k' });
    try std.testing.expectEqual(Action.interrupt, ed.apply(.ctrl_c));
    try std.testing.expectEqualStrings("k", ed.text());

    try std.testing.expectEqual(Action.newline, ed.apply(.newline));
    try std.testing.expectEqual(Action.newline, ed.apply(.ctrl_j));
    try std.testing.expectEqual(Action.complete_tab, ed.apply(.tab));
    try std.testing.expectEqual(Action.clear_screen, ed.apply(.ctrl_l));
    try std.testing.expectEqual(Action.escape, ed.apply(.esc));
}

test "setText and setPrompt and clear reset state" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();
    try ed.pushHistory("old");
    try ed.setText("replacement");
    try std.testing.expectEqualStrings("replacement", ed.text());
    try std.testing.expectEqual(@as(usize, 11), ed.cursor);
    ed.setPrompt("» ");
    try std.testing.expectEqualStrings("» ", ed.prompt);
    _ = ed.apply(.up);
    try std.testing.expectEqualStrings("old", ed.text());
    ed.clear();
    try std.testing.expectEqualStrings("", ed.text());
    try std.testing.expectEqualStrings("» ", ed.prompt);
    try std.testing.expectEqual(ed.history_index, null);
}

test "renderLine uses CR erase-to-EOL and moves cursor back by display columns" {
    const alloc = std.testing.allocator;
    const line = try renderLine(alloc, "› ", "ab中文", 2);
    defer alloc.free(line);
    try std.testing.expect(std.mem.startsWith(u8, line, "\r\x1b[K"));
    try std.testing.expect(std.mem.indexOf(u8, line, "› ") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "ab中文") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "\x1b[4D"));
    try std.testing.expectEqualStrings("\r\x1b[K› ab中文\x1b[4D", line);

    const at_end = try renderLine(alloc, "› ", "ab中文", 8);
    defer alloc.free(at_end);
    try std.testing.expectEqualStrings("\r\x1b[K› ab中文", at_end);
    try std.testing.expect(std.mem.indexOf(u8, at_end, "D") == null);

    const mid_ascii = try renderLine(alloc, "> ", "hello", 2);
    defer alloc.free(mid_ascii);
    try std.testing.expectEqualStrings("\r\x1b[K> hello\x1b[3D", mid_ascii);
}

test "displayWidth handles wide characters and combining marks" {
    try std.testing.expectEqual(@as(usize, 4), displayWidth("中文"));
    try std.testing.expectEqual(@as(usize, 4), displayWidth("a中b"));
    try std.testing.expectEqual(@as(usize, 1), displayWidth("e\u{301}"));
}

test "insertText inserts mid-line at cursor and keeps cursor consistent" {
    const alloc = std.testing.allocator;
    var ed = Editor.init(alloc, "› ");
    defer ed.deinit();
    try ed.setText("你好世界");
    _ = ed.apply(.left);
    _ = ed.apply(.left);
    try std.testing.expectEqual(@as(usize, 6), ed.cursor);
    try ed.insertText("和\n爱");
    try std.testing.expectEqualStrings("你好和爱世界", ed.text());
    try std.testing.expect(std.unicode.utf8ValidateSlice(ed.text()));
    try std.testing.expectEqual(@as(usize, 12), ed.cursor);
}
