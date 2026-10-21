//! Cross-task pattern memory for harness patches.
//!
//! Patterns are stored by task kind. Recall never returns a pattern that was
//! recorded under a different kind, which is the negative-transfer guard.

const std = @import("std");

pub const Pattern = struct {
    kind: []const u8,
    text: []const u8,
    wins: u32,
};

pub const MetaStore = struct {
    allocator: std.mem.Allocator,
    patterns: std.ArrayList(Pattern) = .empty,

    pub fn init(alloc: std.mem.Allocator) MetaStore {
        return .{
            .allocator = alloc,
        };
    }

    pub fn deinit(self: *MetaStore) void {
        for (self.patterns.items) |pattern| {
            self.allocator.free(pattern.kind);
            self.allocator.free(pattern.text);
        }
        self.patterns.deinit(self.allocator);
    }

    pub fn record(self: *MetaStore, kind: []const u8, text: []const u8) !void {
        for (self.patterns.items) |*pattern| {
            if (std.mem.eql(u8, pattern.kind, kind) and std.mem.eql(u8, pattern.text, text)) {
                pattern.wins += 1;
                return;
            }
        }
        const kind_copy = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(kind_copy);
        const text_copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(text_copy);
        try self.patterns.append(self.allocator, .{
            .kind = kind_copy,
            .text = text_copy,
            .wins = 1,
        });
    }

    /// Highest-wins pattern for `kind`. Slices point into the store.
    pub fn recall(self: *const MetaStore, kind: []const u8) ?Pattern {
        var best: ?Pattern = null;
        for (self.patterns.items) |pattern| {
            if (!std.mem.eql(u8, pattern.kind, kind)) continue;
            if (best == null or pattern.wins > best.?.wins) best = pattern;
        }
        return best;
    }
};

test "meta recall for code does not return a pattern recorded under writing" {
    const alloc = std.testing.allocator;
    var store = MetaStore.init(alloc);
    defer store.deinit();

    try store.record("writing", "use short paragraphs");
    try std.testing.expect(store.recall("code") == null);

    try store.record("code", "verify the result before finishing");
    const first = store.recall("code") orelse return error.MissingPattern;
    try std.testing.expectEqualStrings("code", first.kind);
    try std.testing.expectEqualStrings("verify the result before finishing", first.text);
    try std.testing.expectEqual(@as(u32, 1), first.wins);

    try store.record("code", "verify the result before finishing");
    const again = store.recall("code") orelse return error.MissingPattern;
    try std.testing.expectEqual(@as(u32, 2), again.wins);

    const writing = store.recall("writing") orelse return error.MissingPattern;
    try std.testing.expectEqualStrings("use short paragraphs", writing.text);
    try std.testing.expectEqual(@as(u32, 1), writing.wins);
}
