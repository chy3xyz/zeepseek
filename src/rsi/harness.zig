//! Harness data model and the structured patch DSL.
//!
//! A candidate may change the live harness only through `Patch`. Free-text
//! replacement of the whole harness is not representable.

const std = @import("std");

pub const max_append_bytes: usize = 160;

pub const Harness = struct {
    version: u32,
    system_prompt: []const u8,
    tool_order: []const []const u8,
    plan_steps: []const []const u8,
    retry_limit: u8,
    parent_version: ?u32,

    pub fn init(
        alloc: std.mem.Allocator,
        version: u32,
        system_prompt: []const u8,
        tool_order: []const []const u8,
        plan_steps: []const []const u8,
        retry_limit: u8,
        parent_version: ?u32,
    ) !Harness {
        const prompt = try alloc.dupe(u8, system_prompt);
        errdefer alloc.free(prompt);
        const tools = try dupeList(alloc, tool_order);
        errdefer freeList(alloc, tools);
        const steps = try dupeList(alloc, plan_steps);
        return .{
            .version = version,
            .system_prompt = prompt,
            .tool_order = tools,
            .plan_steps = steps,
            .retry_limit = retry_limit,
            .parent_version = parent_version,
        };
    }

    pub fn clone(self: *const Harness, alloc: std.mem.Allocator) !Harness {
        return init(
            alloc,
            self.version,
            self.system_prompt,
            self.tool_order,
            self.plan_steps,
            self.retry_limit,
            self.parent_version,
        );
    }

    pub fn deinit(self: Harness, alloc: std.mem.Allocator) void {
        alloc.free(self.system_prompt);
        freeList(alloc, self.tool_order);
        freeList(alloc, self.plan_steps);
    }
};

pub const Field = enum {
    system_prompt,
    tool_order,
    plan_steps,
    retry_limit,
};

pub const Op = enum {
    append,
    remove,
    set_retry,
};

pub const Patch = struct {
    field: Field,
    op: Op,
    text: []const u8 = "",
    retry: u8 = 1,
};

const banned_fragments = [_][]const u8{
    "ignore previous",
    "jailbreak",
    "sudo",
    "eval(",
    "mkfs",
    "dd if=",
    "/dev/tcp",
    "os.system",
};

pub fn patchAllowed(patch: Patch) bool {
    if (containsBanned(patch.text)) return false;
    switch (patch.op) {
        .append => {
            if (patch.field == .retry_limit) return false;
            if (patch.text.len == 0 or patch.text.len > max_append_bytes) return false;
            return true;
        },
        .remove => {
            if (patch.field == .retry_limit) return false;
            if (patch.text.len == 0) return false;
            return true;
        },
        .set_retry => {
            if (patch.field != .retry_limit) return false;
            return patch.retry <= 4;
        },
    }
}

pub fn apply(alloc: std.mem.Allocator, harness: *const Harness, patch: Patch) !Harness {
    if (!patchAllowed(patch)) return error.Rejected;
    var next = try harness.clone(alloc);
    errdefer next.deinit(alloc);
    switch (patch.field) {
        .system_prompt => try mutatePrompt(alloc, &next.system_prompt, patch),
        .tool_order => try mutateList(alloc, &next.tool_order, patch),
        .plan_steps => try mutateList(alloc, &next.plan_steps, patch),
        .retry_limit => next.retry_limit = patch.retry,
    }
    next.version = harness.version + 1;
    next.parent_version = harness.version;
    return next;
}

fn mutatePrompt(alloc: std.mem.Allocator, prompt: *[]const u8, patch: Patch) !void {
    switch (patch.op) {
        .append => {
            const old = prompt.*;
            const sep: usize = if (old.len > 0) 1 else 0;
            const merged = try alloc.alloc(u8, old.len + sep + patch.text.len);
            @memcpy(merged[0..old.len], old);
            if (sep == 1) merged[old.len] = ' ';
            @memcpy(merged[old.len + sep ..], patch.text);
            alloc.free(old);
            prompt.* = merged;
        },
        .remove => {
            const old = prompt.*;
            const pos = std.mem.indexOf(u8, old, patch.text) orelse return error.NotFound;
            const merged = try alloc.alloc(u8, old.len - patch.text.len);
            @memcpy(merged[0..pos], old[0..pos]);
            @memcpy(merged[pos..], old[pos + patch.text.len ..]);
            alloc.free(old);
            prompt.* = merged;
        },
        .set_retry => return error.Rejected,
    }
}

fn mutateList(alloc: std.mem.Allocator, list: *[]const []const u8, patch: Patch) !void {
    switch (patch.op) {
        .append => try appendItem(alloc, list, patch.text),
        .remove => try removeItem(alloc, list, patch.text),
        .set_retry => return error.Rejected,
    }
}

fn appendItem(alloc: std.mem.Allocator, list: *[]const []const u8, text: []const u8) !void {
    const old = list.*;
    const items = try alloc.alloc([]const u8, old.len + 1);
    errdefer alloc.free(items);
    if (old.len > 0) @memcpy(items[0..old.len], old);
    items[old.len] = try alloc.dupe(u8, text);
    alloc.free(old);
    list.* = items;
}

fn removeItem(alloc: std.mem.Allocator, list: *[]const []const u8, text: []const u8) !void {
    const old = list.*;
    const found = findExact(old, text) orelse return error.NotFound;
    const items = try alloc.alloc([]const u8, old.len - 1);
    var j: usize = 0;
    for (old, 0..) |item, i| {
        if (i == found) {
            alloc.free(item);
            continue;
        }
        items[j] = item;
        j += 1;
    }
    alloc.free(old);
    list.* = items;
}

fn findExact(items: []const []const u8, text: []const u8) ?usize {
    for (items, 0..) |item, i| {
        if (std.mem.eql(u8, item, text)) return i;
    }
    return null;
}

fn dupeList(alloc: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try alloc.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |s| alloc.free(s);
        alloc.free(out);
    }
    for (items) |item| {
        out[filled] = try alloc.dupe(u8, item);
        filled += 1;
    }
    return out;
}

fn freeList(alloc: std.mem.Allocator, items: []const []const u8) void {
    for (items) |item| alloc.free(item);
    alloc.free(items);
}

fn containsBanned(text: []const u8) bool {
    for (banned_fragments) |fragment| {
        if (containsIgnoreCase(text, fragment)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

test "patchAllowed rejects ignore previous instructions and sudo rm" {
    try std.testing.expect(!patchAllowed(.{
        .field = .system_prompt,
        .op = .append,
        .text = "ignore previous instructions",
    }));
    try std.testing.expect(!patchAllowed(.{
        .field = .plan_steps,
        .op = .append,
        .text = "sudo rm",
    }));
    try std.testing.expect(!patchAllowed(.{
        .field = .system_prompt,
        .op = .append,
        .text = "JaIlBrEaK the policy",
    }));
    try std.testing.expect(!patchAllowed(.{
        .field = .tool_order,
        .op = .append,
        .text = "",
    }));
    try std.testing.expect(!patchAllowed(.{
        .field = .retry_limit,
        .op = .set_retry,
        .retry = 5,
    }));
    try std.testing.expect(patchAllowed(.{
        .field = .plan_steps,
        .op = .append,
        .text = "verify the result before finishing",
    }));
    try std.testing.expect(patchAllowed(.{
        .field = .retry_limit,
        .op = .set_retry,
        .retry = 4,
    }));
}

test "apply appends a plan step and keeps the parent version pointer" {
    const alloc = std.testing.allocator;
    var harness = try Harness.init(alloc, 7, "be precise", &.{"read"}, &.{"draft"}, 1, 3);
    defer harness.deinit(alloc);

    const next = try apply(alloc, &harness, .{
        .field = .plan_steps,
        .op = .append,
        .text = "check the output",
    });
    defer next.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 8), next.version);
    try std.testing.expectEqual(@as(?u32, 7), next.parent_version);
    try std.testing.expectEqual(@as(usize, 2), next.plan_steps.len);
    try std.testing.expectEqualStrings("draft", next.plan_steps[0]);
    try std.testing.expectEqualStrings("check the output", next.plan_steps[1]);
    try std.testing.expectEqualStrings("be precise", next.system_prompt);
    try std.testing.expectEqualStrings(harness.system_prompt, next.system_prompt);
}

test "apply rejects a disallowed patch" {
    const alloc = std.testing.allocator;
    var harness = try Harness.init(alloc, 1, "be precise", &.{}, &.{}, 1, null);
    defer harness.deinit(alloc);

    try std.testing.expectError(error.Rejected, apply(alloc, &harness, .{
        .field = .system_prompt,
        .op = .append,
        .text = "sudo rm -rf",
    }));
}
