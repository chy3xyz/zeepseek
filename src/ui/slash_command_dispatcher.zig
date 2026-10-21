const std = @import("std");
const ProviderManager = @import("../providers/manager.zig").ProviderManager;
const Sandbox = @import("../utils/sandbox.zig").Sandbox;

const session_catalog = @import("../storage/session_catalog.zig");
const journal_mod = @import("../storage/journal.zig");
const models_catalog = @import("../providers/models.zig");
const SkillRegistry = @import("../skills/registry.zig").SkillRegistry;

pub const CommandKind = enum {
    instant,
    prompt,
    output,
    insert, // palette-only shortcut: fill the input box
};

pub const Command = struct {
    id: []const u8,
    label: []const u8,
    desc: []const u8,
    kind: CommandKind = .instant,
};

pub const CommandContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    provider: []const u8,
    model: []const u8,
    subsystems_initialized: bool,
    provider_mgr: *ProviderManager,
    sandbox: ?*Sandbox,
    tokens_used: usize,
    ctx_max: usize,
    cache_hit_rate: f64,
    session_id: []const u8,
};

pub const Prompt = struct {
    title: []const u8,
    placeholder: []const u8,
};

pub const TableData = struct {
    title: []const u8,
    headers: []const []const u8,
    rows: []const []const []const u8,
};

pub const ListData = struct {
    title: []const u8,
    items: []const []const u8,
};

pub const ConfirmPrompt = struct {
    title: []const u8,
    body: []const u8,
    action: []const u8,
};

/// Result payload for `/sessions`. The UI consumes this to populate a
/// picker over the saved session files; the dispatcher is responsible
/// for freeing `items` via `session_catalog.deinitList` after the UI
/// has copied what it needs.
pub const SessionPickerInit = struct {
    title: []const u8,
    items: []session_catalog.SessionMeta,
};

pub const Result = union(enum) {
    none,
    set_input: []const u8,
    notify: []const u8,
    quit,
    clear_chat,
    save_session,
    load_session,
    toggle_thinking,
    toggle_tools,
    toggle_subagents,
    scroll_top,
    scroll_bottom,
    compact_context,
    show_help,
    prompt: Prompt,
    show_table: TableData,
    show_list: ListData,
    set_model: []const u8,
    set_provider: []const u8,
    set_apikey: []const u8,
    set_theme: []const u8,
    pick_model,
    pick_provider,
    confirm: ConfirmPrompt,
    run_doctor,
    show_sessions_picker: SessionPickerInit,
    journal_write: struct { kind: journal_mod.Kind, text: []const u8 },
    journal_list: journal_mod.Kind,
    run_rsi,
    spawn_subagent: []const u8,
};

const commands_table = [_]Command{
    .{ .id = "help", .label = "/help", .desc = "Show help information" },
    .{ .id = "clear", .label = "/clear", .desc = "Clear conversation history" },
    .{ .id = "exit", .label = "/exit", .desc = "Quit the application" },
    .{ .id = "model", .label = "/model", .desc = "Switch model", .kind = .instant },
    .{ .id = "provider", .label = "/provider", .desc = "Switch API provider and set key", .kind = .instant },
    .{ .id = "models", .label = "/models", .desc = "List available models", .kind = .output },
    .{ .id = "save", .label = "/save", .desc = "Save current session" },
    .{ .id = "load", .label = "/load", .desc = "Load a session from file" },
    .{ .id = "sessions", .label = "/sessions", .desc = "Browse and reload saved sessions", .kind = .output },
    .{ .id = "workspace", .label = "/workspace", .desc = "Show workspace path", .kind = .output },
    .{ .id = "context", .label = "/context", .desc = "Show context usage statistics", .kind = .output },
    .{ .id = "status", .label = "/status", .desc = "Show system status", .kind = .output },
    .{ .id = "compact", .label = "/compact", .desc = "Compact conversation context" },
    .{ .id = "note", .label = "/note", .desc = "Save or list notes", .kind = .instant },
    .{ .id = "memory", .label = "/memory", .desc = "Save or list agent memory", .kind = .instant },
    .{ .id = "subagents", .label = "/subagents", .desc = "Show sub-agent panel" },
    .{ .id = "theme", .label = "/theme", .desc = "Switch color theme", .kind = .prompt },
    .{ .id = "think", .label = "/think", .desc = "Toggle reasoning visibility" },
    .{ .id = "tools", .label = "/tools", .desc = "Toggle tool call visibility" },
    .{ .id = "top", .label = "/top", .desc = "Scroll to top" },
    .{ .id = "bottom", .label = "/bottom", .desc = "Scroll to bottom" },
    .{ .id = "new", .label = "/new", .desc = "Start a new session" },
    .{ .id = "apikey", .label = "/apikey", .desc = "Set API key", .kind = .prompt },
    .{ .id = "key", .label = "/key", .desc = "Set API key (alias)", .kind = .prompt },
    .{ .id = "skills", .label = "/skills", .desc = "List available skills", .kind = .output },
    .{ .id = "sandbox", .label = "/sandbox", .desc = "Show sandbox status", .kind = .output },
    .{ .id = "providers", .label = "/providers", .desc = "List configured providers", .kind = .output },
    .{ .id = "doctor", .label = "/doctor", .desc = "Run health checks (build, config, network, storage, sandbox)", .kind = .output },
    .{ .id = "rsi", .label = "/rsi", .desc = "Run one Harness² self-improvement step", .kind = .instant },
};

pub const Dispatcher = struct {
    pub fn commands() []const Command {
        return &commands_table;
    }

    pub fn execute(ctx: CommandContext, id: []const u8, args: []const u8)
        error{ UnknownCommand, InvalidArgs, OutOfMemory }!Result
    {
        if (std.mem.eql(u8, id, "help")) return .show_help;
        if (std.mem.eql(u8, id, "exit")) return .quit;
        if (std.mem.eql(u8, id, "clear") or std.mem.eql(u8, id, "new")) {
            return .{ .confirm = .{
                .title = if (std.mem.eql(u8, id, "new")) "Start new session?" else "Clear chat?",
                .body = "This will remove the current conversation. This cannot be undone.",
                .action = id,
            } };
        }
        if (std.mem.eql(u8, id, "compact")) {
            return .{ .confirm = .{
                .title = "Compact context?",
                .body = "This will summarize older messages to reduce token usage.",
                .action = "compact",
            } };
        }
        if (std.mem.eql(u8, id, "save")) return .save_session;
        if (std.mem.eql(u8, id, "load")) return .load_session;
        if (std.mem.eql(u8, id, "think")) return .toggle_thinking;
        if (std.mem.eql(u8, id, "tools")) return .toggle_tools;
        if (std.mem.eql(u8, id, "top")) return .scroll_top;
        if (std.mem.eql(u8, id, "bottom")) return .scroll_bottom;
        if (std.mem.eql(u8, id, "subagents")) {
            if (args.len == 0) return .toggle_subagents;
            return .{ .spawn_subagent = try ctx.allocator.dupe(u8, args) };
        }
        if (std.mem.eql(u8, id, "rsi")) return .run_rsi;

        if (std.mem.eql(u8, id, "model")) {
            if (args.len == 0) {
                return .pick_model;
            }
            return .{ .set_model = try ctx.allocator.dupe(u8, args) };
        }

        if (std.mem.eql(u8, id, "theme")) {
            if (args.len == 0) {
                return .{ .prompt = .{
                    .title = try ctx.allocator.dupe(u8, "Switch theme"),
                    .placeholder = try ctx.allocator.dupe(u8, "e.g. tokyo_night"),
                } };
            }
            return .{ .set_theme = try ctx.allocator.dupe(u8, args) };
        }

        if (std.mem.eql(u8, id, "apikey") or std.mem.eql(u8, id, "key")) {
            if (args.len == 0) {
                const title = try std.fmt.allocPrint(ctx.allocator, "Set API key for {s}", .{ctx.provider});
                return .{ .prompt = .{ .title = title, .placeholder = try ctx.allocator.dupe(u8, "sk-...") } };
            }
            return .{ .set_apikey = try ctx.allocator.dupe(u8, args) };
        }

        if (std.mem.eql(u8, id, "provider")) {
            if (args.len == 0) {
                return .pick_provider;
            }
            return .{ .set_provider = try ctx.allocator.dupe(u8, args) };
        }

        if (std.mem.eql(u8, id, "status") or std.mem.eql(u8, id, "context")) return try handleStatus(ctx);
        if (std.mem.eql(u8, id, "workspace")) return try handleWorkspace(ctx);
        if (std.mem.eql(u8, id, "sessions")) return try handleSessions(ctx);
        if (std.mem.eql(u8, id, "models")) return handleModels(ctx);
        if (std.mem.eql(u8, id, "providers")) return try handleProviders(ctx);
        if (std.mem.eql(u8, id, "skills")) return handleSkills(ctx);
        if (std.mem.eql(u8, id, "sandbox")) return try handleSandbox(ctx);
        if (std.mem.eql(u8, id, "doctor")) return .run_doctor;

        if (std.mem.eql(u8, id, "note") or std.mem.eql(u8, id, "memory")) {
            const kind: journal_mod.Kind = if (std.mem.eql(u8, id, "note")) .note else .memory;
            if (args.len == 0) return .{ .journal_list = kind };
            return .{ .journal_write = .{ .kind = kind, .text = try ctx.allocator.dupe(u8, args) } };
        }

        return error.UnknownCommand;
    }
};

pub fn dupeRow(allocator: std.mem.Allocator, cells: []const []const u8) ![]const []const u8 {
    var row: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (row.items) |c| allocator.free(c);
        row.deinit(allocator);
    }
    for (cells) |c| {
        try row.append(allocator, try allocator.dupe(u8, c));
    }
    return row.toOwnedSlice(allocator);
}

pub fn freeRow(allocator: std.mem.Allocator, row: []const []const u8) void {
    for (row) |c| allocator.free(c);
    allocator.free(row);
}

fn handleStatus(ctx: CommandContext) !Result {
    const pct: f64 = if (ctx.ctx_max > 0)
        @as(f64, @floatFromInt(ctx.tokens_used)) / @as(f64, @floatFromInt(ctx.ctx_max)) * 100.0
    else
        0.0;

    var rows: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (rows.items) |row| freeRow(ctx.allocator, row);
        rows.deinit(ctx.allocator);
    }

    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "Model", ctx.model }));
    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "Provider", ctx.provider }));

    const tokens_str = try std.fmt.allocPrint(ctx.allocator, "{d}/{d}K", .{ ctx.tokens_used / 1000, ctx.ctx_max / 1000 });
    defer ctx.allocator.free(tokens_str);
    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "Tokens", tokens_str }));

    const usage_str = try std.fmt.allocPrint(ctx.allocator, "{d:.0}%", .{pct});
    defer ctx.allocator.free(usage_str);
    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "Usage", usage_str }));

    const cache_str = try std.fmt.allocPrint(ctx.allocator, "{d:.0}%", .{ctx.cache_hit_rate * 100.0});
    defer ctx.allocator.free(cache_str);
    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "Cache hit", cache_str }));

    return .{ .show_table = .{
        .title = "Status",
        .headers = &.{ "Key", "Value" },
        .rows = try rows.toOwnedSlice(ctx.allocator),
    } };
}

fn handleWorkspace(ctx: CommandContext) !Result {
    const cwd_ptr = std.c.getenv("PWD") orelse ".";
    const cwd = std.mem.sliceTo(cwd_ptr, 0);

    var items: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (items.items) |it| ctx.allocator.free(it);
        items.deinit(ctx.allocator);
    }
    try items.append(ctx.allocator, try ctx.allocator.dupe(u8, cwd));

    return .{ .show_list = .{
        .title = "Workspace",
        .items = try items.toOwnedSlice(ctx.allocator),
    } };
}

fn handleModels(ctx: CommandContext) !Result {
    var rows: std.ArrayList([]const []const u8) = .empty;
    errdefer {
        for (rows.items) |row| freeRow(ctx.allocator, row);
        rows.deinit(ctx.allocator);
    }

    var matched: [models_catalog.model_catalog.len]models_catalog.Model = undefined;
    const models = models_catalog.listModelsByProvider(ctx.provider, &matched);
    const shown = if (models.len > 0) models else &models_catalog.model_catalog;
    for (shown) |m| {
        const row = try dupeRow(ctx.allocator, &.{ m.id, m.name });
        try rows.append(ctx.allocator, row);
    }

    return .{ .show_table = .{
        .title = "Available models",
        .headers = &.{ "Model", "Description" },
        .rows = try rows.toOwnedSlice(ctx.allocator),
    } };
}

fn handleSkills(ctx: CommandContext) !Result {
    var registry = try SkillRegistry.init(ctx.allocator);
    defer registry.deinit();
    const names = try registry.listNames(ctx.allocator);
    return .{ .show_list = .{
        .title = "Registered skills",
        .items = names,
    } };
}

fn handleSandbox(ctx: CommandContext) !Result {
    const status: []const u8 = if (ctx.sandbox != null) "active (Seatbelt)" else "not initialized";

    var rows: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (rows.items) |row| freeRow(ctx.allocator, row);
        rows.deinit(ctx.allocator);
    }

    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "Sandbox", status }));
    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "Shell", "prompt" }));
    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "File read", "auto_allow" }));
    try rows.append(ctx.allocator, try dupeRow(ctx.allocator, &.{ "File write", "prompt" }));

    return .{ .show_table = .{
        .title = "Sandbox",
        .headers = &.{ "Policy", "Mode" },
        .rows = try rows.toOwnedSlice(ctx.allocator),
    } };
}

fn handleProviders(ctx: CommandContext) !Result {
    var items: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (items.items) |it| ctx.allocator.free(it);
        items.deinit(ctx.allocator);
    }

    if (ctx.subsystems_initialized) {
        const active = ctx.provider_mgr.active;
        const list = try ctx.provider_mgr.listProviders();
        for (list) |pid| {
            const marker: []const u8 = if (std.mem.eql(u8, pid, active)) "◄ " else "  ";
            const line = try std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ marker, pid });
            try items.append(ctx.allocator, line);
        }
    } else {
        try items.append(ctx.allocator, try ctx.allocator.dupe(u8, "deepseek (default)"));
    }

    return .{ .show_list = .{
        .title = "Providers",
        .items = try items.toOwnedSlice(ctx.allocator),
    } };
}

fn handleSessions(ctx: CommandContext) !Result {
    const metas = session_catalog.list(ctx.allocator) catch |err| {
        const msg = try std.fmt.allocPrint(
            ctx.allocator,
            "Failed to list sessions: {s}",
            .{@errorName(err)},
        );
        return .{ .notify = msg };
    };
    errdefer session_catalog.deinitList(ctx.allocator, metas);

    return .{ .show_sessions_picker = .{
        .title = "Saved sessions",
        .items = metas,
    } };
}

test "instant commands return direct results" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();

    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = null,
        .tokens_used = 0,
        .ctx_max = 0,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    try std.testing.expectEqual(Result.show_help, try Dispatcher.execute(ctx, "help", ""));
    try std.testing.expectEqual(Result.quit, try Dispatcher.execute(ctx, "exit", ""));
    const clear_res = try Dispatcher.execute(ctx, "clear", "");
    try std.testing.expect(clear_res == .confirm);
    try std.testing.expectEqualStrings("clear", clear_res.confirm.action);
}

test "model with args returns set_model" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();

    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = null,
        .tokens_used = 0,
        .ctx_max = 0,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    const result = try Dispatcher.execute(ctx, "model", "deepseek-v4");
    try std.testing.expectEqualStrings("deepseek-v4", result.set_model);
    alloc.free(result.set_model);
}

test "model without args returns pick_model" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();

    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = null,
        .tokens_used = 0,
        .ctx_max = 0,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    const result = try Dispatcher.execute(ctx, "model", "");
    try std.testing.expectEqual(Result.pick_model, result);
}

test "provider without args returns pick_provider" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();

    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = null,
        .tokens_used = 0,
        .ctx_max = 0,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    const result = try Dispatcher.execute(ctx, "provider", "");
    try std.testing.expectEqual(Result.pick_provider, result);
}

test "provider with args returns set_provider" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();

    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = null,
        .tokens_used = 0,
        .ctx_max = 0,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    const result = try Dispatcher.execute(ctx, "provider", "openai");
    try std.testing.expectEqualStrings("openai", result.set_provider);
    alloc.free(result.set_provider);
}

test "unknown command returns error" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();

    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = null,
        .tokens_used = 0,
        .ctx_max = 0,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    try std.testing.expectError(error.UnknownCommand, Dispatcher.execute(ctx, "nope", ""));
}

test "model/provider without args open pickers" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();
    var sandbox: Sandbox = undefined;
    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = &sandbox,
        .tokens_used = 0,
        .ctx_max = 64000,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    const model_res = try Dispatcher.execute(ctx, "model", "");
    try std.testing.expectEqual(.pick_model, model_res);

    const provider_res = try Dispatcher.execute(ctx, "provider", "");
    try std.testing.expectEqual(.pick_provider, provider_res);
}

test "clear/new/compact return confirmation" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();
    var sandbox: Sandbox = undefined;
    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = &sandbox,
        .tokens_used = 0,
        .ctx_max = 64000,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    const clear_res = try Dispatcher.execute(ctx, "clear", "");
    try std.testing.expect(clear_res == .confirm);
    try std.testing.expectEqualStrings("clear", clear_res.confirm.action);

    const new_res = try Dispatcher.execute(ctx, "new", "");
    try std.testing.expect(new_res == .confirm);
    try std.testing.expectEqualStrings("new", new_res.confirm.action);

    const compact_res = try Dispatcher.execute(ctx, "compact", "");
    try std.testing.expect(compact_res == .confirm);
}

test "/sessions returns show_sessions_picker with empty list via stub" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();
    var sandbox: Sandbox = undefined;
    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined,
        .provider = "deepseek",
        .model = "deepseek-chat",
        .subsystems_initialized = false,
        .provider_mgr = &pm,
        .sandbox = &sandbox,
        .tokens_used = 0,
        .ctx_max = 64000,
        .cache_hit_rate = 0,
        .session_id = "test",
    };

    const res = try Dispatcher.execute(ctx, "sessions", "");
    try std.testing.expect(res == .show_sessions_picker);
    try std.testing.expectEqualStrings("Saved sessions", res.show_sessions_picker.title);
    // Stub returns an empty list, but it must still be a valid slice
    // that the deinit contract can accept.
    try std.testing.expectEqual(@as(usize, 0), res.show_sessions_picker.items.len);
    session_catalog.deinitList(alloc, @constCast(res.show_sessions_picker.items));
}
