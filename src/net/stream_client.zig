const std = @import("std");
const http = std.http;

const RateLimiter = @import("http_client.zig").RateLimiter;
const CircuitBreaker = @import("http_client.zig").CircuitBreaker;
const CacheConfig = @import("http_client.zig").CacheConfig;

fn humanHttpBody(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const plain = try inflateHttpBody(allocator, raw);
    defer allocator.free(plain);
    if (jsonStringField(plain, "message")) |msg| return allocator.dupe(u8, msg);
    if (jsonStringField(plain, "error")) |msg| return allocator.dupe(u8, msg);
    return sanitizeVisible(allocator, plain);
}

fn inflateHttpBody(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (!(raw.len >= 2 and raw[0] == 0x1f and raw[1] == 0x8b)) return allocator.dupe(u8, raw);
    var src = std.Io.Reader.fixed(raw);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress: http.Decompress = undefined;
    const reader = http.Decompress.init(&decompress, &src, &window, .gzip);
    return reader.allocRemaining(allocator, .limited(8192)) catch allocator.dupe(u8, "");
}

fn jsonStringField(json: []const u8, field: []const u8) ?[]const u8 {
    var key_buf: [80]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "\"{s}\"", .{field}) catch return null;
    const at = std.mem.indexOf(u8, json, key) orelse return null;
    var i = at + key.len;
    while (i < json.len and (json[i] == ' ' or json[i] == ':')) i += 1;
    if (i >= json.len or json[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < json.len and json[i] != '"') : (i += 1) {
        if (json[i] == '\\' and i + 1 < json.len) i += 1;
    }
    if (i > json.len) return null;
    return json[start..@min(i, json.len)];
}

fn sanitizeVisible(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > raw.len) break;
        _ = std.unicode.utf8Decode(raw[i..][0..len]) catch {
            i += 1;
            continue;
        };
        if (len == 1) {
            const c = raw[i];
            if (c == '\n' or c == '\t' or (c >= 32 and c < 127)) try out.append(allocator, c);
        } else {
            try out.appendSlice(allocator, raw[i..][0..len]);
        }
        i += len;
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    const owned = if (trimmed.len == 0)
        try allocator.dupe(u8, "request failed")
    else
        try allocator.dupe(u8, trimmed);
    out.deinit(allocator);
    return owned;
}

test "humanHttpBody reads a json error message" {
    const alloc = std.testing.allocator;
    const text = try humanHttpBody(alloc, "{\"error\":{\"message\":\"Authentication Fails\",\"type\":\"authentication_error\"}}");
    defer alloc.free(text);
    try std.testing.expectEqualStrings("Authentication Fails", text);
}

test "humanHttpBody drops binary noise" {
    const alloc = std.testing.allocator;
    const text = try humanHttpBody(alloc, "\x1f\x00\xffok");
    defer alloc.free(text);
    try std.testing.expectEqualStrings("ok", text);
}

fn escapeJsonString(allocator: std.mem.Allocator, input: []const u8, output: *std.ArrayList(u8)) !void {
    for (input) |c| {
        switch (c) {
            '"' => try output.appendSlice(allocator, "\\\""),
            '\\' => try output.appendSlice(allocator, "\\\\"),
            '\n' => try output.appendSlice(allocator, "\\n"),
            '\r' => try output.appendSlice(allocator, "\\r"),
            '\t' => try output.appendSlice(allocator, "\\t"),
            else => try output.append(allocator, c),
        }
    }
}

pub const CtxItem = struct { role: []const u8, content: []const u8 };

pub const ThinkingConfig = struct {
    enabled: bool = true,
    render_inline: bool = true,
};

pub const DeepSeekStreamClient = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    rate_limiter: ?*RateLimiter = null,
    circuit_breaker: ?*CircuitBreaker = null,
    http_client: http.Client,
    endpoint: []const u8 = "https://api.deepseek.com/chat/completions",
    last_http_status: u16 = 0,
    last_http_body: ?[]u8 = null,
    request: ?http.Client.Request = null,
    response: ?http.Client.Response = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        rate_limiter: ?*RateLimiter,
        circuit_breaker: ?*CircuitBreaker,
    ) DeepSeekStreamClient {
        return .{
            .allocator = allocator,
            .io = io,
            .rate_limiter = rate_limiter,
            .circuit_breaker = circuit_breaker,
            .http_client = http.Client{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *DeepSeekStreamClient) void {
        if (self.last_http_body) |b| self.allocator.free(b);
        if (self.request) |*req| {
            req.deinit();
            self.request = null;
        }
        self.response = null;
        self.http_client.deinit();
    }

    fn captureErrorBody(self: *DeepSeekStreamClient, response: *http.Client.Response, status: u16) void {
        var err_reader_buf: [4096]u8 = undefined;
        const err_reader = response.reader(&err_reader_buf);
        const raw = err_reader.allocRemaining(self.allocator, .limited(4096)) catch null;
        defer if (raw) |body| self.allocator.free(body);
        const text = humanHttpBody(self.allocator, raw orelse "") catch return;
        if (self.last_http_body) |old| self.allocator.free(old);
        self.last_http_body = text;
        self.last_http_status = status;
    }

    pub const StreamEvent = struct {
        content: []const u8,
        done: bool = false,
    };

    pub fn streamMessage(
        self: *DeepSeekStreamClient,
        api_key: []const u8,
        prompt: []const u8,
        context: []const CtxItem,
        model: []const u8,
        cache_decision: anytype,
        system_prompt: []const u8,
        reasoning_effort: ?[]const u8,
    ) !StreamIterator {
        if (self.circuit_breaker) |cb| {
            if (cb.isOpen()) return error.CircuitOpen;
        }

        if (self.rate_limiter) |rl| {
            try rl.wait();
        }

        const completions_uri = if (std.mem.endsWith(u8, self.endpoint, "/v1"))
            std.fmt.allocPrint(self.allocator, "{s}/chat/completions", .{self.endpoint}) catch return error.AllocationFailed
        else
            std.fmt.allocPrint(self.allocator, "{s}/v1/chat/completions", .{self.endpoint}) catch return error.AllocationFailed;
        defer self.allocator.free(completions_uri);
        const uri = std.Uri.parse(completions_uri) catch return error.InvalidUri;

        const max_tokens = maxTokensForModel(model);
        const body = try self.buildRequestBody(prompt, context, model, cache_decision, system_prompt, reasoning_effort, true, max_tokens);
        defer self.allocator.free(body);

        const auth_value = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{api_key});
        defer self.allocator.free(auth_value);

        const headers = [_]http.Header{
            .{ .name = "Authorization", .value = auth_value },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "text/event-stream" },
        };

        // Load system CA certificates on first HTTPS request. Zig's http.Client
        // starts with an empty bundle, so TLS handshake would fail otherwise.
        if (!@import("builtin").target.cpu.arch.isWasm()) {
            if (self.http_client.ca_bundle.bytes.items.len == 0) {
                var bundle = std.crypto.Certificate.Bundle.empty;
                const now = std.Io.Timestamp.now(self.io, .real);
                try bundle.rescan(self.allocator, self.io, now);
                self.http_client.ca_bundle = bundle;
            }
        }

        if (self.request) |*req| {
            req.deinit();
            self.request = null;
        }
        self.response = null;

        self.request = try self.http_client.request(.POST, uri, .{
            .extra_headers = &headers,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
        });
        const req = &self.request.?;

        try req.sendBodyComplete(body);

        var redirect_buf: [8192]u8 = undefined;
        self.response = try req.receiveHead(&redirect_buf);
        const response = &self.response.?;

        const status = @intFromEnum(response.head.status);
        if (status < 200 or status >= 300) {
            if (self.circuit_breaker) |cb| {
                cb.recordFailure();
            }

            // Capture the response body so the UI can show *why* the request failed.
            self.captureErrorBody(response, @intCast(status));
            return error.HttpError;
        }

        if (self.circuit_breaker) |cb| {
            cb.recordSuccess();
        }

        const transfer_buffer = try self.allocator.alloc(u8, 8192);

        return StreamIterator{
            .allocator = self.allocator,
            .reader = response.reader(transfer_buffer),
            .buffer = try std.ArrayList(u8).initCapacity(self.allocator, 4096),
            .line_accumulator = try std.ArrayList(u8).initCapacity(self.allocator, 4096),
            .transfer_buffer = transfer_buffer,
            .tool_call_json = .empty,
        };
    }

    /// Synchronous non-streaming request. Returns the assistant's full content
    /// or null on failure. Used as a fallback when the streaming endpoint
    /// returns a truncated response.
    pub fn sendMessageSync(
        self: *DeepSeekStreamClient,
        api_key: []const u8,
        prompt: []const u8,
        context: []const CtxItem,
        model: []const u8,
        cache_decision: anytype,
        system_prompt: []const u8,
        reasoning_effort: ?[]const u8,
    ) !?[]const u8 {
        if (self.circuit_breaker) |cb| {
            if (cb.isOpen()) return error.CircuitOpen;
        }
        if (self.rate_limiter) |rl| {
            try rl.wait();
        }

        const completions_uri = if (std.mem.endsWith(u8, self.endpoint, "/v1"))
            std.fmt.allocPrint(self.allocator, "{s}/chat/completions", .{self.endpoint}) catch return error.AllocationFailed
        else
            std.fmt.allocPrint(self.allocator, "{s}/v1/chat/completions", .{self.endpoint}) catch return error.AllocationFailed;
        defer self.allocator.free(completions_uri);
        const uri = std.Uri.parse(completions_uri) catch return error.InvalidUri;

        const max_tokens = maxTokensForModel(model);
        const body = try self.buildRequestBody(prompt, context, model, cache_decision, system_prompt, reasoning_effort, false, max_tokens);
        defer self.allocator.free(body);

        const auth_value = try std.fmt.allocPrint(self.allocator, "Bearer {s}", .{api_key});
        defer self.allocator.free(auth_value);

        const headers = [_]http.Header{
            .{ .name = "Authorization", .value = auth_value },
            .{ .name = "Content-Type", .value = "application/json" },
            .{ .name = "Accept", .value = "application/json" },
        };

        if (!@import("builtin").target.cpu.arch.isWasm()) {
            if (self.http_client.ca_bundle.bytes.items.len == 0) {
                var bundle = std.crypto.Certificate.Bundle.empty;
                const now = std.Io.Timestamp.now(self.io, .real);
                try bundle.rescan(self.allocator, self.io, now);
                self.http_client.ca_bundle = bundle;
            }
        }

        var request = try self.http_client.request(.POST, uri, .{
            .extra_headers = &headers,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
        });
        defer request.deinit();
        try request.sendBodyComplete(body);

        var redirect_buf: [8192]u8 = undefined;
        var response = try request.receiveHead(&redirect_buf);
        const status = @intFromEnum(response.head.status);
        if (status < 200 or status >= 300) {
            if (self.circuit_breaker) |cb| cb.recordFailure();
            self.captureErrorBody(&response, @intCast(status));
            return error.HttpError;
        }
        if (self.circuit_breaker) |cb| cb.recordSuccess();

        var body_reader_buf: [8192]u8 = undefined;
        const body_reader = response.reader(&body_reader_buf);
        const response_body = body_reader.allocRemaining(self.allocator, .limited(10 * 1024 * 1024)) catch return null;
        defer self.allocator.free(response_body);

        const SyncResponse = struct {
            choices: []struct {
                message: struct {
                    content: []const u8,
                },
            } = &.{},
        };
        const parsed = std.json.parseFromSlice(SyncResponse, self.allocator, response_body, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        if (parsed.value.choices.len == 0) return null;
        return try self.allocator.dupe(u8, parsed.value.choices[0].message.content);
    }

    fn isReasoningModel(model: []const u8) bool {
        if (std.mem.eql(u8, model, "deepseek-reasoner")) return true;
        if (std.mem.eql(u8, model, "deepseek-coder")) return true;
        if (std.mem.eql(u8, model, "deepseek-r1")) return true;
        if (std.mem.eql(u8, model, "deepseek-v4-pro")) return true;
        if (std.mem.eql(u8, model, "deepseek-v4-flash")) return true;
        return false;
    }

    /// Model-specific output token limit. The standard DeepSeek Chat API
    /// defaults to 4096 output tokens; only reasoning / beta models should
    /// request more. Keep a conservative default for unknown models.
    fn maxTokensForModel(model: []const u8) u32 {
        if (isReasoningModel(model)) return 8192;
        if (std.mem.startsWith(u8, model, "deepseek-")) return 4096;
        if (std.mem.eql(u8, model, "gpt-4o")) return 4096;
        if (std.mem.eql(u8, model, "gpt-4o-mini")) return 4096;
        return 4096;
    }

    fn buildRequestBody(
        self: *DeepSeekStreamClient,
        prompt: []const u8,
        context: []const CtxItem,
        model: []const u8,
        cache_decision: anytype,
        system_prompt: []const u8,
        reasoning_effort: ?[]const u8,
        stream_param: bool,
        max_tokens: u32,
    ) ![]u8 {
        var body = try std.ArrayList(u8).initCapacity(self.allocator, 2048);
        errdefer body.deinit(self.allocator);

        try body.appendSlice(self.allocator, "{\"model\":\"");
        try body.appendSlice(self.allocator, model);
        try body.appendSlice(self.allocator, if (stream_param) "\",\"stream\":true,\"messages\":[" else "\",\"stream\":false,\"messages\":[");

        if (system_prompt.len > 0) {
            const cache_tag = if (std.mem.eql(u8, @tagName(cache_decision), "hit")) "(cache)" else "";
            try body.appendSlice(self.allocator, "{\"role\":\"system\",\"content\":\"");
            try escapeJsonString(self.allocator, system_prompt, &body);
            if (cache_tag.len > 0) {
                try body.appendSlice(self.allocator, " ");
                try body.appendSlice(self.allocator, cache_tag);
            }
            try body.appendSlice(self.allocator, "\"}");
        }

        for (context) |ctx| {
            if (body.items.len > 0 and body.items[body.items.len - 1] != '[') {
                try body.appendSlice(self.allocator, ",");
            }
            try body.appendSlice(self.allocator, "{\"role\":\"");
            try body.appendSlice(self.allocator, ctx.role);
            try body.appendSlice(self.allocator, "\",\"content\":\"");
            try escapeJsonString(self.allocator, ctx.content, &body);
            try body.appendSlice(self.allocator, "\"}");
        }

        if (prompt.len > 0) {
            if (body.items.len > 0 and body.items[body.items.len - 1] != '[') {
                try body.appendSlice(self.allocator, ",");
            }
            try body.appendSlice(self.allocator, "{\"role\":\"user\",\"content\":\"");
            try escapeJsonString(self.allocator, prompt, &body);
            try body.appendSlice(self.allocator, "\"}");
        }

        // Note: tools are intentionally omitted from the streaming request.
        // The previous body hard-coded tool_choice:"none" while still sending
        // a large tools array; several providers (including DeepSeek) appear
        // to truncate streaming responses when tools are present but disabled.
        // Tool calling should be re-enabled later with tool_choice:"auto" and
        // proper tool-result handling rather than left in a disabled state.
        var max_tokens_buf: [64]u8 = undefined;
        const max_tokens_str = std.fmt.bufPrint(&max_tokens_buf, "],\"max_tokens\":{d}", .{max_tokens}) catch return error.AllocationFailed;
        try body.appendSlice(self.allocator, max_tokens_str);

        // reasoning_effort is only valid for reasoning models; sending it for
        // standard chat models can cause the API to behave unpredictably.
        if (reasoning_effort) |effort| {
            if (isReasoningModel(model)) {
                try body.appendSlice(self.allocator, ",\"reasoning_effort\":\"");
                try body.appendSlice(self.allocator, effort);
                try body.appendSlice(self.allocator, "\"");
            }
        }

        try body.appendSlice(self.allocator, "}");

        if (std.c.getenv("ZEEPSEEK_DEBUG_STREAM") != null) {
            const preview_len = @min(body.items.len, 800);
            std.debug.print("[zeepseek stream] request body ({d} bytes): {s}\n", .{ body.items.len, body.items[0..preview_len] });
        }

        return body.toOwnedSlice(self.allocator);
    }
};

pub const StreamChunk = union(enum) {
    content: []const u8,
    reasoning: []const u8,
};

pub const StreamIterator = struct {
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    buffer: std.ArrayList(u8),
    line_accumulator: std.ArrayList(u8),
    transfer_buffer: []u8,
    done: bool = false,
    content_buffer: []const u8 = &.{},
    reasoning_buffer: []const u8 = &.{},
    tool_call_json: std.ArrayList(u8),
    has_tool_calls: bool = false,
    finish_reason: []const u8 = "",

    pub fn nextChunk(self: *StreamIterator) !?StreamChunk {
        if (self.done and self.content_buffer.len == 0 and self.reasoning_buffer.len == 0) return null;
        if (self.reasoning_buffer.len > 0) {
            const chunk = self.reasoning_buffer;
            self.reasoning_buffer = &.{};
            return StreamChunk{ .reasoning = chunk };
        }
        if (self.content_buffer.len > 0) {
            const chunk = self.content_buffer;
            self.content_buffer = &.{};
            return StreamChunk{ .content = chunk };
        }

        while (true) {
            var read_buf: [4096]u8 = undefined;
            const n = self.reader.readSliceShort(&read_buf) catch |err| {
                if (err == error.EndOfStream) {
                    self.done = true;
                    return null;
                }
                return err;
            };
            if (n == 0) {
                self.done = true;
                return null;
            }
            try self.line_accumulator.appendSlice(self.allocator, read_buf[0..n]);

            if (std.mem.indexOfScalar(u8, self.line_accumulator.items, '\n')) |newline_idx| {
                const line = self.line_accumulator.items[0 .. newline_idx + 1];
                const remainder = self.line_accumulator.items[newline_idx + 1 ..];
                const remainder_copy = try self.allocator.dupe(u8, remainder);
                defer self.allocator.free(remainder_copy);
                self.line_accumulator.clearRetainingCapacity();
                if (remainder_copy.len > 0) {
                    try self.line_accumulator.appendSlice(self.allocator, remainder_copy);
                }
                const trimmed = std.mem.trim(u8, line, "\r\n");
                if (trimmed.len == 0) continue;
                if (trimmed[0] == ':') continue;
                if (!std.mem.startsWith(u8, trimmed, "data:")) continue;

                const data_value = std.mem.trim(u8, trimmed[5..], " ");
                if (data_value.len == 0) continue;
                if (std.c.getenv("ZEEPSEEK_DEBUG_STREAM") != null) {
                    std.debug.print("[zeepseek sse] {s}\n", .{data_value});
                }
                if (std.mem.eql(u8, data_value, "[DONE]")) {
                    self.done = true;
                    return null;
                }

                const extracted = try self.extractContentAndReasoning(data_value);
                self.updateFinishReason(data_value);
                if (extracted.reasoning.len > 0) {
                    self.reasoning_buffer = extracted.reasoning;
                }
                if (extracted.content.len > 0) {
                    self.content_buffer = extracted.content;
                }
                if (self.reasoning_buffer.len > 0 or self.content_buffer.len > 0) {
                    return self.nextChunk();
                }
                continue;
            }
        }
    }

    fn updateFinishReason(self: *StreamIterator, json_data: []const u8) void {
        const key = "\"finish_reason\"";
        if (std.mem.indexOf(u8, json_data, key)) |idx| {
            var i = idx + key.len;
            while (i < json_data.len and (json_data[i] == ' ' or json_data[i] == ':')) i += 1;
            if (i < json_data.len and json_data[i] == '"') {
                i += 1;
                const start = i;
                while (i < json_data.len and json_data[i] != '"') i += 1;
                const val = json_data[start..i];
                if (val.len > 0) {
                    if (self.finish_reason.len > 0) self.allocator.free(self.finish_reason);
                    self.finish_reason = self.allocator.dupe(u8, val) catch self.finish_reason;
                }
            }
        }
    }

    fn unescapeJsonString(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(allocator);
        var i: usize = 0;
        while (i < input.len) : (i += 1) {
            if (input[i] == '\\' and i + 1 < input.len) {
                i += 1;
                switch (input[i]) {
                    '"' => try result.append(allocator, '"'),
                    '\\' => try result.append(allocator, '\\'),
                    'n' => try result.append(allocator, '\n'),
                    'r' => try result.append(allocator, '\r'),
                    't' => try result.append(allocator, '\t'),
                    else => {
                        try result.append(allocator, '\\');
                        try result.append(allocator, input[i]);
                    },
                }
            } else {
                try result.append(allocator, input[i]);
            }
        }
        return result.toOwnedSlice(allocator);
    }

    fn extractContentAndReasoning(self: *StreamIterator, json_data: []const u8) !struct { content: []const u8, reasoning: []const u8 } {
        var content_result: []const u8 = "";
        var reasoning_result: []const u8 = "";
        var i: usize = 0;

        // First, check for tool_calls anywhere in the JSON
        if (std.mem.indexOf(u8, json_data, "\"tool_calls\"") != null or
            std.mem.indexOf(u8, json_data, "\"tool_call\"") != null)
        {
            self.has_tool_calls = true;
            try self.tool_call_json.appendSlice(self.allocator, json_data);
            try self.tool_call_json.appendSlice(self.allocator, "\n");
        }

        while (i < json_data.len) : (i += 1) {
            if (i + 7 <= json_data.len and std.mem.eql(u8, json_data[i..i+7], "\"delta\"")) {
                i += 7;
                while (i < json_data.len and json_data[i] != '{') : (i += 1) {}
                if (i < json_data.len) {
                    const brace_count = try self.findMatchingBrace(json_data, i);
                    if (brace_count) |end| {
                        const delta_json = json_data[i..end];

                        var ci: usize = 0;
                        while (ci < delta_json.len) : (ci += 1) {
                            if (ci + 10 <= delta_json.len and std.mem.eql(u8, delta_json[ci..ci+10], "\"content\":")) {
                                ci += 10;
                                while (ci < delta_json.len and delta_json[ci] == ' ') : (ci += 1) {}
                                if (ci < delta_json.len and delta_json[ci] == '"') {
                                    ci += 1;
                                    const value_start = ci;
                                    while (ci < delta_json.len and delta_json[ci] != '"') : (ci += 1) {
                                        if (delta_json[ci] == '\\' and ci + 1 < delta_json.len) ci += 1;
                                    }
                                    content_result = try unescapeJsonString(self.allocator, delta_json[value_start..ci]);
                                }
                            }

                            if (ci + 20 <= delta_json.len and std.mem.eql(u8, delta_json[ci..ci+20], "\"reasoning_content\":")) {
                                ci += 20;
                                while (ci < delta_json.len and delta_json[ci] == ' ') : (ci += 1) {}
                                if (ci < delta_json.len and delta_json[ci] == '"') {
                                    ci += 1;
                                    const value_start = ci;
                                    while (ci < delta_json.len and delta_json[ci] != '"') : (ci += 1) {
                                        if (delta_json[ci] == '\\' and ci + 1 < delta_json.len) ci += 1;
                                    }
                                    reasoning_result = try unescapeJsonString(self.allocator, delta_json[value_start..ci]);
                                }
                            }
                        }
                    }
                }
            }
        }
        return .{ .content = content_result, .reasoning = reasoning_result };
    }

    fn findMatchingBrace(self: *StreamIterator, json_data: []const u8, start: usize) !?usize {
        _ = self;
        if (start >= json_data.len or json_data[start] != '{') return null;
        var count: i32 = 1;
        var i = start + 1;
        while (i < json_data.len and count > 0) : (i += 1) {
            switch (json_data[i]) {
                '{' => count += 1,
                '}' => count -= 1,
                '"' => {
                    i += 1;
                    while (i < json_data.len and json_data[i] != '"') : (i += 1) {
                        if (json_data[i] == '\\') i += 1;
                    }
                },
                else => {},
            }
        }
        if (count == 0) return i;
        return null;
    }

    pub fn deinit(self: *StreamIterator) void {
        if (self.content_buffer.len > 0) self.allocator.free(self.content_buffer);
        if (self.reasoning_buffer.len > 0) self.allocator.free(self.reasoning_buffer);
        if (self.finish_reason.len > 0) self.allocator.free(self.finish_reason);
        self.allocator.free(self.transfer_buffer);
        self.buffer.deinit(self.allocator);
        self.line_accumulator.deinit(self.allocator);
        self.tool_call_json.deinit(self.allocator);
    }
};

pub const ToolCallRepairPipeline = struct {
    allocator: std.mem.Allocator,
    seen_signatures: std.StringHashMap(void),
    accumulators: std.AutoHashMap(usize, []u8),
    names: std.AutoHashMap(usize, []const u8),
    max_accumulators: usize = 8,
    last_seen_names: std.ArrayList([]const u8),

    pub fn init(allocator: std.mem.Allocator) ToolCallRepairPipeline {
        return .{
            .allocator = allocator,
            .seen_signatures = std.StringHashMap(void).init(allocator),
            .accumulators = std.AutoHashMap(usize, []u8).init(allocator),
            .names = std.AutoHashMap(usize, []const u8).init(allocator),
            .last_seen_names = .empty,
        };
    }

    pub fn deinit(self: *ToolCallRepairPipeline) void {
        var sig_iter = self.seen_signatures.keyIterator();
        while (sig_iter.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.seen_signatures.deinit();
        var acc_iter = self.accumulators.iterator();
        while (acc_iter.next()) |entry| {
            self.allocator.free(entry.value_ptr.*);
        }
        self.accumulators.deinit();
        var name_iter = self.names.iterator();
        while (name_iter.next()) |entry| {
            self.allocator.free(entry.value_ptr.*);
        }
        self.names.deinit();
        for (self.last_seen_names.items) |name| {
            self.allocator.free(name);
        }
        self.last_seen_names.deinit(self.allocator);
    }

    pub const ToolCallResult = struct {
        calls: []ToolCallExtracted,
        content_delta: []const u8,
        done: bool,
    };

    pub const ToolCallExtracted = struct {
        index: usize,
        name: []const u8,
        arguments: []const u8,
        signature: []const u8,
    };

    pub fn processChunk(
        self: *ToolCallRepairPipeline,
        json_data: []const u8,
    ) !ToolCallResult {
        var content_buf: []const u8 = "";
        var extracted_calls: std.ArrayList(ToolCallExtracted) = .empty;
        errdefer extracted_calls.deinit(self.allocator);

        const SseChunk = struct {
            choices: []struct {
                delta: struct {
                    content: ?[]const u8 = null,
                    tool_calls: ?[]ToolCallJson = null,
                } = .{},
            } = &.{},
        };

        // The accumulated raw JSON may contain multiple SSE data lines.
        var line_it = std.mem.splitScalar(u8, json_data, '\n');
        while (line_it.next()) |line| {
            if (line.len == 0) continue;
            const parsed = std.json.parseFromSlice(SseChunk, self.allocator, line, .{ .ignore_unknown_fields = true }) catch continue;
            defer parsed.deinit();
            if (parsed.value.choices.len == 0) continue;
            const delta = parsed.value.choices[0].delta;
            if (delta.content) |c| content_buf = c;

            const tool_calls = delta.tool_calls orelse continue;
            for (tool_calls) |tc| {
                // Track the function name as it arrives.
                if (tc.function.name.len > 0) {
                    const name_copy = try self.allocator.dupe(u8, tc.function.name);
                    const gop = try self.names.getOrPut(tc.index);
                    if (gop.found_existing) self.allocator.free(gop.value_ptr.*);
                    gop.value_ptr.* = name_copy;
                }
                // Accumulate the arguments string fragment by fragment.
                if (tc.function.arguments.len > 0) {
                    const gop = try self.accumulators.getOrPut(tc.index);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = try self.allocator.dupe(u8, "");
                    }
                    const old = gop.value_ptr.*;
                    const combined = try std.mem.concat(self.allocator, u8, &.{ old, tc.function.arguments });
                    self.allocator.free(old);
                    gop.value_ptr.* = combined;
                }
            }
        }

        // Emit any tool calls whose arguments have become complete JSON.
        var acc_iter = self.accumulators.iterator();
        while (acc_iter.next()) |entry| {
            const idx = entry.key_ptr.*;
            const args = entry.value_ptr.*;
            if (args.len == 0 or !isCompleteJson(args)) continue;
            const name = self.names.get(idx) orelse continue;
            if (name.len == 0) continue;

            const sig = try std.fmt.allocPrint(self.allocator, "{d}:{s}", .{ idx, name });
            defer self.allocator.free(sig);
            const gop = try self.seen_signatures.getOrPut(sig);
            if (gop.found_existing) continue;
            gop.key_ptr.* = try self.allocator.dupe(u8, sig);

            try extracted_calls.append(self.allocator, .{
                .index = idx,
                .name = try self.allocator.dupe(u8, name),
                .arguments = try self.allocator.dupe(u8, args),
                .signature = try self.allocator.dupe(u8, sig),
            });
        }

        return .{
            .calls = try extracted_calls.toOwnedSlice(self.allocator),
            .content_delta = content_buf,
            .done = extracted_calls.items.len > 0,
        };
    }

    fn isCompleteJson(text: []const u8) bool {
        var open_braces: i32 = 0;
        var open_brackets: i32 = 0;
        var in_string: bool = false;
        var escaped: bool = false;
        for (text) |c| {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == '"') {
                in_string = !in_string;
                continue;
            }
            if (in_string) continue;
            switch (c) {
                '{' => open_braces += 1,
                '}' => open_braces -= 1,
                '[' => open_brackets += 1,
                ']' => open_brackets -= 1,
                else => {},
            }
        }
        return !in_string and open_braces == 0 and open_brackets == 0;
    }

    fn parseToolCallsFromDelta(
        self: *ToolCallRepairPipeline,
        json_data: []const u8,
        inout_i: *usize,
    ) !?[]ToolCallExtracted {
        var calls: std.ArrayList(ToolCallExtracted) = .empty;
        var i = inout_i.*;


        if (std.mem.startsWith(u8, json_data[i..], "\"tool_calls\":")) {
            i += 13;
            while (i < json_data.len and json_data[i] == ' ') : (i += 1) {}

            if (i < json_data.len and json_data[i] == '[') {
                i += 1;
                while (i < json_data.len and json_data[i] == ' ') : (i += 1) {}

                while (i < json_data.len and json_data[i] != ']') {
                    while (i < json_data.len and json_data[i] == ' ') : (i += 1) {}
                    if (i >= json_data.len or json_data[i] == ']') break;

                    if (json_data[i] == '{') {
                        const obj_end = findMatchingBrace(json_data, i);
                        const obj_data = if (obj_end) |end|
                            json_data[i..end + 1]
                        else
                            json_data[i..];
                        if (try self.extractSingleToolCall(obj_data)) |e| try calls.append(self.allocator, e);
                        if (obj_end == null) break;
                        i = obj_end.? + 1;
                    } else {
                        i += 1;
                    }
                    while (i < json_data.len and (json_data[i] == ' ' or json_data[i] == ',')) : (i += 1) {}
                }
                if (i < json_data.len and json_data[i] == ']') i += 1;
            }
        } else if (std.mem.startsWith(u8, json_data[i..], "\"tool_call\":")) {
            i += 12;
            while (i < json_data.len and json_data[i] == ' ') : (i += 1) {}
            if (i < json_data.len and json_data[i] == '{') {
                const obj_end = findMatchingBrace(json_data, i);
                const obj_data = if (obj_end) |end|
                    json_data[i..end + 1]
                else
                    json_data[i..];
                if (try self.extractSingleToolCall(obj_data)) |e| try calls.append(self.allocator, e);
                if (obj_end == null) {
                    inout_i.* = json_data.len;
                } else {
                    inout_i.* = obj_end.? + 1;
                }
                if (calls.items.len > 0) return try calls.toOwnedSlice(self.allocator);
                return null;
            }
        }

        inout_i.* = i;
        if (calls.items.len > 0) return try calls.toOwnedSlice(self.allocator);
        return null;
    }

    fn findMatchingBrace(json_data: []const u8, start: usize) ?usize {
        if (start >= json_data.len or json_data[start] != '{') return null;
        var count: i32 = 1;
        var i = start + 1;
        while (i < json_data.len and count > 0) : (i += 1) {
            switch (json_data[i]) {
                '{' => count += 1,
                '}' => {
                    count -= 1;
                    if (count == 0) return i;
                },
                '"' => {
                    i += 1;
                    while (i < json_data.len and json_data[i] != '"') : (i += 1) {
                        if (json_data[i] == '\\' and i + 1 < json_data.len) i += 1;
                    }
                },
                else => {},
            }
        }
        return null;
    }

    const ToolCallJson = struct {
        index: usize = 0,
        function: struct {
            name: []const u8 = "",
            arguments: []const u8 = "",
        } = .{},
    };

    fn extractSingleToolCall(self: *ToolCallRepairPipeline, obj_data: []const u8) !?ToolCallExtracted {
        const parsed = std.json.parseFromSlice(ToolCallJson, self.allocator, obj_data, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        if (parsed.value.function.name.len == 0) return null;
        return ToolCallExtracted{
            .index = parsed.value.index,
            .name = try self.allocator.dupe(u8, parsed.value.function.name),
            .arguments = try self.allocator.dupe(u8, parsed.value.function.arguments),
            .signature = try self.allocator.dupe(u8, ""),
        };
    }

    pub fn suppressRepeats(self: *ToolCallRepairPipeline, calls: []const ToolCallExtracted) ![]ToolCallExtracted {
        var kept: std.ArrayList(ToolCallExtracted) = .empty;
        defer kept.deinit(self.allocator);
        for (calls) |call| {
            const sig = try std.fmt.allocPrint(self.allocator, "{d}:{s}", .{ call.index, call.name });
            defer self.allocator.free(sig);
            const gop = try self.seen_signatures.getOrPut(sig);
            if (!gop.found_existing) {
                gop.key_ptr.* = try self.allocator.dupe(u8, sig);
                gop.value_ptr.* = {};
                try kept.append(self.allocator, call);
            }
        }
        return kept.toOwnedSlice(self.allocator);
    }

    pub fn balanceJson(self: *ToolCallRepairPipeline, text: []const u8) ![]const u8 {
        var open_braces: i32 = 0;
        var open_brackets: i32 = 0;
        var in_string: bool = false;
        var escaped: bool = false;

        for (text) |c| {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == '"') {
                in_string = !in_string;
                continue;
            }
            if (in_string) continue;

            switch (c) {
                '{' => open_braces += 1,
                '}' => open_braces -= 1,
                '[' => open_brackets += 1,
                ']' => open_brackets -= 1,
                else => {},
            }
        }

        var balanced = std.ArrayList(u8).empty;
        defer balanced.deinit(self.allocator);
        try balanced.appendSlice(self.allocator, text);

        if (in_string) {
            try balanced.append(self.allocator, '"');
        }
        while (open_brackets > 0) {
            try balanced.append(self.allocator, ']');
            open_brackets -= 1;
        }
        while (open_braces > 0) {
            try balanced.append(self.allocator, '}');
            open_braces -= 1;
        }

        return balanced.toOwnedSlice(self.allocator);
    }

    pub fn repairAndParse(self: *ToolCallRepairPipeline, raw_json: []const u8) !?ToolCallExtracted {
        const balanced = try self.balanceJson(raw_json);
        defer self.allocator.free(balanced);

        const repaired = try self.repairJsonFragment(balanced);
        defer self.allocator.free(repaired);

        return try self.extractSingleToolCall(repaired);
    }

    fn repairJsonFragment(self: *ToolCallRepairPipeline, text: []const u8) ![]const u8 {
        var result = std.ArrayList(u8).empty;
        defer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\' and i + 1 < text.len) {
                try result.append(self.allocator, text[i]);
                try result.append(self.allocator, text[i + 1]);
                i += 1;
                continue;
            }
            if (text[i] == '"') {
                try result.append(self.allocator, text[i]);
                i += 1;
                while (i < text.len) : (i += 1) {
                    if (text[i] == '\\') {
                        try result.append(self.allocator, text[i]);
                        if (i + 1 < text.len) {
                            try result.append(self.allocator, text[i + 1]);
                            i += 1;
                        }
                    } else if (text[i] == '"') {
                        try result.append(self.allocator, text[i]);
                        break;
                    } else {
                        try result.append(self.allocator, text[i]);
                    }
                }
            } else {
                try result.append(self.allocator, text[i]);
            }
        }

        return result.toOwnedSlice(self.allocator);
    }
};

test "tool call repair pipeline init and deinit" {
    var pipeline = ToolCallRepairPipeline.init(std.testing.allocator);
    defer pipeline.deinit();
    try std.testing.expect(pipeline.seen_signatures.count() == 0);
}

fn freeExtractedCalls(alloc: std.mem.Allocator, calls: []ToolCallRepairPipeline.ToolCallExtracted) void {
    for (calls) |call| {
        alloc.free(call.name);
        alloc.free(call.arguments);
        alloc.free(call.signature);
    }
    alloc.free(calls);
}

test "tool call repair pipeline basic parse" {
    var pipeline = ToolCallRepairPipeline.init(std.testing.allocator);
    defer pipeline.deinit();

    const json = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}}]}";
    const result = try pipeline.processChunk(json);
    defer {
        for (result.calls) |call| {
            std.testing.allocator.free(call.name);
            std.testing.allocator.free(call.arguments);
            std.testing.allocator.free(call.signature);
        }
        std.testing.allocator.free(result.calls);
    }

    try std.testing.expect(result.calls.len == 1);
    try std.testing.expectEqualSlices(u8, "bash", result.calls[0].name);
    try std.testing.expectEqualSlices(u8, "{\"command\":\"ls\"}", result.calls[0].arguments);
    try std.testing.expectEqual(@as(usize, 0), result.calls[0].index);
}

test "tool call repair pipeline suppress repeats" {
    const alloc = std.testing.allocator;

    var stream_pipeline = ToolCallRepairPipeline.init(alloc);
    defer stream_pipeline.deinit();

    const json1 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}";
    const json2 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}}]}";

    const result1 = try stream_pipeline.processChunk(json1);
    defer freeExtractedCalls(alloc, result1.calls);
    const result2 = try stream_pipeline.processChunk(json2);
    defer freeExtractedCalls(alloc, result2.calls);

    try std.testing.expectEqual(@as(usize, 1), result1.calls.len);
    try std.testing.expectEqual(@as(usize, 0), result2.calls.len);

    var repeat_pipeline = ToolCallRepairPipeline.init(alloc);
    defer repeat_pipeline.deinit();

    const candidates = [_]ToolCallRepairPipeline.ToolCallExtracted{
        .{ .index = 0, .name = "bash", .arguments = "{}", .signature = "" },
        .{ .index = 0, .name = "bash", .arguments = "{}", .signature = "" },
        .{ .index = 0, .name = "ls", .arguments = "{}", .signature = "" },
        .{ .index = 1, .name = "bash", .arguments = "{}", .signature = "" },
    };
    const filtered = try repeat_pipeline.suppressRepeats(&candidates);
    defer alloc.free(filtered);
    try std.testing.expectEqual(@as(usize, 3), filtered.len);

    const filtered_again = try repeat_pipeline.suppressRepeats(filtered);
    defer alloc.free(filtered_again);
    try std.testing.expectEqual(@as(usize, 0), filtered_again.len);
}

test "tool call repair pipeline balance json" {
    var pipeline = ToolCallRepairPipeline.init(std.testing.allocator);
    defer pipeline.deinit();

    const unbalanced = "{[";
    const balanced = try pipeline.balanceJson(unbalanced);
    defer pipeline.allocator.free(balanced);
    try std.testing.expectEqualSlices(u8, "{[]}", balanced);
}

test "tool call repair pipeline extract single call" {
    const alloc = std.testing.allocator;
    var pipeline = ToolCallRepairPipeline.init(alloc);
    defer pipeline.deinit();

    const obj = "{\"index\":2,\"type\":\"function\",\"function\":{\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\"}\"}}";
    const extracted = try pipeline.extractSingleToolCall(obj);
    defer if (extracted) |e| {
        alloc.free(e.name);
        alloc.free(e.arguments);
        alloc.free(e.signature);
    };
    try std.testing.expect(extracted != null);
    try std.testing.expectEqual(@as(usize, 2), extracted.?.index);
    try std.testing.expectEqualSlices(u8, "read_file", extracted.?.name);
    try std.testing.expectEqualSlices(u8, "{\"path\":\"a.txt\"}", extracted.?.arguments);
}

test "tool call repair pipeline repair and parse" {
    const alloc = std.testing.allocator;
    var pipeline = ToolCallRepairPipeline.init(alloc);
    defer pipeline.deinit();

    const truncated = "{\"index\":0,\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command";
    const result = try pipeline.repairAndParse(truncated);
    defer if (result) |e| {
        alloc.free(e.name);
        alloc.free(e.arguments);
        alloc.free(e.signature);
    };
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "bash", result.?.name);
}

pub const StreamIteratorOld = struct {
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    buffer: std.ArrayList(u8),
    transfer_buffer: []u8,
    done: bool = false,
    content_buffer: []const u8 = &.{},

    pub fn nextChunk(self: *StreamIterator) !?[]const u8 {
        if (self.done and self.content_buffer.len == 0) return null;
        if (self.content_buffer.len > 0) {
            const chunk = self.content_buffer;
            self.content_buffer = &.{};
            return chunk;
        }

        var line_buf: [8192]u8 = undefined;
        var line_len: usize = 0;

        while (true) {
            const n = self.reader.readSliceShort(line_buf[line_len..]) catch |err| {
                if (err == error.EndOfStream) {
                    self.done = true;
                    return null;
                }
                return err;
            };
            if (n == 0) {
                self.done = true;
                return null;
            }
            line_len += n;

            if (line_buf[line_len - 1] == '\n') break;

            if (line_len >= line_buf.len) break;
        }

        const line = line_buf[0..line_len];
        const trimmed = std.mem.trim(u8, line, "\r\n");
        if (trimmed.len == 0) return null;

        if (trimmed[0] == ':') return null;

        if (!std.mem.startsWith(u8, trimmed, "data:")) return null;
        const data_value = std.mem.trim(u8, trimmed[5..], " ");
        if (data_value.len == 0) return null;
        if (std.mem.eql(u8, data_value, "[DONE]")) {
            self.done = true;
            return null;
        }

        const content = try self.extractContent(data_value);
        if (content.len > 0) {
            self.content_buffer = content;
            return self.nextChunk();
        }
        return null;
    }

    fn extractContent(self: *StreamIterator, json_data: []const u8) ![]const u8 {
        var start_idx: ?usize = null;
        var end_idx: ?usize = null;

        var i: usize = 0;
        while (i < json_data.len) : (i += 1) {
            if (i + 7 <= json_data.len and std.mem.eql(u8, json_data[i..i+7], "\"delta\"")) {
                i += 7;
                while (i < json_data.len and json_data[i] != '{') : (i += 1) {}
                if (i < json_data.len) {
                    const brace_count = try self.findMatchingBrace(json_data, i);
                    if (brace_count) |end| {
                        const delta_json = json_data[i..end];
                        start_idx = std.mem.indexOf(u8, delta_json, "\"content\":");
                        if (start_idx) |_| {
                            const content_start = i + 9 + start_idx.?;
                            var j = content_start;
                            while (j < delta_json.len and (delta_json[j] == ' ' or delta_json[j] == '"')) : (j += 1) {}
                            const value_start = j;
                            if (j < delta_json.len and delta_json[j] == '"') {
                                j += 1;
                                while (j < delta_json.len and delta_json[j] != '"') : (j += 1) {}
                                end_idx = j;
                                return self.allocator.dupe(u8, delta_json[value_start..j]);
                            }
                        }
                    }
                }
            }
        }
        return "";
    }

    fn findMatchingBrace(self: *StreamIterator, json_data: []const u8, start: usize) !?usize {
        _ = self;
        if (start >= json_data.len or json_data[start] != '{') return null;
        var count: i32 = 1;
        var i = start + 1;
        while (i < json_data.len and count > 0) : (i += 1) {
            switch (json_data[i]) {
                '{' => count += 1,
                '}' => count -= 1,
                '"' => {
                    i += 1;
                    while (i < json_data.len and json_data[i] != '"') : (i += 1) {
                        if (json_data[i] == '\\') i += 1;
                    }
                },
                else => {},
            }
        }
        if (count == 0) return i;
        return null;
    }

    pub fn deinit(self: *StreamIterator) void {
        self.allocator.free(self.transfer_buffer);
        self.buffer.deinit(self.allocator);
    }
};

test "extractContentAndReasoning parses DeepSeek stream deltas" {
    const alloc = std.testing.allocator;
    var it = StreamIterator{
        .allocator = alloc,
        .reader = undefined,
        .buffer = std.ArrayList(u8).empty,
        .line_accumulator = std.ArrayList(u8).empty,
        .transfer_buffer = &.{},
        .tool_call_json = std.ArrayList(u8).empty,
    };

    const json = "{\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Hello\"},\"finish_reason\":null}]}";
    const extracted = try it.extractContentAndReasoning(json);
    defer {
        if (extracted.content.len > 0) alloc.free(extracted.content);
        if (extracted.reasoning.len > 0) alloc.free(extracted.reasoning);
    }
    try std.testing.expectEqualStrings("Hello", extracted.content);
    try std.testing.expectEqualStrings("", extracted.reasoning);
}

test "extractContentAndReasoning parses reasoning_content" {
    const alloc = std.testing.allocator;
    var it = StreamIterator{
        .allocator = alloc,
        .reader = undefined,
        .buffer = std.ArrayList(u8).empty,
        .line_accumulator = std.ArrayList(u8).empty,
        .transfer_buffer = &.{},
        .tool_call_json = std.ArrayList(u8).empty,
    };

    const json = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":null,\"reasoning_content\":\"I should greet\"},\"finish_reason\":null}]}";
    const extracted = try it.extractContentAndReasoning(json);
    defer {
        if (extracted.content.len > 0) alloc.free(extracted.content);
        if (extracted.reasoning.len > 0) alloc.free(extracted.reasoning);
    }
    try std.testing.expectEqualStrings("", extracted.content);
    try std.testing.expectEqualStrings("I should greet", extracted.reasoning);
}


test "extractContentAndReasoning parses Chinese content" {
    const alloc = std.testing.allocator;
    var it = StreamIterator{
        .allocator = alloc,
        .reader = undefined,
        .buffer = std.ArrayList(u8).empty,
        .line_accumulator = std.ArrayList(u8).empty,
        .transfer_buffer = &.{},
        .tool_call_json = std.ArrayList(u8).empty,
    };

    const json = "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"你好，有什么可以帮你的吗？\"},\"finish_reason\":null}]}";
    const extracted = try it.extractContentAndReasoning(json);
    defer {
        if (extracted.content.len > 0) alloc.free(extracted.content);
        if (extracted.reasoning.len > 0) alloc.free(extracted.reasoning);
    }
    try std.testing.expectEqualStrings("你好，有什么可以帮你的吗？", extracted.content);
}


test "buildRequestBody omits tools and reasoning_effort for deepseek-chat" {
    const alloc = std.testing.allocator;
    var client = DeepSeekStreamClient{
        .allocator = alloc,
        .io = undefined,
        .http_client = undefined,
    };

    const context = &[_]CtxItem{
        .{ .role = "system", .content = "You are Zeep." },
        .{ .role = "user", .content = "Hello" },
    };
    const body = try client.buildRequestBody(
        "",
        context,
        "deepseek-chat",
        .none,
        "You are Zeep.",
        "high",
        true,
        4096,
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"deepseek-chat\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":4096") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_choice\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\"") == null);
}

test "buildRequestBody includes reasoning_effort for reasoning models" {
    const alloc = std.testing.allocator;
    var client = DeepSeekStreamClient{
        .allocator = alloc,
        .io = undefined,
        .http_client = undefined,
    };

    const context = &[_]CtxItem{
        .{ .role = "user", .content = "Hello" },
    };
    const body = try client.buildRequestBody(
        "",
        context,
        "deepseek-reasoner",
        .none,
        "",
        "high",
        true,
        8192,
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"deepseek-reasoner\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":8192") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") != null);
}

test "updateFinishReason parses length and stop" {
    const alloc = std.testing.allocator;
    var it = StreamIterator{
        .allocator = alloc,
        .reader = undefined,
        .buffer = std.ArrayList(u8).empty,
        .line_accumulator = std.ArrayList(u8).empty,
        .transfer_buffer = &.{},
        .tool_call_json = std.ArrayList(u8).empty,
    };
    defer it.deinit();

    it.updateFinishReason("{\"choices\":[{\"finish_reason\":\"length\"}]}");
    try std.testing.expectEqualStrings("length", it.finish_reason);

    alloc.free(it.finish_reason);
    it.finish_reason = "";

    it.updateFinishReason("{\"choices\":[{\"finish_reason\":\"stop\"}]}");
    try std.testing.expectEqualStrings("stop", it.finish_reason);
}

test "extractContentAndReasoning handles multiple content chunks" {
    const alloc = std.testing.allocator;
    var it = StreamIterator{
        .allocator = alloc,
        .reader = undefined,
        .buffer = std.ArrayList(u8).empty,
        .line_accumulator = std.ArrayList(u8).empty,
        .transfer_buffer = &.{},
        .tool_call_json = std.ArrayList(u8).empty,
    };

    const chunks = [_][]const u8{
        "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"},\"finish_reason\":null}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\" world\"},\"finish_reason\":null}]}",
        "{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"!\"},\"finish_reason\":\"stop\"}]}",
    };

    var result = std.ArrayList(u8).empty;
    defer result.deinit(alloc);

    for (chunks) |json| {
        const extracted = try it.extractContentAndReasoning(json);
        defer {
            if (extracted.content.len > 0) alloc.free(extracted.content);
            if (extracted.reasoning.len > 0) alloc.free(extracted.reasoning);
        }
        try result.appendSlice(alloc, extracted.content);
    }

    try std.testing.expectEqualStrings("Hello world!", result.items);
}
