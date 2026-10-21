# Layout of the code

Inner layers do not import outer ones.

```text
utils → storage → net → dispatch → ui
```

| Directory | Role |
|---|---|
| `src/utils/` | Config, sandbox, tokenizer, errors. Imports nothing else in the tree |
| `src/storage/` | mmap store, sessions, journal, recovery |
| `src/net/` | HTTP, SSE, rate limit, circuit breaker |
| `src/dispatch/` | Cache lookup, then the API, then the stream. Context budget |
| `src/ui/` | The terminal UI. `app.zig` is the model |
| `src/cache/reasonix.zig` | Cache with LIRS eviction and three TTLs |
| `src/providers/` | Hosts: DeepSeek and others behind the same call |
| `src/tools/` | Shell, files, git, web, process |
| `src/skills/` | Skill manifests and install |
| `src/agent/` | Sub-agent scheduler |
| `src/rsi/` | Prompt and tool-order search used by `/rsi` |
| `src/workspace/side_git.zig` | Snapshot before a destructive tool |
| `src/serve_http.zig` | The `--serve` listener |
| `src/i18n/` | en, ja, zh-Hans, pt-BR |

A turn goes through the UI, then the dispatch loop. The loop checks the cache, calls the stream client, and the UI drains the reply on a timer. The stream thread does not allocate on the UI allocator. HTTP requests send `Accept-Encoding: identity`, so an error body is text rather than gzip bytes.

Tests are `test` blocks in the file they cover. `src/test_runner.zig` imports those files so `zig build test` sees them. A new file with tests needs a line there.

ZigZag is a path dependency on the sibling directory `../zigzag`, version 0.1.4. Do not replace that with an old tarball hash. Thresholds such as fold limits are checked with `comptime` blocks. If you change one, keep the order `fold_warn < fold_aggressive < fold_exit < fold_emergency`.
