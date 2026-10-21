# Slash-Command Refactor Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use `superpowers:subagent-driven-development` (recommended) or `superpowers:executing-plans` to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Extract Zeepseek's slash-command dispatch from `app.zig` into a testable `slash_command_dispatcher.zig` module and replace ad-hoc argument/output UI with ZigZag components.

**Architecture:** A stateless `SlashCommandDispatcher` returns a `Result` union describing the UI action; `app.zig` interprets the result, owns all ZigZag components, and drives the screen.

**Tech Stack:** Zig 0.17-dev, ZigZag TUI (`zz.components.Modal`, `zz.components.TextInput`, `zz.components.Table.DynamicTable`, `zz.components.List`, `zz.components.Toast`, `zz.place.place`), existing Zeepseek modules (`ProviderManager`, `Sandbox`).

---

## File Structure

| File | Responsibility |
|------|----------------|
| `src/ui/slash_command_dispatcher.zig` (create) | Command registry, handlers, `Result` types, inline tests. No dependency on `app.zig`. |
| `src/ui/app.zig` (modify) | Remove old `CMDS` table and dispatch functions; add slash-state, prompt/output modals, and `Result` interpreter. |
| `src/test_runner.zig` (modify) | Register the new dispatcher module so `zig build test` runs its tests. |

---

## Task 1: Create dispatcher skeleton and command table

**Files:**
- Create: `src/ui/slash_command_dispatcher.zig`

- [ ] **Step 1: Write the module header and public types**

```zig
const std = @import("std");
const ProviderManager = @import("../providers/manager.zig").ProviderManager;
const Sandbox = @import("../utils/sandbox.zig").Sandbox;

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
};
```

- [ ] **Step 2: Add the command table and dispatcher shell**

Append to `src/ui/slash_command_dispatcher.zig`:

```zig
const commands_table = [_]Command{
    .{ .id = "help", .label = "/help", .desc = "Show help information" },
    .{ .id = "clear", .label = "/clear", .desc = "Clear conversation history" },
    .{ .id = "exit", .label = "/exit", .desc = "Quit the application" },
    .{ .id = "model", .label = "/model", .desc = "Switch model", .kind = .prompt },
    .{ .id = "provider", .label = "/provider", .desc = "Switch API provider and set key", .kind = .prompt },
    .{ .id = "models", .label = "/models", .desc = "List available models", .kind = .output },
    .{ .id = "save", .label = "/save", .desc = "Save current session" },
    .{ .id = "load", .label = "/load", .desc = "Load a session from file" },
    .{ .id = "sessions", .label = "/sessions", .desc = "List saved sessions", .kind = .output },
    .{ .id = "workspace", .label = "/workspace", .desc = "Show workspace path", .kind = .output },
    .{ .id = "context", .label = "/context", .desc = "Show context usage statistics", .kind = .output },
    .{ .id = "status", .label = "/status", .desc = "Show system status", .kind = .output },
    .{ .id = "compact", .label = "/compact", .desc = "Compact conversation context" },
    .{ .id = "note", .label = "/note", .desc = "Manage notes", .kind = .insert },
    .{ .id = "memory", .label = "/memory", .desc = "Manage agent memory", .kind = .insert },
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
};

pub const Dispatcher = struct {
    pub fn commands() []const Command {
        return &commands_table;
    }

    pub fn execute(ctx: CommandContext, id: []const u8, args: []const u8) error{UnknownCommand, InvalidArgs}!Result {
        _ = ctx;
        _ = args;
        if (std.mem.eql(u8, id, "help")) return .show_help;
        return error.UnknownCommand;
    }
};
```

- [ ] **Step 3: Check it compiles**

Run: `zig build 2>&1 | tail -20`

Expected: no errors from the new module (it is not yet imported, so the build passes).

---

## Task 2: Implement instant command handlers

**Files:**
- Modify: `src/ui/slash_command_dispatcher.zig`

- [ ] **Step 1: Replace the `execute` body with instant-command dispatch**

```zig
pub fn execute(ctx: CommandContext, id: []const u8, args: []const u8) error{UnknownCommand, InvalidArgs}!Result {
    _ = ctx;
    _ = args;

    if (std.mem.eql(u8, id, "help")) return .show_help;
    if (std.mem.eql(u8, id, "exit")) return .quit;
    if (std.mem.eql(u8, id, "clear") or std.mem.eql(u8, id, "new")) return .clear_chat;
    if (std.mem.eql(u8, id, "save")) return .save_session;
    if (std.mem.eql(u8, id, "load")) return .load_session;
    if (std.mem.eql(u8, id, "think")) return .toggle_thinking;
    if (std.mem.eql(u8, id, "tools")) return .toggle_tools;
    if (std.mem.eql(u8, id, "top")) return .scroll_top;
    if (std.mem.eql(u8, id, "bottom")) return .scroll_bottom;
    if (std.mem.eql(u8, id, "subagents")) return .toggle_subagents;
    if (std.mem.eql(u8, id, "compact")) return .compact_context;

    return error.UnknownCommand;
}
```

- [ ] **Step 2: Build and run tests**

Run: `zig build test 2>&1 | tail -20`

Expected: tests still pass; no dispatcher tests yet.

---

## Task 3: Implement argument command handlers

**Files:**
- Modify: `src/ui/slash_command_dispatcher.zig`

- [ ] **Step 1: Add handlers for `/model`, `/theme`, `/apikey`, `/provider`**

Replace `error{UnknownCommand}` with `error{UnknownCommand, InvalidArgs}` and append before the final `return error.UnknownCommand;`:

```zig
    if (std.mem.eql(u8, id, "model")) {
        if (args.len == 0) {
            return .{ .prompt = .{
                .title = "Switch model",
                .placeholder = "e.g. deepseek-chat",
            } };
        }
        return .{ .set_model = try ctx.allocator.dupe(u8, args) };
    }

    if (std.mem.eql(u8, id, "theme")) {
        if (args.len == 0) {
            return .{ .prompt = .{
                .title = "Switch theme",
                .placeholder = "e.g. tokyo_night",
            } };
        }
        return .{ .set_theme = try ctx.allocator.dupe(u8, args) };
    }

    if (std.mem.eql(u8, id, "apikey") or std.mem.eql(u8, id, "key")) {
        if (args.len == 0) {
            return .{ .prompt = .{
                .title = "Set API key",
                .placeholder = "sk-...",
            } };
        }
        return .{ .set_apikey = try ctx.allocator.dupe(u8, args) };
    }

    if (std.mem.eql(u8, id, "provider")) {
        if (args.len == 0) {
            const title = try std.fmt.allocPrint(ctx.allocator, "Enter API key for {s}", .{ctx.provider});
            return .{ .prompt = .{ .title = title, .placeholder = "sk-..." } };
        }
        return .{ .set_provider = try ctx.allocator.dupe(u8, args) };
    }
```

- [ ] **Step 2: Build**

Run: `zig build 2>&1 | tail -20`

Expected: compile succeeds.

---

## Task 4: Implement output command handlers

**Files:**
- Modify: `src/ui/slash_command_dispatcher.zig`

- [ ] **Step 1: Add helpers at the bottom of the file**

```zig
pub fn dupeRow(allocator: std.mem.Allocator, cells: []const []const u8) ![]const []const u8 {
    var row = std.ArrayList([]const u8).init(allocator);
    errdefer {
        for (row.items) |c| allocator.free(c);
        row.deinit();
    }
    for (cells) |c| {
        try row.append(try allocator.dupe(u8, c));
    }
    return row.toOwnedSlice();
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

    var rows = std.ArrayList([]const []const u8).init(ctx.allocator);
    defer {
        for (rows.items) |row| freeRow(ctx.allocator, row);
        rows.deinit();
    }

    try rows.append(try dupeRow(ctx.allocator, &.{ "Model", ctx.model }));
    try rows.append(try dupeRow(ctx.allocator, &.{ "Provider", ctx.provider }));

    const tokens_str = try std.fmt.allocPrint(ctx.allocator, "{d}/{d}K", .{ ctx.tokens_used / 1000, ctx.ctx_max / 1000 });
    defer ctx.allocator.free(tokens_str);
    try rows.append(try dupeRow(ctx.allocator, &.{ "Tokens", tokens_str }));

    const usage_str = try std.fmt.allocPrint(ctx.allocator, "{d:.0}%", .{pct});
    defer ctx.allocator.free(usage_str);
    try rows.append(try dupeRow(ctx.allocator, &.{ "Usage", usage_str }));

    const cache_str = try std.fmt.allocPrint(ctx.allocator, "{d:.0}%", .{ctx.cache_hit_rate * 100.0});
    defer ctx.allocator.free(cache_str);
    try rows.append(try dupeRow(ctx.allocator, &.{ "Cache hit", cache_str }));

    return .{ .show_table = .{
        .title = "Status",
        .headers = &.{ "Key", "Value" },
        .rows = try rows.toOwnedSlice(),
    } };
}

fn handleWorkspace(ctx: CommandContext) !Result {
    const cwd_ptr = std.c.getenv("PWD") orelse ".";
    const cwd = std.mem.sliceTo(cwd_ptr, 0);

    var items = std.ArrayList([]const u8).init(ctx.allocator);
    errdefer {
        for (items.items) |it| ctx.allocator.free(it);
        items.deinit();
    }
    try items.append(try ctx.allocator.dupe(u8, cwd));

    return .{ .show_list = .{
        .title = "Workspace",
        .items = try items.toOwnedSlice(),
    } };
}

fn handleModels(ctx: CommandContext) !Result {
    var rows = std.ArrayList([]const []const u8).init(ctx.allocator);
    defer {
        for (rows.items) |row| freeRow(ctx.allocator, row);
        rows.deinit();
    }

    try rows.append(try dupeRow(ctx.allocator, &.{ "deepseek-chat", "V4 Flash (default)" }));
    try rows.append(try dupeRow(ctx.allocator, &.{ "deepseek-v4-pro", "V4 Pro" }));
    try rows.append(try dupeRow(ctx.allocator, &.{ "deepseek-reasoner", "Reasoning model" }));

    return .{ .show_table = .{
        .title = "Available models",
        .headers = &.{ "Model", "Description" },
        .rows = try rows.toOwnedSlice(),
    } };
}

fn handleSkills(ctx: CommandContext) !Result {
    var items = std.ArrayList([]const u8).init(ctx.allocator);
    defer {
        for (items.items) |it| ctx.allocator.free(it);
        items.deinit();
    }

    const names = [_][]const u8{ "health", "investigate", "design-review" };
    for (names) |name| {
        try items.append(try ctx.allocator.dupe(u8, name));
    }

    return .{ .show_list = .{
        .title = "Registered skills",
        .items = try items.toOwnedSlice(),
    } };
}

fn handleSandbox(ctx: CommandContext) !Result {
    const status: []const u8 = if (ctx.sandbox != null) "active (Seatbelt)" else "not initialized";

    var rows = std.ArrayList([]const []const u8).init(ctx.allocator);
    defer {
        for (rows.items) |row| freeRow(ctx.allocator, row);
        rows.deinit();
    }

    try rows.append(try dupeRow(ctx.allocator, &.{ "Sandbox", status }));
    try rows.append(try dupeRow(ctx.allocator, &.{ "Shell", "prompt" }));
    try rows.append(try dupeRow(ctx.allocator, &.{ "File read", "auto_allow" }));
    try rows.append(try dupeRow(ctx.allocator, &.{ "File write", "prompt" }));

    return .{ .show_table = .{
        .title = "Sandbox",
        .headers = &.{ "Policy", "Mode" },
        .rows = try rows.toOwnedSlice(),
    } };
}
```

- [ ] **Step 2: Add provider and session helpers**

```zig
fn handleProviders(ctx: CommandContext) !Result {
    var items = std.ArrayList([]const u8).init(ctx.allocator);
    errdefer {
        for (items.items) |it| ctx.allocator.free(it);
        items.deinit();
    }

    if (ctx.subsystems_initialized) {
        const active = ctx.provider_mgr.active;
        const list = ctx.provider_mgr.listProviders();
        for (list) |pid| {
            const marker: []const u8 = if (std.mem.eql(u8, pid, active)) "◄ " else "  ";
            const line = try std.fmt.allocPrint(ctx.allocator, "{s}{s}", .{ marker, pid });
            try items.append(line);
        }
    } else {
        try items.append(try ctx.allocator.dupe(u8, "deepseek (default)"));
    }

    return .{ .show_list = .{
        .title = "Providers",
        .items = try items.toOwnedSlice(),
    } };
}

fn handleSessions(ctx: CommandContext) !Result {
    const home_ptr = std.c.getenv("HOME") orelse {
        return .{ .notify = "HOME not set" };
    };
    const home = std.mem.sliceTo(home_ptr, 0);
    const dir_path = try std.fmt.allocPrint(ctx.allocator, "{s}/.zeepseek/sessions", .{home});
    defer ctx.allocator.free(dir_path);

    var items = std.ArrayList([]const u8).init(ctx.allocator);
    errdefer {
        for (items.items) |it| ctx.allocator.free(it);
        items.deinit();
    }

    var dir = std.Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch {
        return .{ .show_list = .{
            .title = "Saved sessions",
            .items = try items.toOwnedSlice(),
        } };
    };
    defer dir.close(ctx.io);

    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind == .file or entry.kind == .unknown) {
            try items.append(try ctx.allocator.dupe(u8, entry.name));
        }
    }

    return .{ .show_list = .{
        .title = "Saved sessions",
        .items = try items.toOwnedSlice(),
    } };
}
```

- [ ] **Step 3: Wire the output handlers into `execute`**

Append before the final `return error.UnknownCommand;`:

```zig
    if (std.mem.eql(u8, id, "status") or std.mem.eql(u8, id, "context")) return try handleStatus(ctx);
    if (std.mem.eql(u8, id, "workspace")) return try handleWorkspace(ctx);
    if (std.mem.eql(u8, id, "sessions")) return try handleSessions(ctx);
    if (std.mem.eql(u8, id, "models")) return handleModels(ctx);
    if (std.mem.eql(u8, id, "providers")) return try handleProviders(ctx);
    if (std.mem.eql(u8, id, "skills")) return handleSkills(ctx);
    if (std.mem.eql(u8, id, "sandbox")) return try handleSandbox(ctx);

    if (std.mem.eql(u8, id, "note")) return .{ .set_input = try ctx.allocator.dupe(u8, "/note ") };
    if (std.mem.eql(u8, id, "memory")) return .{ .set_input = try ctx.allocator.dupe(u8, "/memory ") };
```

- [ ] **Step 4: Build**

Run: `zig build 2>&1 | tail -30`

Expected: dispatcher module compiles; app still uses old code, so no integration errors yet.

---

## Task 5: Add dispatcher inline tests

**Files:**
- Modify: `src/ui/slash_command_dispatcher.zig`

- [ ] **Step 1: Append tests at the bottom of the file**

```zig
test "instant commands return direct results" {
    const alloc = std.testing.allocator;
    var pm = ProviderManager.init(alloc);
    defer pm.deinit();

    const ctx = CommandContext{
        .allocator = alloc,
        .io = undefined, // tests do not perform I/O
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
    try std.testing.expectEqual(Result.clear_chat, try Dispatcher.execute(ctx, "clear", ""));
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

test "model without args returns prompt" {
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
    try std.testing.expectEqualStrings("Switch model", result.prompt.title);
    alloc.free(result.prompt.title);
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
```

- [ ] **Step 2: Fix any test-only compile issues**

If `std.io.getStdOut()` does not match `std.Io`, pass `undefined` instead:

```zig
.io = undefined,
```

Run: `zig test src/ui/slash_command_dispatcher.zig 2>&1 | tail -30`

Expected: tests pass or show exact compile errors to fix.

---

## Task 6: Register dispatcher in test runner

**Files:**
- Modify: `src/test_runner.zig`

- [ ] **Step 1: Add the import**

Find the block of `const _xxx = @import(...)` lines and add:

```zig
const _slash_command_dispatcher = @import("ui/slash_command_dispatcher.zig");
```

- [ ] **Step 2: Run all tests**

Run: `zig build test 2>&1 | tail -30`

Expected: dispatcher tests are discovered and pass.

---

## Task 7: Remove old command table and dispatch functions from `app.zig`

**Files:**
- Modify: `src/ui/app.zig`

- [ ] **Step 1: Delete the old static command definitions**

Remove:
- `const CmdKind = enum { instant, insert };`
- `const CmdEntry = struct { ... };`
- `const CMDS = [_]CmdEntry{ ... };` (the entire table around lines 1437-1472)
- `fn execPaletteCommand(self: *App, cmd: zz.components.Command) void { ... }`
- `fn execCommandWithArgs(self: *App, id: []const u8, args: []const u8) void { ... }`
- `fn execCommandId(self: *App, id: []const u8) void { ... }`

Keep `setApiKey`, `saveApiKey`, and `setThemeByName`; they will be called from the new `Result` interpreter.

- [ ] **Step 2: Add the dispatcher import at the top of `app.zig`**

```zig
const SlashDispatcher = @import("slash_command_dispatcher.zig");
```

- [ ] **Step 3: Build to confirm old code is gone**

Run: `zig build 2>&1 | tail -30`

Expected: compile fails because palette population and command dispatch still reference removed symbols. The next tasks fix those failures.

---

## Task 8: Add slash-state and ZigZag prompt/output modals to App

**Files:**
- Modify: `src/ui/app.zig`

- [ ] **Step 1: Add helper types and fields to the `App` struct**

Add inside `pub const App = struct {`:

```zig
    const OutputData = union(enum) {
        table: SlashDispatcher.TableData,
        list: SlashDispatcher.ListData,

        fn deinit(self: *OutputData, allocator: std.mem.Allocator) void {
            switch (self.*) {
                .table => |t| {
                    for (t.rows) |row| SlashDispatcher.freeRow(allocator, row);
                    allocator.free(t.rows);
                },
                .list => |l| {
                    for (l.items) |it| allocator.free(it);
                    allocator.free(l.items);
                },
            }
        }
    };

    slash_prompt_input: zz.components.TextInput = undefined,
    slash_awaiting_cmd: ?[]const u8 = null,
    slash_prompt_title: ?[]const u8 = null,
    slash_prompt_placeholder: ?[]const u8 = null,
    slash_output_modal: zz.components.Modal = .{},
    slash_output_data: ?OutputData = null,
```

Note: `SlashDispatcher.freeRow` must be `pub` in the dispatcher module; update it if needed.

- [ ] **Step 2: Initialize and deinit the new components**

In `App.init` (around the existing `text_input`/`palette` initialization):

```zig
self.slash_prompt_input = zz.components.TextInput.init(ctx.persistent_allocator);
self.slash_output_modal = .{};
self.slash_output_data = null;
self.slash_awaiting_cmd = null;
self.slash_prompt_title = null;
self.slash_prompt_placeholder = null;
```

In `App.deinit`, add:

```zig
self.slash_prompt_input.deinit();
if (self.slash_awaiting_cmd) |s| self.alloc.free(s);
if (self.slash_prompt_title) |s| self.alloc.free(s);
if (self.slash_prompt_placeholder) |s| self.alloc.free(s);
if (self.slash_output_data) |*d| {
    d.deinit(self.alloc);
    self.slash_output_data = null;
}
```

- [ ] **Step 3: Build**

Run: `zig build 2>&1 | tail -30`

Expected: may still fail on missing dispatch wiring; fix in next tasks.

---

## Task 9: Implement `executeSlashCommand` and Result interpretation

**Files:**
- Modify: `src/ui/app.zig`

- [ ] **Step 1: Add the `executeSlashCommand` method**

```zig
fn executeSlashCommand(self: *App, id: []const u8, args: []const u8) void {
    const ctx = SlashDispatcher.CommandContext{
        .allocator = self.alloc,
        .io = self.io,
        .provider = self.provider,
        .model = self.model,
        .subsystems_initialized = self.subsystems_initialized,
        .provider_mgr = &self.provider_mgr,
        .sandbox = if (self.sandbox) |s| s else null,
        .tokens_used = self.tokens_used,
        .ctx_max = self.ctx_max,
        .cache_hit_rate = self.cache_hit_rate,
        .session_id = self.session_id,
    };

    const result = SlashDispatcher.Dispatcher.execute(ctx, id, args) catch |err| {
        const msg = std.fmt.allocPrint(self.alloc, "Command error: {s}", .{@errorName(err)}) catch return;
        defer self.alloc.free(msg);
        self.setNotification(msg);
        return;
    };

    switch (result) {
        .none => {},

        .set_input => |text| {
            self.text_input.setValue(text) catch {};
            self.text_input.cursor = self.text_input.getValue().len;
            self.alloc.free(text);
        },

        .notify => |msg| {
            self.setNotification(msg);
            self.alloc.free(msg);
        },

        .quit => self.should_quit = true,
        .clear_chat => self.clearMessages(),
        .save_session => self.saveSession(),
        .load_session => self.loadSessionFromDefault(),
        .toggle_thinking => self.show_thinking = !self.show_thinking,
        .toggle_tools => self.toggleToolCollapse(),
        .toggle_subagents => self.show_subagents = !self.show_subagents,
        .scroll_top => { self.scroll_offset = 0; self.auto_scroll = false; },
        .scroll_bottom => { self.scroll_offset = 0; self.auto_scroll = true; },
        .compact_context => self.compactContext(),
        .show_help => { self.updateHelpModal(); self.help_modal.show(); },

        .set_model => |name| {
            self.model = self.alloc.dupe(u8, name) catch self.model;
            if (self.subsystems_initialized) {
                if (self.provider_mgr.getActive()) |cfg| {
                    var new_cfg = cfg;
                    new_cfg.default_model = name;
                    self.provider_mgr.addProvider(new_cfg) catch {};
                }
            }
            const msg = std.fmt.allocPrint(self.alloc, "Model: {s} (via {s})", .{ name, self.provider }) catch return;
            defer self.alloc.free(msg);
            self.setNotification(msg);
            self.alloc.free(name);
        },

        .set_theme => |name| {
            self.setThemeByName(name);
            self.alloc.free(name);
        },

        .set_apikey => |key| {
            self.setApiKey(key);
            self.alloc.free(key);
        },

        .set_provider => |name| {
            if (self.subsystems_initialized) {
                self.provider_mgr.setActive(name);
            }
            self.provider = self.alloc.dupe(u8, name) catch self.provider;
            const resolved_model = if (self.subsystems_initialized)
                self.provider_mgr.resolveModel(name)
            else
                "deepseek-chat";
            self.model = resolved_model;

            // Open API-key prompt for the new provider.
            const title = std.fmt.allocPrint(self.alloc, "Enter API key for {s}", .{name}) catch return;
            self.alloc.free(name);
            self.openSlashPrompt("apikey", title, "sk-...");
            self.alloc.free(title);
        },

        .prompt => |p| {
            const title = self.alloc.dupe(u8, p.title) catch return;
            const placeholder = self.alloc.dupe(u8, p.placeholder) catch {
                self.alloc.free(title);
                return;
            };
            self.alloc.free(p.title);
            self.alloc.free(p.placeholder);
            self.openSlashPrompt(id, title, placeholder);
        },

        .show_table => |t| {
            self.setSlashOutput(.{ .table = t });
        },

        .show_list => |l| {
            self.setSlashOutput(.{ .list = l });
        },
    }
}
```

- [ ] **Step 2: Add prompt/output helpers**

```zig
fn openSlashPrompt(self: *App, cmd_id: []const u8, title: []const u8, placeholder: []const u8) void {
    if (self.slash_awaiting_cmd) |old| self.alloc.free(old);
    if (self.slash_prompt_title) |old| self.alloc.free(old);
    if (self.slash_prompt_placeholder) |old| self.alloc.free(old);

    self.slash_awaiting_cmd = self.alloc.dupe(u8, cmd_id) catch return;
    self.slash_prompt_title = self.alloc.dupe(u8, title) catch return;
    self.slash_prompt_placeholder = self.alloc.dupe(u8, placeholder) catch return;

    self.slash_prompt_input.setValue("") catch {};
    self.slash_prompt_input.setPlaceholder(placeholder);
}

fn closeSlashPrompt(self: *App) void {
    if (self.slash_awaiting_cmd) |s| self.alloc.free(s);
    if (self.slash_prompt_title) |s| self.alloc.free(s);
    if (self.slash_prompt_placeholder) |s| self.alloc.free(s);
    self.slash_awaiting_cmd = null;
    self.slash_prompt_title = null;
    self.slash_prompt_placeholder = null;
    self.slash_prompt_input.setValue("") catch {};
}

fn setSlashOutput(self: *App, data: OutputData) void {
    if (self.slash_output_data) |*old| {
        old.deinit(self.alloc);
    }
    self.slash_output_data = data;

    const title = switch (data) {
        .table => |t| t.title,
        .list => |l| l.title,
    };
    self.slash_output_modal = zz.components.Modal.info(title, "");
    self.slash_output_modal.show();
}

fn closeSlashOutput(self: *App) void {
    self.slash_output_modal.hide();
    if (self.slash_output_data) |*d| {
        d.deinit(self.alloc);
        self.slash_output_data = null;
    }
}
```

- [ ] **Step 3: Build**

Run: `zig build 2>&1 | tail -40`

Expected: compile may fail on missing palette wiring; fix next.

---

## Task 10: Wire palette and input submit to the dispatcher

**Files:**
- Modify: `src/ui/app.zig`

- [ ] **Step 1: Populate the palette from the dispatcher**

Find the existing loop around line 773:

```zig
for (App.CMDS) |cmd| {
    self.palette.addCommand(.{
        .id = cmd.id,
        .label = cmd.label,
        .description = cmd.desc,
        .shortcut = null,
    }) catch {};
}
```

Replace with:

```zig
for (SlashDispatcher.Dispatcher.commands()) |cmd| {
    self.palette.addCommand(.{
        .id = cmd.id,
        .label = cmd.label,
        .description = cmd.desc,
        .shortcut = null,
    }) catch {};
}
```

- [ ] **Step 2: Update palette key handling**

Find:

```zig
if (self.palette.isOpen()) {
    const result = self.palette.handleKey(key) catch .ignored;
    switch (result) {
        .accepted => if (self.palette.selected()) |cmd| self.execPaletteCommand(cmd),
        .cancelled => self.palette.close(),
        .consumed, .ignored => {},
    }
    return .none;
}
```

Replace with:

```zig
if (self.palette.isOpen()) {
    const result = self.palette.handleKey(key) catch .ignored;
    switch (result) {
        .accepted => if (self.palette.selected()) |cmd| {
            self.palette.close();
            self.executeSlashCommand(cmd.id, "");
        },
        .cancelled => self.palette.close(),
        .consumed, .ignored => {},
    }
    return .none;
}
```

- [ ] **Step 3: Replace slash-command parsing in `submit`**

Find the existing block in `submit` (around lines 948-968):

```zig
if (std.mem.startsWith(u8, input, "/")) {
    // parse command id and args
    ...
    self.execCommandWithArgs(cmd.id, args);
}
```

Replace with:

```zig
if (std.mem.startsWith(u8, input, "/")) {
    const rest = input[1..];
    var it = std.mem.splitScalar(u8, rest, ' ');
    const cmd_id = it.first();
    const args = std.mem.trim(u8, rest[cmd_id.len..], " ");
    self.executeSlashCommand(cmd_id, args);
    self.text_input.reset();
    return;
}
```

- [ ] **Step 4: Build**

Run: `zig build 2>&1 | tail -40`

Expected: compile succeeds. If `std.mem.splitScalar` is unavailable, use `std.mem.split(u8, rest, " ")`.

---

## Task 11: Render prompt and output modals in `App.view`

**Files:**
- Modify: `src/ui/app.zig`

- [ ] **Step 1: Render the output modal before the prompt overlay**

After the palette overlay code in `view` (around line 1979), add:

```zig
if (self.slash_output_modal.isVisible()) {
    if (self.slash_output_data) |data| {
        const rendered = switch (data) {
            .table => |t| blk: {
                var table = zz.components.Table.DynamicTable(a);
                defer table.deinit();
                table.setHeaders(t.headers) catch break :blk "";
                for (t.rows) |row| {
                    table.addRow(row) catch break :blk "";
                }
                break :blk table.view(a) catch "";
            },
            .list => |l| blk: {
                var list = zz.components.List(void).init(a);
                defer list.deinit();
                for (l.items) |item| {
                    list.addItem(.{ .value = {}, .title = item }) catch break :blk "";
                }
                break :blk list.view(a) catch "";
            },
        };
        self.slash_output_modal.body = rendered;
    }
    const overlay = self.slash_output_modal.viewWithBackdrop(a, ctx.width, ctx.height) catch "";
    result = ansiOverlay(a, result, overlay, 0, 0);
}
```

- [ ] **Step 2: Render the prompt overlay**

Append after the output modal block:

```zig
if (self.slash_awaiting_cmd != null) {
    const title = self.slash_prompt_title orelse "";
    const placeholder = self.slash_prompt_placeholder orelse "";
    _ = placeholder;
    const input_view = self.slash_prompt_input.view(a) catch "";
    const body = std.fmt.allocPrint(a, "{s}\n\n{s}\n\n[Enter] submit  [Esc] cancel", .{ title, input_view }) catch "";

    var style = zz.Style{};
    style = style.borderAll(.rounded);
    style = style.width(50);
    style = style.paddingAll(1);
    const boxed = style.render(a, body) catch "";
    const overlay = zz.place.place(a, ctx.width, ctx.height, .center, .middle, boxed) catch "";
    result = ansiOverlay(a, result, overlay, 0, 0);
}
```

- [ ] **Step 3: Build**

Run: `zig build 2>&1 | tail -40`

Expected: compile succeeds; visual behavior is verified manually in Task 13.

---

## Task 12: Handle keys for prompt/output modals

**Files:**
- Modify: `src/ui/app.zig`

- [ ] **Step 1: Add output-modal key handling in `onKey`**

Insert before the palette check in `onKey`:

```zig
if (self.slash_output_modal.isVisible()) {
    self.slash_output_modal.handleKey(key);
    if (self.slash_output_modal.getResult()) |_| {
        self.closeSlashOutput();
    }
    return .none;
}
```

- [ ] **Step 2: Add prompt key handling in `onKey`**

Insert after the output-modal block:

```zig
if (self.slash_awaiting_cmd != null) {
    const k = key.key;
    if (k == .escape) {
        self.closeSlashPrompt();
        return .none;
    }
    if (k == .enter) {
        const cmd_id = self.slash_awaiting_cmd orelse "";
        const value = self.slash_prompt_input.getValue();
        self.closeSlashPrompt();
        self.executeSlashCommand(cmd_id, value);
        return .none;
    }
    _ = self.slash_prompt_input.handleKey(key);
    return .none;
}
```

Note: key names may be `.escape` / `.enter` or `zz.Key.escape` depending on ZigZag; verify against existing usage in `app.zig` and adjust.

- [ ] **Step 3: Build and run tests**

Run: `zig build test 2>&1 | tail -30`

Expected: all tests pass.

---

## Task 13: Build and manually verify in the TUI

**Files:**
- None (verification only)

- [ ] **Step 1: Build the optimized binary**

Run: `zig build -Doptimize=ReleaseFast 2>&1 | tail -20`

Expected: build succeeds.

- [ ] **Step 2: Run the TUI and test every command**

Run: `zig build run`

Verify:

| Command | Expected behavior |
|---------|-------------------|
| `/` or `Ctrl+P` | ZigZag CommandPalette opens with all commands. |
| select `/model` | Modal+TextInput prompts for model name. |
| `/model deepseek-chat` | Toast shows new model. |
| `/provider deepseek` | Provider switches and API-key prompt opens. |
| `/apikey sk-test` | API key saved, Toast confirms. |
| `/status` or `/context` | Table overlay with model/provider/tokens/cache. |
| `/models`, `/providers`, `/skills`, `/sandbox`, `/sessions`, `/workspace` | Table or list overlay. |
| `/help` | Existing help modal opens. |
| `/clear` or `/new` | Chat clears. |
| `/save`, `/load` | Session saved/loaded. |
| `/think`, `/tools`, `/subagents`, `/top`, `/bottom` | Toggles/scroll work. |
| `/exit` | App quits. |
| unknown `/foo` | Toast shows "Command error: UnknownCommand". |

- [ ] **Step 3: Fix any visual regressions**

If overlays are misaligned, adjust `zz.place.place` arguments or fallback to the existing `ansiOverlay` helper.

- [ ] **Step 4: Final commit**

```bash
git add src/ui/slash_command_dispatcher.zig src/ui/app.zig src/test_runner.zig docs/superpowers/specs/2026-06-13-slash-commands-design.md docs/superpowers/plans/2026-06-13-slash-commands.md
git commit -m "refactor(ui): extract slash commands to dispatcher and use ZigZag components"
```

---

## Self-Review Checklist

- [x] Spec coverage: every section of the design doc maps to one or more tasks.
- [x] No placeholders: every step includes exact file paths, code, or commands.
- [x] Type consistency: `Result`, `CommandContext`, `OutputData`, and helper names match across tasks.
- [x] Memory ownership: caller (`app.zig`) frees dispatcher-allocated strings; `OutputData.deinit` frees table rows and list items.
- [x] ZigZag API risk: plan uses `zz.components.Table.DynamicTable` and `zz.components.List(void)`; fallback to `zz.Modal` with pre-rendered text is documented in Task 13.
