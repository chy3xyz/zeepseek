# Zeepseek

Zeepseek is a terminal client for the DeepSeek API. It is one static binary. You type in the bottom box, the model streams a reply, and the transcript is written under `~/.zeepseek/sessions/`.

It needs Zig 0.17. The interface is built on [ZigZag](https://github.com/chy3xyz/zigzag).

```bash
zig build -Doptimize=ReleaseFast
export DEEPSEEK_API_KEY=sk-...
./zig-out/bin/zeepseek
```

`Ctrl+C` quits. `/` at the start of an empty line opens the command list.

- [Install and run](01-start/)
- [Keys](01-start/keys.md)
- [Commands](01-start/commands.md)
- [Sessions](02-sessions/)
- [The screen](03-screen/)
- [HTTP](04-http/)
- [Layout of the code](05-inside/)
