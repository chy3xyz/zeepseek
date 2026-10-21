# Zeepseek

Terminal client for the DeepSeek API. One static binary, Zig 0.17.

```bash
zig build -Doptimize=ReleaseFast
export DEEPSEEK_API_KEY=sk-...
./zig-out/bin/zeepseek
```

`Ctrl+C` quits. `/apikey` stores a key in `~/.zeepseek/apikey` when the environment variable is unset. Sessions live in `~/.zeepseek/sessions/`.

The manual is the `docs/` tree. `zdoc docs` builds it, and `zdoc` serves it while you edit.

```bash
zdoc docs --title Zeepseek
```

`zeepseek --serve [port]` listens on port 8787 instead of opening the terminal UI.
