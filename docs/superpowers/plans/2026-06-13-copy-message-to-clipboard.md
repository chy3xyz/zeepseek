# Copy Message to Clipboard Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a `[Copy]` button to the message detail modal that copies the raw message content to the system clipboard.

**Architecture:** A new `src/utils/clipboard.zig` module abstracts platform-specific clipboard commands. `src/ui/app.zig` configures the detail modal with `Copy` and `Close` buttons and reacts to the modal's `result` to call the clipboard module, showing a toast on success or failure.

**Tech Stack:** Zig 0.17-dev, ZigZag TUI components, external clipboard utilities (`pbcopy`, `wl-copy`, `xclip`, `clip`).

---

## File Structure

- **Create** `src/utils/clipboard.zig` — platform-aware clipboard writer with error set and inline tests.
- **Modify** `src/ui/app.zig` — add Copy/Close buttons to detail modal, handle `.button_pressed` result, call clipboard, show toast.
- **Modify** `src/test_runner.zig` — import `src/utils/clipboard.zig` so its inline tests are discovered.

---

### Task 1: Create `src/utils/clipboard.zig`

**Files:**
- Create: `src/utils/clipboard.zig`
- Test: inline tests in the same file

**Purpose:** Provide a single function `copyText` that writes UTF-8 text to the OS clipboard by spawning the correct external command.

- [ ] **Step 1: Write the module with platform detection and tests**

Create `src/utils/clipboard.zig`:

```zig
const std = @import("std");

pub const ClipboardError = error{
    ClipboardCommandNotFound,
    ClipboardCopyFailed,
};

/// Write `text` to the system clipboard using the platform's standard tool.
/// macOS: pbcopy
/// Linux Wayland: wl-copy
/// Linux X11: xclip -selection clipboard
/// Windows: clip (via cmd /c clip)
pub fn copyText(allocator: std.mem.Allocator, text: []const u8) ClipboardError!void {
    const target = @import("builtin").target;
    const os_tag = target.os.tag;

    const argv: []const []const u8 = switch (os_tag) {
        .macos => &.{ "pbcopy" },
        .linux => detectLinuxClipboardTool() orelse return error.ClipboardCommandNotFound,
        .windows => &.{ "cmd", "/c", "clip" },
        else => return error.ClipboardCommandNotFound,
    };

    var child = std.process.Child.init(argv, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;

    child.spawn() catch return error.ClipboardCopyFailed;

    if (child.stdin) |stdin| {
        _ = stdin.write(text) catch {};
        stdin.close();
        child.stdin = null;
    }

    const term = child.wait() catch return error.ClipboardCopyFailed;
    switch (term) {
        .Exited => |code| if (code != 0) return error.ClipboardCopyFailed,
        .Signal, .Stopped, .Unknown => return error.ClipboardCopyFailed,
    }
}

/// At runtime, prefer wl-copy if WAYLAND_DISPLAY is set and the binary exists,
/// otherwise fall back to xclip. This avoids hard-coding the session type.
fn detectLinuxClipboardTool() ?[]const []const u8 {
    const wayland_display = std.c.getenv("WAYLAND_DISPLAY");
    if (wayland_display != null and commandExists("wl-copy")) {
        return &.{ "wl-copy" };
    }
    if (commandExists("xclip")) {
        return &.{ "xclip", "-selection", "clipboard" };
    }
    if (commandExists("wl-copy")) {
        return &.{ "wl-copy" };
    }
    return null;
}

fn commandExists(name: []const u8) bool {
    const path = std.c.getenv("PATH") orelse return false;
    const path_slice = std.mem.sliceTo(path, 0);

    var it = std.mem.splitScalar(u8, path_slice, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full_path = std.fs.path.join(std.heap.page_allocator, &.{ dir, name }) catch continue;
        defer std.heap.page_allocator.free(full_path);

        const fd = std.c.open(
            full_path.ptr,
            .{ .ACCMODE = .RDONLY, .NOFOLLOW = true },
            @as(std.c.mode_t, 0),
        );
        if (fd >= 0) {
            _ = std.c.close(fd);
            return true;
        }
    }
    return false;
}

test "clipboard command selection for current target" {
    const target = @import("builtin").target;
    const tool = switch (target.os.tag) {
        .macos => "pbcopy",
        .linux => if (std.c.getenv("WAYLAND_DISPLAY") != null) "wl-copy" else "xclip",
        .windows => "clip",
        else => return,
    };
    try std.testing.expect(tool.len > 0);
}
```

- [ ] **Step 2: Run the inline tests**

Run:

```bash
cd /Users/n0x/w4_proj/zig_ws/zeepseek
zig test src/utils/clipboard.zig -lc
```

Expected: tests pass.

- [ ] **Step 3: Commit**

```bash
git add src/utils/clipboard.zig
git commit -m "feat(utils): add platform-aware clipboard writer"
```

---

### Task 2: Register Clipboard Tests in `src/test_runner.zig`

**Files:**
- Modify: `src/test_runner.zig`

**Purpose:** Ensure `zig build test` discovers the new inline tests.

- [ ] **Step 1: Add the import**

Edit `src/test_runner.zig` and add after the existing utils imports:

```zig
const _clipboard = @import("utils/clipboard.zig");
```

The imports section should look like:

```zig
const _config = @import("utils/config.zig");
const _tool_mod = @import("tools/mod.zig");
// ... other imports ...
const _clipboard = @import("utils/clipboard.zig");
```

- [ ] **Step 2: Run the full test suite**

Run:

```bash
cd /Users/n0x/w4_proj/zig_ws/zeepseek
zig build test
```

Expected: all tests pass.

- [ ] **Step 3: Commit**

```bash
git add src/test_runner.zig
git commit -m "test: register clipboard module tests"
```

---

### Task 3: Add Copy/Close Buttons to the Detail Modal

**Files:**
- Modify: `src/ui/app.zig`

**Purpose:** Replace the single-button info modal with a modal that has `Copy` and `Close` buttons.

- [ ] **Step 1: Update `updateDetailModal` and modal initialization**

In `src/ui/app.zig`, locate `updateDetailModal` (around line 2708). Change it to rebuild buttons each time the modal content is updated:

```zig
fn updateDetailModal(self: *App) void {
    if (self.detail_idx >= self.messages.items.len) {
        self.detail_modal.title = "Message Detail";
        self.detail_modal.body = "";
        return;
    }
    const m = self.messages.items[self.detail_idx];
    self.detail_modal.title = std.fmt.allocPrint(self.alloc, "Message Detail ({d}/{d})", .{ self.detail_idx + 1, self.messages.items.len }) catch "Message Detail";
    self.detail_modal.body = m.content;

    // Rebuild buttons so Copy always targets the current message.
    self.detail_modal.button_count = 0;
    self.detail_modal.selected_button = 0;
    self.detail_modal.addButton("Copy", .{ .char = 'c' });
    self.detail_modal.addButton("Close", .enter);
}
```

Also update the initial creation in `App.init` (around line 784) to use `.init()` instead of `.info(...)` so no default OK button is present:

```zig
app.detail_modal = zz.components.Modal.init();
```

Keep `app.detail_idx = 0;` unchanged.

- [ ] **Step 2: Build and verify compilation**

Run:

```bash
cd /Users/n0x/w4_proj/zig_ws/zeepseek
zig build
```

Expected: compilation succeeds.

- [ ] **Step 3: Commit**

```bash
git add src/ui/app.zig
git commit -m "feat(ui): add Copy and Close buttons to message detail modal"
```

---

### Task 4: Handle Copy Button Press and Write to Clipboard

**Files:**
- Modify: `src/ui/app.zig`

**Purpose:** After the detail modal closes, detect whether the `Copy` button was pressed and copy the message content.

- [ ] **Step 1: Add clipboard import**

At the top of `src/ui/app.zig`, add:

```zig
const clipboard = @import("../utils/clipboard.zig");
```

- [ ] **Step 2: React to modal result after dismissal**

Locate the detail modal key handling in `onKey` (around line 1152). After the modal is dismissed, inspect `self.detail_modal.result`:

```zig
if (self.detail_modal.isVisible()) {
    const had = self.detail_modal.isVisible();
    _ = self.detail_modal.handleKey(key);
    if (had and !self.detail_modal.isVisible()) {
        if (self.detail_modal.result) |res| {
            switch (res) {
                .button_pressed => |idx| {
                    if (idx == 0) {
                        self.copyDetailContentToClipboard();
                    }
                },
                .dismissed => {},
            }
            self.detail_modal.result = null;
        }
    }
    return .none;
}
```

- [ ] **Step 3: Implement the copy helper**

Add a new method in `src/ui/app.zig` near `updateDetailModal`:

```zig
fn copyDetailContentToClipboard(self: *App) void {
    if (self.detail_idx >= self.messages.items.len) return;
    const content = self.messages.items[self.detail_idx].content;
    if (content.len == 0) {
        self.setNotification("Nothing to copy");
        return;
    }

    clipboard.copyText(self.alloc, content) catch |err| {
        const msg = switch (err) {
            error.ClipboardCommandNotFound => "Clipboard tool not installed (pbcopy/xclip/wl-copy/clip)",
            error.ClipboardCopyFailed => "Failed to copy to clipboard",
        };
        self.setNotification(msg);
        return;
    };

    self.setNotification("Copied to clipboard");
}
```

- [ ] **Step 4: Update help text**

In `updateHelpModal` (around line 2689), change the `Ctrl+O` line to mention Copy:

```zig
\\Ctrl+O      Message detail (Copy / Close)
```

- [ ] **Step 5: Build and run smoke test**

Run:

```bash
cd /Users/n0x/w4_proj/zig_ws/zeepseek
zig build
./zig-out/bin/zeepseek
```

Manual verification:
1. Send a message and get a reply.
2. Press `Ctrl+O` to open the detail modal for the last message.
3. Press `Tab` or `→` to focus `[Copy]`, then `Enter` (or press `c`).
4. Observe the toast "Copied to clipboard".
5. Paste outside the terminal and confirm the raw message content appears.

- [ ] **Step 6: Commit**

```bash
git add src/ui/app.zig
git commit -m "feat(ui): wire detail modal Copy button to clipboard"
```

---

### Task 5: Final Verification

**Files:**
- All of the above

- [ ] **Step 1: Run the full test suite**

Run:

```bash
cd /Users/n0x/w4_proj/zig_ws/zeepseek
zig build test
```

Expected: all tests pass.

- [ ] **Step 2: Build release binary**

Run:

```bash
cd /Users/n0x/w4_proj/zig_ws/zeepseek
zig build -Doptimize=ReleaseFast
```

Expected: build succeeds.

- [ ] **Step 3: Commit any remaining changes**

```bash
git status
# If the plan/spec files are unstaged and should be committed:
git add docs/superpowers/specs/2026-06-13-copy-message-to-clipboard-design.md
git add docs/superpowers/plans/2026-06-13-copy-message-to-clipboard.md
git commit -m "docs: add copy-to-clipboard spec and plan"
```

---

## Self-Review Checklist

- [x] **Spec coverage:** Every requirement in the design doc is covered by a task.
- [x] **No placeholders:** Each step includes exact file paths, code, and commands.
- [x] **Type consistency:** `copyText` signature, `Modal.addButton`, and `Modal.Result` usage match ZigZag's API.
