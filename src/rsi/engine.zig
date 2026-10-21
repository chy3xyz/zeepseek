//! One-step harness search. Model weights stay frozen.
//!
//! `probe` calls the injected runner once per candidate. There is no network
//! and no ground-truth label. A winner replaces the live harness only when
//! its error count is no worse than the baseline.

const std = @import("std");
const harness_mod = @import("harness.zig");
const meta_mod = @import("meta.zig");

pub const Harness = harness_mod.Harness;
pub const Patch = harness_mod.Patch;
pub const patchAllowed = harness_mod.patchAllowed;
pub const apply = harness_mod.apply;
pub const MetaStore = meta_mod.MetaStore;

pub const verify_step = "verify the result before finishing";
pub const restate_step = "restate the goal";
pub const validate_tool = "validate";
pub const evidence_clause = "State the goal, then the evidence, then the result.";

const prompt_bank = [_][]const u8{evidence_clause};
const snapshot_cap = 8;

pub const Trajectory = struct {
    version: u32,
    goal: []const u8,
    trace: []const u8,
    error_count: u32,
    duration_ms: u64,
};

pub const Runner = *const fn (alloc: std.mem.Allocator, harness: *const Harness, goal: []const u8) anyerror!Trajectory;

pub const StepOutcome = struct {
    improved: bool,
    chosen_version: u32,
    candidate_count: usize,
};

pub const Engine = struct {
    allocator: std.mem.Allocator,
    current: Harness,
    snapshots: std.ArrayList(Harness) = .empty,
    meta: MetaStore,
    k_budget: u8 = 1,
    candidate_budget: u8 = 3,

    pub fn init(alloc: std.mem.Allocator, seed: *const Harness) !Engine {
        return .{
            .allocator = alloc,
            .current = try seed.clone(alloc),
            .meta = MetaStore.init(alloc),
        };
    }

    pub fn deinit(self: *Engine) void {
        self.current.deinit(self.allocator);
        for (self.snapshots.items) |snap| snap.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.meta.deinit();
    }

    pub fn propose(self: *Engine, goal: []const u8, last_trajectory: ?Trajectory) ![]Harness {
        var out: std.ArrayList(Harness) = .empty;
        errdefer {
            for (out.items) |item| item.deinit(self.allocator);
            out.deinit(self.allocator);
        }

        if (last_trajectory) |traj| {
            if (traj.error_count > 0) {
                try self.addCandidate(&out, .{
                    .field = .plan_steps,
                    .op = .append,
                    .text = verify_step,
                });
            }
            if (std.mem.indexOf(u8, traj.trace, "tool") != null) {
                try self.addCandidate(&out, .{
                    .field = .tool_order,
                    .op = .append,
                    .text = validate_tool,
                });
            }
        }
        for (prompt_bank) |clause| {
            try self.addCandidate(&out, .{
                .field = .system_prompt,
                .op = .append,
                .text = clause,
            });
        }
        if (self.meta.recall(taskKind(goal))) |pattern| {
            const recalled = Patch{
                .field = .system_prompt,
                .op = .append,
                .text = pattern.text,
            };
            if (patchAllowed(recalled)) try self.addCandidate(&out, recalled);
        }
        if (out.items.len < 2) {
            try self.addCandidate(&out, .{
                .field = .plan_steps,
                .op = .append,
                .text = restate_step,
            });
        }
        if (out.items.len < 2) {
            try self.addCandidate(&out, .{
                .field = .plan_steps,
                .op = .append,
                .text = verify_step,
            });
        }

        return try out.toOwnedSlice(self.allocator);
    }

    pub fn probe(self: *Engine, runner: Runner, goal: []const u8, candidates: []const Harness) ![]Trajectory {
        const out = try self.allocator.alloc(Trajectory, candidates.len);
        errdefer self.allocator.free(out);
        for (candidates, 0..) |*candidate, i| {
            out[i] = try runner(self.allocator, candidate, goal);
        }
        return out;
    }

    pub fn contrast(trajectories: []const Trajectory) usize {
        if (trajectories.len == 0) return 0;
        var best: usize = 0;
        var i: usize = 1;
        while (i < trajectories.len) : (i += 1) {
            if (prefers(trajectories[i], trajectories[best])) best = i;
        }
        return best;
    }

    pub fn compose(self: *Engine, winner_harness: Harness) !void {
        if (self.snapshots.items.len == snapshot_cap) {
            var oldest = self.snapshots.orderedRemove(0);
            oldest.deinit(self.allocator);
        }
        try self.snapshots.append(self.allocator, self.current);
        self.current = winner_harness;
    }

    pub fn learn(
        self: *Engine,
        task_goal: []const u8,
        baseline: Trajectory,
        winner: Trajectory,
        patch_text: []const u8,
    ) !void {
        if (winner.error_count < baseline.error_count) {
            try self.meta.record(taskKind(task_goal), patch_text);
        }
    }

    pub fn rollback(self: *Engine) !void {
        const prev = self.snapshots.pop() orelse return error.NoSnapshot;
        self.current.deinit(self.allocator);
        self.current = prev;
    }

    pub fn step(self: *Engine, runner: Runner, goal: []const u8, last: ?Trajectory) !StepOutcome {
        if (self.k_budget == 0) {
            return .{
                .improved = false,
                .chosen_version = self.current.version,
                .candidate_count = 0,
            };
        }

        const baseline: Trajectory = if (last) |traj| traj else try runner(self.allocator, &self.current, goal);
        const candidates = try self.propose(goal, baseline);
        const candidate_count = candidates.len;

        const trajectories = self.probe(runner, goal, candidates) catch |err| {
            freeHarnesses(self.allocator, candidates);
            return err;
        };
        defer self.allocator.free(trajectories);

        if (candidate_count == 0) {
            self.allocator.free(candidates);
            return .{
                .improved = false,
                .chosen_version = self.current.version,
                .candidate_count = 0,
            };
        }

        const idx = Engine.contrast(trajectories);
        const winner_traj = trajectories[idx];
        if (winner_traj.error_count > baseline.error_count) {
            freeHarnesses(self.allocator, candidates);
            return .{
                .improved = false,
                .chosen_version = self.current.version,
                .candidate_count = candidate_count,
            };
        }

        const patch_text = addedText(&self.current, &candidates[idx]);
        self.learn(goal, baseline, winner_traj, patch_text) catch |err| {
            freeHarnesses(self.allocator, candidates);
            return err;
        };

        const winner = candidates[idx];
        for (candidates, 0..) |candidate, i| {
            if (i != idx) candidate.deinit(self.allocator);
        }
        self.allocator.free(candidates);

        self.compose(winner) catch |err| {
            winner.deinit(self.allocator);
            return err;
        };
        return .{
            .improved = true,
            .chosen_version = self.current.version,
            .candidate_count = candidate_count,
        };
    }

    fn candidateLimit(self: *const Engine) usize {
        var n: usize = self.candidate_budget;
        if (n < 2) n = 2;
        if (n > 4) n = 4;
        return n;
    }

    fn addCandidate(self: *Engine, out: *std.ArrayList(Harness), patch: Patch) !void {
        if (out.items.len >= self.candidateLimit()) return;
        if (!patchAllowed(patch)) return;
        const next = apply(self.allocator, &self.current, patch) catch |err| switch (err) {
            error.Rejected, error.NotFound => return,
            else => return err,
        };
        if (sameContent(&self.current, &next) or containsHarness(out.items, &next)) {
            next.deinit(self.allocator);
            return;
        }
        out.append(self.allocator, next) catch |err| {
            next.deinit(self.allocator);
            return err;
        };
    }
};

pub fn taskKind(goal: []const u8) []const u8 {
    if (containsIgnoreCase(goal, "code") or containsIgnoreCase(goal, "zig") or containsIgnoreCase(goal, "test")) {
        return "code";
    }
    if (containsIgnoreCase(goal, "write") or containsIgnoreCase(goal, "doc")) return "writing";
    return "general";
}

fn prefers(a: Trajectory, b: Trajectory) bool {
    if (a.error_count != b.error_count) return a.error_count < b.error_count;
    if (a.duration_ms != b.duration_ms) return a.duration_ms < b.duration_ms;
    return a.trace.len > b.trace.len;
}

fn sameContent(a: *const Harness, b: *const Harness) bool {
    if (a.retry_limit != b.retry_limit) return false;
    if (!std.mem.eql(u8, a.system_prompt, b.system_prompt)) return false;
    if (!listEql(a.tool_order, b.tool_order)) return false;
    return listEql(a.plan_steps, b.plan_steps);
}

fn listEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

fn containsHarness(items: []const Harness, needle: *const Harness) bool {
    for (items) |*item| {
        if (sameContent(item, needle)) return true;
    }
    return false;
}

fn addedText(before: *const Harness, after: *const Harness) []const u8 {
    if (after.plan_steps.len == before.plan_steps.len + 1) {
        return after.plan_steps[after.plan_steps.len - 1];
    }
    if (after.tool_order.len == before.tool_order.len + 1) {
        return after.tool_order[after.tool_order.len - 1];
    }
    if (after.system_prompt.len > before.system_prompt.len and std.mem.startsWith(u8, after.system_prompt, before.system_prompt)) {
        var suffix = after.system_prompt[before.system_prompt.len..];
        if (suffix.len > 0 and suffix[0] == ' ') suffix = suffix[1..];
        return suffix;
    }
    return "";
}

fn freeHarnesses(alloc: std.mem.Allocator, items: []Harness) void {
    for (items) |item| item.deinit(alloc);
    alloc.free(items);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn stepsContain(harness: *const Harness, needle: []const u8) bool {
    for (harness.plan_steps) |step_text| {
        if (std.mem.indexOf(u8, step_text, needle) != null) return true;
    }
    return false;
}

fn testSeed(alloc: std.mem.Allocator) !Harness {
    return Harness.init(alloc, 1, "You are a careful agent.", &.{ "read", "edit" }, &.{"understand the goal"}, 1, null);
}

fn verifyRunner(alloc: std.mem.Allocator, harness: *const Harness, goal: []const u8) !Trajectory {
    _ = alloc;
    const ok = stepsContain(harness, "verify");
    return .{
        .version = harness.version,
        .goal = goal,
        .trace = if (ok) "checked" else "missing check",
        .error_count = if (ok) 0 else 2,
        .duration_ms = if (ok) 5 else 12,
    };
}

fn alwaysNine(alloc: std.mem.Allocator, harness: *const Harness, goal: []const u8) !Trajectory {
    _ = alloc;
    return .{
        .version = harness.version,
        .goal = goal,
        .trace = "tool failed hard",
        .error_count = 9,
        .duration_ms = 40,
    };
}

test "propose returns 2 to 4 candidates" {
    const alloc = std.testing.allocator;
    var seed = try testSeed(alloc);
    defer seed.deinit(alloc);
    var engine = try Engine.init(alloc, &seed);
    defer engine.deinit();

    const last = Trajectory{
        .version = seed.version,
        .goal = "fix the zig test",
        .trace = "tool returned an empty diff",
        .error_count = 2,
        .duration_ms = 30,
    };
    const candidates = try engine.propose("fix the zig test", last);
    defer freeHarnesses(alloc, candidates);

    try std.testing.expect(candidates.len >= 2);
    try std.testing.expect(candidates.len <= 4);
    try std.testing.expect(candidates.len <= engine.candidateLimit());
}

test "contrast picks the trajectory with fewer errors" {
    const trajectories = [_]Trajectory{
        .{ .version = 1, .goal = "g", .trace = "long trace here", .error_count = 3, .duration_ms = 1 },
        .{ .version = 2, .goal = "g", .trace = "short", .error_count = 1, .duration_ms = 90 },
        .{ .version = 3, .goal = "g", .trace = "mid", .error_count = 2, .duration_ms = 1 },
    };
    try std.testing.expectEqual(@as(usize, 1), Engine.contrast(&trajectories));

    const tied_errors = [_]Trajectory{
        .{ .version = 1, .goal = "g", .trace = "aa", .error_count = 0, .duration_ms = 20 },
        .{ .version = 2, .goal = "g", .trace = "a", .error_count = 0, .duration_ms = 5 },
    };
    try std.testing.expectEqual(@as(usize, 1), Engine.contrast(&tied_errors));

    const tied_time = [_]Trajectory{
        .{ .version = 1, .goal = "g", .trace = "ab", .error_count = 0, .duration_ms = 5 },
        .{ .version = 2, .goal = "g", .trace = "abcd", .error_count = 0, .duration_ms = 5 },
    };
    try std.testing.expectEqual(@as(usize, 1), Engine.contrast(&tied_time));
}

test "step adopts verify when that plan step clears errors" {
    const alloc = std.testing.allocator;
    var seed = try testSeed(alloc);
    defer seed.deinit(alloc);
    var engine = try Engine.init(alloc, &seed);
    defer engine.deinit();

    const before = engine.current.version;
    const outcome = try engine.step(verifyRunner, "fix the zig test", null);
    const has_verify = stepsContain(&engine.current, "verify");
    if (!has_verify) {
        try std.testing.expect(outcome.improved);
        try std.testing.expect(engine.current.version > before);
    }
    try std.testing.expect(has_verify);
    try std.testing.expect(outcome.improved);
    try std.testing.expect(outcome.chosen_version > before);
    try std.testing.expect(outcome.candidate_count >= 2 and outcome.candidate_count <= 4);

    const learned = engine.meta.recall("code") orelse return error.MissingPattern;
    try std.testing.expectEqualStrings(verify_step, learned.text);
    try std.testing.expect(engine.meta.recall("writing") == null);
}

test "a worse runner does not replace the current harness" {
    const alloc = std.testing.allocator;
    var seed = try testSeed(alloc);
    defer seed.deinit(alloc);
    var engine = try Engine.init(alloc, &seed);
    defer engine.deinit();

    const prompt = try alloc.dupe(u8, engine.current.system_prompt);
    defer alloc.free(prompt);
    const step_text = try alloc.dupe(u8, engine.current.plan_steps[0]);
    defer alloc.free(step_text);
    const before = engine.current.version;

    const baseline = Trajectory{
        .version = before,
        .goal = "fix the zig test",
        .trace = "clean",
        .error_count = 0,
        .duration_ms = 1,
    };
    const outcome = try engine.step(alwaysNine, "fix the zig test", baseline);
    try std.testing.expect(!outcome.improved);
    try std.testing.expectEqual(before, engine.current.version);
    try std.testing.expectEqual(before, outcome.chosen_version);
    try std.testing.expectEqualStrings(prompt, engine.current.system_prompt);
    try std.testing.expectEqual(@as(usize, 1), engine.current.plan_steps.len);
    try std.testing.expectEqualStrings(step_text, engine.current.plan_steps[0]);
    try std.testing.expect(engine.meta.recall("code") == null);
}

test "rollback restores the pre-compose prompt and steps" {
    const alloc = std.testing.allocator;
    var seed = try testSeed(alloc);
    defer seed.deinit(alloc);
    var engine = try Engine.init(alloc, &seed);
    defer engine.deinit();

    try std.testing.expectError(error.NoSnapshot, engine.rollback());

    const prompt = try alloc.dupe(u8, engine.current.system_prompt);
    defer alloc.free(prompt);
    const step_text = try alloc.dupe(u8, engine.current.plan_steps[0]);
    defer alloc.free(step_text);
    const step_count = engine.current.plan_steps.len;

    const winner = try apply(alloc, &engine.current, .{
        .field = .plan_steps,
        .op = .append,
        .text = "extra step",
    });
    try engine.compose(winner);
    try std.testing.expectEqual(step_count + 1, engine.current.plan_steps.len);

    try engine.rollback();
    try std.testing.expectEqualStrings(prompt, engine.current.system_prompt);
    try std.testing.expectEqual(step_count, engine.current.plan_steps.len);
    try std.testing.expectEqualStrings(step_text, engine.current.plan_steps[0]);
}

test "taskKind routes code away from writing" {
    try std.testing.expectEqualStrings("code", taskKind("fix the zig test"));
    try std.testing.expectEqualStrings("writing", taskKind("write the doc"));
    try std.testing.expectEqualStrings("general", taskKind("summarize the status"));
}
