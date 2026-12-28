//! Minimal streaming chat-completions client (SSE + tool_calls accumulation).

const std = @import("std");

pub const ToolCall = struct {
    id: []u8,
    name: []u8,
    arguments: []u8,

    pub fn deinit(self: *ToolCall, alloc: std.mem.Allocator) void {
        alloc.free(self.id);
        alloc.free(self.name);
        alloc.free(self.arguments);
        self.* = undefined;
    }
};

pub const Usage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
};

pub const StreamResult = struct {
    content: []u8,
    reasoning: []u8,
    tool_calls: []ToolCall,
    finish_reason: []u8,
    usage: Usage,

    pub fn deinit(self: *StreamResult, alloc: std.mem.Allocator) void {
        alloc.free(self.content);
        alloc.free(self.reasoning);
        for (self.tool_calls) |*tc| tc.deinit(alloc);
        alloc.free(self.tool_calls);
        alloc.free(self.finish_reason);
        self.* = undefined;
    }
};

pub const DeltaHandler = struct {
    ctx: ?*anyopaque = null,
    on_content: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    on_reasoning: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
};

const ToolAcc = struct {
    index: u64,
    used: bool = false,
    id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *ToolAcc, alloc: std.mem.Allocator) void {
        self.id.deinit(alloc);
        self.name.deinit(alloc);
        self.arguments.deinit(alloc);
    }
};

pub const SseAccumulator = struct {
    alloc: std.mem.Allocator,
    line_buf: std.ArrayList(u8) = .empty,
    event_data: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    finish_reason: std.ArrayList(u8) = .empty,
    tool_accs: std.ArrayList(ToolAcc) = .empty,
    usage: Usage = .{},
    done: bool = false,
    finish_seen: bool = false,
    finished: bool = false,

    pub fn init(alloc: std.mem.Allocator) SseAccumulator {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *SseAccumulator) void {
        self.line_buf.deinit(self.alloc);
        self.event_data.deinit(self.alloc);
        self.content.deinit(self.alloc);
        self.reasoning.deinit(self.alloc);
        self.finish_reason.deinit(self.alloc);
        for (self.tool_accs.items) |*ta| ta.deinit(self.alloc);
        self.tool_accs.deinit(self.alloc);
        const alloc = self.alloc;
        self.* = .{ .alloc = alloc, .finished = true };
    }

    pub fn feed(self: *SseAccumulator, bytes: []const u8, handler: DeltaHandler) !void {
        for (bytes) |b| {
            if (b == '\n') {
                try self.handleLine(handler);
                self.line_buf.clearRetainingCapacity();
            } else {
                try self.line_buf.append(self.alloc, b);
            }
        }
    }

    pub fn flushPending(self: *SseAccumulator, handler: DeltaHandler) !void {
        if (self.line_buf.items.len > 0) {
            try self.handleLine(handler);
            self.line_buf.clearRetainingCapacity();
        }
        try self.flushEvent(handler);
    }

    pub fn build(self: *SseAccumulator) !StreamResult {
        try self.flushPending(.{});
        self.finished = true;

        var tc_list = std.ArrayList(ToolCall).empty;
        defer tc_list.deinit(self.alloc);
        errdefer {
            for (tc_list.items) |*tc| tc.deinit(self.alloc);
        }

        for (self.tool_accs.items) |*ta| {
            if (!ta.used) continue;
            const id = try ta.id.toOwnedSlice(self.alloc);
            errdefer self.alloc.free(id);
            const name = try ta.name.toOwnedSlice(self.alloc);
            errdefer self.alloc.free(name);
            const arguments = try ta.arguments.toOwnedSlice(self.alloc);
            errdefer self.alloc.free(arguments);
            try tc_list.append(self.alloc, .{
                .id = id,
                .name = name,
                .arguments = arguments,
            });
        }

        const content = try self.content.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(content);
        const reasoning = try self.reasoning.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(reasoning);
        const finish_reason = try self.finish_reason.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(finish_reason);
        const tool_calls = try tc_list.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(tool_calls);

        self.clearAccumulated();
        return .{
            .content = content,
            .reasoning = reasoning,
            .tool_calls = tool_calls,
            .finish_reason = finish_reason,
            .usage = self.usage,
        };
    }

    fn clearAccumulated(self: *SseAccumulator) void {
        for (self.tool_accs.items) |*ta| ta.deinit(self.alloc);
        self.tool_accs.clearRetainingCapacity();
    }

    fn handleLine(self: *SseAccumulator, handler: DeltaHandler) !void {
        var line = self.line_buf.items;
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];

        if (line.len == 0) {
            try self.flushEvent(handler);
            return;
        }
        if (line[0] == ':') return;
        if (std.mem.startsWith(u8, line, "data:")) {
            var payload = line[5..];
            if (payload.len > 0 and payload[0] == ' ') payload = payload[1..];
            if (self.has_data) try self.event_data.append(self.alloc, '\n');
            try self.event_data.appendSlice(self.alloc, payload);
            self.has_data = true;
        }
    }

    fn flushEvent(self: *SseAccumulator, handler: DeltaHandler) !void {
        if (!self.has_data) return;
        defer {
            self.event_data.clearRetainingCapacity();
            self.has_data = false;
        }

        const payload = std.mem.trim(u8, self.event_data.items, " \t\r\n");
        if (payload.len == 0) return;
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.done = true;
            return;
        }

        var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, payload, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const root = parsed.value.object;

        if (root.get("usage")) |usage_val| {
            if (usage_val == .object) {
                if (getUint(usage_val.object.get("prompt_tokens"))) |v| self.usage.input_tokens = v;
                if (getUint(usage_val.object.get("completion_tokens"))) |v| self.usage.output_tokens = v;
            }
        }

        const choices_val = root.get("choices") orelse return;
        if (choices_val != .array) return;
        for (choices_val.array.items) |choice_val| {
            if (choice_val != .object) continue;
            const choice = choice_val.object;

            if (choice.get("finish_reason")) |fr| {
                if (fr == .string and fr.string.len > 0) {
                    self.finish_reason.clearRetainingCapacity();
                    try self.finish_reason.appendSlice(self.alloc, fr.string);
                    self.finish_seen = true;
                }
            }

            const delta_val = choice.get("delta") orelse continue;
            if (delta_val != .object) continue;
            const delta = delta_val.object;

            if (delta.get("content")) |c| {
                if (c == .string and c.string.len > 0) {
                    try self.content.appendSlice(self.alloc, c.string);
                    if (handler.on_content) |cb| cb(handler.ctx, c.string);
                }
            }

            const r_val = delta.get("reasoning_content") orelse delta.get("reasoning");
            if (r_val) |r| {
                if (r == .string and r.string.len > 0) {
                    try self.reasoning.appendSlice(self.alloc, r.string);
                    if (handler.on_reasoning) |cb| cb(handler.ctx, r.string);
                }
            }

            if (delta.get("tool_calls")) |tc_val| {
                if (tc_val == .array) {
                    for (tc_val.array.items) |item| {
                        if (item != .object) continue;
                        const obj = item.object;
                        const idx_u64 = getUint(obj.get("index")) orelse 0;
                        if (idx_u64 > 65535) continue;
                        while (self.tool_accs.items.len <= idx_u64) {
                            try self.tool_accs.append(self.alloc, .{
                                .index = @intCast(self.tool_accs.items.len),
                            });
                        }
                        const ta = &self.tool_accs.items[idx_u64];
                        ta.used = true;

                        if (obj.get("id")) |id_v| {
                            if (id_v == .string and id_v.string.len > 0) {
                                ta.id.clearRetainingCapacity();
                                try ta.id.appendSlice(self.alloc, id_v.string);
                            }
                        }
                        if (obj.get("function")) |fn_v| {
                            if (fn_v == .object) {
                                if (fn_v.object.get("name")) |n| {
                                    if (n == .string and n.string.len > 0) {
                                        try ta.name.appendSlice(self.alloc, n.string);
                                    }
                                }
                                if (fn_v.object.get("arguments")) |a| {
                                    if (a == .string and a.string.len > 0) {
                                        try ta.arguments.appendSlice(self.alloc, a.string);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    fn getUint(v: ?std.json.Value) ?u64 {
        const val = v orelse return null;
        if (val != .integer or val.integer < 0) return null;
        return @intCast(val.integer);
    }
};

pub const StreamOptions = struct {
    endpoint: []const u8 = "https://api.deepseek.com",
    model: []const u8,
    messages_json: []const u8,
    tools_json: ?[]const u8 = null,
    max_tokens: u32 = 8192,
    temperature: ?f32 = null,
    stream_usage: bool = true,
    stop_flag: ?*std.atomic.Value(bool) = null,
};

pub fn buildEndpointUrl(alloc: std.mem.Allocator, endpoint: []const u8) ![]u8 {
    var ep = endpoint;
    while (ep.len > 1 and ep[ep.len - 1] == '/') ep = ep[0 .. ep.len - 1];
    if (std.mem.endsWith(u8, ep, "/chat/completions")) return alloc.dupe(u8, ep);
    if (std.mem.endsWith(u8, ep, "/v1")) {
        return std.fmt.allocPrint(alloc, "{s}/chat/completions", .{ep});
    }
    return std.fmt.allocPrint(alloc, "{s}/v1/chat/completions", .{ep});
}

fn appendJsonString(list: *std.ArrayList(u8), alloc: std.mem.Allocator, s: []const u8) !void {
    const hex = "0123456789ABCDEF";
    try list.append(alloc, '"');
    for (s) |c| {
        switch (c) {
            '"' => try list.appendSlice(alloc, "\\\""),
            '\\' => try list.appendSlice(alloc, "\\\\"),
            '\n' => try list.appendSlice(alloc, "\\n"),
            '\r' => try list.appendSlice(alloc, "\\r"),
            '\t' => try list.appendSlice(alloc, "\\t"),
            0x08 => try list.appendSlice(alloc, "\\b"),
            0x0c => try list.appendSlice(alloc, "\\f"),
            0x00...0x07, 0x0b, 0x0e...0x1f => {
                try list.appendSlice(alloc, "\\u00");
                try list.append(alloc, hex[c >> 4]);
                try list.append(alloc, hex[c & 0x0f]);
            },
            else => try list.append(alloc, c),
        }
    }
    try list.append(alloc, '"');
}

pub fn buildRequestBody(alloc: std.mem.Allocator, opts: StreamOptions) ![]u8 {
    var body = std.ArrayList(u8).empty;
    errdefer body.deinit(alloc);

    try body.appendSlice(alloc, "{\"model\":");
    try appendJsonString(&body, alloc, opts.model);
    try body.appendSlice(alloc, ",\"messages\":");
    try body.appendSlice(alloc, opts.messages_json);
    try body.appendSlice(alloc, ",\"stream\":true,\"max_tokens\":");
    var num_buf: [64]u8 = undefined;
    const mt = try std.fmt.bufPrint(&num_buf, "{d}", .{opts.max_tokens});
    try body.appendSlice(alloc, mt);

    if (opts.temperature) |t| {
        try body.appendSlice(alloc, ",\"temperature\":");
        const ts = try std.fmt.bufPrint(&num_buf, "{d}", .{t});
        try body.appendSlice(alloc, ts);
    }

    if (opts.tools_json) |tj| {
        if (tj.len > 2) {
            try body.appendSlice(alloc, ",\"tools\":");
            try body.appendSlice(alloc, tj);
            try body.appendSlice(alloc, ",\"tool_choice\":\"auto\"");
        }
    }

    if (opts.stream_usage) {
        try body.appendSlice(alloc, ",\"stream_options\":{\"include_usage\":true}");
    }
    try body.append(alloc, '}');
    return body.toOwnedSlice(alloc);
}

pub fn streamChat(
    alloc: std.mem.Allocator,
    io: std.Io,
    api_key: []const u8,
    opts: StreamOptions,
    handler: DeltaHandler,
) !StreamResult {
    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer client.deinit();

    const url = try buildEndpointUrl(alloc, opts.endpoint);
    defer alloc.free(url);
    const uri = try std.Uri.parse(url);

    const body = try buildRequestBody(alloc, opts);
    defer alloc.free(body);

    const auth_value = try std.fmt.allocPrint(alloc, "Bearer {s}", .{api_key});
    defer alloc.free(auth_value);
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = auth_value },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "Accept", .value = "text/event-stream" },
    };

    var request = try client.request(.POST, uri, .{ .extra_headers = &headers });
    defer request.deinit();
    try request.sendBodyComplete(body);

    var redirect_buf: [8192]u8 = undefined;
    var response = try request.receiveHead(&redirect_buf);
    const status = @backingInt(response.head.status);

    const transfer_buffer = try alloc.alloc(u8, 8192);
    defer alloc.free(transfer_buffer);
    const body_reader = response.reader(transfer_buffer);

    if (status < 200 or status >= 300) {
        var err_buf: [4096]u8 = undefined;
        _ = body_reader.readSliceShort(&err_buf) catch 0;
        return error.HttpStatusError;
    }

    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    while (!acc.done) {
        if (opts.stop_flag) |flag| {
            if (flag.load(.acquire)) break;
        }
        const chunk = body_reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (chunk.len == 0) break;
        try acc.feed(chunk, handler);
        body_reader.toss(chunk.len);
    }

    return try acc.build();
}

test {
    std.testing.refAllDecls(@This());
    _ = &streamChat;
}

test "content deltas fed one byte at a time reconstruct Chinese UTF-8" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const CbCtx = struct {
        calls: std.ArrayList([]u8) = .empty,
        fn cb(ctx: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls.append(std.testing.allocator, std.testing.allocator.dupe(u8, text) catch unreachable) catch unreachable;
        }
    };
    var cap = CbCtx{};
    defer {
        for (cap.calls.items) |item| alloc.free(item);
        cap.calls.deinit(alloc);
    }

    const sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"世界\\n第二行\"}}]}\n\n" ++
        "data: [DONE]\n\n";

    for (sse) |b| {
        try acc.feed(&.{b}, .{ .ctx = &cap, .on_content = CbCtx.cb });
    }

    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("你好世界\n第二行", res.content);
    try std.testing.expectEqualStrings("", res.finish_reason);
    try std.testing.expect(acc.done);
    try std.testing.expectEqual(@as(usize, 2), cap.calls.items.len);
}

test "CRLF line endings comments and event fields ignored" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const sse =
        ": ping\r\n" ++
        "event: message\r\n" ++
        "id: 123\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\r\n" ++
        "\r\n" ++
        ": keep-alive\r\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\" there\"}}]}\r\n" ++
        "\r\n" ++
        "data: [DONE]\r\n\r\n";

    try acc.feed(sse, .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("hi there", res.content);
    try std.testing.expect(acc.done);
}

test "multi-line data fields in one event joined with newline" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\n" ++
        "data: \"multi\"}}]}\n\n";
    try acc.feed(sse, .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("multi", res.content);
}

test "data DONE sets done and finish_reason stop" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    try acc.feed("data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n", .{});
    try std.testing.expect(!acc.done);
    try std.testing.expect(acc.finish_seen);
    try acc.feed("data: [DONE]", .{});
    try std.testing.expect(!acc.done);
    try acc.feed("\n\n", .{});
    try std.testing.expect(acc.done);

    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("stop", res.finish_reason);
    try std.testing.expectEqualStrings("ok", res.content);
}

test "reasoning_content callbacks and reasoning fallback" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const CbCtx = struct {
        log: std.ArrayList(u8) = .empty,
        fn cb(ctx: ?*anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.log.appendSlice(std.testing.allocator, text) catch unreachable;
        }
    };
    var cbctx = CbCtx{};
    defer cbctx.log.deinit(alloc);

    const sse =
        "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Think \"}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"reasoning\":\"more\",\"content\":\"A\"}}]}\n\n";
    try acc.feed(sse, .{ .ctx = &cbctx, .on_reasoning = CbCtx.cb });

    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("Think more", res.reasoning);
    try std.testing.expectEqualStrings("Think more", cbctx.log.items);
    try std.testing.expectEqualStrings("A", res.content);
}

test "interleaved tool_calls merge by index and sort ascending" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const sse =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"file_read\",\"arguments\":\"\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_2\",\"function\":{\"name\":\"web_search\",\"arguments\":\"{\\\"q\\\":\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"pa\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"\\\"x\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\".txt\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n\n" ++
        "data: [DONE]\n\n";

    try acc.feed(sse, .{});
    var res = try acc.build();
    defer res.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), res.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", res.tool_calls[0].id);
    try std.testing.expectEqualStrings("file_read", res.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", res.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("call_2", res.tool_calls[1].id);
    try std.testing.expectEqualStrings("web_search", res.tool_calls[1].name);
    try std.testing.expectEqualStrings("{\"q\":\"x\"}", res.tool_calls[1].arguments);
    try std.testing.expectEqualStrings("tool_calls", res.finish_reason);
}

test "out-of-order tool index without id creates slot" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const sse =
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":2,\"function\":{\"arguments\":\"{}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"f\"}}]}}]}\n\n";
    try acc.feed(sse, .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), res.tool_calls.len);
    try std.testing.expectEqualStrings("a", res.tool_calls[0].id);
    try std.testing.expectEqualStrings("f", res.tool_calls[0].name);
    try std.testing.expectEqualStrings("", res.tool_calls[0].arguments);
    try std.testing.expectEqualStrings("{}", res.tool_calls[1].arguments);
}

test "malformed JSON and non-object JSON skipped without losing subsequent content" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}\n\n" ++
        "data: {not valid json\n\n" ++
        "data: [1, 2, 3]\n\n" ++
        "data: null\n\n" ++
        "data: \"just a string\"\n\n" ++
        "data: {}\n\n" ++
        "data: {\"choices\":[{\"delta\":{\"content\":\"second\"}}]}\n\n";
    try acc.feed(sse, .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("firstsecond", res.content);
}

test "usage extraction from final chunk" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    const sse =
        "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":123,\"completion_tokens\":45,\"total_tokens\":168}}\n\n" ++
        "data: [DONE]\n\n";
    try acc.feed(sse, .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 123), res.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 45), res.usage.output_tokens);
}

test "missing finish_reason defaults to empty string" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();
    try acc.feed("data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\n", .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("", res.finish_reason);
}

test "build flushes un-terminated event and flushPending is idempotent" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();

    try acc.feed("data: {\"choices\":[{\"delta\":{\"content\":\"tail\"}}]}", .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("tail", res.content);
    try std.testing.expectEqual(@as(usize, 0), acc.tool_accs.items.len);
    acc.deinit();
}

test "build without trailing newline on DONE" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();
    try acc.feed("data: {\"choices\":[{\"delta\":{\"content\":\"a\"}}]}\n\ndata: [DONE]", .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("a", res.content);
    try std.testing.expect(acc.done);
}

test "multiple choices in one event all processed" {
    const alloc = std.testing.allocator;
    var acc = SseAccumulator.init(alloc);
    defer acc.deinit();
    try acc.feed("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"x\"}},{\"index\":1,\"delta\":{\"content\":\"y\"}}]}\n\n", .{});
    var res = try acc.build();
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("xy", res.content);
}

test "endpoint URL normalization" {
    const alloc = std.testing.allocator;
    const url_a = try buildEndpointUrl(alloc, "https://api.deepseek.com");
    defer alloc.free(url_a);
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1/chat/completions", url_a);

    const url_b = try buildEndpointUrl(alloc, "https://api.deepseek.com/v1");
    defer alloc.free(url_b);
    try std.testing.expectEqualStrings("https://api.deepseek.com/v1/chat/completions", url_b);

    const url_c = try buildEndpointUrl(alloc, "http://127.0.0.1:8080/v1/chat/completions");
    defer alloc.free(url_c);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/v1/chat/completions", url_c);

    const url_d = try buildEndpointUrl(alloc, "http://127.0.0.1:8080/v1/");
    defer alloc.free(url_d);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/v1/chat/completions", url_d);
}

test "buildRequestBody includes tools tool_choice stream and temperature" {
    const alloc = std.testing.allocator;
    const body = try buildRequestBody(alloc, .{
        .model = "deepseek-chat",
        .messages_json = "[{\"role\":\"user\",\"content\":\"hi\"}]",
        .tools_json = "[{\"type\":\"function\"}]",
        .max_tokens = 1024,
        .temperature = 0.7,
        .stream_usage = true,
    });
    defer alloc.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"deepseek-chat\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":1024") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[{\"type\":\"function\"}]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\":\"auto\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream_options\":{\"include_usage\":true}") != null);

    const body2 = try buildRequestBody(alloc, .{
        .model = "m",
        .messages_json = "[]",
        .tools_json = "[]",
        .stream_usage = false,
    });
    defer alloc.free(body2);
    try std.testing.expect(std.mem.indexOf(u8, body2, "\"tools\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body2, "\"stream_options\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body2, "\"temperature\"") == null);
}
