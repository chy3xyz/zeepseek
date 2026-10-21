# Zeepseek TUI Improvement Design

## Date

2026-06-13

## Status

Draft — awaiting implementation planning

## Context

Zeepseek's terminal UI lives in `src/ui/app.zig`. It has grown to **3,803 lines** and currently contains:

- A working "Claude-style" layout (header, chat + sidebar, footer with input/status).
- A large amount of **dead/legacy rendering code** (`renderHeaderLine`, `renderChatLines`, `renderInputLines`, `renderStatusLines`, `renderHelpLines`, `renderPaletteLines`, `renderSearchLines`, `renderDetailLines`, `renderSubAgentsLines`, `renderNotificationLines`, `renderChatWithSidebar`, `renderSidebarContent`, etc.) that is no longer called from `view()`.
- Hand-rolled input editing, command palette, help/search/detail overlays, and box drawing.
- A `theme.zig` module with multiple color palettes and a `ThemeManager`, but the UI hard-codes Catppuccin Mocha ANSI escape sequences via `theme.Pal`.
- Two UI fields that are managed in state but never rendered: `notif` (notification toasts) and `show_subagents` (sub-agent panel).
- A build failure: `zig build test` fails because `b.args` is not a field in the installed Zig 0.17.0-dev.813 toolchain.

## Goals

1. Make the project build and test successfully with the installed Zig toolchain.
2. Replace hand-rolled UI primitives with ZigZag components where they reduce complexity.
3. Remove dead rendering code that is no longer used.
4. Wire up existing but unrendered features: notification toasts and sub-agent panel.
5. Add dynamic theme switching without breaking the existing visual style.
6. Keep all existing inline tests passing and add coverage for new behavior.

## Non-Goals

- A full rewrite of the chat layout or a large architectural split of `app.zig` into many modules.
- Adding new AI/model features or changing the dispatch/network layers.
- Reflowing/markdown-wrapping assistant messages (out of scope for this pass; can be a follow-up).
- Mouse support (can be added later once components are in place).

## Proposed Changes

### 1. Build Fix

`build.zig` currently reads `if (b.args) |args| { ... }`. In the installed Zig 0.17.0-dev.813 build API this field does not exist; the local ZigZag repository uses `run_cmd.addPassthruArgs()` instead.

Change:

```zig
const run = b.addRunArtifact(exe);
run.step.dependOn(b.getInstallStep());
run.addPassthruArgs();
```

This unblocks `zig build run` and `zig build test`.

### 2. Theme Bridge (`src/ui/theme.zig`)

Add helper functions that convert `theme.ColorPalette` entries into `zz.Style` values. The UI will keep using the current Catppuccin Mocha palette by default, but every color will come through a `Style` so that switching themes is a one-line change.

Example additions:

```zig
pub fn styleFromColor(c: Color) zz.Style {
    var s = zz.Style{};
    s = s.fg(...); // map Color to zz.Color
    s = s.inline_style(true);
    return s;
}

pub const SemanticStyles = struct {
    fg: zz.Style,
    fg_dim: zz.Style,
    user: zz.Style,
    assistant: zz.Style,
    system: zz.Style,
    tool: zz.Style,
    // ...
};
```

The existing `Pal` struct (raw ANSI strings) will be deprecated and removed once all call sites migrate.

### 3. Input Component (`zz.components.TextInput`)

Replace the manual `input: std.ArrayList(u8)` + `cursor: usize` + custom key handlers with `zz.components.TextInput`.

Behavior preserved:

- `Enter` submits.
- `Shift+Enter` inserts a newline.
- Placeholder text when empty.
- API-key mode uses `EchoMode.password` and a key prompt.
- Cursor blink remains driven by the `tick` message.

Additional behavior gained for free:

- Word movement (`Alt+←/→`).
- Validation hook (useful for `/apikey` length checks).
- Cleaner multi-byte cursor handling.

### 4. Command Palette (`zz.components.CommandPalette`)

Replace the custom palette overlay with `zz.components.CommandPalette`.

- Load the existing `CMDS` array into the palette once at init.
- Keep `/` and `Ctrl+P` as open shortcuts.
- Keep the same command execution path (`execCommandId` / `execCommandWithArgs`).
- Gain fuzzy filtering, built-in selection styling, and shortcut hint display.

### 5. Overlays (`zz.components.Modal`)

Replace hand-drawn boxes for help, search, and message detail with `zz.components.Modal`.

- **Help:** static keybinding content.
- **Search:** a `TextInput` inside a modal; `Enter` jumps to the first matching message.
- **Detail:** message content rendered inside a scrollable modal body.

### 6. Notification Toast (`zz.components.Toast`)

Wire the existing `notif` and `notif_tick` fields to `zz.components.Toast`.

- `setNotification()` adds a toast.
- The toast auto-dismisses after ~2 seconds using the existing tick counter.
- Render via `zz.components.Toast.view(...)` in the top-right corner.

### 7. Sub-Agent Panel

When `Ctrl+S` or `/subagents` is triggered, render a simple bordered overlay listing active sub-agents (id, role, status, summary). This is a minimal implementation using `zz.Style` + `zz.join.vertical` to avoid over-engineering; it can be promoted to a full component later.

### 8. Dynamic Theme Switching

Add:

- `/theme <name>` slash command.
- `Ctrl+T` shortcut.
- A new command palette entry `/theme`.

Supported names match `theme.ThemeId` (e.g., `catppuccin_mocha`, `tokyo_night`, `high_contrast`). The `ThemeManager` already supports cycling and custom palettes; the UI will now query it for the current palette and regenerate `SemanticStyles` on change.

### 9. Dead Code Removal

Delete all legacy render functions that are not reachable from `view()`:

- `renderHeaderLine`, `renderInputLine`, `renderStatusBar`
- `renderChatWithSidebar`, `renderSidebarInline`
- `renderHeaderLines`, `renderChatLines`, `renderInputLines`, `renderStatusLines`, `renderHelpLines`, `renderPaletteLines`, `renderSearchLines`, `renderDetailLines`, `renderSubAgentsLines`, `renderNotificationLines`
- `renderHeader`, `renderChatContent`, `renderSidebarContent`, `renderSidebarRow`
- Helper duplication where newer `renderClaude*` equivalents exist (`padTo`, `appendIntZig`, `appendFmtZig`, etc.)

## File Changes

| File | Change |
|------|--------|
| `build.zig` | Replace `b.args` with `run.addPassthruArgs()`. |
| `src/ui/theme.zig` | Add `Style`-based helpers and `SemanticStyles`; keep `ThemeManager` and palettes. |
| `src/ui/app.zig` | Replace input/palette/overlays with ZigZag components; add toast + sub-agent rendering; add theme command; remove dead code. |
| `src/test_runner.zig` | No change unless new test files are added (not expected). |

## Architecture

```text
┌─────────────────────────────────────────┐
│              App (Model)                │
│  ┌─────────┐ ┌─────────┐ ┌───────────┐ │
│  │ TextInp │ │ CmdPal  │ │  Modal    │ │  ZigZag components
│  │   ut    │ │         │ │ (help/    │ │
│  │         │ │         │ │ search/   │ │
│  │         │ │         │ │ detail)   │ │
│  └────┬────┘ └────┬────┘ └─────┬─────┘ │
│       └─────────────┴────────────┘      │
│              view() composes            │
│  header + chat(body) + sidebar + footer │
│       + toast + subagent overlay        │
└─────────────────────────────────────────┘
           ▲
           │ theme palette
     ThemeManager ──► SemanticStyles
```

## Data Flow

1. `update()` receives `key`, `stream_*`, `tick`, etc.
2. Key events are routed:
   - global shortcuts (`Ctrl+P`, `Ctrl+T`, etc.)
   - active modal/palette if visible
   - text input otherwise
3. `submit()` sends user text to the dispatch layer (unchanged).
4. `view()` builds the layout using `zz.join`/`zz.place` and component `.view()` outputs.
5. Theme changes regenerate `SemanticStyles`; all renderers read from it.

## Testing Plan

1. `zig build test` must pass after the build fix.
2. Keep existing tests:
   - `app init has zero messages`
   - `submit adds user message`
   - `submit slash command /help`
   - `submit slash command /clear`
   - `submit slash command /exit`
   - `submit unknown command`
   - `submit empty input does nothing`
   - `view produces non-empty output`
   - `view with help overlay contains keybindings`
   - `view with palette shows commands`
   - `view sidebar contains model and metrics`
   - `view input shows placeholder when empty`
   - `palette select provider sets input`
   - `submit /provider deepseek sets pending action`
   - `pending api key submit saves key`
3. Add new tests:
   - `theme switch updates current theme id`
   - `notification toast is rendered when set`
   - `subagent panel toggle shows subagents`
   - `text input component accepts typed text`
   - `command palette fuzzy filter finds command`

## Risks and Mitigations

| Risk | Mitigation |
|------|------------|
| ZigZag component API differs from the skill examples | Read current headers from the fetched `zig-pkg` source; compile frequently. |
| Removing dead code accidentally deletes something used in a test | Run `zig build test` after each deletion; grep for call sites first. |
| Theme migration breaks ANSI snapshot tests | Update tests to assert on semantic content rather than exact escape sequences where possible. |
| `TextInput` does not support multi-line input needed for Shift+Enter | Keep a fallback or use `TextArea` if `TextInput` cannot handle newlines. |

## Success Criteria

- `zig build` and `zig build test` pass.
- `zig build run` launches the TUI.
- `/` and `Ctrl+P` open a fuzzy command palette.
- `Ctrl+T` cycles themes and the UI updates.
- `Ctrl+S` shows the sub-agent panel.
- `setNotification()` produces a visible toast.
- All pre-existing tests still pass.
- `app.zig` line count is reduced significantly (target: under 2,500 lines).
