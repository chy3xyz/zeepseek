//! MCP stdio transport — child-process NDJSON over stdin/stdout pipes.

const std = @import("std");
const builtin = @import("builtin");
const mcp = @import("client.zig");

pub const StdioTransport = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    read_buf: std.ArrayList(u8) = .empty,
    eof: bool = false,

    pub fn spawn(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) !StdioTransport {
        return spawnWithEnv(alloc, io, argv, null);
    }

    pub fn spawnWithEnv(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8, env_map: ?*const std.process.Environ.Map) !StdioTransport {
        if (env_map) |extra| {
            var merged = try inheritedEnvMap(alloc);
            defer merged.deinit();
            try merged.putAll(extra);
            return spawnInternal(alloc, io, argv, &merged);
        }
        return spawnInternal(alloc, io, argv, null);
    }

    fn inheritedEnvMap(alloc: std.mem.Allocator) !std.process.Environ.Map {
        if (comptime builtin.os.tag == .windows) {
            return std.process.Environ.createMap(.{ .block = .global }, alloc);
        }
        var n: usize = 0;
        while (std.c.environ[n] != null) : (n += 1) {}
        const raw: [:null]?[*:0]u8 = std.c.environ[0..n :null];
        const slice: [:null]const ?[*:0]const u8 = raw;
        return std.process.Environ.createMap(.{ .block = .{ .slice = slice } }, alloc);
    }

    fn spawnInternal(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8, environ_map: ?*const std.process.Environ.Map) !StdioTransport {
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .environ_map = environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        if (child.stdin == null or child.stdout == null) {
            child.kill(io);
            return error.PipeCreationFailed;
        }
        return .{
            .alloc = alloc,
            .io = io,
            .child = child,
        };
    }

    pub fn deinit(self: *StdioTransport) void {
        if (self.child.stdin) |f| {
            f.close(self.io);
            self.child.stdin = null;
        }

        if (self.child.id) |pid| {
            var status: c_int = undefined;
            var reaped = false;
            var attempt: usize = 0;
            while (attempt < 30) : (attempt += 1) {
                const rc = std.posix.system.waitpid(pid, &status, std.posix.W.NOHANG);
                const err = std.posix.errno(rc);
                if (err == .SUCCESS) {
                    if (rc == pid) {
                        reaped = true;
                        break;
                    }
                } else if (err == .CHILD or err != .INTR) {
                    reaped = true;
                    break;
                }
                std.Io.Clock.Duration.sleep(.{
                    .raw = .fromNanoseconds(10 * std.time.ns_per_ms),
                    .clock = .awake,
                }, self.io) catch {};
            }

            if (reaped) {
                self.child.id = null;
            } else {
                std.posix.kill(pid, .KILL) catch {};
                _ = self.child.wait(self.io) catch {};
            }
        }

        if (self.child.stdout) |f| {
            f.close(self.io);
            self.child.stdout = null;
        }
        if (self.child.stderr) |f| {
            f.close(self.io);
            self.child.stderr = null;
        }
        self.read_buf.deinit(self.alloc);
    }

    pub fn transport(self: *StdioTransport) mcp.Transport {
        return .{
            .ctx = @ptrCast(self),
            .write_all_fn = writeAll,
            .read_line_fn = readLine,
        };
    }

    fn writeAll(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *StdioTransport = @ptrCast(@alignCast(ctx));
        const file = self.child.stdin orelse return error.StdinClosed;
        try file.writeStreamingAll(self.io, bytes);
    }

    fn readLine(ctx: *anyopaque, alloc: std.mem.Allocator, timeout_ms: u32) anyerror!?[]u8 {
        const self: *StdioTransport = @ptrCast(@alignCast(ctx));
        const file = self.child.stdout orelse return null;
        const fd = file.handle;
        const start_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        const timeout_ns: i96 = @as(i96, timeout_ms) * std.time.ns_per_ms;

        while (true) {
            if (std.mem.indexOfScalar(u8, self.read_buf.items, '\n')) |nl_idx| {
                var line_slice: []const u8 = self.read_buf.items[0..nl_idx];
                if (line_slice.len > 0 and line_slice[line_slice.len - 1] == '\r') {
                    line_slice = line_slice[0 .. line_slice.len - 1];
                }
                const out = try alloc.dupe(u8, line_slice);
                const consumed = nl_idx + 1;
                const remaining = self.read_buf.items.len - consumed;
                std.mem.copyForwards(u8, self.read_buf.items[0..remaining], self.read_buf.items[consumed..]);
                self.read_buf.items.len = remaining;
                return out;
            }

            if (self.eof) return null;

            const now_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            const elapsed_ns = now_ns - start_ns;
            const remaining_ns = timeout_ns - elapsed_ns;
            const poll_ms: i32 = if (remaining_ns <= 0)
                0
            else
                @intCast(@min(@as(i96, std.math.maxInt(i32)), @divTrunc(remaining_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms)));

            var fds = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = try std.posix.poll(&fds, poll_ms);
            if (ready == 0) return error.Timeout;

            if ((fds[0].revents & std.posix.POLL.NVAL) != 0) return error.InvalidPipeFd;

            var tmp: [8192]u8 = undefined;
            const n = try std.posix.read(fd, &tmp);
            if (n == 0) {
                self.eof = true;
                self.read_buf.clearRetainingCapacity();
                continue;
            }
            try self.read_buf.appendSlice(self.alloc, tmp[0..n]);
        }
    }
};

// ═══════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════

const python_mcp_server_script =
    \\import sys, json
    \\TOOLS = [
    \\    {"name": "add", "description": "Add two numbers", "inputSchema": {"type": "object", "properties": {"a": {"type": "number"}, "b": {"type": "number"}}}},
    \\    {"name": "echo", "description": "Echo text", "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}}
    \\]
    \\for line in sys.stdin:
    \\    line = line.strip()
    \\    if not line:
    \\        continue
    \\    msg = json.loads(line)
    \\    method = msg.get("method")
    \\    if "id" not in msg:
    \\        continue
    \\    mid = msg["id"]
    \\    if method == "initialize":
    \\        result = {"protocolVersion": msg.get("params", {}).get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}}, "serverInfo": {"name": "py-mcp-test", "version": "1.0.0"}}
    \\    elif method == "tools/list":
    \\        result = {"tools": TOOLS}
    \\    elif method == "tools/call":
    \\        params = msg.get("params", {})
    \\        name = params.get("name")
    \\        args = params.get("arguments", {})
    \\        if name == "add":
    \\            text = str(args.get("a", 0) + args.get("b", 0))
    \\        elif name == "echo":
    \\            text = str(args.get("text", ""))
    \\        else:
    \\            text = "unknown tool"
    \\        result = {"content": [{"type": "text", "text": text}], "isError": False}
    \\    else:
    \\        result = {}
    \\    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": result}) + "\n")
    \\    sys.stdout.flush()
;

test "StdioTransport end-to-end with python3 MCP server" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .argv0 = .empty, .environ = .empty });
    defer threaded.deinit();
    const io = threaded.io();

    var t = try StdioTransport.spawn(alloc, io, &.{ "python3", "-u", "-c", python_mcp_server_script });
    defer t.deinit();

    var client = mcp.Client.init(alloc, t.transport());
    defer client.deinit();

    try client.initialize(3000);

    const tools = try client.listTools(3000);
    defer mcp.freeTools(alloc, tools);
    try std.testing.expectEqual(@as(usize, 2), tools.len);

    var add_res = try client.callTool("add", "{\"a\":7,\"b\":5}", 3000);
    defer add_res.deinit(alloc);
    try std.testing.expect(!add_res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, add_res.text, "12") != null);

    var echo_res = try client.callTool("echo", "{\"text\":\"hello mcp\"}", 3000);
    defer echo_res.deinit(alloc);
    try std.testing.expect(!echo_res.is_error);
    try std.testing.expectEqualStrings("hello mcp", echo_res.text);
}

test "StdioTransport read_line timeout on silent child" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .argv0 = .empty, .environ = .empty });
    defer threaded.deinit();
    const io = threaded.io();

    var t = try StdioTransport.spawn(alloc, io, &.{ "/bin/sleep", "2" });
    defer t.deinit();

    const tr = t.transport();
    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    try std.testing.expectError(error.Timeout, tr.read_line_fn(tr.ctx, alloc, 100));
    const elapsed_ns = std.Io.Timestamp.now(io, .awake).nanoseconds - start_ns;
    try std.testing.expect(elapsed_ns < std.time.ns_per_s + 500 * std.time.ns_per_ms);
}

test "StdioTransport partial lines, CRLF stripping, and EOF" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .argv0 = .empty, .environ = .empty });
    defer threaded.deinit();
    const io = threaded.io();

    var t = try StdioTransport.spawn(alloc, io, &.{ "/bin/sh", "-c", "printf 'first\\r\\nsec'; sleep 0.05; printf 'ond\\n'" });
    defer t.deinit();

    const tr = t.transport();
    const l1 = (try tr.read_line_fn(tr.ctx, alloc, 2000)).?;
    defer alloc.free(l1);
    try std.testing.expectEqualStrings("first", l1);

    const l2 = (try tr.read_line_fn(tr.ctx, alloc, 2000)).?;
    defer alloc.free(l2);
    try std.testing.expectEqualStrings("second", l2);

    const l3 = try tr.read_line_fn(tr.ctx, alloc, 2000);
    try std.testing.expect(l3 == null);
}

test "StdioTransport spawnWithEnv merges overrides on top of inherited environment" {
    const alloc = std.testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .argv0 = .empty, .environ = .empty });
    defer threaded.deinit();
    const io = threaded.io();

    var extra = std.process.Environ.Map.init(alloc);
    defer extra.deinit();
    try extra.put("ZEEPSEEK_MCP_TEST_VAR", "override-value");

    var t = try StdioTransport.spawnWithEnv(alloc, io, &.{ "/bin/sh", "-c", "printf '%s|%s\\n' \"$ZEEPSEEK_MCP_TEST_VAR\" \"$PATH\"" }, &extra);
    defer t.deinit();

    const tr = t.transport();
    const line = (try tr.read_line_fn(tr.ctx, alloc, 2000)).?;
    defer alloc.free(line);

    var parts = std.mem.splitScalar(u8, line, '|');
    try std.testing.expectEqualStrings("override-value", parts.next().?);
    const path_val = parts.next() orelse "";
    try std.testing.expect(path_val.len > 0);
}
