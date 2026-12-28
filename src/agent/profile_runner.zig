//! Profile-aware subagent runner: bounded non-streaming tool-calling loop
//! with profile tools, prompt, and permission rules.

const std = @import("std");
const profiles = @import("profiles.zig");

pub const Profile = profiles.Profile;
pub const PromptMode = profiles.PromptMode;

pub const SendFn = *const fn (alloc: std.mem.Allocator, io: std.Io, url: []const u8, api_key: []const u8, body: []const u8) anyerror![]u8;

pub const ToolExecOut = struct {
    success: bool,
    output: []u8,

    pub fn deinit(self: *ToolExecOut, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        self.* = .{ .success = false, .output = &.{} };
    }
};

pub const ExecToolFn = *const fn (alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!ToolExecOut;

pub const RunOptions = struct {
    task: []const u8,
    model: []const u8 = "deepseek-chat",
    endpoint: []const u8 = "https://api.deepseek.com",
    base_system_prompt: []const u8 = "You are a helpful subagent.",
    api_key: []const u8,
    parent_permission_mode: []const u8 = "auto",
    cwd: []const u8 = ".",
    parent_depth: usize = 0,
    max_steps: usize = 12,
    all_tools_json: []const u8 = "[]",
    history_in: ?[]const u8 = null,
    max_history_messages: usize = 0,
};

pub const RunResult = struct {
    success: bool,
    output: []u8,
    steps: usize,
    tool_calls: usize,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    /// Non-system message array JSON after a successful run; null on failure. Owned by `alloc`.
    history: ?[]u8 = null,

    pub fn deinit(self: *RunResult, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        if (self.history) |h| alloc.free(h);
        self.* = .{ .success = false, .output = &.{}, .steps = 0, .tool_calls = 0, .input_tokens = 0, .output_tokens = 0, .history = null };
    }
};

pub fn buildSystemPrompt(alloc: std.mem.Allocator, profile: *const Profile, base_system_prompt: []const u8) ![]u8 {
    const instructions = profile.instructions orelse return try alloc.dupe(u8, base_system_prompt);
    return switch (profile.prompt_mode) {
        .append => try std.fmt.allocPrint(alloc, "{s}\n\n{s}", .{ base_system_prompt, instructions }),
        .replace => try alloc.dupe(u8, instructions),
    };
}

pub fn allowToolCall(profile: *const Profile, parent_depth: usize, tool_name: []const u8) bool {
    if (!profiles.isToolAllowed(profile, tool_name)) return false;
    if (parent_depth >= 2 and std.mem.eql(u8, tool_name, "subagent")) return false;
    return true;
}

pub fn allowByPermissionMode(mode: []const u8, tool_name: []const u8) bool {
    if (!std.mem.eql(u8, mode, "ask")) return true;
    const restricted = [_][]const u8{ "shell", "file_write", "file_edit", "git_commit" };
    for (restricted) |name| {
        if (std.mem.eql(u8, tool_name, name)) return false;
    }
    return true;
}

pub fn filterTools(alloc: std.mem.Allocator, all_tools_json: []const u8, profile: *const Profile, parent_depth: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    try out.append(alloc, '[');
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, all_tools_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try out.append(alloc, ']');
            return try out.toOwnedSlice(alloc);
        },
    };
    defer parsed.deinit();

    if (parsed.value != .array) {
        try out.append(alloc, ']');
        return try out.toOwnedSlice(alloc);
    }

    var first = true;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const func_val = item.object.get("function") orelse continue;
        if (func_val != .object) continue;
        const name_val = func_val.object.get("name") orelse continue;
        if (name_val != .string) continue;
        if (!allowToolCall(profile, parent_depth, name_val.string)) continue;

        if (!first) try out.append(alloc, ',');
        first = false;
        const raw_item = try std.json.Stringify.valueAlloc(alloc, item, .{});
        defer alloc.free(raw_item);
        try out.appendSlice(alloc, raw_item);
    }

    try out.append(alloc, ']');
    return try out.toOwnedSlice(alloc);
}

fn appendEscaped(list: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try list.appendSlice(alloc, "\\\""),
            '\\' => try list.appendSlice(alloc, "\\\\"),
            '\n' => try list.appendSlice(alloc, "\\n"),
            '\r' => try list.appendSlice(alloc, "\\r"),
            '\t' => try list.appendSlice(alloc, "\\t"),
            else => {
                if (c < 0x20) {
                    try list.print(alloc, "\\u{x:0>4}", .{c});
                } else {
                    try list.append(alloc, c);
                }
            },
        }
    }
}

fn buildMessageJson(alloc: std.mem.Allocator, role: []const u8, content: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"role\":\"");
    try appendEscaped(&out, alloc, role);
    try out.appendSlice(alloc, "\",\"content\":");
    if (content) |text| {
        try out.append(alloc, '"');
        try appendEscaped(&out, alloc, text);
        try out.append(alloc, '"');
    } else {
        try out.appendSlice(alloc, "null");
    }
    try out.append(alloc, '}');
    return try out.toOwnedSlice(alloc);
}

fn buildAssistantToolMessageJson(alloc: std.mem.Allocator, content: ?[]const u8, tool_calls_json: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"role\":\"assistant\",\"content\":");
    if (content) |text| {
        try out.append(alloc, '"');
        try appendEscaped(&out, alloc, text);
        try out.append(alloc, '"');
    } else {
        try out.appendSlice(alloc, "null");
    }
    try out.appendSlice(alloc, ",\"tool_calls\":");
    try out.appendSlice(alloc, tool_calls_json);
    try out.append(alloc, '}');
    return try out.toOwnedSlice(alloc);
}

fn buildToolResultMessageJson(alloc: std.mem.Allocator, tool_call_id: []const u8, content: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"role\":\"tool\",\"tool_call_id\":\"");
    try appendEscaped(&out, alloc, tool_call_id);
    try out.appendSlice(alloc, "\",\"content\":\"");
    try appendEscaped(&out, alloc, content);
    try out.appendSlice(alloc, "\"}");
    return try out.toOwnedSlice(alloc);
}

pub fn buildRequestBody(alloc: std.mem.Allocator, model: []const u8, messages_json: []const u8, filtered_tools_json: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"model\":\"");
    try appendEscaped(&out, alloc, model);
    try out.appendSlice(alloc, "\",\"stream\":false,\"max_tokens\":4096,\"messages\":");
    try out.appendSlice(alloc, messages_json);
    try out.appendSlice(alloc, ",\"tools\":");
    try out.appendSlice(alloc, filtered_tools_json);
    try out.appendSlice(alloc, ",\"tool_choice\":\"auto\"}");
    return try out.toOwnedSlice(alloc);
}

fn buildMessagesArrayJson(alloc: std.mem.Allocator, messages: *const std.ArrayList([]const u8)) ![]u8 {
    return buildHistoryArrayJson(alloc, messages.items);
}

fn buildHistoryArrayJson(alloc: std.mem.Allocator, messages: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '[');
    for (messages, 0..) |m, i| {
        if (i != 0) try out.append(alloc, ',');
        try out.appendSlice(alloc, m);
    }
    try out.append(alloc, ']');
    return try out.toOwnedSlice(alloc);
}

fn completionsUrl(alloc: std.mem.Allocator, endpoint: []const u8) ![]u8 {
    var trimmed = endpoint;
    while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') trimmed = trimmed[0 .. trimmed.len - 1];
    if (std.mem.endsWith(u8, trimmed, "/chat/completions")) {
        return try alloc.dupe(u8, trimmed);
    }
    if (std.mem.endsWith(u8, trimmed, "/v1")) {
        return try std.fmt.allocPrint(alloc, "{s}/chat/completions", .{trimmed});
    }
    return try std.fmt.allocPrint(alloc, "{s}/v1/chat/completions", .{trimmed});
}

pub fn defaultSend(alloc: std.mem.Allocator, io: std.Io, url: []const u8, api_key: []const u8, body: []const u8) anyerror![]u8 {
    const full_url = try completionsUrl(alloc, url);
    defer alloc.free(full_url);
    const uri = try std.Uri.parse(full_url);

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();

    const auth_value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{api_key});
    defer alloc.free(auth_value);

    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = auth_value },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "application/json" },
    };

    var request = try client.request(.POST, uri, .{ .extra_headers = &headers });
    defer request.deinit();
    const body_mut = try alloc.dupe(u8, body);
    defer alloc.free(body_mut);
    try request.sendBodyComplete(body_mut);

    var redirect_buf: [8192]u8 = undefined;
    var response = try request.receiveHead(&redirect_buf);
    const status = @backingInt(response.head.status);
    const transfer_buffer = try alloc.alloc(u8, 65536);
    defer alloc.free(transfer_buffer);
    const body_reader = response.reader(transfer_buffer);
    const response_body = try body_reader.allocRemaining(alloc, .limited(10 * 1024 * 1024));
    if (status < 200 or status >= 300) {
        defer alloc.free(response_body);
        return error.HttpStatusError;
    }
    return response_body;
}

pub fn defaultExecTool(alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!ToolExecOut {
    _ = cwd;
    _ = name;
    _ = args_json;
    return .{ .success = false, .output = try alloc.dupe(u8, "tool execution unavailable") };
}

fn toolCallField(obj: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    return obj.get(key);
}

fn historyItemRole(item: std.json.Value) ?[]const u8 {
    if (item != .object) return null;
    const rv = item.object.get("role") orelse return null;
    if (rv != .string) return null;
    return rv.string;
}

pub fn sanitizeAndTrimHistory(alloc: std.mem.Allocator, history_json: []const u8, max_messages: usize) !?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, history_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .array) return null;

    var kept: std.ArrayList(std.json.Value) = .empty;
    defer kept.deinit(alloc);
    var pending_ids: std.ArrayList([]const u8) = .empty;
    defer pending_ids.deinit(alloc);
    var group_open = false;
    var group_start_idx: usize = 0;

    for (parsed.value.array.items) |item| {
        const role = historyItemRole(item) orelse continue;
        if (std.mem.eql(u8, role, "assistant")) {
            if (group_open) {
                kept.shrinkRetainingCapacity(group_start_idx);
                pending_ids.clearRetainingCapacity();
                group_open = false;
            }
            try kept.append(alloc, item);
            if (item.object.get("tool_calls")) |tcv| {
                if (tcv == .array and tcv.array.items.len > 0) {
                    group_start_idx = kept.items.len - 1;
                    group_open = true;
                    for (tcv.array.items) |tc| {
                        if (tc != .object) continue;
                        const idv = tc.object.get("id") orelse continue;
                        if (idv == .string and idv.string.len > 0) {
                            try pending_ids.append(alloc, idv.string);
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, role, "tool")) {
            if (!group_open) continue;
            const tidv = item.object.get("tool_call_id") orelse continue;
            if (tidv != .string) continue;
            var found: ?usize = null;
            for (pending_ids.items, 0..) |pid, i| {
                if (std.mem.eql(u8, pid, tidv.string)) {
                    found = i;
                    break;
                }
            }
            const idx = found orelse continue;
            try kept.append(alloc, item);
            _ = pending_ids.orderedRemove(idx);
            if (pending_ids.items.len == 0) group_open = false;
        } else if (std.mem.eql(u8, role, "user")) {
            if (group_open) {
                kept.shrinkRetainingCapacity(group_start_idx);
                pending_ids.clearRetainingCapacity();
                group_open = false;
            }
            try kept.append(alloc, item);
        }
    }
    if (group_open) {
        kept.shrinkRetainingCapacity(group_start_idx);
    }

    var slice = kept.items;
    if (max_messages > 0 and slice.len > max_messages) {
        var start = slice.len - max_messages;
        while (start < slice.len) : (start += 1) {
            const r = historyItemRole(slice[start]) orelse continue;
            if (std.mem.eql(u8, r, "user")) break;
        }
        slice = if (start == slice.len) &.{} else slice[start..];
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '[');
    for (slice, 0..) |item, i| {
        if (i != 0) try out.append(alloc, ',');
        const raw = try std.json.Stringify.valueAlloc(alloc, item, .{});
        defer alloc.free(raw);
        try out.appendSlice(alloc, raw);
    }
    try out.append(alloc, ']');
    return try out.toOwnedSlice(alloc);
}

pub fn runWithCallbacks(alloc: std.mem.Allocator, io: std.Io, profile: *const Profile, opts: RunOptions, send_fn: SendFn, exec_tool_fn: ExecToolFn) !RunResult {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const system_prompt = try buildSystemPrompt(arena, profile, opts.base_system_prompt);
    const filtered_tools = try filterTools(arena, opts.all_tools_json, profile, opts.parent_depth);
    const eff_mode = profiles.effectivePermissionMode(profile, opts.parent_permission_mode);

    var messages: std.ArrayList([]const u8) = .empty;
    try messages.append(arena, try buildMessageJson(arena, "system", system_prompt));
    if (opts.history_in) |hist_in| {
        const sanitized = try sanitizeAndTrimHistory(arena, hist_in, opts.max_history_messages);
        const hist_json = sanitized orelse {
            return .{
                .success = false,
                .output = try alloc.dupe(u8, "Invalid history_in JSON: expected an array of chat messages"),
                .steps = 0,
                .tool_calls = 0,
                .history = null,
            };
        };
        const parsed_hist = try std.json.parseFromSlice(std.json.Value, arena, hist_json, .{});
        for (parsed_hist.value.array.items) |item| {
            try messages.append(arena, try std.json.Stringify.valueAlloc(arena, item, .{}));
        }
    }
    try messages.append(arena, try buildMessageJson(arena, "user", opts.task));

    var steps: usize = 0;
    var in_tok: u64 = 0;
    var out_tok: u64 = 0;
    var tool_count: usize = 0;
    var empty_streak: usize = 0;
    var sent_continue_once = false;

    while (steps < opts.max_steps) {
        const messages_json = try buildMessagesArrayJson(arena, &messages);
        const body = try buildRequestBody(arena, opts.model, messages_json, filtered_tools);

        const raw_resp = send_fn(alloc, io, opts.endpoint, opts.api_key, body) catch |err| {
            return .{
                .success = false,
                .output = try std.fmt.allocPrint(alloc, "Subagent request failed: {s}", .{@errorName(err)}),
                .steps = steps,
                .tool_calls = tool_count, .input_tokens = in_tok, .output_tokens = out_tok,
            };
        };
        defer alloc.free(raw_resp);
        steps += 1;
        if (std.json.parseFromSlice(std.json.Value, arena, raw_resp, .{})) |up| {
            if (up.value == .object) {
                if (up.value.object.get("usage")) |uv| {
                    if (uv == .object) {
                        if (uv.object.get("prompt_tokens")) |pv| if (pv == .integer and pv.integer >= 0) { in_tok += @intCast(pv.integer); };
                        if (uv.object.get("completion_tokens")) |cv| if (cv == .integer and cv.integer >= 0) { out_tok += @intCast(cv.integer); };
                    }
                }
            }
            up.deinit();
        } else |_| {}

        const parsed = std.json.parseFromSlice(std.json.Value, arena, raw_resp, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                return .{
                    .success = false,
                    .output = try alloc.dupe(u8, "Subagent failed to parse model response JSON"),
                    .steps = steps,
                    .tool_calls = tool_count, .input_tokens = in_tok, .output_tokens = out_tok,
                };
            },
        };

        if (parsed.value != .object) {
            return .{ .success = false, .output = try alloc.dupe(u8, "Model response is not a JSON object"), .steps = steps, .tool_calls = tool_count };
        }
        const choices_val = parsed.value.object.get("choices") orelse {
            return .{ .success = false, .output = try alloc.dupe(u8, "Model response missing choices"), .steps = steps, .tool_calls = tool_count };
        };
        if (choices_val != .array or choices_val.array.items.len == 0) {
            return .{ .success = false, .output = try alloc.dupe(u8, "Model response has empty choices"), .steps = steps, .tool_calls = tool_count };
        }
        const first_choice = choices_val.array.items[0];
        if (first_choice != .object) {
            return .{ .success = false, .output = try alloc.dupe(u8, "Model choice is invalid"), .steps = steps, .tool_calls = tool_count };
        }
        const msg_val = first_choice.object.get("message") orelse {
            return .{ .success = false, .output = try alloc.dupe(u8, "Model choice missing message"), .steps = steps, .tool_calls = tool_count };
        };
        if (msg_val != .object) {
            return .{ .success = false, .output = try alloc.dupe(u8, "Model message is invalid"), .steps = steps, .tool_calls = tool_count };
        }
        const msg_obj = msg_val.object;

        var content: ?[]const u8 = null;
        if (toolCallField(msg_obj, "content")) |cv| {
            if (cv == .string) content = cv.string;
        }

        var tool_calls_val: ?std.json.Value = null;
        if (msg_obj.get("tool_calls")) |tcv| {
            if (tcv == .array and tcv.array.items.len > 0) tool_calls_val = tcv;
        }

        if (tool_calls_val) |tcv| {
            empty_streak = 0;
            const tc_json = try std.json.Stringify.valueAlloc(arena, tcv, .{});
            try messages.append(arena, try buildAssistantToolMessageJson(arena, content, tc_json));

            for (tcv.array.items) |tc| {
                if (tc != .object) continue;
                const tc_obj = tc.object;
                var call_id: []const u8 = "";
                if (tc_obj.get("id")) |idv| {
                    if (idv == .string) call_id = idv.string;
                }

                var tool_name: []const u8 = "";
                var args_json: []const u8 = "{}";
                if (tc_obj.get("function")) |fv| {
                    if (fv == .object) {
                        if (fv.object.get("name")) |nv| {
                            if (nv == .string) tool_name = nv.string;
                        }
                        if (fv.object.get("arguments")) |av| {
                            switch (av) {
                                .string => |s| args_json = s,
                                .null => {},
                                else => args_json = try std.json.Stringify.valueAlloc(arena, av, .{}),
                            }
                        }
                    }
                }

                var tool_output: []const u8 = undefined;
                if (!allowToolCall(profile, opts.parent_depth, tool_name)) {
                    tool_output = try std.fmt.allocPrint(arena, "Error: tool '{s}' is not allowed by agent profile", .{tool_name});
                    tool_count += 1;
                } else if (!allowByPermissionMode(eff_mode, tool_name)) {
                    tool_output = "Error: action requires approval (permission mode ask)";
                    tool_count += 1;
                } else {
                    var exec_out = exec_tool_fn(alloc, opts.cwd, tool_name, args_json) catch |err| {
                        tool_output = try std.fmt.allocPrint(arena, "Error executing tool '{s}': {s}", .{ tool_name, @errorName(err) });
                        tool_count += 1;
                        try messages.append(arena, try buildToolResultMessageJson(arena, call_id, tool_output));
                        continue;
                    };
                    defer exec_out.deinit(alloc);
                    tool_output = try arena.dupe(u8, exec_out.output);
                    tool_count += 1;
                }

                try messages.append(arena, try buildToolResultMessageJson(arena, call_id, tool_output));
            }
            continue;
        }

        if (content) |text| {
            if (text.len > 0) {
                try messages.append(arena, try buildMessageJson(arena, "assistant", text));
                const out_copy = try alloc.dupe(u8, text);
                errdefer alloc.free(out_copy);
                const hist_copy = try buildHistoryArrayJson(alloc, messages.items[1..]);
                return .{
                    .success = true,
                    .output = out_copy,
                    .steps = steps,
                    .tool_calls = tool_count, .input_tokens = in_tok, .output_tokens = out_tok,
                    .history = hist_copy,
                };
            }
        }

        empty_streak += 1;
        if (empty_streak >= 2) {
            return .{
                .success = false,
                .output = try alloc.dupe(u8, "Subagent received repeated empty responses from model"),
                .steps = steps,
                .tool_calls = tool_count, .input_tokens = in_tok, .output_tokens = out_tok,
            };
        }
        if (!sent_continue_once) {
            try messages.append(arena, try buildMessageJson(arena, "user", "Please continue"));
            sent_continue_once = true;
        }
    }

    return .{
        .success = false,
        .output = try alloc.dupe(u8, "Subagent exceeded max steps without final answer"),
        .steps = steps,
        .tool_calls = tool_count, .input_tokens = in_tok, .output_tokens = out_tok,
    };
}

pub fn run(alloc: std.mem.Allocator, io: std.Io, profile: *const Profile, opts: RunOptions, exec_tool_fn: ExecToolFn) !RunResult {
    return runWithCallbacks(alloc, io, profile, opts, defaultSend, exec_tool_fn);
}

// ─────────────────────────────────────────────────────────────────────────
// Tests
// ─────────────────────────────────────────────────────────────────────────

const MockHarness = struct {
    responses: std.ArrayList([]const u8) = .empty,
    bodies: std.ArrayList([]u8) = .empty,
    exec_tools: std.ArrayList([]u8) = .empty,
    exec_args: std.ArrayList([]u8) = .empty,
    next_response: usize = 0,
    exec_count: usize = 0,
    fail_send: bool = false,
    exec_reply: []const u8 = "mock file contents",

    fn deinit(self: *MockHarness, alloc: std.mem.Allocator) void {
        for (self.bodies.items) |b| alloc.free(b);
        self.bodies.deinit(alloc);
        for (self.exec_tools.items) |t| alloc.free(t);
        self.exec_tools.deinit(alloc);
        for (self.exec_args.items) |a| alloc.free(a);
        self.exec_args.deinit(alloc);
        self.responses.deinit(alloc);
        self.* = .{};
    }
};

threadlocal var mock_harness: MockHarness = .{};

fn mockSend(alloc: std.mem.Allocator, io: std.Io, url: []const u8, api_key: []const u8, body: []const u8) anyerror![]u8 {
    _ = io;
    _ = url;
    _ = api_key;
    try mock_harness.bodies.append(alloc, try alloc.dupe(u8, body));
    if (mock_harness.fail_send) return error.MockNetworkDown;
    if (mock_harness.next_response >= mock_harness.responses.items.len) return error.NoMoreMockResponses;
    const resp = mock_harness.responses.items[mock_harness.next_response];
    mock_harness.next_response += 1;
    return try alloc.dupe(u8, resp);
}

fn mockExec(alloc: std.mem.Allocator, cwd: []const u8, name: []const u8, args_json: []const u8) anyerror!ToolExecOut {
    _ = cwd;
    mock_harness.exec_count += 1;
    try mock_harness.exec_tools.append(alloc, try alloc.dupe(u8, name));
    try mock_harness.exec_args.append(alloc, try alloc.dupe(u8, args_json));
    if (std.mem.eql(u8, name, "explode")) return error.MockToolExplosion;
    return .{ .success = true, .output = try alloc.dupe(u8, mock_harness.exec_reply) };
}

fn toolCallResp(comptime id: []const u8, comptime name: []const u8, comptime args_json_escaped: []const u8) []const u8 {
    return "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"" ++ id ++ "\",\"type\":\"function\",\"function\":{\"name\":\"" ++ name ++ "\",\"arguments\":\"" ++ args_json_escaped ++ "\"}}]}}]}";
}

fn textResp(comptime text: []const u8) []const u8 {
    return "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"" ++ text ++ "\"}}]}";
}

fn makeTestProfile(tools: ?[]const []u8) Profile {
    var p = Profile{ .name = @constCast("tester"), .description = @constCast("test profile") };
    if (tools) |list| {
        p.tools = @constCast(list);
    }
    return p;
}

const ALL_TOOLS =
    \\[
    \\  {"type":"function","function":{"name":"read_file","description":"read","parameters":{"type":"object"}}},
    \\  {"type":"function","function":{"name":"grep","description":"search","parameters":{"type":"object"}}},
    \\  {"type":"function","function":{"name":"shell","description":"sh","parameters":{"type":"object"}}},
    \\  {"type":"function","function":{"name":"subagent","description":"spawn","parameters":{"type":"object"}}},
    \\  {"type":"function","function":{"name":"toolbox","description":"tools","parameters":{"type":"object"}}}
    \\]
;

test "buildSystemPrompt null instructions returns base prompt" {
    const alloc = std.testing.allocator;
    var p = makeTestProfile(null);
    const out = try buildSystemPrompt(alloc, &p, "Base prompt");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("Base prompt", out);
}

test "buildSystemPrompt append mode joins base and instructions" {
    const alloc = std.testing.allocator;
    var p = makeTestProfile(null);
    p.prompt_mode = .append;
    p.instructions = @constCast("Extra rules");
    const out = try buildSystemPrompt(alloc, &p, "Base prompt");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("Base prompt\n\nExtra rules", out);
}

test "buildSystemPrompt replace mode returns instructions only" {
    const alloc = std.testing.allocator;
    var p = makeTestProfile(null);
    p.prompt_mode = .replace;
    p.instructions = @constCast("Only rules");
    const out = try buildSystemPrompt(alloc, &p, "Base prompt");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("Only rules", out);
}

test "filterTools keeps only explicitly listed tools" {
    const alloc = std.testing.allocator;
    const list = [_][]u8{ @constCast("read_file"), @constCast("grep") };
    var p = makeTestProfile(&list);
    const out = try filterTools(alloc, ALL_TOOLS, &p, 0);
    defer alloc.free(out);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
    try std.testing.expectEqualStrings("read_file", parsed.value.array.items[0].object.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("grep", parsed.value.array.items[1].object.get("function").?.object.get("name").?.string);
}

test "filterTools wildcard with exclusion drops shell" {
    const alloc = std.testing.allocator;
    const list = [_][]u8{ @constCast("*"), @constCast("!shell") };
    var p = makeTestProfile(&list);
    const out = try filterTools(alloc, ALL_TOOLS, &p, 0);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"shell\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"read_file\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"subagent\"") != null);
}

test "filterTools depth rule removes subagent at parent_depth 2 and keeps at 0" {
    const alloc = std.testing.allocator;
    const list = [_][]u8{@constCast("*")};
    var p = makeTestProfile(&list);

    const at_depth_2 = try filterTools(alloc, ALL_TOOLS, &p, 2);
    defer alloc.free(at_depth_2);
    try std.testing.expect(std.mem.indexOf(u8, at_depth_2, "\"subagent\"") == null);

    const at_depth_0 = try filterTools(alloc, ALL_TOOLS, &p, 0);
    defer alloc.free(at_depth_0);
    try std.testing.expect(std.mem.indexOf(u8, at_depth_0, "\"subagent\"") != null);
}

test "allowToolCall blocks disallowed tools and depth-3 subagent" {
    const list = [_][]u8{ @constCast("read_file"), @constCast("subagent") };
    var p = makeTestProfile(&list);
    try std.testing.expect(allowToolCall(&p, 0, "subagent"));
    try std.testing.expect(!allowToolCall(&p, 2, "subagent"));
    try std.testing.expect(!allowToolCall(&p, 0, "shell"));

    const wild = [_][]u8{@constCast("*")};
    var pw = makeTestProfile(&wild);
    try std.testing.expect(allowToolCall(&pw, 1, "subagent"));
    try std.testing.expect(!allowToolCall(&pw, 2, "subagent"));
}

test "allowByPermissionMode gates only risky tools in ask mode" {
    try std.testing.expect(!allowByPermissionMode("ask", "shell"));
    try std.testing.expect(!allowByPermissionMode("ask", "file_write"));
    try std.testing.expect(!allowByPermissionMode("ask", "file_edit"));
    try std.testing.expect(!allowByPermissionMode("ask", "git_commit"));
    try std.testing.expect(allowByPermissionMode("ask", "file_read"));
    try std.testing.expect(allowByPermissionMode("auto", "shell"));
    try std.testing.expect(allowByPermissionMode("full-access", "shell"));
}

test "runWithCallbacks blocks disallowed tool and finishes with final answer" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    try mock_harness.responses.append(alloc, toolCallResp("call_1", "file_write", "{}"));
    try mock_harness.responses.append(alloc, textResp("Finished safely"));

    const list = [_][]u8{@constCast("file_read")};
    var p = makeTestProfile(&list);
    var res = try runWithCallbacks(alloc, io, &p, .{ .task = "write a file", .api_key = "k", .all_tools_json = ALL_TOOLS }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(res.success);
    try std.testing.expectEqualStrings("Finished safely", res.output);
    try std.testing.expectEqual(@as(usize, 2), res.steps);
    try std.testing.expectEqual(@as(usize, 1), res.tool_calls);
    try std.testing.expectEqual(@as(usize, 0), mock_harness.exec_count);
    try std.testing.expectEqual(@as(usize, 2), mock_harness.bodies.items.len);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[1], "not allowed by agent profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[1], "\"tool_call_id\":\"call_1\"") != null);
}

test "runWithCallbacks permission mode ask cannot be loosened by profile and blocks shell" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    var plain_p = makeTestProfile(null);
    try std.testing.expectEqualStrings("ask", profiles.effectivePermissionMode(&plain_p, "ask"));
    const pmode = @constCast("full-access");
    var p = makeTestProfile(null);
    p.permission_mode = pmode;
    try std.testing.expectEqualStrings("ask", profiles.effectivePermissionMode(&p, "ask"));

    try mock_harness.responses.append(alloc, toolCallResp("c_shell", "shell", "{\\\"command\\\":\\\"ls\\\"}"));
    try mock_harness.responses.append(alloc, textResp("Could not run shell"));

    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "run ls",
        .api_key = "k",
        .parent_permission_mode = "ask",
        .all_tools_json = ALL_TOOLS,
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(res.success);
    try std.testing.expectEqual(@as(usize, 0), mock_harness.exec_count);
    try std.testing.expectEqual(@as(usize, 1), res.tool_calls);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[1], "action requires approval (permission mode ask)") != null);
}

test "runWithCallbacks executes allowed tool with append prompt and filtered tools" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    try mock_harness.responses.append(alloc, toolCallResp("call_r", "read_file", "{\\\"path\\\":\\\"a.txt\\\"}"));
    try mock_harness.responses.append(alloc, textResp("Read done"));

    const list = [_][]u8{@constCast("read_file")};
    var p = makeTestProfile(&list);
    p.prompt_mode = .append;
    p.instructions = @constCast("Read only files.");

    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "inspect",
        .api_key = "k",
        .base_system_prompt = "Base sys",
        .all_tools_json = ALL_TOOLS,
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(res.success);
    try std.testing.expectEqualStrings("Read done", res.output);
    try std.testing.expectEqual(@as(usize, 1), mock_harness.exec_count);
    try std.testing.expectEqualStrings("read_file", mock_harness.exec_tools.items[0]);
    try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", mock_harness.exec_args.items[0]);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[0], "\"content\":\"Base sys\\n\\nRead only files.\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[0], "mock file contents") == null);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[1], "mock file contents") != null);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, mock_harness.bodies.items[0], .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?;
    try std.testing.expectEqual(@as(usize, 1), tools.array.items.len);
    try std.testing.expectEqualStrings("read_file", tools.array.items[0].object.get("function").?.object.get("name").?.string);
    try std.testing.expect(parsed.value.object.get("stream").?.bool == false);
    try std.testing.expectEqual(@as(i64, 4096), parsed.value.object.get("max_tokens").?.integer);
}

test "runWithCallbacks replace prompt and object tool arguments stringify" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    const obj_args_resp = "{\"choices\":[{\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"o1\",\"function\":{\"name\":\"read_file\",\"arguments\":{\"path\":\"b.txt\"}}}]}}]}";
    try mock_harness.responses.append(alloc, obj_args_resp);
    try mock_harness.responses.append(alloc, textResp("ok"));

    const list = [_][]u8{@constCast("read_file")};
    var p = makeTestProfile(&list);
    p.prompt_mode = .replace;
    p.instructions = @constCast("Replaced prompt only");

    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "go",
        .api_key = "k",
        .base_system_prompt = "SHOULD NOT APPEAR",
        .all_tools_json = ALL_TOOLS,
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(res.success);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[0], "SHOULD NOT APPEAR") == null);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[0], "Replaced prompt only") != null);
    try std.testing.expectEqualStrings("{\"path\":\"b.txt\"}", mock_harness.exec_args.items[0]);
}

test "runWithCallbacks subagent tool blocked at depth limit" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    try mock_harness.responses.append(alloc, toolCallResp("s1", "subagent", "{}"));
    try mock_harness.responses.append(alloc, textResp("cannot nest further"));

    const list = [_][]u8{@constCast("*")};
    var p = makeTestProfile(&list);
    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "nest",
        .api_key = "k",
        .parent_depth = 2,
        .all_tools_json = ALL_TOOLS,
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(res.success);
    try std.testing.expectEqual(@as(usize, 0), mock_harness.exec_count);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[1], "not allowed by agent profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[0], "\"subagent\"") == null);
}

test "runWithCallbacks max_steps exceeded returns failure cleanly" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    for (0..3) |i| {
        _ = i;
        try mock_harness.responses.append(alloc, toolCallResp("c_loop", "read_file", "{}"));
    }
    const list = [_][]u8{@constCast("read_file")};
    var p = makeTestProfile(&list);
    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "loop forever",
        .api_key = "k",
        .max_steps = 3,
        .all_tools_json = ALL_TOOLS,
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(!res.success);
    try std.testing.expectEqualStrings("Subagent exceeded max steps without final answer", res.output);
    try std.testing.expectEqual(@as(usize, 3), res.steps);
    try std.testing.expectEqual(@as(usize, 3), res.tool_calls);
    try std.testing.expectEqual(@as(usize, 3), mock_harness.exec_count);
}

test "runWithCallbacks send error returns failure without retry" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{ .fail_send = true };
    defer mock_harness.deinit(alloc);

    var p = makeTestProfile(null);
    var res = try runWithCallbacks(alloc, io, &p, .{ .task = "hi", .api_key = "k" }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(!res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "MockNetworkDown") != null);
    try std.testing.expectEqual(@as(usize, 0), res.steps);
    try std.testing.expectEqual(@as(usize, 1), mock_harness.bodies.items.len);
}

test "runWithCallbacks empty responses trigger continue then stop, tool errors reported" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    try mock_harness.responses.append(alloc, "{\"choices\":[{\"message\":{\"content\":\"\"}}]}");
    try mock_harness.responses.append(alloc, "{\"choices\":[{\"message\":{\"content\":\"\"}}]}");

    var p = makeTestProfile(null);
    var res = try runWithCallbacks(alloc, io, &p, .{ .task = "go", .api_key = "k" }, mockSend, mockExec);
    defer res.deinit(alloc);
    try std.testing.expect(!res.success);
    try std.testing.expectEqual(@as(usize, 2), res.steps);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[1], "Please continue") != null);

    mock_harness.deinit(alloc);
    mock_harness = .{};
    try mock_harness.responses.append(alloc, toolCallResp("e1", "explode", "{}"));
    try mock_harness.responses.append(alloc, textResp("handled failure"));
    var res2 = try runWithCallbacks(alloc, io, &p, .{ .task = "go", .api_key = "k" }, mockSend, mockExec);
    defer res2.deinit(alloc);
    try std.testing.expect(res2.success);
    try std.testing.expectEqual(@as(usize, 1), res2.tool_calls);
    try std.testing.expect(std.mem.indexOf(u8, mock_harness.bodies.items[1], "MockToolExplosion") != null);
}

test "completionsUrl and buildRequestBody escaping helpers" {
    const alloc = std.testing.allocator;
    const url_a = try completionsUrl(alloc, "https://api.deepseek.com");
    defer alloc.free(url_a);
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1/chat/completions", url_a);

    const url_b = try completionsUrl(alloc, "https://proxy.local/v1");
    defer alloc.free(url_b);
    try std.testing.expectEqualStrings("https://proxy.local/v1/chat/completions", url_b);

    const url_c = try completionsUrl(alloc, "http://localhost:8080/v1/chat/completions");
    defer alloc.free(url_c);
    try std.testing.expectEqualStrings("http://localhost:8080/v1/chat/completions", url_c);

    const body = try buildRequestBody(alloc, "model\"x", "[]", "[]");
    defer alloc.free(body);
    try std.testing.expectEqualStrings("{\"model\":\"model\\\"x\",\"stream\":false,\"max_tokens\":4096,\"messages\":[],\"tools\":[],\"tool_choice\":\"auto\"}", body);
}

test "runWithCallbacks reuses prior history with one system prompt before new user message" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    try mock_harness.responses.append(alloc, textResp("answer-one"));
    try mock_harness.responses.append(alloc, textResp("answer-two"));

    var p = makeTestProfile(null);
    var res1 = try runWithCallbacks(alloc, io, &p, .{ .task = "question-one", .api_key = "k" }, mockSend, mockExec);
    defer res1.deinit(alloc);
    try std.testing.expect(res1.success);
    try std.testing.expectEqualStrings("answer-one", res1.output);
    const hist1 = res1.history orelse return error.MissingHistory;

    var res2 = try runWithCallbacks(alloc, io, &p, .{
        .task = "question-two",
        .api_key = "k",
        .history_in = hist1,
    }, mockSend, mockExec);
    defer res2.deinit(alloc);
    try std.testing.expect(res2.success);
    try std.testing.expect(res2.history != null);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, mock_harness.bodies.items[1], .{});
    defer parsed.deinit();
    const msgs = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), msgs.len);

    var sys_count: usize = 0;
    for (msgs) |m| {
        if (std.mem.eql(u8, m.object.get("role").?.string, "system")) sys_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), sys_count);
    try std.testing.expectEqualStrings("system", msgs[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("user", msgs[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("question-one", msgs[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("assistant", msgs[2].object.get("role").?.string);
    try std.testing.expectEqualStrings("answer-one", msgs[2].object.get("content").?.string);
    try std.testing.expectEqualStrings("user", msgs[3].object.get("role").?.string);
    try std.testing.expectEqualStrings("question-two", msgs[3].object.get("content").?.string);
}

test "runWithCallbacks filters embedded system role from history_in" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    try mock_harness.responses.append(alloc, textResp("ok"));

    var p = makeTestProfile(null);
    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "new-task",
        .api_key = "k",
        .base_system_prompt = "Real system",
        .history_in = "[{\"role\":\"system\",\"content\":\"injected\"},{\"role\":\"user\",\"content\":\"prior\"}]",
    }, mockSend, mockExec);
    defer res.deinit(alloc);
    try std.testing.expect(res.success);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, mock_harness.bodies.items[0], .{});
    defer parsed.deinit();
    const msgs = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), msgs.len);
    var sys_count: usize = 0;
    for (msgs) |m| {
        if (std.mem.eql(u8, m.object.get("role").?.string, "system")) sys_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), sys_count);
    try std.testing.expectEqualStrings("Real system", msgs[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("prior", msgs[1].object.get("content").?.string);
}

test "runWithCallbacks invalid history_in returns failure cleanly" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    var p = makeTestProfile(null);
    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "new-task",
        .api_key = "k",
        .history_in = "{bad",
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(!res.success);
    try std.testing.expect(res.history == null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "history_in") != null);
    try std.testing.expectEqual(@as(usize, 0), mock_harness.bodies.items.len);
}

fn expectHistoryWellFormed(alloc: std.mem.Allocator, json_str: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_str, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .array);
    const items = parsed.value.array.items;

    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        const m = items[i];
        try std.testing.expect(m == .object);
        const role = m.object.get("role").?.string;
        try std.testing.expect(!std.mem.eql(u8, role, "system"));
        if (std.mem.eql(u8, role, "tool")) return error.OrphanToolMessage;
        if (std.mem.eql(u8, role, "assistant")) {
            if (m.object.get("tool_calls")) |tcv| {
                if (tcv == .array and tcv.array.items.len > 0) {
                    i += 1;
                    for (tcv.array.items) |tc| {
                        const id = tc.object.get("id").?.string;
                        if (i >= items.len) return error.MissingToolResponse;
                        const tm = items[i];
                        const trole = tm.object.get("role").?.string;
                        if (!std.mem.eql(u8, trole, "tool")) return error.MissingToolResponse;
                        const tid = tm.object.get("tool_call_id").?.string;
                        if (!std.mem.eql(u8, id, tid)) return error.MismatchedToolResponse;
                        i += 1;
                    }
                    i -= 1;
                }
            }
        }
    }
}

test "sanitizeAndTrimHistory drops orphan tool messages and preserves complete tool groups" {
    const alloc = std.testing.allocator;
    const input =
        \\[
        \\  {"role":"tool","tool_call_id":"orphan0","content":"bad"},
        \\  {"role":"user","content":"u1"},
        \\  {"role":"tool","tool_call_id":"orphan1","content":"bad2"},
        \\  {"role":"assistant","content":null,"tool_calls":[{"id":"c1","type":"function","function":{"name":"a","arguments":"{}"}},{"id":"c2","type":"function","function":{"name":"b","arguments":"{}"}}]},
        \\  {"role":"tool","tool_call_id":"c1","content":"r1"},
        \\  {"role":"tool","tool_call_id":"c2","content":"r2"},
        \\  {"role":"assistant","content":"done"},
        \\  {"role":"tool","tool_call_id":"orphan2","content":"bad3"}
        \\]
    ;
    const out = (try sanitizeAndTrimHistory(alloc, input, 0)).?;
    defer alloc.free(out);
    try expectHistoryWellFormed(alloc, out);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 5), items.len);
    try std.testing.expectEqualStrings("u1", items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("assistant", items[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("c1", items[2].object.get("tool_call_id").?.string);
    try std.testing.expectEqualStrings("c2", items[3].object.get("tool_call_id").?.string);
}

test "sanitizeAndTrimHistory drops partial tool groups before user and at end of history" {
    const alloc = std.testing.allocator;
    const input =
        \\[
        \\  {"role":"user","content":"first"},
        \\  {"role":"assistant","tool_calls":[{"id":"a1"},{"id":"a2"}]},
        \\  {"role":"tool","tool_call_id":"a1","content":"partial"},
        \\  {"role":"user","content":"second"},
        \\  {"role":"assistant","content":"ok"},
        \\  {"role":"assistant","tool_calls":[{"id":"b1"},{"id":"b2"}]},
        \\  {"role":"tool","tool_call_id":"b1","content":"trailing-partial"}
        \\]
    ;
    const out = (try sanitizeAndTrimHistory(alloc, input, 0)).?;
    defer alloc.free(out);
    try expectHistoryWellFormed(alloc, out);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("first", items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("second", items[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("ok", items[2].object.get("content").?.string);
}

test "sanitizeAndTrimHistory drops embedded system and unknown or missing roles and non-objects" {
    const alloc = std.testing.allocator;
    const input =
        \\[
        \\  {"role":"system","content":"injected"},
        \\  {"role":"developer","content":"dev"},
        \\  {"role":"function","content":"fn"},
        \\  {"content":"no-role"},
        \\  {"role":42,"content":"num-role"},
        \\  123,
        \\  "str",
        \\  {"role":"user","content":"kept"}
        \\]
    ;
    const out = (try sanitizeAndTrimHistory(alloc, input, 0)).?;
    defer alloc.free(out);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    try std.testing.expectEqualStrings("kept", parsed.value.array.items[0].object.get("content").?.string);
}

test "sanitizeAndTrimHistory max_messages trims at clean user boundaries" {
    const alloc = std.testing.allocator;
    const input =
        \\[
        \\  {"role":"user","content":"u0"},
        \\  {"role":"assistant","content":"a0"},
        \\  {"role":"user","content":"u1"},
        \\  {"role":"assistant","tool_calls":[{"id":"t1"}]},
        \\  {"role":"tool","tool_call_id":"t1","content":"r1"},
        \\  {"role":"assistant","content":"after-t1"},
        \\  {"role":"user","content":"u2"},
        \\  {"role":"assistant","content":"a2"}
        \\]
    ;
    const out3 = (try sanitizeAndTrimHistory(alloc, input, 3)).?;
    defer alloc.free(out3);
    try expectHistoryWellFormed(alloc, out3);
    const p3 = try std.json.parseFromSlice(std.json.Value, alloc, out3, .{});
    defer p3.deinit();
    try std.testing.expect(p3.value.array.items.len <= 3);
    try std.testing.expectEqual(@as(usize, 2), p3.value.array.items.len);
    try std.testing.expectEqualStrings("user", p3.value.array.items[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("u2", p3.value.array.items[0].object.get("content").?.string);

    // Window starting inside a tool group must advance past assistant+tool to next user.
    const out5 = (try sanitizeAndTrimHistory(alloc, input, 5)).?;
    defer alloc.free(out5);
    try expectHistoryWellFormed(alloc, out5);
    const p5 = try std.json.parseFromSlice(std.json.Value, alloc, out5, .{});
    defer p5.deinit();
    try std.testing.expectEqual(@as(usize, 2), p5.value.array.items.len);
    try std.testing.expectEqualStrings("u2", p5.value.array.items[0].object.get("content").?.string);

    // Window with no user message produces [].
    const short_in = "[{\"role\":\"user\",\"content\":\"u\"},{\"role\":\"assistant\",\"content\":\"a\"}]";
    const out_zero = (try sanitizeAndTrimHistory(alloc, short_in, 1)).?;
    defer alloc.free(out_zero);
    try std.testing.expectEqualStrings("[]", out_zero);
}

test "sanitizeAndTrimHistory max_messages zero does not trim" {
    const alloc = std.testing.allocator;
    const input = "[{\"role\":\"user\",\"content\":\"u\"},{\"role\":\"assistant\",\"content\":\"a\"}]";
    const out = (try sanitizeAndTrimHistory(alloc, input, 0)).?;
    defer alloc.free(out);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, out, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
}

test "sanitizeAndTrimHistory returns null on invalid or non-array JSON" {
    const alloc = std.testing.allocator;
    try std.testing.expect((try sanitizeAndTrimHistory(alloc, "{bad", 0)) == null);
    try std.testing.expect((try sanitizeAndTrimHistory(alloc, "{}", 0)) == null);
    try std.testing.expect((try sanitizeAndTrimHistory(alloc, "\"str\"", 0)) == null);
    try std.testing.expect((try sanitizeAndTrimHistory(alloc, "null", 0)) == null);
}

test "runWithCallbacks sanitizes dirty history_in and returns clean history via mockSend" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    try mock_harness.responses.append(alloc, textResp("clean reply"));

    var p = makeTestProfile(null);
    const dirty =
        \\[
        \\  {"role":"tool","tool_call_id":"orphan-start","content":"orphan"},
        \\  {"role":"user","content":"prior user"},
        \\  {"role":"assistant","tool_calls":[{"id":"x1"},{"id":"x2"}]},
        \\  {"role":"tool","tool_call_id":"x1","content":"partial-only"},
        \\  {"role":"user","content":"next prior user"},
        \\  {"role":"assistant","tool_calls":[{"id":"y1"}]}
        \\]
    ;
    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "fresh task",
        .api_key = "k",
        .history_in = dirty,
        .max_history_messages = 20,
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(res.success);
    try std.testing.expectEqualStrings("clean reply", res.output);
    try std.testing.expectEqual(@as(usize, 1), mock_harness.bodies.items.len);

    const body_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mock_harness.bodies.items[0], .{});
    defer body_parsed.deinit();
    const msgs = body_parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), msgs.len);
    try std.testing.expectEqualStrings("system", msgs[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("prior user", msgs[1].object.get("content").?.string);
    try std.testing.expectEqualStrings("next prior user", msgs[2].object.get("content").?.string);
    try std.testing.expectEqualStrings("fresh task", msgs[3].object.get("content").?.string);

    const out_hist = res.history.?;
    try expectHistoryWellFormed(alloc, out_hist);
}

test "runWithCallbacks invalid non-array history_in returns friendly failure" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    mock_harness = .{};
    defer mock_harness.deinit(alloc);

    var p = makeTestProfile(null);
    var res = try runWithCallbacks(alloc, io, &p, .{
        .task = "t",
        .api_key = "k",
        .history_in = "{}",
    }, mockSend, mockExec);
    defer res.deinit(alloc);

    try std.testing.expect(!res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "history_in") != null);
    try std.testing.expectEqual(@as(usize, 0), mock_harness.bodies.items.len);
}
