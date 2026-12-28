//! Zeepseek TUI — ZigZag Elm Architecture
//!
//! New main entry point using ZigZag's Model-Update-View pattern.
//! Replaces the monolithic tui.zig with clean, componentized architecture.
//!
//! Architecture:
//!   App (root Model)
//!   - messages[]       (chat history)
//!   - input editing    (inline)
//!   - command palette  (overlay)
//!   - help overlay     (overlay)

const std = @import("std");
const host_io = @import("../utils/host_io.zig");
const zz = @import("zigzag");
const cc = @import("c");
const stream_client_mod = @import("../net/stream_client.zig");
const SlashDispatcher = @import("slash_command_dispatcher.zig");
const theme = @import("theme.zig");
const ansi_text = @import("ansi_text.zig");
const dispatch_loop = @import("../dispatch/cache_first_loop.zig");
const zeep_config = @import("../utils/config.zig");
const tools_mod = @import("../tools/mod.zig");
const ProviderManager = @import("../providers/manager.zig").ProviderManager;
const ProviderConfig = @import("../providers/manager.zig").ProviderConfig;
const I18nManager = @import("../i18n/manager.zig").I18nManager;
const Sandbox = @import("../utils/sandbox.zig").Sandbox;
const subagent_mod = @import("../agent/subagent.zig");
const session_manager = @import("../storage/session_manager.zig");
const ContextManager = @import("../dispatch/context_manager.zig").ContextManager;
const ImmutablePrefix = @import("../dispatch/context_manager.zig").ImmutablePrefix;
const reasonix_mod = @import("../cache/reasonix.zig");
const models_catalog = @import("../providers/models.zig");
const tokenizer_mod = @import("../utils/tokenizer.zig");
const clipboard = @import("../utils/clipboard.zig");
const doctor = @import("../utils/doctor.zig");

// ── Session catalog access ────────────────────────────────────────────
const session_catalog = @import("../storage/session_catalog.zig");
const journal_mod = @import("../storage/journal.zig");
const side_git_mod = @import("../workspace/side_git.zig");
const project_instructions_mod = @import("../utils/project_instructions.zig");
const tool_result_store_mod = @import("../tools/tool_result_store.zig");
const rsi_mod = @import("../rsi/mod.zig");
const localeFromEnvlang = @import("../i18n/strings.zig").localeFromEnvlang;

const join = zz.join;

const CacheDecision = enum { none, hit, miss };

// ═══════════════════════════════════════════════════════════════════════
// ANSI helpers — from theme.zig Pal (Catppuccin Mocha)
// ═══════════════════════════════════════════════════════════════════════

const Pal = theme.Pal;
const R = Pal.R;
const B = Pal.B;
const D = Pal.D;
const U = Pal.U;
const I = "\x1b[3m";      // italic

const CodeBg = Pal.bg_code;
const CodeInlineBg = Pal.bg_code_inline;
const SearchHighlight = Pal.bg_highlight;

// ═══════════════════════════════════════════════════════════════════════
// Formatting helpers
// ═══════════════════════════════════════════════════════════════════════

fn appendFmt(buf: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    if (std.fmt.allocPrint(a, fmt, args)) |s| {
        buf.appendSlice(a, s) catch {};
    } else |_| {}
}

// ═══════════════════════════════════════════════════════════════════════
// Markdown → ANSI renderer (lightweight, inline)
// ═══════════════════════════════════════════════════════════════════════

fn renderMarkdownAnsi(buf: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8, width: u16) void {
    var in_code_block = false;
    var code_lang: []const u8 = "";
    var code_lines: [512][]const u8 = undefined;
    var code_count: usize = 0;
    var line_iter = std.mem.splitScalar(u8, text, '\n');
    while (line_iter.next()) |line| {
        // Code block fence
        if (std.mem.startsWith(u8, line, "```")) {
            if (in_code_block) {
                renderCodeBlockWithLineNums(buf, a, &code_lines, code_count, code_lang, width);
                code_count = 0;
                in_code_block = false;
            } else {
                in_code_block = true;
                code_lang = if (line.len > 3) std.mem.trim(u8, line[3..], " ") else "";
                code_count = 0;
            }
            continue;
        }

        if (in_code_block) {
            if (code_count < code_lines.len) {
                code_lines[code_count] = line;
                code_count += 1;
            }
            continue;
        }

        // Headings
        if (std.mem.startsWith(u8, line, "# ")) {
            const wrapped = ansi_text.wrapLine(a, line[2..], width) catch {
                appendFmt(buf, a, "{s}{s}{s}{s}\n", .{ B, Pal.blue, line[2..], R });
                continue;
            };
            defer ansi_text.freeWrapped(a, wrapped);
            for (wrapped) |sub| {
                appendFmt(buf, a, "{s}{s}{s}{s}\n", .{ B, Pal.blue, sub, R });
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "## ")) {
            const wrapped = ansi_text.wrapLine(a, line[3..], width) catch {
                appendFmt(buf, a, "{s}{s}{s}{s}\n", .{ B, Pal.green, line[3..], R });
                continue;
            };
            defer ansi_text.freeWrapped(a, wrapped);
            for (wrapped) |sub| {
                appendFmt(buf, a, "{s}{s}{s}{s}\n", .{ B, Pal.green, sub, R });
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "### ")) {
            const wrapped = ansi_text.wrapLine(a, line[4..], width) catch {
                appendFmt(buf, a, "{s}{s}{s}{s}\n", .{ B, Pal.yellow, line[4..], R });
                continue;
            };
            defer ansi_text.freeWrapped(a, wrapped);
            for (wrapped) |sub| {
                appendFmt(buf, a, "{s}{s}{s}{s}\n", .{ B, Pal.yellow, sub, R });
            }
            continue;
        }

        // Horizontal rule
        if (line.len >= 3 and std.mem.allEqual(u8, line, '-')) {
            appendFmt(buf, a, "{s}", .{D});
            var col: u16 = 0;
            while (col < width) : (col += 1) { buf.appendSlice(a, "─") catch {}; }
            appendFmt(buf, a, "{s}\n", .{R});
            continue;
        }

        // List items
        if (std.mem.startsWith(u8, line, "- ") or std.mem.startsWith(u8, line, "* ")) {
            const inner = line[2..];
            const inner_w = if (width > 4) width - 4 else 0;
            const wrapped = ansi_text.wrapLine(a, inner, inner_w) catch {
                appendFmt(buf, a, "  {s}•{s} ", .{ Pal.green, R });
                renderInlineAnsi(buf, a, inner);
                buf.appendSlice(a, "\n") catch {};
                continue;
            };
            defer ansi_text.freeWrapped(a, wrapped);
            for (wrapped, 0..) |sub, idx| {
                if (idx == 0) {
                    appendFmt(buf, a, "  {s}•{s} ", .{ Pal.green, R });
                } else {
                    buf.appendSlice(a, "      ") catch {};
                }
                renderInlineAnsi(buf, a, sub);
                buf.appendSlice(a, "\n") catch {};
            }
            continue;
        }
        if (line.len >= 3 and line[0] >= '1' and line[0] <= '9' and (line[1] == '.' or (line[1] >= '0' and line[1] <= '9' and line[2] == '.'))) {
            const dot = std.mem.indexOfScalar(u8, line, '.') orelse 0;
            const prefix = line[0 .. dot + 1];
            const inner = std.mem.trim(u8, line[dot + 1 ..], " ");
            const inner_w = if (width > 6) width - 6 else 0;
            const wrapped = ansi_text.wrapLine(a, inner, inner_w) catch {
                appendFmt(buf, a, "  {s}{s}{s} ", .{ Pal.green, prefix, R });
                renderInlineAnsi(buf, a, inner);
                buf.appendSlice(a, "\n") catch {};
                continue;
            };
            defer ansi_text.freeWrapped(a, wrapped);
            for (wrapped, 0..) |sub, idx| {
                if (idx == 0) {
                    appendFmt(buf, a, "  {s}{s}{s} ", .{ Pal.green, prefix, R });
                } else {
                    buf.appendSlice(a, "      ") catch {};
                }
                renderInlineAnsi(buf, a, sub);
                buf.appendSlice(a, "\n") catch {};
            }
            continue;
        }

        // Blockquote
        if (std.mem.startsWith(u8, line, "> ")) {
            const inner = line[2..];
            const inner_w = if (width > 4) width - 4 else 0;
            const wrapped = ansi_text.wrapLine(a, inner, inner_w) catch {
                appendFmt(buf, a, "  {s}|{s} {s}{s}\n", .{ D, R, inner, R });
                continue;
            };
            defer ansi_text.freeWrapped(a, wrapped);
            for (wrapped) |sub| {
                appendFmt(buf, a, "  {s}|{s} {s}{s}\n", .{ D, R, sub, R });
            }
            continue;
        }

        // Regular paragraph
        const wrapped = ansi_text.wrapLine(a, line, width) catch {
            renderInlineAnsi(buf, a, line);
            buf.appendSlice(a, "\n") catch {};
            continue;
        };
        defer ansi_text.freeWrapped(a, wrapped);
        for (wrapped) |sub| {
            renderInlineAnsi(buf, a, sub);
            buf.appendSlice(a, "\n") catch {};
        }
    }
    // Unclosed code block
    if (in_code_block) {
        renderCodeBlockWithLineNums(buf, a, &code_lines, code_count, code_lang, width);
    }
}

// ═══════════════════════════════════════════════════════════════════════
// Code block renderer with line numbers
// ═══════════════════════════════════════════════════════════════════════

fn renderCodeBlockWithLineNums(
    buf: *std.ArrayList(u8),
    a: std.mem.Allocator,
    code_lines: [][]const u8,
    count: usize,
    lang: []const u8,
    width: u16,
) void {
    if (count == 0) {
        buf.appendSlice(a, D) catch {};
        buf.appendSlice(a, "+---") catch {};
        buf.appendSlice(a, R) catch {};
        buf.appendSlice(a, "\n") catch {};
        return;
    }

    // Line number width: enough digits for max line number
    var digits: usize = 1;
    if (count >= 100) digits = 3 else if (count >= 10) digits = 2;
    const gutter_w = @as(u16, @intCast(digits + 5)); // "│ N │ "
    const content_w = if (width > gutter_w + 1) width - gutter_w - 1 else 10;

    // Header
    buf.appendSlice(a, D) catch {};
    buf.appendSlice(a, "┌─") catch {};
    buf.appendSlice(a, R) catch {};
    buf.appendSlice(a, B) catch {};
    buf.appendSlice(a, Pal.cyan) catch {};
    buf.appendSlice(a, lang) catch {};
    buf.appendSlice(a, R) catch {};
    if (lang.len > 0) {
        buf.appendSlice(a, " ") catch {};
        buf.appendSlice(a, D) catch {};
        buf.appendSlice(a, "|") catch {};
        buf.appendSlice(a, R) catch {};
    }
    // " X lines\n"
    var num_buf: [32]u8 = undefined;
    const num_str = std.fmt.bufPrint(&num_buf, " {d} line{s}\n", .{ count, if (count == 1) "" else "s" }) catch " lines\n";
    buf.appendSlice(a, num_str) catch {};

    // Code lines
    for (0..count) |i| {
        const raw_line = code_lines[i];
        const expanded = ansi_text.expandTabs(a, raw_line, 4) catch raw_line;
        defer if (expanded.ptr != raw_line.ptr) a.free(expanded);
        const highlighted = ansi_text.highlightCode(a, lang, expanded) catch expanded;
        defer if (highlighted.ptr != expanded.ptr) a.free(highlighted);
        const wrapped = ansi_text.wrapAnsiLine(a, highlighted, content_w) catch highlighted;
        defer if (wrapped.ptr != highlighted.ptr) a.free(wrapped);

        var wrap_iter = std.mem.splitScalar(u8, wrapped, '\n');
        var is_first = true;
        while (wrap_iter.next()) |segment| {
            // Gutter
            buf.appendSlice(a, D) catch {};
            buf.appendSlice(a, "│") catch {};
            buf.appendSlice(a, R) catch {};
            buf.appendSlice(a, " ") catch {};
            if (is_first) {
                buf.appendSlice(a, Pal.blue) catch {};
                var line_num_buf: [16]u8 = undefined;
                const ln_str = std.fmt.bufPrint(&line_num_buf, "{d}", .{i + 1}) catch "0";
                buf.appendSlice(a, ln_str) catch {};
                var pd: usize = ln_str.len;
                while (pd < digits) : (pd += 1) buf.appendSlice(a, " ") catch {};
                buf.appendSlice(a, " ") catch {};
                buf.appendSlice(a, "│") catch {};
                buf.appendSlice(a, " ") catch {};
                buf.appendSlice(a, R) catch {};
            } else {
                var pd: usize = 0;
                while (pd < digits) : (pd += 1) buf.appendSlice(a, " ") catch {};
                buf.appendSlice(a, "  │ ") catch {};
            }
            is_first = false;

            // Code content with background
            buf.appendSlice(a, CodeBg) catch {};
            buf.appendSlice(a, segment) catch {};
            buf.appendSlice(a, R) catch {};

            const seg_w = zz.layout.measure.width(segment);
            if (seg_w < content_w) {
                var p: usize = seg_w;
                while (p < content_w) : (p += 1) buf.appendSlice(a, " ") catch {};
            }

            buf.appendSlice(a, D) catch {};
            buf.appendSlice(a, "│") catch {};
            buf.appendSlice(a, R) catch {};
            buf.appendSlice(a, "\n") catch {};
        }
    }

    // Footer
    buf.appendSlice(a, D) catch {};
    buf.appendSlice(a, "└─") catch {};
    buf.appendSlice(a, R) catch {};
    buf.appendSlice(a, "\n") catch {};
}

fn renderInlineAnsi(buf: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) void {
    var i: usize = 0;
    while (i < text.len) {
        // Inline code `...`
        if (text[i] == '`') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '`')) |end| {
                appendFmt(buf, a, "{s}{s}{s}{s}{s}", .{ CodeInlineBg, Pal.fg, text[i + 1 .. end], R, R });
                i = end + 1;
                continue;
            }
        }
        // Bold **...**
        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, text, i + 2, "**")) |end| {
                buf.appendSlice(a, B) catch {};
                buf.appendSlice(a, text[i + 2 .. end]) catch {};
                buf.appendSlice(a, R) catch {};
                i = end + 2;
                continue;
            }
        }
        // Italic _..._ (single underscore)
        if (text[i] == '_' and i + 1 < text.len and text[i + 1] != '_') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, '_')) |end| {
                buf.appendSlice(a, U) catch {};
                buf.appendSlice(a, text[i + 1 .. end]) catch {};
                buf.appendSlice(a, R) catch {};
                i = end + 1;
                continue;
            }
        }
        // Strikethrough ~~...~~
        if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            if (std.mem.indexOfPos(u8, text, i + 2, "~~")) |end| {
                buf.appendSlice(a, "\x1b[9m") catch {};
                buf.appendSlice(a, text[i + 2 .. end]) catch {};
                buf.appendSlice(a, R) catch {};
                i = end + 2;
                continue;
            }
        }
        // Link [text](url) — render as underlined text
        if (text[i] == '[') {
            if (std.mem.indexOfScalarPos(u8, text, i + 1, ']')) |cb| {
                if (cb + 1 < text.len and text[cb + 1] == '(') {
                    if (std.mem.indexOfScalarPos(u8, text, cb + 2, ')')) |cp| {
                        buf.appendSlice(a, Pal.cyan) catch {};
                        buf.appendSlice(a, text[i + 1 .. cb]) catch {};
                        buf.appendSlice(a, R) catch {};
                        i = cp + 1;
                        continue;
                    }
                }
            }
        }
        // Plain text — emit until next special char
        var j = i;
        while (j < text.len) {
            if (text[j] == '`' or text[j] == '*' or text[j] == '_' or text[j] == '~' or text[j] == '[') break;
            j += 1;
        }
        if (j > i) {
            buf.appendSlice(a, text[i..j]) catch {};
        }
        i = @max(j, i + 1);
    }
}

fn appendHighlighted(buf: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8, query: []const u8) void {
    if (query.len == 0 or text.len == 0) {
        buf.appendSlice(a, text) catch {};
        return;
    }
    var pos: usize = 0;
    while (pos < text.len) {
        if (std.mem.indexOfPos(u8, text, pos, query)) |match| {
            // Text before match
            if (match > pos) buf.appendSlice(a, text[pos..match]) catch {};
            // Highlighted match
            buf.appendSlice(a, SearchHighlight) catch {};
            buf.appendSlice(a, text[match .. match + query.len]) catch {};
            buf.appendSlice(a, R) catch {};
            pos = match + query.len;
        } else {
            buf.appendSlice(a, text[pos..]) catch {};
            break;
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════
// Data Types
// ═══════════════════════════════════════════════════════════════════════

pub const Role = enum {
    user,
    assistant,
    system,
    tool,

    pub fn label(self: Role) []const u8 {
        return switch (self) {
            .user => "You ●",
            .assistant => "Zeep ◆",
            .system => "Sys ▲",
            .tool => "Tool ◇",
        };
    }
    pub fn color(self: Role) []const u8 {
        return switch (self) {
            .user => Pal.user_ink,
            .assistant => Pal.fg,
            .system => Pal.mauve,
            .tool => Pal.yellow,
        };
    }
};

pub const MsgStatus = enum { pending, streaming, complete, failed, truncated };

pub const ToolCallStatus = enum { running, success, failed };

pub const ToolCall = struct {
    name: []const u8,
    args: []const u8 = "",
    output: ?[]const u8 = null,
    status: ToolCallStatus = .running,
    owns: bool = false,
};

pub const ChatMsg = struct {
    role: Role,
    content: []const u8,
    thinking: ?[]const u8 = null,
    tool_calls: std.ArrayList(ToolCall) = .empty,
    status: MsgStatus = .complete,
    timestamp: i64 = 0,
    think_collapsed: bool = true,
    tool_collapsed: bool = false,
    owns: bool = false,
};

pub const SubAgentRole = enum { planner, researcher, coder, reviewer, tester, docs, tool_user };

pub const SubAgent = struct {
    id: []const u8,
    role: SubAgentRole,
    goal: []const u8,
    status: MsgStatus = .pending,
    summary: []const u8 = "",
};

/// Semantic color theme (single dark palette matching Rust Whale defaults)
pub const Theme = struct {
    bg: []const u8 = "\x1b[48;2;13;21;37m",
    surface: []const u8 = "\x1b[48;2;19;29;48m",
    elevated: []const u8 = "\x1b[48;2;26;40;64m",
    fg: []const u8 = "\x1b[38;2;246;242;232m",
    fg_soft: []const u8 = "\x1b[38;2;217;224;234m",
    fg_muted: []const u8 = "\x1b[38;2;169;180;199m",
    accent_gold: []const u8 = "\x1b[38;2;246;196;83m",
    accent_seafoam: []const u8 = "\x1b[38;2;79;209;197m",
    accent_coral: []const u8 = "\x1b[38;2;255;122;89m",
    error_color: []const u8 = "\x1b[38;2;255;92;122m",
    success: []const u8 = "\x1b[38;2;79;209;197m",
    warning: []const u8 = "\x1b[38;2;240;160;48m",
    info: []const u8 = "\x1b[38;2;106;174;242m",
    border: []const u8 = "\x1b[38;2;42;74;127m",
    reasoning: []const u8 = "\x1b[38;2;224;153;72m",
    tool_live: []const u8 = "\x1b[38;2;133;184;234m",
    tool_output: []const u8 = "\x1b[38;2;194;208;224m",
    diff_add: []const u8 = "\x1b[38;2;87;199;133m",
    diff_del: []const u8 = "\x1b[38;2;255;92;122m",
};

// ═══════════════════════════════════════════════════════════════════════
// Streaming state (thread-safe bridge between background thread and UI)
// ═══════════════════════════════════════════════════════════════════════

/// Largest n <= max (and n <= s.len) such that s[0..n] is a valid UTF-8
/// prefix. Backs up over any UTF-8 continuation bytes (10xxxxxx) at the
/// boundary so we never cut a multi-byte sequence in the middle. Used by
/// the rate-limited drain to avoid splitting a CJK character across two
/// display ticks.
fn utf8SafePrefixLen(s: []const u8, max: usize) usize {
    var n = @min(max, s.len);
    // Only back up when n points *inside* the slice. When n == s.len the
    // whole string is already a valid UTF-8 prefix and reading s[n]
    // would be out of bounds.
    while (n > 0 and n < s.len and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

test "utf8SafePrefixLen returns whole string when max exceeds length" {
    // Regression: previously the loop read s[n] even when n == s.len,
    // which is out of bounds and crashed the first time a small chunk
    // (shorter than the per-tick drain limit) was drained.
    const s = "你"; // 3 bytes in UTF-8
    try std.testing.expectEqual(@as(usize, 3), utf8SafePrefixLen(s, 30));
    try std.testing.expectEqual(@as(usize, 0), utf8SafePrefixLen("", 30));
}

fn drainQueue(queue: *std.ArrayList(u8), pos: *usize, alloc: std.mem.Allocator, max_bytes: usize) ?[]const u8 {
    if (pos.* > queue.items.len) pos.* = queue.items.len;
    const rest = queue.items[pos.*..];
    if (rest.len == 0) return null;
    const n = displayChunkLen(rest, max_bytes);
    if (n == 0) return null;
    const result = alloc.dupe(u8, rest[0..n]) catch return null;
    pos.* += n;
    if (pos.* >= 2048 or pos.* == queue.items.len) {
        const keep_len = queue.items.len - pos.*;
        std.mem.copyForwards(u8, queue.items[0..keep_len], queue.items[pos.*..]);
        queue.shrinkRetainingCapacity(keep_len);
        pos.* = 0;
    }
    return result;
}

/// Like `utf8SafePrefixLen`, but if the cut lands mid-word, extend it to the
/// next ASCII break within 24 bytes so the transcript doesn't reflow on
/// every tick.
fn displayChunkLen(s: []const u8, max_bytes: usize) usize {
    const n = utf8SafePrefixLen(s, max_bytes);
    if (n == 0 or n >= s.len) return n;
    const limit = @min(s.len, n + 24);
    var i: usize = n;
    while (i < limit) {
        const c = s[i];
        if (c < 0x80 and (c == ' ' or c == '\n' or c == '\t' or c == '.' or c == ',' or c == ';' or c == ':' or c == '!' or c == '?')) {
            return i + 1;
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
        if (i + len > limit) break;
        i += len;
    }
    return n;
}

test "displayChunkLen prefers the next word break" {
    try std.testing.expectEqual(@as(usize, 6), displayChunkLen("hello world", 4));
    try std.testing.expectEqual(@as(usize, 3), displayChunkLen("你好世界", 4));
}

test "utf8SafePrefixLen backs up over continuation bytes" {
    // "你好世界" = 你(3) 好(3) 世(3) 界(3) = 12 bytes
    const s = "你好世界";
    // max=4 falls inside 你 (bytes 3-5 are continuation of 好): back up to 3.
    try std.testing.expectEqual(@as(usize, 3), utf8SafePrefixLen(s, 4));
    // max=6 is a clean cut between 好 and 世 (byte 6 is 0xE4 lead of 世).
    try std.testing.expectEqual(@as(usize, 6), utf8SafePrefixLen(s, 6));
    // max=12 returns the whole string.
    try std.testing.expectEqual(@as(usize, 12), utf8SafePrefixLen(s, 12));
}

const StreamState = struct {
    content_queue: std.ArrayList(u8) = .empty,
    content_pos: usize = 0,
    reasoning_queue: std.ArrayList(u8) = .empty,
    reasoning_pos: usize = 0,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    has_tool_calls: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    tool_call_json: std.ArrayList(u8) = .empty,
    error_msg: ?[]const u8 = null,
    total_content_len: usize = 0,
    fallback_content: ?[]const u8 = null,
    alloc: std.mem.Allocator = undefined,
    /// Heap allocator used only while `locked` is held. The network thread
    /// must not touch the UI allocator; this one is private to the queue.
    gpa: ?*std.heap.DebugAllocator(.{}) = null,
    owner: std.mem.Allocator = std.heap.page_allocator,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn init(owner: std.mem.Allocator) StreamState {
        const gpa = owner.create(std.heap.DebugAllocator(.{})) catch {
            return .{ .alloc = std.heap.page_allocator, .gpa = null, .owner = owner };
        };
        gpa.* = .init;
        return .{ .alloc = gpa.allocator(), .gpa = gpa, .owner = owner };
    }

    fn lock(self: *StreamState) void {
        while (self.locked.cmpxchgStrong(false, true, .acquire, .monotonic) != null) {}
    }

    fn unlock(self: *StreamState) void {
        self.locked.store(false, .release);
    }

    fn pushContent(self: *StreamState, text: []const u8) void {
        self.lock();
        defer self.unlock();
        self.content_queue.appendSlice(self.alloc, text) catch {};
        self.total_content_len += text.len;
    }

    fn clearContent(self: *StreamState) void {
        self.lock();
        defer self.unlock();
        self.content_queue.clearRetainingCapacity();
        self.content_pos = 0;
        self.total_content_len = 0;
    }

    fn pushReasoning(self: *StreamState, text: []const u8) void {
        self.lock();
        defer self.unlock();
        self.reasoning_queue.appendSlice(self.alloc, text) catch {};
    }

    fn pushToolCallJson(self: *StreamState, json: []const u8) void {
        self.lock();
        defer self.unlock();
        self.tool_call_json.appendSlice(self.alloc, json) catch {};
        self.tool_call_json.append(self.alloc, '\n') catch {};
        self.has_tool_calls.store(true, .release);
    }

    fn drainToolCallJson(self: *StreamState, alloc: std.mem.Allocator) ?[]const u8 {
        self.lock();
        defer self.unlock();
        if (self.tool_call_json.items.len == 0) return null;
        const result = alloc.dupe(u8, self.tool_call_json.items) catch return null;
        self.tool_call_json.clearRetainingCapacity();
        return result;
    }

    fn setDone(self: *StreamState) void {
        self.done.store(true, .release);
    }

    fn setError(self: *StreamState, msg: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.error_msg) |old| self.alloc.free(old);
        self.error_msg = self.alloc.dupe(u8, msg) catch null;
        self.done.store(true, .release);
    }

    fn contentPending(self: *StreamState) usize {
        self.lock();
        defer self.unlock();
        return self.content_queue.items.len -| self.content_pos;
    }

    fn drainContent(self: *StreamState, alloc: std.mem.Allocator, max_bytes: usize) ?[]const u8 {
        self.lock();
        defer self.unlock();
        return drainQueue(&self.content_queue, &self.content_pos, alloc, max_bytes);
    }

    fn drainReasoning(self: *StreamState, alloc: std.mem.Allocator, max_bytes: usize) ?[]const u8 {
        self.lock();
        defer self.unlock();
        return drainQueue(&self.reasoning_queue, &self.reasoning_pos, alloc, max_bytes);
    }

    fn isDone(self: *StreamState) bool {
        return self.done.load(.acquire);
    }

    fn setFallbackContent(self: *StreamState, text: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.fallback_content) |old| self.alloc.free(old);
        self.fallback_content = self.alloc.dupe(u8, text) catch null;
    }

    fn deinit(self: *StreamState) void {
        self.content_queue.deinit(self.alloc);
        self.reasoning_queue.deinit(self.alloc);
        self.tool_call_json.deinit(self.alloc);
        if (self.error_msg) |m| self.alloc.free(m);
        if (self.fallback_content) |c| self.alloc.free(c);
        if (self.gpa) |gpa| {
            _ = gpa.deinit();
            self.owner.destroy(gpa);
        }
    }
};

// ═══════════════════════════════════════════════════════════════════════
// Application Model (ZigZag Elm Architecture)
// ═══════════════════════════════════════════════════════════════════════

pub const App = struct {
    pub const PendingAction = enum {
        none,
        await_api_key, // waiting for user to enter API key
    };
    pub const Msg = union(enum) {
        key: zz.KeyEvent,
        mouse: zz.MouseEvent,
        stream_content: []const u8,
        stream_reasoning: []const u8,
        stream_done,
        stream_error: []const u8,
        tool_start: struct { name: []const u8, args: []const u8 },
        tool_output: struct { name: []const u8, output: []const u8, success: bool },
        subagent_start: struct { id: []const u8, role: SubAgentRole, goal: []const u8 },
        subagent_update: struct { id: []const u8, summary: []const u8, status: MsgStatus },
        save_session,
        load_session: []const u8,
        tick: struct { timestamp: u64, delta: u64 },
    };

    const OutputData = union(enum) {
        table: SlashDispatcher.TableData,
        list: SlashDispatcher.ListData,

        fn deinit(self: *OutputData, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .table => |t| {
                    for (t.rows) |row| SlashDispatcher.freeRow(allocator, row);
                    allocator.free(t.rows);
                },
                .list => |l| {
                    for (l.items) |it| allocator.free(it);
                    allocator.free(l.items);
                },
            }
        }
    };

    const ConfirmAction = enum {
        clear,
        new,
        compact,
        tool,
    };

    const PendingTool = struct {
        name: []u8,
        args: []u8,
    };

    // --- Chat state
    messages: std.ArrayList(ChatMsg),
    alloc: std.mem.Allocator,
    scroll_offset: u16,
    /// Painted scroll position. `scroll_offset` is the target; each tick
    /// eases this toward it so wheel and page keys don't jump.
    scroll_visual: u16 = 0,
    auto_scroll: bool,
    streaming_idx: ?usize,

    // --- Input state
    text_input: zz.components.TextInput, // slash prompt + API-key prompt (single line)
    text_area: zz.components.TextArea,   // main chat input (multi-line)

    // --- UI overlays
    palette: zz.components.CommandPalette,
    /// ZigZag's CommandPalette no longer tracks visibility; the app does.
    palette_open: bool = false,
    show_thinking: bool,

    // --- Search state
    search_active: bool,
    search_query: std.ArrayList(u8),
    search_cursor: usize,

    // --- Overlays (Modal components)
    help_modal: zz.components.Modal,
    detail_modal: zz.components.Modal,
    detail_idx: usize,
    detail_title_buf: ?[]u8,
    detail_copy_btn_idx: usize,

    // --- Sub-agent panel
    show_subagents: bool,
    fleet_collapsed: bool = false,
    subagents: std.ArrayList(SubAgent),

    // --- Theme
    theme_manager: theme.ThemeManager,
    styles: theme.SemanticStyles,

    // --- Streaming
    stream_state: ?*StreamState,
    stream_thread: ?std.Thread,
    api_key: []const u8,
    io: std.Io,

    // --- Session state
    session_id: []const u8,
    session_dir: []const u8,
    messages_dirty: bool = false, // true after any user/assistant/tool change; cleared by saveSession
    auto_save_tick_counter: u32 = 0,
    should_quit: bool,

    // --- Lifetime-safe init command batch
    init_batch: [2]zz.Cmd(Msg) = undefined,

    // --- Metrics
    turn: u32,
    tokens_used: u64,
    ctx_max: u64,
    cache_hit_rate: f64,
    model: []const u8,
    provider: []const u8,
    provider_mgr: ProviderManager,
    i18n: I18nManager,
    sandbox: ?*Sandbox,
    subsystems_initialized: bool,
    ctx_mgr: ?*ContextManager,
    cache_loop: ?*dispatch_loop.CacheFirstLoop,
    reasonix: ?*reasonix_mod.Reasonix,

    // --- Dimensions
    width: u16,
    height: u16,
    cursor_visible: bool,
    anim_tick: u32 = 0,

    // --- Render cache
    // The chat text is split into a cached "history" (messages[0..streaming_idx))
    // and a freshly-rendered "tail" (the streaming message and anything after).
    // During streaming, onStreamContent mutates the tail so we only re-render
    // the small tail; the history stays cached and is not re-walked per chunk.
    // This is what keeps the typing effect smooth as the conversation grows.
    history_generation: u32 = 0,
    cached_history_text: ?[]const u8 = null,
    cached_history_width: u16 = 0,
    cached_history_generation: u32 = 0,

    // --- Notification toast
    toast: zz.components.Toast,

    // --- Pending interactive action ──
    pending_action: PendingAction = .none,
    pending_data: std.ArrayList(u8),

    // --- Slash command state
    slash_prompt_input: zz.components.TextInput = undefined,
    slash_awaiting_cmd: ?[]const u8 = null,
    slash_prompt_title: ?[]const u8 = null,
    slash_prompt_placeholder: ?[]const u8 = null,
    slash_output_active: bool = false,
    slash_output_title: []const u8 = "",
    slash_output_data: ?OutputData = null,

    // --- Model / provider pickers
    model_picker_active: bool = false,
    provider_picker_active: bool = false,
    model_picker: zz.components.List([]const u8) = undefined,
    provider_picker: zz.components.List([]const u8) = undefined,

    // --- Saved-sessions picker (`/sessions`)
    sessions_picker_active: bool = false,
    sessions_picker: zz.components.List([]const u8) = undefined,
    /// Owned copies of every `id` and `title` string stored in
    /// `sessions_picker.items`. The picker's `clear()` does not free
    /// them, so we track and free them ourselves on close / repopulate.
    sessions_picker_owned: std.ArrayListUnmanaged([]const u8) = .empty,

    // --- Confirm modal for destructive commands
    confirm_modal: zz.components.Modal = undefined,
    confirm_action: ?ConfirmAction = null,
    pending_tools: std.ArrayList(PendingTool) = .empty,
    tool_result_buf: std.ArrayList(u8) = .empty,
    tool_prompt_body: ?[]u8 = null,
    journal: ?journal_mod.Journal = null,
    side_git: ?side_git_mod.SideGit = null,
    instr_prompt: ?[]u8 = null,
    sys_prompt_with_instr: ?[]u8 = null,
    instr_tracker: ?project_instructions_mod.Tracker = null,
    rsi_engine: ?rsi_mod.Engine = null,
    rsi_full: ?[]u8 = null,
    scheduler: ?subagent_mod.SubAgentScheduler = null,
    compact_busy: std.atomic.Value(bool) = .init(false),
    compact_ready: std.atomic.Value(bool) = .init(false),
    compact_reply: ?[]u8 = null,
    sub_busy: std.atomic.Value(bool) = .init(false),
    sub_ready: std.atomic.Value(bool) = .init(false),
    sub_reply: ?[]u8 = null,
    sub_reply_id: ?[]u8 = null,
    sub_sched_id: u32 = 0,

    // --- Elm Interface

    pub fn init(self: *App, ctx: *zz.Context) zz.Cmd(Msg) {
        self.* = .{
            .messages = .empty,
            .alloc = undefined,
            .scroll_offset = 0,
            .scroll_visual = 0,
            .auto_scroll = true,
            .streaming_idx = null,
            .text_input = zz.components.TextInput.init(ctx.persistent_allocator),
            .text_area = blk: {
                var ta = zz.components.TextArea.init(ctx.persistent_allocator);
                ta.setSize(if (self.width > 6) self.width - 6 else 60, 3);
                ta.placeholder = "Type a message, or / for commands";
                ta.word_wrap = true;
                ta.text_style = ta.text_style.bold(true).fg(zz.Color.fromRgb(0, 42, 128));
                break :blk ta;
            },
            .palette = zz.components.CommandPalette.init(ctx.persistent_allocator) catch unreachable,
            .palette_open = false,
            .model_picker = zz.components.List([]const u8).init(ctx.persistent_allocator),
            .provider_picker = zz.components.List([]const u8).init(ctx.persistent_allocator),
            .sessions_picker = zz.components.List([]const u8).init(ctx.persistent_allocator),
            .confirm_modal = zz.components.Modal.confirm("Confirm", ""),
            .show_thinking = true,
            .search_active = false,
            .search_query = .empty,
            .search_cursor = 0,
            .help_modal = zz.components.Modal.info("Keybindings", ""),
            .detail_modal = zz.components.Modal.init(),
            .detail_idx = 0,
            .detail_title_buf = null,
            .detail_copy_btn_idx = 0,
            .show_subagents = false,
            .subagents = .empty,
            .stream_state = null,
            .stream_thread = null,
            .api_key = blk: {
                const key_ptr = std.c.getenv("DEEPSEEK_API_KEY");
                break :blk if (key_ptr) |k| std.mem.sliceTo(k, 0) else "";
            },
            .io = ctx.io,
            .session_id = ctx.persistent_allocator.dupe(u8, "default") catch "default",
            .session_dir = "",
            .should_quit = false,
            .turn = 0,
            .tokens_used = 0,
            .ctx_max = 64000,
            .cache_hit_rate = 0,
            .model = "deepseek-v4-flash",
            .provider = "deepseek",
            .provider_mgr = ProviderManager.init(ctx.allocator),
            .i18n = I18nManager.init(.en),
            .sandbox = null,
            .subsystems_initialized = false,
            .ctx_mgr = null,
            .cache_loop = null,
            .reasonix = null,
            .width = 80,
            .height = 24,
            .cursor_visible = true,
            .anim_tick = 0,
            .history_generation = 0,
            .cached_history_text = null,
            .cached_history_width = 0,
            .cached_history_generation = 0,
            .toast = zz.components.Toast.init(ctx.persistent_allocator),
            .theme_manager = theme.ThemeManager.init(ctx.persistent_allocator),
            .styles = undefined,
            .pending_action = .none,
            .pending_data = .empty,
            .slash_prompt_input = zz.components.TextInput.init(ctx.persistent_allocator),
            .slash_awaiting_cmd = null,
            .slash_prompt_title = null,
            .slash_prompt_placeholder = null,
            .slash_output_active = false,
            .slash_output_title = "",
            .slash_output_data = null,
            .model_picker_active = false,
            .provider_picker_active = false,
            .sessions_picker_active = false,
            .confirm_action = null,
        };
        // Try loading saved API key from disk
        self.loadSavedApiKey();
        if (std.c.getenv("LANG")) |raw| {
            self.i18n.setLocale(localeFromEnvlang(std.mem.sliceTo(raw, 0)));
        }
        self.text_area.placeholder = self.i18n.t().prompt_placeholder;
        self.init_batch = .{ .enter_alt_screen, zz.Cmd(Msg).everyMs(30) };
        return .{ .batch = &self.init_batch };
    }

    fn loadSavedApiKey(self: *App) void {
        // Only load if env var didn't provide one
        if (self.api_key.len > 0) return;
        const home_ptr = std.c.getenv("HOME") orelse return;
        const home = std.mem.sliceTo(home_ptr, 0);
        var path_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&path_buf, "{s}/.zeepseek/apikey", .{home}, 0) catch return;
        const fd = host_io.open(&path_buf, .{}, 0);
        if (fd < 0) return;
        defer _ = host_io.close(fd);
        var file_buf: [512]u8 = undefined;
        const n = host_io.read(fd, &file_buf, file_buf.len);
        if (n <= 0) return;
        const trimmed = std.mem.trim(u8, file_buf[0..@intCast(n)], &.{ ' ', '\n', '\r' });
        if (trimmed.len > 0) {
            // Store in page allocator since persistent_allocator isn't available yet
            const duped = std.heap.page_allocator.dupe(u8, trimmed) catch return;
            self.api_key = duped;
        }
    }

    pub fn deinit(self: *App) void {
        // Detach the streaming thread instead of joining. The thread may be
        // blocked on a network read; joining it would hang the whole process
        // shutdown. The thread's resources are reclaimed when the process
        // exits. The stream state is intentionally leaked for the same reason.
        self.stream_thread = null;
        self.stream_state = null;

        // Free messages and their content
        self.clearMessages();
        self.messages.deinit(self.alloc);

        // Free input buffers
        self.text_input.deinit();
        self.text_area.deinit();
        self.palette.deinit();
        self.toast.deinit();
        self.theme_manager.deinit();
        self.search_query.deinit(self.alloc);
        self.pending_data.deinit(self.alloc);
        self.slash_prompt_input.deinit();
        if (self.cached_history_text) |c| self.alloc.free(c);
        self.model_picker.deinit();
        self.provider_picker.deinit();
        self.closeSessionsPicker();
        self.confirm_modal = undefined;
        if (self.slash_awaiting_cmd) |s| self.alloc.free(s);
        if (self.slash_prompt_title) |s| self.alloc.free(s);
        if (self.slash_prompt_placeholder) |s| self.alloc.free(s);
        if (self.slash_output_data) |*d| {
            d.deinit(self.alloc);
            self.slash_output_data = null;
        }
        if (self.detail_title_buf) |t| self.alloc.free(t);
        if (self.instr_prompt) |s| self.alloc.free(s);
        self.instr_prompt = null;
        if (self.sys_prompt_with_instr) |s| self.alloc.free(s);
        self.sys_prompt_with_instr = null;
        if (self.instr_tracker) |*t| t.deinit();
        self.instr_tracker = null;

        // Free subsystems
        if (self.subsystems_initialized) {
            self.provider_mgr.deinit();
            if (self.ctx_mgr) |cm| {
                cm.deinit();
                self.alloc.destroy(cm);
            }
            if (self.cache_loop) |cl| {
                cl.deinit();
                self.alloc.destroy(cl);
            }
            if (self.reasonix) |r| {
                r.deinit();
                self.alloc.destroy(r);
            }
        }

        // Free API key if page-allocated
        if (self.api_key.len > 0) {
            std.heap.page_allocator.free(self.api_key);
        }
        // Free the always-allocated session id.
        self.alloc.free(self.session_id);
    }

    fn textInputAppend(self: *App, bytes: []const u8) void {
        const current = self.text_input.getValue();
        const new_text = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ current, bytes }) catch return;
        defer self.alloc.free(new_text);
        self.text_input.setValue(new_text) catch {};
        self.text_input.cursor = self.text_input.getValue().len;
    }

    // ── Main (multi-line) chat input helpers ────────────────────────────

    /// True when the multi-line text area is in its pristine "one empty
    /// line" state. Used to decide whether bare `/` should open the
    /// command palette and whether Up/Down/PageUp/PageDown should scroll
    /// the chat history.
    fn mainInputIsEmpty(self: *const App) bool {
        const lines = self.text_area.lines.items;
        if (lines.len != 1) return false;
        return lines[0].items.len == 0;
    }

    /// Build the full user-facing message by joining all text-area lines
    /// with `\n`. Allocated from `a`; caller frees.
    fn mainInputText(self: *const App, a: std.mem.Allocator) []u8 {
        const lines = self.text_area.lines.items;
        if (lines.len == 0) return a.dupe(u8, "") catch "";
        if (lines.len == 1) return a.dupe(u8, lines[0].items) catch lines[0].items;
        var total: usize = 0;
        for (lines) |l| total += l.items.len + 1; // +1 for trailing \n
        const out = a.alloc(u8, total) catch return lines[0].items;
        var pos: usize = 0;
        for (lines, 0..) |l, i| {
            @memcpy(out[pos..][0..l.items.len], l.items);
            pos += l.items.len;
            if (i + 1 < lines.len) {
                out[pos] = '\n';
                pos += 1;
            }
        }
        return out;
    }

    /// Reset the multi-line text area to a single empty line.
    fn mainInputClear(self: *App) void {
        for (self.text_area.lines.items) |*l| l.deinit();
        self.text_area.lines.clearRetainingCapacity();
        // TextArea always keeps at least one line; recreate it.
        self.text_area.lines.append(std.array_list.Managed(u8).init(self.alloc)) catch {};
        self.text_area.cursor_row = 0;
        self.text_area.cursor_col = 0;
        self.text_area.viewport_row = 0;
        self.text_area.viewport_col = 0;
    }

    fn openPalette(self: *App) void {
        self.palette.clear() catch {};
        self.palette_open = true;
    }

    fn closePalette(self: *App) void {
        self.palette.clear() catch {};
        self.palette_open = false;
    }

    pub fn update(self: *App, msg: Msg, ctx: *zz.Context) zz.Cmd(Msg) {
        // Use persistent allocator for model state (survives frame resets)
        self.alloc = ctx.persistent_allocator;
        self.io = ctx.io;
        // Lazy-init subsystems that need a real allocator
        if (!self.subsystems_initialized) {
            self.subsystems_initialized = true;
            self.text_input.setPrompt("> ");
            self.text_input.setPlaceholder(self.i18n.t().prompt_placeholder);
            self.text_input.setWidth(self.width - 6);
            // Auto-restore the previous session before any UI is drawn,
            // so the user comes back to the conversation they were in.
            self.tryAutoRestore();
            self.provider_mgr = ProviderManager.init(ctx.persistent_allocator);
            // Register default deepseek provider
            self.provider_mgr.addProvider(.{
                .provider_id = "deepseek",
                .api_key = self.api_key,
                .default_model = "deepseek-v4-flash",
            }) catch {};
            // Sandbox: skip on macOS due to Seatbelt policy issues
            // self.sandbox stays null; tools work without sandbox
            // Initialize dispatch layer
            const cm = ctx.persistent_allocator.create(ContextManager) catch null;
            if (cm) |c| {
                c.* = ContextManager.init(ctx.persistent_allocator);
                self.ctx_mgr = c;
            }
            const cl = ctx.persistent_allocator.create(dispatch_loop.CacheFirstLoop) catch null;
            if (cl) |c| {
                const prefix = ImmutablePrefix.init(ctx.persistent_allocator, "You are Zeep, a helpful coding assistant.", "", "");
                c.* = dispatch_loop.CacheFirstLoop.init(ctx.persistent_allocator, .{
                    .prefix = prefix,
                    .context = self.ctx_mgr.?,
                    .reasonix = undefined,
                    .model = .deepseek_chat,
                    .io = self.io,
                    .api_key = self.api_key,
                    .stream = true,
                    .reasoning_effort = "",
                });
                self.cache_loop = c;
                const r = ctx.persistent_allocator.create(reasonix_mod.Reasonix) catch null;
                if (r) |rp| {
                    rp.* = reasonix_mod.Reasonix.init(ctx.persistent_allocator, .{});
                    self.reasonix = rp;
                    self.cache_loop.?.reasonix = rp;
                }
            }
            for (SlashDispatcher.Dispatcher.commands()) |cmd| {
                self.palette.addCommand(.{
                    .id = cmd.id,
                    .label = cmd.label,
                    .description = cmd.desc,
                }) catch {};
            }
            self.toast.position = .top_right;
            self.toast.max_visible = 3;
            self.styles = theme.SemanticStyles.fromPalette(self.theme_manager.getPalette());
            self.help_modal.backdrop = .{};
            self.detail_modal.backdrop = .{};
        }
        if (self.should_quit) return .quit;
        switch (msg) {
            .key => |k| return self.onKey(k),
            .mouse => |m| return self.onMouse(m),
            .stream_content => |text| self.onStreamContent(text),
            .stream_reasoning => |text| self.onStreamReasoning(text),
            .stream_done => self.onStreamDone(),
            .stream_error => |e| self.onStreamError(e),
            .tool_start => |t| self.onToolStart(t.name, t.args),
            .tool_output => |t| self.onToolOutput(t.name, t.output, t.success),
            .subagent_start => |s| self.onSubAgentStart(s.id, s.role, s.goal),
            .subagent_update => |s| self.onSubAgentUpdate(s.id, s.summary, s.status),
            .save_session => self.saveSession(),
            .load_session => |path| self.loadSession(path),
            .tick => |t| {
                self.anim_tick +%= 1;
                self.cursor_visible = (t.timestamp / 500_000_000) % 2 == 0; // blink every 500ms
                self.easeScroll();
                self.pollStream();
                self.pollBackgroundJobs();
                // Update context/cache metrics
                if (self.cache_loop) |cl| {
                    self.tokens_used = cl.context.totalTokens();
                    self.ctx_max = cl.contextWindow();
                }
                if (self.reasonix) |r| {
                    self.cache_hit_rate = r.hitRate();
                }
                // Periodic safety-net auto-save: every ~90s if anything
                // is dirty. onStreamDone is the primary checkpoint; this
                // catches runaway streams and tool-call sequences.
                self.auto_save_tick_counter +%= 1;
                if (self.messages_dirty and self.auto_save_tick_counter % 3000 == 0) {
                    self.saveSession();
                    self.saveLastSessionPointer();
                }
                // Toast auto-dismiss is handled by zz.components.Toast based on timestamps
            },
        }
        return .none;
    }

    // ═════════════════════════════════════════════════════════════════
    // Mouse Handling
    // ═════════════════════════════════════════════════════════════════

    fn onMouse(self: *App, ev: zz.MouseEvent) zz.Cmd(Msg) {
        const step: u16 = if (ev.modifiers.shift) 8 else 2;
        switch (ev.button) {
            .wheel_up => self.nudgeScroll(step),
            .wheel_down => self.nudgeScroll(-@as(i32, step)),
            else => {},
        }
        return .none;
    }

    /// Positive moves toward older lines. Reaching the live bottom turns
    /// auto-scroll back on and snaps the painted position.
    fn nudgeScroll(self: *App, delta: i32) void {
        if (delta > 0) {
            self.scroll_offset +|= @intCast(delta);
            self.auto_scroll = false;
            return;
        }
        const step: u16 = @intCast(-delta);
        if (self.scroll_offset > step) {
            self.scroll_offset -= step;
            self.auto_scroll = false;
        } else {
            self.scroll_offset = 0;
            self.scroll_visual = 0;
            self.auto_scroll = true;
        }
    }

    fn easeScroll(self: *App) void {
        if (self.auto_scroll) {
            self.scroll_offset = 0;
            self.scroll_visual = 0;
            return;
        }
        if (self.scroll_visual == self.scroll_offset) return;
        const dist: u16 = if (self.scroll_visual > self.scroll_offset)
            self.scroll_visual - self.scroll_offset
        else
            self.scroll_offset - self.scroll_visual;
        const step: u16 = @max(1, dist / 3);
        if (self.scroll_visual > self.scroll_offset) {
            self.scroll_visual -|= step;
        } else {
            self.scroll_visual +|= step;
        }
    }

    // ═════════════════════════════════════════════════════════════════
    // Key Handling (all UI logic lives here)
    // ═════════════════════════════════════════════════════════════════

    fn onKey(self: *App, key: zz.KeyEvent) zz.Cmd(Msg) {
        const k = key.key;
        const m = key.modifiers;

        // --- Confirm modal
        if (self.confirm_modal.isVisible()) {
            self.confirm_modal.handleKey(key);
            if (self.confirm_modal.getResult()) |res| {
                self.confirm_modal.hide();
                switch (res) {
                    .button_pressed => |idx| {
                        if (idx == 0) {
                            if (self.confirm_action) |action| {
                                switch (action) {
                                    .clear => self.rotateSession(),
                                    .new => self.rotateSession(),
                                    .compact => self.compactContext(),
                                    .tool => self.approvePendingTool(),
                                }
                            }
                        } else if (self.confirm_action == .tool) {
                            self.denyPendingTools();
                        }
                        self.confirm_action = null;
                    },
                    .dismissed => {
                        if (self.confirm_action == .tool) self.denyPendingTools();
                        self.confirm_action = null;
                    },
                }
            }
            return .none;
        }

        // --- Model picker
        if (self.model_picker_active) {
            if (k == .escape) {
                self.model_picker_active = false;
                return .none;
            }
            if (k == .enter) {
                if (self.model_picker.selectedValue()) |model_id| {
                    self.model_picker_active = false;
                    self.executeSlashCommand("model", model_id);
                }
                return .none;
            }
            self.model_picker.handleKey(key);
            return .none;
        }

        // --- Provider picker
        if (self.provider_picker_active) {
            if (k == .escape) {
                self.provider_picker_active = false;
                return .none;
            }
            if (k == .enter) {
                if (self.provider_picker.selectedValue()) |provider_id| {
                    self.provider_picker_active = false;
                    self.executeSlashCommand("provider", provider_id);
                }
                return .none;
            }
            self.provider_picker.handleKey(key);
            return .none;
        }

        // --- Saved-sessions picker (`/sessions`)
        if (self.sessions_picker_active) {
            if (k == .escape) {
                self.closeSessionsPicker();
                return .none;
            }
            if (k == .enter) {
                if (self.sessions_picker.selectedValue()) |id| {
                    self.closeSessionsPicker();
                    self.loadSessionById(id);
                }
                return .none;
            }
            self.sessions_picker.handleKey(key);
            return .none;
        }

        // --- Slash output modal
        if (self.slash_output_active) {
            if (k == .escape or k == .enter or (k == .char and k.char == 'q')) {
                self.closeSlashOutput();
            }
            return .none;
        }

        // --- Slash prompt overlay
        if (self.slash_awaiting_cmd != null) {
            if (k == .escape) {
                self.closeSlashPrompt();
                return .none;
            }
            if (k == .enter) {
                const cmd_id = self.alloc.dupe(u8, self.slash_awaiting_cmd orelse "") catch return .none;
                defer self.alloc.free(cmd_id);
                const value = self.alloc.dupe(u8, self.slash_prompt_input.getValue()) catch return .none;
                defer self.alloc.free(value);
                self.closeSlashPrompt();
                self.executeSlashCommand(cmd_id, value);
                return .none;
            }
            _ = self.slash_prompt_input.handleKey(key);
            return .none;
        }

        // --- Palette overlay
        if (self.palette_open) {
            const result = self.palette.handleKey(key) catch .ignored;
            switch (result) {
                .accepted => if (self.palette.selected()) |cmd| {
                    self.closePalette();
                    self.executeSlashCommand(cmd.id, "");
                },
                .cancelled => self.closePalette(),
                .consumed, .ignored => {},
            }
            return .none;
        }

        // --- Help overlay (Modal)
        if (self.help_modal.isVisible()) {
            _ = self.help_modal.handleKey(key);
            return .none;
        }

        // --- Detail overlay (Modal)
        if (self.detail_modal.isVisible()) {
            // Left/Right navigate between messages while the modal stays open.
            if (k == .left) {
                if (self.detail_idx > 0) {
                    self.detail_idx -= 1;
                    self.updateDetailModal();
                }
                return .none;
            }
            if (k == .right) {
                if (self.detail_idx + 1 < self.messages.items.len) {
                    self.detail_idx += 1;
                    self.updateDetailModal();
                }
                return .none;
            }
            const was_visible = self.detail_modal.isVisible();
            _ = self.detail_modal.handleKey(key);
            // If the modal was just dismissed by this key, react to its result.
            if (was_visible and !self.detail_modal.isVisible()) {
                if (self.detail_modal.result) |res| {
                    switch (res) {
                        .button_pressed => |idx| {
                            if (idx == self.detail_copy_btn_idx) self.copyDetailContentToClipboard();
                        },
                        .dismissed => {},
                    }
                    self.detail_modal.result = null;
                }
            }
            return .none;
        }

        // --- Search overlay
        if (self.search_active) {
            if (k == .escape) { self.search_active = false; self.search_query.clearRetainingCapacity(); return .none; }
            if (k == .enter) {
                // Jump to first matching message
                if (self.search_query.items.len > 0) {
                    self.jumpToMatch();
                }
                self.search_active = false;
                return .none;
            }
            if (k == .backspace) { if (self.search_query.items.len > 0) _ = self.search_query.pop(); return .none; }
            if (k == .char) { self.search_query.append(self.alloc, @intCast(k.char)) catch {}; return .none; }
            return .none;
        }

        // --- Global Ctrl shortcuts
        if (m.ctrl and k == .char) {
            switch (k.char) {
                'c' => { self.should_quit = true; return .none; },
                'f' => { self.search_active = true; self.search_query.clearRetainingCapacity(); },
                's' => { self.show_subagents = !self.show_subagents; },
                'b' => { self.fleet_collapsed = !self.fleet_collapsed; },
                'o' => { if (self.messages.items.len > 0) { self.detail_idx = self.messages.items.len - 1; self.updateDetailModal(); self.detail_modal.show(); } },
                'p' => self.openPalette(),
                'n' => self.show_thinking = !self.show_thinking,
                't' => self.cycleTheme(),
                else => {},
            }
            return .none;
        }

        // --- Global Alt shortcuts
        if (m.alt and k == .char) {
            switch (k.char) {
                't' => self.show_thinking = !self.show_thinking,
                'm' => self.toggleToolCollapse(),
                else => {},
            }
            return .none;
        }

        // --- / at start of input opens palette; otherwise type as normal
        if (k == .char and k.char == '/' and self.mainInputIsEmpty()) {
            self.openPalette();
            return .none;
        }

        // --- F1 / ? for help (when input empty)
        if (k == .f1 or (k == .char and k.char == '?' and self.mainInputIsEmpty())) {
            self.updateHelpModal();
            self.help_modal.show();
            return .none;
        }

        // Page keys always move the transcript, even while a draft is open.
        // Arrows scroll only when the composer is empty, and they move
        // toward older lines on Up.
        if (k == .page_up or (m.ctrl and k == .up)) {
            self.nudgeScroll(if (k == .page_up) 6 else 1);
            return .none;
        }
        if (k == .page_down or (m.ctrl and k == .down)) {
            self.nudgeScroll(if (k == .page_down) -6 else -1);
            return .none;
        }
        if (k == .home and (self.mainInputIsEmpty() or m.ctrl)) {
            self.scroll_offset = std.math.maxInt(u16);
            self.auto_scroll = false;
            return .none;
        }
        if (k == .end and (self.mainInputIsEmpty() or m.ctrl)) {
            self.scroll_offset = 0;
            self.scroll_visual = 0;
            self.auto_scroll = true;
            return .none;
        }
        if (self.mainInputIsEmpty()) {
            if (k == .up) {
                self.nudgeScroll(1);
                return .none;
            }
            if (k == .down) {
                self.nudgeScroll(-1);
                return .none;
            }
        }

        // --- Enter: plain Enter submits, Shift/Ctrl/Alt+Enter inserts newline
        if (k == .enter) {
            if (key.modifiers.shift or key.modifiers.ctrl or key.modifiers.alt) {
                self.text_area.handleKey(key);
            } else {
                self.submit();
            }
            return .none;
        }

        // --- Input editing via ZigZag TextArea (multi-line)
        self.text_area.handleKey(key);
        return .none;
    }

    // ═════════════════════════════════════════════════════════════════
    // Submit / Streaming
    // ═════════════════════════════════════════════════════════════════

    fn submit(self: *App) void {
        // The apikey prompt is still driven by the single-line TextInput;
        // everything else (regular chat, slash commands) reads from the
        // multi-line TextArea so newlines round-trip correctly.
        const is_apikey_prompt = self.pending_action == .await_api_key;
        const text_slice: []const u8 = if (is_apikey_prompt)
            self.text_input.getValue()
        else
            self.mainInputText(self.alloc);
        defer if (!is_apikey_prompt and text_slice.len > 0) self.alloc.free(text_slice);
        if (text_slice.len == 0) return;

        // Handle pending interactive actions
        if (is_apikey_prompt) {
            const key = self.alloc.dupe(u8, text_slice) catch return;
            self.setApiKey(key);
            self.pending_action = .none;
            self.pending_data.clearRetainingCapacity();
            self.text_input.setValue("") catch {};
            self.text_input.cursor = 0;
            return;
        }

        // Check for slash commands
        if (text_slice.len > 1 and text_slice[0] == '/') {
            const rest = text_slice[1..];
            var it = std.mem.splitScalar(u8, rest, ' ');
            const cmd_id = it.first();
            const args = std.mem.trim(u8, rest[cmd_id.len..], " ");
            self.executeSlashCommand(cmd_id, args);
            self.mainInputClear();
            return;
        }

        const text = self.alloc.dupe(u8, text_slice) catch return;
        self.messages.append(self.alloc, .{
            .role = .user,
            .content = text,
            .timestamp = 0,
            .owns = true,
        }) catch {};
        self.messages_dirty = true;
        self.invalidateRenderCache();
        // Persist the user message before the network round-trip so a
        // mid-flight crash still leaves the prompt on disk.
        self.saveSession();
        self.saveLastSessionPointer();

        self.mainInputClear();
        self.auto_scroll = true;
        self.scroll_offset = 0;
        self.scroll_visual = 0;
        self.turn += 1;

        // Start streaming if API key is available
        if (self.api_key.len > 0) {
            self.startStreaming(text);
        } else {
            // No API key — placeholder
            self.messages.append(self.alloc, .{
                .role = .assistant,
                .content = self.i18n.t().msg_no_api_key,
                .status = .complete,
            }) catch {};
        }
    }

    /// Build the context slice for a streaming request from the managed
    /// CacheFirstLoop context. Keeps the most recent messages that fit within
    /// 75 % of the model's context window, dropping older messages to avoid
    /// input-token truncation.
    fn buildStreamingContext(
        self: *App,
        a: std.mem.Allocator,
        cl: *dispatch_loop.CacheFirstLoop,
    ) ?[]const stream_client_mod.CtxItem {
        _ = self;
        const ctx_max = cl.contextWindow();
        // Reserve headroom for the model's output tokens plus a safety margin.
        // Our tokenizer underestimates real token counts, so keep extra margin.
        const output_reserve: u32 = 8192 + 2048;
        const budget = if (ctx_max > output_reserve) ctx_max - output_reserve else ctx_max / 2;
        const messages = cl.context.getMessages();

        var used: usize = 0;
        var start_idx: usize = messages.len;
        while (start_idx > 0) {
            const idx = start_idx - 1;
            const msg = messages[idx];
            const msg_tokens = tokenizer_mod.Tokenizer.count(msg.content);
            if (used + msg_tokens > budget and start_idx < messages.len) break;
            used += msg_tokens;
            start_idx = idx;
        }

        var items: std.ArrayList(stream_client_mod.CtxItem) = .empty;
        errdefer items.deinit(a);
        for (messages[start_idx..]) |msg| {
            items.append(a, .{ .role = msg.role, .content = msg.content }) catch return null;
        }
        return items.toOwnedSlice(a) catch null;
    }

    fn invalidateRenderCache(self: *App) void {
        // Bumping the history generation invalidates the cached "history"
        // portion of the chat (messages[0..streaming_idx)). Streaming-content
        // events MUST NOT call this — the streaming message lives in the
        // always-fresh tail and does not affect the cached history.
        self.history_generation +%= 1;
    }

    fn startStreaming(self: *App, user_input: []const u8) void {
        // Abandon any previous in-flight stream rather than joining it. The
        // streaming thread can stay blocked on a network read for the entire
        // session if the upstream is slow or stalled, and join() would hang
        // the main thread forever (making the TUI appear frozen). The old
        // thread keeps running with the leaked state; the new stream gets a
        // fresh state and is independent. The orphan thread is killed when
        // the process exits.
        if (self.stream_state) |ss| {
            // Mark the abandoned state as "done" so any future poll (there
            // isn't one, but defensive) won't try to drain it.
            ss.done.store(true, .release);
            self.stream_state = null;
        }
        self.stream_thread = null;

        // Create new stream state
        const ss = self.alloc.create(StreamState) catch return;
        ss.* = StreamState.init(self.alloc);
        self.stream_state = ss;

        // Add placeholder assistant message
        const idx = self.messages.items.len;
        self.messages.append(self.alloc, .{
            .role = .assistant,
            .content = "",
            .status = .streaming,
        }) catch return;
        self.streaming_idx = idx;

        // Keep the dispatch context in sync. Skip the synthetic placeholder
        // used for tool-result follow-ups; the actual tool message is added
        // separately.
        if (self.cache_loop) |cl| {
            cl.api_key = self.api_key;
            cl.endpoint = self.provider_mgr.resolveEndpoint(self.provider);
            cl.model_name = self.provider_mgr.resolveModel(self.provider);

            if (!std.mem.eql(u8, user_input, "(tool results)")) {
                const owned = cl.context.arena.allocator().dupe(u8, user_input) catch return;
                cl.context.addMessage(.{
                    .role = "user",
                    .content = owned,
                }) catch {};
            }
        }

        // Build context for the streaming request. Prefer the managed/folded
        // context maintained by cache_loop; fall back to recent UI messages.
        const page = std.heap.page_allocator;
        const ctx_slice: []const stream_client_mod.CtxItem = blk: {
            if (self.cache_loop) |cl| {
                if (self.buildStreamingContext(page, cl)) |items| {
                    break :blk items;
                }
            }
            var items: std.ArrayList(stream_client_mod.CtxItem) = .empty;
            const msg_count = self.messages.items.len - 1; // exclude the empty assistant msg
            const start: usize = if (msg_count > 20) msg_count - 20 else 0;
            for (self.messages.items[start..msg_count]) |m| {
                const role_str: []const u8 = switch (m.role) {
                    .user => "user", .assistant => "assistant", .system => "system", .tool => "tool",
                };
                items.append(page, .{ .role = role_str, .content = m.content }) catch {};
            }
            break :blk items.toOwnedSlice(page) catch &.{};
        };
        // When using the managed context, the latest user message is already
        // included, so pass an empty prompt to avoid duplication.
        const prompt_to_send: []const u8 = if (self.cache_loop != null) "" else user_input;

        const mgr_key = self.provider_mgr.resolveApiKey(self.provider) orelse "";
        const api_key = if (mgr_key.len > 0) mgr_key else self.api_key;
        const model = self.provider_mgr.resolveModel(self.provider);
        const endpoint = self.provider_mgr.resolveEndpoint(self.provider);
        const cache_decision = self.cacheDecision();
        const system_prompt = self.streamingSystemPrompt();
        const reasoning_effort: ?[]const u8 = if (self.cache_loop) |cl|
            (if (cl.reasoning_effort.len > 0) cl.reasoning_effort else null)
        else
            null;

        const thread = std.Thread.spawn(.{}, struct {
            fn run(api_k: []const u8, prompt: []const u8, ctx: []const stream_client_mod.CtxItem, mdl: []const u8, ep: []const u8, cache_d: CacheDecision, sys: []const u8, reason: ?[]const u8, sio: std.Io, state: *StreamState) void {
                defer if (ctx.len != 0) std.heap.page_allocator.free(ctx);
                var net_gpa: std.heap.DebugAllocator(.{}) = .init;
                defer _ = net_gpa.deinit();
                const net = net_gpa.allocator();
                const debug_stream = std.c.getenv("ZEEPSEEK_DEBUG_STREAM") != null;
                var client = stream_client_mod.DeepSeekStreamClient.init(net, sio, null, null);
                client.endpoint = ep;
                defer client.deinit();

                var stream = client.streamMessage(api_k, prompt, ctx, mdl, cache_d, sys, reason) catch |err| {
                    if (err == error.HttpError and client.last_http_status != 0) {
                        const detail = std.fmt.allocPrint(net, "HTTP {d}: {s}", .{
                            client.last_http_status,
                            client.last_http_body orelse "",
                        }) catch {
                            if (debug_stream) std.debug.print("[zeepseek stream] HTTP error (status {d})\n", .{client.last_http_status});
                            state.setError(@errorName(err));
                            return;
                        };
                        if (debug_stream) std.debug.print("[zeepseek stream] {s}\n", .{detail});
                        state.setError(detail);
                        net.free(detail);
                    } else {
                        if (debug_stream) std.debug.print("[zeepseek stream] error: {s}\n", .{@errorName(err)});
                        state.setError(@errorName(err));
                    }
                    return;
                };
                defer stream.deinit();

                while (true) {
                    const chunk = stream.nextChunk() catch |err| {
                        if (debug_stream) std.debug.print("[zeepseek stream] chunk error: {s}\n", .{@errorName(err)});
                        state.setError(@errorName(err));
                        return;
                    };
                    if (chunk == null) break;
                    switch (chunk.?) {
                        .content => |c| {
                            if (debug_stream) std.debug.print("[zeepseek stream] content chunk len={d}\n", .{c.len});
                            state.pushContent(c);
                            // The chunk slice is allocated by StreamIterator and
                            // transferred to us; pushContent copies it into the
                            // queue, so we own the original and must free it.
                            net.free(c);
                        },
                        .reasoning => |r| {
                            if (debug_stream) std.debug.print("[zeepseek stream] reasoning chunk len={d}\n", .{r.len});
                            state.pushReasoning(r);
                            net.free(r);
                        },
                    }
                }
                if (debug_stream) std.debug.print("[zeepseek stream] done (content_queue={d} reasoning_queue={d} tool_calls={})\n", .{
                    state.content_queue.items.len,
                    state.reasoning_queue.items.len,
                    stream.has_tool_calls,
                });
                if (stream.has_tool_calls and stream.tool_call_json.items.len > 0) {
                    state.pushToolCallJson(stream.tool_call_json.items);
                }

                // Fallback for the DeepSeek streaming endpoint, which sometimes
                // truncates long responses after a few dozen tokens. If we got
                // very little content, or the API explicitly reported a length
                // stop, retry synchronously.
                //
                // The "< 120" guard covers the case where the stream stalls
                // early or returns very little (the original DeepSeek Chat
                // "20 chars" bug we saw before maxTokensForModel existed);
                // the truncation guard covers finish_reason == "length".
                // The fallback content is NOT spliced in all at once — it
                // is pushed through the rate-limited queue in pollStream so
                // the typing effect is preserved.
                const was_truncated = std.mem.eql(u8, stream.finish_reason, "length");
                if ((state.total_content_len < 120 or was_truncated) and !stream.has_tool_calls) {
                    if (debug_stream) std.debug.print("[zeepseek stream] streaming response truncated (finish_reason={s}, {d} bytes), trying sync fallback\n", .{ stream.finish_reason, state.total_content_len });
                    const fallback = client.sendMessageSync(api_k, prompt, ctx, mdl, cache_d, sys, reason) catch |err| blk: {
                        if (debug_stream) std.debug.print("[zeepseek stream] sync fallback failed: {s}\n", .{@errorName(err)});
                        break :blk null;
                    };
                    if (fallback) |full| {
                        defer net.free(full);
                        if (debug_stream) std.debug.print("[zeepseek stream] sync fallback returned {d} bytes\n", .{full.len});
                        if (full.len > state.total_content_len) {
                            state.setFallbackContent(full);
                        }
                    }
                }

                state.setDone();
            }
        }.run, .{ api_key, prompt_to_send, ctx_slice, model, endpoint, cache_decision, system_prompt, reasoning_effort, self.io, ss }) catch {
            ss.setError("Failed to spawn thread");
            return;
        };
        self.stream_thread = thread;
    }

    fn cacheDecision(self: *App) CacheDecision {
        if (self.cache_loop) |cl| {
            if (cl.prefix.system_prompt.len == 0) return .none;
            if (self.reasonix) |r| {
                const cached = r.get(&cl.prefix.fingerprint);
                if (cached != null) return .hit;
                return .miss;
            }
        }
        return .none;
    }

    fn pollStream(self: *App) void {
        const ss = self.stream_state orelse return;

        // Reveal a short chunk per tick, and catch up when the model is
        // ahead of the paint rate so a long reply doesn't crawl.
        const pending = ss.contentPending();
        const DRAIN_BYTES_PER_TICK: usize = if (pending > 1600) 320 else if (pending > 480) 128 else 64;

        // Drain content
        if (ss.drainContent(self.alloc, DRAIN_BYTES_PER_TICK)) |content| {
            defer self.alloc.free(content);
            self.onStreamContent(content);
        }

        // Drain reasoning
        if (ss.drainReasoning(self.alloc, DRAIN_BYTES_PER_TICK)) |reasoning| {
            defer self.alloc.free(reasoning);
            self.onStreamReasoning(reasoning);
        }

        // Check done
        if (ss.isDone()) {
            // If the streaming endpoint returned a truncated / very short
            // response and the sync fallback produced a full reply, splice
            // the full text into the rate-limited queue instead of
            // replacing the message wholesale. This keeps the typing effect
            // intact on the fallback path too. The stream stays alive
            // (streaming_idx is preserved) until the fallback text has
            // fully drained out of the queue.
            if (ss.fallback_content) |fb| {
                // 1. Drop the partial stream content from the message —
                //    the fallback is the authoritative full reply.
                if (self.streaming_idx) |idx| {
                    const msg = &self.messages.items[idx];
                    if (msg.owns and msg.content.len > 0) {
                        self.alloc.free(msg.content);
                        msg.content = "";
                    }
                }
                // 2. Drop any remaining stream bytes still in the queue.
                if (ss.drainContent(self.alloc, std.math.maxInt(usize))) |leftover| self.alloc.free(leftover);
                // 3. Push the fallback text into the queue; the normal
                //    rate-limited drain at the top of pollStream will
                //    reveal it across the next several ticks.
                ss.pushContent(fb);
                self.alloc.free(fb);
                ss.fallback_content = null;
                // Don't finalize yet — the fallback text still needs to
                // drain. Next tick will continue here.
                return;
            }

            // If the queue (fallback text or late stream bytes) still has
            // content waiting to be revealed, hold off on finalizing.
            if (ss.contentPending() > 0) return;

            // Check for tool calls BEFORE marking done
            const has_tc = ss.has_tool_calls.load(.acquire);
            const tc_json = if (has_tc) ss.drainToolCallJson(self.alloc) else null;

            if (ss.error_msg) |msg| {
                self.onStreamError(msg);
            } else if (tc_json != null) {
                // Record the assistant's tool-call request in the dispatch context
                if (self.streaming_idx) |idx| {
                    const content = if (self.messages.items[idx].content.len > 0)
                        self.messages.items[idx].content
                    else
                        tc_json.?;
                    self.recordAssistantToContext(content);
                }
                // Handle tool calls — don't mark stream done yet
                self.handleToolCalls(tc_json.?);
                self.alloc.free(tc_json.?);
                // Cleanup stream state but keep streaming_idx alive
                if (self.stream_thread) |t| {
                    t.join();
                    self.stream_thread = null;
                }
                ss.deinit();
                self.alloc.destroy(ss);
                self.stream_state = null;
                return;
            } else {
                if (self.streaming_idx) |idx| {
                    const content = self.messages.items[idx].content;
                    if (content.len > 0) self.recordAssistantToContext(content);
                }
                self.onStreamDone();
            }
            // Cleanup
            if (self.stream_thread) |t| {
                t.join();
                self.stream_thread = null;
            }
            ss.deinit();
            self.alloc.destroy(ss);
            self.stream_state = null;
        }
    }

    fn recordAssistantToContext(self: *App, content: []const u8) void {
        if (self.cache_loop) |cl| {
            const owned = cl.context.arena.allocator().dupe(u8, content) catch return;
            cl.context.addMessage(.{
                .role = "assistant",
                .content = owned,
            }) catch {};
            if (self.reasonix) |r| {
                r.put(&cl.prefix.fingerprint, cl.prefix.system_prompt) catch {};
            }
        }
    }

    fn handleToolCalls(self: *App, tc_json: []const u8) void {
        const debug_tools = std.c.getenv("ZEEPSEEK_DEBUG_TOOLS") != null;
        if (debug_tools) {
            std.debug.print("[zeepseek tools] handleToolCalls tc_json len={d}\n", .{tc_json.len});
            if (tc_json.len > 0) {
                const preview_len = @min(tc_json.len, 600);
                std.debug.print("[zeepseek tools] tc_json preview:\n{s}\n", .{tc_json[0..preview_len]});
            }
        }

        var pipeline = stream_client_mod.ToolCallRepairPipeline.init(self.alloc);
        defer pipeline.deinit();

        const parse_result = pipeline.processChunk(tc_json) catch |err| {
            if (debug_tools) std.debug.print("[zeepseek tools] parse error: {s}\n", .{@errorName(err)});
            return;
        };
        if (debug_tools) std.debug.print("[zeepseek tools] parsed {d} call(s)\n", .{parse_result.calls.len});
        defer {
            for (parse_result.calls) |call| {
                self.alloc.free(call.name);
                self.alloc.free(call.arguments);
                self.alloc.free(call.signature);
            }
            self.alloc.free(parse_result.calls);
        }

        if (parse_result.calls.len == 0) return;

        self.tool_result_buf.clearRetainingCapacity();
        for (parse_result.calls) |call| {
            self.onToolStart(call.name, call.arguments);
            if (debug_tools) std.debug.print("[zeepseek tools] call: {s} args={s}\n", .{ call.name, call.arguments });
            if (self.toolNeedsUser(call.name, call.arguments)) {
                const name = self.alloc.dupe(u8, call.name) catch continue;
                const args = self.alloc.dupe(u8, call.arguments) catch {
                    self.alloc.free(name);
                    continue;
                };
                self.pending_tools.append(self.alloc, .{ .name = name, .args = args }) catch {
                    self.alloc.free(name);
                    self.alloc.free(args);
                };
            } else {
                self.recordToolResult(call.name, call.arguments);
            }
        }

        if (self.pending_tools.items.len > 0) {
            self.promptPendingTool();
            return;
        }
        self.finishToolBatch();
    }

    fn toolNeedsUser(self: *App, name: []const u8, args: []const u8) bool {
        const call = tools_mod.ToolCall{ .index = 0, .name = name, .arguments = args };
        if (self.sandbox != null) return tools_mod.requiresApproval(self.sandbox, call);
        return std.mem.eql(u8, name, "shell") or
            std.mem.eql(u8, name, "file_write") or
            std.mem.eql(u8, name, "file_edit") or
            std.mem.eql(u8, name, "git_commit");
    }

    fn recordToolResult(self: *App, name: []const u8, args: []const u8) void {
        if (std.mem.eql(u8, name, "read_tool_result")) {
            self.recordReadToolResult(name, args);
            return;
        }
        const cwd_ptr = std.c.getenv("PWD") orelse ".";
        const cwd = std.mem.sliceTo(cwd_ptr, 0);
        const result = self.executeToolCall(name, args, cwd);
        const success = result.len > 0 and !std.mem.startsWith(u8, result, "Error:");
        self.onToolOutput(name, result, success);
        self.tool_result_buf.appendSlice(self.alloc, "Tool ") catch {};
        self.tool_result_buf.appendSlice(self.alloc, name) catch {};
        self.tool_result_buf.appendSlice(self.alloc, " result:\n") catch {};
        self.appendOffloadedIfLarge(name, result);
        self.tool_result_buf.appendSlice(self.alloc, "\n\n") catch {};
        self.appendNestedProjectInstructions(name, args);
    }

    fn recordReadToolResult(self: *App, name: []const u8, args: []const u8) void {
        const dir = tool_result_store_mod.defaultStoreDir(self.alloc) catch {
            self.onToolOutput(name, "Error: cannot resolve tool results directory", false);
            return;
        };
        defer self.alloc.free(dir);
        var sr = tool_result_store_mod.executeReadToolResult(self.alloc, self.io, dir, args) catch {
            self.onToolOutput(name, "Error: failed to read stored result", false);
            return;
        };
        defer sr.deinit(self.alloc);
        const text: []const u8 = if (sr.success) sr.output else (sr.err_msg orelse "Error: unknown error");
        self.onToolOutput(name, text, sr.success);
        self.tool_result_buf.appendSlice(self.alloc, "Tool ") catch {};
        self.tool_result_buf.appendSlice(self.alloc, name) catch {};
        self.tool_result_buf.appendSlice(self.alloc, " result:\n") catch {};
        self.tool_result_buf.appendSlice(self.alloc, text) catch {};
        self.tool_result_buf.appendSlice(self.alloc, "\n\n") catch {};
    }

    fn appendOffloadedIfLarge(self: *App, name: []const u8, text: []const u8) void {
        if (text.len > tool_result_store_mod.default_max_inline_bytes) {
            if (tool_result_store_mod.defaultStoreDir(self.alloc)) |dir| {
                defer self.alloc.free(dir);
                if (tool_result_store_mod.offloadIfLarge(self.alloc, self.io, dir, name, text, tool_result_store_mod.default_max_inline_bytes)) |off_val| {
                    var off = off_val;
                    defer off.deinit(self.alloc);
                    self.tool_result_buf.appendSlice(self.alloc, off.text) catch {};
                    return;
                } else |_| {}
            } else |_| {}
        }
        self.tool_result_buf.appendSlice(self.alloc, text) catch {};
    }

    fn promptPendingTool(self: *App) void {
        if (self.pending_tools.items.len == 0) return;
        const pending = &self.pending_tools.items[0];
        const call = tools_mod.ToolCall{ .index = 0, .name = pending.name, .arguments = pending.args };
        const desc = tools_mod.describeToolCall(self.alloc, call) catch self.alloc.dupe(u8, "Run this tool?") catch return;
        if (self.tool_prompt_body) |old| self.alloc.free(old);
        self.tool_prompt_body = if (desc.len > 0) @constCast(desc) else null;
        self.confirm_action = .tool;
        self.confirm_modal = zz.components.Modal.confirm("Allow tool?", desc);
        self.confirm_modal.show();
    }

    fn approvePendingTool(self: *App) void {
        if (self.pending_tools.items.len == 0) return;
        const pending = self.pending_tools.orderedRemove(0);
        defer {
            self.alloc.free(pending.name);
            self.alloc.free(pending.args);
        }
        self.recordToolResult(pending.name, pending.args);
        if (self.pending_tools.items.len > 0) {
            self.promptPendingTool();
            return;
        }
        self.finishToolBatch();
    }

    fn denyPendingTools(self: *App) void {
        while (self.pending_tools.items.len > 0) {
            const pending = self.pending_tools.orderedRemove(0);
            defer {
                self.alloc.free(pending.name);
                self.alloc.free(pending.args);
            }
            const denied = "Error: denied by user";
            self.onToolOutput(pending.name, denied, false);
            self.tool_result_buf.appendSlice(self.alloc, "Tool ") catch {};
            self.tool_result_buf.appendSlice(self.alloc, pending.name) catch {};
            self.tool_result_buf.appendSlice(self.alloc, " result:\n") catch {};
            self.tool_result_buf.appendSlice(self.alloc, denied) catch {};
            self.tool_result_buf.appendSlice(self.alloc, "\n\n") catch {};
        }
        self.finishToolBatch();
    }

    fn finishToolBatch(self: *App) void {
        if (self.tool_result_buf.items.len == 0) return;
        const result_text = self.alloc.dupe(u8, self.tool_result_buf.items) catch return;
        self.tool_result_buf.clearRetainingCapacity();
        self.messages.append(self.alloc, .{
            .role = .tool,
            .content = result_text,
            .owns = true,
        }) catch {};
        if (self.cache_loop) |cl| {
            const owned = cl.context.arena.allocator().dupe(u8, result_text) catch return;
            cl.context.addMessage(.{
                .role = "tool",
                .content = owned,
            }) catch {};
        }
        self.startStreaming("(tool results)");
    }

    fn executeToolCall(self: *App, name: []const u8, args: []const u8, cwd: []const u8) []const u8 {
        self.snapshotWorkspace(name);
        const call = tools_mod.ToolCall{
            .index = 0,
            .name = name,
            .arguments = args,
        };
        const result = tools_mod.executeTool(self.alloc, self.sandbox, cwd, call) catch {
            return "Error: tool execution failed";
        };
        if (result.success) {
            return if (result.output.len > 0) result.output else "(no output)";
        }
        return result.err_msg orelse "Error: unknown tool error";
    }

    fn snapshotWorkspace(self: *App, name: []const u8) void {
        const destructive = std.mem.eql(u8, name, "shell") or
            std.mem.eql(u8, name, "file_write") or
            std.mem.eql(u8, name, "file_edit") or
            std.mem.eql(u8, name, "git_commit");
        if (!destructive) return;
        if (self.side_git == null) {
            const cwd_ptr = std.c.getenv("PWD") orelse return;
            const cwd = std.mem.sliceTo(cwd_ptr, 0);
            self.side_git = side_git_mod.SideGit.init(self.alloc, self.io, cwd) catch return;
        }
        if (self.side_git) |*sg| sg.snapshot(name) catch {};
    }

    fn onStreamContent(self: *App, text: []const u8) void {
        if (self.streaming_idx) |idx| {
            if (idx < self.messages.items.len) {
                const old = self.messages.items[idx].content;
                const new = std.mem.concat(self.alloc, u8, &.{ old, text }) catch return;
                if (self.messages.items[idx].owns and old.len > 0) self.alloc.free(old);
                self.messages.items[idx].content = new;
                self.messages.items[idx].owns = true;
            }
        } else {
            const idx = self.messages.items.len;
            const duped = self.alloc.dupe(u8, text) catch return;
            self.messages.append(self.alloc, .{
                .role = .assistant,
                .content = duped,
                .status = .streaming,
                .timestamp = 0, // TODO: use std.Io.Timestamp when ctx is available
                .owns = true,
            }) catch return;
            self.streaming_idx = idx;
        }
        // Streaming text mutates the tail message; the cached history
        // is unaffected, so we do NOT invalidate the history cache here.
        if (self.auto_scroll) {
            self.scroll_offset = 0;
            self.scroll_visual = 0;
        }
        // Mark the session dirty so the periodic safety-net save in the
        // tick handler will flush mid-stream progress. onStreamDone is
        // the primary checkpoint; this is just insurance against a
        // runaway stream.
        self.messages_dirty = true;
    }

    fn onStreamReasoning(self: *App, text: []const u8) void {
        if (self.streaming_idx) |idx| {
            if (idx < self.messages.items.len) {
                const old = self.messages.items[idx].thinking orelse "";
                const new = std.mem.concat(self.alloc, u8, &.{ old, text }) catch return;
                if (old.len > 0) self.alloc.free(old);
                self.messages.items[idx].thinking = new;
            }
        }
        // Tail-only mutation; history cache stays valid.
    }

    fn onStreamDone(self: *App) void {
        if (self.streaming_idx) |idx| {
            if (idx < self.messages.items.len) {
                self.messages.items[idx].status = .complete;
            }
        }
        self.streaming_idx = null;
        self.turn += 1;
        // The completed message now belongs to history; force a re-render
        // so the tail doesn't keep owning it.
        self.invalidateRenderCache();
        // Auto-save the full turn so a crash / kill mid-session doesn't
        // lose the assistant's reply.
        self.saveSession();
        self.saveLastSessionPointer();
    }

    fn onStreamError(self: *App, err_msg: []const u8) void {
        if (self.streaming_idx) |idx| {
            if (idx < self.messages.items.len) {
                self.messages.items[idx].status = .failed;
                const old = self.messages.items[idx].content;
                const new = std.fmt.allocPrint(self.alloc, "{s}\n[Error: {s}]", .{ old, err_msg }) catch return;
                if (self.messages.items[idx].owns and old.len > 0) self.alloc.free(old);
                self.messages.items[idx].content = new;
                self.messages.items[idx].owns = true;
            }
        }
        self.streaming_idx = null;
    }

    fn onToolStart(self: *App, name: []const u8, args: []const u8) void {
        // Add tool call to the last assistant message, or create a tool message
        const last_idx = if (self.messages.items.len > 0) self.messages.items.len - 1 else 0;
        const target = if (self.messages.items.len > 0 and self.messages.items[last_idx].role == .assistant)
            last_idx
        else blk: {
            self.messages.append(self.alloc, .{
                .role = .assistant,
                .content = "",
                .tool_calls = .empty,
                .status = .streaming,
            }) catch return;
            break :blk self.messages.items.len - 1;
        };
        self.messages.items[target].tool_calls.append(self.alloc, .{
            .name = name,
            .args = args,
            .status = .running,
        }) catch {};
    }

    fn onToolOutput(self: *App, name: []const u8, output: []const u8, success: bool) void {
        // Find the last matching tool call and update it
        var i: usize = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const msg = &self.messages.items[i];
            var j: usize = msg.tool_calls.items.len;
            while (j > 0) {
                j -= 1;
                if (std.mem.eql(u8, msg.tool_calls.items[j].name, name) and msg.tool_calls.items[j].status == .running) {
                    msg.tool_calls.items[j].output = self.alloc.dupe(u8, output) catch null;
                    msg.tool_calls.items[j].status = if (success) .success else .failed;
                    msg.tool_calls.items[j].owns = true;
                    return;
                }
            }
        }
    }

    fn onSubAgentStart(self: *App, id: []const u8, role: SubAgentRole, goal: []const u8) void {
        self.subagents.append(self.alloc, .{
            .id = id,
            .role = role,
            .goal = goal,
            .status = .pending,
        }) catch {};
    }

    fn onSubAgentUpdate(self: *App, id: []const u8, summary: []const u8, status: MsgStatus) void {
        for (self.subagents.items) |*sa| {
            if (std.mem.eql(u8, sa.id, id)) {
                sa.status = status;
                if (summary.len > 0) sa.summary = summary;
                break;
            }
        }
    }

    fn cycleTheme(self: *App) void {
        self.theme_manager.cycle();
        self.styles = theme.SemanticStyles.fromPalette(self.theme_manager.getPalette());
        const msg = std.fmt.allocPrint(self.alloc, "Theme: {s}", .{self.theme_manager.getThemeName()}) catch return;
        self.setNotification(msg);
    }

    fn setThemeByName(self: *App, name: []const u8) void {
        for (theme.themes) |t| {
            if (std.mem.eql(u8, name, t.name) or std.mem.eql(u8, name, @tagName(t.id))) {
                self.theme_manager.setTheme(t.id);
                self.styles = theme.SemanticStyles.fromPalette(self.theme_manager.getPalette());
                const msg = std.fmt.allocPrint(self.alloc, "Theme: {s}", .{t.name}) catch return;
                self.setNotification(msg);
                return;
            }
        }
        self.setNotification("Unknown theme");
    }

    // ═════════════════════════════════════════════════════════════════
    // Command Palette
    // ═════════════════════════════════════════════════════════════════


    fn setApiKey(self: *App, key: []const u8) void {
        if (key.len == 0) {
            self.setNotification("Usage: /apikey <your-api-key>");
            return;
        }
        if (key.len < 8) {
            self.setNotification("Key too short — expected 8+ characters");
            return;
        }
        self.api_key = self.alloc.dupe(u8, key) catch return;
        if (self.cache_loop) |cl| {
            cl.api_key = self.api_key;
        }
        const msg = std.fmt.allocPrint(self.alloc, "API key saved ({d} chars)", .{key.len}) catch return;
        self.setNotification(msg);

        // Persist to store
        self.saveApiKey() catch {};
    }

    fn saveApiKey(self: *App) !void {
        const home_ptr = std.c.getenv("HOME") orelse return;
        const home = std.mem.sliceTo(home_ptr, 0);
        // Ensure dir exists
        var dir_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&dir_buf, "{s}/.zeepseek", .{home}, 0) catch return;
        _ = std.c.mkdir(&dir_buf, 0o755);
        // Write key file
        var path_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&path_buf, "{s}/.zeepseek/apikey", .{home}, 0) catch return;
        const fd = host_io.open(&path_buf, .{ .accmode = .wronly, .creat = true, .trunc = true }, 0o600);
        if (fd < 0) return;
        defer _ = host_io.close(fd);
        _ = host_io.write(fd, self.api_key.ptr, self.api_key.len);
    }

    fn setNotification(self: *App, msg: []const u8) void {
        self.toast.push(msg, .info, 2000, 0) catch {};
    }

    /// `/doctor` — run the health-check battery and inject the rendered
    /// report as a system message in the chat. The user can scroll up to
    /// see it, or it lives in history on the next render.
    fn runDoctor(self: *App) void {
        // Pull the endpoint from the active provider; fall back to a
        // sensible DeepSeek default if subsystems aren't ready yet.
        const provider_id: []const u8 = if (self.provider_mgr.getActive()) |cfg| cfg.provider_id else "deepseek";
        const endpoint: []const u8 = if (self.subsystems_initialized)
            self.provider_mgr.resolveEndpoint(provider_id)
        else
            "https://api.deepseek.com/chat/completions";
        const data_dir: []const u8 = ".zeepseek_data";

        const doctor_ctx = doctor.Ctx{
            .allocator = self.alloc,
            .io = self.io,
            .api_key = self.api_key,
            .provider = provider_id,
            .model = self.model,
            .endpoint = endpoint,
            .data_dir = data_dir,
        };

        var report = doctor.runAll(&doctor_ctx);
        defer report.deinit(self.alloc);

        const rendered = report.render(self.alloc) catch {
            self.setNotification("/doctor: failed to render report");
            return;
        };
        defer self.alloc.free(rendered);

        // Inject as a system message so the user can scroll, and surface
        // the pass/warn/fail summary as a toast for at-a-glance status.
        const s = report.summary();
        const summary_msg = std.fmt.allocPrint(
            self.alloc,
            "/doctor: {d} pass, {d} warn, {d} fail",
            .{ s.pass, s.warn, s.fail },
        ) catch "doctor complete";
        self.setNotification(summary_msg);
        if (summary_msg.ptr != "doctor complete".ptr) self.alloc.free(summary_msg);

        self.messages.append(self.alloc, .{
            .role = .system,
            .content = rendered,
            .status = .complete,
        }) catch {};
        self.invalidateRenderCache();
    }

    fn streamingSystemPrompt(self: *App) []const u8 {
        if (self.sys_prompt_with_instr) |cached| return cached;
        const base: []const u8 = if (self.rsi_full) |full| full else if (self.cache_loop) |cl| cl.prefix.system_prompt else "";
        const instr = self.ensureProjectInstructions();
        const full = if (instr.len > 0)
            std.mem.concat(self.alloc, u8, &.{ base, "\n", instr }) catch return base
        else
            self.alloc.dupe(u8, base) catch return base;
        self.sys_prompt_with_instr = full;
        return full;
    }

    fn ensureProjectInstructions(self: *App) []const u8 {
        if (self.instr_prompt) |p| return p;
        const cwd_z = std.process.currentPathAlloc(self.io, self.alloc) catch return "";
        defer self.alloc.free(cwd_z);
        var home: ?[]const u8 = null;
        if (std.c.getenv("HOME")) |h| home = std.mem.sliceTo(h, 0);
        const instr = project_instructions_mod.collectStartup(self.alloc, self.io, cwd_z, home, .{}) catch return "";
        self.instr_prompt = instr;
        if (project_instructions_mod.Tracker.init(self.alloc, self.io, cwd_z)) |t| {
            self.instr_tracker = t;
        } else |_| {}
        return instr;
    }

    fn appendNestedProjectInstructions(self: *App, name: []const u8, args: []const u8) void {
        const is_file_tool = std.mem.eql(u8, name, "file_read") or
            std.mem.eql(u8, name, "file_write") or
            std.mem.eql(u8, name, "file_edit") or
            std.mem.eql(u8, name, "glob") or
            std.mem.eql(u8, name, "grep");
        if (!is_file_tool) return;
        _ = self.ensureProjectInstructions();
        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, args, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const pv = parsed.value.object.get("path") orelse return;
        if (pv != .string or pv.string.len == 0) return;
        if (self.instr_tracker) |*tracker| {
            if (tracker.instructionsForPath(self.alloc, pv.string, .{}) catch null) |extra| {
                defer self.alloc.free(extra);
                self.tool_result_buf.appendSlice(self.alloc, extra) catch {};
            }
        }
    }

    fn lastAssistantFailed(self: *const App) bool {
        var i: usize = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const msg = self.messages.items[i];
            if (msg.role != .assistant) continue;
            if (msg.status == .failed) return true;
            return std.mem.startsWith(u8, msg.content, "Error");
        }
        return false;
    }

    fn ensureJournal(self: *App) ?*journal_mod.Journal {
        if (self.journal != null) return &self.journal.?;
        const home_ptr = std.c.getenv("HOME") orelse return null;
        const home = std.mem.sliceTo(home_ptr, 0);
        const dir = std.fmt.allocPrint(self.alloc, "{s}/.zeepseek", .{home}) catch return null;
        defer self.alloc.free(dir);
        self.journal = journal_mod.Journal.open(self.alloc, dir) catch return null;
        return &self.journal.?;
    }

    fn writeJournal(self: *App, kind: journal_mod.Kind, text: []const u8) void {
        const j = self.ensureJournal() orelse {
            self.setNotification("Journal unavailable");
            return;
        };
        const id = j.add(kind, text) catch |err| {
            const msg = std.fmt.allocPrint(self.alloc, "Journal: {s}", .{@errorName(err)}) catch return;
            defer self.alloc.free(msg);
            self.setNotification(msg);
            return;
        };
        const label: []const u8 = if (kind == .note) "Note" else "Memory";
        const msg = std.fmt.allocPrint(self.alloc, "{s} #{d} saved", .{ label, id }) catch return;
        defer self.alloc.free(msg);
        self.setNotification(msg);
    }

    fn listJournal(self: *App, kind: journal_mod.Kind) void {
        const j = self.ensureJournal() orelse {
            self.setNotification("Journal unavailable");
            return;
        };
        const entries = j.list(kind) catch {
            self.setNotification("Journal read failed");
            return;
        };
        defer j.freeList(entries);
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.alloc);
        const title: []const u8 = if (kind == .note) "Notes" else "Memory";
        buf.appendSlice(self.alloc, title) catch return;
        buf.appendSlice(self.alloc, "\n") catch return;
        if (entries.len == 0) {
            buf.appendSlice(self.alloc, "(empty)") catch return;
        }
        for (entries) |entry| {
            const line = std.fmt.allocPrint(self.alloc, "#{d} {s}\n", .{ entry.id, entry.text }) catch continue;
            defer self.alloc.free(line);
            buf.appendSlice(self.alloc, line) catch {};
        }
        const owned = buf.toOwnedSlice(self.alloc) catch return;
        self.messages.append(self.alloc, .{ .role = .system, .content = owned, .owns = true }) catch {
            self.alloc.free(owned);
            return;
        };
        self.invalidateRenderCache();
    }

    fn runRsi(self: *App) void {
        if (self.rsi_engine == null) {
            const seed = rsi_mod.Harness.init(
                self.alloc,
                1,
                "You are Zeep, a helpful coding assistant.",
                &.{ "shell", "file_read" },
                &.{rsi_mod.restate_step},
                1,
                null,
            ) catch return;
            defer seed.deinit(self.alloc);
            self.rsi_engine = rsi_mod.Engine.init(self.alloc, &seed) catch return;
        }
        if (!self.lastAssistantFailed()) {
            self.setNotification("RSI kept: no failed turn to improve");
            return;
        }
        const goal: []const u8 = "fail previous turn";
        const outcome = self.rsi_engine.?.step(rsiProbe, goal, null) catch |err| {
            const msg = std.fmt.allocPrint(self.alloc, "RSI: {s}", .{@errorName(err)}) catch return;
            defer self.alloc.free(msg);
            self.setNotification(msg);
            return;
        };
        if (outcome.improved) self.adoptRsiPrompt();
        const state: []const u8 = if (outcome.improved) "adopted" else "kept";
        const msg = std.fmt.allocPrint(self.alloc, "RSI v{d} {s} ({d} candidates)", .{
            outcome.chosen_version, state, outcome.candidate_count,
        }) catch return;
        defer self.alloc.free(msg);
        self.setNotification(msg);
    }

    fn adoptRsiPrompt(self: *App) void {
        const eng = &(self.rsi_engine orelse return);
        const base = if (self.cache_loop) |cl| cl.prefix.system_prompt else "You are Zeep, a helpful coding assistant.";
        const full = std.mem.concat(self.alloc, u8, &.{ base, "\n", eng.current.system_prompt }) catch return;
        self.rsi_full = full;
        if (self.sys_prompt_with_instr) |old| self.alloc.free(old);
        self.sys_prompt_with_instr = null;
        if (self.cache_loop) |cl| cl.prefix.system_prompt = full;
    }

    fn spawnSubAgent(self: *App, goal: []const u8) void {
        if (self.scheduler == null) self.scheduler = subagent_mod.SubAgentScheduler.init(self.alloc, .{});
        const owned_goal = self.alloc.dupe(u8, goal) catch return;
        const owned_id = std.fmt.allocPrint(self.alloc, "task-{d}", .{self.subagents.items.len}) catch return;
        const id = self.scheduler.?.schedule(owned_id, owned_goal, .general) catch {
            self.setNotification("Sub-agent limit reached");
            return;
        };
        self.scheduler.?.setRunning(id);
        self.onSubAgentStart(owned_id, .coder, owned_goal);
        self.show_subagents = true;
        self.startSubAgentRun(id, owned_id, owned_goal);
        const msg = std.fmt.allocPrint(self.alloc, "Sub-agent {s} running", .{owned_id}) catch return;
        defer self.alloc.free(msg);
        self.setNotification(msg);
    }

    fn executeSlashCommand(self: *App, id: []const u8, args: []const u8) void {
        const ctx = SlashDispatcher.CommandContext{
            .allocator = self.alloc,
            .io = self.io,
            .provider = self.provider,
            .model = self.model,
            .subsystems_initialized = self.subsystems_initialized,
            .provider_mgr = &self.provider_mgr,
            .sandbox = if (self.sandbox) |s| s else null,
            .tokens_used = self.tokens_used,
            .ctx_max = self.ctx_max,
            .cache_hit_rate = self.cache_hit_rate,
            .session_id = self.session_id,
        };

        const result = SlashDispatcher.Dispatcher.execute(ctx, id, args) catch |err| {
            const msg = std.fmt.allocPrint(self.alloc, "Command error: {s}", .{@errorName(err)}) catch return;
            defer self.alloc.free(msg);
            self.setNotification(msg);
            return;
        };

        switch (result) {
            .none => {},

            .set_input => |text| {
                self.text_input.setValue(text) catch {};
                self.text_input.cursor = self.text_input.getValue().len;
                self.alloc.free(text);
            },

            .notify => |msg| {
                self.setNotification(msg);
                self.alloc.free(msg);
            },

            .quit => self.should_quit = true,
            .clear_chat => self.rotateSession(),
            .save_session => self.saveSession(),
            .load_session => self.loadSessionFromDefault(),
            .toggle_thinking => self.show_thinking = !self.show_thinking,
            .toggle_tools => self.toggleToolCollapse(),
            .toggle_subagents => self.show_subagents = !self.show_subagents,
            .scroll_top => { self.scroll_offset = 0; self.auto_scroll = false; },
            .scroll_bottom => { self.scroll_offset = 0; self.auto_scroll = true; },
            .compact_context => self.compactContext(),
            .show_help => { self.updateHelpModal(); self.help_modal.show(); },
            .run_doctor => self.runDoctor(),

            .set_model => |name| {
                self.model = self.alloc.dupe(u8, name) catch self.model;
                if (self.subsystems_initialized) {
                    if (self.provider_mgr.getActive()) |cfg| {
                        var new_cfg = cfg;
                        new_cfg.default_model = name;
                        self.provider_mgr.addProvider(new_cfg) catch {};
                    }
                }
                if (self.cache_loop) |cl| {
                    cl.model_name = self.provider_mgr.resolveModel(self.provider);
                }
                const msg = std.fmt.allocPrint(self.alloc, "Model: {s} (via {s})", .{ name, self.provider }) catch return;
                defer self.alloc.free(msg);
                self.setNotification(msg);
                self.alloc.free(name);
            },

            .set_theme => |name| {
                self.setThemeByName(name);
                self.alloc.free(name);
            },

            .set_apikey => |key| {
                self.setApiKey(key);
                self.alloc.free(key);
                self.setNotification("API key set");
            },

            .set_provider => |name| {
                if (self.subsystems_initialized) {
                    self.provider_mgr.setActive(name) catch {};
                }
                self.provider = self.alloc.dupe(u8, name) catch self.provider;
                const resolved_model = if (self.subsystems_initialized)
                    self.provider_mgr.resolveModel(name)
                else
                    "deepseek-v4-flash";
                self.model = self.alloc.dupe(u8, resolved_model) catch self.model;

                if (self.cache_loop) |cl| {
                    cl.endpoint = self.provider_mgr.resolveEndpoint(self.provider);
                    cl.model_name = resolved_model;
                }

                const title = std.fmt.allocPrint(self.alloc, "Enter API key for {s}", .{name}) catch return;
                self.alloc.free(name);
                self.openSlashPrompt("apikey", title, "sk-...");
                self.alloc.free(title);
            },

            .prompt => |p| {
                self.openSlashPrompt(id, p.title, p.placeholder);
                self.alloc.free(p.title);
                self.alloc.free(p.placeholder);
            },

            .show_table => |t| {
                self.setSlashOutput(.{ .table = t });
            },

            .show_list => |l| {
                self.setSlashOutput(.{ .list = l });
            },

            .confirm => |c| {
                self.confirm_action = if (std.mem.eql(u8, c.action, "new"))
                    .new
                else if (std.mem.eql(u8, c.action, "compact"))
                    .compact
                else
                    .clear;
                self.confirm_modal = zz.components.Modal.confirm(c.title, c.body);
                self.confirm_modal.show();
            },

            .pick_model => {
                self.model_picker.clear();
                var model_buf: [models_catalog.model_catalog.len]models_catalog.Model = undefined;
                const models = models_catalog.listModelsByProvider(self.provider, &model_buf);
                if (models.len == 0) {
                    self.setNotification("No models available for this provider");
                    return;
                }
                for (models) |m| {
                    const item = zz.components.List([]const u8).Item.init(m.id, m.name);
                    self.model_picker.addItem(item) catch {};
                }
                // Pre-select the current model if it exists in the list
                const current = self.model;
                for (self.model_picker.items.items, 0..) |it, i| {
                    if (std.mem.eql(u8, it.value, current)) {
                        self.model_picker.cursor = @intCast(i);
                        self.model_picker.y_offset = 0;
                        break;
                    }
                }
                self.model_picker_active = true;
            },

            .pick_provider => {
                self.provider_picker.clear();
                const providers = @import("../providers/mod.zig").listProviders();
                for (providers) |p| {
                    const item = zz.components.List([]const u8).Item.withDescription(p.id, p.name, p.endpoint);
                    self.provider_picker.addItem(item) catch {};
                }
                // Pre-select current provider
                const current = self.provider;
                for (self.provider_picker.items.items, 0..) |it, i| {
                    if (std.mem.eql(u8, it.value, current)) {
                        self.provider_picker.cursor = @intCast(i);
                        self.provider_picker.y_offset = 0;
                        break;
                    }
                }
                self.provider_picker_active = true;
            },

            .show_sessions_picker => |sp| {
                // Hand the metas off to the picker (which dupes what it
                // needs into its own owned string table), then release
                // the catalog's allocation per the documented contract.
                self.showSessionsPicker(sp.items);
                session_catalog.deinitList(self.alloc, @constCast(sp.items));
            },

            .journal_write => |w| {
                self.writeJournal(w.kind, w.text);
                self.alloc.free(w.text);
            },
            .journal_list => |kind| self.listJournal(kind),
            .run_rsi => self.runRsi(),
            .spawn_subagent => |goal| {
                self.spawnSubAgent(goal);
                self.alloc.free(goal);
            },
        }
    }

    fn openSlashPrompt(self: *App, cmd_id: []const u8, title: []const u8, placeholder: []const u8) void {
        const echo_mode: zz.components.TextInput.EchoMode =
            if (std.mem.eql(u8, cmd_id, "apikey") or std.mem.eql(u8, cmd_id, "key"))
                .password
            else
                .normal;
        self.slash_prompt_input.setEchoMode(echo_mode);

        if (self.slash_awaiting_cmd) |old| self.alloc.free(old);
        if (self.slash_prompt_title) |old| self.alloc.free(old);
        if (self.slash_prompt_placeholder) |old| self.alloc.free(old);

        self.slash_awaiting_cmd = self.alloc.dupe(u8, cmd_id) catch return;
        self.slash_prompt_title = self.alloc.dupe(u8, title) catch return;
        self.slash_prompt_placeholder = self.alloc.dupe(u8, placeholder) catch return;

        self.slash_prompt_input.setValue("") catch {};
        self.slash_prompt_input.setPlaceholder(self.slash_prompt_placeholder.?);
    }

    // ── Saved-sessions picker ───────────────────────────────────────

    /// Free every owned string the sessions picker is currently holding
    /// and reset it to an empty state. Safe to call repeatedly.
    fn closeSessionsPicker(self: *App) void {
        for (self.sessions_picker_owned.items) |s| {
            self.alloc.free(s);
        }
        self.sessions_picker_owned.deinit(self.alloc);
        self.sessions_picker_owned = .empty;
        self.sessions_picker.clear();
        self.sessions_picker_active = false;
    }

    /// Populate the saved-sessions picker from the catalog metas.
    /// Each row stores the session id as its `value` (so Enter can
    /// pass it to `loadSessionById`) and a human-readable summary as
    /// its title. Both strings are duped with `self.alloc` and
    /// tracked in `sessions_picker_owned` so the next repopulate or
    /// shutdown can release them.
    fn showSessionsPicker(self: *App, metas: []const session_catalog.SessionMeta) void {
        // Always start from a clean slate so previous items are freed
        // before we attach new ones.
        self.closeSessionsPicker();

        if (metas.len == 0) {
            self.setNotification("No saved sessions found");
            return;
        }

        for (metas) |m| {
            const title = std.fmt.allocPrint(
                self.alloc,
                "{s}  ({d} msg)  {d}",
                .{ m.id, m.message_count, m.timestamp },
            ) catch continue;

            const id_owned = self.alloc.dupe(u8, m.id) catch {
                self.alloc.free(title);
                continue;
            };

            // Track both strings so the next repopulate (or shutdown)
            // can release them. If either append fails, clean up both
            // buffers and skip the row.
            self.sessions_picker_owned.append(self.alloc, title) catch {
                self.alloc.free(title);
                self.alloc.free(id_owned);
                continue;
            };
            self.sessions_picker_owned.append(self.alloc, id_owned) catch {
                if (self.sessions_picker_owned.pop()) |prev| self.alloc.free(prev);
                self.alloc.free(id_owned);
                continue;
            };

            const item = zz.components.List([]const u8).Item.init(id_owned, title);
            self.sessions_picker.addItem(item) catch {};
        }

        if (self.sessions_picker.items.items.len > 0) {
            self.sessions_picker.cursor = 0;
            self.sessions_picker.y_offset = 0;
            self.sessions_picker_active = true;
        }
    }

    /// Load a session file by its bare id (no path, no extension).
    /// Mirrors `loadSessionFromDefault` but takes the id from the
    /// sessions picker instead of `self.session_id`.
    fn loadSessionById(self: *App, id: []const u8) void {
        const home_ptr = std.c.getenv("HOME") orelse {
            self.setNotification("HOME not set");
            return;
        };
        const home = std.mem.sliceTo(home_ptr, 0);
        var path_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(
            &path_buf,
            "{s}/.zeepseek/sessions/{s}.zsess",
            .{ home, id },
            0,
        ) catch return;

        // Probe for existence before swapping in the new id, so a
        // missing file doesn't leave the user's current session id
        // pointing at a non-existent path.
        const probe = host_io.open(&path_buf, .{}, 0);
        if (probe < 0) {
            const msg = std.fmt.allocPrint(
                self.alloc,
                "No saved session found at {s}",
                .{std.mem.sliceTo(&path_buf, 0)},
            ) catch return;
            defer self.alloc.free(msg);
            self.setNotification(msg);
            return;
        }
        _ = host_io.close(probe);

        self.alloc.free(self.session_id);
        self.session_id = self.alloc.dupe(u8, id) catch return;
        self.saveLastSessionPointer();
        self.loadSession(std.mem.sliceTo(&path_buf, 0));

        if (self.messages.items.len > 0) {
            const msg = std.fmt.allocPrint(
                self.alloc,
                "Restored '{s}' ({d} messages)",
                .{ id, self.messages.items.len },
            ) catch return;
            defer self.alloc.free(msg);
            self.setNotification(msg);
        }
    }

    fn closeSlashPrompt(self: *App) void {
        if (self.slash_awaiting_cmd) |s| self.alloc.free(s);
        if (self.slash_prompt_title) |s| self.alloc.free(s);
        if (self.slash_prompt_placeholder) |s| self.alloc.free(s);
        self.slash_awaiting_cmd = null;
        self.slash_prompt_title = null;
        self.slash_prompt_placeholder = null;
        self.slash_prompt_input.setValue("") catch {};
    }

    fn setSlashOutput(self: *App, data: OutputData) void {
        if (self.slash_output_data) |*old| {
            old.deinit(self.alloc);
        }
        self.slash_output_data = data;

        self.slash_output_title = switch (data) {
            .table => |t| t.title,
            .list => |l| l.title,
        };
        self.slash_output_active = true;
    }

    fn closeSlashOutput(self: *App) void {
        self.slash_output_active = false;
        if (self.slash_output_data) |*d| {
            d.deinit(self.alloc);
            self.slash_output_data = null;
        }
    }

    fn saveSession(self: *App) void {
        const home_ptr = std.c.getenv("HOME") orelse return;
        const home = std.mem.sliceTo(home_ptr, 0);
        if (home.len == 0) return;
        // Ensure dir exists
        var dir_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&dir_buf, "{s}/.zeepseek/sessions", .{home}, 0) catch return;
        _ = std.c.mkdir(&dir_buf, 0o755);
        // Build file path
        var path_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&path_buf, "{s}/.zeepseek/sessions/{s}.zsess", .{ home, self.session_id }, 0) catch return;
        // Write messages using a tagged length-prefixed format that
        // tolerates ANY content (newlines, colons, quotes, …):
        //   # zeepseek-session-v1
        //   R <role>
        //   C <content_len>
        //   <exactly content_len bytes of content>
        //   T <thinking_len or 0>
        //   [<exactly thinking_len bytes of thinking>]
        //   D <timestamp>
        const fd = host_io.open(&path_buf, .{ .accmode = .wronly, .creat = true, .trunc = true }, 0o644);
        if (fd < 0) return;
        defer _ = host_io.close(fd);

        _ = host_io.write(fd, "# zeepseek-session-v1\n", 22);

        for (self.messages.items) |m| {
            const role_str: []const u8 = switch (m.role) {
                .user => "user", .assistant => "assistant", .system => "system", .tool => "tool",
            };
            var head_buf: [256]u8 = undefined;
            const head_r = std.fmt.bufPrint(&head_buf, "R {s}\nC {d}\n", .{ role_str, m.content.len }) catch continue;
            _ = host_io.write(fd, head_r.ptr, head_r.len);
            _ = host_io.write(fd, m.content.ptr, m.content.len);
            if (m.thinking) |th| {
                const think_h = std.fmt.bufPrint(&head_buf, "\nT {d}\n", .{th.len}) catch continue;
                _ = host_io.write(fd, think_h.ptr, think_h.len);
                _ = host_io.write(fd, th.ptr, th.len);
            } else {
                _ = host_io.write(fd, "\nT 0\n", 5);
            }
            const tail = std.fmt.bufPrint(&head_buf, "D {d}\n", .{m.timestamp}) catch continue;
            _ = host_io.write(fd, tail.ptr, tail.len);
        }
    }

    /// Write the path of the last-saved session to a tiny pointer file
    /// so the next startup can auto-restore it.
    fn saveLastSessionPointer(self: *App) void {
        const home_ptr = std.c.getenv("HOME") orelse return;
        const home = std.mem.sliceTo(home_ptr, 0);
        if (home.len == 0) return;
        var path_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&path_buf, "{s}/.zeepseek/last_session.txt", .{home}, 0) catch return;
        const fd = host_io.open(&path_buf, .{ .accmode = .wronly, .creat = true, .trunc = true }, 0o644);
        if (fd < 0) return;
        defer _ = host_io.close(fd);
        _ = host_io.write(fd, self.session_id.ptr, self.session_id.len);
        _ = host_io.write(fd, "\n", 1);
    }

    /// Read the last-session pointer. Returns the session_id it points
    /// to, or null if there is no pointer / it can't be parsed / HOME
    /// is unset. The caller is expected to try loading the session file
    /// and gracefully fall back to a fresh session if it doesn't exist.
    fn loadLastSessionPointer(self: *App) ?[]u8 {
        const home_ptr = std.c.getenv("HOME") orelse return null;
        const home = std.mem.sliceTo(home_ptr, 0);
        if (home.len == 0) return null;
        var path_buf: [512:0]u8 = undefined;
        const pw = std.fmt.bufPrintSentinel(&path_buf, "{s}/.zeepseek/last_session.txt", .{home}, 0) catch return null;
        const fd = host_io.open(pw.ptr, .{}, 0);
        if (fd < 0) return null;
        defer _ = host_io.close(fd);
        var buf: [256]u8 = undefined;
        const n = host_io.read(fd, &buf, buf.len);
        if (n <= 0) return null;
        const trimmed = std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
        if (trimmed.len == 0) return null;
        return self.alloc.dupe(u8, trimmed) catch null;
    }

    /// Try to auto-restore the last session on startup. Called from the
    /// lazy init block once subsystems are ready. No-op when
    /// `ZEEPSEEK_NO_AUTO_RESTORE=1` is set or no pointer exists.
    fn tryAutoRestore(self: *App) void {
        if (std.c.getenv("ZEEPSEEK_NO_AUTO_RESTORE") != null) return;
        const sid = self.loadLastSessionPointer() orelse return;
        defer self.alloc.free(sid);
        const home_ptr = std.c.getenv("HOME") orelse return;
        const home = std.mem.sliceTo(home_ptr, 0);
        var path_buf: [512:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/.zeepseek/sessions/{s}.zsess", .{ home, sid }, 0) catch return;
        // Probe for existence with a quick open.
        const probe = host_io.open(path.ptr, .{}, 0);
        if (probe < 0) return; // pointer stale; leave the fresh session alone
        _ = host_io.close(probe);

        self.alloc.free(self.session_id);
        self.session_id = self.alloc.dupe(u8, sid) catch return;
        self.loadSession(std.mem.sliceTo(&path_buf, 0));
        if (self.messages.items.len > 0) {
            const msg = std.fmt.allocPrint(
                self.alloc,
                "Restored last session '{s}' ({d} messages)",
                .{ self.session_id, self.messages.items.len },
            ) catch return;
            self.setNotification(msg);
            self.alloc.free(msg);
        }
    }

    fn loadSessionFromDefault(self: *App) void {
        const home_ptr = std.c.getenv("HOME") orelse return;
        const home = std.mem.sliceTo(home_ptr, 0);
        var path_buf: [512:0]u8 = undefined;
        _ = std.fmt.bufPrintSentinel(&path_buf, "{s}/.zeepseek/sessions/{s}.zsess", .{ home, self.session_id }, 0) catch return;
        // Check if file exists
        const fd = host_io.open(&path_buf, .{}, 0);
        if (fd < 0) {
            const msg = std.fmt.allocPrint(self.alloc, "No saved session found at {s}", .{&path_buf}) catch return;
            self.messages.append(self.alloc, .{ .role = .system, .content = msg, .owns = true }) catch {};
            return;
        }
        _ = host_io.close(fd);
        self.loadSession(std.mem.sliceTo(&path_buf, 0));
    }

    fn loadSession(self: *App, path: []const u8) void {
        const path_z = self.alloc.dupeSentinel(u8, path, 0) catch return;
        defer self.alloc.free(path_z);
        const fd = host_io.open(path_z.ptr, .{}, 0);
        if (fd < 0) return;
        defer _ = host_io.close(fd);
        // Slurp the whole file.
        var data = std.ArrayList(u8).empty;
        defer data.deinit(self.alloc);
        var read_buf: [4096]u8 = undefined;
        while (true) {
            const n = host_io.read(fd, &read_buf, read_buf.len);
            if (n <= 0) break;
            data.appendSlice(self.alloc, read_buf[0..@intCast(n)]) catch break;
        }
        // Reject anything that isn't the v1 format; the old
        // ROLE:content\n files will be silently ignored, and a fresh
        // save on the next checkpoint will overwrite them.
        if (data.items.len < 22 or !std.mem.eql(u8, data.items[0..22], "# zeepseek-session-v1\n")) {
            // Old format / empty / corrupt: don't clobber the user's
            // current messages with a half-parse.
            return;
        }

        self.clearMessages();
        var pos: usize = 22;
        while (pos < data.items.len) {
            // R <role>\n
            const r_end = std.mem.indexOfScalar(u8, data.items[pos..], '\n') orelse break;
            const role_line = data.items[pos..][0..r_end];
            pos += r_end + 1;
            if (role_line.len < 2 or role_line[0] != 'R' or role_line[1] != ' ') break;
            const role_str = role_line[2..];
            const role: Role = if (std.mem.eql(u8, role_str, "user")) .user
                else if (std.mem.eql(u8, role_str, "assistant")) .assistant
                else if (std.mem.eql(u8, role_str, "system")) .system
                else if (std.mem.eql(u8, role_str, "tool")) .tool
                else break;

            // C <content_len>\n
            const c_end = std.mem.indexOfScalar(u8, data.items[pos..], '\n') orelse break;
            const c_line = data.items[pos..][0..c_end];
            pos += c_end + 1;
            if (c_line.len < 2 or c_line[0] != 'C' or c_line[1] != ' ') break;
            const content_len = std.fmt.parseInt(usize, c_line[2..], 10) catch break;
            if (pos + content_len > data.items.len) break;
            const content = self.alloc.dupe(u8, data.items[pos..][0..content_len]) catch break;
            pos += content_len;

            // T <thinking_len>\n
            const t_end = std.mem.indexOfScalar(u8, data.items[pos..], '\n') orelse break;
            const t_line = data.items[pos..][0..t_end];
            pos += t_end + 1;
            if (t_line.len < 2 or t_line[0] != 'T' or t_line[1] != ' ') break;
            const thinking_len = std.fmt.parseInt(usize, t_line[2..], 10) catch break;
            var thinking_owned: ?[]u8 = null;
            if (thinking_len > 0) {
                if (pos + thinking_len > data.items.len) break;
                thinking_owned = self.alloc.dupe(u8, data.items[pos..][0..thinking_len]) catch break;
                pos += thinking_len;
            }

            // D <timestamp>\n
            const d_end = std.mem.indexOfScalar(u8, data.items[pos..], '\n') orelse break;
            const d_line = data.items[pos..][0..d_end];
            pos += d_end + 1;
            if (d_line.len < 2 or d_line[0] != 'D' or d_line[1] != ' ') break;
            const ts = std.fmt.parseInt(i64, d_line[2..], 10) catch 0;

            self.messages.append(self.alloc, .{
                .role = role,
                .content = content,
                .thinking = thinking_owned,
                .timestamp = ts,
                .owns = true,
            }) catch {};
        }
        self.auto_scroll = true;
        self.invalidateRenderCache();
    }

    fn jumpToMatch(self: *App) void {
        const q = self.search_query.items;
        if (q.len == 0) return;
        self.auto_scroll = false;
        for (self.messages.items, 0..) |m, idx| {
            if (std.mem.indexOf(u8, m.content, q) != null) {
                self.scroll_offset = @intCast(idx);
                return;
            }
        }
    }

    fn toggleToolCollapse(self: *App) void {
        for (self.messages.items) |*m| {
            if (m.tool_calls.items.len > 0) {
                m.tool_collapsed = !m.tool_collapsed;
            }
        }
    }

    fn clearMessages(self: *App) void {
        for (self.messages.items) |*m| {
            if (m.owns and m.content.len > 0) self.alloc.free(m.content);
            if (m.thinking) |t| self.alloc.free(t);
            for (m.tool_calls.items) |tc| {
                if (tc.owns) {
                    if (tc.output) |o| if (o.len > 0) self.alloc.free(o);
                }
            }
            m.tool_calls.deinit(self.alloc);
        }
        self.messages.clearRetainingCapacity();
        self.streaming_idx = null;
        self.turn = 0;
        if (self.cache_loop) |cl| cl.context.clear();
        if (self.ctx_mgr) |cm| cm.clear();
        self.invalidateRenderCache();
    }

    /// Persist the current session to disk, then swap in a fresh
    /// session_id so the old conversation survives on disk and can be
    /// reloaded with `/load`. Used by /clear and /new so the user can
    /// start fresh without nuking history.
    fn rotateSession(self: *App) void {
        if (self.messages.items.len > 0) {
            // Persist the conversation we are about to leave behind.
            self.saveSession();
        }
        const ts = session_manager.currentTimestamp();
        var new_id_buf: [64]u8 = undefined;
        const new_id = std.fmt.bufPrint(
            &new_id_buf,
            "session-{d}",
            .{ts},
        ) catch "session";
        const new_id_owned = self.alloc.dupe(u8, new_id) catch new_id;
        self.alloc.free(self.session_id);
        self.session_id = new_id_owned;
        self.clearMessages();
        self.saveLastSessionPointer();
    }

    /// Compact older messages to reduce token usage.
    /// Keeps the last KEEP_EXCHANGES exchanges intact, collapses older ones
    /// into a single compacted summary system message.
    fn compactContext(self: *App) void {
        const KEEP_EXCHANGES: usize = 6; // last 6 user↔assistant rounds
        const total = self.messages.items.len;
        if (total <= KEEP_EXCHANGES * 2) {
            const text = std.fmt.allocPrint(self.alloc, "Not enough context to compact (need >{d} messages).", .{KEEP_EXCHANGES * 2}) catch return;
            self.messages.append(self.alloc, .{
                .role = .system,
                .content = text,
                .owns = true,
            }) catch {
                self.alloc.free(text);
            };
            self.invalidateRenderCache();
            return;
        }

        // Count non-system messages to determine how many to keep
        var non_system_count: usize = 0;
        for (self.messages.items) |m| {
            if (m.role != .system) non_system_count += 1;
        }
        if (non_system_count <= KEEP_EXCHANGES * 2) {
            self.messages.append(self.alloc, .{
                .role = .system,
                .content = "Not enough conversation history to compact.",
                .owns = false,
            }) catch {};
            self.invalidateRenderCache();
            return;
        }

        // Count backwards: find how many messages to keep
        var keep_count: usize = 0;
        var keep_end: usize = total;
        var i: usize = total;
        while (i > 0) {
            i -= 1;
            keep_count += 1;
            if (keep_count >= KEEP_EXCHANGES * 2) {
                keep_end = i;
                break;
            }
        }

        // Build compacted summary of messages before keep_end
        var summary = std.ArrayList(u8).empty;
        defer summary.deinit(self.alloc);

        const compact_prefix = "[Compacted: previous conversation summary]\n\n";
        summary.appendSlice(self.alloc, compact_prefix) catch {};

        var compacted_count: usize = 0;
        for (self.messages.items[0..keep_end]) |m| {
            const role_label: []const u8 = switch (m.role) {
                .user => "User",
                .assistant => "Assistant",
                .system => "System",
                .tool => "Tool",
            };
            // Truncate each message to 200 chars for the summary
            const content_preview = if (m.content.len > 200) m.content[0..200] else m.content;
            summary.appendSlice(self.alloc, role_label) catch {};
            summary.appendSlice(self.alloc, ": ") catch {};
            summary.appendSlice(self.alloc, content_preview) catch {};
            if (m.content.len > 200) {
                summary.appendSlice(self.alloc, "...") catch {};
            }
            summary.appendSlice(self.alloc, "\n") catch {};
            compacted_count += 1;
        }

        // Free old compacted messages
        for (self.messages.items[0..keep_end]) |*m| {
            if (m.owns and m.content.len > 0) self.alloc.free(m.content);
            if (m.thinking) |t| self.alloc.free(t);
            for (m.tool_calls.items) |*tc| {
                if (tc.owns) {
                    if (tc.output) |o| if (o.len > 0) self.alloc.free(o);
                }
            }
            m.tool_calls.deinit(self.alloc);
        }

        // Replace compacted range with a single system summary message.
        // The page copy is the prompt for a model rewrite; the UI copy is the
        // extractive fallback that stays if the request fails.
        const summary_text = summary.items;
        const model_prompt = std.heap.page_allocator.dupe(u8, summary_text) catch null;
        const duped = self.alloc.dupe(u8, summary_text) catch {
            if (model_prompt) |p| std.heap.page_allocator.free(p);
            return;
        };
        const compacted_msg = ChatMsg{
            .role = .system,
            .content = duped,
            .owns = true,
            .status = .complete,
        };

        // Remove old range and insert summary
        for (0..keep_end) |_| {
            _ = self.messages.orderedRemove(0);
        }
        self.messages.insert(self.alloc, 0, compacted_msg) catch {};
        self.foldDispatchContext(duped);
        const asked_model = self.spawnCompactSummary(model_prompt);

        const note = if (asked_model)
            std.fmt.allocPrint(self.alloc, "Compacted {d} messages. Asking the model for a shorter summary. {d} messages remain.", .{
                compacted_count, self.messages.items.len,
            })
        else
            std.fmt.allocPrint(self.alloc, "Compacted {d} messages into summary. {d} messages remain.", .{
                compacted_count, self.messages.items.len,
            });
        const note_text = note catch return;
        self.messages.append(self.alloc, .{
            .role = .system,
            .content = note_text,
            .owns = true,
        }) catch {
            self.alloc.free(note_text);
        };
        self.invalidateRenderCache();
    }

    fn foldDispatchContext(self: *App, summary_text: []const u8) void {
        const cl = self.cache_loop orelse return;
        const CtxMsg = @import("../dispatch/context_manager.zig").Message;
        const ca = cl.context.arena.allocator();
        const msgs = cl.context.messages.items;
        const keep: usize = 12;
        const start = if (msgs.len > keep) msgs.len - keep else 0;
        var next: std.ArrayList(CtxMsg) = .empty;
        const owned = ca.dupe(u8, summary_text) catch return;
        next.append(ca, .{ .role = "system", .content = owned }) catch return;
        for (msgs[start..]) |m| next.append(ca, m) catch {};
        cl.context.messages.deinit(ca);
        cl.context.messages = next;
        cl.context.pinned_indices.clearRetainingCapacity();
    }

    fn spawnCompactSummary(self: *App, prompt: ?[]u8) bool {
        const text = prompt orelse return false;
        return self.spawnModelJob(
            text,
            "Summarize this conversation so a later turn can continue it. Keep decisions, file paths, errors, and open questions. Stay under 800 words.",
            &self.compact_busy,
            &self.compact_ready,
            &self.compact_reply,
            false,
            null,
        );
    }

    fn startSubAgentRun(self: *App, sched_id: u32, owned_id: []const u8, goal: []const u8) void {
        const page = std.heap.page_allocator;
        const mgr_key = self.provider_mgr.resolveApiKey(self.provider) orelse "";
        const api_key = if (mgr_key.len > 0) mgr_key else self.api_key;
        if (api_key.len == 0) {
            self.onSubAgentUpdate(owned_id, "Recorded. Set an API key to run this task.", .failed);
            if (self.scheduler) |*s| s.fail(sched_id, "no api key");
            return;
        }
        if (self.sub_busy.load(.acquire)) {
            self.onSubAgentUpdate(owned_id, "Another sub-agent is still running.", .failed);
            if (self.scheduler) |*s| s.fail(sched_id, "busy");
            return;
        }
        const prompt = page.dupe(u8, goal) catch {
            self.onSubAgentUpdate(owned_id, "Could not start the sub-agent.", .failed);
            if (self.scheduler) |*s| s.fail(sched_id, "alloc");
            return;
        };
        const id_copy = page.dupe(u8, owned_id) catch {
            page.free(prompt);
            self.onSubAgentUpdate(owned_id, "Could not start the sub-agent.", .failed);
            if (self.scheduler) |*s| s.fail(sched_id, "alloc");
            return;
        };
        self.sub_sched_id = sched_id;
        if (!self.spawnModelJob(
            prompt,
            "You are a Zeepseek sub-agent. Complete the task in plain text. Do not request tools.",
            &self.sub_busy,
            &self.sub_ready,
            &self.sub_reply,
            true,
            id_copy,
        )) {
            self.onSubAgentUpdate(owned_id, "Could not start the sub-agent.", .failed);
            if (self.scheduler) |*s| s.fail(sched_id, "spawn");
        }
    }

    fn spawnModelJob(
        self: *App,
        user_prompt: []u8,
        system_prompt: []const u8,
        busy: *std.atomic.Value(bool),
        ready: *std.atomic.Value(bool),
        slot: *?[]u8,
        publish_failure: bool,
        id_copy: ?[]u8,
    ) bool {
        const page = std.heap.page_allocator;
        const mgr_key = self.provider_mgr.resolveApiKey(self.provider) orelse "";
        const api_key_src = if (mgr_key.len > 0) mgr_key else self.api_key;
        if (api_key_src.len == 0 or busy.load(.acquire)) {
            page.free(user_prompt);
            if (id_copy) |id| page.free(id);
            return false;
        }
        const api_key = page.dupe(u8, api_key_src) catch {
            page.free(user_prompt);
            if (id_copy) |id| page.free(id);
            return false;
        };
        const model = page.dupe(u8, self.provider_mgr.resolveModel(self.provider)) catch {
            page.free(api_key);
            page.free(user_prompt);
            if (id_copy) |id| page.free(id);
            return false;
        };
        const endpoint = page.dupe(u8, self.provider_mgr.resolveEndpoint(self.provider)) catch {
            page.free(api_key);
            page.free(model);
            page.free(user_prompt);
            if (id_copy) |id| page.free(id);
            return false;
        };
        const job = page.create(BgJob) catch {
            page.free(api_key);
            page.free(model);
            page.free(endpoint);
            page.free(user_prompt);
            if (id_copy) |id| page.free(id);
            return false;
        };
        job.* = .{
            .io = self.io,
            .api_key = api_key,
            .model = model,
            .endpoint = endpoint,
            .user_prompt = user_prompt,
            .system_prompt = system_prompt,
            .ready = ready,
            .slot = slot,
            .id_slot = &self.sub_reply_id,
            .busy = busy,
            .publish_failure = publish_failure,
            .id_copy = id_copy,
        };
        busy.store(true, .release);
        const thread = std.Thread.spawn(.{}, modelJobThread, .{job}) catch {
            busy.store(false, .release);
            page.free(api_key);
            page.free(model);
            page.free(endpoint);
            page.free(user_prompt);
            if (id_copy) |id| page.free(id);
            page.destroy(job);
            return false;
        };
        thread.detach();
        return true;
    }

    fn pollBackgroundJobs(self: *App) void {
        if (self.compact_ready.load(.acquire)) {
            const text = self.compact_reply;
            self.compact_reply = null;
            self.compact_ready.store(false, .release);
            if (text) |body| {
                self.applyCompactSummary(body);
                std.heap.page_allocator.free(body);
            }
        }
        if (self.sub_ready.load(.acquire)) {
            const text = self.sub_reply;
            const id = self.sub_reply_id;
            self.sub_reply = null;
            self.sub_reply_id = null;
            self.sub_ready.store(false, .release);
            self.finishSubAgent(id, text);
        }
    }

    fn applyCompactSummary(self: *App, model_text: []const u8) void {
        const trimmed = std.mem.trim(u8, model_text, " \t\r\n");
        if (trimmed.len == 0) return;
        const body = std.fmt.allocPrint(self.alloc, "[Compacted: model summary]\n{s}", .{trimmed}) catch return;
        var replaced = false;
        for (self.messages.items) |*m| {
            if (std.mem.startsWith(u8, m.content, "[Compacted:")) {
                if (m.owns and m.content.len > 0) self.alloc.free(m.content);
                m.content = body;
                m.owns = true;
                replaced = true;
                break;
            }
        }
        if (!replaced) {
            self.alloc.free(body);
            return;
        }
        if (self.cache_loop) |cl| {
            const ca = cl.context.arena.allocator();
            for (cl.context.messages.items) |*m| {
                if (std.mem.startsWith(u8, m.content, "[Compacted:")) {
                    m.content = ca.dupe(u8, body) catch break;
                    break;
                }
            }
        }
        self.setNotification("Model summary replaced the compacted transcript");
        self.invalidateRenderCache();
    }

    fn finishSubAgent(self: *App, id: ?[]u8, text: ?[]u8) void {
        const page = std.heap.page_allocator;
        defer if (id) |p| page.free(p);
        const body = text orelse {
            if (self.scheduler) |*s| s.fail(self.sub_sched_id, "empty");
            return;
        };
        defer page.free(body);
        const sid = id orelse return;
        const failed = std.mem.eql(u8, body, "Sub-agent request failed.");
        const owned = self.alloc.dupe(u8, body) catch {
            self.onSubAgentUpdate(sid, "Sub-agent finished, but the reply could not be stored.", .failed);
            if (self.scheduler) |*s| s.fail(self.sub_sched_id, "alloc");
            return;
        };
        self.onSubAgentUpdate(sid, owned, if (failed) .failed else .complete);
        if (self.scheduler) |*s| {
            if (failed) {
                s.fail(self.sub_sched_id, owned);
            } else {
                s.complete(self.sub_sched_id, .{
                    .summary = owned,
                    .changes = &.{},
                    .evidence = &.{},
                    .risks = &.{},
                    .blockers = &.{},
                });
            }
        }
        const notice = std.fmt.allocPrint(self.alloc, "Sub-agent {s}:\n{s}", .{ sid, owned }) catch return;
        self.messages.append(self.alloc, .{
            .role = .system,
            .content = notice,
            .owns = true,
            .status = .complete,
        }) catch {
            self.alloc.free(notice);
            return;
        };
        self.invalidateRenderCache();
    }

    // ═════════════════════════════════════════════════════════════════════
    // View & Renderers — Claude CLI inspired layout
    // ═════════════════════════════════════════════════════════════════════

    pub fn view(self: *const App, ctx: *const zz.Context) []const u8 {
        const a = ctx.allocator;
        const w = ctx.width;
        const h = ctx.height;
        if (w == 0 or h == 0) return "";

        // One blank row and one blank column stay outside the frame.
        // A Chinese input method draws its preedit under the hardware cursor;
        // if that cursor sits on the last cell, the terminal scrolls the whole frame up.
        const draw_w: u16 = if (w > 1) w - 1 else w;
        const draw_h: u16 = if (h > 4) h - 1 else h;
        const header_h: u16 = 1;
        const footer_h: u16 = 1;
        const body_h: u16 = if (draw_h > header_h + footer_h) draw_h - header_h - footer_h else 0;
        const left_w: u16 = if (self.fleet_collapsed) 0 else if (w >= 120) 22 else if (w >= 100) 16 else 0;
        const right_w: u16 = if (w >= 80) 24 else 0;
        const seps: u16 = (if (left_w > 0) @as(u16, 1) else 0) + (if (right_w > 0) @as(u16, 1) else 0);
        const center_w: u16 = if (draw_w > left_w + right_w + seps) draw_w - left_w - right_w - seps else draw_w;
        const input_rows: u16 = if (self.text_area.lines.items.len <= 1) 1 else 2;
        const composer_h: u16 = if (body_h >= input_rows + 2) input_rows + 2 else @min(body_h, 1);
        const whale_h: u16 = if (body_h >= composer_h + 6 and center_w >= 24) 3 else 0;
        const chat_h: u16 = if (body_h > composer_h + whale_h) body_h - composer_h - whale_h else 0;

        var header_buf = std.ArrayList(u8).empty;
        self.renderClaudeHeader(&header_buf, a, draw_w);
        const header_text = header_buf.toOwnedSlice(a) catch return "";

        var footer_buf = std.ArrayList(u8).empty;
        self.renderClaudeStatus(&footer_buf, a, draw_w);
        const footer_text = footer_buf.toOwnedSlice(a) catch "";

        const pa = ctx.persistent_allocator;
        const parts = self.buildChatText(a, pa, center_w);
        defer a.free(parts.tail);
        const sources = [_][]const u8{ parts.history, parts.tail };
        var chat_clipped = clipFromBottom(a, &sources, chat_h, self.scroll_visual) catch parts.tail;
        if (self.messages.items.len == 0 and self.scroll_visual == 0 and chat_h > 0) {
            const centered = centerShortBlock(a, chat_clipped, chat_h) catch chat_clipped;
            if (centered.ptr != chat_clipped.ptr) a.free(chat_clipped);
            chat_clipped = centered;
        }
        const chat_padded = enforceWidth(a, chat_clipped, center_w) catch chat_clipped;

        var center_buf = std.ArrayList(u8).empty;
        if (chat_h > 0) center_buf.appendSlice(a, chat_padded) catch {};
        if (whale_h > 0) {
            if (center_buf.items.len > 0) center_buf.append(a, '\n') catch {};
            self.renderWhale(&center_buf, a, center_w);
        }
        if (composer_h > 0) {
            if (center_buf.items.len > 0) center_buf.append(a, '\n') catch {};
            @constCast(self).renderComposer(&center_buf, a, center_w, if (composer_h >= 3) input_rows else 0);
        }
        const center_raw = center_buf.toOwnedSlice(a) catch chat_padded;
        const center_text = fitFrame(a, center_raw, center_w, body_h) catch center_raw;

        var columns = std.ArrayList([]const u8).empty;
        defer columns.deinit(a);
        if (left_w > 0) {
            const fleet = self.renderFleet(a, left_w, body_h);
            const fleet_pad = fitFrame(a, fleet, left_w, body_h) catch fleet;
            columns.append(a, fleet_pad) catch {};
            columns.append(a, self.columnRule(a, body_h)) catch {};
        }
        columns.append(a, center_text) catch {};
        if (right_w > 0) {
            columns.append(a, self.columnRule(a, body_h)) catch {};
            const stats = self.renderStats(a, right_w, body_h);
            const stats_pad = fitFrame(a, stats, right_w, body_h) catch stats;
            columns.append(a, stats_pad) catch {};
        }
        const body_text = join.horizontal(a, .top, columns.items) catch center_text;

        // Compose: header | body | footer
        var all_parts = std.ArrayList([]const u8).empty;
        defer all_parts.deinit(a);
        all_parts.append(a, header_text) catch {};
        all_parts.append(a, body_text) catch {};
        all_parts.append(a, footer_text) catch {};

        // Compose base layout
        var result = join.vertical(a, .left, all_parts.items) catch body_text;

        // Render palette via ZigZag component (ANSI-aware overlay)
        if (self.palette_open) {
            const palette_view = self.palette.view(a) catch "";
            defer if (palette_view.len > 0) a.free(palette_view);
            if (palette_view.len > 0) {
                const pw = zz.layout.measure.maxLineWidth(palette_view);
                const ph = zz.layout.measure.height(palette_view);
                const px = (w -| @as(u16, @intCast(pw))) / 2;
                const py = (h -| @as(u16, @intCast(ph))) / 2;
                result = ansiOverlay(a, result, palette_view, px, py) catch result;
            }
        }

        // Render help and detail overlays via ZigZag Modal (full-screen backdrop)
        if (self.help_modal.isVisible()) {
            const modal_view = self.help_modal.viewWithBackdrop(a, w, h) catch "";
            if (modal_view.len > 0) {
                a.free(result);
                result = modal_view;
            } else {
                a.free(modal_view);
            }
        }
        if (self.detail_modal.isVisible()) {
            const modal_view = self.detail_modal.viewWithBackdrop(a, w, h) catch "";
            if (modal_view.len > 0) {
                a.free(result);
                result = modal_view;
            } else {
                a.free(modal_view);
            }
        }

        // Confirm modal overlay
        if (self.confirm_modal.isVisible()) {
            const modal_view = self.confirm_modal.viewWithBackdrop(a, w, h) catch "";
            if (modal_view.len > 0) {
                a.free(result);
                result = modal_view;
            } else {
                a.free(modal_view);
            }
        }

        // Model picker overlay
        if (self.model_picker_active) {
            const overlay = self.renderPicker(a, w, h, "Select model", &self.model_picker);
            result = ansiOverlay(a, result, overlay, 0, 0) catch result;
        }

        // Provider picker overlay
        if (self.provider_picker_active) {
            const overlay = self.renderPicker(a, w, h, "Select provider", &self.provider_picker);
            result = ansiOverlay(a, result, overlay, 0, 0) catch result;
        }

        // Saved-sessions picker overlay
        if (self.sessions_picker_active) {
            const overlay = self.renderPicker(a, w, h, "Saved sessions", &self.sessions_picker);
            result = ansiOverlay(a, result, overlay, 0, 0) catch result;
        }

        // Render slash command output modal
        if (self.slash_output_active) {
            const rendered = if (self.slash_output_data) |data| switch (data) {
                .table => |t| blk: {
                    if (t.headers.len != 2) break :blk (a.dupe(u8, "") catch "");
                    var table = zz.components.Table(2).init(a);
                    defer table.deinit();
                    table.setHeaders(.{ t.headers[0], t.headers[1] });
                    for (t.rows) |row| {
                        if (row.len != 2) continue;
                        table.addRow(.{ row[0], row[1] }) catch break :blk (a.dupe(u8, "") catch "");
                    }
                    break :blk table.view(a) catch (a.dupe(u8, "") catch "");
                },
                .list => |l| blk: {
                    var list = zz.components.List(void).init(a);
                    defer list.deinit();
                    for (l.items) |item| {
                        list.addItem(zz.components.List(void).Item.init({}, item)) catch break :blk (a.dupe(u8, "") catch "");
                    }
                    break :blk list.view(a) catch (a.dupe(u8, "") catch "");
                },
            } else "";
            defer if (self.slash_output_data != null) a.free(rendered);

            const modal = zz.components.Modal.info(self.slash_output_title, rendered);
            const overlay = modal.viewWithBackdrop(a, w, h) catch "";
            if (overlay.len > 0) {
                a.free(result);
                result = overlay;
            } else {
                a.free(overlay);
            }
        }

        // Render slash command prompt overlay
        if (self.slash_awaiting_cmd != null) {
            const title = self.slash_prompt_title orelse "";
            const input_view = self.slash_prompt_input.view(a) catch "";
            const body = std.fmt.allocPrint(a, "{s}\n\n{s}\n\n[Enter] submit  [Esc] cancel", .{ title, input_view }) catch "";

            var style = zz.Style{};
            style = style.borderAll(.rounded);
            style = style.width(50);
            style = style.paddingAll(1);
            const boxed = style.render(a, body) catch "";
            const overlay = zz.place.place(a, w, h, .center, .middle, boxed) catch "";
            result = ansiOverlay(a, result, overlay, 0, 0) catch result;
        }

        // Render search overlay (custom; Modal has no built-in input)
        if (self.search_active) {
            var overlay_lines = std.ArrayList([]const u8).empty;
            defer overlay_lines.deinit(a);
            self.renderSearchOverlay(&overlay_lines, a, w, h);
            if (overlay_lines.items.len > 0) {
                const overlay_text = join.vertical(a, .left, overlay_lines.items) catch "";
                defer a.free(overlay_text);
                const overlay_w: u16 = if (w > 20) @as(u16, @intCast(@min(w - 10, 60))) else @as(u16, @intCast(@max(w, 30)));
                const overlay_box = self.wrapInBox(a, overlay_text, overlay_w) catch overlay_text;
                result = join.vertical(a, .left, &[_][]const u8{ header_text, overlay_box, body_text, footer_text }) catch body_text;
            }
        }

        // Render sub-agent panel overlay (ANSI-aware overlay)
        if (self.show_subagents) {
            const panel_view = self.renderClaudeSubAgentPanel(a, w, h);
            defer a.free(panel_view);
            if (panel_view.len > 0) {
                const pw = zz.layout.measure.maxLineWidth(panel_view);
                const px = w -| @as(u16, @intCast(pw));
                const py: usize = 0;
                result = ansiOverlay(a, result, panel_view, px, py) catch result;
            }
        }

        // Render notification toasts on top of everything (ANSI-aware overlay)
        const toast_view = self.toast.view(a, ctx.elapsed) catch "";
        defer a.free(toast_view);
        if (toast_view.len > 0) {
            const tw = zz.layout.measure.maxLineWidth(toast_view);
            const tx = w -| @as(u16, @intCast(tw));
            const ty: usize = 0;
            result = ansiOverlay(a, result, toast_view, tx, ty) catch result;
        }

        return result;
    }

    fn wrapInBox(self: *const App, a: std.mem.Allocator, content: []const u8, box_w: u16) ![]const u8 {
        _ = self;
        var result = std.ArrayList(u8).empty;
        defer result.deinit(a);

        // Top border
        result.appendSlice(a, D) catch {};
        result.appendSlice(a, Pal.fg_dim) catch {};
        result.appendSlice(a, "┌") catch {};
        var i: u16 = 1;
        while (i < box_w - 1) : (i += 1) { result.appendSlice(a, "─") catch {}; }
        result.appendSlice(a, "┐") catch {};
        result.appendSlice(a, R) catch {};
        result.appendSlice(a, "\n") catch {};

        // Content lines (truncate each to box_w - 4)
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |ln| {
            result.appendSlice(a, D) catch {};
            result.appendSlice(a, "│") catch {};
            result.appendSlice(a, " ") catch {};
            result.appendSlice(a, R) catch {};
            const max_content = if (box_w > 4) box_w - 4 else 0;
            if (ln.len > max_content) {
                result.appendSlice(a, ln[0..max_content]) catch {};
            } else {
                result.appendSlice(a, ln) catch {};
                var p = @as(u16, @intCast(ln.len + 1));
                while (p < box_w - 1) : (p += 1) { result.appendSlice(a, " ") catch {}; }
            }
            result.appendSlice(a, D) catch {};
            result.appendSlice(a, "│") catch {};
            result.appendSlice(a, R) catch {};
            result.appendSlice(a, "\n") catch {};
        }

        // Bottom border
        result.appendSlice(a, D) catch {};
        result.appendSlice(a, Pal.fg_dim) catch {};
        result.appendSlice(a, "└") catch {};
        i = 1;
        while (i < box_w - 1) : (i += 1) { result.appendSlice(a, "─") catch {}; }
        result.appendSlice(a, "┘") catch {};
        result.appendSlice(a, R) catch {};
        result.appendSlice(a, "\n") catch {};

        return result.toOwnedSlice(a);
    }

    // ── Search overlay (kept custom because Modal has no built-in input) ──

    fn renderSearchOverlay(self: *const App, lines: *std.ArrayList([]const u8), a: std.mem.Allocator, w: u16, h: u16) void {
        _ = h; _ = w;
        const bo = Pal.fg_dim;
        lines.append(a, std.fmt.allocPrint(a, "{s}┌─ Search ─────────────────────────────────────────┐{s}", .{ bo, R }) catch "") catch {};
        lines.append(a, std.fmt.allocPrint(a, "{s}│{s} {s}▸{s} {s}{s}{s}", .{ bo, R, Pal.yellow, R, Pal.fg, self.search_query.items, R }) catch "") catch {};
        lines.append(a, std.fmt.allocPrint(a, "{s}└────────────────────────────────────────────────────┘{s}", .{ bo, R }) catch "") catch {};
    }

    fn updateHelpModal(self: *App) void {
        self.help_modal.title = "Keybindings";
        self.help_modal.body =
            \\Ctrl+C      Quit
            \\Ctrl+P      Open command palette
            \\Ctrl+F      Search messages
            \\Ctrl+N      Toggle thinking display
            \\Ctrl+S      Toggle sub-agent panel
            \\Ctrl+T      Cycle color theme
            \\Ctrl+O      Message detail (Copy / Close)
            \\Enter       Send message
            \\Shift+Enter Newline in input
            \\↑/↓         Scroll / navigate
            \\/           Open command palette
            \\F1 / ?      Toggle this help
            \\Esc         Close overlay
        ;
    }

    fn updateDetailModal(self: *App) void {
        // Free the previously allocated title before reassigning, and on the
        // empty path reset to a static string so we don't retain a stale slice.
        if (self.detail_title_buf) |old| {
            self.alloc.free(old);
            self.detail_title_buf = null;
        }

        if (self.detail_idx >= self.messages.items.len) {
            self.detail_modal.title = "Message Detail";
            self.detail_modal.body = "";
            return;
        }
        const m = self.messages.items[self.detail_idx];
        if (std.fmt.allocPrint(self.alloc, "Message Detail ({d}/{d})", .{ self.detail_idx + 1, self.messages.items.len })) |title| {
            self.detail_title_buf = title;
            self.detail_modal.title = title;
        } else |_| {
            self.detail_modal.title = "Message Detail";
        }
        self.detail_modal.body = m.content;

        // Rebuild buttons so Copy always targets the current message.
        self.detail_modal.button_count = 0;
        self.detail_modal.selected_button = 0;
        self.detail_copy_btn_idx = self.detail_modal.button_count;
        self.detail_modal.addButton("Copy", .{ .char = 'c' });
        self.detail_modal.addButton("Close", .enter);
    }

    fn copyDetailContentToClipboard(self: *App) void {
        if (self.detail_idx >= self.messages.items.len) return;
        const content = self.messages.items[self.detail_idx].content;
        if (content.len == 0) {
            self.setNotification("Nothing to copy");
            return;
        }

        clipboard.copyText(self.alloc, self.io, content) catch |err| {
            const msg = switch (err) {
                error.ClipboardCommandNotFound => "Clipboard tool not installed (pbcopy/xclip/wl-copy/clip)",
                error.ClipboardCopyFailed => "Failed to copy to clipboard",
            };
            self.setNotification(msg);
            return;
        };

        self.setNotification("Copied to clipboard");
    }

    // ── Claude-style header: border box with title + model info ──

    fn renderClaudeHeader(self: *const App, out: *std.ArrayList(u8), a: std.mem.Allocator, w: u16) void {
        _ = self;
        var clock_buf: [5]u8 = undefined;
        const clock = localClock(&clock_buf);
        const left = " zeepseek";
        const left_w: u16 = 9;
        const clock_w: u16 = @intCast(zz.layout.measure.width(clock));
        out.appendSlice(a, B) catch {};
        out.appendSlice(a, Pal.cyan) catch {};
        if (w >= left_w) out.appendSlice(a, left) catch {};
        out.appendSlice(a, R) catch {};
        if (w > left_w + clock_w) {
            var gap = w - left_w - clock_w;
            while (gap > 0) : (gap -= 1) out.append(a, ' ') catch {};
            out.appendSlice(a, Pal.fg_dim) catch {};
            out.appendSlice(a, clock) catch {};
            out.appendSlice(a, R) catch {};
        }
    }

    fn renderComposer(self: *App, out: *std.ArrayList(u8), a: std.mem.Allocator, w: u16, rows: u16) void {
        if (w < 4) {
            out.appendSlice(a, " ›") catch {};
            return;
        }
        const border = if (self.palette_open) Pal.fg_dim else Pal.cyan;
        const box_w: u16 = if (w > 6) w - 2 else w;
        if (rows == 0) {
            if (box_w < w) out.append(a, ' ') catch {};
            self.appendComposerLine(out, a, box_w, border, "› ", "");
            return;
        }
        if (box_w < w) out.append(a, ' ') catch {};
        self.appendRoundRule(out, a, box_w, border, "╭", "╮");
        out.append(a, '\n') catch {};

        const inner: u16 = if (box_w > 6) box_w - 6 else 1;
        const shown: u16 = rows;
        if (self.pending_action == .await_api_key) {
            self.text_input.setEchoMode(.password);
            self.text_input.setPrompt("");
            self.text_input.setPlaceholder("Enter API key...");
            self.text_input.setWidth(inner);
            const input_view = self.text_input.view(a) catch "";
            defer if (input_view.len > 0) a.free(input_view);
            const clipped = if (displayWidth(input_view) > inner)
                (ansiClip(a, input_view, inner) catch input_view)
            else
                input_view;
            defer if (clipped.ptr != input_view.ptr) a.free(clipped);
            if (box_w < w) out.append(a, ' ') catch {};
            self.appendComposerLine(out, a, box_w, border, "› ", clipped);
            out.append(a, '\n') catch {};
            var extra: u16 = 1;
            while (extra < shown) : (extra += 1) {
                if (box_w < w) out.append(a, ' ') catch {};
                self.appendComposerLine(out, a, box_w, border, "  ", "");
                out.append(a, '\n') catch {};
            }
        } else {
            if (self.text_area.width != inner or self.text_area.height != shown) {
                self.text_area.setSize(inner, shown);
            }
            const ta_view = self.text_area.view(a) catch "";
            defer if (ta_view.len > 0) a.free(ta_view);
            var drawn: u16 = 0;
            var it = std.mem.splitScalar(u8, ta_view, '\n');
            while (it.next()) |line| {
                if (drawn >= shown) break;
                if (box_w < w) out.append(a, ' ') catch {};
                self.appendComposerLine(out, a, box_w, border, if (drawn == 0) "› " else "  ", line);
                out.append(a, '\n') catch {};
                drawn += 1;
            }
            while (drawn < shown) : (drawn += 1) {
                if (box_w < w) out.append(a, ' ') catch {};
                self.appendComposerLine(out, a, box_w, border, if (drawn == 0) "› " else "  ", "");
                out.append(a, '\n') catch {};
            }
        }
        if (box_w < w) out.append(a, ' ') catch {};
        self.appendRoundRule(out, a, box_w, border, "╰", "╯");
    }

    fn appendRoundRule(self: *const App, out: *std.ArrayList(u8), a: std.mem.Allocator, w: u16, border: []const u8, left: []const u8, right: []const u8) void {
        _ = self;
        out.appendSlice(a, border) catch {};
        out.appendSlice(a, left) catch {};
        var c: u16 = 0;
        const span = if (w > 2) w - 2 else 0;
        while (c < span) : (c += 1) out.appendSlice(a, "─") catch {};
        out.appendSlice(a, right) catch {};
        out.appendSlice(a, R) catch {};
    }

    fn appendComposerLine(self: *const App, out: *std.ArrayList(u8), a: std.mem.Allocator, w: u16, border: []const u8, prompt: []const u8, body: []const u8) void {
        _ = self;
        out.appendSlice(a, border) catch {};
        out.appendSlice(a, "│") catch {};
        out.appendSlice(a, R) catch {};
        out.append(a, ' ') catch {};
        out.appendSlice(a, Pal.cyan) catch {};
        out.appendSlice(a, prompt) catch {};
        out.appendSlice(a, R) catch {};
        out.appendSlice(a, body) catch {};
        const used: u16 = 2 + @as(u16, @intCast(zz.layout.measure.width(prompt) + zz.layout.measure.width(body)));
        var pad: u16 = if (w > used + 2) w - used - 2 else 0;
        while (pad > 0) : (pad -= 1) out.append(a, ' ') catch {};
        out.append(a, ' ') catch {};
        out.appendSlice(a, border) catch {};
        out.appendSlice(a, "│") catch {};
        out.appendSlice(a, R) catch {};
    }

    fn renderWhale(self: *const App, out: *std.ArrayList(u8), a: std.mem.Allocator, w: u16) void {
        _ = self;
        const art = [_][]const u8{
            "      ⣀⣤⣶⣶⣶⣤⣀",
            "   ⣴⣿⣿      ⣿⣿⣦",
            "     ⠙⠛⠻⠿⠿⠟⠛⠋",
        };
        const inset: u16 = if (w > 4) 1 else 0;
        const inner: u16 = if (w > inset * 2) w - inset * 2 else w;
        for (art, 0..) |line, idx| {
            const raw = if (zz.layout.measure.width(line) > inner)
                (zz.layout.measure.truncate(a, line, inner) catch line)
            else
                line;
            defer if (raw.ptr != line.ptr) a.free(raw);
            const lw: u16 = @intCast(zz.layout.measure.width(raw));
            const pad: u16 = inset + (if (inner > lw) (inner - lw) / 2 else 0);
            var p: u16 = 0;
            while (p < pad) : (p += 1) out.append(a, ' ') catch {};
            out.appendSlice(a, Pal.cyan) catch {};
            out.appendSlice(a, raw) catch {};
            out.appendSlice(a, R) catch {};
            if (idx + 1 < art.len) out.append(a, '\n') catch {};
        }
    }

    fn renderFleet(self: *const App, a: std.mem.Allocator, w: u16, h: u16) []const u8 {
        _ = w;
        if (h == 0) return "";
        var rows = std.ArrayList([]const u8).empty;
        defer rows.deinit(a);
        const room: usize = if (h > 1) h - 1 else h;
        self.appendRail(a, &rows, room, self.railTitle(a, "FLEET"));
        if (self.subagents.items.len == 0) {
            const idle = std.fmt.allocPrint(a, " {s}空闲{s}", .{ Pal.fg_dim, R }) catch "";
            self.appendRail(a, &rows, room, idle);
        }
        for (self.subagents.items) |sa| {
            if (rows.items.len >= room) break;
            const mark: []const u8 = switch (sa.status) {
                .pending => "○",
                .streaming => "◐",
                .complete => "✓",
                .failed => "✗",
                .truncated => "~",
            };
            const mark_color: []const u8 = switch (sa.status) {
                .pending => Pal.fg_dim,
                .streaming => Pal.yellow,
                .complete => Pal.green,
                .failed => Pal.red,
                .truncated => Pal.orange,
            };
            const line = std.fmt.allocPrint(a, " {s}{s}{s} {s}", .{ mark_color, mark, R, @tagName(sa.role) }) catch continue;
            rows.append(a, line) catch {};
        }
        if (rows.items.len + 2 <= room) {
            rows.append(a, "") catch {};
            rows.append(a, self.railTitle(a, "WORK")) catch {};
            const sid = self.session_id;
            const line = std.fmt.allocPrint(a, " {s}", .{sid}) catch "";
            rows.append(a, line) catch {};
        }
        while (rows.items.len < room) rows.append(a, "") catch break;
        if (h > 1) rows.append(a, " «") catch {};
        return join.vertical(a, .left, rows.items) catch "";
    }

    fn renderStats(self: *const App, a: std.mem.Allocator, w: u16, h: u16) []const u8 {
        _ = w;
        if (h == 0) return "";
        var rows = std.ArrayList([]const u8).empty;
        defer rows.deinit(a);
        const pct: u16 = if (self.ctx_max > 0)
            @intCast(@min(@as(u64, 100), self.tokens_used * 100 / self.ctx_max))
        else
            0;
        const ver: u32 = if (self.rsi_engine) |eng| eng.current.version else 0;
        const kind = rsi_mod.taskKind(self.lastUserText());
        self.appendRail(a, &rows, h, self.railTitle(a, "MODEL"));
        const model_line = std.fmt.allocPrint(a, " {s}", .{self.model}) catch "";
        self.appendRail(a, &rows, h, model_line);
        self.appendRail(a, &rows, h, "");
        self.appendRail(a, &rows, h, self.railTitle(a, "TOKENS"));
        const used = std.fmt.allocPrint(a, " used {d}", .{self.tokens_used}) catch "";
        self.appendRail(a, &rows, h, used);
        const turn_line = std.fmt.allocPrint(a, " turn {d}", .{self.turn}) catch "";
        self.appendRail(a, &rows, h, turn_line);
        const ctx_line = std.fmt.allocPrint(a, " ctx {s} {d}%", .{ ctxBlocks(pct), pct }) catch "";
        self.appendRail(a, &rows, h, ctx_line);
        const cache_pct: u16 = @intFromFloat(@min(100.0, @max(0.0, self.cache_hit_rate * 100.0)));
        const cache_line = std.fmt.allocPrint(a, " cache {d}%", .{cache_pct}) catch "";
        self.appendRail(a, &rows, h, cache_line);
        self.appendRail(a, &rows, h, "");
        self.appendRail(a, &rows, h, self.railTitle(a, "RSI"));
        const kind_line = std.fmt.allocPrint(a, " kind {s}", .{kind}) catch "";
        self.appendRail(a, &rows, h, kind_line);
        const ver_line = std.fmt.allocPrint(a, " ver {d}", .{ver}) catch "";
        self.appendRail(a, &rows, h, ver_line);
        const step_line = std.fmt.allocPrint(a, " step {s}", .{self.rsiStepLabel()}) catch "";
        self.appendRail(a, &rows, h, step_line);
        self.appendRail(a, &rows, h, " fuse hold");
        while (rows.items.len < h) rows.append(a, "") catch break;
        return join.vertical(a, .left, rows.items) catch "";
    }

    fn railTitle(self: *const App, a: std.mem.Allocator, name: []const u8) []const u8 {
        _ = self;
        return std.fmt.allocPrint(a, " {s}{s}{s}{s}", .{ B, Pal.cyan, name, R }) catch name;
    }

    fn appendRail(self: *const App, a: std.mem.Allocator, rows: *std.ArrayList([]const u8), limit: usize, line: []const u8) void {
        _ = self;
        if (rows.items.len >= limit) return;
        rows.append(a, line) catch {};
    }

    fn columnRule(self: *const App, a: std.mem.Allocator, h: u16) []const u8 {
        _ = self;
        if (h == 0) return "";
        var buf = std.ArrayList(u8).empty;
        var row: u16 = 0;
        while (row < h) : (row += 1) {
            if (row > 0) buf.append(a, '\n') catch {};
            buf.appendSlice(a, Pal.fg_dim) catch {};
            buf.appendSlice(a, "│") catch {};
            buf.appendSlice(a, R) catch {};
        }
        return buf.toOwnedSlice(a) catch "";
    }

    fn renderClaudeStatus(self: *const App, out: *std.ArrayList(u8), a: std.mem.Allocator, w: u16) void {
        var left = std.ArrayList(u8).empty;
        defer left.deinit(a);
        const streaming = self.streaming_idx != null;
        const mark = if (streaming) self.spinnerGlyph() else "●";
        const mark_color = if (self.pending_action == .await_api_key) Pal.pink else if (streaming) Pal.yellow else Pal.green;
        left.append(a, ' ') catch {};
        left.appendSlice(a, mark_color) catch {};
        left.appendSlice(a, mark) catch {};
        left.appendSlice(a, R) catch {};
        left.appendSlice(a, Pal.fg_dim) catch {};
        left.appendSlice(a, " 费用 ") catch {};
        appendIntFn(&left, a, self.tokens_used);
        left.appendSlice(a, " tok · ") catch {};
        left.appendSlice(a, self.phaseLabel()) catch {};
        const right = "↑↓ 历史   / 命令   ctrl+c";
        const left_w: u16 = @intCast(zz.layout.measure.width(left.items));
        const right_w: u16 = @intCast(zz.layout.measure.width(right));
        out.appendSlice(a, Pal.fg_dim) catch {};
        out.appendSlice(a, left.items) catch {};
        out.appendSlice(a, R) catch {};
        if (w > left_w + right_w) {
            var gap = w - left_w - right_w;
            while (gap > 0) : (gap -= 1) out.append(a, ' ') catch {};
            out.appendSlice(a, Pal.fg_dim) catch {};
            out.appendSlice(a, right) catch {};
            out.appendSlice(a, R) catch {};
        }
    }

    fn spinnerGlyph(self: *const App) []const u8 {
        const frames = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";
        comptime {
            if (frames.len != 30) @compileError("spinner is 10 braille glyphs");
        }
        const i: usize = (@as(usize, self.anim_tick) / 2) % 10;
        const start = i * 3;
        return frames[start .. start + 3];
    }

    fn phaseLabel(self: *const App) []const u8 {
        if (self.pending_action == .await_api_key) return "等待密钥";
        if (self.streaming_idx != null) return "生成中";
        return "空闲";
    }

    fn rsiStepLabel(self: *const App) []const u8 {
        if (self.streaming_idx != null) return "live";
        if (self.rsi_engine != null) return "ready";
        return "idle";
    }

    fn lastUserText(self: *const App) []const u8 {
        var i = self.messages.items.len;
        while (i > 0) {
            i -= 1;
            const msg = self.messages.items[i];
            if (msg.role == .user and msg.content.len > 0) return msg.content;
        }
        return "";
    }

    fn ctxBlocks(pct: u16) []const u8 {
        return switch (@min(pct / 20, 5)) {
            0 => "▱▱▱▱▱",
            1 => "▰▱▱▱▱",
            2 => "▰▰▱▱▱",
            3 => "▰▰▰▱▱",
            4 => "▰▰▰▰▱",
            else => "▰▰▰▰▰",
        };
    }

    // ── Claude-style chat rendering with markdown ──

    /// Result of splitting the chat into a cached "history" prefix and a
    /// freshly-rendered "tail". `history` is owned by the App's persistent
    /// cache and must NOT be freed by the caller; `tail` is a fresh
    /// allocation the caller owns and must free.
    const ChatParts = struct {
        history: []const u8,
        tail: []const u8,
    };

    /// Compose the chat from a cached history prefix and a freshly rendered
    /// tail (the streaming message and anything after it). The two slices
    /// are kept separate so `clipFromBottom` can scan them without first
    /// copying the (potentially large) history into a combined buffer on
    /// every frame.
    ///
    /// During streaming, `onStreamContent` mutates the tail message but
    /// leaves the cached history untouched. `view()` therefore only re-walks
    /// the tail per chunk, instead of re-rendering the whole conversation.
    /// Without this split, render time grows linearly with the accumulated
    /// content and the typing effect stalls after a few dozen characters.
    fn buildChatText(self: *const App, a: std.mem.Allocator, pa: std.mem.Allocator, w: u16) ChatParts {
        const split_idx = self.streaming_idx orelse self.messages.items.len;

        // History = messages[0..split_idx), cached.
        const need_history = self.cached_history_text == null or
            self.cached_history_width != w or
            self.cached_history_generation != self.history_generation;

        const history_text: []const u8 = if (need_history) blk: {
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(a);
            self.renderClaudeChatRange(a, &buf, w, 0, split_idx);
            const persistent = pa.dupe(u8, buf.items) catch break :blk "";
            if (self.cached_history_text) |old| pa.free(old);
            const mutable = @constCast(self);
            mutable.cached_history_text = persistent;
            mutable.cached_history_width = w;
            mutable.cached_history_generation = self.history_generation;
            break :blk persistent;
        } else self.cached_history_text.?;

        // Tail = messages[split_idx..]; always rendered fresh (typically 0 or
        // 1 message, so cheap). The welcome state lives here when there is
        // no message history at all.
        var tail_buf = std.ArrayList(u8).empty;
        if (self.messages.items.len == 0) {
            self.renderClaudeWelcome(&tail_buf, a, w);
        } else {
            self.renderClaudeChatRange(a, &tail_buf, w, split_idx, self.messages.items.len);
        }
        return .{
            .history = history_text,
            .tail = tail_buf.toOwnedSlice(a) catch "",
        };
    }

    fn renderClaudeChatRange(
        self: *const App,
        a: std.mem.Allocator,
        out: *std.ArrayList(u8),
        w: u16,
        start: usize,
        end: usize,
    ) void {
        const total = self.messages.items.len;
        var i: usize = start;
        while (i < end) : (i += 1) {
            const m = &self.messages.items[i];
            const is_streaming = (self.streaming_idx == i);

            // Role label
            const role_color: []const u8 = switch (m.role) {
                .user => Pal.user_ink, .assistant => Pal.green, .system => Pal.mauve, .tool => Pal.yellow,
            };
            const role_mark: []const u8 = switch (m.role) {
                .user => "▎", .assistant => "◆", .system => "·", .tool => "▸",
            };
            out.appendSlice(a, "  ") catch {};
            out.appendSlice(a, role_color) catch {};
            out.appendSlice(a, role_mark) catch {};
            out.appendSlice(a, R) catch {};
            if (is_streaming) {
                out.appendSlice(a, " ") catch {};
                out.appendSlice(a, Pal.yellow) catch {};
                out.appendSlice(a, self.spinnerGlyph()) catch {};
                out.appendSlice(a, R) catch {};
            }
            out.appendSlice(a, "\n  ") catch {};

            // Content — during streaming, render as plain text so the typing
            // effect doesn't pay for markdown (highlightCode, wrapAnsiLine,
            // expandTabs, ...) on every SSE chunk. The full markdown render
            // kicks in once streaming completes (onStreamDone invalidates
            // history_generation via invalidateRenderCache, forcing a re-render
            // with is_streaming == false).
            if (m.content.len > 0) {
                const use_markdown = (m.role == .assistant) and !is_streaming;
                const content_w: u16 = if (w > 6) w - 6 else w;
                if (use_markdown) {
                    self.renderClaudeMarkdownContent(out, a, m.content, content_w);
                } else {
                    const ink: []const u8 = if (m.role == .user) Pal.user_ink else Pal.fg;
                    self.renderClaudePlainContent(out, a, m.content, content_w, ink);
                }
            } else if (is_streaming) {
                out.appendSlice(a, D) catch {};
                out.appendSlice(a, Pal.fg_dim) catch {};
                out.appendSlice(a, "(waiting...)") catch {};
                out.appendSlice(a, R) catch {};
            }
            if (is_streaming) {
                out.appendSlice(a, if (self.cursor_visible) Pal.cyan else Pal.fg_dim) catch {};
                out.appendSlice(a, "▍") catch {};
                out.appendSlice(a, R) catch {};
            }

            // Thinking collapse toggle (only for assistant with thinking).
            //
            // During streaming we force the toggle open so the user can
            // watch the reasoning being typed in real time — the rate-limited
            // drain already reveals it ~30 bytes per tick, but if the toggle
            // stays in its default-collapsed state the user only sees a
            // static "▸ thinking..." label and concludes the app is frozen.
            // Once streaming completes, the user's own think_collapsed
            // preference is honored again and they can collapse the block
            // to clean up the view.
            if (m.thinking) |th| {
                if (th.len > 0) {
                    const show_thinking = !m.think_collapsed or is_streaming;
                    out.appendSlice(a, "\n") catch {};
                    out.appendSlice(a, "    ") catch {};
                    const toggle_icon: []const u8 = if (show_thinking) "▾" else "▸";
                    out.appendSlice(a, Pal.cyan) catch {};
                    out.appendSlice(a, toggle_icon) catch {};
                    out.appendSlice(a, " ") catch {};
                    out.appendSlice(a, Pal.fg_dim) catch {};
                    if (show_thinking) {
                        out.appendSlice(a, "thinking: ") catch {};
                        out.appendSlice(a, Pal.orange) catch {};
                        out.appendSlice(a, th) catch {};
                    } else {
                        out.appendSlice(a, "thinking...") catch {};
                    }
                    out.appendSlice(a, R) catch {};
                }
            }

            // Tool calls
            if (m.tool_calls.items.len > 0) {
                out.appendSlice(a, "\n") catch {};
                out.appendSlice(a, "    ") catch {};
                for (m.tool_calls.items) |tc| {
                    const tc_icon: []const u8 = switch (tc.status) {
                        .running => "◐", .success => "✓", .failed => "✗",
                    };
                    const tc_clr: []const u8 = switch (tc.status) {
                        .running => Pal.yellow, .success => Pal.green, .failed => Pal.red,
                    };
                    out.appendSlice(a, tc_clr) catch {};
                    out.appendSlice(a, tc_icon) catch {};
                    out.appendSlice(a, R) catch {};
                    out.appendSlice(a, " ") catch {};
                    out.appendSlice(a, Pal.tool_call) catch {};
                    out.appendSlice(a, tc.name) catch {};
                    out.appendSlice(a, R) catch {};
                    out.appendSlice(a, "  ") catch {};
                }
            }

            if (i + 1 < total) {
                out.appendSlice(a, "\n\n") catch {};
            }
        }
    }

    fn renderClaudeWelcome(self: *const App, lines: *std.ArrayList(u8), a: std.mem.Allocator, w: u16) void {
        _ = self;
        _ = w;
        lines.appendSlice(a, "\n") catch {};
        lines.appendSlice(a, "  ") catch {};
        lines.appendSlice(a, B) catch {};
        lines.appendSlice(a, Pal.cyan) catch {};
        lines.appendSlice(a, "zeepseek") catch {};
        lines.appendSlice(a, R) catch {};
        lines.appendSlice(a, "\n\n") catch {};
        lines.appendSlice(a, "  ") catch {};
        lines.appendSlice(a, Pal.fg) catch {};
        lines.appendSlice(a, "Type a message, or / for commands.") catch {};
        lines.appendSlice(a, R) catch {};
        lines.appendSlice(a, "\n\n") catch {};
        lines.appendSlice(a, "  ") catch {};
        lines.appendSlice(a, Pal.cyan) catch {};
        lines.appendSlice(a, "▸ 新会话") catch {};
        lines.appendSlice(a, R) catch {};
        lines.appendSlice(a, "\n\n") catch {};
        lines.appendSlice(a, "  ") catch {};
        lines.appendSlice(a, Pal.fg_dim) catch {};
        lines.appendSlice(a, "最近") catch {};
        lines.appendSlice(a, "\n") catch {};
        lines.appendSlice(a, "  ") catch {};
        lines.appendSlice(a, "/sessions") catch {};
        lines.appendSlice(a, R) catch {};
    }

    fn renderClaudeMarkdownContent(self: *const App, lines: *std.ArrayList(u8), a: std.mem.Allocator, content: []const u8, w: u16) void {
        _ = self;
        var buf = std.ArrayList(u8).empty;
        renderMarkdownAnsi(&buf, a, content, w);
        lines.appendSlice(a, buf.items) catch {};
        buf.deinit(a);
    }

    fn renderClaudePlainContent(self: *const App, lines: *std.ArrayList(u8), a: std.mem.Allocator, content: []const u8, w: u16, ink: []const u8) void {
        _ = self;
        var iter = std.mem.splitScalar(u8, content, '\n');
        var first = true;
        while (iter.next()) |line| {
            if (!first) lines.appendSlice(a, "\n") catch {};
            first = false;
            const wrapped = ansi_text.wrapLine(a, line, w) catch {
                lines.appendSlice(a, B) catch {};
                lines.appendSlice(a, ink) catch {};
                lines.appendSlice(a, line) catch {};
                lines.appendSlice(a, R) catch {};
                continue;
            };
            defer ansi_text.freeWrapped(a, wrapped);
            for (wrapped, 0..) |sub, idx| {
                if (idx > 0) lines.appendSlice(a, "\n") catch {};
                lines.appendSlice(a, B) catch {};
                lines.appendSlice(a, ink) catch {};
                lines.appendSlice(a, sub) catch {};
                lines.appendSlice(a, R) catch {};
            }
        }
    }

    fn renderClaudeSubAgentPanel(self: *const App, a: std.mem.Allocator, w: u16, h: u16) []const u8 {
        _ = h;
        const panel_w: u16 = @min(w, 48);
        var lines = std.ArrayList([]const u8).empty;
        defer lines.deinit(a);

        const bo = Pal.fg_dim;
        const title = std.fmt.allocPrint(a, "{s}┌─ Sub-Agents {s}", .{ bo, R }) catch "";
        lines.append(a, title) catch {};
        const top_pad = panel_w -| 15;
        var top_line = std.ArrayList(u8).empty;
        top_line.appendSlice(a, title) catch {};
        var i: u16 = 0;
        while (i < top_pad) : (i += 1) { top_line.appendSlice(a, "─") catch {}; }
        top_line.appendSlice(a, "┐") catch {};
        top_line.appendSlice(a, R) catch {};
        lines.items[0] = top_line.toOwnedSlice(a) catch title;

        if (self.subagents.items.len == 0) {
            lines.append(a, std.fmt.allocPrint(a, "{s}│{s}  No active sub-agents  {s}│{s}", .{ bo, R, bo, R }) catch "") catch {};
        } else {
            for (self.subagents.items) |sa| {
                const status_icon: []const u8 = switch (sa.status) {
                    .pending => "○",
                    .streaming => "◐",
                    .complete => "✓",
                    .failed => "✗",
                    .truncated => "~",
                };
                const role_name = @tagName(sa.role);
                const line = std.fmt.allocPrint(a, "{s}│{s} {s} {s}: {s}{s}│{s}", .{
                    bo, R, status_icon, sa.id, role_name, bo, R,
                }) catch "";
                lines.append(a, line) catch {};
            }
        }
        lines.append(a, std.fmt.allocPrint(a, "{s}└──────────────────────────────────────┘{s}", .{ bo, R }) catch "") catch {};

        return join.vertical(a, .left, lines.items) catch "";
    }

    fn fitFrame(a: std.mem.Allocator, text: []const u8, width: u16, height: u16) ![]const u8 {
        if (height == 0 or width == 0) return try a.dupe(u8, "");
        var rows = std.ArrayList([]const u8).empty;
        defer rows.deinit(a);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (rows.items.len >= height) break;
            try rows.append(a, line);
        }
        while (rows.items.len < height) try rows.append(a, "");
        const joined = try join.vertical(a, .left, rows.items);
        defer a.free(joined);
        return try enforceWidth(a, joined, width);
    }

    /// Pad or truncate every line of a multi-line string to an exact visual width.
    /// The returned string is always a fresh allocation that the caller must free.
    fn enforceWidth(a: std.mem.Allocator, text: []const u8, target: u16) ![]const u8 {
        var result = std.ArrayList(u8).empty;
        defer result.deinit(a);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try result.appendSlice(a, "\n");
            first = false;
            const line_w = zz.layout.measure.width(line);
            if (line_w > target) {
                const trunc = try zz.layout.measure.truncate(a, line, target);
                defer a.free(trunc);
                try result.appendSlice(a, trunc);
            } else {
                try result.appendSlice(a, line);
                var p = line_w;
                while (p < target) : (p += 1) { try result.appendSlice(a, " "); }
            }
        }
        return result.toOwnedSlice(a);
    }

    /// Return the last `target_h` lines across the concatenated `texts`,
    /// shifted up by `scroll_offset` lines from the bottom. Pads with blank
    /// lines at the bottom so the result always contains exactly `target_h`
    /// lines. Multiple slices are treated as one continuous stream of text
    /// (so callers can pass a cached history prefix and a fresh tail without
    /// copying them into a combined buffer first).
    fn lineIsBlank(line: []const u8) bool {
        var i: usize = 0;
        while (i < line.len) {
            if (line[i] == 0x1b) {
                i += 1;
                if (i < line.len and line[i] == '[') {
                    i += 1;
                    while (i < line.len and !((line[i] >= 'A' and line[i] <= 'Z') or (line[i] >= 'a' and line[i] <= 'z'))) i += 1;
                    if (i < line.len) i += 1;
                }
                continue;
            }
            if (line[i] != ' ' and line[i] != '\t') return false;
            i += 1;
        }
        return true;
    }

    /// Move a short block into the vertical middle of `height` rows.
    /// Returns `text` unchanged when the block already fills the frame.
    fn centerShortBlock(a: std.mem.Allocator, text: []const u8, height: u16) ![]const u8 {
        if (height == 0 or text.len == 0) return text;
        var rows = std.ArrayList([]const u8).empty;
        defer rows.deinit(a);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| try rows.append(a, line);
        var begin: usize = 0;
        var end = rows.items.len;
        while (begin < end and lineIsBlank(rows.items[begin])) begin += 1;
        while (end > begin and lineIsBlank(rows.items[end - 1])) end -= 1;
        const content_n = end - begin;
        if (content_n == 0 or content_n >= height) return text;
        const top: usize = (height - content_n) / 2;
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(a);
        var row: usize = 0;
        while (row < height) : (row += 1) {
            if (row > 0) try buf.append(a, '\n');
            if (row >= top and row < top + content_n) {
                try buf.appendSlice(a, rows.items[begin + (row - top)]);
            }
        }
        return try buf.toOwnedSlice(a);
    }

    fn clipFromBottom(a: std.mem.Allocator, texts: []const []const u8, target_h: u16, scroll_offset: u16) ![]const u8 {
        if (target_h == 0) return try a.dupe(u8, "");
        var list = std.ArrayList([]const u8).empty;
        defer list.deinit(a);
        for (texts) |t| {
            const trimmed = std.mem.trimEnd(u8, t, "\n");
            var it = std.mem.splitScalar(u8, trimmed, '\n');
            while (it.next()) |line| try list.append(a, line);
        }

        const total = list.items.len;
        const th = @min(total, @as(usize, target_h));
        const max_offset = if (total > target_h) total - target_h else 0;
        const offset = @min(scroll_offset, max_offset);
        const end = total - offset;
        const start = if (end > th) end - th else 0;

        var result = std.ArrayList(u8).empty;
        defer result.deinit(a);
        for (start..end) |i| {
            if (i > start) try result.appendSlice(a, "\n");
            try result.appendSlice(a, list.items[i]);
        }
        var visible: usize = end - start;
        while (visible < target_h) : (visible += 1) {
            try result.appendSlice(a, "\n");
        }
        return result.toOwnedSlice(a);
    }

    /// Return the first `max_width` display columns of `str`, preserving any
    /// ANSI escape sequences that appear before the cut-off point. Wide chars
    /// are not split. No ellipsis is added.
    fn ansiClip(a: std.mem.Allocator, str: []const u8, max_width: usize) ![]const u8 {
        if (max_width == 0) return try a.dupe(u8, "");
        var result = std.ArrayList(u8).empty;
        defer result.deinit(a);
        var w: usize = 0;
        var i: usize = 0;
        while (i < str.len and w < max_width) {
            const c = str[i];
            if (c == 0x1b) {
                const start = i;
                i += 1;
                if (i < str.len and str[i] == '[') {
                    i += 1;
                    while (i < str.len and !((str[i] >= 'A' and str[i] <= 'Z') or (str[i] >= 'a' and str[i] <= 'z'))) {
                        i += 1;
                    }
                    if (i < str.len) i += 1;
                } else if (i < str.len) {
                    i += 1;
                }
                try result.appendSlice(a, str[start..i]);
                continue;
            }
            const byte_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (i + byte_len > str.len) {
                try result.appendSlice(a, str[i..]);
                break;
            }
            const cp = std.unicode.utf8Decode(str[i..][0..byte_len]) catch {
                try result.appendSlice(a, str[i..i + 1]);
                w += 1;
                i += 1;
                continue;
            };
            const cw = zz.unicode.charWidth(cp);
            if (w + cw > max_width) break;
            try result.appendSlice(a, str[i..i + byte_len]);
            w += cw;
            i += byte_len;
        }
        return result.toOwnedSlice(a);
    }

    /// Compute the visual width of a string, ignoring ANSI escape sequences and
    /// counting wide CJK characters as two columns.
    fn displayWidth(str: []const u8) usize {
        var w: usize = 0;
        var i: usize = 0;
        while (i < str.len) {
            const c = str[i];
            if (c == 0x1b) {
                i += 1;
                if (i < str.len and str[i] == '[') {
                    i += 1;
                    while (i < str.len and !((str[i] >= 'A' and str[i] <= 'Z') or (str[i] >= 'a' and str[i] <= 'z'))) {
                        i += 1;
                    }
                    if (i < str.len) i += 1;
                } else if (i < str.len) {
                    i += 1;
                }
                continue;
            }
            const byte_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (i + byte_len > str.len) {
                w += 1;
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(str[i..][0..byte_len]) catch {
                w += 1;
                i += 1;
                continue;
            };
            w += zz.unicode.charWidth(cp);
            i += byte_len;
        }
        return w;
    }

    /// ANSI-aware overlay: places `content` onto `base` at (x, y), preserving
    /// escape sequences in both layers. Unlike zz.place.overlay, this does not
    /// corrupt ANSI codes by indexing into their byte sequences.
    fn ansiOverlay(a: std.mem.Allocator, base: []const u8, content: []const u8, x: usize, y: usize) ![]const u8 {
        const base_w = zz.layout.measure.maxLineWidth(base);
        const base_h = zz.layout.measure.height(base);
        const content_w = zz.layout.measure.maxLineWidth(content);
        const content_h = zz.layout.measure.height(content);

        var base_lines = std.ArrayList([]const u8).empty;
        defer base_lines.deinit(a);
        var base_iter = std.mem.splitScalar(u8, base, '\n');
        while (base_iter.next()) |line| try base_lines.append(a, line);

        var content_lines = std.ArrayList([]const u8).empty;
        defer content_lines.deinit(a);
        var content_iter = std.mem.splitScalar(u8, content, '\n');
        while (content_iter.next()) |line| try content_lines.append(a, line);

        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(a);

        var row: usize = 0;
        while (row < base_h) : (row += 1) {
            if (row > 0) try result.appendSlice(a, "\n");
            const base_line = if (row < base_lines.items.len) base_lines.items[row] else "";
            if (row < y or row >= y + content_h or content_lines.items.len == 0) {
                try result.appendSlice(a, base_line);
                continue;
            }
            const content_row = row - y;
            const content_line = if (content_row < content_lines.items.len) content_lines.items[content_row] else "";
            const content_line_w = zz.layout.measure.width(content_line);
            var overlay_w = if (content_line_w > content_w) content_line_w else content_w;
            const max_overlay_w = if (x < base_w) base_w - x else 0;
            if (overlay_w > max_overlay_w) overlay_w = max_overlay_w;

            // Prefix: base columns [0, x)
            const prefix = try ansiClip(a, base_line, x);
            defer a.free(prefix);
            // Suffix: base columns [x + overlay_w, base_w)
            const up_to_overlay_end = try ansiClip(a, base_line, x + overlay_w);
            defer a.free(up_to_overlay_end);
            const suffix = base_line[up_to_overlay_end.len..];

            // Pad content to the overlay width
            const padded_content = if (overlay_w > 0)
                try zz.layout.measure.padRight(a, content_line, overlay_w)
            else
                try a.dupe(u8, "");
            defer a.free(padded_content);

            try result.appendSlice(a, prefix);
            try result.appendSlice(a, R); // reset before overlay
            try result.appendSlice(a, padded_content);
            try result.appendSlice(a, R); // reset after overlay
            try result.appendSlice(a, suffix);

            // Ensure the output line visually matches base_w
            const out_w = zz.layout.measure.width(prefix) + overlay_w + zz.layout.measure.width(suffix);
            if (out_w < base_w) {
                var p = out_w;
                while (p < base_w) : (p += 1) try result.appendSlice(a, " ");
            }
        }

        return result.toOwnedSlice(a);
    }

    fn renderPicker(
        self: *const App,
        a: std.mem.Allocator,
        w: u16,
        h: u16,
        title: []const u8,
        picker: *const zz.components.List([]const u8),
    ) []const u8 {
        _ = self;
        const list_view = picker.view(a) catch "";
        const body = std.fmt.allocPrint(a, "{s}\n\n{s}\n\n[↑/↓] choose  [Enter] select  [Esc] cancel", .{
            title, list_view,
        }) catch "";
        var style = zz.Style{};
        style = style.borderAll(.rounded);
        style = style.width(@min(60, w -| 4));
        style = style.paddingAll(1);
        const boxed = style.render(a, body) catch "";
        return zz.place.place(a, w, h, .center, .middle, boxed) catch "";
    }

    fn appendIntFn(out: *std.ArrayList(u8), a: std.mem.Allocator, val: anytype) void {
        if (std.fmt.allocPrint(a, "{d}", .{val})) |s| {
            out.appendSlice(a, s) catch {};
        } else |_| {}
    }

    fn appendFmtFn(out: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
        if (std.fmt.allocPrint(a, fmt, args)) |s| {
            out.appendSlice(a, s) catch {};
        } else |_| {}
    }

    fn ansiVisibleLen(text: []const u8) usize {
        var len: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
                i += 2;
                while (i < text.len and text[i] != 'm') : (i += 1) {}
                i += 1;
            } else {
                len += 1;
                i += 1;
            }
        }
        return len;
    }

};

fn localClock(buf: *[5]u8) []const u8 {
    if (comptime @import("builtin").os.tag == .windows) return "--:--";
    return localClockPosix(buf);
}

fn localClockPosix(buf: *[5]u8) []const u8 {
    const Tm = extern struct {
        tm_sec: c_int,
        tm_min: c_int,
        tm_hour: c_int,
        tm_mday: c_int,
        tm_mon: c_int,
        tm_year: c_int,
        tm_wday: c_int,
        tm_yday: c_int,
        tm_isdst: c_int,
        tm_gmtoff: c_long,
        tm_zone: ?[*:0]const u8,
    };
    const libc = struct {
        extern "c" fn time(tloc: ?*std.c.time_t) std.c.time_t;
        extern "c" fn localtime(timer: *const std.c.time_t) ?*Tm;
    };
    var now: std.c.time_t = libc.time(null);
    const tm = libc.localtime(&now) orelse return "--:--";
    const hour: u32 = @intCast(tm.tm_hour);
    const minute: u32 = @intCast(tm.tm_min);
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ hour, minute }) catch "--:--";
}

fn rsiProbe(_: std.mem.Allocator, harness: *const rsi_mod.Harness, goal: []const u8) !rsi_mod.Trajectory {
    var errors: u32 = if (std.mem.startsWith(u8, goal, "fail")) 1 else 0;
    if (errors > 0) {
        for (harness.plan_steps) |step| {
            if (std.mem.eql(u8, step, rsi_mod.verify_step)) errors = 0;
        }
        if (std.mem.indexOf(u8, harness.system_prompt, rsi_mod.evidence_clause) != null) errors = 0;
    }
    return .{
        .version = harness.version,
        .goal = goal,
        .trace = goal,
        .error_count = errors,
        .duration_ms = 1,
    };
}

const BgJob = struct {
    io: std.Io,
    api_key: []u8,
    model: []u8,
    endpoint: []u8,
    user_prompt: []u8,
    system_prompt: []const u8,
    ready: *std.atomic.Value(bool),
    slot: *?[]u8,
    id_slot: *?[]u8,
    busy: *std.atomic.Value(bool),
    publish_failure: bool,
    id_copy: ?[]u8,
};

fn modelJobThread(job: *BgJob) void {
    const page = std.heap.page_allocator;
    var published = false;
    defer {
        page.free(job.api_key);
        page.free(job.model);
        page.free(job.endpoint);
        page.free(job.user_prompt);
        if (!published) if (job.id_copy) |id| page.free(id);
        job.busy.store(false, .release);
        page.destroy(job);
    }

    var client = stream_client_mod.DeepSeekStreamClient.init(page, job.io, null, null);
    client.endpoint = job.endpoint;
    defer client.deinit();
    const empty: []const stream_client_mod.CtxItem = &.{};
    const summary = client.sendMessageSync(job.api_key, job.user_prompt, empty, job.model, CacheDecision.none, job.system_prompt, null) catch null;
    if (summary) |text| {
        job.slot.* = @constCast(text);
    } else if (job.publish_failure) {
        job.slot.* = page.dupe(u8, "Sub-agent request failed.") catch return;
    } else return;
    if (job.id_copy) |id| job.id_slot.* = id;
    published = true;
    job.ready.store(true, .release);
}

pub fn main(init: std.process.Init) !void {
    var program = zz.Program(App).initWithOptions(init.gpa, init.io, init.environ_map, .{
        .mouse = true,
    });
    defer program.deinit();
    try program.run();
}

fn makeTestApp(alloc: std.mem.Allocator) App {
    var app: App = undefined;
    app.messages = .empty;
    app.alloc = alloc;
    app.scroll_offset = 0;
    app.scroll_visual = 0;
    app.auto_scroll = true;
    app.streaming_idx = null;
    app.text_input = zz.components.TextInput.init(alloc);
    app.text_area = blk: {
        var ta = zz.components.TextArea.init(alloc);
        ta.setSize(74, 3);
        ta.placeholder = "Type a message, or / for commands";
        ta.word_wrap = true;
        break :blk ta;
    };
    app.palette = zz.components.CommandPalette.init(alloc) catch unreachable;
    app.palette_open = false;
    for (SlashDispatcher.Dispatcher.commands()) |cmd| {
        app.palette.addCommand(.{
            .id = cmd.id,
            .label = cmd.label,
            .description = cmd.desc,
        }) catch {};
    }
    app.show_thinking = true;
    app.search_active = false;
    app.search_query = .empty;
    app.search_cursor = 0;
    app.help_modal = zz.components.Modal.info("Keybindings", "");
    app.detail_modal = zz.components.Modal.init();
    app.detail_idx = 0;
    app.detail_title_buf = null;
    app.detail_copy_btn_idx = 0;
    app.show_subagents = false;
    app.fleet_collapsed = false;
    app.subagents = .empty;
    app.stream_state = null;
    app.stream_thread = null;
    app.api_key = "";
    app.io = undefined;
    app.session_id = alloc.dupe(u8, "test") catch unreachable;
    app.session_dir = "";
    app.should_quit = false;
    app.turn = 0;
    app.tokens_used = 0;
    app.ctx_max = 64000;
    app.cache_hit_rate = 0;
    app.model = "deepseek-chat";
    app.provider = "deepseek";
    app.provider_mgr = ProviderManager.init(alloc);
    app.i18n = I18nManager.init(.en);
    app.sandbox = null;
    app.subsystems_initialized = false;
    app.ctx_mgr = null;
    app.cache_loop = null;
    app.width = 80;
    app.height = 24;
    app.cursor_visible = true;
    app.anim_tick = 0;
    app.toast = zz.components.Toast.init(alloc);
    app.theme_manager = theme.ThemeManager.init(alloc);
    app.styles = theme.SemanticStyles.fromPalette(app.theme_manager.getPalette());
    app.pending_action = .none;
    app.pending_data = .empty;
    app.model_picker_active = false;
    app.provider_picker_active = false;
    app.sessions_picker_active = false;
    app.model_picker = zz.components.List([]const u8).init(alloc);
    app.provider_picker = zz.components.List([]const u8).init(alloc);
    app.sessions_picker = zz.components.List([]const u8).init(alloc);
    app.confirm_modal = zz.components.Modal.confirm("Confirm", "");
    app.confirm_action = null;
    app.pending_tools = .empty;
    app.tool_result_buf = .empty;
    app.tool_prompt_body = null;
    app.journal = null;
    app.side_git = null;
    app.rsi_engine = null;
    app.rsi_full = null;
    app.scheduler = null;
    app.compact_busy = .init(false);
    app.compact_ready = .init(false);
    app.compact_reply = null;
    app.sub_busy = .init(false);
    app.sub_ready = .init(false);
    app.sub_reply = null;
    app.sub_reply_id = null;
    app.sub_sched_id = 0;
    return app;
}

fn makeTestCtx(alloc: std.mem.Allocator) zz.Context {
    return zz.Context{
        .allocator = alloc,
        .persistent_allocator = alloc,
        .home_dir = "/tmp",
        .io = undefined,
        .width = 80,
        .height = 24,
        .frame = 0,
        .elapsed = 0,
        .delta = 0,
        .true_color = true,
        .color_256 = false,
        .color_profile = .true_color,
        .is_dark_background = true,
        .unicode_width_strategy = .legacy_wcwidth,
        .terminal_mode_2027 = false,
        .kitty_text_sizing = false,
        .theme = zz.theme.Theme.fromPalette(zz.theme.Palette.default_dark),
        ._terminal = null,
    };
}

test "compact notice formats the message threshold" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
    }
    app.messages.append(alloc, .{ .role = .user, .content = "hi", .owns = false }) catch return;
    app.compactContext();
    var found = false;
    for (app.messages.items) |m| {
        try std.testing.expect(std.mem.indexOf(u8, m.content, "{d}") == null);
        if (std.mem.indexOf(u8, m.content, "need >12") != null) found = true;
    }
    try std.testing.expect(found);
}

test "app init has zero messages" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer app.messages.deinit(alloc);
    defer app.text_input.deinit();
    defer app.palette.deinit();
    defer app.toast.deinit();
    defer app.theme_manager.deinit();
    defer app.search_query.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), app.messages.items.len);
}

test "submit adds user message" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Type "hello"
    try app.text_area.setValue("hello");
    app.text_input.cursor = 5;

    // Submit
    app.submit();

    // Should have 2 messages: user + assistant (no API key)
    try std.testing.expectEqual(@as(usize, 2), app.messages.items.len);
    try std.testing.expectEqual(Role.user, app.messages.items[0].role);
    try std.testing.expectEqualStrings("hello", app.messages.items[0].content);
    try std.testing.expectEqual(Role.assistant, app.messages.items[1].role);
    // Input should be cleared
    try std.testing.expectEqual(@as(usize, 0), app.text_input.getValue().len);
    // Turn should increment
    try std.testing.expectEqual(@as(u32, 1), app.turn);
}

test "submit slash command /help" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Type "/help"
    try app.text_area.setValue("/help");
    app.text_input.cursor = 5;

    // Submit
    app.submit();

    // Should open help modal, no messages added
    try std.testing.expect(app.help_modal.isVisible());
    try std.testing.expectEqual(@as(usize, 0), app.messages.items.len);
    // Input should be cleared
    try std.testing.expectEqual(@as(usize, 0), app.text_input.getValue().len);
}

test "submit slash command /clear" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Add a message first
    try app.messages.append(alloc, .{ .role = .user, .content = "old", .owns = false });

    // Type "/clear"
    try app.text_area.setValue("/clear");
    app.text_input.cursor = 6;

    // Submit
    app.submit();

    // Messages should be cleared
    try std.testing.expectEqual(@as(usize, 0), app.messages.items.len);
}

test "submit slash command /exit" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Type "/exit"
    try app.text_area.setValue("/exit");
    app.text_input.cursor = 5;

    // Submit
    app.submit();

    // should_quit should be true
    try std.testing.expect(app.should_quit);
}

test "submit unknown command" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Type "/foobar"
    try app.text_area.setValue("/foobar");
    app.text_input.cursor = 7;

    // Submit
    app.submit();

    // Should have 1 system message: "Unknown command"
    try std.testing.expectEqual(@as(usize, 1), app.messages.items.len);
    try std.testing.expectEqual(Role.system, app.messages.items[0].role);
    try std.testing.expect(std.mem.indexOf(u8, app.messages.items[0].content, "Unknown") != null);
}

test "submit empty input does nothing" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Submit with empty input
    app.submit();

    // Nothing should change
    try std.testing.expectEqual(@as(usize, 0), app.messages.items.len);
    try std.testing.expectEqual(@as(u32, 0), app.turn);
}

test "view produces non-empty output" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Create a mock context
    var ctx = zz.Context{
        .allocator = alloc,
        .persistent_allocator = alloc,
        .home_dir = "/tmp",
        .io = undefined,
        .width = 80,
        .height = 24,
        .frame = 0,
        .elapsed = 0,
        .delta = 0,
        .true_color = true,
        .color_256 = false,
        .color_profile = .true_color,
        .is_dark_background = true,
        .unicode_width_strategy = .legacy_wcwidth,
        .terminal_mode_2027 = false,
        .kitty_text_sizing = false,
        .theme = zz.theme.Theme.fromPalette(zz.theme.Palette.default_dark),
        ._terminal = null,
    };

    // View with no messages
    const output = app.view(&ctx);
    try std.testing.expect(output.len > 0);

    // View with a message
    try app.messages.append(alloc, .{ .role = .user, .content = "test message", .owns = false });
    const output2 = app.view(&ctx);
    try std.testing.expect(output2.len > 0);
    // Should contain the message text
    try std.testing.expect(std.mem.indexOf(u8, output2, "test message") != null);
}

test "view with help overlay contains keybindings" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| { if (m.owns and m.content.len > 0) alloc.free(m.content); }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }
    app.updateHelpModal();
    app.help_modal.show();
    var ctx = zz.Context{
        .allocator = alloc, .persistent_allocator = alloc, .home_dir = "/tmp",
        .io = undefined, .width = 80, .height = 24, .frame = 0, .elapsed = 0, .delta = 0,
        .true_color = true, .color_256 = false, .color_profile = .true_color,
        .is_dark_background = true, .unicode_width_strategy = .legacy_wcwidth,
        .terminal_mode_2027 = false, .kitty_text_sizing = false, .theme = zz.theme.Theme.fromPalette(zz.theme.Palette.default_dark), ._terminal = null,
    };
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "Keybindings") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Ctrl+C") != null);
}

test "view with palette shows commands" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }
    app.openPalette();
    var ctx = zz.Context{
        .allocator = alloc, .persistent_allocator = alloc, .home_dir = "/tmp",
        .io = undefined, .width = 80, .height = 24, .frame = 0, .elapsed = 0, .delta = 0,
        .true_color = true, .color_256 = false, .color_profile = .true_color,
        .is_dark_background = true, .unicode_width_strategy = .legacy_wcwidth,
        .terminal_mode_2027 = false, .kitty_text_sizing = false, .theme = zz.theme.Theme.fromPalette(zz.theme.Palette.default_dark), ._terminal = null,
    };
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "/help") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Type a command") != null);
}

test "view sidebar contains model and metrics" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }
    var ctx = zz.Context{
        .allocator = alloc, .persistent_allocator = alloc, .home_dir = "/tmp",
        .io = undefined, .width = 80, .height = 24, .frame = 0, .elapsed = 0, .delta = 0,
        .true_color = true, .color_256 = false, .color_profile = .true_color,
        .is_dark_background = true, .unicode_width_strategy = .legacy_wcwidth,
        .terminal_mode_2027 = false, .kitty_text_sizing = false, .theme = zz.theme.Theme.fromPalette(zz.theme.Palette.default_dark), ._terminal = null,
    };
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "deepseek-chat") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "zeepseek") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "turn ") != null);
}

test "view input shows placeholder when empty" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }
    var ctx = zz.Context{
        .allocator = alloc, .persistent_allocator = alloc, .home_dir = "/tmp",
        .io = undefined, .width = 80, .height = 24, .frame = 0, .elapsed = 0, .delta = 0,
        .true_color = true, .color_256 = false, .color_profile = .true_color,
        .is_dark_background = true, .unicode_width_strategy = .legacy_wcwidth,
        .terminal_mode_2027 = false, .kitty_text_sizing = false, .theme = zz.theme.Theme.fromPalette(zz.theme.Palette.default_dark), ._terminal = null,
    };
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "Type a message") != null);
}

test "command palette fuzzy filter finds command" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| { if (m.owns and m.content.len > 0) alloc.free(m.content); }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    app.openPalette();
    const chars = &[_]u8{ 'c', 'l', 'e', 'a' };
    for (chars) |ch| {
        const ev = zz.KeyEvent{ .key = .{ .char = ch }, .modifiers = .{} };
        _ = try app.palette.handleKey(ev);
    }
    const selected = app.palette.selected();
    try std.testing.expect(selected != null);
    try std.testing.expect(std.mem.indexOf(u8, selected.?.label, "/clear") != null);
}

test "submit /provider deepseek sets pending action" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| { if (m.owns and m.content.len > 0) alloc.free(m.content); }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Type "/provider deepseek" and submit
    try app.text_area.setValue("/provider deepseek");
    app.text_input.cursor = 18;
    app.submit();

    // Should have set pending_action
    try std.testing.expectEqual(App.PendingAction.await_api_key, app.pending_action);
    // Should have system message
    try std.testing.expect(app.messages.items.len > 0);
    const last = app.messages.items[app.messages.items.len - 1];
    try std.testing.expectEqual(Role.system, last.role);
    try std.testing.expect(std.mem.indexOf(u8, last.content, "API key") != null);
    // Input should be cleared
    try std.testing.expectEqual(@as(usize, 0), app.text_input.getValue().len);
}

test "pending api key submit saves key" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| { if (m.owns and m.content.len > 0) alloc.free(m.content); }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    // Set up pending action
    app.pending_action = .await_api_key;
    try app.text_area.setValue("sk-test123");
    app.text_input.cursor = 10;
    app.submit();

    // Key should be saved
    try std.testing.expectEqual(App.PendingAction.none, app.pending_action);
    try std.testing.expectEqualStrings("sk-test123", app.api_key);
}


test "text input accepts typed text" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    try app.text_area.setValue("hello");
    app.text_input.cursor = 5;
    try std.testing.expectEqualStrings("hello", app.text_input.getValue());
}

test "notification toast is rendered when set" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    app.setNotification("Hello toast");
    var ctx = makeTestCtx(alloc);
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "Hello toast") != null);
}

test "subagent panel toggle shows subagents" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    app.show_subagents = true;
    var ctx = makeTestCtx(alloc);
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "Sub-Agents") != null);
}

test "theme switch updates current theme id" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    const first = app.theme_manager.current;
    app.cycleTheme();
    try std.testing.expect(app.theme_manager.current != first);
}

test "/model opens model picker" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    app.executeSlashCommand("model", "");
    try std.testing.expect(app.model_picker_active);
}

test "/clear opens confirm modal" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
    }

    app.executeSlashCommand("clear", "");
    try std.testing.expect(app.confirm_modal.isVisible());
    try std.testing.expectEqual(App.ConfirmAction.clear, app.confirm_action.?);
}

test "/sessions with empty catalog stays inactive but is handled" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
        // closeSessionsPicker will be a no-op but the picker's deinit
        // still runs through `App.deinit`.
        app.sessions_picker.deinit();
        app.model_picker.deinit();
        app.provider_picker.deinit();
    }

    // The stub catalog returns no sessions, so the picker should not
    // activate but the command must still complete cleanly.
    app.executeSlashCommand("sessions", "");
    try std.testing.expect(!app.sessions_picker_active);
    try std.testing.expectEqual(@as(usize, 0), app.sessions_picker.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.sessions_picker_owned.items.len);
}

test "showSessionsPicker populates rows from metas and tracks ownership" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
        app.sessions_picker.deinit();
        app.model_picker.deinit();
        app.provider_picker.deinit();
    }

    // Build a hand-rolled metas slice whose strings we own. The picker
    // will dupe them, but the originals still need to be freed by us
    // so we don't leak — this mimics the catalog's ownership contract.
    const metas = [_]session_catalog.SessionMeta{
        .{
            .id = "default",
            .message_count = 7,
            .first_user_prompt = @constCast(alloc.dupe(u8, "hi") catch unreachable),
            .timestamp = 1700000000,
            .path = @constCast(alloc.dupe(u8, "/tmp/default.zsess") catch unreachable),
        },
        .{
            .id = "session-42",
            .message_count = 3,
            .first_user_prompt = @constCast(alloc.dupe(u8, "again") catch unreachable),
            .timestamp = 1700000100,
            .path = @constCast(alloc.dupe(u8, "/tmp/session-42.zsess") catch unreachable),
        },
    };
    defer for (metas) |m| {
        alloc.free(m.first_user_prompt);
        alloc.free(m.path);
    };

    app.showSessionsPicker(&metas);

    try std.testing.expect(app.sessions_picker_active);
    try std.testing.expectEqual(@as(usize, 2), app.sessions_picker.items.items.len);
    // Two owned strings per row (id + title).
    try std.testing.expectEqual(@as(usize, 4), app.sessions_picker_owned.items.len);
    try std.testing.expectEqualStrings("default", app.sessions_picker.items.items[0].value);
    try std.testing.expectEqualStrings(
        "default  (7 msg)  1700000000",
        app.sessions_picker.items.items[0].title,
    );

    // Closing must free every owned string and leave the picker empty.
    app.closeSessionsPicker();
    try std.testing.expect(!app.sessions_picker_active);
    try std.testing.expectEqual(@as(usize, 0), app.sessions_picker.items.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.sessions_picker_owned.items.len);
}

test "closeSessionsPicker is idempotent" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
        app.search_query.deinit(alloc);
        app.pending_data.deinit(alloc);
        app.sessions_picker.deinit();
        app.model_picker.deinit();
        app.provider_picker.deinit();
    }

    // Calling close on an inactive picker must not double-free.
    app.closeSessionsPicker();
    app.closeSessionsPicker();
    try std.testing.expect(!app.sessions_picker_active);
    try std.testing.expectEqual(@as(usize, 0), app.sessions_picker_owned.items.len);
}
