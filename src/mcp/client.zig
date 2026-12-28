//! MCP JSON-RPC 2.0 client over newline-delimited JSON (NDJSON) stdio.
//!
//! Each message is a single compact JSON object terminated by `\n`.
//! `timeout_ms` is passed through to `Transport.read_line_fn` on every read,
//! so per-read deadline enforcement is the responsibility of the transport.
//! To guarantee termination against broken peers, `readMatchingResponse`
//! also bounds the number of skipped non-matching / notification lines.

const std = @import("std");

const max_non_matching_lines: usize = 100;
const max_total_lines_per_response: usize = 2000;
const max_tool_pages: usize = 20;
const protocol_version = "2025-06-18";
const client_version = "0.3.0";

pub const ToolInfo = struct {
    name: []u8,
    description: []u8,
    input_schema_json: []u8,

    pub fn deinit(self: *ToolInfo, alloc: std.mem.Allocator) void {
        alloc.free(self.name);
        alloc.free(self.description);
        alloc.free(self.input_schema_json);
        self.* = undefined;
    }
};

pub fn freeTools(alloc: std.mem.Allocator, tools: []ToolInfo) void {
    for (tools) |*tool| tool.deinit(alloc);
    alloc.free(tools);
}

pub const ToolCallContent = struct {
    text: []u8,
    is_error: bool,
    raw_json: []u8,

    pub fn deinit(self: *ToolCallContent, alloc: std.mem.Allocator) void {
        alloc.free(self.text);
        alloc.free(self.raw_json);
        self.* = undefined;
    }
};

pub const Transport = struct {
    ctx: *anyopaque,
    write_all_fn: *const fn (ctx: *anyopaque, bytes: []const u8) anyerror!void,
    read_line_fn: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator, timeout_ms: u32) anyerror!?[]u8,
};

pub const Client = struct {
    alloc: std.mem.Allocator,
    transport: Transport,
    next_id: u64 = 1,
    initialized: bool = false,

    pub fn init(alloc: std.mem.Allocator, transport: Transport) Client {
        return .{ .alloc = alloc, .transport = transport };
    }

    pub fn deinit(self: *Client) void {
        _ = self;
    }

    fn allocNextId(self: *Client) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    pub fn buildRequest(alloc: std.mem.Allocator, id: u64, method: []const u8, params_json: ?[]const u8) ![]u8 {
        const method_json = try std.json.Stringify.valueAlloc(alloc, method, .{});
        defer alloc.free(method_json);
        if (params_json) |p| {
            return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{s},\"params\":{s}}}", .{ id, method_json, p });
        }
        return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{s}}}", .{ id, method_json });
    }

    pub fn buildNotification(alloc: std.mem.Allocator, method: []const u8, params_json: ?[]const u8) ![]u8 {
        const method_json = try std.json.Stringify.valueAlloc(alloc, method, .{});
        defer alloc.free(method_json);
        if (params_json) |p| {
            return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"method\":{s},\"params\":{s}}}", .{ method_json, p });
        }
        return std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"method\":{s}}}", .{method_json});
    }

    pub fn buildCallToolParams(alloc: std.mem.Allocator, name: []const u8, arguments_json: []const u8) ![]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch return error.InvalidArguments;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidArguments;

        const name_json = try std.json.Stringify.valueAlloc(alloc, name, .{});
        defer alloc.free(name_json);
        const args_compact = try std.json.Stringify.valueAlloc(alloc, parsed.value, .{});
        defer alloc.free(args_compact);

        return std.fmt.allocPrint(alloc, "{{\"name\":{s},\"arguments\":{s}}}", .{ name_json, args_compact });
    }

    fn sendLine(self: *Client, line: []const u8) !void {
        const with_nl = try std.mem.concat(self.alloc, u8, &.{ line, "\n" });
        defer self.alloc.free(with_nl);
        try self.transport.write_all_fn(self.transport.ctx, with_nl);
    }

    fn sendRequest(self: *Client, method: []const u8, params_json: ?[]const u8) !u64 {
        const id = self.allocNextId();
        const req = try buildRequest(self.alloc, id, method, params_json);
        defer self.alloc.free(req);
        try self.sendLine(req);
        return id;
    }

    fn sendNotification(self: *Client, method: []const u8, params_json: ?[]const u8) !void {
        const note = try buildNotification(self.alloc, method, params_json);
        defer self.alloc.free(note);
        try self.sendLine(note);
    }

    fn sendPingReply(self: *Client, id_value: std.json.Value) !void {
        const id_json = try std.json.Stringify.valueAlloc(self.alloc, id_value, .{});
        defer self.alloc.free(id_json);
        const reply = try std.fmt.allocPrint(self.alloc, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}", .{id_json});
        defer self.alloc.free(reply);
        try self.sendLine(reply);
    }

    fn idMatches(id_value: std.json.Value, expected_id: u64) bool {
        return switch (id_value) {
            .integer => |v| v >= 0 and @as(u64, @intCast(v)) == expected_id,
            .string => |s| blk: {
                var buf: [32]u8 = undefined;
                const dec = std.fmt.bufPrint(&buf, "{d}", .{expected_id}) catch break :blk false;
                break :blk std.mem.eql(u8, s, dec);
            },
            else => false,
        };
    }

    fn readMatchingResponse(self: *Client, expected_id: u64, timeout_ms: u32) !std.json.Parsed(std.json.Value) {
        var skipped: usize = 0;
        var total: usize = 0;
        while (total < max_total_lines_per_response) {
            total += 1;
            const raw_line = (try self.transport.read_line_fn(self.transport.ctx, self.alloc, timeout_ms)) orelse return error.McpConnectionClosed;
            defer self.alloc.free(raw_line);

            const line = std.mem.trimEnd(u8, raw_line, "\r\n");
            if (line.len == 0) continue;

            var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch return error.InvalidResponse;
            var owns_parsed = true;
            defer if (owns_parsed) parsed.deinit();

            if (parsed.value != .object) {
                skipped += 1;
                if (skipped > max_non_matching_lines) return error.McpResponseTimeout;
                continue;
            }
            const obj = parsed.value.object;

            if (obj.get("method") != null) {
                if (obj.get("id")) |id_val| {
                    if (id_val != .null) try self.sendPingReply(id_val);
                }
                continue;
            }

            if (obj.get("id")) |id_val| {
                if (idMatches(id_val, expected_id)) {
                    owns_parsed = false;
                    return parsed;
                }
            }
            skipped += 1;
            if (skipped > max_non_matching_lines) return error.McpResponseTimeout;
        }
        return error.McpResponseTimeout;
    }

    fn writeRpc(self: *Client, method: []const u8, params_json: ?[]const u8, timeout_ms: u32) !std.json.Parsed(std.json.Value) {
        const id = try self.sendRequest(method, params_json);
        var parsed = try self.readMatchingResponse(id, timeout_ms);
        errdefer parsed.deinit();
        if (parsed.value != .object) return error.InvalidResponse;
        if (parsed.value.object.get("error") != null) return error.McpRpcError;
        return parsed;
    }

    pub fn initialize(self: *Client, timeout_ms: u32) !void {
        const params = "{\"protocolVersion\":\"" ++ protocol_version ++ "\",\"capabilities\":{},\"clientInfo\":{\"name\":\"zeepseek\",\"version\":\"" ++ client_version ++ "\"}}";
        var parsed = try self.writeRpc("initialize", params, timeout_ms);
        defer parsed.deinit();
        const result = parsed.value.object.get("result") orelse return error.InvalidResponse;
        if (result != .object) return error.InvalidResponse;

        try self.sendNotification("notifications/initialized", "{}");
        self.initialized = true;
    }

    pub fn listTools(self: *Client, timeout_ms: u32) ![]ToolInfo {
        var tools: std.ArrayList(ToolInfo) = .empty;
        errdefer {
            for (tools.items) |*tool| tool.deinit(self.alloc);
            tools.deinit(self.alloc);
        }

        var cursor: ?[]u8 = null;
        defer if (cursor) |c| self.alloc.free(c);

        var page: usize = 0;
        while (page < max_tool_pages) : (page += 1) {
            var params_owned: ?[]u8 = null;
            defer if (params_owned) |p| self.alloc.free(p);
            if (cursor) |c| {
                params_owned = try std.json.Stringify.valueAlloc(self.alloc, .{ .cursor = c }, .{});
            }
            const params_str: []const u8 = if (params_owned) |p| p else "{}";

            var parsed = try self.writeRpc("tools/list", params_str, timeout_ms);
            defer parsed.deinit();
            const result = parsed.value.object.get("result") orelse return error.InvalidResponse;
            if (result != .object) return error.InvalidResponse;

            if (result.object.get("tools")) |tools_val| {
                if (tools_val != .array) return error.InvalidResponse;
                for (tools_val.array.items) |item| {
                    if (item != .object) continue;
                    const name_val = item.object.get("name") orelse continue;
                    if (name_val != .string or name_val.string.len == 0) continue;

                    var info: ToolInfo = undefined;
                    info.name = try self.alloc.dupe(u8, name_val.string);
                    errdefer self.alloc.free(info.name);

                    info.description = if (item.object.get("description")) |d|
                        (if (d == .string) try self.alloc.dupe(u8, d.string) else try self.alloc.dupe(u8, ""))
                    else
                        try self.alloc.dupe(u8, "");
                    errdefer self.alloc.free(info.description);

                    info.input_schema_json = if (item.object.get("inputSchema")) |s|
                        try std.json.Stringify.valueAlloc(self.alloc, s, .{})
                    else
                        try self.alloc.dupe(u8, "{}");
                    errdefer self.alloc.free(info.input_schema_json);

                    try tools.append(self.alloc, info);
                }
            }

            const next_cursor = result.object.get("nextCursor") orelse break;
            if (next_cursor != .string or next_cursor.string.len == 0) break;
            if (cursor) |c| self.alloc.free(c);
            cursor = try self.alloc.dupe(u8, next_cursor.string);
        }

        return tools.toOwnedSlice(self.alloc);
    }

    pub fn callTool(self: *Client, name: []const u8, arguments_json: []const u8, timeout_ms: u32) !ToolCallContent {
        const params = try buildCallToolParams(self.alloc, name, arguments_json);
        defer self.alloc.free(params);

        const id = try self.sendRequest("tools/call", params);
        var parsed = try self.readMatchingResponse(id, timeout_ms);
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidResponse;
        const obj = parsed.value.object;

        if (obj.get("error")) |err_val| {
            var code_buf: [32]u8 = undefined;
            var code_str: []const u8 = "?";
            var msg_str: []const u8 = "";
            if (err_val == .object) {
                if (err_val.object.get("code")) |code_val| {
                    switch (code_val) {
                        .integer => |iv| code_str = std.fmt.bufPrint(&code_buf, "{d}", .{iv}) catch "?",
                        .string => |sv| code_str = sv,
                        else => {},
                    }
                }
                if (err_val.object.get("message")) |msg_val| {
                    if (msg_val == .string) msg_str = msg_val.string;
                }
            }
            const text = try std.fmt.allocPrint(self.alloc, "MCP error {s}: {s}", .{ code_str, msg_str });
            errdefer self.alloc.free(text);
            const raw_json = try std.json.Stringify.valueAlloc(self.alloc, err_val, .{});
            return .{ .text = text, .is_error = true, .raw_json = raw_json };
        }

        const result = obj.get("result") orelse return error.InvalidResponse;
        if (result != .object) return error.InvalidResponse;

        const is_error = if (result.object.get("isError")) |ie| (ie == .bool and ie.bool) else false;

        var text_buf: std.ArrayList(u8) = .empty;
        defer text_buf.deinit(self.alloc);
        var wrote_any = false;

        var content_count: usize = 0;
        if (result.object.get("content")) |content_val| {
            if (content_val == .array) {
                content_count = content_val.array.items.len;
                for (content_val.array.items) |item| {
                    if (item != .object) continue;
                    if (wrote_any) try text_buf.append(self.alloc, '\n');
                    if (item.object.get("type")) |t| {
                        if (t == .string and std.mem.eql(u8, t.string, "text")) {
                            if (item.object.get("text")) |txt| {
                                if (txt == .string) {
                                    try text_buf.appendSlice(self.alloc, txt.string);
                                    wrote_any = true;
                                    continue;
                                }
                            }
                        }
                    }
                    const compact = try std.json.Stringify.valueAlloc(self.alloc, item, .{});
                    defer self.alloc.free(compact);
                    try text_buf.appendSlice(self.alloc, compact);
                    wrote_any = true;
                }
            }
        }

        if (content_count == 0 or !wrote_any) {
            if (result.object.get("structuredContent")) |sc| {
                const compact = try std.json.Stringify.valueAlloc(self.alloc, sc, .{});
                defer self.alloc.free(compact);
                try text_buf.appendSlice(self.alloc, compact);
            }
        }

        const text = try text_buf.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(text);
        const raw_json = try std.json.Stringify.valueAlloc(self.alloc, result, .{});

        return .{ .text = text, .is_error = is_error, .raw_json = raw_json };
    }
};

// ═══════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════

const MockTransport = struct {
    alloc: std.mem.Allocator,
    written: std.ArrayList(u8) = .empty,
    lines: std.ArrayList([]const u8) = .empty,
    read_index: usize = 0,
    scripted_eof: bool = true,

    fn init(alloc: std.mem.Allocator) MockTransport {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *MockTransport) void {
        self.written.deinit(self.alloc);
        self.lines.deinit(self.alloc);
    }

    fn pushLine(self: *MockTransport, line: []const u8) !void {
        try self.lines.append(self.alloc, line);
    }

    fn transport(self: *MockTransport) Transport {
        return .{
            .ctx = @ptrCast(self),
            .write_all_fn = writeAll,
            .read_line_fn = readLine,
        };
    }

    fn writeAll(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *MockTransport = @ptrCast(@alignCast(ctx));
        try self.written.appendSlice(self.alloc, bytes);
    }

    fn readLine(ctx: *anyopaque, alloc: std.mem.Allocator, timeout_ms: u32) anyerror!?[]u8 {
        _ = timeout_ms;
        const self: *MockTransport = @ptrCast(@alignCast(ctx));
        if (self.read_index >= self.lines.items.len) {
            if (self.scripted_eof) return null;
            return error.MockWouldBlock;
        }
        const line = self.lines.items[self.read_index];
        self.read_index += 1;
        return try alloc.dupe(u8, line);
    }

    fn writtenLineCount(self: *const MockTransport) usize {
        return std.mem.count(u8, self.written.items, "\n");
    }

    fn getWrittenLine(self: *const MockTransport, index: usize) []const u8 {
        var it = std.mem.splitScalar(u8, self.written.items, '\n');
        var i: usize = 0;
        while (it.next()) |part| {
            if (part.len == 0) continue;
            if (i == index) return part;
            i += 1;
        }
        unreachable;
    }
};

fn expectJsonStringField(obj: std.json.Value, key: []const u8, expected: []const u8) !void {
    try std.testing.expect(obj == .object);
    const val = obj.object.get(key) orelse return error.MissingField;
    try std.testing.expect(val == .string);
    try std.testing.expectEqualStrings(expected, val.string);
}

test "buildRequest and buildNotification produce valid JSON-RPC" {
    const alloc = std.testing.allocator;
    const req = try Client.buildRequest(alloc, 42, "tools/\"list\"", "{\"a\":1}");
    defer alloc.free(req);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, req, .{});
        defer parsed.deinit();
        try expectJsonStringField(parsed.value, "jsonrpc", "2.0");
        try expectJsonStringField(parsed.value, "method", "tools/\"list\"");
        try std.testing.expectEqual(@as(i64, 42), parsed.value.object.get("id").?.integer);
        try std.testing.expect(parsed.value.object.get("params").?.object.get("a").?.integer == 1);
    }

    const req_no_params = try Client.buildRequest(alloc, 7, "ping", null);
    defer alloc.free(req_no_params);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, req_no_params, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("params") == null);
    }

    const note = try Client.buildNotification(alloc, "notifications/initialized", "{}");
    defer alloc.free(note);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, note, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("id") == null);
        try expectJsonStringField(parsed.value, "method", "notifications/initialized");
    }
}

test "buildCallToolParams escapes hostile tool name and validates arguments" {
    const alloc = std.testing.allocator;
    const hostile = "evil\"}\n{\"cmd\":\"rm -rf /";
    const params = try Client.buildCallToolParams(alloc, hostile, "{\"a\": 1}");
    defer alloc.free(params);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, params, .{});
        defer parsed.deinit();
        try expectJsonStringField(parsed.value, "name", hostile);
        try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("arguments").?.object.get("a").?.integer);
    }

    try std.testing.expectError(error.InvalidArguments, Client.buildCallToolParams(alloc, "t", "[1,2]"));
    try std.testing.expectError(error.InvalidArguments, Client.buildCallToolParams(alloc, "t", "{bad"));
}

test "initialize happy path writes request and initialized notification" {
    const alloc = std.testing.allocator;
    var mock = MockTransport.init(alloc);
    defer mock.deinit();
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}}");

    var client = Client.init(alloc, mock.transport());
    defer client.deinit();
    try client.initialize(1000);
    try std.testing.expect(client.initialized);
    try std.testing.expectEqual(@as(usize, 2), mock.writtenLineCount());

    const parsed0 = try std.json.parseFromSlice(std.json.Value, alloc, mock.getWrittenLine(0), .{});
    defer parsed0.deinit();
    try expectJsonStringField(parsed0.value, "method", "initialize");
    try std.testing.expectEqualStrings("2025-06-18", parsed0.value.object.get("params").?.object.get("protocolVersion").?.string);

    const parsed1 = try std.json.parseFromSlice(std.json.Value, alloc, mock.getWrittenLine(1), .{});
    defer parsed1.deinit();
    try expectJsonStringField(parsed1.value, "method", "notifications/initialized");
}

test "initialize replies to server ping with string id and skips notifications and CRLF" {
    const alloc = std.testing.allocator;
    var mock = MockTransport.init(alloc);
    defer mock.deinit();
    try mock.pushLine("");
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{\"level\":\"info\"}}");
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":\"srv-1\",\"method\":\"ping\"}\r");
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":\"99\",\"result\":{\"other\":true}}");
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{\"protocolVersion\":\"2025-06-18\"}}");

    var client = Client.init(alloc, mock.transport());
    defer client.deinit();
    try client.initialize(500);
    try std.testing.expectEqual(@as(usize, 3), mock.writtenLineCount());

    const pong = try std.json.parseFromSlice(std.json.Value, alloc, mock.getWrittenLine(1), .{});
    defer pong.deinit();
    try expectJsonStringField(pong.value, "id", "srv-1");
    try std.testing.expect(pong.value.object.get("result").? == .object);
}

test "listTools single page and freeTools" {
    const alloc = std.testing.allocator;
    var mock = MockTransport.init(alloc);
    defer mock.deinit();
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo text\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"s\":{\"type\":\"string\"}}}},{\"name\":\"no_desc\"}]}}");

    var client = Client.init(alloc, mock.transport());
    defer client.deinit();
    const tools = try client.listTools(500);
    defer freeTools(alloc, tools);
    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("echo", tools[0].name);
    try std.testing.expectEqualStrings("Echo text", tools[0].description);
    try std.testing.expect(std.mem.indexOf(u8, tools[0].input_schema_json, "\"type\":\"object\"") != null);
    try std.testing.expectEqualStrings("no_desc", tools[1].name);
    try std.testing.expectEqualStrings("", tools[1].description);
    try std.testing.expectEqualStrings("{}", tools[1].input_schema_json);
}

test "listTools paginates with nextCursor" {
    const alloc = std.testing.allocator;
    var mock = MockTransport.init(alloc);
    defer mock.deinit();
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"t1\"}],\"nextCursor\":\"page\\\"2\"}}");
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{\"name\":\"t2\"}],\"nextCursor\":\"\"}}");

    var client = Client.init(alloc, mock.transport());
    defer client.deinit();
    const tools = try client.listTools(500);
    defer freeTools(alloc, tools);
    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("t2", tools[1].name);

    const req2 = try std.json.parseFromSlice(std.json.Value, alloc, mock.getWrittenLine(1), .{});
    defer req2.deinit();
    try expectJsonStringField(req2.value.object.get("params").?, "cursor", "page\"2");
}

test "listTools error on page 2 frees page 1 tools with zero leaks" {
    const alloc = std.testing.allocator;
    var mock = MockTransport.init(alloc);
    defer mock.deinit();
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[{\"name\":\"t1\",\"description\":\"d1\",\"inputSchema\":{\"a\":1}}],\"nextCursor\":\"p2\"}}");
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32603,\"message\":\"boom\"}}");

    var client = Client.init(alloc, mock.transport());
    defer client.deinit();
    try std.testing.expectError(error.McpRpcError, client.listTools(500));
}

test "callTool joins multiple text items and handles non-text items" {
    const alloc = std.testing.allocator;
    var mock = MockTransport.init(alloc);
    defer mock.deinit();
    try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hello\"},{\"type\":\"image\",\"data\":\"abc\"},{\"type\":\"text\",\"text\":\"world\"}],\"isError\":false}}");

    var client = Client.init(alloc, mock.transport());
    defer client.deinit();
    var res = try client.callTool("greet", "{\"x\":1}", 500);
    defer res.deinit(alloc);
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqualStrings("hello\n{\"type\":\"image\",\"data\":\"abc\"}\nworld", res.text);
    try std.testing.expect(std.mem.indexOf(u8, res.raw_json, "\"content\"") != null);

    const req = try std.json.parseFromSlice(std.json.Value, alloc, mock.getWrittenLine(0), .{});
    defer req.deinit();
    try expectJsonStringField(req.value, "method", "tools/call");
    try std.testing.expectEqualStrings("greet", req.value.object.get("params").?.object.get("name").?.string);
}

test "callTool isError true, structuredContent fallback, and RPC error object" {
    const alloc = std.testing.allocator;

    {
        var mock = MockTransport.init(alloc);
        defer mock.deinit();
        try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"failed\"}]}}");
        var client = Client.init(alloc, mock.transport());
        defer client.deinit();
        var res = try client.callTool("t", "{}", 100);
        defer res.deinit(alloc);
        try std.testing.expect(res.is_error);
        try std.testing.expectEqualStrings("failed", res.text);
    }

    {
        var mock = MockTransport.init(alloc);
        defer mock.deinit();
        try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"structuredContent\":{\"ok\":42},\"content\":[]}}");
        var client = Client.init(alloc, mock.transport());
        defer client.deinit();
        var res = try client.callTool("t", "{}", 100);
        defer res.deinit(alloc);
        try std.testing.expect(!res.is_error);
        try std.testing.expectEqualStrings("{\"ok\":42}", res.text);
    }

    {
        var mock = MockTransport.init(alloc);
        defer mock.deinit();
        try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}");
        var client = Client.init(alloc, mock.transport());
        defer client.deinit();
        var res = try client.callTool("t", "{}", 100);
        defer res.deinit(alloc);
        try std.testing.expect(res.is_error);
        try std.testing.expectEqualStrings("MCP error -32601: Method not found", res.text);
        try std.testing.expect(std.mem.indexOf(u8, res.raw_json, "-32601") != null);
    }
}

test "callTool rejects invalid arguments before sending" {
    const alloc = std.testing.allocator;
    var mock = MockTransport.init(alloc);
    defer mock.deinit();
    var client = Client.init(alloc, mock.transport());
    defer client.deinit();
    try std.testing.expectError(error.InvalidArguments, client.callTool("t", "not json", 100));
    try std.testing.expectEqual(@as(usize, 0), mock.written.items.len);
}

test "EOF returns McpConnectionClosed and invalid JSON returns InvalidResponse without leaks" {
    const alloc = std.testing.allocator;

    {
        var mock = MockTransport.init(alloc);
        defer mock.deinit();
        var client = Client.init(alloc, mock.transport());
        defer client.deinit();
        try std.testing.expectError(error.McpConnectionClosed, client.listTools(100));
    }

    {
        var mock = MockTransport.init(alloc);
        defer mock.deinit();
        try mock.pushLine("{not valid json");
        var client = Client.init(alloc, mock.transport());
        defer client.deinit();
        try std.testing.expectError(error.InvalidResponse, client.listTools(100));
    }

    {
        var mock = MockTransport.init(alloc);
        defer mock.deinit();
        var i: usize = 0;
        while (i < 105) : (i += 1) {
            try mock.pushLine("{\"jsonrpc\":\"2.0\",\"id\":999,\"result\":{}}");
        }
        var client = Client.init(alloc, mock.transport());
        defer client.deinit();
        try std.testing.expectError(error.McpResponseTimeout, client.listTools(100));
    }
}
