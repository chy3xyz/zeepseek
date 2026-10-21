# Copy Message Content to Clipboard

## Overview
Add the ability to copy the raw content of a chat message to the system clipboard from within the Zeepseek TUI.

## Motivation
Users often want to reuse the assistant's reply outside the terminal. A built-in copy action avoids manual selection in the terminal, which is unreliable with ANSI formatting and wrapped lines.

## Scope
- In-scope:
  - Copy the currently viewed message from the message detail modal.
  - Platform-aware clipboard writing (macOS, Linux X11/Wayland, Windows).
  - Visual feedback via toast notification.
- Out-of-scope:
  - Copying arbitrary selected text or partial messages.
  - Global "copy last assistant message" shortcut.
  - Reading from the clipboard.

## Design

### User Flow
1. User presses `Ctrl+O` (or `o` when input is empty) to open the message detail modal.
2. The modal shows the raw message content and two buttons at the bottom: `[Copy]` and `[Close]`.
3. User navigates buttons with `Tab` / `←` / `→` and presses `Enter`, or presses `Esc` to close.
4. If `[Copy]` is activated:
   - The modal closes.
   - The message's raw `content` is written to the system clipboard.
   - A toast notification appears: "Copied to clipboard".
5. If `[Close]` is activated or `Esc` is pressed, the modal closes without copying.

### Architecture
- **`src/utils/clipboard.zig`** (new): Platform abstraction for clipboard writes.
  - `pub fn copyText(allocator: std.mem.Allocator, text: []const u8) !void`
  - Detects host OS at runtime via `@import("builtin").target.os.tag`.
  - Spawns the appropriate external command and pipes `text` to its stdin.
  - Returns a narrow error set (`ClipboardError`) for callers to map to user-facing messages.
- **`src/ui/app.zig`** (modified):
  - `detail_modal` is created with two buttons: "Copy" and "Close".
  - After the modal is dismissed, inspect `detail_modal.result`.
  - If `.button_pressed == 0` (Copy), call `clipboard.copyText` with the current message content and push a toast on success or failure.
  - If `.button_pressed == 1` or `.dismissed`, do nothing.

### Platform Mapping
| OS / Environment | Command | Notes |
|---|---|---|
| macOS | `pbcopy` | Built-in. |
| Linux Wayland | `wl-copy` | Requires `wl-clipboard` package. |
| Linux X11 | `xclip -selection clipboard` | Requires `xclip` package. |
| Windows | `clip` | Built-in `cmd /c clip`. |

If the command is missing, the function returns `error.ClipboardCommandNotFound` and the UI shows "Clipboard tool not installed (pbcopy/xclip/wl-copy/clip)".

### Error Handling
- External command fails: toast "Failed to copy to clipboard".
- Command not found: toast with platform-specific hint.
- Empty content: still attempt copy; most clipboard tools handle empty input gracefully.

### Testing
- Unit test `clipboard.zig`:
  - Verify the correct command string is selected for the current target OS.
  - Verify error mapping for missing commands (mocked by passing a non-existent executable path in a test-only helper).
- Integration:
  - Manual verification: open detail modal, press Copy, paste outside the terminal.

## UI/UX Notes
- Buttons follow ZigZag Modal's existing button rendering and focus styles.
- The detail modal title remains "Message Detail (N/M)".
- Copy uses the raw `ChatMsg.content`, not the ANSI-rendered markdown, to avoid pasting escape sequences.

## Open Questions
None. Design approved by user.
