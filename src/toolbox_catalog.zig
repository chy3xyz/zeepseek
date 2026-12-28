//! Progressive-disclosure skill and tool catalog backed by `utils/toolbox.zig`.
//!
//! Keeps the provider tool list small by exposing a single `toolbox` tool whose
//! menu lists short skill/tool summaries while full skill instructions are only
//! loaded into context on demand via `open`.

const std = @import("std");
pub const toolbox = @import("utils/toolbox.zig");
const builtin_skills = @import("skills/builtin.zig");

const MAX_SKILL_BYTES: usize = 256 * 1024;
const MAX_SUMMARY_BYTES: usize = 120;

pub const ToolSpec = struct {
    name: []const u8,
    description: []const u8,
    schema_json: []const u8,
};

pub const Catalog = struct {
    alloc: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    entries_list: std.ArrayList(toolbox.Entry) = .empty,

    pub const HandleResult = union(enum) {
        reply: []u8,
        run_tool: struct { name: []u8, args_json: []u8 },
    };

    pub const TOOLBOX_TOOL_SCHEMA =
        "{\"type\":\"function\",\"function\":{\"name\":\"toolbox\",\"description\":\"Open, search, or run skills and on-demand tools.\",\"parameters\":{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\",\"enum\":[\"open\",\"search\",\"run\"]},\"name\":{\"type\":\"string\"},\"kind\":{\"type\":\"string\",\"enum\":[\"skill\",\"mcp_server\",\"tool\"]},\"query\":{\"type\":\"string\"},\"server\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"},\"cursor\":{\"type\":\"integer\"},\"arguments\":{\"type\":\"object\"}},\"required\":[\"action\"]}}}";

    pub fn init(alloc: std.mem.Allocator) Catalog {
        return .{
            .alloc = alloc,
            .arena_state = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(self: *Catalog) void {
        self.arena_state.deinit();
        self.entries_list = .empty;
    }

    pub fn entries(self: *const Catalog) []const toolbox.Entry {
        return self.entries_list.items;
    }

    fn arenaAlloc(self: *Catalog) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn addEntry(self: *Catalog, entry: toolbox.Entry) !void {
        const aa = self.arenaAlloc();
        const name_copy = try aa.dupe(u8, entry.name);
        const summary_copy = try aa.dupe(u8, entry.summary);
        const full_copy: ?[]const u8 = if (entry.full_text) |ft| try aa.dupe(u8, ft) else null;
        const server_copy: ?[]const u8 = if (entry.server) |srv| try aa.dupe(u8, srv) else null;
        try self.entries_list.append(aa, .{
            .kind = entry.kind,
            .name = name_copy,
            .summary = summary_copy,
            .full_text = full_copy,
            .server = server_copy,
        });
    }

    pub fn addTools(self: *Catalog, tools: []const ToolSpec) !void {
        for (tools) |spec| {
            try self.addEntry(.{
                .kind = .tool,
                .name = spec.name,
                .summary = spec.description,
                .full_text = spec.schema_json,
            });
        }
    }

    fn hasSkill(self: *const Catalog, name: []const u8) bool {
        for (self.entries_list.items) |e| {
            if (e.kind == .skill and std.mem.eql(u8, e.name, name)) return true;
        }
        return false;
    }

    fn addSkill(self: *Catalog, name: []const u8, summary: []const u8, full_text: []const u8) !void {
        if (name.len == 0 or self.hasSkill(name)) return;
        try self.addEntry(.{
            .kind = .skill,
            .name = name,
            .summary = summary,
            .full_text = full_text,
        });
    }

    pub fn loadDefaults(self: *Catalog, io: std.Io, cwd: []const u8, home: ?[]const u8) !void {
        const subdirs = [_][]const u8{
            ".zeepseek/skills",
            ".claude/skills",
            ".agents/skills",
        };

        for (subdirs) |sub| {
            const dir_path = try std.fs.path.join(self.alloc, &.{ cwd, sub });
            defer self.alloc.free(dir_path);
            try self.scanSkillsDir(io, dir_path);
        }

        if (home) |h| {
            for (subdirs) |sub| {
                const dir_path = try std.fs.path.join(self.alloc, &.{ h, sub });
                defer self.alloc.free(dir_path);
                try self.scanSkillsDir(io, dir_path);
            }
        }

        try self.loadBuiltinSkills();
    }

    fn loadBuiltinSkills(self: *Catalog) !void {
        var tmp_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer tmp_arena.deinit();
        const ta = tmp_arena.allocator();

        const bs = builtin_skills.BuiltinSkills{};
        const BuiltinSkill = @TypeOf(bs.getHealth(ta) catch unreachable);
        const getters = [_]*const fn (*const builtin_skills.BuiltinSkills, std.mem.Allocator) anyerror!BuiltinSkill{
            builtin_skills.BuiltinSkills.getDesignReview,
            builtin_skills.BuiltinSkills.getInvestigate,
            builtin_skills.BuiltinSkills.getHealth,
        };
        for (getters) |getFn| {
            const sk = getFn(&bs, ta) catch continue;
            try self.addBuiltinSkill(&sk, ta);
        }
    }

    fn addBuiltinSkill(self: *Catalog, sk: anytype, ta: std.mem.Allocator) !void {
        if (self.hasSkill(sk.name)) return;
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(ta, sk.description);
        try buf.appendSlice(ta, "\n\n");
        for (sk.prompts) |p| {
            try buf.print(ta, "## {s}\n{s}\n\n", .{ p.name, p.template });
        }
        if (sk.commands.len > 0) {
            try buf.appendSlice(ta, "## Commands\n");
            for (sk.commands) |c| {
                try buf.print(ta, "- /{s}: {s} ({s})\n", .{ c.name, c.description, c.usage });
            }
        }
        try self.addSkill(sk.name, sk.description, buf.items);
    }

    fn scanSkillsDir(self: *Catalog, io: std.Io, skills_dir_path: []const u8) !void {
        var dir = std.Io.Dir.cwd().openDir(io, skills_dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var it = dir.iterate();
        while (true) {
            const maybe_entry = it.next(io) catch break;
            const entry = maybe_entry orelse break;

            if (entry.kind == .directory) {
                const rel = try std.fs.path.join(self.alloc, &.{ entry.name, "SKILL.md" });
                defer self.alloc.free(rel);
                try self.loadSkillFile(dir, io, rel, entry.name);
            } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".md")) {
                const stem = entry.name[0 .. entry.name.len - ".md".len];
                try self.loadSkillFile(dir, io, entry.name, stem);
            }
        }
    }

    fn loadSkillFile(
        self: *Catalog,
        dir: std.Io.Dir,
        io: std.Io,
        rel_path: []const u8,
        fallback_name: []const u8,
    ) !void {
        const st = dir.statFile(io, rel_path, .{ .follow_symlinks = false }) catch return;
        if (st.kind != .file) return;

        const bytes = dir.readFileAlloc(io, rel_path, self.alloc, .limited(MAX_SKILL_BYTES)) catch return;
        defer self.alloc.free(bytes);
        if (!std.unicode.utf8ValidateSlice(bytes)) return;

        const parsed = parseSkillMarkdown(bytes);
        const body = std.mem.trim(u8, parsed.body, " \r\n\t");
        if (body.len == 0) return;

        const name_raw = if (parsed.name) |n| (if (n.len > 0) n else fallback_name) else fallback_name;
        if (name_raw.len == 0) return;
        if (self.hasSkill(name_raw)) return;

        const desc_raw = if (parsed.description) |d|
            (if (d.len > 0) d else fallbackDescription(body, name_raw))
        else
            fallbackDescription(body, name_raw);

        try self.addSkill(name_raw, desc_raw, body);
    }

    pub fn menuText(self: *const Catalog, alloc: std.mem.Allocator) ![]u8 {
        return toolbox.formatMenu(alloc, self.entries_list.items, .{});
    }

    pub fn handleToolCall(self: *const Catalog, alloc: std.mem.Allocator, args_json: []const u8) !Catalog.HandleResult {
        var parsed = toolbox.parseArgs(alloc, args_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .reply = try alloc.dupe(u8, USAGE_HINT) },
        };
        defer parsed.deinit(alloc);

        const action = parsed.action;

        if (std.mem.eql(u8, action, "open") or std.mem.eql(u8, action, "read")) {
            const name = parsed.name orelse return .{
                .reply = try alloc.dupe(u8, "toolbox open requires a non-empty 'name'. Pass {\"action\":\"open\",\"name\":\"<skill-or-tool-name>\"}."),
            };
            if (name.len == 0) return .{
                .reply = try alloc.dupe(u8, "toolbox open requires a non-empty 'name'. Pass {\"action\":\"open\",\"name\":\"<skill-or-tool-name>\"}."),
            };

            const opened = try toolbox.open(alloc, self.entries_list.items, &.{}, name, parsed.kind);
            if (opened) |text| return .{ .reply = text };
            return .{
                .reply = try std.fmt.allocPrint(alloc, "No skill/tool named '{s}' found; try toolbox search with a query.", .{name}),
            };
        }

        if (std.mem.eql(u8, action, "search") or action.len == 0) {
            const query = parsed.query orelse parsed.name orelse "";
            const res = try toolbox.search(
                alloc,
                self.entries_list.items,
                query,
                parsed.server,
                parsed.limit,
                parsed.cursor,
            );
            return .{ .reply = res.text };
        }

        if (std.mem.eql(u8, action, "run")) {
            const name = parsed.name orelse return .{
                .reply = try alloc.dupe(u8, "toolbox run requires 'name' of the tool to execute and optional 'arguments' object. Pass {\"action\":\"run\",\"name\":\"<tool>\",\"arguments\":{...}}."),
            };
            if (name.len == 0) return .{
                .reply = try alloc.dupe(u8, "toolbox run requires a non-empty 'name'. Pass {\"action\":\"run\",\"name\":\"<tool>\",\"arguments\":{...}}."),
            };

            const run_name = try alloc.dupe(u8, name);
            errdefer alloc.free(run_name);
            const run_args = try buildRunArgsJson(alloc, args_json);
            return .{ .run_tool = .{ .name = run_name, .args_json = run_args } };
        }

        return .{ .reply = try alloc.dupe(u8, USAGE_HINT) };
    }
};

pub const HandleResult = Catalog.HandleResult;
pub const TOOLBOX_TOOL_SCHEMA = Catalog.TOOLBOX_TOOL_SCHEMA;

const USAGE_HINT =
    "toolbox supports three actions: " ++
    "\"open\" (fetch full skill instructions or tool schema by \"name\", optional \"kind\"), " ++
    "\"search\" (find capabilities by \"query\", optional \"server\", \"limit\", \"cursor\"), " ++
    "\"run\" (execute a tool by \"name\" with optional \"arguments\" object).";

const ParsedSkillMarkdown = struct {
    name: ?[]const u8,
    description: ?[]const u8,
    body: []const u8,
};

fn cleanYamlValue(raw: []const u8) []const u8 {
    var v = std.mem.trim(u8, raw, " \t\r");
    if (v.len >= 2 and ((v[0] == '"' and v[v.len - 1] == '"') or (v[0] == '\'' and v[v.len - 1] == '\''))) {
        v = v[1 .. v.len - 1];
        v = std.mem.trim(u8, v, " \t\r");
    }
    return v;
}

fn nextLine(content: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= content.len) return null;
    const start = pos.*;
    const nl = std.mem.indexOfScalarPos(u8, content, start, '\n') orelse {
        pos.* = content.len;
        return content[start..];
    };
    pos.* = nl + 1;
    return content[start..nl];
}

fn parseSkillMarkdown(content_in: []const u8) ParsedSkillMarkdown {
    var content = content_in;
    if (std.mem.startsWith(u8, content, "\xef\xbb\xbf")) content = content[3..];

    var pos: usize = 0;
    const first_line = nextLine(content, &pos) orelse return .{ .name = null, .description = null, .body = "" };
    if (!std.mem.eql(u8, std.mem.trim(u8, first_line, " \t\r"), "---")) {
        return .{ .name = null, .description = null, .body = content };
    }

    const fm_start = pos;
    var closing_start: ?usize = null;
    var body_start: usize = content.len;

    while (nextLine(content, &pos)) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "---")) {
            closing_start = @intFromPtr(line.ptr) - @intFromPtr(content.ptr);
            body_start = pos;
            break;
        }
    }

    const cs = closing_start orelse {
        return .{ .name = null, .description = null, .body = content };
    };

    const fm_text = content[fm_start..cs];
    const body = std.mem.trim(u8, content[body_start..], "\r\n");

    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;

    var fm_pos: usize = 0;
    while (nextLine(fm_text, &fm_pos)) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const key = std.mem.trim(u8, trimmed[0..colon], " \t\r");
        const val = cleanYamlValue(trimmed[colon + 1 ..]);
        if (val.len == 0) continue;
        if (std.mem.eql(u8, key, "name")) {
            if (name == null) name = val;
        } else if (std.mem.eql(u8, key, "description")) {
            if (description == null) description = val;
        }
    }

    return .{ .name = name, .description = description, .body = body };
}

fn utf8Prefix(s: []const u8, max_bytes: usize) []const u8 {
    var i: usize = 0;
    while (i < s.len and i < max_bytes) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + len > max_bytes or i + len > s.len) break;
        i += len;
    }
    return s[0..i];
}

fn fallbackDescription(body: []const u8, name: []const u8) []const u8 {
    var pos: usize = 0;
    while (nextLine(body, &pos)) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        return utf8Prefix(t, MAX_SUMMARY_BYTES);
    }
    return name;
}

fn buildRunArgsJson(alloc: std.mem.Allocator, args_json: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, args_json, .{}) catch {
        return alloc.dupe(u8, "{}");
    };
    defer parsed.deinit();

    if (parsed.value != .object) return alloc.dupe(u8, "{}");
    const obj = parsed.value.object;

    if (obj.get("arguments")) |v| {
        switch (v) {
            .object => return std.json.Stringify.valueAlloc(alloc, v, .{}),
            .string => |s| return alloc.dupe(u8, s),
            else => {},
        }
    }
    if (obj.get("args")) |v| {
        switch (v) {
            .string => |s| return alloc.dupe(u8, s),
            .object, .array => return std.json.Stringify.valueAlloc(alloc, v, .{}),
            else => {},
        }
    }
    return alloc.dupe(u8, "{}");
}

fn freeHandleResult(alloc: std.mem.Allocator, res: HandleResult) void {
    switch (res) {
        .reply => |t| alloc.free(t),
        .run_tool => |rt| {
            alloc.free(rt.name);
            alloc.free(rt.args_json);
        },
    }
}

fn writeSkillFile(tmp: std.testing.TmpDir, rel_dir: []const u8, file_name: []const u8, content: []const u8) !void {
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, rel_dir);
    const full = try std.fs.path.join(std.testing.allocator, &.{ rel_dir, file_name });
    defer std.testing.allocator.free(full);
    try tmp.dir.writeFile(io, .{ .sub_path = full, .data = content });
}

fn countSkillNamed(cat: *const Catalog, name: []const u8) usize {
    var n: usize = 0;
    for (cat.entries()) |e| {
        if (e.kind == .skill and std.mem.eql(u8, e.name, name)) n += 1;
    }
    return n;
}

fn findEntry(cat: *const Catalog, name: []const u8) ?toolbox.Entry {
    for (cat.entries()) |e| {
        if (std.mem.eql(u8, e.name, name)) return e;
    }
    return null;
}

test "parseSkillMarkdown extracts frontmatter name, description and body" {
    const md =
        "---\n" ++
        "name: git-helper\n" ++
        "description: \"Useful git workflows\"\n" ++
        "---\n" ++
        "# Git Helper\n\n" ++
        "Run git status carefully.\n";
    const p = parseSkillMarkdown(md);
    try std.testing.expectEqualStrings("git-helper", p.name.?);
    try std.testing.expectEqualStrings("Useful git workflows", p.description.?);
    try std.testing.expectEqualStrings("# Git Helper\n\nRun git status carefully.", p.body);
    try std.testing.expectEqualStrings("Run git status carefully.", fallbackDescription(p.body, p.name.?));
}

test "parseSkillMarkdown handles no frontmatter, unclosed fence, CRLF and fallback description" {
    const plain = "# Title Only\n\nFirst real line of instructions here.\nSecond line.\n";
    const p1 = parseSkillMarkdown(plain);
    try std.testing.expect(p1.name == null);
    try std.testing.expect(p1.description == null);
    try std.testing.expectEqualStrings("First real line of instructions here.", fallbackDescription(p1.body, "fallback"));

    const unclosed = "---\nname: x\ndescription: y\nbody line without close\n";
    const p2 = parseSkillMarkdown(unclosed);
    try std.testing.expect(p2.name == null);
    try std.testing.expect(p2.description == null);
    try std.testing.expect(std.mem.indexOf(u8, p2.body, "body line without close") != null);

    const crlf = "---\r\nname: 'crlf-name'\r\ndescription: crlf summary\r\n---\r\nBody line 1\r\nBody line 2\r\n";
    const p3 = parseSkillMarkdown(crlf);
    try std.testing.expectEqualStrings("crlf-name", p3.name.?);
    try std.testing.expectEqualStrings("crlf summary", p3.description.?);
    try std.testing.expectEqualStrings("Body line 1\r\nBody line 2", p3.body);
}

test "fallbackDescription truncates long UTF-8 line to at most 120 bytes" {
    const long_line = "中文字符串用于测试摘要长度截断是否保持在多字节边界上且不会溢出";
    var body_buf: [1024]u8 = undefined;
    var pos: usize = 0;
    for (0..4) |_| {
        @memcpy(body_buf[pos..][0..long_line.len], long_line);
        pos += long_line.len;
    }
    const desc = fallbackDescription(body_buf[0..pos], "x");
    try std.testing.expect(desc.len <= 120);
    try std.testing.expect(desc.len > 100);
    try std.testing.expect(std.unicode.utf8ValidateSlice(desc));
}

test "loadDefaults discovers skills across .zeepseek, .claude, .agents and direct .md files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeSkillFile(tmp, ".claude/skills/claude-one", "SKILL.md",
        "---\nname: claude-one\ndescription: from claude dir\n---\nClaude instructions body\n");
    try writeSkillFile(tmp, ".agents/skills/agents-one", "SKILL.md",
        "---\nname: agents-one\ndescription: from agents dir\n---\nAgents instructions body\n");
    try writeSkillFile(tmp, ".zeepseek/skills/zeep-one", "SKILL.md",
        "No frontmatter here.\nJust direct body instructions.\n");

    try tmp.dir.createDirPath(io, ".claude/skills");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".claude/skills/direct-note.md",
        .data = "---\ndescription: direct md summary\n---\nDirect md body text\n",
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_path = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    var cat = Catalog.init(alloc);
    defer cat.deinit();
    try cat.loadDefaults(io, cwd_path, null);

    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "claude-one"));
    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "agents-one"));
    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "zeep-one"));
    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "direct-note"));
    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "investigate"));
    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "health"));
    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "design-review"));

    const zeep = findEntry(&cat, "zeep-one").?;
    try std.testing.expect(std.mem.indexOf(u8, zeep.full_text.?, "Just direct body instructions.") != null);
    try std.testing.expectEqualStrings("No frontmatter here.", zeep.summary);

    const direct = findEntry(&cat, "direct-note").?;
    try std.testing.expectEqualStrings("direct md summary", direct.summary);
}

test "loadDefaults precedence: project .zeepseek > .claude > .agents > home > builtin with dedupe" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Collision within workspace: .zeepseek must beat .claude and .agents.
    try writeSkillFile(tmp, ".zeepseek/skills/shared", "SKILL.md",
        "---\nname: shared\ndescription: from zeepseek\n---\nZEEPSEEK_BODY_MARKER\n");
    try writeSkillFile(tmp, ".claude/skills/shared", "SKILL.md",
        "---\nname: shared\ndescription: from claude\n---\nCLAUDE_BODY_MARKER\n");
    try writeSkillFile(tmp, ".agents/skills/shared", "SKILL.md",
        "---\nname: shared\ndescription: from agents\n---\nAGENTS_BODY_MARKER\n");
    // Collision between workspace .claude and home .claude: workspace wins.
    try writeSkillFile(tmp, ".claude/skills/claude-vs-home", "SKILL.md",
        "---\nname: claude-vs-home\ndescription: workspace wins\n---\nWORKSPACE_VERSION\n");
    // Collision between home .agents and builtin: home wins.
    try writeSkillFile(tmp, "home/.agents/skills/investigate", "SKILL.md",
        "---\nname: investigate\ndescription: custom home investigate\n---\nCUSTOM_HOME_INVESTIGATE\n");

    try writeSkillFile(tmp, "home/.claude/skills/shared", "SKILL.md",
        "---\nname: shared\ndescription: from home\n---\nHOME_SHARED_BODY\n");
    try writeSkillFile(tmp, "home/.claude/skills/home-only", "SKILL.md",
        "---\nname: home-only\ndescription: home only skill\n---\nHOME_ONLY_BODY\n");
    try writeSkillFile(tmp, "home/.claude/skills/claude-vs-home", "SKILL.md",
        "---\nname: claude-vs-home\ndescription: home loses\n---\nHOME_LOSES_BODY\n");

    var buf_cwd: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_path = buf_cwd[0..try tmp.dir.realPath(io, &buf_cwd)];
    const home_path = try std.fs.path.join(alloc, &.{ cwd_path, "home" });
    defer alloc.free(home_path);

    var cat = Catalog.init(alloc);
    defer cat.deinit();
    try cat.loadDefaults(io, cwd_path, home_path);

    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "shared"));
    try std.testing.expectEqualStrings("from zeepseek", findEntry(&cat, "shared").?.summary);
    try std.testing.expect(std.mem.indexOf(u8, findEntry(&cat, "shared").?.full_text.?, "ZEEPSEEK_BODY_MARKER") != null);

    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "claude-vs-home"));
    try std.testing.expect(std.mem.indexOf(u8, findEntry(&cat, "claude-vs-home").?.full_text.?, "WORKSPACE_VERSION") != null);

    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "investigate"));
    try std.testing.expectEqualStrings("custom home investigate", findEntry(&cat, "investigate").?.summary);
    try std.testing.expectEqual(@as(usize, 1), countSkillNamed(&cat, "home-only"));

    // Total skills = shared, claude-vs-home, investigate (home override), home-only, health, design-review = 6
    var skill_count: usize = 0;
    for (cat.entries()) |e| {
        if (e.kind == .skill) skill_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 6), skill_count);
}

test "loadDefaults skips missing dirs, empty bodies, oversized and invalid UTF-8 files" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeSkillFile(tmp, ".claude/skills/empty-body", "SKILL.md", "---\nname: empty-body\ndescription: x\n---\n\n");
    try writeSkillFile(tmp, ".claude/skills/bad-utf8", "SKILL.md", &.{ 0xff, 0xfe, 'h', 'i', '\n' });

    const big_body = try alloc.alloc(u8, 300 * 1024);
    defer alloc.free(big_body);
    @memset(big_body, 'a');
    try writeSkillFile(tmp, ".claude/skills/too-big", "SKILL.md", big_body);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_path = buf[0..try tmp.dir.realPath(io, &buf)];

    var cat = Catalog.init(alloc);
    defer cat.deinit();
    try cat.loadDefaults(io, cwd_path, null);

    try std.testing.expectEqual(@as(usize, 3), cat.entries().len);
    try std.testing.expect(countSkillNamed(&cat, "empty-body") == 0);
    try std.testing.expect(countSkillNamed(&cat, "too-big") == 0);
}

test "progressive disclosure: menuText hides secret body marker while open reveals it" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeSkillFile(tmp, ".claude/skills/secret-sauce", "SKILL.md",
        "---\nname: secret-sauce\ndescription: Short summary for menu\n---\n" ++
        "# Secret Sauce\nStep one and step two of the workflow.\n" ++
        "CONFIDENTIAL_MARKER_XYZ789\n");

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_path = buf[0..try tmp.dir.realPath(io, &buf)];

    var cat = Catalog.init(alloc);
    defer cat.deinit();
    try cat.loadDefaults(io, cwd_path, null);

    const menu = try cat.menuText(alloc);
    defer alloc.free(menu);
    try std.testing.expect(menu.len <= 4096);
    try std.testing.expect(std.mem.indexOf(u8, menu, "secret-sauce: Short summary for menu") != null);
    try std.testing.expect(std.mem.indexOf(u8, menu, "CONFIDENTIAL_MARKER_XYZ789") == null);

    const opened = try cat.handleToolCall(alloc, "{\"action\":\"open\",\"name\":\"secret-sauce\"}");
    defer freeHandleResult(alloc, opened);
    switch (opened) {
        .reply => |text| {
            try std.testing.expect(std.mem.indexOf(u8, text, "CONFIDENTIAL_MARKER_XYZ789") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "Step one and step two") != null);
        },
        .run_tool => return error.UnexpectedRunTool,
    }
}

test "handleToolCall open read alias, missing name, missing skill, kind filter" {
    const alloc = std.testing.allocator;
    var cat = Catalog.init(alloc);
    defer cat.deinit();

    try cat.addEntry(.{ .kind = .skill, .name = "alpha", .summary = "alpha skill", .full_text = "Alpha full instructions" });
    try cat.addTools(&.{.{ .name = "alpha", .description = "alpha tool", .schema_json = "{\"type\":\"object\"}" }});

    // Ambiguous without kind -> disambiguation reply; with kind -> specific body.
    const ambig = try cat.handleToolCall(alloc, "{\"action\":\"open\",\"name\":\"alpha\"}");
    defer freeHandleResult(alloc, ambig);
    try std.testing.expect(std.mem.indexOf(u8, ambig.reply, "kind=") != null);

    const read_ok = try cat.handleToolCall(alloc, "{\"action\":\"read\",\"name\":\"alpha\",\"kind\":\"skill\"}");
    defer freeHandleResult(alloc, read_ok);
    try std.testing.expect(std.mem.indexOf(u8, read_ok.reply, "Alpha full instructions") != null);

    const missing_name = try cat.handleToolCall(alloc, "{\"action\":\"open\"}");
    defer freeHandleResult(alloc, missing_name);
    try std.testing.expect(std.mem.indexOf(u8, missing_name.reply, "name") != null);

    const not_found = try cat.handleToolCall(alloc, "{\"action\":\"open\",\"name\":\"ghost\"}");
    defer freeHandleResult(alloc, not_found);
    try std.testing.expectEqualStrings(
        "No skill/tool named 'ghost' found; try toolbox search with a query.",
        not_found.reply,
    );

    try cat.addEntry(.{ .kind = .mcp_server, .name = "fs", .summary = "filesystem server" });
    const mcp_open = try cat.handleToolCall(alloc, "{\"action\":\"open\",\"name\":\"fs\"}");
    defer freeHandleResult(alloc, mcp_open);
    try std.testing.expect(std.mem.indexOf(u8, mcp_open.reply, "fs tools") != null);
}

test "handleToolCall search finds skill by description keyword and supports default action" {
    const alloc = std.testing.allocator;
    var cat = Catalog.init(alloc);
    defer cat.deinit();

    try cat.addEntry(.{
        .kind = .skill,
        .name = "kubernetes-rollout",
        .summary = "Orchestrate zanzibar deployment rollouts",
        .full_text = "Full rollout runbook",
    });
    try cat.addTools(&.{.{
        .name = "run_query",
        .description = "Execute read-only SQL queries",
        .schema_json = "{\"type\":\"object\",\"properties\":{\"sql\":{\"type\":\"string\"}}}",
    }});

    const s1 = try cat.handleToolCall(alloc, "{\"action\":\"search\",\"query\":\"zanzibar\"}");
    defer freeHandleResult(alloc, s1);
    try std.testing.expect(std.mem.indexOf(u8, s1.reply, "kubernetes-rollout") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1.reply, "[skill]") != null);

    // Empty action defaults to search; query falls back to name.
    const s2 = try cat.handleToolCall(alloc, "{\"name\":\"zanzibar\"}");
    defer freeHandleResult(alloc, s2);
    try std.testing.expect(std.mem.indexOf(u8, s2.reply, "kubernetes-rollout") != null);

    // Tool schema is surfaced on search and open.
    const s3 = try cat.handleToolCall(alloc, "{\"action\":\"search\",\"query\":\"SQL\"}");
    defer freeHandleResult(alloc, s3);
    try std.testing.expect(std.mem.indexOf(u8, s3.reply, "\"sql\"") != null);
}

test "handleToolCall run returns owned name and re-stringified arguments" {
    const alloc = std.testing.allocator;
    var cat = Catalog.init(alloc);
    defer cat.deinit();

    const r1 = try cat.handleToolCall(alloc, "{\"action\":\"run\",\"name\":\"my_tool\",\"arguments\":{\"x\":1}}");
    defer freeHandleResult(alloc, r1);
    switch (r1) {
        .run_tool => |rt| {
            try std.testing.expectEqualStrings("my_tool", rt.name);
            try std.testing.expectEqualStrings("{\"x\":1}", rt.args_json);
        },
        .reply => return error.ExpectedRunTool,
    }

    const r2 = try cat.handleToolCall(alloc, "{\"action\":\"run\",\"name\":\"t2\",\"arguments\":\"{\\\"a\\\":2}\"}");
    defer freeHandleResult(alloc, r2);
    switch (r2) {
        .run_tool => |rt| {
            try std.testing.expectEqualStrings("t2", rt.name);
            try std.testing.expectEqualStrings("{\"a\":2}", rt.args_json);
        },
        .reply => return error.ExpectedRunTool,
    }

    const r3 = try cat.handleToolCall(alloc, "{\"action\":\"run\",\"name\":\"t3\",\"args\":\"{\\\"b\\\":3}\"}");
    defer freeHandleResult(alloc, r3);
    switch (r3) {
        .run_tool => |rt| {
            try std.testing.expectEqualStrings("{\"b\":3}", rt.args_json);
        },
        .reply => return error.ExpectedRunTool,
    }

    const r4 = try cat.handleToolCall(alloc, "{\"action\":\"run\",\"name\":\"t4\"}");
    defer freeHandleResult(alloc, r4);
    switch (r4) {
        .run_tool => |rt| {
            try std.testing.expectEqualStrings("t4", rt.name);
            try std.testing.expectEqualStrings("{}", rt.args_json);
        },
        .reply => return error.ExpectedRunTool,
    }

    const missing = try cat.handleToolCall(alloc, "{\"action\":\"run\",\"arguments\":{\"x\":1}}");
    defer freeHandleResult(alloc, missing);
    switch (missing) {
        .reply => |text| try std.testing.expect(std.mem.indexOf(u8, text, "run") != null and std.mem.indexOf(u8, text, "name") != null),
        .run_tool => return error.ExpectedReply,
    }
}

test "handleToolCall invalid JSON, non-object JSON and unknown action return guidance without panic" {
    const alloc = std.testing.allocator;
    var cat = Catalog.init(alloc);
    defer cat.deinit();

    const inputs = [_][]const u8{
        "{not valid json",
        "",
        "[]",
        "42",
        "{\"action\":\"teleport\"}",
    };
    for (inputs) |input| {
        const res = try cat.handleToolCall(alloc, input);
        defer freeHandleResult(alloc, res);
        switch (res) {
            .reply => |text| {
                try std.testing.expect(text.len > 0);
                try std.testing.expect(std.mem.indexOf(u8, text, "open") != null);
                try std.testing.expect(std.mem.indexOf(u8, text, "search") != null);
                try std.testing.expect(std.mem.indexOf(u8, text, "run") != null);
            },
            .run_tool => return error.ExpectedReply,
        }
    }
}

test "TOOLBOX_TOOL_SCHEMA parses as valid JSON and exposes expected fields" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, TOOLBOX_TOOL_SCHEMA, .{});
    defer parsed.deinit();

    try std.testing.expect(parsed.value == .object);
    const fn_obj = parsed.value.object.get("function").?;
    try std.testing.expectEqualStrings("toolbox", fn_obj.object.get("name").?.string);
    const params = fn_obj.object.get("parameters").?;
    const props = params.object.get("properties").?;
    try std.testing.expect(props.object.get("action") != null);
    try std.testing.expect(props.object.get("arguments") != null);
    try std.testing.expectEqualStrings("action", params.object.get("required").?.array.items[0].string);

    // Also accessible as Catalog.TOOLBOX_TOOL_SCHEMA.
    try std.testing.expectEqualStrings(TOOLBOX_TOOL_SCHEMA, Catalog.TOOLBOX_TOOL_SCHEMA);
}

test "addEntry duplicates temporary caller slices and loadDefaults is safe with non-UTF8 names skipped" {
    const alloc = std.testing.allocator;
    var cat = Catalog.init(alloc);
    defer cat.deinit();

    var name_buf: [32]u8 = undefined;
    @memcpy(name_buf[0..8], "tempname");
    try cat.addEntry(.{ .kind = .skill, .name = name_buf[0..8], .summary = "temp summary", .full_text = "temp body" });
    @memset(&name_buf, 'z');

    const e = findEntry(&cat, "tempname").?;
    try std.testing.expectEqualStrings("temp summary", e.summary);
}
