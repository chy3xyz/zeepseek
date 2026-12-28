const std = @import("std");

pub const SSEParser = struct {
    buf: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator) SSEParser {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *SSEParser) void {
        self.buf.deinit(self.alloc);
    }

    pub const Event = union(enum) {
        message: Message,
        retry: u32,
        comment: void,
        done: void,
        err: []const u8,
    };

    pub const Message = struct {
        id: ?[]const u8 = null,
        event: ?[]const u8 = null,
        data: []const u8 = "",
    };

    pub fn isThinkingChunk(data: []const u8) bool {
        return std.mem.indexOf(u8, data, "\"reasoning_content\"") != null;
    }

    pub fn extractThinkingContent(allocator: std.mem.Allocator, data: []const u8) !?[]const u8 {
        return extractJsonStringField(allocator, data, "\"reasoning_content\"");
    }

    fn extractJsonStringField(allocator: std.mem.Allocator, data: []const u8, key: []const u8) !?[]const u8 {
        var i: usize = 0;
        while (i < data.len) : (i += 1) {
            if (i + key.len <= data.len and std.mem.eql(u8, data[i .. i + key.len], key)) {
                i += key.len;
                while (i < data.len and (data[i] == ' ' or data[i] == '\t' or data[i] == '\r' or data[i] == '\n')) : (i += 1) {}
                if (i < data.len and data[i] == ':') i += 1;
                while (i < data.len and (data[i] == ' ' or data[i] == '\t' or data[i] == '\r' or data[i] == '\n')) : (i += 1) {}
                if (i < data.len and data[i] == '"') {
                    i += 1;
                    const value_start = i;
                    while (i < data.len and data[i] != '"') : (i += 1) {
                        if (data[i] == '\\' and i + 1 < data.len) i += 1;
                    }
                    return try unescapeJsonString(allocator, data[value_start..i]);
                }
            }
        }
        return null;
    }

    fn unescapeJsonString(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
        var result: std.ArrayList(u8) = .empty;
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

    pub fn extractContentAndThinking(
        allocator: std.mem.Allocator,
        json_data: []const u8,
    ) !struct { content: []const u8, reasoning: ?[]const u8 } {
        const content_result = try extractJsonStringField(allocator, json_data, "\"content\":");
        errdefer if (content_result) |c| allocator.free(c);
        const reasoning_result = try extractJsonStringField(allocator, json_data, "\"reasoning_content\":");

        return .{ .content = content_result orelse "", .reasoning = reasoning_result };
    }

    pub fn parse(self: *SSEParser, chunk: []const u8) ![]Event {
        var events: std.ArrayList(Event) = .empty;
        errdefer events.deinit(self.alloc);
        var i: usize = 0;

        while (i < chunk.len) {
            if (chunk[i] == '\r' or chunk[i] == '\n') {
                i += 1;
                if (i < chunk.len and chunk[i] == '\n') i += 1;
                continue;
            }

            if (chunk[i] == ':') {
                while (i < chunk.len and chunk[i] != '\n') i += 1;
                continue;
            }

            const field_start = i;
            while (i < chunk.len and chunk[i] != ':' and chunk[i] != '\n') i += 1;

            const field = chunk[field_start..i];
            var value: []const u8 = "";

            if (i < chunk.len and chunk[i] == ':') {
                i += 1;
                if (i < chunk.len and chunk[i] == ' ') i += 1;
                const value_start = i;
                while (i < chunk.len and chunk[i] != '\n') i += 1;
                value = chunk[value_start..i];
            }

            if (i < chunk.len and chunk[i] == '\n') i += 1;

            if (field.len == 0) {
                if (self.buf.items.len > 0) {
                    try events.append(self.alloc, .{ .message = .{
                        .data = try self.alloc.dupe(u8, self.buf.items),
                    }});
                    self.buf.clearRetainingCapacity();
                }
                continue;
            }

            if (std.mem.eql(u8, field, "data")) {
                if (self.buf.items.len > 0) {
                    try self.buf.append(self.alloc, ' ');
                }
                try self.buf.appendSlice(self.alloc, value);
            } else if (std.mem.eql(u8, field, "event")) {
                try events.append(self.alloc, .{ .message = .{
                    .event = try self.alloc.dupe(u8, value),
                    .data = try self.alloc.dupe(u8, self.buf.items),
                }});
            } else if (std.mem.eql(u8, field, "id")) {
                try events.append(self.alloc, .{ .message = .{
                    .id = try self.alloc.dupe(u8, value),
                }});
            } else if (std.mem.eql(u8, field, "retry")) {
                const retry = std.fmt.parseInt(u32, value, 10) catch 0;
                try events.append(self.alloc, .{ .retry = retry });
            }
        }

        try events.append(self.alloc, .{ .done = {} });
        return events.toOwnedSlice(self.alloc);
    }
};

test "sse parser basic" {
    var parser = SSEParser.init(std.testing.allocator);
    defer parser.deinit();

    const chunk = "data:hello world\n\n";
    const events = try parser.parse(chunk);
    defer {
        for (events) |ev| switch (ev) {
            .message => |m| {
                if (m.id) |id| std.testing.allocator.free(id);
                if (m.event) |ev_name| std.testing.allocator.free(ev_name);
                if (m.data.len > 0) std.testing.allocator.free(m.data);
            },
            else => {},
        };
        std.testing.allocator.free(events);
    }

    try std.testing.expect(events.len > 0);
}

test "sse parser empty data" {
    var parser = SSEParser.init(std.testing.allocator);
    defer parser.deinit();

    const chunk = "\n\n";
    const events = try parser.parse(chunk);
    defer std.testing.allocator.free(events);
}

test "is thinking chunk" {
    try std.testing.expect(SSEParser.isThinkingChunk("{\"reasoning_content\":\"thinking...\"}"));
    try std.testing.expect(!SSEParser.isThinkingChunk("{\"content\":\"hello\"}"));
}

test "extract thinking content" {
    const alloc = std.testing.allocator;
    const data = "{\"reasoning_content\":\"Let me think about this\"}";
    const result = try SSEParser.extractThinkingContent(alloc, data);
    defer if (result) |r| alloc.free(r);
    try std.testing.expect(result != null);
    try std.testing.expectEqualSlices(u8, "Let me think about this", result.?);
}

test "extract content and thinking" {
    const alloc = std.testing.allocator;
    const data = "{\"delta\":{\"content\":\"Hello\",\"reasoning_content\":\"thinking...\"}}";
    const result = try SSEParser.extractContentAndThinking(alloc, data);
    defer {
        alloc.free(result.content);
        if (result.reasoning) |r| alloc.free(r);
    }
    try std.testing.expectEqualSlices(u8, "Hello", result.content);
    try std.testing.expect(result.reasoning != null);
}

test "extract content only" {
    const alloc = std.testing.allocator;
    const data = "{\"delta\":{\"content\":\"Hello\"}}";
    const result = try SSEParser.extractContentAndThinking(alloc, data);
    defer alloc.free(result.content);
    try std.testing.expectEqualSlices(u8, "Hello", result.content);
    try std.testing.expect(result.reasoning == null);
}
