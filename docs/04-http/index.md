# HTTP

`--serve` starts a small HTTP server instead of the terminal UI. The default port is 8787.

```bash
./zig-out/bin/zeepseek --serve
./zig-out/bin/zeepseek --serve 9000
```

It listens on `0.0.0.0`. A bad port number falls back to 8787.

| Request | Response |
|---|---|
| `GET /health` | Health JSON |
| `GET /sessions` | Saved sessions |
| `POST /chat` | One completion |
| anything else | 404 `{"error":"not found"}` |

Too many requests from the same bucket get 429. This server is not the TUI. ACP and the RLM entry points are in the tree and are not started from `main`.
