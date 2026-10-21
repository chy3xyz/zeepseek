# Install and run

You need the Zig 0.17 compiler. The binary has no runtime libraries to install.

```bash
zig build
zig build -Doptimize=ReleaseFast
zig build test
zig build run
```

`zig build` writes `zig-out/bin/zeepseek`. `ReleaseFast` is the build to keep. `zig build test` runs the tests that live in the source files. There is no `tests/` directory.

## API key

The program looks for a key in this order:

1. `/apikey` typed in the session
2. `DEEPSEEK_API_KEY`
3. `~/.zeepseek/apikey`, which `/apikey` creates

The window still opens with no key. A request then fails, and the error text is shown in the transcript. `/apikey` asks for the key with echo off.

`/provider` switches the API host. `/providers` lists the ones already configured. `/model` sets the model name, and `/models` lists names the program knows.

## Environment

| Variable | Effect |
|---|---|
| `DEEPSEEK_API_KEY` | Key used when `/apikey` has not been set |
| `ZEEPSEEK_NO_AUTO_RESTORE` | Set to anything and the last session is not reopened |
| `ZEEPSEEK_CACHE_MAX_HOT` | Hot cache entry limit |
| `ZEEPSEEK_CACHE_MAX_COLD` | Cold cache entry limit |
| `ZEEPSEEK_CACHE_TTL` | Cache lifetime, in seconds |
| `ZEEPSEEK_SEMANTIC_ENABLED` | `1` or `true` turns on similarity matching |
| `ZEEPSEEK_DEBUG_STREAM` | Prints stream lengths on stderr |
| `ZEEPSEEK_DEBUG_TOOLS` | Prints tool-call tracing on stderr |
