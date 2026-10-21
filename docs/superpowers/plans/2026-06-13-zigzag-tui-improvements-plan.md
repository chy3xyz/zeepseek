# Zeepseek TUI Improvements Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Modernize Zeepseek's TUI by replacing hand-rolled primitives with ZigZag components, fixing the build, adding missing render paths (toast, sub-agent panel, theme switching), and removing dead code.

**Architecture:** Keep the existing Elm `App` model but embed ZigZag `TextInput`, `CommandPalette`, `Modal`, and `Toast` components. Introduce a `SemanticStyles` bridge in `src/ui/theme.zig` so renderers read from `zz.Style` instead of hard-coded ANSI strings. Preserve all existing behavior and tests.

**Tech Stack:** Zig 0.17.0-dev.813, ZigZag TUI framework (fetched via `build.zig.zon`), native `zig build`.

---

## File Map

| File | Responsibility |
|------|----------------|
| `build.zig` | Build definition; fix `b.args` → `run.addPassthruArgs()`. |
| `src/ui/theme.zig` | Color palettes + new `SemanticStyles` bridge to `zz.Style`. |
| `src/ui/app.zig` | Main App model; integrate components, add theme/toast/sub-agent, remove dead code. |
| `src/test_runner.zig` | Already aggregates inline tests; no change expected. |

---

## Task 0: Add Test Helpers

**Files:**
- Modify: `src/ui/app.zig` (near `makeTestApp`, around line 3371)
- Test: `zig build test`

- [ ] **Step 1: Add `makeTestCtx` helper**

After `makeTestApp`, add:

```zig
fn makeTestCtx(alloc: std.mem.Allocator) zz.Context {
    return zz.Context{
        .allocator = alloc,
        .persistent_allocator = alloc,
        .home_dir = "/tmp",
        .io = undefined,
        .width = 80,
        .height = 24,
        .frame = 0,
        .elapsed = 0,
        .delta = 0,
        .true_color = true,
        .color_256 = false,
        .color_profile = .true_color,
        .is_dark_background = true,
        .unicode_width_strategy = .wcwidth,
        .terminal_mode_2027 = false,
        .kitty_text_sizing = false,
        .theme = undefined,
        ._terminal = null,
    };
}
```

- [ ] **Step 2: Run tests**

Run: `zig build test 2>&1 | tail -30`

Expected: compiles; existing tests still pass.

- [ ] **Step 3: Commit**

```bash
git add src/ui/app.zig
git commit -m "test(app): add makeTestCtx helper"
```

Note: Tests in later tasks should use inline `defer` blocks matching the existing test patterns, because the full set of component fields does not exist until all tasks are complete.

---

## Task 1: Fix `build.zig`

**Files:**
- Modify: `build.zig:38-44`
- Test: `zig build test` (whole project)

- [ ] **Step 1: Replace `b.args` usage with `addPassthruArgs()`**

Edit `build.zig`:

```zig
    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();

    const run_step = b.step("run", "Run zeepseek TUI");
    run_step.dependOn(&run.step);
```

Remove the `if (b.args) |args| { run.addArgs(args); }` block entirely.

- [ ] **Step 2: Verify build compiles**

Run: `zig build 2>&1 | tail -30`

Expected: successful compilation, no `no field named 'args'` errors.

- [ ] **Step 3: Commit**

```bash
git add build.zig
git commit -m "build: replace b.args with addPassthruArgs for zig 0.17.0"
```

---

## Task 2: Add `SemanticStyles` Bridge to `src/ui/theme.zig`

**Files:**
- Modify: `src/ui/theme.zig`
- Test: `zig build test`

- [ ] **Step 1: Add imports and `SemanticStyles`**

Append to `src/ui/theme.zig` after the existing `Pal` struct (around line 529):

```zig
const zz = @import("zigzag");

/// Convert a theme Color to a zz.Color.
fn toZzColor(c: Color) zz.Color {
    return zz.Color.fromRgb(c.rgb.r, c.rgb.g, c.rgb.b);
}

/// Pre-built styles derived from a ColorPalette.
/// Call regenerate() whenever the active palette changes.
pub const SemanticStyles = struct {
    fg: zz.Style,
    fg_dim: zz.Style,
    fg_bright: zz.Style,
    user: zz.Style,
    assistant: zz.Style,
    system: zz.Style,
    tool: zz.Style,
    cyan: zz.Style,
    green: zz.Style,
    yellow: zz.Style,
    pink: zz.Style,
    red: zz.Style,
    orange: zz.Style,
    blue: zz.Style,
    mauve: zz.Style,
    success: zz.Style,
    warning: zz.Style,
    error_color: zz.Style,
    info: zz.Style,
    thinking: zz.Style,
    tool_call: zz.Style,
    prompt_color: zz.Style,
    border: zz.Style,
    border_focused: zz.Style,
    bg_surface: zz.Style,
    bg_code: zz.Style,
    bg_code_inline: zz.Style,

    pub fn fromPalette(p: ColorPalette) SemanticStyles {
        const base = zz.Style{}.inline_style(true);
        const bold = base.bold(true);
        const dim = base.dim(true);
        return .{
            .fg = base.fg(toZzColor(p.fg)),
            .fg_dim = dim.fg(toZzColor(p.fg_dim)),
            .fg_bright = base.fg(toZzColor(p.fg_bright)),
            .user = base.fg(toZzColor(p.user_msg_bg)),
            .assistant = base.fg(toZzColor(p.assistant_msg_bg)),
            .system = base.fg(toZzColor(p.system_msg_bg)),
            .tool = base.fg(toZzColor(p.tool_call)),
            .cyan = base.fg(toZzColor(rgb(139, 233, 253))),
            .green = base.fg(toZzColor(p.success)),
            .yellow = base.fg(toZzColor(p.warning)),
            .pink = base.fg(toZzColor(p.thinking)),
            .red = base.fg(toZzColor(p.error_color)),
            .orange = base.fg(toZzColor(p.warning)),
            .blue = base.fg(toZzColor(p.link)),
            .mauve = base.fg(toZzColor(p.thinking)),
            .success = base.fg(toZzColor(p.success)),
            .warning = base.fg(toZzColor(p.warning)),
            .error_color = base.fg(toZzColor(p.error_color)),
            .info = base.fg(toZzColor(p.info)),
            .thinking = base.fg(toZzColor(p.thinking)),
            .tool_call = base.fg(toZzColor(p.tool_call)),
            .prompt_color = base.fg(toZzColor(p.prompt)),
            .border = dim.fg(toZzColor(p.border)),
            .border_focused = base.fg(toZzColor(p.border_focused)),
            .bg_surface = base.bg(toZzColor(p.bg)),
            .bg_code = base.bg(toZzColor(rgb(40, 42, 54))),
            .bg_code_inline = base.bg(toZzColor(rgb(50, 52, 64))),
        };
    }
};
```

- [ ] **Step 2: Add inline test for `SemanticStyles.fromPalette`**

Append a test to `src/ui/theme.zig`:

```zig
test "semantic styles from palette" {
    const palette = themes[0].palette;
    const styles = SemanticStyles.fromPalette(palette);
    _ = styles;
}
```

- [ ] **Step 3: Run tests**

Run: `zig build test 2>&1 | tail -40`

Expected: tests compile and pass.

- [ ] **Step 4: Commit**

```bash
git add src/ui/theme.zig
git commit -m "ui(theme): add SemanticStyles bridge to zz.Style"
```

---

## Task 3: Integrate `zz.components.TextInput`

**Files:**
- Modify: `src/ui/app.zig:519-1000` (App fields, init, key handling)
- Test: existing `zig build test` plus new inline test

- [ ] **Step 1: Add `text_input` field and remove manual input fields**

In `src/ui/app.zig`, replace:

```zig
    // --- Input state
    input: std.ArrayList(u8),
    cursor: usize,
```

with:

```zig
    // --- Input state
    text_input: zz.components.TextInput,
```

Update `init`:

```zig
            .text_input = zz.components.TextInput.init(ctx.persistent_allocator),
```

- [ ] **Step 2: Configure TextInput defaults after subsystem init**

In `update`, inside the `if (!self.subsystems_initialized)` block (after allocator is set), add:

```zig
            self.text_input.setPrompt("> ");
            self.text_input.setPlaceholder("Type a message, or / for commands");
            self.text_input.setWidth(self.width - 6);
```

- [ ] **Step 3: Replace `input`/`cursor` usages with `text_input`**

Search/replace the following patterns in `onKey` and `submit`:

- `self.input.items` → `self.text_input.getValue()`
- `self.input.items.len` → `self.text_input.getValue().len`
- `self.input.clearRetainingCapacity()` → `self.text_input.setValue("") catch {}`
- `self.input.append(self.alloc, ch)` → use `textInputAppend` helper (calls `setValue` with concatenation)
- `self.cursor = N` → set `self.text_input.cursor` when needed

Use only public `TextInput` APIs. Add a small helper that concatenates and re-sets the value:

```zig
fn textInputAppend(self: *App, bytes: []const u8) void {
    const current = self.text_input.getValue();
    const new_text = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ current, bytes }) catch return;
    defer self.alloc.free(new_text);
    self.text_input.setValue(new_text) catch {};
    self.text_input.cursor = self.text_input.getValue().len;
}
```

- [ ] **Step 4: Update `onKey` to route keys to TextInput**

After global shortcuts and overlay checks, replace the manual arrow/backspace/delete/char handling with:

```zig
        // --- Input editing
        if (k == .enter) {
            if (key.modifiers.shift) {
                self.textInputAppend("\n");
            } else {
                self.submit();
            }
            return .none;
        }
        self.text_input.handleKey(key);
        return .none;
```

Remove the old Backspace/Delete/Arrow/Printable/Paste branches.

- [ ] **Step 5: Update `submit()` to read from TextInput**

```zig
    fn submit(self: *App) void {
        const text_slice = self.text_input.getValue();
        if (text_slice.len == 0) return;
        // ... existing pending_action / slash command logic ...
        self.text_input.setValue("") catch {};
        self.text_input.cursor = 0;
        self.auto_scroll = true;
        self.scroll_offset = 0;
    }
```

- [ ] **Step 6: Update `execPalette` insert commands**

Change the insert path to:

```zig
            self.text_input.setValue(cmd.label) catch {};
            self.textInputAppend(" ");
```

- [ ] **Step 7: Update `renderClaudeInput` to use `text_input.view()`**

Replace the manual input rendering with:

```zig
    fn renderClaudeInput(self: *const App, out: *std.ArrayList(u8), a: std.mem.Allocator, w: u16) void {
        out.appendSlice(a, D) catch {};
        out.appendSlice(a, "│ ") catch {};
        out.appendSlice(a, R) catch {};

        if (self.pending_action == .await_api_key) {
            self.text_input.setEchoMode(.password);
            self.text_input.setPrompt("🔑 ");
            self.text_input.setPlaceholder("Enter API key...");
        } else {
            self.text_input.setEchoMode(.normal);
            self.text_input.setPrompt("▸ ");
            self.text_input.setPlaceholder("Type a message, or / for commands");
        }

        const view = self.text_input.view(a) catch "Error";
        out.appendSlice(a, view) catch {};

        // Pad to width
        const vis = ansiVisibleLen(view) + 4;
        var p = vis + 2;
        while (p < w) : (p += 1) { out.appendSlice(a, " ") catch {}; }

        out.appendSlice(a, D) catch {};
        out.appendSlice(a, "│") catch {};
        out.appendSlice(a, R) catch {};
        out.appendSlice(a, "\n") catch {};
    }
```

- [ ] **Step 8: Update `deinit`**

Change:

```zig
        self.input.deinit(self.alloc);
```

to:

```zig
        self.text_input.deinit();
```

- [ ] **Step 9: Add inline test for TextInput integration**

Append to `src/ui/app.zig` tests:

```zig
test "text input accepts typed text" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
    }

    try app.text_input.setValue("hello");
    app.text_input.cursor = 5;
    try std.testing.expectEqualStrings("hello", app.text_input.getValue());
}
```

- [ ] **Step 10: Run tests**

Run: `zig build test 2>&1 | tail -50`

Expected: all existing + new tests pass.

- [ ] **Step 11: Commit**

```bash
git add src/ui/app.zig
git commit -m "ui(input): replace manual input with zz.components.TextInput"
```

---

## Task 4: Integrate `zz.components.CommandPalette`

**Files:**
- Modify: `src/ui/app.zig` (palette state, key routing, rendering)
- Test: existing + new inline test

- [ ] **Step 1: Replace palette state fields**

Replace:

```zig
    show_palette: bool,
    palette_buf: std.ArrayList(u8),
    palette_sel: usize,
```

with:

```zig
    palette: zz.components.CommandPalette,
```

- [ ] **Step 2: Initialize palette and load commands**

In `init`:

```zig
            .palette = zz.components.CommandPalette.init(ctx.persistent_allocator) catch unreachable,
```

In `update` subsystem init block:

```zig
            for (App.CMDS) |cmd| {
                self.palette.addCommand(.{
                    .id = cmd.id,
                    .label = cmd.label,
                    .description = cmd.desc,
                }) catch {};
            }
```

- [ ] **Step 3: Route palette keys through component**

In `onKey`, replace the entire `if (self.show_palette)` block with:

```zig
        // --- Palette overlay
        if (self.palette.isOpen()) {
            const result = self.palette.handleKey(key);
            switch (result) {
                .accepted => {
                    if (self.palette.selected()) |cmd| {
                        self.execPaletteCommand(cmd);
                    }
                },
                .cancelled => self.palette.close(),
                .consumed, .ignored => {},
            }
            return .none;
        }
```

- [ ] **Step 4: Update palette open/close sites**

Search for `self.show_palette = true` and replace with `self.palette.open();`
Search for `self.show_palette = false` and replace with `self.palette.close();`

Update the `/` handling:

```zig
        if (k == .char and k.char == '/' and self.text_input.getValue().len == 0) {
            self.palette.open();
            return .none;
        }
```

- [ ] **Step 5: Implement `execPaletteCommand`**

```zig
    fn execPaletteCommand(self: *App, cmd: zz.components.CommandPalette.Command) void {
        self.palette.close();
        // Look up the original CmdKind from the static CMDS table
        var kind: CmdKind = .instant;
        for (App.CMDS) |entry| {
            if (std.mem.eql(u8, entry.id, cmd.id)) {
                kind = entry.kind;
                break;
            }
        }
        if (kind == .insert) {
            self.text_input.setValue(cmd.label) catch {};
            self.textInputAppend(" ");
        } else {
            self.execCommandId(cmd.id);
        }
    }
```

- [ ] **Step 6: Render palette via component**

In `view()`, replace `self.renderPaletteOverlay(...)` with:

```zig
        if (self.palette.isOpen()) {
            const palette_view = self.palette.view(a) catch "";
            const placed = zz.place.place(a, w, h, .center, .middle, palette_view) catch palette_view;
            // overlay placed on top of base layout
            // ... merge with base layout ...
        }
```

Keep the existing overlay composition pattern; swap the rendering function.

- [ ] **Step 7: Remove old `renderPaletteOverlay` and helpers**

Delete `renderPaletteOverlay`, `filteredCmds`, and the old palette key handling.

- [ ] **Step 8: Update tests**

Update `makeTestApp` to initialize `.palette = zz.components.CommandPalette.init(alloc) catch unreachable`.

Update inline defers in tests to call `app.palette.deinit();`.

Update the existing palette test:

```zig
test "view with palette shows commands" {
    // ... setup ...
    app.palette.open();
    // ...
}
```

- [ ] **Step 9: Add fuzzy filter test**

```zig
test "command palette fuzzy filter finds command" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
    }

    app.palette.open();
    // Type "clea" via public handleKey API
    const chars = &[_]u8{ 'c', 'l', 'e', 'a' };
    for (chars) |ch| {
        const ev = zz.KeyEvent{ .key = .{ .char = ch }, .modifiers = .{} };
        _ = app.palette.handleKey(ev);
    }
    const selected = app.palette.selected();
    try std.testing.expect(selected != null);
    try std.testing.expect(std.mem.indexOf(u8, selected.?.label, "/clear") != null);
}
```

- [ ] **Step 10: Run tests and commit**

Run: `zig build test 2>&1 | tail -50`

```bash
git add src/ui/app.zig
git commit -m "ui(palette): replace custom palette with zz.components.CommandPalette"
```

---

## Task 5: Migrate Overlays to `zz.components.Modal`

**Files:**
- Modify: `src/ui/app.zig`
- Test: existing overlay tests

- [ ] **Step 1: Add modal fields**

Add to App struct:

```zig
    help_modal: zz.components.Modal,
    search_modal: zz.components.Modal,
    detail_modal: zz.components.Modal,
```

- [ ] **Step 2: Initialize modals in `init`**

```zig
            .help_modal = zz.components.Modal.info("Keybindings", ""),
            .search_modal = zz.components.Modal.input("Search", "Query:"),
            .detail_modal = zz.components.Modal.info("Message Detail", ""),
```

(Adjust constructor names to match the actual `zz.components.Modal` API.)

- [ ] **Step 3: Update help overlay**

Replace `show_help` boolean logic with `help_modal.show()` / `help_modal.hide()` / `help_modal.isVisible()`.

In `view()`, replace `renderHelpOverlay` with:

```zig
        if (self.help_modal.isVisible()) {
            const content = self.buildHelpContent(a);
            self.help_modal.setContent(content);
            const modal_view = self.help_modal.viewWithBackdrop(a, w, h) catch "";
            // compose on top
        }
```

- [ ] **Step 4: Update search overlay**

Replace `search_active` boolean with `search_modal.isVisible()`.

The search modal contains a `TextInput`; on accept, call `jumpToMatch()`.

- [ ] **Step 5: Update detail overlay**

Replace `detail_active` boolean with `detail_modal.isVisible()`.

Set content from `self.messages.items[self.detail_idx].content` before rendering.

- [ ] **Step 6: Update key routing**

In `onKey`, replace overlay boolean checks with modal visibility checks:

```zig
        if (self.help_modal.isVisible()) {
            _ = self.help_modal.handleKey(key);
            return .none;
        }
```

- [ ] **Step 7: Remove old overlay renderers**

Delete `renderHelpOverlay`, `renderSearchOverlay`, `renderDetailOverlay`, `wrapInBox`, and any boolean state fields (`show_help`, `search_active`, `detail_active`, `search_query`, `search_cursor`, `detail_idx`, `detail_scroll`) if fully replaced by modal state.

- [ ] **Step 8: Update tests**

Change tests that set `app.show_help = true` to `app.help_modal.show();`.

- [ ] **Step 9: Run tests and commit**

Run: `zig build test 2>&1 | tail -50`

```bash
git add src/ui/app.zig
git commit -m "ui(overlays): migrate help/search/detail to zz.components.Modal"
```

---

## Task 6: Add Notification Toast

**Files:**
- Modify: `src/ui/app.zig`
- Test: new inline test

- [ ] **Step 1: Add toast field**

```zig
    toast: zz.components.Toast,
```

- [ ] **Step 2: Initialize toast**

In `init`:

```zig
            .toast = zz.components.Toast.init(ctx.persistent_allocator),
```

In subsystem init block:

```zig
            self.toast.setPosition(.top_right);
```

- [ ] **Step 3: Replace `setNotification` with toast push**

```zig
    fn setNotification(self: *App, msg: []const u8) void {
        self.toast.show(.info, msg);
    }
```

- [ ] **Step 4: Render toast in `view()`**

After the base layout is composed, add:

```zig
        if (self.toast.isVisible()) {
            const toast_view = self.toast.view(a) catch "";
            // place at top-right
            const placed = zz.place.place(a, w, h, .right, .top, toast_view) catch toast_view;
            // layer on top of existing result
        }
```

- [ ] **Step 5: Remove old `notif` / `notif_tick` fields**

If `Toast` handles its own lifetime, remove `notif` and `notif_tick` from App and delete the tick-based dismiss logic.

If the existing tick counter is still needed, keep `notif_tick` and call `self.toast.dismiss()` when it exceeds the threshold.

- [ ] **Step 6: Add test**

```zig
test "notification toast is rendered when set" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.help_modal.deinit();
        app.search_modal.deinit();
        app.detail_modal.deinit();
        app.toast.deinit();
    }

    app.setNotification("Hello toast");
    var ctx = makeTestCtx(alloc);
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "Hello toast") != null);
}
```

- [ ] **Step 7: Run tests and commit**

```bash
git add src/ui/app.zig
git commit -m "ui(toast): render notifications via zz.components.Toast"
```

---

## Task 7: Render Sub-Agent Panel

**Files:**
- Modify: `src/ui/app.zig`
- Test: new inline test

- [ ] **Step 1: Keep `show_subagents` boolean**

No new field needed; `show_subagents` already exists.

- [ ] **Step 2: Add render function**

```zig
    fn renderSubAgentPanel(self: *const App, a: std.mem.Allocator, w: u16, h: u16) []const u8 {
        var lines = std.ArrayList([]const u8).empty;
        defer lines.deinit(a);

        const bo = Pal.fg_dim;
        lines.append(a, std.fmt.allocPrint(a, "{s}┌─ Sub-Agents ───────────────────────────────┐{s}", .{ bo, R }) catch "") catch {};

        if (self.subagents.items.len == 0) {
            lines.append(a, std.fmt.allocPrint(a, "{s}│{s}  No active sub-agents{s}│{s}", .{ bo, R, bo, R }) catch "") catch {};
        } else {
            for (self.subagents.items) |sa| {
                const status_icon: []const u8 = switch (sa.status) {
                    .pending => "○", .running => "◐", .complete => "✓", .failed => "✗",
                };
                const line = std.fmt.allocPrint(a, "{s}│{s} {s} {s}: {s}{s}│{s}", .{
                    bo, R, status_icon, sa.id, sa.role, bo, R,
                }) catch "";
                lines.append(a, line) catch {};
            }
        }
        lines.append(a, std.fmt.allocPrint(a, "{s}└────────────────────────────────────────────┘{s}", .{ bo, R }) catch "") catch {};

        const content = zz.join.vertical(a, .left, lines.items) catch "";
        return zz.place.place(a, w, h, .right, .top, content) catch content;
    }
```

- [ ] **Step 3: Render when `show_subagents` is true**

In `view()`, after base layout:

```zig
        if (self.show_subagents) {
            const panel = self.renderSubAgentPanel(a, w, h);
            // layer on top
        }
```

- [ ] **Step 4: Add test**

```zig
test "subagent panel toggle shows subagents" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.help_modal.deinit();
        app.search_modal.deinit();
        app.detail_modal.deinit();
        app.toast.deinit();
    }

    app.show_subagents = true;
    var ctx = makeTestCtx(alloc);
    const output = app.view(&ctx);
    try std.testing.expect(std.mem.indexOf(u8, output, "Sub-Agents") != null);
}
```

- [ ] **Step 5: Run tests and commit**

```bash
git add src/ui/app.zig
git commit -m "ui(subagents): render sub-agent panel overlay"
```

---

## Task 8: Add Dynamic Theme Switching

**Files:**
- Modify: `src/ui/app.zig`, `src/ui/theme.zig`
- Test: new inline test

- [ ] **Step 1: Add `theme_manager` and `styles` to App**

```zig
    theme_manager: theme.ThemeManager,
    styles: theme.SemanticStyles,
```

- [ ] **Step 2: Initialize in `init`**

```zig
            .theme_manager = theme.ThemeManager.init(ctx.persistent_allocator),
            .styles = theme.SemanticStyles.fromPalette(theme.ThemeManager.init(ctx.persistent_allocator).getPalette()),
```

Better: initialize `theme_manager` first, then derive `styles` from it.

- [ ] **Step 3: Add `/theme` command and `Ctrl+T` shortcut**

Add to `CMDS`:

```zig
        .{ .id = "theme", .label = "/theme", .desc = "Switch color theme", .kind = .insert },
```

Add to global `Ctrl` shortcuts:

```zig
                't' => self.cycleTheme(),
```

- [ ] **Step 4: Implement theme switching**

```zig
    fn cycleTheme(self: *App) void {
        self.theme_manager.cycle();
        self.styles = theme.SemanticStyles.fromPalette(self.theme_manager.getPalette());
        const msg = std.fmt.allocPrint(self.alloc, "Theme: {s}", .{self.theme_manager.getThemeName()}) catch return;
        self.setNotification(msg);
    }

    fn setThemeByName(self: *App, name: []const u8) void {
        inline for (std.meta.fields(theme.ThemeId)) |field| {
            const id: theme.ThemeId = @enumFromInt(field.value);
            const t = theme.themes[@intFromEnum(id)];
            if (std.mem.eql(u8, name, t.name) or std.mem.eql(u8, name, @tagName(id))) {
                self.theme_manager.setTheme(id);
                self.styles = theme.SemanticStyles.fromPalette(self.theme_manager.getPalette());
                const msg = std.fmt.allocPrint(self.alloc, "Theme: {s}", .{t.name}) catch return;
                self.setNotification(msg);
                return;
            }
        }
        self.setNotification("Unknown theme");
    }
```

Handle `/theme <name>` in `execCommandWithArgs`.

- [ ] **Step 5: Add test**

```zig
test "theme switch updates current theme id" {
    const alloc = std.testing.allocator;
    var app = makeTestApp(alloc);
    defer {
        for (app.messages.items) |*m| {
            if (m.owns and m.content.len > 0) alloc.free(m.content);
        }
        app.messages.deinit(alloc);
        app.text_input.deinit();
        app.palette.deinit();
        app.help_modal.deinit();
        app.search_modal.deinit();
        app.detail_modal.deinit();
        app.toast.deinit();
        app.theme_manager.deinit();
    }

    const first = app.theme_manager.current;
    app.cycleTheme();
    try std.testing.expect(app.theme_manager.current != first);
}
```

- [ ] **Step 6: Run tests and commit**

```bash
git add src/ui/app.zig src/ui/theme.zig
git commit -m "ui(theme): add dynamic theme switching with Ctrl+T and /theme"
```

---

## Task 9: Remove Dead Code

**Files:**
- Modify: `src/ui/app.zig`
- Test: `zig build test`

- [ ] **Step 1: Delete legacy render functions**

Remove all functions confirmed unused by `grep`:

- `renderHeaderLine`
- `renderInputLine`
- `renderStatusBar`
- `renderChatWithSidebar`
- `renderSidebarInline`
- `renderHeaderLines`
- `renderChatLines`
- `renderInputLines`
- `renderStatusLines`
- `renderHelpLines`
- `renderPaletteLines`
- `renderSearchLines`
- `renderDetailLines`
- `renderSubAgentsLines`
- `renderNotificationLines`
- `renderHeader`
- `renderChatContent`
- `renderSidebarContent`
- `renderSidebarRow`
- duplicate helpers: `padTo`, `appendIntZig`, `appendFmtZig`

- [ ] **Step 2: Delete unused fields**

Remove any fields made obsolete by componentization:

- `input`, `cursor` (replaced by `text_input`)
- `show_palette`, `palette_buf`, `palette_sel` (replaced by `palette`)
- `show_help`, `search_active`, `search_query`, `search_cursor`, `detail_active`, `detail_idx`, `detail_scroll` if fully migrated to modals
- `notif`, `notif_tick` if fully migrated to toast

- [ ] **Step 3: Compile and test**

Run: `zig build test 2>&1 | tail -60`

Expected: passes; `src/ui/app.zig` line count under 2,500.

- [ ] **Step 4: Commit**

```bash
git add src/ui/app.zig
git commit -m "ui(cleanup): remove legacy dead rendering code"
```

---

## Task 10: Final Verification

**Files:** all modified

- [ ] **Step 1: Full test run**

Run: `zig build test 2>&1 | tail -80`

Expected: all tests pass.

- [ ] **Step 2: Build release binary**

Run: `zig build -Doptimize=ReleaseFast 2>&1 | tail -20`

Expected: success.

- [ ] **Step 3: Smoke-run TUI (optional, no API key needed)**

Run: `zig build run -- --help 2>&1 | tail -20`

If the app does not support `--help`, just run `timeout 2 zig build run` and verify it launches without crashing.

- [ ] **Step 4: Update `docs/ARCHITECTURE.md` if needed**

The architecture doc says `src/ui/app.zig` is ~2,200 lines. If the cleanup reduces it significantly, update the description to mention component usage.

- [ ] **Step 5: Final commit**

```bash
git add docs/ARCHITECTURE.md
git commit -m "docs: update TUI architecture notes"
```

---

## Self-Review Checklist

- [ ] **Spec coverage:** Every design item (build fix, theme bridge, TextInput, CommandPalette, Modal, Toast, sub-agent panel, theme switching, dead code removal) has a task.
- [ ] **No placeholders:** Each step has code or exact commands.
- [ ] **Type consistency:** `TextInput`, `CommandPalette`, `Modal`, `Toast` field names match across tasks.
- [ ] **Test coverage:** Existing tests are preserved; new tests added for theme, toast, sub-agent, text input, palette fuzzy filter.
- [ ] **File paths:** All paths are relative to repo root.

## Known API Uncertainties

The exact ZigZag API may differ from the snippets above (e.g., `Modal` constructors, `CommandPalette.Kind`, `Toast.show` signature). The implementing agent must:

1. Read the relevant `zig-pkg/zigzag-*/src/components/*.zig` header.
2. Adjust call sites to match the actual API.
3. Re-run `zig build test` after each component integration.
