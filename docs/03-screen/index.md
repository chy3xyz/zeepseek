# The screen

The window is three columns when it is wide enough, plus a one-line header and a one-line footer.

The header is the name `zeepseek` and the local time. The footer is the session token count, the phase (`空闲`, `生成中`, or `等待密钥`), and a short key hint. The count is tokens in plus tokens out. There is no price.

| Width | Left column | Right column |
|---|---|---|
| 120 and up | 22 columns | 24 columns |
| 100 to 119 | 16 columns | 24 columns |
| 80 to 99 | hidden | 24 columns |
| under 80 | hidden | hidden |

`Ctrl+B` hides the left column even when the window is wide.

The left column is titled FLEET. Each sub-agent is one row: a status mark and the role name. An empty fleet says `空闲`, then WORK and the session id. The bottom row is `«`.

The right column is MODEL, TOKENS, and RSI. TOKENS is the amount used, the turn number, a five-block context meter, and the cache hit rate. RSI is the task kind guessed from the last user message (`code`, `writing`, or `general`), the harness version, `idle` / `ready` / `live`, and the fuse, which stays `hold`.

The center column is the transcript. Above the composer, when there is room, three lines of braille draw a whale. The composer is a rounded box. Its border is cyan while you are typing, and dim while the palette is open. The empty state is the word `zeepseek`, a one-line hint, `▸ 新会话`, and `/sessions`. It sits in the middle of the transcript, not at the top.

Your lines start with `▎` in dark blue, and the text is the same blue, bold, so it stays readable on a white terminal. Replies start with `◆`. System lines start with `·`, tool lines with `▸`. A streaming reply keeps a spinner on the mark line and a `▍` at the end of the text.

The last row and the last column of the terminal are left blank for an input method.
