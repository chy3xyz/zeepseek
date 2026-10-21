---
order: 2
---

# Keys

`Enter` sends the composer. `Shift+Enter`, `Ctrl+Enter`, and `Alt+Enter` insert a newline. The box grows to two lines after the first newline, and stays one line until then.

`/` on an empty composer opens the command palette. `?` or `F1` on an empty composer opens the help modal. `Esc` closes a modal, the palette, or search.

| Key | Action |
|---|---|
| `Ctrl+C` | Quit |
| `Ctrl+P` | Command palette |
| `Ctrl+F` | Search the transcript. `Enter` jumps to the first hit |
| `Ctrl+B` | Hide or show the left column |
| `Ctrl+S` | Sub-agent overlay |
| `Ctrl+O` | Open the last message. Left and right move between messages. Copy is a button in that modal |
| `Ctrl+N` | Show or hide reasoning text |
| `Ctrl+T` | Next color theme |
| `PageUp` / `PageDown` | Move the transcript by six lines. Works while the composer has text |
| `Ctrl+Up` / `Ctrl+Down` | Move the transcript by one line |
| `Up` / `Down` | Same, but only when the composer is empty. Up goes to older lines |
| `Home` / `End` | Top or bottom of the transcript when the composer is empty. With `Ctrl`, the same while you are typing |
| Wheel | Two lines. `Shift` and the wheel is eight lines |

The transcript eases toward the line you asked for. It does not jump on the same frame. When you reach the bottom, new tokens follow again.

A Chinese input method draws under the hardware cursor. The frame leaves the last row and the last column empty so that drawing does not scroll the window.
