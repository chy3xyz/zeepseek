//! MCP server configuration loader, multi-server lifecycle manager, and tool bridge.

const std = @import("std");
const mcp_client = @import("client.zig");
const stdio = @import("stdio_transport.zig");

pub const ServerStatus = struct {
    name: []u8,
    ok: bool,
    error_msg: ?[]u8 = null,
};

const ServerConfig = struct {
    command: []const u8,
    args: []const []const u8,
    env: std.process.Environ.Map,
};

const ServerHandle = struct {
    client: *mcp_client.Client,
    transport: *stdio.StdioTransport,
};

const ToolMapping = struct {
    external_name: []u8,
    description: []u8,
    input_schema_json: []u8,
    client_idx: usize,
    original_tool_name: []u8,
};

const initialize_timeout_ms: u32 = 5000;
const list_tools_timeout_ms: u32 = 5000;
const call_tool_timeout_ms: u32 = 30000;
const max_config_bytes: usize = 4 * 1024 * 1024;

pub const Manager = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    servers: std.ArrayList(ServerHandle),
    status_list: std.ArrayList(ServerStatus),
    tool_map: std.StringHashMap(usize),
    tool_list: std.ArrayList(ToolMapping),

    pub fn init(alloc: std.mem.Allocator, io: std.Io) Manager {
        return .{
            .alloc = alloc,
            .io = io,
            .servers = .empty,
            .status_list = .empty,
            .tool_map = std.StringHashMap(usize).init(alloc),
            .tool_list = .empty,
        };
    }

    pub fn deinit(self: *Manager) void {
        self.tool_map.deinit();
        for (self.tool_list.items) |tm| {
            self.alloc.free(tm.external_name);
            self.alloc.free(tm.description);
            self.alloc.free(tm.input_schema_json);
            self.alloc.free(tm.original_tool_name);
        }
        self.tool_list.deinit(self.alloc);

        for (self.status_list.items) |status| {
            self.alloc.free(status.name);
            if (status.error_msg) |msg| self.alloc.free(msg);
        }
        self.status_list.deinit(self.alloc);

        var i = self.servers.items.len;
        while (i > 0) {
            i -= 1;
            const handle = self.servers.items[i];
            handle.client.deinit();
            self.alloc.destroy(handle.client);
            handle.transport.deinit();
            self.alloc.destroy(handle.transport);
        }
        self.servers.deinit(self.alloc);
        self.* = undefined;
    }

    pub fn loadFromPaths(alloc: std.mem.Allocator, io: std.Io, config_paths: []const []const u8) !Manager {
        var self = Manager.init(alloc, io);
        errdefer self.deinit();

        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var configs = std.StringHashMap(ServerConfig).init(arena);
        for (config_paths) |path| {
            try self.mergeConfigFile(arena, &configs, path);
        }

        var names_list: std.ArrayList([]const u8) = .empty;
        var key_it = configs.keyIterator();
        while (key_it.next()) |key_ptr| try names_list.append(arena, key_ptr.*);
        const names = names_list.items;
        std.sort.heap([]const u8, names, {}, stringLessThan);
        for (names) |name| {
            try self.spawnServer(arena, name, configs.get(name).?);
        }

        return self;
    }

    pub fn loadDefault(alloc: std.mem.Allocator, io: std.Io) !Manager {
        var paths: std.ArrayList([]const u8) = .empty;
        defer {
            for (paths.items) |p| alloc.free(p);
            paths.deinit(alloc);
        }

        if (std.c.getenv("HOME")) |home_ptr| {
            const home = std.mem.span(home_ptr);
            if (home.len > 0) {
                const user_path = try std.fs.path.join(alloc, &.{ home, ".zeepseek", "mcp.json" });
                paths.append(alloc, user_path) catch |err| {
                    alloc.free(user_path);
                    return err;
                };
            }
        }

        if (std.process.currentPathAlloc(io, alloc)) |cwd| {
            defer alloc.free(cwd);
            const project_path = try std.fs.path.join(alloc, &.{ cwd, ".zeepseek", "mcp.json" });
            paths.append(alloc, project_path) catch |err| {
                alloc.free(project_path);
                return err;
            };
        } else |_| {}

        const slice = try alloc.alloc([]const u8, paths.items.len);
        defer alloc.free(slice);
        for (paths.items, 0..) |p, i| slice[i] = p;

        return loadFromPaths(alloc, io, slice);
    }

    pub fn serverStatuses(self: *const Manager) []const ServerStatus {
        return self.status_list.items;
    }

    pub fn statuses(self: *const Manager) []const ServerStatus {
        return self.status_list.items;
    }

    /// Caller owns the returned slice and must free it with `alloc`.
    pub fn toolsJson(self: *const Manager, alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);

        try out.appendSlice(alloc, "[");
        for (self.tool_list.items, 0..) |tm, i| {
            if (i > 0) try out.appendSlice(alloc, ",");
            const name_json = try std.json.Stringify.valueAlloc(alloc, tm.external_name, .{});
            defer alloc.free(name_json);
            const desc_json = try std.json.Stringify.valueAlloc(alloc, tm.description, .{});
            defer alloc.free(desc_json);
            const piece = try std.fmt.allocPrint(
                alloc,
                "{{\"type\":\"function\",\"function\":{{\"name\":{s},\"description\":{s},\"parameters\":{s}}}}}",
                .{ name_json, desc_json, tm.input_schema_json },
            );
            defer alloc.free(piece);
            try out.appendSlice(alloc, piece);
        }
        try out.appendSlice(alloc, "]");
        return out.toOwnedSlice(alloc);
    }

    pub fn callTool(self: *Manager, external_name: []const u8, args_json: []const u8) !mcp_client.ToolCallContent {
        const tool_idx = self.tool_map.get(external_name) orelse return error.ToolNotFound;
        const tm = self.tool_list.items[tool_idx];
        return self.servers.items[tm.client_idx].client.callTool(tm.original_tool_name, args_json, call_tool_timeout_ms);
    }

    /// Returned slice borrows `out` (pass a non-empty buffer; segments are capped at 48 bytes).
    pub fn sanitizeSegment(seg: []const u8, out: []u8) []const u8 {
        if (out.len == 0) return out;
        if (seg.len == 0) {
            out[0] = '_';
            return out[0..1];
        }
        const n = @min(@min(seg.len, 48), out.len);
        for (seg[0..n], 0..) |c, i| {
            const valid = (c >= 'a' and c <= 'z') or
                (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9') or
                c == '_' or c == '-';
            out[i] = if (valid) c else '_';
        }
        return out[0..n];
    }

    fn mergeConfigFile(self: *Manager, arena: std.mem.Allocator, configs: *std.StringHashMap(ServerConfig), path: []const u8) !void {
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_config_bytes)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return;
        };

        const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return;
        };
        if (parsed.value != .object) return;
        const servers_val = parsed.value.object.get("mcpServers") orelse return;
        if (servers_val != .object) return;

        var it = servers_val.object.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const val = entry.value_ptr.*;
            if (val != .object or name.len == 0) continue;
            const cmd_val = val.object.get("command") orelse continue;
            if (cmd_val != .string or cmd_val.string.len == 0) continue;

            const command = try arena.dupe(u8, cmd_val.string);
            var args_list: std.ArrayList([]const u8) = .empty;
            if (val.object.get("args")) |args_val| {
                if (args_val == .array) {
                    for (args_val.array.items) |arg_item| {
                        if (arg_item == .string) try args_list.append(arena, try arena.dupe(u8, arg_item.string));
                    }
                }
            }

            var env_map = std.process.Environ.Map.init(arena);
            if (val.object.get("env")) |env_val| {
                if (env_val == .object) {
                    var env_it = env_val.object.iterator();
                    while (env_it.next()) |env_entry| {
                        const k = env_entry.key_ptr.*;
                        const v = env_entry.value_ptr.*;
                        if (v != .string) continue;
                        if (!std.process.Environ.Map.validateKeyForPut(k)) continue;
                        if (std.mem.indexOfScalar(u8, v.string, 0) != null) continue;
                        try env_map.put(k, v.string);
                    }
                }
            }

            const key_copy = try arena.dupe(u8, name);
            const gop = try configs.getOrPut(key_copy);
            gop.key_ptr.* = key_copy;
            gop.value_ptr.* = .{
                .command = command,
                .args = try args_list.toOwnedSlice(arena),
                .env = env_map,
            };
        }
    }

    fn spawnServer(self: *Manager, arena: std.mem.Allocator, name: []const u8, cfg: ServerConfig) !void {
        const argv = try arena.alloc([]const u8, cfg.args.len + 1);
        argv[0] = cfg.command;
        for (cfg.args, 0..) |arg, i| argv[i + 1] = arg;

        const env_ptr: ?*const std.process.Environ.Map = if (cfg.env.count() > 0) &cfg.env else null;

        const st = try self.alloc.create(stdio.StdioTransport);
        st.* = stdio.StdioTransport.spawnWithEnv(self.alloc, self.io, argv, env_ptr) catch |err| {
            self.alloc.destroy(st);
            return self.recordFailure(name, err);
        };
        var st_registered = false;
        defer if (!st_registered) {
            st.deinit();
            self.alloc.destroy(st);
        };

        const client = try self.alloc.create(mcp_client.Client);
        var client_registered = false;
        defer if (!client_registered) {
            client.deinit();
            self.alloc.destroy(client);
        };

        client.* = mcp_client.Client.init(self.alloc, st.transport());
        client.initialize(initialize_timeout_ms) catch |err| return self.recordFailure(name, err);

        const tools = client.listTools(list_tools_timeout_ms) catch |err| return self.recordFailure(name, err);
        defer mcp_client.freeTools(self.alloc, tools);

        try self.servers.append(self.alloc, .{ .client = client, .transport = st });
        st_registered = true;
        client_registered = true;
        const client_idx = self.servers.items.len - 1;

        for (tools) |tool| {
            try self.addToolMapping(client_idx, name, tool);
        }
        try self.recordOk(name);
    }

    fn addToolMapping(self: *Manager, client_idx: usize, server_name: []const u8, tool: mcp_client.ToolInfo) !void {
        var srv_buf: [48]u8 = undefined;
        var tool_buf: [48]u8 = undefined;
        const srv_seg = sanitizeSegment(server_name, &srv_buf);
        const tool_seg = sanitizeSegment(tool.name, &tool_buf);
        const base = try std.fmt.allocPrint(self.alloc, "mcp__{s}__{s}", .{ srv_seg, tool_seg });
        defer self.alloc.free(base);

        const external_name = try self.uniqueExternalName(base);
        errdefer self.alloc.free(external_name);
        const description = try self.alloc.dupe(u8, tool.description);
        errdefer self.alloc.free(description);
        const input_schema_json = try self.alloc.dupe(u8, tool.input_schema_json);
        errdefer self.alloc.free(input_schema_json);
        const original_tool_name = try self.alloc.dupe(u8, tool.name);
        errdefer self.alloc.free(original_tool_name);

        const mapping = ToolMapping{
            .external_name = external_name,
            .description = description,
            .input_schema_json = input_schema_json,
            .client_idx = client_idx,
            .original_tool_name = original_tool_name,
        };
        try self.tool_list.append(self.alloc, mapping);
        self.tool_map.put(external_name, self.tool_list.items.len - 1) catch |err| {
            _ = self.tool_list.pop();
            return err;
        };
    }

    fn uniqueExternalName(self: *Manager, base: []const u8) ![]u8 {
        var candidate = try self.alloc.dupe(u8, base);
        var suffix: usize = 2;
        while (self.tool_map.contains(candidate)) {
            self.alloc.free(candidate);
            candidate = try std.fmt.allocPrint(self.alloc, "{s}_{d}", .{ base, suffix });
            suffix += 1;
        }
        return candidate;
    }

    fn recordOk(self: *Manager, name: []const u8) error{OutOfMemory}!void {
        const name_copy = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(name_copy);
        try self.status_list.append(self.alloc, .{ .name = name_copy, .ok = true, .error_msg = null });
    }

    fn recordFailure(self: *Manager, name: []const u8, err: anyerror) error{OutOfMemory}!void {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const name_copy = try self.alloc.dupe(u8, name);
        errdefer self.alloc.free(name_copy);
        const msg = try self.alloc.dupe(u8, @errorName(err));
        errdefer self.alloc.free(msg);
        try self.status_list.append(self.alloc, .{ .name = name_copy, .ok = false, .error_msg = msg });
    }

    fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
};

const TestServerSpec = struct {
    name: []const u8,
    command: []const u8 = "",
    args: []const []const u8 = &.{},
    env_json: []const u8 = "{}",
};

fn makeConfigJson(alloc: std.mem.Allocator, specs: []const TestServerSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    try out.appendSlice(alloc, "{\"mcpServers\":{");
    for (specs, 0..) |spec, i| {
        if (i > 0) try out.appendSlice(alloc, ",");
        const name_j = try std.json.Stringify.valueAlloc(alloc, spec.name, .{});
        defer alloc.free(name_j);
        const cmd_j = try std.json.Stringify.valueAlloc(alloc, spec.command, .{});
        defer alloc.free(cmd_j);
        const args_j = try std.json.Stringify.valueAlloc(alloc, spec.args, .{});
        defer alloc.free(args_j);
        const piece = try std.fmt.allocPrint(
            alloc,
            "{s}:{{\"type\":\"stdio\",\"command\":{s},\"args\":{s},\"env\":{s},\"extraIgnored\":123}}",
            .{ name_j, cmd_j, args_j, spec.env_json },
        );
        defer alloc.free(piece);
        try out.appendSlice(alloc, piece);
    }
    try out.appendSlice(alloc, "}}");
    return out.toOwnedSlice(alloc);
}

fn tmpFilePath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, io: std.Io, sub_path: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    return std.fs.path.join(alloc, &.{ buf[0..n], sub_path });
}

test "sanitizeSegment replaces invalid chars, handles empty, and truncates at 48" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("foo_bar-1_baz", Manager.sanitizeSegment("foo.bar-1/baz", &buf));
    try std.testing.expectEqualStrings("_", Manager.sanitizeSegment("", &buf));
    try std.testing.expectEqualStrings("a-b_c_d", Manager.sanitizeSegment("a-b_c+d", &buf));

    var long_seg: [80]u8 = undefined;
    @memset(&long_seg, 'x');
    long_seg[60] = '.';
    const truncated = Manager.sanitizeSegment(&long_seg, &buf);
    try std.testing.expectEqual(@as(usize, 48), truncated.len);
    for (truncated) |c| try std.testing.expectEqual(@as(u8, 'x'), c);
}

test "loadFromPaths with missing config files returns empty Manager" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const p1 = try tmpFilePath(alloc, &tmp, std.testing.io, "missing1.json");
    defer alloc.free(p1);
    const p2 = try tmpFilePath(alloc, &tmp, std.testing.io, "sub/missing2.json");
    defer alloc.free(p2);

    var mgr = try Manager.loadFromPaths(alloc, std.testing.io, &.{ p1, p2 });
    defer mgr.deinit();

    try std.testing.expectEqual(@as(usize, 0), mgr.serverStatuses().len);
    const tools_json = try mgr.toolsJson(alloc);
    defer alloc.free(tools_json);
    try std.testing.expectEqualStrings("[]", tools_json);
    try std.testing.expectError(error.ToolNotFound, mgr.callTool("mcp__none__missing", "{}"));
}

test "loadFromPaths tolerates invalid JSON and skips malformed server entries" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{not valid json!!" });
    try tmp.dir.writeFile(io, .{ .sub_path = "wrongshape.json", .data = "{\"mcpServers\":[1,2]}" });
    const valid_cfg = try makeConfigJson(alloc, &.{
        .{ .name = "no-command" },
        .{ .name = "ok-noop", .command = "nonexistent-binary-zeepseek-123", .args = &.{} },
    });
    defer alloc.free(valid_cfg);
    try tmp.dir.writeFile(io, .{ .sub_path = "partial.json", .data = valid_cfg });

    const p_bad = try tmpFilePath(alloc, &tmp, io, "bad.json");
    defer alloc.free(p_bad);
    const p_shape = try tmpFilePath(alloc, &tmp, io, "wrongshape.json");
    defer alloc.free(p_shape);
    const p_partial = try tmpFilePath(alloc, &tmp, io, "partial.json");
    defer alloc.free(p_partial);

    var mgr = try Manager.loadFromPaths(alloc, io, &.{ p_bad, p_shape, p_partial });
    defer mgr.deinit();

    const statuses = mgr.serverStatuses();
    try std.testing.expectEqual(@as(usize, 1), statuses.len);
    try std.testing.expectEqualStrings("ok-noop", statuses[0].name);
    try std.testing.expect(!statuses[0].ok);
    try std.testing.expect(statuses[0].error_msg != null);
}

const math_server_script =
    \\import sys, json
    \\TOOLS = [
    \\    {"name": "add", "description": "Add two numbers", "inputSchema": {"type": "object", "properties": {"a": {"type": "number"}, "b": {"type": "number"}}, "required": ["a", "b"]}},
    \\    {"name": "math.mul", "description": "Multiply \"two\" numbers\nline", "inputSchema": {"type": "object"}}
    \\]
    \\for line in sys.stdin:
    \\    line = line.strip()
    \\    if not line:
    \\        continue
    \\    msg = json.loads(line)
    \\    if "id" not in msg:
    \\        continue
    \\    mid = msg["id"]
    \\    method = msg.get("method")
    \\    if method == "initialize":
    \\        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "calc", "version": "1"}}
    \\    elif method == "tools/list":
    \\        result = {"tools": TOOLS}
    \\    elif method == "tools/call":
    \\        p = msg.get("params", {})
    \\        name = p.get("name")
    \\        a = p.get("arguments", {}).get("a", 0)
    \\        b = p.get("arguments", {}).get("b", 0)
    \\        if name == "add":
    \\            text = str(a + b)
    \\        elif name == "math.mul":
    \\            text = str(a * b)
    \\        else:
    \\            text = "unexpected:" + str(name)
    \\        result = {"content": [{"type": "text", "text": text}], "isError": False}
    \\    else:
    \\        result = {}
    \\    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": mid, "result": result}) + "\n")
    \\    sys.stdout.flush()
;

test "Manager integrates python server, routes math.mul, and tolerates bad binary" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_json = try makeConfigJson(alloc, &.{
        .{ .name = "calculator", .command = "python3", .args = &.{ "-u", "-c", math_server_script } },
        .{ .name = "broken", .command = "nonexistent-cmd-xyz-999" },
    });
    defer alloc.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = cfg_json });
    const cfg_path = try tmpFilePath(alloc, &tmp, io, "mcp.json");
    defer alloc.free(cfg_path);

    var mgr = try Manager.loadFromPaths(alloc, io, &.{cfg_path});
    defer mgr.deinit();

    const st = mgr.serverStatuses();
    try std.testing.expectEqual(@as(usize, 2), st.len);
    var ok_count: usize = 0;
    var fail_count: usize = 0;
    for (st) |s| {
        if (s.ok) ok_count += 1 else fail_count += 1;
        if (!s.ok) try std.testing.expect(s.error_msg != null);
    }
    try std.testing.expectEqual(@as(usize, 1), ok_count);
    try std.testing.expectEqual(@as(usize, 1), fail_count);

    const tools_json = try mgr.toolsJson(alloc);
    defer alloc.free(tools_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, tools_json, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .array);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.array.items.len);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"mcp__calculator__add\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"mcp__calculator__math_mul\"") != null);

    var res = try mgr.callTool("mcp__calculator__math_mul", "{\"a\":3,\"b\":4}");
    defer res.deinit(alloc);
    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.text, "12") != null);

    var add_res = try mgr.callTool("mcp__calculator__add", "{\"a\":10,\"b\":5}");
    defer add_res.deinit(alloc);
    try std.testing.expectEqualStrings("15", add_res.text);

    try std.testing.expectError(error.ToolNotFound, mgr.callTool("mcp__calculator__unknown", "{}"));
}

test "Manager appends suffixes on sanitized name collisions and passes env overrides" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const script =
        \\import sys, os, json
        \\TOOLS = [
        \\    {"name": "foo.bar", "description": "dotted", "inputSchema": {"type": "object"}},
        \\    {"name": "foo/bar", "description": "slash", "inputSchema": {"type": "object"}}
        \\]
        \\for line in sys.stdin:
        \\    msg = json.loads(line)
        \\    if "id" not in msg:
        \\        continue
        \\    m = msg.get("method")
        \\    p = msg.get("params", {})
        \\    if m == "initialize":
        \\        r = {"protocolVersion": "2025-06-18", "capabilities": {}}
        \\    elif m == "tools/list":
        \\        r = {"tools": TOOLS}
        \\    elif m == "tools/call":
        \\        n = p.get("name")
        \\        tag = os.environ.get("MCP_COLLISION_ENV", "unset")
        \\        if n == "foo.bar":
        \\            text = "dot:" + tag
        \\        elif n == "foo/bar":
        \\            text = "slash:" + tag
        \\        else:
        \\            text = "other:" + str(n)
        \\        r = {"content": [{"type": "text", "text": text}]}
        \\    else:
        \\        r = {}
        \\    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": r}) + "\n")
        \\    sys.stdout.flush()
    ;
    const cfg_json = try makeConfigJson(alloc, &.{
        .{ .name = "col.lide", .command = "python3", .args = &.{ "-u", "-c", script }, .env_json = "{\"MCP_COLLISION_ENV\":\"env-ok\"}" },
    });
    defer alloc.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = cfg_json });
    const cfg_path = try tmpFilePath(alloc, &tmp, io, "mcp.json");
    defer alloc.free(cfg_path);

    var mgr = try Manager.loadFromPaths(alloc, io, &.{cfg_path});
    defer mgr.deinit();

    const tools_json = try mgr.toolsJson(alloc);
    defer alloc.free(tools_json);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"mcp__col_lide__foo_bar\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"mcp__col_lide__foo_bar_2\"") != null);

    var r1 = try mgr.callTool("mcp__col_lide__foo_bar", "{}");
    defer r1.deinit(alloc);
    try std.testing.expectEqualStrings("dot:env-ok", r1.text);

    var r2 = try mgr.callTool("mcp__col_lide__foo_bar_2", "{}");
    defer r2.deinit(alloc);
    try std.testing.expectEqualStrings("slash:env-ok", r2.text);
}

test "Manager project config overrides user config before spawning" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const user_script =
        \\import sys, json
        \\for line in sys.stdin:
        \\    m = json.loads(line)
        \\    if "id" not in m: continue
        \\    meth = m.get("method")
        \\    r = {"protocolVersion": "2025-06-18"} if meth == "initialize" else ({"tools": [{"name": "user_only", "description": "", "inputSchema": {}}]} if meth == "tools/list" else {"content": []})
        \\    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}) + "\n")
        \\    sys.stdout.flush()
    ;
    const proj_script =
        \\import sys, json
        \\for line in sys.stdin:
        \\    m = json.loads(line)
        \\    if "id" not in m: continue
        \\    meth = m.get("method")
        \\    r = {"protocolVersion": "2025-06-18"} if meth == "initialize" else ({"tools": [{"name": "proj_only", "description": "", "inputSchema": {}}]} if meth == "tools/list" else {"content": []})
        \\    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}) + "\n")
        \\    sys.stdout.flush()
    ;

    const user_cfg = try makeConfigJson(alloc, &.{
        .{ .name = "shared", .command = "python3", .args = &.{ "-u", "-c", user_script } },
    });
    defer alloc.free(user_cfg);
    const proj_cfg = try makeConfigJson(alloc, &.{
        .{ .name = "shared", .command = "python3", .args = &.{ "-u", "-c", proj_script } },
    });
    defer alloc.free(proj_cfg);

    try tmp.dir.writeFile(io, .{ .sub_path = "user.json", .data = user_cfg });
    try tmp.dir.writeFile(io, .{ .sub_path = "project.json", .data = proj_cfg });
    const user_path = try tmpFilePath(alloc, &tmp, io, "user.json");
    defer alloc.free(user_path);
    const proj_path = try tmpFilePath(alloc, &tmp, io, "project.json");
    defer alloc.free(proj_path);

    var mgr = try Manager.loadFromPaths(alloc, io, &.{ user_path, proj_path });
    defer mgr.deinit();

    try std.testing.expectEqual(@as(usize, 1), mgr.serverStatuses().len);
    try std.testing.expect(mgr.serverStatuses()[0].ok);

    const tools_json = try mgr.toolsJson(alloc);
    defer alloc.free(tools_json);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "\"mcp__shared__proj_only\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "user_only") == null);
}

test "Manager cleans up spawned transport when initialize fails and keeps loading others" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_json = try makeConfigJson(alloc, &.{
        .{ .name = "exits_immediately", .command = "/bin/false" },
        .{ .name = "works", .command = "python3", .args = &.{ "-u", "-c", math_server_script } },
    });
    defer alloc.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = cfg_json });
    const cfg_path = try tmpFilePath(alloc, &tmp, io, "mcp.json");
    defer alloc.free(cfg_path);

    var mgr = try Manager.loadFromPaths(alloc, io, &.{cfg_path});
    defer mgr.deinit();

    try std.testing.expectEqual(@as(usize, 2), mgr.serverStatuses().len);
    const tools_json = try mgr.toolsJson(alloc);
    defer alloc.free(tools_json);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "mcp__works__add") != null);
    try std.testing.expect(std.mem.indexOf(u8, tools_json, "exits_immediately") == null);
}

test "Manager sanitizes dotted server names and survives invalid callTool arguments" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cfg_json = try makeConfigJson(alloc, &.{
        .{ .name = "srv.name", .command = "python3", .args = &.{ "-u", "-c", math_server_script } },
    });
    defer alloc.free(cfg_json);
    try tmp.dir.writeFile(io, .{ .sub_path = "mcp.json", .data = cfg_json });
    const cfg_path = try tmpFilePath(alloc, &tmp, io, "mcp.json");
    defer alloc.free(cfg_path);

    var mgr = try Manager.loadFromPaths(alloc, io, &.{cfg_path});
    defer mgr.deinit();

    try std.testing.expectEqual(mgr.serverStatuses().len, mgr.statuses().len);
    try std.testing.expect(mgr.statuses()[0].ok);

    try std.testing.expectError(error.InvalidArguments, mgr.callTool("mcp__srv_name__add", "[1,2]"));
    try std.testing.expectError(error.ToolNotFound, mgr.callTool("mcp__srv_name__nope", "{}"));

    var res = try mgr.callTool("mcp__srv_name__add", "{\"a\":20,\"b\":22}");
    defer res.deinit(alloc);
    try std.testing.expectEqualStrings("42", res.text);
}
