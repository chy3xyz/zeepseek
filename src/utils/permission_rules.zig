//! Permission rules and session-scoped grants (fx-inspired).
//!
//! Persistent rules and in-memory session grants are evaluated by tool kind and
//! target (command for shell, path for file tools, URL for web). Pure `std`.

const std = @import("std");

pub const Mode = enum {
    allow,
    ask,
    deny,

    pub fn toString(self: Mode) []const u8 {
        return switch (self) {
            .allow => "allow",
            .ask => "ask",
            .deny => "deny",
        };
    }

    pub fn fromString(s: []const u8) ?Mode {
        if (std.ascii.eqlIgnoreCase(s, "allow")) return .allow;
        if (std.ascii.eqlIgnoreCase(s, "ask")) return .ask;
        if (std.ascii.eqlIgnoreCase(s, "deny")) return .deny;
        return null;
    }
};

pub const PermissionMode = enum {
    ask,
    auto,
    full_access,

    pub fn fromString(s: []const u8) ?PermissionMode {
        if (std.mem.eql(u8, s, "ask")) return .ask;
        if (std.mem.eql(u8, s, "auto")) return .auto;
        if (std.mem.eql(u8, s, "full_access")) return .full_access;
        return null;
    }

    pub fn toString(self: PermissionMode) []const u8 {
        return switch (self) {
            .ask => "ask",
            .auto => "auto",
            .full_access => "full_access",
        };
    }
};

pub const Rule = struct {
    tool: []u8,
    pattern: []u8,
    mode: Mode,
};

fn normalizeTool(tool_kind: []const u8) []const u8 {
    if (std.mem.eql(u8, tool_kind, "shell") or std.mem.eql(u8, tool_kind, "bash")) return "shell";
    if (std.mem.eql(u8, tool_kind, "file_write") or std.mem.eql(u8, tool_kind, "file_edit") or std.mem.eql(u8, tool_kind, "edit")) return "edit";
    if (std.mem.eql(u8, tool_kind, "file_read") or std.mem.eql(u8, tool_kind, "read")) return "read";
    if (std.mem.eql(u8, tool_kind, "glob")) return "glob";
    if (std.mem.eql(u8, tool_kind, "grep")) return "grep";
    if (std.mem.eql(u8, tool_kind, "web_scrape") or std.mem.eql(u8, tool_kind, "web_fetch") or std.mem.eql(u8, tool_kind, "web")) return "web";
    return tool_kind;
}

pub fn hasShellChain(cmd: []const u8) bool {
    const trimmed = std.mem.trim(u8, cmd, " ");
    return std.mem.indexOfAny(u8, trimmed, ";|&`$><\n\r") != null;
}

/// Iterative linear-space wildcard matcher supporting `*` (any byte sequence)
/// and `?` (any single byte). Classic star-pointer backtracking, no recursion.
pub fn wildcardMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null;
    var star_t: usize = 0;

    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star_p = p;
            p += 1;
            star_t = t;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_t += 1;
            t = star_t;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn isDomainPattern(pattern: []const u8) bool {
    return pattern.len >= 7 and std.ascii.eqlIgnoreCase(pattern[0..7], "domain:");
}

/// Normalizes a URL or bare host into lowercase ASCII without scheme, port,
/// path, query, fragment, or one trailing dot. Returns null if too long.
fn extractHost(target: []const u8, buf: []u8) ?[]const u8 {
    var s = std.mem.trim(u8, target, " \t\r\n");
    if (s.len >= 7 and std.ascii.eqlIgnoreCase(s[0..7], "http://")) {
        s = s[7..];
    } else if (s.len >= 8 and std.ascii.eqlIgnoreCase(s[0..8], "https://")) {
        s = s[8..];
    }
    const end = std.mem.indexOfAny(u8, s, "/?#:") orelse s.len;
    var host = s[0..end];
    if (host.len > 0 and host[host.len - 1] == '.') {
        host = host[0 .. host.len - 1];
    }
    if (host.len == 0 or host.len > buf.len) return null;
    for (host, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return buf[0..host.len];
}

fn webRuleMatches(rule: Rule, host: ?[]const u8, target: []const u8) bool {
    if (isDomainPattern(rule.pattern)) {
        const raw = rule.pattern[7..];
        var buf: [1024]u8 = undefined;
        if (raw.len > buf.len) return false;
        for (raw, 0..) |c, i| buf[i] = std.ascii.toLower(c);
        var p_host = buf[0..raw.len];
        if (p_host.len > 0 and p_host[p_host.len - 1] == '.') {
            p_host = p_host[0 .. p_host.len - 1];
        }
        if (host) |h| {
            if (rule.mode == .allow) {
                if (std.mem.indexOfAny(u8, p_host, "*?") != null) return false;
                return std.mem.eql(u8, p_host, h);
            }
            return wildcardMatch(p_host, h);
        }
        return false;
    }
    if (rule.mode == .allow) return false;
    return wildcardMatch(rule.pattern, target);
}

pub const RuleSet = struct {
    alloc: std.mem.Allocator,
    rules: std.ArrayList(Rule) = .empty,
    session_grants: std.ArrayList(Rule) = .empty,

    pub fn init(alloc: std.mem.Allocator) RuleSet {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *RuleSet) void {
        self.clearRules();
        self.clearSessionGrants();
        self.rules.deinit(self.alloc);
        self.session_grants.deinit(self.alloc);
    }

    fn freeRuleList(self: *RuleSet, list: *std.ArrayList(Rule)) void {
        for (list.items) |r| {
            self.alloc.free(r.tool);
            self.alloc.free(r.pattern);
        }
        list.clearRetainingCapacity();
    }

    pub fn addRule(self: *RuleSet, tool_kind: []const u8, pattern: []const u8, mode: Mode) !void {
        const norm = normalizeTool(tool_kind);
        const tool_copy = try self.alloc.dupe(u8, norm);
        errdefer self.alloc.free(tool_copy);
        const pat_copy = try self.alloc.dupe(u8, pattern);
        errdefer self.alloc.free(pat_copy);
        try self.rules.append(self.alloc, .{
            .tool = tool_copy,
            .pattern = pat_copy,
            .mode = mode,
        });
    }

    pub fn clearRules(self: *RuleSet) void {
        self.freeRuleList(&self.rules);
    }

    pub fn addSessionGrant(self: *RuleSet, tool_kind: []const u8, pattern: []const u8) !void {
        const norm = normalizeTool(tool_kind);
        const tool_copy = try self.alloc.dupe(u8, norm);
        errdefer self.alloc.free(tool_copy);
        const pat_copy = try self.alloc.dupe(u8, pattern);
        errdefer self.alloc.free(pat_copy);
        try self.session_grants.append(self.alloc, .{
            .tool = tool_copy,
            .pattern = pat_copy,
            .mode = .allow,
        });
    }

    pub fn clearSessionGrants(self: *RuleSet) void {
        self.freeRuleList(&self.session_grants);
    }

    pub fn ruleCount(self: *const RuleSet) usize {
        return self.rules.items.len;
    }

    pub fn sessionGrantCount(self: *const RuleSet) usize {
        return self.session_grants.items.len;
    }

    pub fn evaluate(self: *const RuleSet, tool_kind: []const u8, target: []const u8) Mode {
        const norm = normalizeTool(tool_kind);
        const is_web = std.mem.eql(u8, norm, "web");
        const is_shell = std.mem.eql(u8, norm, "shell");

        var host_buf: [1024]u8 = undefined;
        const host: ?[]const u8 = if (is_web) extractHost(target, &host_buf) else null;

        var matched: ?Mode = null;
        for (self.rules.items) |rule| {
            const tool_ok = std.mem.eql(u8, rule.tool, norm) or std.mem.eql(u8, rule.tool, "*");
            if (!tool_ok) continue;

            const pat_ok = if (is_web)
                webRuleMatches(rule, host, target)
            else blk: {
                if (!wildcardMatch(rule.pattern, target)) break :blk false;
                if (is_shell and rule.mode == .allow and hasShellChain(target)) break :blk false;
                break :blk true;
            };
            if (pat_ok) matched = rule.mode;
        }
        if (is_shell and hasShellChain(target)) {
            var seg_it = std.mem.tokenizeAny(u8, target, ";&|\n\r");
            while (seg_it.next()) |raw_seg| {
                const seg = std.mem.trim(u8, raw_seg, " \t");
                if (seg.len == 0) continue;
                for (self.rules.items) |rule| {
                    if (rule.mode != .deny) continue;
                    const tool_ok = std.mem.eql(u8, rule.tool, norm) or std.mem.eql(u8, rule.tool, "*");
                    if (!tool_ok) continue;
                    if (wildcardMatch(rule.pattern, seg)) return .deny;
                }
            }
        }
        if (matched) |m| return m;

        var granted = false;
        for (self.session_grants.items) |grant| {
            const tool_ok = std.mem.eql(u8, grant.tool, norm) or std.mem.eql(u8, grant.tool, "*");
            if (!tool_ok) continue;
            if (is_shell and hasShellChain(target)) continue;

            const exact = std.mem.eql(u8, grant.pattern, target);
            const prefix_wild = grant.pattern.len > 0 and
                grant.pattern[grant.pattern.len - 1] == '*' and
                wildcardMatch(grant.pattern, target);
            if (exact or prefix_wild) granted = true;
        }
        return if (granted) .allow else .ask;
    }
};

test "Mode and PermissionMode string conversions" {
    try std.testing.expectEqual(Mode.allow, Mode.fromString("allow").?);
    try std.testing.expectEqual(Mode.ask, Mode.fromString("ASK").?);
    try std.testing.expectEqual(Mode.deny, Mode.fromString("deny").?);
    try std.testing.expect(Mode.fromString("nope") == null);
    try std.testing.expectEqualStrings("deny", Mode.deny.toString());
    try std.testing.expectEqualStrings("allow", Mode.allow.toString());
    try std.testing.expectEqualStrings("ask", Mode.ask.toString());

    try std.testing.expectEqual(PermissionMode.full_access, PermissionMode.fromString("full_access").?);
    try std.testing.expectEqual(PermissionMode.auto, PermissionMode.fromString("auto").?);
    try std.testing.expectEqual(PermissionMode.ask, PermissionMode.fromString("ask").?);
    try std.testing.expect(PermissionMode.fromString("full") == null);
    try std.testing.expectEqualStrings("full_access", PermissionMode.full_access.toString());
    try std.testing.expectEqualStrings("auto", PermissionMode.auto.toString());
}

test "wildcardMatch empty patterns and texts" {
    try std.testing.expect(wildcardMatch("", ""));
    try std.testing.expect(!wildcardMatch("", "a"));
    try std.testing.expect(!wildcardMatch("a", ""));
    try std.testing.expect(wildcardMatch("*", ""));
    try std.testing.expect(wildcardMatch("***", ""));
    try std.testing.expect(wildcardMatch("*", "anything"));
    try std.testing.expect(wildcardMatch("***", "anything"));
    try std.testing.expect(!wildcardMatch("?", ""));
    try std.testing.expect(wildcardMatch("?", "x"));
    try std.testing.expect(!wildcardMatch("?", "xy"));
    try std.testing.expect(wildcardMatch("??", "xy"));
}

test "wildcardMatch a*b*c backtracking" {
    try std.testing.expect(wildcardMatch("a*b*c", "abc"));
    try std.testing.expect(wildcardMatch("a*b*c", "axxbxxc"));
    try std.testing.expect(wildcardMatch("a*b*c", "abbbbbbc"));
    try std.testing.expect(!wildcardMatch("a*b*c", "axxbxx"));
    try std.testing.expect(!wildcardMatch("a*b*c", "xabc"));
    try std.testing.expect(wildcardMatch("*a?c*", "zzabcdzz"));
    try std.testing.expect(!wildcardMatch("*a?c*", "zzaczz"));
    try std.testing.expect(wildcardMatch("a*b*a", "ababa"));
}

test "hasShellChain detects shell operators and ignores safe commands" {
    try std.testing.expect(!hasShellChain("git status"));
    try std.testing.expect(!hasShellChain("  ls -la  "));
    try std.testing.expect(hasShellChain("a;b"));
    try std.testing.expect(hasShellChain("a | b"));
    try std.testing.expect(hasShellChain("a && b"));
    try std.testing.expect(hasShellChain("sleep 1 &"));
    try std.testing.expect(hasShellChain("`whoami`"));
    try std.testing.expect(hasShellChain("echo $HOME"));
    try std.testing.expect(hasShellChain("echo hi > out"));
    try std.testing.expect(hasShellChain("cat < in"));
    try std.testing.expect(hasShellChain("a\nb"));
    try std.testing.expect(hasShellChain("a\rb"));
}

test "tool kind normalization" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();

    try rs.addRule("bash", "ls *", .allow);
    try rs.addRule("file_edit", "*.zig", .deny);
    try rs.addRule("file_read", "*.md", .allow);
    try rs.addRule("web_fetch", "domain:example.com", .allow);
    try rs.addRule("custom_tool", "foo", .deny);

    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "ls -la"));
    try std.testing.expectEqual(Mode.deny, rs.evaluate("edit", "main.zig"));
    try std.testing.expectEqual(Mode.deny, rs.evaluate("file_write", "main.zig"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("read", "README.md"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("web", "https://example.com"));
    try std.testing.expectEqual(Mode.deny, rs.evaluate("custom_tool", "foo"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("other", "foo"));

    try rs.addRule("*", "*secret*", .deny);
    try std.testing.expectEqual(Mode.deny, rs.evaluate("grep", "mysecret.txt"));
}

test "last match wins and narrower deny overrides broad allow" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();

    try rs.addRule("shell", "git *", .allow);
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "git status"));
    try rs.addRule("shell", "git push *", .deny);
    try std.testing.expectEqual(Mode.deny, rs.evaluate("shell", "git push origin main"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "git status"));

    try rs.addRule("shell", "git push *", .allow);
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "git push origin main"));
    try std.testing.expectEqual(@as(usize, 3), rs.ruleCount());
}

test "shell allow protected against chains while deny matches chains" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();

    try rs.addRule("shell", "git *", .allow);
    try std.testing.expectEqual(Mode.allow, rs.evaluate("bash", "git status"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "git status && rm -rf build"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "git status; ls"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "git status | sh"));

    try rs.addRule("shell", "git *", .deny);
    try std.testing.expectEqual(Mode.deny, rs.evaluate("shell", "git status && git push origin main"));

    var rs2 = RuleSet.init(alloc);
    defer rs2.deinit();
    try rs2.addRule("shell", "*git push*", .deny);
    try std.testing.expectEqual(Mode.deny, rs2.evaluate("shell", "git status && git push origin main"));
    try std.testing.expectEqual(Mode.ask, rs2.evaluate("shell", "git status"));
}

test "chained shell commands cannot evade narrow deny rules" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();

    try rs.addRule("shell", "git *", .allow);
    try rs.addRule("shell", "git push *", .deny);
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "git status"));
    try std.testing.expectEqual(Mode.deny, rs.evaluate("shell", "git status && git push origin main"));
    try std.testing.expectEqual(Mode.deny, rs.evaluate("shell", "ls; git push origin main"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "npm test"));
}

test "wildcard rule matches paths and ask rules" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();
    try rs.addRule("edit", "/etc/*", .deny);
    try rs.addRule("edit", "/tmp/*", .ask);
    try std.testing.expectEqual(Mode.deny, rs.evaluate("edit", "/etc/passwd"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("edit", "/tmp/scratch.txt"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("edit", "/home/user/file"));
}

test "session grants match, protect shell chains, and clear independently" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();

    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "ls -la"));
    try rs.addSessionGrant("bash", "ls -la");
    try rs.addSessionGrant("shell", "git status*");
    try rs.addSessionGrant("shell", "npm run *");
    try std.testing.expectEqual(@as(usize, 3), rs.sessionGrantCount());
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "ls -la"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "ls -la /tmp"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "git status --short"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "git status && rm -rf /"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "npm run build"));

    // Persistent rule wins over session grant.
    try rs.addRule("shell", "npm *", .ask);
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "npm run build"));

    // Non-trailing wildcard grants only match exact string.
    try rs.addSessionGrant("edit", "src/*_test");
    try std.testing.expectEqual(Mode.ask, rs.evaluate("edit", "src/foo_test"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("edit", "src/*_test"));

    // clearRules does not touch session grants.
    rs.clearRules();
    try std.testing.expectEqual(@as(usize, 0), rs.ruleCount());
    try std.testing.expectEqual(@as(usize, 4), rs.sessionGrantCount());
    try std.testing.expectEqual(Mode.allow, rs.evaluate("shell", "npm run build"));

    rs.clearSessionGrants();
    try std.testing.expectEqual(@as(usize, 0), rs.sessionGrantCount());
    try std.testing.expectEqual(Mode.ask, rs.evaluate("shell", "ls -la"));
}

test "clearRules frees strings and is safe to call repeatedly before deinit" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();

    var i: usize = 0;
    while (i < 50) : (i += 1) {
        try rs.addRule("shell", "echo something long enough to allocate heap", .allow);
        try rs.addSessionGrant("edit", "/very/long/path/to/some/file/in/project");
    }
    try std.testing.expectEqual(@as(usize, 50), rs.ruleCount());
    rs.clearRules();
    try std.testing.expectEqual(@as(usize, 0), rs.ruleCount());
    rs.clearRules();
    try std.testing.expectEqual(@as(usize, 50), rs.sessionGrantCount());
    rs.clearSessionGrants();
    rs.clearSessionGrants();
    try rs.addRule("shell", "after clear", .deny);
    try std.testing.expectEqual(Mode.deny, rs.evaluate("shell", "after clear"));
}

test "web allow exact domain with case, trailing dot, port, and scheme normalization" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();
    try rs.addRule("web", "domain:example.com", .allow);

    try std.testing.expectEqual(Mode.allow, rs.evaluate("web", "https://Example.com./docs"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("web", "HTTPS://EXAMPLE.COM:8443/a?b=1#c"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("web", "example.com"));
    try std.testing.expectEqual(Mode.allow, rs.evaluate("web", "http://Example.Com"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://sub.example.com/docs"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://example.com.evil.com/"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://example.com../"));

    try rs.addRule("web_scrape", "DOMAIN:API.Example.com.", .allow);
    try std.testing.expectEqual(Mode.allow, rs.evaluate("web_fetch", "https://api.example.com/v1"));
}

test "web allow wildcards and non-domain patterns never authorize" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();
    try rs.addRule("web", "*", .allow);
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://anything.com"));

    try rs.addRule("web", "domain:*.example.com", .allow);
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://sub.example.com"));

    try rs.addRule("web", "domain:docs.*.com", .allow);
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://docs.x.com"));

    try rs.addRule("web", "https://secure.example.org/*", .allow);
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://secure.example.org/page"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://anything.com"));
}

test "web deny domain wildcards and non-domain URL patterns" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();
    try rs.addRule("web", "domain:*.example.com", .deny);
    try std.testing.expectEqual(Mode.deny, rs.evaluate("web", "https://sub.example.com/x"));
    try std.testing.expectEqual(Mode.deny, rs.evaluate("web", "https://deep.sub.example.com"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://example.com"));
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://other.com"));

    try rs.addRule("web", "domain:example.com", .ask);
    try std.testing.expectEqual(Mode.ask, rs.evaluate("web", "https://example.com/"));

    var rs2 = RuleSet.init(alloc);
    defer rs2.deinit();
    try rs2.addRule("web", "*/private/*", .deny);
    try std.testing.expectEqual(Mode.deny, rs2.evaluate("web", "https://any.host.io/private/data"));
}

test "web last-match-wins with broad deny and narrow domain allow" {
    const alloc = std.testing.allocator;
    var rs = RuleSet.init(alloc);
    defer rs.deinit();
    try rs.addRule("web", "*", .deny);
    try rs.addRule("web", "domain:docs.example.com", .allow);
    try std.testing.expectEqual(Mode.allow, rs.evaluate("web", "https://docs.example.com/a"));
    try std.testing.expectEqual(Mode.deny, rs.evaluate("web", "https://other.com"));

    // Reversing insertion order flips the result because the last rule wins.
    try rs.addRule("web", "domain:*.example.com", .deny);
    try std.testing.expectEqual(Mode.deny, rs.evaluate("web", "https://docs.example.com/a"));
}
