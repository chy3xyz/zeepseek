//! Inline scrollback shell for zeepseek (fx-style interface, replaces full-screen TUI by default).
//!
//! Design principles (stability first):
//! - Conversation streams straight to the terminal's native scrollback. The
//!   terminal handles scrolling, searching, selection, copy, and tmux.
//! - The line editor only ever redraws the CURRENT input line (`\r\x1b[K`).
//! - Streaming network runs on a detached-per-turn worker thread whose lifetime
//!   is joined on normal completion; Esc/Ctrl+C during streaming sets `stop_flag`.
//!   A 3s grace timeout after interruption detaches without freeing shared memory.
//! - Tools and interactive approvals run on the main thread after stream ends.
//! - Terminal color is reset (`\x1b[0m`) after every reasoning block and stream end.

const std = @import("std");
const le = @import("line_editor.zig");
const cs = @import("chat_stream.zig");
const ask_mod = @import("ask.zig");

pub const ToolExecOut = ask_mod.ToolExecOut;

pub const ExecToolFn = *const fn (alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!ToolExecOut;
pub const ReviewFn = *const fn (alloc: std.mem.Allocator, io: std.Io, action_desc: []const u8, evidence: []const u8) anyerror!?[]u8;
pub const CopyFn = *const fn (alloc: std.mem.Allocator, io: std.Io, text: []const u8) anyerror!void;
pub const DoctorFn = *const fn (alloc: std.mem.Allocator, io: std.Io, model: []const u8, endpoint: []const u8) anyerror![]u8;
pub const SwarmFn = *const fn (alloc: std.mem.Allocator, io: std.Io, args_json: []const u8, perm_mode: []const u8) anyerror![]u8;

pub const Hooks = struct {
    exec_tool_fn: ExecToolFn = ask_mod.defaultExecTool,
    review_fn: ?ReviewFn = null,
    copy_fn: ?CopyFn = null,
    doctor_fn: ?DoctorFn = null,
    swarm_fn: ?SwarmFn = null,
    before_tool_batch: ?*const fn (mode: []const u8) void = null,
    /// Full JSON array of tools for the LLM (built-in + MCP + toolbox + subagent).
    tools_json: ?[]const u8 = null,
};

pub const default_system_prompt =
    \\You are Zeepseek, a concise and helpful coding assistant in a terminal shell.
    \\Use available tools when they help you inspect or modify the project.
    \\After running tools, summarize results clearly and briefly.
;

const Ansi = struct {
    const reset = "\x1b[0m";
    const dim = "\x1b[90m";
    const cyan = "\x1b[36m";
    const green = "\x1b[32m";
    const yellow = "\x1b[33m";
    const red = "\x1b[31m";
    const bold = "\x1b[1m";
};

// Process-lifetime mutex & stdout sink: even an abandoned slow stream can never
// touch freed memory when writing to the terminal.
var g_term_mutex: std.Io.Mutex = .init;
var g_shell_io: std.Io = undefined;
var g_shell_io_set: bool = false;

pub fn setGlobalIo(io: std.Io) void {
    g_shell_io = io;
    g_shell_io_set = true;
}

fn lockOut() void {
    if (g_shell_io_set) g_term_mutex.lockUncancelable(g_shell_io);
}

fn unlockOut() void {
    if (g_shell_io_set) g_term_mutex.unlock(g_shell_io);
}

fn writeRaw(text: []const u8) void {
    if (!g_shell_io_set) return;
    std.Io.File.stdout().writeStreamingAll(g_shell_io, text) catch {};
}

// ─────────────────────────────────────────────────────────────────────────────
// Pure helpers (unit-tested)
// ─────────────────────────────────────────────────────────────────────────────

fn appendJsonEscaped(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    try buf.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(alloc, "\\\""),
            '\\' => try buf.appendSlice(alloc, "\\\\"),
            '\n' => try buf.appendSlice(alloc, "\\n"),
            '\r' => try buf.appendSlice(alloc, "\\r"),
            '\t' => try buf.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20) {
                    const hex = "0123456789abcdef";
                    try buf.appendSlice(alloc, &.{ '\\', 'u', '0', '0', hex[(c >> 4) & 0xF], hex[c & 0xF] });
                } else {
                    try buf.append(alloc, c);
                }
            },
        }
    }
    try buf.append(alloc, '"');
}

pub fn buildTextMessageJson(alloc: std.mem.Allocator, role: []const u8, content: []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, "{\"role\":");
    try appendJsonEscaped(&buf, alloc, role);
    try buf.appendSlice(alloc, ",\"content\":");
    try appendJsonEscaped(&buf, alloc, content);
    try buf.append(alloc, '}');
    return buf.toOwnedSlice(alloc);
}

pub fn buildAssistantToolCallsJson(alloc: std.mem.Allocator, content: []const u8, calls: []const cs.ToolCall) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, "{\"role\":\"assistant\",\"content\":");
    if (content.len > 0) {
        try appendJsonEscaped(&buf, alloc, content);
    } else {
        try buf.appendSlice(alloc, "null");
    }
    try buf.appendSlice(alloc, ",\"tool_calls\":[");
    for (calls, 0..) |tc, i| {
        if (i > 0) try buf.append(alloc, ',');
        try buf.appendSlice(alloc, "{\"id\":");
        try appendJsonEscaped(&buf, alloc, tc.id);
        try buf.appendSlice(alloc, ",\"type\":\"function\",\"function\":{\"name\":");
        try appendJsonEscaped(&buf, alloc, tc.name);
        try buf.appendSlice(alloc, ",\"arguments\":");
        // arguments must be a JSON string containing the tool's raw args JSON.
        try appendJsonEscaped(&buf, alloc, tc.arguments);
        try buf.appendSlice(alloc, "}}");
    }
    try buf.appendSlice(alloc, "]}");
    return buf.toOwnedSlice(alloc);
}

pub fn buildToolMessageJson(alloc: std.mem.Allocator, call_id: []const u8, content: []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    try buf.appendSlice(alloc, "{\"role\":\"tool\",\"tool_call_id\":");
    try appendJsonEscaped(&buf, alloc, call_id);
    try buf.appendSlice(alloc, ",\"content\":");
    try appendJsonEscaped(&buf, alloc, content);
    try buf.append(alloc, '}');
    return buf.toOwnedSlice(alloc);
}

pub fn buildMessagesJson(alloc: std.mem.Allocator, messages: []const []const u8) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    try buf.append(alloc, '[');
    for (messages, 0..) |m, i| {
        if (i > 0) try buf.append(alloc, ',');
        try buf.appendSlice(alloc, m);
    }
    try buf.append(alloc, ']');
    return buf.toOwnedSlice(alloc);
}

pub const SlashCmd = union(enum) {
    not_slash,
    help,
    quit,
    clear,
    new_session,
    toggle_thinking,
    status,
    compact,
    copy,
    doctor,
    model: []const u8,
    apikey: []const u8,
    save: []const u8,
    load: []const u8,
    permissions: []const u8,
    swarm: []const u8,
    unknown: []const u8,
};

pub fn parseSlashCommand(input: []const u8) SlashCmd {
    const trimmed = std.mem.trim(u8, input, " \t\n");
    if (!std.mem.startsWith(u8, trimmed, "/")) return .not_slash;
    const body = trimmed[1..];
    var parts = std.mem.tokenizeAny(u8, body, " \t");
    const cmd = parts.next() orelse return .{ .unknown = "" };
    const rest: []const u8 = if (parts.next()) |first| blk: {
        // Gather remaining after first token as well so multi-word args work.
        const first_pos = std.mem.indexOf(u8, body, first).?;
        break :blk std.mem.trim(u8, body[first_pos..], " \t");
    } else "";

    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "h") or std.mem.eql(u8, cmd, "?")) return .help;
    if (std.mem.eql(u8, cmd, "exit") or std.mem.eql(u8, cmd, "quit")) return .quit;
    if (std.mem.eql(u8, cmd, "clear")) return .clear;
    if (std.mem.eql(u8, cmd, "new")) return .new_session;
    if (std.mem.eql(u8, cmd, "think") or std.mem.eql(u8, cmd, "thinking")) return .toggle_thinking;
    if (std.mem.eql(u8, cmd, "status")) return .status;
    if (std.mem.eql(u8, cmd, "compact")) return .compact;
    if (std.mem.eql(u8, cmd, "copy")) return .copy;
    if (std.mem.eql(u8, cmd, "doctor")) return .doctor;
    if (std.mem.eql(u8, cmd, "model")) return .{ .model = rest };
    if (std.mem.eql(u8, cmd, "apikey") or std.mem.eql(u8, cmd, "key")) return .{ .apikey = rest };
    if (std.mem.eql(u8, cmd, "save")) return .{ .save = rest };
    if (std.mem.eql(u8, cmd, "load")) return .{ .load = rest };
    if (std.mem.eql(u8, cmd, "permissions")) return .{ .permissions = rest };
    if (std.mem.eql(u8, cmd, "swarm")) return .{ .swarm = rest };
    return .{ .unknown = cmd };
}

pub fn formatToolSummary(alloc: std.mem.Allocator, name: []const u8, args_json: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch {
        return std.fmt.allocPrint(alloc, "{s}({s})", .{ name, args_json[0..@min(args_json.len, 100)] });
    };
    defer parsed.deinit();
    if (parsed.value != .object) return alloc.dupe(u8, name);
    const obj = parsed.value.object;
    const keys = [_][]const u8{ "command", "path", "pattern", "query", "url", "task", "name" };
    for (keys) |k| {
        if (obj.get(k)) |v| {
            if (v == .string) {
                const single_line = std.mem.trim(u8, v.string, " \t\n");
                // Find first line for compactness
                const first_line = if (std.mem.indexOfScalar(u8, single_line, '\n')) |nl| single_line[0..nl] else single_line;
                if (first_line.len <= 100) return std.fmt.allocPrint(alloc, "{s}  {s}", .{ name, first_line });
                return std.fmt.allocPrint(alloc, "{s}  {s}…", .{ name, first_line[0..100] });
            }
        }
    }
    return alloc.dupe(u8, name);
}

pub fn compactPreview(alloc: std.mem.Allocator, text: []const u8, max_lines: usize, max_bytes: usize) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var lines: usize = 0;
    var pos: usize = 0;
    var truncated = false;
    while (pos < text.len and lines < max_lines) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..nl];
        if (out.items.len + line.len > max_bytes) {
            const remaining = max_bytes - out.items.len;
            try out.appendSlice(alloc, line[0..@min(line.len, remaining)]);
            truncated = true;
            break;
        }
        if (lines > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, line);
        lines += 1;
        pos = if (nl < text.len) nl + 1 else text.len;
    }
    if (pos < text.len and !truncated) truncated = true;
    if (truncated) try out.appendSlice(alloc, "\n… (更多内容已省略，完整结果已提供给模型)");
    return out.toOwnedSlice(alloc);
}

fn isReadOnlyTool(name: []const u8) bool {
    const names = [_][]const u8{
        "file_read", "glob", "grep", "git_status", "git_log", "git_diff",
        "web_search", "web_scrape", "read_tool_result", "toolbox",
    };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn utf8Trunc(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var i: usize = max_bytes;
    while (i > 0 and (s[i] & 0xC0) == 0x80) i -= 1;
    // s[i] is now the lead byte of the last codepoint; if its full length exceeds max_bytes, drop it.
    const cp_len: usize = if (s[i] < 0x80) 1 else if ((s[i] & 0xE0) == 0xC0) 2 else if ((s[i] & 0xF0) == 0xE0) 3 else 4;
    if (i + cp_len > max_bytes) return s[0..i];
    return s[0..max_bytes];
}

fn isSafeName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    }
    return true;
}

const SlashCommands = [_][]const u8{
    "/help", "/exit", "/clear", "/new", "/model", "/think", "/status",
    "/compact", "/copy", "/doctor", "/apikey", "/save", "/load", "/permissions", "/swarm",
};

// ─────────────────────────────────────────────────────────────────────────────
// Streaming worker (network only — tool execution stays on main thread)
// ─────────────────────────────────────────────────────────────────────────────

const StreamJob = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    api_key: []u8,
    endpoint: []u8,
    model: []u8,
    messages_json: []u8,
    tools_json: []u8,
    show_thinking: bool,

    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    abandoned: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    // Only touched under mutex (in worker during deltas, or main after done/join):
    in_reasoning: bool = false,
    printed_anything: bool = false,
    interrupted: bool = false,

    result: ?cs.StreamResult = null,
    err_name: ?[]u8 = null,

    fn release(job: *StreamJob) void {
        job.alloc.free(job.api_key);
        job.alloc.free(job.endpoint);
        job.alloc.free(job.model);
        job.alloc.free(job.messages_json);
        job.alloc.free(job.tools_json);
        if (job.err_name) |e| job.alloc.free(e);
        if (job.result) |*r| r.deinit(job.alloc);
        job.alloc.destroy(job);
    }
};

fn contentCriticalSection(job: *StreamJob, text: []const u8) void {
    lockOut();
    defer unlockOut();
    if (job.abandoned.load(.acquire)) return;
    if (job.in_reasoning) {
        writeRaw(Ansi.reset ++ "\n");
        job.in_reasoning = false;
    }
    if (!job.printed_anything) {
        writeRaw("\n");
        job.printed_anything = true;
    }
    writeRaw(text);
}

fn reasoningCriticalSection(job: *StreamJob, text: []const u8) void {
    if (!job.show_thinking or text.len == 0) return;
    lockOut();
    defer unlockOut();
    if (job.abandoned.load(.acquire)) return;
    if (!job.in_reasoning) {
        writeRaw(if (job.printed_anything) "\n" ++ Ansi.dim else "\n" ++ Ansi.dim);
        job.in_reasoning = true;
    }
    job.printed_anything = true;
    writeRaw(text);
}

fn streamWorkerMain(job: *StreamJob) void {
    const res = cs.streamChat(job.alloc, job.io, job.api_key, .{
        .endpoint = job.endpoint,
        .model = job.model,
        .messages_json = job.messages_json,
        .tools_json = job.tools_json,
        .max_tokens = 8192,
        .stop_flag = &job.stop_flag,
    }, .{
        .ctx = job,
        .on_content = struct {
            fn f(c: ?*anyopaque, t: []const u8) void {
                contentCriticalSection(@ptrCast(@alignCast(c.?)), t);
            }
        }.f,
        .on_reasoning = struct {
            fn f(c: ?*anyopaque, t: []const u8) void {
                reasoningCriticalSection(@ptrCast(@alignCast(c.?)), t);
            }
        }.f,
    }) catch |err| {
        job.err_name = job.alloc.dupe(u8, @errorName(err)) catch null;
        job.done.store(true, .release);
        return;
    };
    job.result = res;
    job.done.store(true, .release);
}

// ─────────────────────────────────────────────────────────────────────────────
// Shell state and interactive loop
// ─────────────────────────────────────────────────────────────────────────────

pub const Shell = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    hooks: Hooks,
    cwd: []u8,
    home: ?[]u8,

    model: []u8,
    endpoint: []u8,
    api_key: []u8,
    permission_mode: []const u8 = "auto",
    show_thinking: bool = true,
    system_prompt: []u8,
    session_id: []u8,

    messages: std.ArrayList([]u8) = .empty,
    turns: usize = 0,
    usage_in: ?u64 = null,
    usage_out: ?u64 = null,
    last_reply: ?[]u8 = null,
    session_allowed: std.ArrayList([]u8) = .empty, // session-scoped auto-allowed tool names
    queued_keys: std.ArrayList(le.Key) = .empty, // type-ahead keys captured during streaming
    queued_key_idx: usize = 0,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, hooks: Hooks, opts: struct {
        model: []const u8 = "deepseek-chat",
        endpoint: []const u8 = "https://api.deepseek.com",
        permission_mode: []const u8 = "auto",
        extra_instructions: []const u8 = "",
    }) !Shell {
        const cwd_z: [:0]u8 = std.process.currentPathAlloc(io, alloc) catch try alloc.dupeSentinel(u8, ".", 0);
        defer alloc.free(cwd_z);
        var home_owned: ?[]u8 = null;
        if (std.c.getenv("HOME")) |h| {
            const hs = std.mem.span(h);
            if (hs.len > 0) home_owned = try alloc.dupe(u8, hs);
        }
        const model = try alloc.dupe(u8, opts.model);
        errdefer alloc.free(model);
        const endpoint = try alloc.dupe(u8, opts.endpoint);
        errdefer alloc.free(endpoint);

        var api_key: []u8 = undefined;
        if (std.c.getenv("DEEPSEEK_API_KEY")) |kp| {
            api_key = try alloc.dupe(u8, std.mem.span(kp));
        } else if (home_owned) |hm| {
            const p = try std.fmt.allocPrint(alloc, "{s}/.zeepseek/apikey", .{hm});
            defer alloc.free(p);
            if (std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(64 * 1024))) |raw| {
                const t = std.mem.trim(u8, raw, " \t\n");
                if (t.len > 0) {
                    api_key = try alloc.dupe(u8, t);
                    alloc.free(raw);
                } else {
                    api_key = raw; // empty owned slice, freed on deinit
                }
            } else |_| {
                api_key = try alloc.dupe(u8, "");
            }
        } else {
            api_key = try alloc.dupe(u8, "");
        }
        errdefer alloc.free(api_key);

        const sys_prompt = if (opts.extra_instructions.len > 0)
            try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ default_system_prompt, opts.extra_instructions })
        else
            try alloc.dupe(u8, default_system_prompt);

        const now_ns = std.Io.Clock.real.now(io).nanoseconds;
        const session_id = try std.fmt.allocPrint(alloc, "{d}", .{@divTrunc(now_ns, std.time.ns_per_ms)});

        return .{
            .alloc = alloc,
            .io = io,
            .hooks = hooks,
            .cwd = try alloc.dupe(u8, cwd_z),
            .home = home_owned,
            .model = model,
            .endpoint = endpoint,
            .api_key = api_key,
            .permission_mode = normalizePerm(opts.permission_mode),
            .system_prompt = sys_prompt,
            .session_id = session_id,
        };
    }

    pub fn deinit(self: *Shell) void {
        for (self.messages.items) |m| self.alloc.free(m);
        self.messages.deinit(self.alloc);
        for (self.session_allowed.items) |s| self.alloc.free(s);
        self.session_allowed.deinit(self.alloc);
        self.queued_keys.deinit(self.alloc);
        self.alloc.free(self.cwd);
            if (self.home) |h| self.alloc.free(h);
        self.alloc.free(self.model);
        self.alloc.free(self.endpoint);
        self.alloc.free(self.api_key);
        self.alloc.free(self.system_prompt);
        self.alloc.free(self.session_id);
        if (self.last_reply) |r| self.alloc.free(r);
    }

    fn normalizePerm(mode: []const u8) []const u8 {
        if (std.mem.eql(u8, mode, "full-access") or std.mem.eql(u8, mode, "yolo")) return "full-access";
        if (std.mem.eql(u8, mode, "ask")) return "ask";
        return "auto";
    }

    fn addMessage(self: *Shell, m_json: []u8) !void {
        try self.messages.append(self.alloc, m_json);
    }

    fn resetConversation(self: *Shell) void {
        for (self.messages.items) |m| self.alloc.free(m);
        self.messages.clearRetainingCapacity();
    }

    fn sessionsDir(self: *Shell) ![]u8 {
        const home = self.home orelse return error.NoHome;
        return std.fmt.allocPrint(self.alloc, "{s}/.zeepseek/inline_sessions", .{home});
    }

    fn saveSession(self: *Shell, name: ?[]const u8) !void {
        const dir = try self.sessionsDir();
        defer self.alloc.free(dir);
        std.Io.Dir.cwd().createDirPath(self.io, dir) catch return;
        const id = if (name) |n| blk: {
            if (!isSafeName(n)) return error.InvalidSessionName;
            break :blk n;
        } else self.session_id;
        const path = try std.fmt.allocPrint(self.alloc, "{s}/{s}.json", .{ dir, id });
        defer self.alloc.free(path);

        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.alloc);
        try buf.appendSlice(self.alloc, "{\"version\":1,\"model\":");
        try appendJsonEscaped(&buf, self.alloc, self.model);
        try buf.appendSlice(self.alloc, ",\"messages\":[");
        for (self.messages.items, 0..) |m, i| {
            if (i > 0) try buf.append(self.alloc, ',');
            try buf.appendSlice(self.alloc, m);
        }
        try buf.appendSlice(self.alloc, "]}");
        try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = buf.items });
    }

    fn loadSessionFrom(self: *Shell, name: []const u8) !usize {
        const dir = try self.sessionsDir();
        defer self.alloc.free(dir);
        var id_owned: ?[]u8 = null;
        defer if (id_owned) |io| self.alloc.free(io);
        var target: []const u8 = name;
        if (name.len == 0 or std.mem.eql(u8, name, "last")) {
            const names = try listSessionIds(self.alloc, self.io, dir);
            defer {
                for (names) |n| self.alloc.free(n);
                self.alloc.free(names);
            }
            if (names.len == 0) return error.NoSavedSession;
            target = names[names.len - 1]; // copy below before defer frees
            id_owned = try self.alloc.dupe(u8, target);
            target = id_owned.?;
        } else if (!isSafeName(name)) {
            return error.InvalidSessionName;
        }
        const path = try std.fmt.allocPrint(self.alloc, "{s}/{s}.json", .{ dir, target });
        defer self.alloc.free(path);
        const raw = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(16 * 1024 * 1024));
        defer self.alloc.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, raw, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSessionFile;
        const mv = parsed.value.object.get("messages") orelse return error.InvalidSessionFile;
        if (mv != .array) return error.InvalidSessionFile;
        var new_list = std.ArrayList([]u8).empty;
        errdefer {
            for (new_list.items) |m| self.alloc.free(m);
            new_list.deinit(self.alloc);
        }
        for (mv.array.items) |item| {
            const s = try std.json.Stringify.valueAlloc(self.alloc, item, .{});
            try new_list.append(self.alloc, s);
        }
        if (parsed.value.object.get("model")) |m| {
            if (m == .string and m.string.len > 0) {
                const nm = try self.alloc.dupe(u8, m.string);
                self.alloc.free(self.model);
                self.model = nm;
            }
        }
        self.resetConversation();
        self.messages = new_list;
        return self.messages.items.len;
    }

    fn isSessionAllowed(self: *const Shell, name: []const u8) bool {
        for (self.session_allowed.items) |allowed| {
            if (std.mem.eql(u8, allowed, name)) return true;
        }
        return false;
    }

    fn addSessionAllow(self: *Shell, name: []const u8) void {
        if (self.isSessionAllowed(name)) return;
        const copy = self.alloc.dupe(u8, name) catch return;
        self.session_allowed.append(self.alloc, copy) catch self.alloc.free(copy);
    }

    /// Decide whether a tool call needs interactive confirmation, model review, or runs directly.
    /// Returns enum decision for testability.
    pub const GateDecision = enum { run, confirm, review, deny };

    pub fn gateTool(self: *const Shell, name: []const u8) GateDecision {
        if (std.mem.eql(u8, self.permission_mode, "full-access")) return .run;
        if (self.isSessionAllowed(name)) return .run;
        if (isReadOnlyTool(name)) return .run;
        if (std.mem.eql(u8, self.permission_mode, "ask")) return .confirm;
        return .review; // auto: safety review (or deny if review unavailable)
    }

    fn listSessionIds(alloc: std.mem.Allocator, io: std.Io, dir: []const u8) ![][]u8 {
        var list = std.ArrayList([]u8).empty;
        errdefer {
            for (list.items) |s| alloc.free(s);
            list.deinit(alloc);
        }
        var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return list.toOwnedSlice(alloc);
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
            const base = entry.name[0 .. entry.name.len - 5];
            if (!isSafeName(base)) continue;
            try list.append(alloc, try alloc.dupe(u8, base));
        }
        // Lexicographic sort ascending so last is greatest timestamp id
        std.mem.sort([]u8, list.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        return list.toOwnedSlice(alloc);
    }

    /// Main interactive entry point.
    pub fn runInteractive(self: *Shell, resume_last: bool) !u8 {
        if (self.api_key.len == 0) {
            writeRaw(Ansi.yellow ++ "提示：尚未设置 API key。用 `/apikey sk-...` 设置，或导出环境变量 DEEPSEEK_API_KEY。\n" ++ Ansi.reset);
        }
        if (resume_last) {
            if (self.loadSessionFrom("last")) |count| {
                const msg = try std.fmt.allocPrint(self.alloc, "已恢复上次会话（{d} 条消息）。\n", .{count});
                defer self.alloc.free(msg);
                lockOut();
                writeRaw(Ansi.dim);
                writeRaw(msg);
                writeRaw(Ansi.reset ++ "\n");
                unlockOut();
            } else |_| {
                writeRaw(Ansi.dim ++ "没有找到可恢复的会话，已开始新会话。\n" ++ Ansi.reset);
            }
        }

        var banner = std.ArrayList(u8).empty;
        defer banner.deinit(self.alloc);
        try banner.appendSlice(self.alloc, "\n" ++ Ansi.bold ++ Ansi.cyan ++ "Zeepseek" ++ Ansi.reset ++ " — inline 终端会话\n");
        const b2 = try std.fmt.allocPrint(self.alloc,
            "{s}model:{s} {s}{s}  {s}permissions:{s} {s}{s}\n{s}输入消息回车发送 · /help 查看命令 · Alt+Enter 换行 · 流式中按 Esc 中断 · Ctrl+D 退出{s}\n\n",
            .{ Ansi.dim, Ansi.reset, self.model, Ansi.reset, Ansi.dim, Ansi.reset, self.permission_mode, Ansi.reset, Ansi.dim, Ansi.reset });
        defer self.alloc.free(b2);
        try banner.appendSlice(self.alloc, b2);
        writeRaw(banner.items);

        var editor = le.Editor.init(self.alloc, Ansi.cyan ++ "› " ++ Ansi.reset);
        defer editor.deinit();
        var pending_prefix = std.ArrayList(u8).empty;
        defer pending_prefix.deinit(self.alloc);

        var raw = le.RawMode.enable() catch |err| switch (err) {
            error.NotATerminal => return self.runNonInteractive(),
            else => return err,
        };
        defer raw.restore();

        var last_ctrl_c_ns: i128 = 0;

        while (true) {
            const prompt = if (pending_prefix.items.len > 0) Ansi.cyan ++ "… " ++ Ansi.reset else Ansi.cyan ++ "› " ++ Ansi.reset;
            editor.setPrompt(prompt);
            const rendered = try le.renderLine(self.alloc, prompt, editor.text(), editor.cursor);
            defer self.alloc.free(rendered);
            writeRaw(rendered);

            var maybe_key: ?le.Key = null;
            if (self.queued_key_idx < self.queued_keys.items.len) {
                maybe_key = self.queued_keys.items[self.queued_key_idx];
                self.queued_key_idx += 1;
                if (self.queued_key_idx >= self.queued_keys.items.len) {
                    self.queued_keys.clearRetainingCapacity();
                    self.queued_key_idx = 0;
                }
            } else {
                maybe_key = le.readKeyPosix(25) catch null;
            }
            const key = maybe_key orelse {
                // If Ctrl+C idle or editor untouched, EOF detection is handled by raw read timeout
                continue;
            };

            switch (editor.apply(key)) {
                .submit => {
                    var full = std.ArrayList(u8).empty;
                    defer full.deinit(self.alloc);
                    try full.appendSlice(self.alloc, pending_prefix.items);
                    try full.appendSlice(self.alloc, editor.text());
                    const trimmed = std.mem.trim(u8, full.items, " \t\n");
                    if (trimmed.len == 0) {
                        editor.clear();
                        pending_prefix.clearRetainingCapacity();
                        continue;
                    }
                    try editor.pushHistory(trimmed);
                    editor.clear();
                    pending_prefix.clearRetainingCapacity();
                    // Commit submitted prompt to scrollback cleanly:
                    writeRaw("\r\x1b[K" ++ Ansi.cyan ++ "› " ++ Ansi.reset ++ "");
                    // Print full text in a simple plain line (replace newlines with newline + indent)
                    for (trimmed) |c| {
                        if (c == '\n') writeRaw("\n  ") else {
                            const one = [1]u8{c};
                            writeRaw(&one);
                        }
                    }
                    writeRaw("\n");
                    const should_quit = self.handleInput(trimmed);
                    if (should_quit) {
                        writeRaw(Ansi.dim ++ "再见！\n" ++ Ansi.reset);
                        return 0;
                    }
                },
                .newline => {
                    try pending_prefix.appendSlice(self.alloc, editor.text());
                    try pending_prefix.append(self.alloc, '\n');
                    editor.clear();
                    writeRaw("\r\x1b[K" ++ Ansi.dim ++ "  ↳\n" ++ Ansi.reset);
                },
                .interrupt => {
                    const now_ns = std.Io.Clock.real.now(self.io).nanoseconds;
                    const dt_ms = @divTrunc(now_ns - last_ctrl_c_ns, std.time.ns_per_ms);
                    last_ctrl_c_ns = now_ns;
                    if (editor.text().len == 0 and pending_prefix.items.len == 0 and dt_ms < 1500) {
                        raw.restore();
                        writeRaw("\n" ++ Ansi.dim ++ "再见！\n" ++ Ansi.reset);
                        return 0;
                    }
                    writeRaw("\n" ++ Ansi.dim ++ "^C（再次按 Ctrl+C 退出，或输入 /exit）" ++ Ansi.reset ++ "\n");
                    editor.clear();
                    pending_prefix.clearRetainingCapacity();
                },
                .eof => {
                    raw.restore();
                    writeRaw("\n" ++ Ansi.dim ++ "再见！\n" ++ Ansi.reset);
                    return 0;
                },
                .complete_tab => {
                    const text = editor.text();
                    if (std.mem.startsWith(u8, text, "/") and std.mem.indexOfScalar(u8, text, ' ') == null) {
                        var matches = std.ArrayList([]const u8).empty;
                        defer matches.deinit(self.alloc);
                        for (SlashCommands) |sc| {
                            if (std.mem.startsWith(u8, sc, text)) try matches.append(self.alloc, sc);
                        }
                        if (matches.items.len == 1) {
                            try editor.setText(matches.items[0]);
                        } else if (matches.items.len > 1) {
                            writeRaw("\n");
                            for (matches.items) |m| {
                                writeRaw("  ");
                                writeRaw(m);
                                writeRaw("\n");
                            }
                        }
                    }
                },
                .clear_screen => writeRaw("\x1b[2J\x1b[H"),
                .escape, .redraw_only, .none => {},
            }
        }
    }

    fn handleInput(self: *Shell, input: []const u8) bool {
        switch (parseSlashCommand(input)) {
            .not_slash => {
                self.runTurn(input) catch |err| {
                    const m = std.fmt.allocPrint(self.alloc, Ansi.red ++ "错误：{s}" ++ Ansi.reset ++ "\n", .{@errorName(err)}) catch return false;
                    defer self.alloc.free(m);
                    writeRaw(m);
                };
                return false;
            },
            .quit => return true,
            .help => {
                writeRaw(
                    Ansi.bold ++ "可用命令" ++ Ansi.reset ++ "\n" ++
                    "  /help                 显示帮助\n" ++
                    "  /model [name]         查看或切换模型（如 deepseek-chat, deepseek-reasoner, deepseek-v4-flash）\n" ++
                    "  /think                开关 thinking 思考过程实时显示\n" ++
                    "  /permissions [mode]   查看或切换权限模式：ask / auto / full-access\n" ++
                    "  /compact              压缩历史上下文（旧上下文不删除，已保存到会话文件）\n" ++
                    "  /copy                 复制上一条助手回复到剪贴板\n" ++
                    "  /status               查看模型、token 用量、消息数等状态\n" ++
                    "  /doctor               运行环境与配置健康检查\n" ++
                    "  /save [name]          保存当前会话（不填用默认 id）\n" ++
                    "  /load [name|last]     恢复会话（不填或 last 恢复最近一次）\n" ++
                    "  /clear                清空当前对话上下文（保留屏幕滚动记录）\n" ++
                    "  /new                  开始全新会话\n" ++
                    "  /apikey <key>         设置并保存 API key\n" ++
                    "  /exit 或 /quit        退出（也可按 Ctrl+D）\n\n" ++
                    "快捷键：Enter 发送 · Alt+Enter / Ctrl+J 多行换行 · ↑↓ 历史 · Tab 补全命令 · Esc/Ctrl+C 中断流式\n\n",
                );
                return false;
            },
            .clear => {
                self.resetConversation();
                writeRaw(Ansi.green ++ "✓ 已清空对话上下文（屏幕历史保留，可用终端滚屏回看）" ++ Ansi.reset ++ "\n\n");
                return false;
            },
            .new_session => {
                self.resetConversation();
                self.turns = 0;
                const now_ns = std.Io.Clock.real.now(self.io).nanoseconds;
                const id = std.fmt.allocPrint(self.alloc, "{d}", .{@divTrunc(now_ns, std.time.ns_per_ms)}) catch return false;
                self.alloc.free(self.session_id);
                self.session_id = id;
                writeRaw(Ansi.green ++ "✓ 已开始新会话" ++ Ansi.reset ++ "\n\n");
                return false;
            },
            .toggle_thinking => {
                self.show_thinking = !self.show_thinking;
                writeRaw(if (self.show_thinking) Ansi.green ++ "✓ 已开启 thinking 显示" ++ Ansi.reset ++ "\n\n" else Ansi.yellow ++ "已关闭 thinking 显示" ++ Ansi.reset ++ "\n\n");
                return false;
            },
            .status => {
                const in_s = if (self.usage_in) |u| std.fmt.allocPrint(self.alloc, "{d}", .{u}) catch self.alloc.dupe(u8, "?") catch "?" else self.alloc.dupe(u8, "—") catch "—";
                defer self.alloc.free(in_s);
                const out_s = if (self.usage_out) |u| std.fmt.allocPrint(self.alloc, "{d}", .{u}) catch self.alloc.dupe(u8, "?") catch "?" else self.alloc.dupe(u8, "—") catch "—";
                defer self.alloc.free(out_s);
                const full = std.fmt.allocPrint(self.alloc,
                    "{s}模型{s}        {s}\n{s}权限{s}        {s}（ask=每次确认 / auto=安全审核 / full-access=全部放行）\n{s}thinking{s}     {s}\n{s}对话{s}        {d} 轮 · {d} 条消息\n{s}Tokens{s}      输入 {s} · 输出 {s}\n{s}会话 ID{s}     {s}\n\n",
                    .{ Ansi.dim, Ansi.reset, self.model, Ansi.dim, Ansi.reset, self.permission_mode, Ansi.dim, Ansi.reset, if (self.show_thinking) "开" else "关", Ansi.dim, Ansi.reset, self.turns, self.messages.items.len, Ansi.dim, Ansi.reset, in_s, out_s, Ansi.dim, Ansi.reset, self.session_id }) catch return false;
                defer self.alloc.free(full);
                writeRaw(full);
                return false;
            },
            .compact => {
                self.compactContext();
                return false;
            },
            .copy => {
                const reply = self.last_reply orelse {
                    writeRaw(Ansi.yellow ++ "还没有可复制的回复。" ++ Ansi.reset ++ "\n\n");
                    return false;
                };
                const cfn = self.hooks.copy_fn orelse {
                    writeRaw(Ansi.yellow ++ "剪贴板功能未启用。" ++ Ansi.reset ++ "\n\n");
                    return false;
                };
                if (cfn(self.alloc, self.io, reply)) |_| {
                    writeRaw(Ansi.green ++ "✓ 已复制上一条回复到剪贴板" ++ Ansi.reset ++ "\n\n");
                } else |_| {
                    writeRaw(Ansi.red ++ "复制失败" ++ Ansi.reset ++ "\n\n");
                }
                return false;
            },
            .doctor => {
                const dfn = self.hooks.doctor_fn orelse {
                    writeRaw("doctor 未启用\n\n");
                    return false;
                };
                writeRaw(Ansi.dim ++ "正在运行健康检查…\n" ++ Ansi.reset);
                if (dfn(self.alloc, self.io, self.model, self.endpoint)) |report| {
                    defer self.alloc.free(report);
                    writeRaw(report);
                    writeRaw("\n");
                } else |_| {
                    writeRaw(Ansi.red ++ "健康检查执行失败\n" ++ Ansi.reset);
                }
                return false;
            },
            .model => |mname| {
                if (mname.len == 0) {
                    const m = std.fmt.allocPrint(self.alloc, "当前模型：{s}\n可选模型：deepseek-chat, deepseek-reasoner, deepseek-v4-flash\n用法：/model <name>\n\n", .{self.model}) catch return false;
                    defer self.alloc.free(m);
                    writeRaw(m);
                } else {
                    const nm = self.alloc.dupe(u8, mname) catch return false;
                    self.alloc.free(self.model);
                    self.model = nm;
                    const m = std.fmt.allocPrint(self.alloc, Ansi.green ++ "✓ 模型已切换为 {s}" ++ Ansi.reset ++ "\n\n", .{self.model}) catch return false;
                    defer self.alloc.free(m);
                    writeRaw(m);
                }
                return false;
            },
            .apikey => |key| {
                const k = std.mem.trim(u8, key, " \t\n");
                if (k.len < 8) {
                    writeRaw(Ansi.yellow ++ "用法：/apikey sk-...\n\n" ++ Ansi.reset);
                    return false;
                }
                const dup = self.alloc.dupe(u8, k) catch return false;
                self.alloc.free(self.api_key);
                self.api_key = dup;
                if (self.home) |hm| {
                    const dir = std.fmt.allocPrint(self.alloc, "{s}/.zeepseek", .{hm}) catch return false;
                    defer self.alloc.free(dir);
                    std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
                    const p = std.fmt.allocPrint(self.alloc, "{s}/apikey", .{dir}) catch return false;
                    defer self.alloc.free(p);
                    std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = p, .data = k }) catch {};
                }
                writeRaw(Ansi.green ++ "✓ API key 已设置并保存到 ~/.zeepseek/apikey" ++ Ansi.reset ++ "\n\n");
                return false;
            },
            .save => |sname| {
                self.saveSession(if (sname.len > 0) sname else null) catch {
                    writeRaw(Ansi.red ++ "保存会话失败" ++ Ansi.reset ++ "\n\n");
                    return false;
                };
                writeRaw(Ansi.green ++ "✓ 会话已保存到 ~/.zeepseek/inline_sessions/" ++ Ansi.reset ++ "\n\n");
                return false;
            },
            .load => |lname| {
                const count = self.loadSessionFrom(lname) catch |err| {
                    const m = std.fmt.allocPrint(self.alloc, Ansi.red ++ "加载会话失败：{s}（用 /load last 或 /load <id>）" ++ Ansi.reset ++ "\n\n", .{@errorName(err)}) catch return false;
                    defer self.alloc.free(m);
                    writeRaw(m);
                    return false;
                };
                const m = std.fmt.allocPrint(self.alloc, Ansi.green ++ "✓ 已恢复会话（{d} 条消息，模型 {s}）" ++ Ansi.reset ++ "\n\n", .{ count, self.model }) catch return false;
                defer self.alloc.free(m);
                writeRaw(m);
                return false;
            },
            .swarm => |sargs| {
                const arg = std.mem.trim(u8, sargs, " \t\r\n");
                if (arg.len == 0 or std.mem.eql(u8, arg, "list")) {
                    const sfn = self.hooks.swarm_fn;
                    _ = sfn;
                    writeRaw(Ansi.bold ++ "内置 Swarm 工作流模板" ++ Ansi.reset ++ "\n");
                    writeRaw("  code-review <文件/目录或 diff 范围>   4 个视角并行代码审查 + 汇总去重\n");
                    writeRaw("  research <主题>                       多角度并行调研 + 综合报告\n");
                    writeRaw("  module-audit <模块/目录>              内存/并发/错误处理/测试四线并行审计\n");
                    writeRaw("  feature-design <功能主题>             架构与风险双方案并行设计\n");
                    writeRaw("  quick-scan <目录范围>                 快速只读检查（3 路并行）\n");
                    writeRaw("  batch-audit <文件1,文件2,...>         pipeline 无屏障逐文件两阶段审计 + 汇总\n");
                    writeRaw("  verified-design <功能主题>             多轮会话起草 + 3 评审质量门禁自动返工\n\n");
                    writeRaw("用法：/swarm code-review src/cli\n也可以直接用自然语言让我调用 swarm 工具（支持自定义 parallel/pipeline/verify/human 计划与 run_id 断点续跑）。\n\n");
                    return false;
                }
                // Split template name and rest as scope/topic argument
                var it = std.mem.tokenizeAny(u8, arg, " \t");
                const tname = it.next() orelse "";
                const rest_pos = std.mem.indexOf(u8, arg, tname).?;
                const target = std.mem.trim(u8, arg[rest_pos + tname.len ..], " \t");
                const sfn = self.hooks.swarm_fn orelse {
                    writeRaw(Ansi.yellow ++ "swarm 功能未启用。" ++ Ansi.reset ++ "\n\n");
                    return false;
                };
                // Build JSON args via std.json to safely escape target text
                const VarsObj = struct { scope: []const u8, topic: []const u8 };
                const ArgsObj = struct { template: []const u8, vars: VarsObj };
                const args_json = std.json.Stringify.valueAlloc(self.alloc, ArgsObj{
                    .template = tname,
                    .vars = .{ .scope = target, .topic = target },
                }, .{}) catch return false;
                defer self.alloc.free(args_json);

                writeRaw(Ansi.cyan ++ "▸ 启动 Swarm 工作流：" ++ Ansi.reset);
                writeRaw(tname);
                if (target.len > 0) {
                    writeRaw(" — ");
                    writeRaw(target);
                }
                writeRaw("\n");
                const out = sfn(self.alloc, self.io, args_json, self.permission_mode) catch |err| {
                    const m = std.fmt.allocPrint(self.alloc, Ansi.red ++ "Swarm 执行失败：{s}" ++ Ansi.reset ++ "\n\n", .{@errorName(err)}) catch return false;
                    defer self.alloc.free(m);
                    writeRaw(m);
                    return false;
                };
                defer self.alloc.free(out);
                writeRaw("\n");
                writeRaw(out);
                writeRaw("\n\n");
                // Record final deliverable into conversation context so follow-up questions can reference it
                const note = std.fmt.allocPrint(self.alloc, "用户运行了 Swarm 工作流 {s}，最终汇总报告如下：\n\n{s}", .{ tname, out }) catch return false;
                defer self.alloc.free(note);
                if (buildTextMessageJson(self.alloc, "assistant", note)) |mjson| {
                    self.addMessage(mjson) catch self.alloc.free(mjson);
                } else |_| {}
                return false;
            },
            .permissions => |p| {
                if (p.len == 0) {
                    const m = std.fmt.allocPrint(self.alloc, "当前权限模式：{s}（可选：ask / auto / full-access；用法：/permissions <mode>）\n\n", .{self.permission_mode}) catch return false;
                    defer self.alloc.free(m);
                    writeRaw(m);
                } else {
                    self.permission_mode = normalizePerm(p);
                    const m = std.fmt.allocPrint(self.alloc, Ansi.green ++ "✓ 权限模式已切换为 {s}" ++ Ansi.reset ++ "\n\n", .{self.permission_mode}) catch return false;
                    defer self.alloc.free(m);
                    writeRaw(m);
                }
                return false;
            },
            .unknown => |u| {
                const m = std.fmt.allocPrint(self.alloc, Ansi.yellow ++ "未知命令 /{s}，输入 /help 查看帮助" ++ Ansi.reset ++ "\n\n", .{u}) catch return false;
                defer self.alloc.free(m);
                writeRaw(m);
                return false;
            },
        }
    }

    fn toolsJsonString(self: *Shell) []const u8 {
        return self.hooks.tools_json orelse ask_mod.TOOLS_JSON;
    }

    fn runTurn(self: *Shell, prompt: []const u8) !void {
        if (self.api_key.len == 0) {
            writeRaw(Ansi.red ++ "未设置 API key。请用 /apikey <key> 设置或 export DEEPSEEK_API_KEY=...\n" ++ Ansi.reset ++ "\n");
            return;
        }
        const user_msg = try buildTextMessageJson(self.alloc, "user", prompt);
        try self.addMessage(user_msg);

        var continue_loop = true;
        var tool_rounds: usize = 0;
        while (continue_loop) {
            continue_loop = false;
            if (tool_rounds > 20) {
                writeRaw(Ansi.yellow ++ "\n已达到工具调用轮数上限（20），停止继续调用工具。\n\n" ++ Ansi.reset);
                break;
            }

            const sys_msg = try buildTextMessageJson(self.alloc, "system", self.system_prompt);
            defer self.alloc.free(sys_msg);
            var all = std.ArrayList([]const u8).empty;
            defer all.deinit(self.alloc);
            try all.append(self.alloc, sys_msg);
        for (self.messages.items) |m| try all.append(self.alloc, m);
            const messages_json = try buildMessagesJson(self.alloc, all.items);
            defer self.alloc.free(messages_json);

            // Stream model response
            const job = try self.alloc.create(StreamJob);
            job.* = .{
                .alloc = self.alloc,
                .io = self.io,
                .api_key = try self.alloc.dupe(u8, self.api_key),
                .endpoint = try self.alloc.dupe(u8, self.endpoint),
                .model = try self.alloc.dupe(u8, self.model),
                .messages_json = try self.alloc.dupe(u8, messages_json),
                .tools_json = try self.alloc.dupe(u8, self.toolsJsonString()),
                .show_thinking = self.show_thinking,
            };
            var thread = try std.Thread.spawn(.{}, streamWorkerMain, .{job});
            self.monitorStream(job, &thread) catch {};
            // After monitorStream returns normally, job.done == true and thread has been joined.
            // If monitorStream timed out (abandoned), it returns with job abandoned & detached; job.done false.

            lockOut();
            if (job.in_reasoning) writeRaw(Ansi.reset);
            writeRaw("\n");
            unlockOut();

            var content_copy: []u8 = try self.alloc.dupe(u8, "");
            defer self.alloc.free(content_copy);
            var reasoning_copy: []u8 = try self.alloc.dupe(u8, "");
            defer self.alloc.free(reasoning_copy);
            var tool_calls_copy: []cs.ToolCall = &.{};
            defer {
                for (tool_calls_copy) |*tc| tc.deinit(self.alloc);
                if (tool_calls_copy.len > 0) self.alloc.free(tool_calls_copy);
            }
            var had_error: ?[]u8 = null;
            defer if (had_error) |e| self.alloc.free(e);

            if (job.result) |*res| {
                content_copy = try self.alloc.dupe(u8, res.content);
                self.alloc.free(reasoning_copy);
                reasoning_copy = try self.alloc.dupe(u8, res.reasoning);
                if (res.tool_calls.len > 0) {
                    tool_calls_copy = try self.alloc.alloc(cs.ToolCall, res.tool_calls.len);
                    var filled: usize = 0;
                    errdefer {
                        for (tool_calls_copy[0..filled]) |*tc| tc.deinit(self.alloc);
                    }
                    for (res.tool_calls, 0..) |src, idx| {
                        tool_calls_copy[idx] = .{
                            .id = try self.alloc.dupe(u8, src.id),
                            .name = try self.alloc.dupe(u8, src.name),
                            .arguments = try self.alloc.dupe(u8, src.arguments),
                        };
                        filled += 1;
                    }
                }
                if (res.usage.input_tokens) |u| self.usage_in = (self.usage_in orelse 0) + u;
                if (res.usage.output_tokens) |u| self.usage_out = (self.usage_out orelse 0) + u;
            }
            if (job.err_name) |en| had_error = try self.alloc.dupe(u8, en);
            if (!job.done.load(.acquire)) {
                // Abandoned stream: do NOT touch job memory (worker still owns/runs), clean later by OS exit.
                job.abandoned.store(true, .release);
                writeRaw(Ansi.yellow ++ "网络响应超时未中断，已切换到后台；本次请求结束。\n" ++ Ansi.reset ++ "\n");
                return;
            }
            // job.done is true and monitorStream joined thread -> safe to release job now.
            job.release();

            if (had_error) |he| {
                writeRaw(Ansi.red ++ "模型请求失败：" ++ Ansi.reset);
                writeRaw(he);
                writeRaw("\n\n");
                // Remove trailing user message so user can retry without duplicate prompt? Keep it; user sees error.
                return;
            }

            if (content_copy.len > 0) {
                if (self.last_reply) |old| self.alloc.free(old);
                self.last_reply = try self.alloc.dupe(u8, content_copy);
            }

            if (tool_calls_copy.len > 0) {
                tool_rounds += 1;
                const asst_json = try buildAssistantToolCallsJson(self.alloc, content_copy, tool_calls_copy);
                try self.addMessage(asst_json);
                try self.executeToolBatch(tool_calls_copy);
                continue_loop = true;
            } else {
                if (content_copy.len == 0) {
                    if (job.interrupted) {
                        const m = try buildTextMessageJson(self.alloc, "assistant", "（已中断）");
                        try self.addMessage(m);
                    } else {
                        writeRaw(Ansi.dim ++ "（模型返回了空内容，可重试或换个说法）" ++ Ansi.reset ++ "\n\n");
                    }
                } else {
                    const m = try buildTextMessageJson(self.alloc, "assistant", content_copy);
                    try self.addMessage(m);
                }
                self.turns += 1;
                self.saveSession(null) catch {};
                self.saveSession("latest") catch {};
            }
        }
    }

    /// Monitors stream job from the main thread, watching keyboard for Esc / Ctrl+C.
    /// On normal completion (or stop_flag honored), joins thread and returns.
    /// On hard timeout after stop, marks abandoned, detaches thread, and returns with job.done possibly false.
    fn monitorStream(self: *Shell, job: *StreamJob, thread: *std.Thread) !void {
        var stdin_poll = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        var interrupt_requested_at: ?i128 = null;

        while (!job.done.load(.acquire)) {
            const nready = std.posix.poll(&stdin_poll, 40) catch 0;
            if (nready > 0 and (stdin_poll[0].revents & std.posix.POLL.IN) != 0) {
                const maybe_key = le.readKeyPosix(0) catch null;
                if (maybe_key) |k| {
                    switch (k) {
                        .esc, .ctrl_c => {
                            job.stop_flag.store(true, .release);
                            if (interrupt_requested_at == null) {
                                interrupt_requested_at = std.Io.Clock.real.now(self.io).nanoseconds;
                                lockOut();
                                writeRaw("\n" ++ Ansi.yellow ++ "⚡ 正在中断…" ++ Ansi.reset ++ "\n");
                                unlockOut();
                            }
                        },
                        else => {
                            // Preserve type-ahead input for the next prompt instead of swallowing it.
                            const pending_count = self.queued_keys.items.len - self.queued_key_idx;
                            if (pending_count < 512) {
                                self.queued_keys.append(self.alloc, k) catch {};
                            }
                        },
                    }
                }
            }
            if (interrupt_requested_at) |started_ns| {
                const now_ns = std.Io.Clock.real.now(self.io).nanoseconds;
                const elapsed_ms = @divTrunc(now_ns - started_ns, std.time.ns_per_ms);
                if (elapsed_ms > 3000 and !job.done.load(.acquire)) {
                    job.abandoned.store(true, .release);
                    thread.detach();
                    writeRaw(Ansi.yellow ++ "（连接未及时关闭，已放弃等待）" ++ Ansi.reset ++ "\n");
                    return;
                }
            }
        }
        // done == true: worker is at its last statement, join returns immediately.
        thread.join();
    }

    fn executeToolBatch(self: *Shell, calls: []const cs.ToolCall) !void {
        if (self.hooks.before_tool_batch) |f| f(self.permission_mode);
        for (calls) |tc| {
            const summary = try formatToolSummary(self.alloc, tc.name, tc.arguments);
            defer self.alloc.free(summary);
            writeRaw(Ansi.cyan ++ "• " ++ Ansi.reset);
            writeRaw(summary);
            writeRaw("\n");

            var result_text: []u8 = undefined;
            var result_success = false;
            switch (self.gateTool(tc.name)) {
                .run => {
                    const out = self.hooks.exec_tool_fn(self.alloc, self.cwd, tc.name, tc.arguments) catch |err| {
                        result_text = try std.fmt.allocPrint(self.alloc, "Error: tool execution failed ({s})", .{@errorName(err)});
                        result_success = false;
                        try self.emitToolResult(result_text, false);
                        continue;
                    };
                    result_text = out.output;
                    result_success = out.success;
                    // Free via alloc after using (output is heap-owned by ToolExecOut)
                    defer self.alloc.free(result_text);
                    try self.emitToolResult(result_text, result_success);
                    // Append tool message BEFORE result_text freed
                    const tmsg = try buildToolMessageJson(self.alloc, tc.id, result_text);
                    try self.addMessage(tmsg);
                    continue;
                },
                .confirm => {
                    const allowed = self.askApproval(summary);
                    if (allowed == .always) self.addSessionAllow(tc.name);
                    if (allowed == .yes or allowed == .always) {
                        const out = self.hooks.exec_tool_fn(self.alloc, self.cwd, tc.name, tc.arguments) catch |err| {
                            const em = try std.fmt.allocPrint(self.alloc, "Error: tool execution failed ({s})", .{@errorName(err)});
                            try self.appendAndEmitTool(tc.id, em, false);
                            self.alloc.free(em);
                            continue;
                        };
                        defer self.alloc.free(out.output);
                        try self.appendAndEmitTool(tc.id, out.output, out.success);
                        continue;
                    } else {
                        const denied = "Error: user denied this tool call";
                        try self.appendAndEmitTool(tc.id, denied, false);
                        continue;
                    }
                },
                .review => {
                    const rfn = self.hooks.review_fn orelse {
                        // No reviewer configured -> fall back to interactive confirm so user stays in control!
                        const allowed = self.askApproval(summary);
                        if (allowed == .always) self.addSessionAllow(tc.name);
                        if (allowed == .yes or allowed == .always) {
                            const out = self.hooks.exec_tool_fn(self.alloc, self.cwd, tc.name, tc.arguments) catch |err| {
                                const em = try std.fmt.allocPrint(self.alloc, "Error: tool execution failed ({s})", .{@errorName(err)});
                                try self.appendAndEmitTool(tc.id, em, false);
                                self.alloc.free(em);
                                continue;
                            };
                            defer self.alloc.free(out.output);
                            try self.appendAndEmitTool(tc.id, out.output, out.success);
                            continue;
                        } else {
                            try self.appendAndEmitTool(tc.id, "Error: user denied this tool call", false);
                            continue;
                        }
                    };
                    writeRaw(Ansi.dim ++ "  ⏳ 安全审核中…" ++ Ansi.reset ++ "\r");
                    const hold_opt = rfn(self.alloc, self.io, summary, tc.arguments) catch |err| blk: {
                        break :blk try std.fmt.allocPrint(self.alloc, "审核出错 ({s})", .{@errorName(err)});
                    };
                    if (hold_opt) |reason| {
                        defer self.alloc.free(reason);
                        writeRaw("\r\x1b[K" ++ Ansi.yellow ++ "  ⚠ 审核拦截：" ++ Ansi.reset);
                        writeRaw(reason);
                        writeRaw("\n");
                        const feedback = try std.fmt.allocPrint(self.alloc, "Safety review held this action: {s}. Try a different approach.", .{reason});
                        defer self.alloc.free(feedback);
                        try self.appendAndEmitTool(tc.id, feedback, false);
                        continue;
                    } else {
                        writeRaw("\r\x1b[K" ++ Ansi.green ++ "  ✓ 审核通过" ++ Ansi.reset ++ "\n");
                        const out = self.hooks.exec_tool_fn(self.alloc, self.cwd, tc.name, tc.arguments) catch |err| {
                            const em = try std.fmt.allocPrint(self.alloc, "Error: tool execution failed ({s})", .{@errorName(err)});
                            try self.appendAndEmitTool(tc.id, em, false);
                            self.alloc.free(em);
                            continue;
                        };
                        defer self.alloc.free(out.output);
                        try self.appendAndEmitTool(tc.id, out.output, out.success);
                        continue;
                    }
                },
                .deny => {
                    try self.appendAndEmitTool(tc.id, "Error: denied by permission policy", false);
                    continue;
                },
            }
        }
    }

    fn appendAndEmitTool(self: *Shell, call_id: []const u8, text: []const u8, success: bool) !void {
        const tmsg = try buildToolMessageJson(self.alloc, call_id, text);
        try self.addMessage(tmsg);
        try self.emitToolResult(text, success);
    }

    fn emitToolResult(self: *Shell, text: []const u8, success: bool) !void {
        const preview = try compactPreview(self.alloc, text, 5, 600);
        defer self.alloc.free(preview);
        writeRaw(if (success) Ansi.dim ++ "  ⎿ " else Ansi.red ++ "  ⎿ ");
        writeRaw(preview);
        writeRaw(Ansi.reset ++ "\n");
    }

    const ApprovalChoice = enum { yes, no, always };

    fn askApproval(self: *Shell, summary: []const u8) ApprovalChoice {
        _ = self;
        _ = summary;
        writeRaw(Ansi.yellow ++ "  允许执行此操作？" ++ Ansi.reset);
        writeRaw("\n  [y] 允许一次   [a] 本次会话总是允许此工具   [n] 拒绝（默认）\n  选择: ");
        while (true) {
            const k = le.readKeyPosix(5000) catch return .no;
            const key = k orelse return .no;
            switch (key) {
                .byte => |b| {
                    switch (b) {
                        'y', 'Y' => {
                            writeRaw("y\n");
                            return .yes;
                        },
                        'a', 'A' => {
                            writeRaw("a\n");
                            return .always;
                        },
                        'n', 'N', 0x1b, 0x03 => {
                            writeRaw("n\n");
                            return .no;
                        },
                        else => continue,
                    }
                },
                .enter, .esc, .ctrl_c => {
                    writeRaw("\n");
                    return .no;
                },
                else => continue,
            }
        }
    }

    fn compactContext(self: *Shell) void {
        if (self.messages.items.len < 4) {
            writeRaw(Ansi.dim ++ "对话很短，无需压缩。\n\n" ++ Ansi.reset);
            return;
        }
        writeRaw(Ansi.dim ++ "• 正在压缩上下文…\n" ++ Ansi.reset);
        const summary_prompt =
            "请将以上对话历史压缩成一份精炼但完整的中文交接摘要，包含：1) 用户的核心目标与需求；2) 已完成的工作与关键文件路径；3) 重要的决策与约定；4) 尚未完成的待办事项与下一步建议。只输出摘要正文。";
        const sys_msg = buildTextMessageJson(self.alloc, "system", summary_prompt) catch return;
        defer self.alloc.free(sys_msg);
        var all = std.ArrayList([]const u8).empty;
        defer all.deinit(self.alloc);
        for (self.messages.items) |m| all.append(self.alloc, m) catch return;
        all.append(self.alloc, sys_msg) catch return;
        const messages_json = buildMessagesJson(self.alloc, all.items) catch return;
        defer self.alloc.free(messages_json);

        const body = std.fmt.allocPrint(self.alloc,
            "{{\"model\":\"{s}\",\"stream\":false,\"max_tokens\":4096,\"messages\":{s}}}", .{ self.model, messages_json }) catch return;
        defer self.alloc.free(body);
        const url = cs.buildEndpointUrl(self.alloc, self.endpoint) catch return;
        defer self.alloc.free(url);
        const raw = ask_mod.defaultSend(self.alloc, self.io, url, self.api_key, body) catch {
            writeRaw(Ansi.red ++ "压缩请求失败（网络或认证错误），原上下文保持不变。\n\n" ++ Ansi.reset);
            return;
        };
        defer self.alloc.free(raw);

        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, raw, .{}) catch {
            writeRaw(Ansi.red ++ "解析摘要响应失败，原上下文保持不变。\n\n" ++ Ansi.reset);
            return;
        };
        defer parsed.deinit();
        var summary_text: ?[]const u8 = null;
        if (parsed.value == .object) {
            if (parsed.value.object.get("choices")) |ch| {
                if (ch == .array and ch.array.items.len > 0 and ch.array.items[0] == .object) {
                    if (ch.array.items[0].object.get("message")) |msg| {
                        if (msg == .object) {
                            if (msg.object.get("content")) |ct| {
                                if (ct == .string) summary_text = ct.string;
                            }
                        }
                    }
                }
            }
        }
        const st = summary_text orelse {
            writeRaw(Ansi.red ++ "未获得有效摘要，原上下文保持不变。\n\n" ++ Ansi.reset);
            return;
        };
        if (st.len == 0) {
            writeRaw(Ansi.red ++ "摘要为空，原上下文保持不变。\n\n" ++ Ansi.reset);
            return;
        }

        self.saveSession(null) catch {};
        self.resetConversation();
        const summary_user = buildTextMessageJson(self.alloc, "user", st) catch return;
        self.addMessage(summary_user) catch {
        self.alloc.free(summary_user);
            return;
        };
        const ack = buildTextMessageJson(self.alloc, "assistant", "已了解以上上下文摘要，我们可以继续。") catch return;
        self.addMessage(ack) catch self.alloc.free(ack);
        writeRaw(Ansi.green ++ "✓ 上下文已压缩（压缩前完整记录已保存在会话文件中）\n\n" ++ Ansi.reset);
    }

    fn runNonInteractive(self: *Shell) !u8 {
        // Fallback when stdin is not a TTY (e.g. `echo "hi" | zeepseek`).
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.alloc);
        var chunk: [4096]u8 = undefined;
        const stdin_file = std.Io.File.stdin();
        while (true) {
            var iov = [_][]u8{chunk[0..]};
            const n = stdin_file.readStreaming(self.io, &iov) catch break;
            if (n == 0) break;
            try buf.appendSlice(self.alloc, chunk[0..n]);
            if (buf.items.len > 4 * 1024 * 1024) break;
        }
        const prompt = std.mem.trim(u8, buf.items, " \t\n");
        if (prompt.len == 0) {
            writeRaw("zeepseek inline shell（stdin 非 TTY）。用法：echo '问题' | zeepseek 或运行 zeepseek 进入交互界面。\n");
            return 2;
        }
        self.runTurn(prompt) catch return 1;
        return 0;
    }
};

test "message JSON builders produce valid OpenAI messages with escaped strings" {
    const alloc = std.testing.allocator;
    const sys = try buildTextMessageJson(alloc, "system", "系统\n提示\"");
    defer alloc.free(sys);
    const u = try buildTextMessageJson(alloc, "user", "你好");
    defer alloc.free(u);
    const tcs = [_]cs.ToolCall{.{
        .id = @constCast("call_1"),
        .name = @constCast("file_read"),
        .arguments = @constCast("{\"path\":\"a.txt\"}"),
    }};
    const a = try buildAssistantToolCallsJson(alloc, "看一下文件", &tcs);
    defer alloc.free(a);
    const t = try buildToolMessageJson(alloc, "call_1", "文件内容\n第二行");
    defer alloc.free(t);
    const msgs = try buildMessagesJson(alloc, &.{ sys, u, a, t });
    defer alloc.free(msgs);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, msgs, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .array);
    try std.testing.expectEqual(@as(usize, 4), parsed.value.array.items.len);
    const am = parsed.value.array.items[2];
    const tc_arr = am.object.get("tool_calls").?.array.items;
    try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", tc_arr[0].object.get("function").?.object.get("arguments").?.string);
}

test "parseSlashCommand covers all commands and fallbacks" {
    try std.testing.expect(parseSlashCommand("hello") == .not_slash);
    try std.testing.expect(parseSlashCommand("  /help ") == .help);
    try std.testing.expect(parseSlashCommand("/exit") == .quit);
    try std.testing.expect(parseSlashCommand("/quit") == .quit);
    try std.testing.expect(parseSlashCommand("/clear") == .clear);
    try std.testing.expect(parseSlashCommand("/new") == .new_session);
    try std.testing.expect(parseSlashCommand("/think") == .toggle_thinking);
    try std.testing.expect(parseSlashCommand("/status") == .status);
    try std.testing.expect(parseSlashCommand("/compact") == .compact);
    try std.testing.expect(parseSlashCommand("/copy") == .copy);
    try std.testing.expect(parseSlashCommand("/doctor") == .doctor);
    try std.testing.expectEqualStrings("deepseek-reasoner", parseSlashCommand("/model deepseek-reasoner").model);
    try std.testing.expectEqualStrings("", parseSlashCommand("/model").model);
    try std.testing.expectEqualStrings("sk-test123", parseSlashCommand("/apikey sk-test123").apikey);
    try std.testing.expectEqualStrings("s1", parseSlashCommand("/save s1").save);
    try std.testing.expectEqualStrings("last", parseSlashCommand("/load last").load);
    try std.testing.expectEqualStrings("ask", parseSlashCommand("/permissions ask").permissions);
    try std.testing.expectEqualStrings("code-review src", parseSlashCommand("/swarm code-review src").swarm);
    try std.testing.expectEqualStrings("foobar", parseSlashCommand("/foobar arg").unknown);
}

test "formatToolSummary extracts primary field compactly" {
    const alloc = std.testing.allocator;
    const s1 = try formatToolSummary(alloc, "shell", "{\"command\":\"ls -la\\nrm x\"}");
    defer alloc.free(s1);
    try std.testing.expectEqualStrings("shell  ls -la", s1);
    const s2 = try formatToolSummary(alloc, "file_read", "{\"path\":\"src/main.zig\"}");
    defer alloc.free(s2);
    try std.testing.expectEqualStrings("file_read  src/main.zig", s2);
    const s3 = try formatToolSummary(alloc, "git_status", "{}");
    defer alloc.free(s3);
    try std.testing.expectEqualStrings("git_status", s3);
}

test "compactPreview truncates by lines and bytes" {
    const alloc = std.testing.allocator;
    const p = try compactPreview(alloc, "l1\nl2\nl3\nl4\nl5", 2, 1000);
    defer alloc.free(p);
    try std.testing.expect(std.mem.startsWith(u8, p, "l1\nl2"));
    try std.testing.expect(std.mem.indexOf(u8, p, "已省略") != null);

    const p2 = try compactPreview(alloc, "short", 5, 1000);
    defer alloc.free(p2);
    try std.testing.expectEqualStrings("short", p2);
}

test "Shell gateTool respects modes, read-only, and session grants" {
    const alloc = std.testing.allocator;
    var shell = try Shell.init(alloc, std.testing.io, .{}, .{ .permission_mode = "auto" });
    defer shell.deinit();

    try std.testing.expectEqual(Shell.GateDecision.run, shell.gateTool("file_read"));
    try std.testing.expectEqual(Shell.GateDecision.review, shell.gateTool("shell"));
    try std.testing.expectEqual(Shell.GateDecision.review, shell.gateTool("mcp__x__y"));

    shell.permission_mode = "ask";
    try std.testing.expectEqual(Shell.GateDecision.confirm, shell.gateTool("shell"));
    try std.testing.expectEqual(Shell.GateDecision.run, shell.gateTool("grep"));

    shell.permission_mode = "full-access";
    try std.testing.expectEqual(Shell.GateDecision.run, shell.gateTool("file_write"));

    shell.permission_mode = "ask";
    shell.addSessionAllow("shell");
    try std.testing.expectEqual(Shell.GateDecision.run, shell.gateTool("shell"));
}

test "utf8Trunc never splits codepoints" {
    try std.testing.expectEqualStrings("中文", utf8Trunc("中文abc", 6));
    try std.testing.expectEqualStrings("中", utf8Trunc("中文abc", 4));
    try std.testing.expectEqualStrings("", utf8Trunc("中", 2));
}

test "std.testing.refAllDecls compiles all shell declarations" {
    std.testing.refAllDecls(@This());
}


/// Interactive line reader used by Swarm `human` steps in the inline shell.
/// Reads raw-mode keys on stdin until Enter (returns allocated text) or Esc/Ctrl+C/EOF (null).
pub fn interactiveHumanPrompt(alloc: std.mem.Allocator, io: std.Io, question: []const u8) anyerror!?[]u8 {
    const out = std.Io.File.stdout();
    out.writeStreamingAll(io, "\n\x1b[33m? [Swarm 人工介入]\x1b[0m\n") catch {};
    out.writeStreamingAll(io, question) catch {};
    out.writeStreamingAll(io, "\n\x1b[90m（输入后回车提交；Esc / Ctrl+C 取消）\x1b[0m\n") catch {};

    const prompt_str = "\x1b[36mhuman › \x1b[0m";
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(alloc);

    out.writeStreamingAll(io, prompt_str) catch {};
    while (true) {
        var pfd = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
        const nready = std.posix.poll(&pfd, 500) catch continue;
        if (nready == 0) continue;
        if ((pfd[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP)) == 0) continue;
        const kopt = le.readKeyPosix(200) catch null;
        const k = kopt orelse return null; // EOF on stdin
        switch (k) {
            .enter => {
                out.writeStreamingAll(io, "\r\n") catch {};
                return try alloc.dupe(u8, buf.items);
            },
            .esc, .ctrl_c => {
                out.writeStreamingAll(io, "\r\n\x1b[33m（已取消本次人工输入）\x1b[0m\n") catch {};
                return null;
            },
            .backspace => {
                if (buf.items.len > 0) {
                    var n = buf.items.len - 1;
                    while (n > 0 and (buf.items[n] & 0xC0) == 0x80) n -= 1;
                    buf.shrinkRetainingCapacity(n);
                }
            },
            .ctrl_u => buf.clearRetainingCapacity(),
            .byte => |b| {
                if (b == 0x03) {
                    out.writeStreamingAll(io, "\r\n\x1b[33m（已取消本次人工输入）\x1b[0m\n") catch {};
                    return null;
                }
                if (b >= 0x20 or b == '\t') try buf.append(alloc, b);
            },
            else => {},
        }
        out.writeStreamingAll(io, "\r\x1b[K") catch {};
        out.writeStreamingAll(io, prompt_str) catch {};
        out.writeStreamingAll(io, buf.items) catch {};
    }
}
