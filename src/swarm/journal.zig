//! Swarm journal (WAL replay cache) and two-level token budget ledgers.
//!
//! Borrowed semantics from jiuwenswarm / SwarmFlow:
//! - Completed calls are recorded in an append-only JSONL journal keyed by a
//!   deterministic structural path key (`node_key`) + input signature (`sig`).
//!   On resume, cache hits skip model execution and spend zero new tokens.
//! - Two budget levels are enforced at call entry gates: `session` (team-wide)
//!   and `workflow` (per-run). Session exhaustion is terminal (must raise cap);
//!   workflow exhaustion suggests redesigning the flow. Already-paid calls
//!   MUST still be recorded to the journal (never re-pay on resume).

const std = @import("std");

pub const Scope = enum { none, session, workflow };

pub const PhaseSpend = struct {
    phase: []u8,
    tokens: u64,

    pub fn deinit(self: *PhaseSpend, alloc: std.mem.Allocator) void {
        alloc.free(self.phase);
        self.* = undefined;
    }
};

/// Thread-safe token ledger. `spent` uses atomic fetch-add so concurrent worker
/// threads can charge tokens immediately upon completion; phase breakdown is
/// protected by a mutex.
pub const BudgetLedger = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    total: ?u64,
    spent_tokens: std.atomic.Value(u64),
    mutex: std.Io.Mutex = .init,
    phase_map: std.StringHashMap(u64),

    pub fn init(io: std.Io, alloc: std.mem.Allocator, total: ?u64) BudgetLedger {
        return .{
            .io = io,
            .alloc = alloc,
            .total = total,
            .spent_tokens = std.atomic.Value(u64).init(0),
            .phase_map = std.StringHashMap(u64).init(alloc),
        };
    }

    pub fn deinit(self: *BudgetLedger) void {
        var it = self.phase_map.keyIterator();
        while (it.next()) |k| self.alloc.free(k.*);
        self.phase_map.deinit();
        self.* = undefined;
    }

    /// Charge tokens (thread-safe). Note: in-flight calls always get recorded.
    pub fn addTokens(self: *BudgetLedger, tokens: u64) void {
        _ = self.spent_tokens.fetchAdd(tokens, .monotonic);
    }

    /// Attribute tokens to a phase (call under main-thread join or mutex protected).
    pub fn addPhaseTokens(self: *BudgetLedger, phase: []const u8, tokens: u64) void {
        if (phase.len == 0 or tokens == 0) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.phase_map.getPtr(phase)) |p| {
            p.* += tokens;
        } else {
            const key_copy = self.alloc.dupe(u8, phase) catch return;
            self.phase_map.put(key_copy, tokens) catch {
                self.alloc.free(key_copy);
            };
        }
    }

    pub fn spent(self: *const BudgetLedger) u64 {
        return self.spent_tokens.load(.monotonic);
    }

    pub fn remaining(self: *const BudgetLedger) ?u64 {
        const t = self.total orelse return null;
        const s = self.spent();
        return if (t > s) t - s else 0;
    }

    pub fn exhausted(self: *const BudgetLedger) bool {
        const t = self.total orelse return false;
        return self.spent() >= t;
    }

    /// Returns top N phases by token spend (descending), owned by caller via freePhaseList.
    pub fn topPhases(self: *BudgetLedger, alloc: std.mem.Allocator, limit: usize) ![]PhaseSpend {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var list = std.ArrayList(PhaseSpend).empty;
        errdefer {
            for (list.items) |*p| p.deinit(alloc);
            list.deinit(alloc);
        }
        var it = self.phase_map.iterator();
        while (it.next()) |entry| {
            try list.append(alloc, .{
                .phase = try alloc.dupe(u8, entry.key_ptr.*),
                .tokens = entry.value_ptr.*,
            });
        }
        std.mem.sort(PhaseSpend, list.items, {}, struct {
            fn less(_: void, a: PhaseSpend, b: PhaseSpend) bool {
                return a.tokens > b.tokens;
            }
        }.less);
        const keep = @min(limit, list.items.len);
        for (list.items[keep..]) |*p| p.deinit(alloc);
        return try list.toOwnedSlice(alloc);
    }

    pub fn freePhaseList(alloc: std.mem.Allocator, items: []PhaseSpend) void {
        for (items) |*p| p.deinit(alloc);
        alloc.free(items);
    }
};

pub const Exhaustion = struct {
    scope: Scope,
    spent: u64,
    total: u64,

    /// Formats a user/model-facing explanation including the top token-consuming phases.
    pub fn formatMessage(self: Exhaustion, alloc: std.mem.Allocator, top_phases: []const PhaseSpend) ![]u8 {
        const label = switch (self.scope) {
            .session => "session token budget exhausted (terminal — raise session budget to continue)",
            .workflow => "workflow token budget exhausted (redesign flow or raise workflow budget)",
            .none => "token budget exhausted",
        };
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(alloc);
        try buf.print(alloc, "{s}: {d}/{d}", .{ label, self.spent, self.total });
        if (top_phases.len > 0) {
            try buf.appendSlice(alloc, " [top phases by tokens:");
            for (top_phases, 0..) |tp, i| {
                try buf.print(alloc, "{s}{s}={d}", .{ if (i > 0) ", " else " ", tp.phase, tp.tokens });
            }
            try buf.append(alloc, ']');
        }
        return buf.toOwnedSlice(alloc);
    }
};

/// Two-level budget gate (session first, then workflow). Borrows both ledger pointers;
/// ledgers must outlive the guard. Check at call ENTRY; never gate already-paid results.
pub const BudgetGuard = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    session: ?*BudgetLedger = null,
    workflow: ?*BudgetLedger = null,

    pub fn init(io: std.Io, alloc: std.mem.Allocator) BudgetGuard {
        return .{ .io = io, .alloc = alloc };
    }

    pub fn check(self: *const BudgetGuard) ?Exhaustion {
        // Session ledger first: session exhaustion is terminal and must not be
        // misreported as a per-workflow problem.
        if (self.session) |s| {
            if (s.exhausted()) {
                return .{ .scope = .session, .spent = s.spent(), .total = s.total orelse 0 };
            }
        }
        if (self.workflow) |w| {
            if (w.exhausted()) {
                return .{ .scope = .workflow, .spent = w.spent(), .total = w.total orelse 0 };
            }
        }
        return null;
    }

    /// Charge tokens to both active ledgers (call after a paid model call finishes).
    pub fn record(self: *BudgetGuard, phase: ?[]const u8, input_tokens: u64, output_tokens: u64) void {
        const total_tokens = input_tokens + output_tokens;
        if (self.session) |s| {
            s.addTokens(total_tokens);
            if (phase) |ph| s.addPhaseTokens(ph, total_tokens);
        }
        if (self.workflow) |w| {
            w.addTokens(total_tokens);
            if (phase) |ph| w.addPhaseTokens(ph, total_tokens);
        }
    }

    pub fn formatExhaustion(self: *const BudgetGuard, ex: Exhaustion) ![]u8 {
        const ledger = switch (ex.scope) {
            .session => self.session,
            else => self.workflow,
        };
        if (ledger) |l| {
            const tops = try l.topPhases(self.alloc, 3);
            defer BudgetLedger.freePhaseList(self.alloc, tops);
            return ex.formatMessage(self.alloc, tops);
        }
        return ex.formatMessage(self.alloc, &.{});
    }
};

pub fn signature(prompt: []const u8, extra: []const u8) u64 {
    const h1 = std.hash.Wyhash.hash(0x53C0A57, prompt);
    return std.hash.Wyhash.hash(h1, extra);
}

const Entry = struct {
    sig: u64,
    output: []u8,
    input_tokens: u64,
    output_tokens: u64,
    history: ?[]u8 = null,
};

const JsonRecord = struct {
    key: []const u8,
    sig: []const u8, // hex string to avoid u64 JSON integer limits
    phase: ?[]const u8 = null,
    output: []const u8,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    history: ?[]const u8 = null,
};

/// Append-only JSONL write-ahead replay cache. File and map operations are not
/// internally locked; callers can serialize multi-thread access with an external mutex.
pub const Journal = struct {
    io: std.Io,
    alloc: std.mem.Allocator,
    path: []u8,
    map: std.StringHashMap(Entry),
    cache_hits: usize = 0,

    pub fn open(io: std.Io, alloc: std.mem.Allocator, run_dir: []const u8) !Journal {
        try std.Io.Dir.cwd().createDirPath(io, run_dir);
        const path = try std.fmt.allocPrint(alloc, "{s}/journal.jsonl", .{run_dir});
        errdefer alloc.free(path);

        var map = std.StringHashMap(Entry).init(alloc);
        errdefer {
            var it = map.iterator();
            while (it.next()) |e| {
                alloc.free(e.key_ptr.*);
                alloc.free(e.value_ptr.output);
                if (e.value_ptr.history) |h| alloc.free(h);
            }
            map.deinit();
        }

        // Replay existing journal if present (later records overwrite earlier same key).
        if (std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(128 * 1024 * 1024))) |data| {
            defer alloc.free(data);
            var lines = std.mem.splitScalar(u8, data, '\n');
            while (lines.next()) |line_raw| {
                const line = std.mem.trim(u8, line_raw, " \t\r");
                if (line.len == 0) continue;
                parseAndApplyLine(alloc, &map, line) catch continue; // skip corrupt partial lines
            }
        } else |_| {}

        // Ensure file exists and seek to end for appending.
        {
            var f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch try std.Io.Dir.cwd().createFile(io, path, .{ .read = true });
            defer f.close(io);
            }

        return .{
            .io = io,
            .alloc = alloc,
            .path = path,
            .map = map,
        };
    }

    fn parseAndApplyLine(alloc: std.mem.Allocator, map: *std.StringHashMap(Entry), line: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidRecord;
        const obj = parsed.value.object;
        const key_v = obj.get("key") orelse return error.InvalidRecord;
        const sig_v = obj.get("sig") orelse return error.InvalidRecord;
        const out_v = obj.get("output") orelse return error.InvalidRecord;
        if (key_v != .string or sig_v != .string or out_v != .string) return error.InvalidRecord;
        const sig = try std.fmt.parseInt(u64, sig_v.string, 16);
        var in_tok: u64 = 0;
        var out_tok: u64 = 0;
        if (obj.get("input_tokens")) |v| if (v == .integer and v.integer >= 0) {
            in_tok = @intCast(v.integer);
        };
        if (obj.get("output_tokens")) |v| if (v == .integer and v.integer >= 0) {
            out_tok = @intCast(v.integer);
        };

        var hist_copy: ?[]u8 = null;
        if (obj.get("history")) |hv| {
            if (hv == .string) hist_copy = try alloc.dupe(u8, hv.string);
        }
        errdefer if (hist_copy) |h| alloc.free(h);

        const out_copy = try alloc.dupe(u8, out_v.string);
        errdefer alloc.free(out_copy);
        if (map.getEntry(key_v.string)) |existing| {
            // Reuse existing key allocation; replace value strings.
            alloc.free(existing.value_ptr.output);
            if (existing.value_ptr.history) |h| alloc.free(h);
            existing.value_ptr.* = .{ .sig = sig, .output = out_copy, .input_tokens = in_tok, .output_tokens = out_tok, .history = hist_copy };
        } else {
            const key_copy = try alloc.dupe(u8, key_v.string);
            errdefer alloc.free(key_copy);
            try map.put(key_copy, .{ .sig = sig, .output = out_copy, .input_tokens = in_tok, .output_tokens = out_tok, .history = hist_copy });
        }
    }

    pub fn deinit(self: *Journal) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            self.alloc.free(e.value_ptr.output);
            if (e.value_ptr.history) |h| self.alloc.free(h);
        }
        self.map.deinit();
        self.alloc.free(self.path);
        self.* = undefined;
    }

    /// Look up a completed node by deterministic structural key + input signature.
    pub fn lookup(self: *Journal, node_key: []const u8, sig: u64) ?Cached {
        if (self.map.get(node_key)) |entry| {
            if (entry.sig == sig) {
                const copy = self.alloc.dupe(u8, entry.output) catch return null;
                var hist_copy: ?[]u8 = null;
                if (entry.history) |h| {
                    hist_copy = self.alloc.dupe(u8, h) catch {
                        self.alloc.free(copy);
                        return null;
                    };
                }
                self.cache_hits += 1;
                return .{
                    .output = copy,
                    .input_tokens = entry.input_tokens,
                    .output_tokens = entry.output_tokens,
                    .history = hist_copy,
                };
            }
        }
        return null;
    }

    /// Persist a successfully completed node to the append-only JSONL WAL and index in memory.
    /// Call only for calls that actually finished and whose result is valid (not aborted mid-pause).
    pub fn recordSuccess(
        self: *Journal,
        node_key: []const u8,
        sig: u64,
        phase: ?[]const u8,
        output: []const u8,
        input_tokens: u64,
        output_tokens: u64,
    ) !void {
        return self.recordSuccessWithHistory(node_key, sig, phase, output, input_tokens, output_tokens, null);
    }

    /// Like `recordSuccess`, also persisting optional conversation `history` JSON.
    pub fn recordSuccessWithHistory(
        self: *Journal,
        node_key: []const u8,
        sig: u64,
        phase: ?[]const u8,
        output: []const u8,
        input_tokens: u64,
        output_tokens: u64,
        history: ?[]const u8,
    ) !void {
        var hex_buf: [16]u8 = undefined;
        const hex_slice = std.fmt.bufPrint(&hex_buf, "{x:0>16}", .{sig}) catch unreachable;

        const rec: JsonRecord = .{
            .key = node_key,
            .sig = hex_slice,
            .phase = phase,
            .output = output,
            .input_tokens = input_tokens,
            .output_tokens = output_tokens,
            .history = history,
        };
        const line_body = try std.json.Stringify.valueAlloc(self.alloc, rec, .{});
        defer self.alloc.free(line_body);
        const line = try std.fmt.allocPrint(self.alloc, "{s}\n", .{line_body});
        defer self.alloc.free(line);

        var f = try std.Io.Dir.cwd().openFile(self.io, self.path, .{ .mode = .read_write });
        defer f.close(self.io);
        const end_off = try f.length(self.io);
        try f.writePositionalAll(self.io, line, end_off);

        // Update in-memory index AFTER durable append.
        const out_copy = try self.alloc.dupe(u8, output);
        errdefer self.alloc.free(out_copy);
        var hist_copy: ?[]u8 = null;
        if (history) |h| hist_copy = try self.alloc.dupe(u8, h);
        errdefer if (hist_copy) |hc| self.alloc.free(hc);

        if (self.map.getEntry(node_key)) |existing| {
            self.alloc.free(existing.value_ptr.output);
            if (existing.value_ptr.history) |old_h| self.alloc.free(old_h);
            existing.value_ptr.* = .{ .sig = sig, .output = out_copy, .input_tokens = input_tokens, .output_tokens = output_tokens, .history = hist_copy };
        } else {
            const key_copy = try self.alloc.dupe(u8, node_key);
            errdefer self.alloc.free(key_copy);
            try self.map.put(key_copy, .{ .sig = sig, .output = out_copy, .input_tokens = input_tokens, .output_tokens = output_tokens, .history = hist_copy });
        }
    }
};

pub const Cached = struct {
    output: []u8,
    input_tokens: u64,
    output_tokens: u64,
    history: ?[]u8 = null,

    pub fn deinit(self: *Cached, alloc: std.mem.Allocator) void {
        alloc.free(self.output);
        if (self.history) |h| alloc.free(h);
        self.* = undefined;
    }
};

test "Journal persists across reopen, validates sig, and survives multiline quotes" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const sig_a = signature("prompt A", "model:deepseek-chat");
    const sig_b = signature("prompt B", "model:deepseek-chat");
    try std.testing.expect(sig_a != sig_b);

    {
        var j = try Journal.open(io, alloc, dir);
        defer j.deinit();
        try std.testing.expect((try lookupNone(&j, "step:0:a", sig_a)) == false);
        try j.recordSuccess("step:0:a", sig_a, "scan", "第一行\n带 \"引号\" 和 \\ 反斜杠", 120, 45);
        try j.recordSuccess("step:0:a", sig_a, "scan", "第一版结果", 120, 45); // older overwritten by next line
        try j.recordSuccess("step:0:a", sig_a, "scan", "最新结果\nline2", 121, 46);
        try j.recordSuccess("step:0:b", sig_b, "scan", "B result", 50, 20);
    }

    {
        var j2 = try Journal.open(io, alloc, dir);
        defer j2.deinit();
        var hit = j2.lookup("step:0:a", sig_a).?;
        defer hit.deinit(alloc);
        try std.testing.expectEqualStrings("最新结果\nline2", hit.output);
        try std.testing.expectEqual(@as(u64, 121), hit.input_tokens);
        try std.testing.expectEqual(@as(usize, 1), j2.cache_hits);

        // Changed input signature => cache miss (must recompute!)
        try std.testing.expect(j2.lookup("step:0:a", sig_b) == null);
        try std.testing.expect(j2.lookup("missing-key", sig_a) == null);
    }
}

fn lookupNone(j: *Journal, key: []const u8, sig: u64) !bool {
    if (j.lookup(key, sig)) |c_val| {
        var c = c_val;
        c.deinit(j.alloc);
        return true;
    }
    return false;
}

test "Journal skips corrupt partial trailing line on reopen" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    {
        var j = try Journal.open(io, alloc, dir);
        defer j.deinit();
        try j.recordSuccess("k1", 42, null, "ok", 10, 5);
    }
    // Simulate crash mid-append with partial JSON
    const jp = try std.fmt.allocPrint(alloc, "{s}/journal.jsonl", .{dir});
    defer alloc.free(jp);
    {
        var f = try std.Io.Dir.cwd().openFile(io, jp, .{ .mode = .read_write });
        defer f.close(io);
        const end_off = try f.length(io);
        try f.writePositionalAll(io, "{\"key\":\"broken\",\"sig\":\"0000", end_off);
    }
    var j2 = try Journal.open(io, alloc, dir);
    defer j2.deinit();
    var hit = j2.lookup("k1", 42).?;
    defer hit.deinit(alloc);
    try std.testing.expectEqualStrings("ok", hit.output);
}

test "BudgetGuard checks session before workflow and tracks top phases" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var session = BudgetLedger.init(io, alloc, 1000);
    defer session.deinit();
    var workflow = BudgetLedger.init(io, alloc, 300);
    defer workflow.deinit();
    var guard = BudgetGuard.init(io, alloc);
    guard.session = &session;
    guard.workflow = &workflow;

    try std.testing.expect(guard.check() == null);
    guard.record("scan", 150, 100); // 250 tokens
    try std.testing.expectEqual(@as(u64, 250), session.spent());
    try std.testing.expectEqual(@as(u64, 250), workflow.spent());
    try std.testing.expect(guard.check() == null); // workflow 250/300 not yet exhausted

    guard.record("write", 30, 25); // +55 => workflow 305/300 exhausted, session 305/1000 not
    const ex1 = guard.check().?;
    try std.testing.expectEqual(Scope.workflow, ex1.scope);
    const msg1 = try guard.formatExhaustion(ex1);
    defer alloc.free(msg1);
    try std.testing.expect(std.mem.indexOf(u8, msg1, "workflow token budget exhausted") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg1, "scan") != null);

    guard.record("write", 500, 200); // session also exceeds 1000 now
    const ex2 = guard.check().?;
    try std.testing.expectEqual(Scope.session, ex2.scope); // session terminal wins
}

test "Journal recordSuccessWithHistory persists and recordSuccess replaces history cleanly" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);

    const hist_json = "[{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"hello\"}]";
    {
        var j = try Journal.open(io, alloc, dir);
        defer j.deinit();
        try j.recordSuccessWithHistory("node:1", 77, "chat", "out-with-hist", 11, 7, hist_json);

        var hit = j.lookup("node:1", 77).?;
        defer hit.deinit(alloc);
        try std.testing.expectEqualStrings("out-with-hist", hit.output);
        try std.testing.expectEqualStrings(hist_json, hit.history.?);
    }

    {
        var j2 = try Journal.open(io, alloc, dir);
        defer j2.deinit();
        var hit = j2.lookup("node:1", 77).?;
        defer hit.deinit(alloc);
        try std.testing.expectEqualStrings("out-with-hist", hit.output);
        try std.testing.expectEqualStrings(hist_json, hit.history.?);

        try j2.recordSuccess("node:1", 77, "chat", "replaced-output", 12, 8);
        var replaced = j2.lookup("node:1", 77).?;
        defer replaced.deinit(alloc);
        try std.testing.expectEqualStrings("replaced-output", replaced.output);
        try std.testing.expect(replaced.history == null);
    }

    {
        var j3 = try Journal.open(io, alloc, dir);
        defer j3.deinit();
        var hit = j3.lookup("node:1", 77).?;
        defer hit.deinit(alloc);
        try std.testing.expectEqualStrings("replaced-output", hit.output);
        try std.testing.expect(hit.history == null);
    }
}
