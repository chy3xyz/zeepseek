# Slash-Command Refactor Design

## Overview

Refactor the Zeepseek TUI slash-command subsystem so that command registration,
dispatch, and execution are cleanly separated from `src/ui/app.zig`, and so that
parameter prompts and command output use ZigZag components consistently.

This is **not** a feature expansion: every existing `/` command keeps the same
behavior. The goal is better structure and a better user experience.

## Goals

1. Remove the large command-dispatch `if-else` chain from `app.zig`.
2. Introduce a small, testable `SlashCommandDispatcher` module.
3. Use ZigZag components for all slash-command UI surfaces:
   - `zz.components.Modal` + `zz.components.TextInput` for parameter prompts.
   - `zz.components.Table` / `zz.components.List` for list/table output.
   - `zz.components.Toast` for notifications.
   - `zz.place.overlay` / `zz.place.place` for overlay positioning where possible.
4. Preserve the existing command palette entry point (`zz.components.CommandPalette`).

## Non-Goals

- Adding new slash commands.
- Changing provider/model/API-key business logic.
- Replacing the custom ANSI palette with ZigZag themes globally (only slash-command
  surfaces are migrated).

## Current State

- `src/ui/app.zig` contains a static `App.CMDS` table and three large functions:
  `execPaletteCommand`, `execCommandWithArgs`, and `execCommandId`.
- Argument-bearing commands (`/model`, `/apikey`, `/provider`, `/theme`) currently
  mutate the bottom input box to insert `"/xxx "` and rely on the user to submit
  again.
- Output commands (`/status`, `/models`, `/providers`, `/skills`, `/sandbox`)
  format plain text and append it to the chat log as a system message.
- The command palette itself is already the ZigZag `CommandPalette` component.

## Proposed Architecture

```
┌─────────────────────────────────────────┐
│  src/ui/app.zig                         │
│  - owns CommandPalette, Modal, TextInput│
│  - interprets Result and drives UI      │
└─────────────┬───────────────────────────┘
              │ calls with CommandContext
┌─────────────▼───────────────────────────┐
│  src/ui/slash_command_dispatcher.zig    │
│  - command registry                     │
│  - argument parsing                     │
│  - handlers return Result               │
└─────────────────────────────────────────┘
```

## New Module: `src/ui/slash_command_dispatcher.zig`

### Types

```zig
pub const CommandKind = enum {
    instant,    // no parameters, executes immediately
    prompt,     // requires a parameter, shown in a Modal+TextInput
    output,     // produces a list/table output
    insert,     // palette-only shortcut: fill the input box (kept for backward compatibility)
};

pub const Command = struct {
    id: []const u8,      // e.g. "model"
    label: []const u8,   // e.g. "/model"
    desc: []const u8,
    kind: CommandKind,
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

### Dispatcher API

```zig
pub const Dispatcher = struct {
    pub fn commands() []const Command;
    pub fn execute(ctx: CommandContext, id: []const u8, args: []const u8)
        error{ UnknownCommand, InvalidArgs }!Result;
};
```

### Handler Rules

- Handlers read only `CommandContext` (including `ctx.io` for filesystem access)
  and return `Result`.
- Handlers do **not** import `app.zig` or hold `*App`.
- All allocations needed for the returned payload use `ctx.allocator`; the caller
  (`app.zig`) owns the result and frees it.
- If a command needs a parameter but `args` is empty, return `.prompt` instead of
  an error. If `args` is malformed, return `.notify` or `error.InvalidArgs`.

## Changes to `src/ui/app.zig`

### Removed

- `App.CMDS` static table.
- `execPaletteCommand` command-kind lookup.
- `execCommandWithArgs` argument dispatch.
- `execCommandId` instant-command dispatch.

### Added / Modified

- Populate `self.palette` in `App.init` with `Dispatcher.commands()`.
- Replace `pending_action: enum { none, await_api_key }` with a richer state or add
  a dedicated field:
  ```zig
  slash_state: union(enum) {
      none,
      await_api_key,
      await_args: []const u8, // command id waiting for argument input
  },
  ```
- Add a reusable prompt component:
  ```zig
  slash_prompt_modal: zz.components.Modal,
  slash_prompt_input: zz.components.TextInput,
  ```
- Add a reusable output modal:
  ```zig
  slash_output_modal: zz.components.Modal,
  ```

### Result Handling

After calling `Dispatcher.execute`, `app.zig` switches on `Result`:

| Result variant | UI action |
|----------------|-----------|
| `.none` | no-op |
| `.set_input` | `text_input.setValue(...)` and move cursor to end |
| `.notify` | push `Toast` |
| `.quit` | set `should_quit = true` |
| `.clear_chat` | `clearMessages()` |
| `.save_session` | `saveSession()` |
| `.load_session` | `loadSessionFromDefault()` |
| `.toggle_thinking` | flip `show_thinking` |
| `.toggle_tools` | `toggleToolCollapse()` |
| `.toggle_subagents` | flip `show_subagents` |
| `.scroll_top` | `scroll_offset = 0`, `auto_scroll = false` |
| `.scroll_bottom` | `scroll_offset = 0`, `auto_scroll = true` |
| `.compact_context` | `compactContext()` |
| `.show_help` | open existing help modal |
| `.prompt` | open `slash_prompt_modal` + `slash_prompt_input` |
| `.show_table` | render `zz.Table` into `slash_output_modal` |
| `.show_list` | render `zz.List` into `slash_output_modal` |
| `.set_model` | update `self.model` and provider manager, then notify |
| `.set_provider` | update `self.provider`/`self.model`, then open API-key prompt |
| `.set_apikey` | call `setApiKey(value)` |
| `.set_theme` | call `setThemeByName(value)` |

### Prompt Flow

1. Dispatcher returns `.prompt` for `/model`, `/apikey`, `/provider`, `/theme` when
   invoked without arguments.
2. App opens `slash_prompt_modal` with `slash_prompt_input`.
3. `slash_state` becomes `.await_args{cmd_id}`.
4. When the modal is submitted, App calls
   `Dispatcher.execute(ctx, cmd_id, input_value)` and processes the new result.
5. Escape/cancel closes the modal and clears `slash_state`.

## ZigZag Component Mapping

| Current surface | ZigZag replacement |
|-----------------|--------------------|
| Parameter input via input box | `zz.components.Modal` + `zz.components.TextInput` |
| `/status`, `/models`, `/providers`, `/skills`, `/sandbox` text dumps | `zz.components.Table` or `zz.components.List` rendered into a `zz.components.Modal` |
| Error/info notifications | existing `zz.components.Toast` |
| Overlay positioning of output/prompt | `zz.place.overlay` / `zz.place.place` (fallback to existing `ansiOverlay` if needed) |
| Visual styling | `zz.Style` with project palette constants from `src/ui/theme.zig` |

## Error Handling

- `Dispatcher.execute` returns `error.UnknownCommand` for unrecognized IDs and
  `error.InvalidArgs` for clearly invalid arguments.
- App catches these and shows a `Toast` such as `Unknown command: /foo`.
- Environment/file failures inside handlers (e.g. no `HOME` for `/sessions`) are
  translated into `.notify` results rather than error unions, keeping the API
  narrow.

## Testing

- Inline tests in `slash_command_dispatcher.zig` construct a mock
  `CommandContext` and assert the expected `Result` for each command.
- Example test cases:
  - `/model deepseek-chat` → `Result.notify("Model: deepseek-chat ...")`.
  - `/model` (no args) → `Result.prompt(...)`.
  - `/unknown` → `error.UnknownCommand`.
- Register the module in `src/test_runner.zig`:
  ```zig
  const _slash_command_dispatcher = @import("ui/slash_command_dispatcher.zig");
  ```

## Migration Plan (Summary)

1. Create `src/ui/slash_command_dispatcher.zig` with types, command table, and
   handlers.
2. Add inline tests and register the module in `src/test_runner.zig`.
3. In `app.zig`:
   - populate palette from `Dispatcher.commands()`;
   - replace dispatch functions with a single `executeSlashCommand` helper;
   - add prompt/output modals and `slash_state`;
   - map every `Result` variant to the existing App method or ZigZag component.
4. Build and run `zig build test`.
5. Manually verify each `/` command in the TUI.

## Risks and Mitigations

| Risk | Mitigation |
|------|------------|
| `zz.Table`/`zz.List` API differs from assumptions | Verify actual API from `zig-pkg/zigzag/src/components/` before implementation; fallback to `zz.Modal` with pre-rendered text. |
| Modal focus conflicts with palette | Close palette before opening prompt/output modal; handle keys only in the topmost overlay. |
| `app.zig` state ownership of returned strings | Document that `Result` payloads are caller-owned and must be freed after use. |
| Circular dependency between dispatcher and app | Handlers never import `app.zig`; they only use `CommandContext`. |
