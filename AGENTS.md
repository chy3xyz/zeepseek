# Zeepseek — Agent Guide

Zeepseek is a minimal, high-performance terminal AI client for the DeepSeek API, written in **Zig**. It is a TUI (terminal UI) application built on the **ZigZag Elm Architecture** framework (Model-Update-View). It produces a single static binary with no runtime dependencies.

---

## Technology Stack

| Component | Details |
|-----------|---------|
| Language | Zig (minimum version **0.17.0**) |
| Build System | Native `zig build` (`build.zig` + `build.zig.zon`) |
| TUI Framework | [ZigZag](https://github.com/chy3xyz/zigzag) (Elm Architecture) |
| Terminal Library | [libvaxis](https://github.com/rockorager/libvaxis) (declared as dependency) |
| C Interop | `translateC` on `src/zeepseek_c.h` (dirent, sandbox, socket, stat, unistd, stdio) |
| Target | Single static binary; cross-platform (macOS, Linux, Windows) |

### External Dependencies

Declared in `build.zig.zon`:
- `zigzag` — Elm Architecture TUI framework
- `vaxis` — Terminal UI primitives

These are fetched automatically by the Zig package manager on first build.

---

## Build and Run Commands

```bash
# Debug build
zig build

# Optimized release binary (recommended)
zig build -Doptimize=ReleaseFast

# Run the TUI directly
zig build run

# Run all unit tests
zig build test

# The executable artifact is installed to:
./zig-out/bin/zeepseek
```

---

## Architecture Overview

The codebase follows a **five-layer architecture** (inner layers do not depend on outer layers):

```
Utils ──────────────────────────────────────────────► UI
  │                                                       ▲
  │                                                       │
 Storage ────────► Network ─────► Dispatch ───────────────┘
```

| Layer | Directory | Responsibility |
|-------|-----------|----------------|
| **Utils** | `src/utils/` | Config, tokenizer, sandbox, validation, error definitions, notifications |
| **Storage** | `src/storage/` | mmap-based KV store (TurboDB), WAL, crash recovery, migrations, session manager |
| **Network** | `src/net/` | HTTP client, SSE parsing, rate limiter, circuit breaker, streaming client |
| **Dispatch** | `src/dispatch/` | Cache-first agent loop, context folding/compaction |
| **UI** | `src/ui/` | ZigZag Elm Architecture TUI rendering |

### Data Flow

```
User Input → UI (onKey) → dispatch (cache_first_loop) →
  cache (reasonix) → network (stream_client) → SSE stream →
  dispatch (pollStream) → UI (onStreamContent) → Terminal
```

### Module Inventory

| Directory | Key Files | Purpose |
|-----------|-----------|---------|
| `src/ui/` | `app.zig` (2359 LOC), `layout.zig`, `chat_panel.zig`, `input_area.zig`, `command_palette.zig`, `markdown.zig`, `theme.zig` | Full TUI implementation |
| `src/net/` | `stream_client.zig`, `http_client.zig`, `deepseek_client.zig`, `sse_parser.zig`, `sse.zig`, `rate_limiter.zig`, `circuit_breaker.zig` | API communication, streaming, resilience |
| `src/cache/` | `reasonix.zig` | Semantic cache with LIRS eviction, 3-tier TTL, similarity matching |
| `src/dispatch/` | `cache_first_loop.zig`, `context_manager.zig` | Orchestrates cache → API → stream, context budget tracking |
| `src/storage/` | `store.zig`, `mmap_store.zig`, `session_manager.zig`, `recovery.zig`, `migrations.zig`, `keyspace.zig` | Persistent storage |
| `src/agent/` | `subagent.zig`, `sub_worker.zig` | Multi-agent scheduler with state machine |
| `src/providers/` | `mod.zig`, `manager.zig`, `models.zig` | LLM provider abstraction (DeepSeek, OpenAI, Ollama, Groq, vLLM, etc.) |
| `src/tools/` | `shell.zig`, `file.zig`, `git.zig`, `web.zig`, `process.zig`, `mod.zig` | Tool execution for the LLM |
| `src/skills/` | `manifest.zig`, `registry.zig`, `installer.zig`, `builtin.zig`, `skill.zig` | Skill system with YAML/JSON manifest parsing |
| `src/i18n/` | `manager.zig`, `strings.zig` | Internationalization (en, ja, zh-Hans, pt-BR) |
| `src/utils/` | `config.zig`, `sandbox.zig`, `tokenizer.zig`, `validation.zig`, `error.zig`, `exec_policy.zig`, `idle_optimizer.zig`, `notifications.zig`, `dangerous.zig`, `dangerous_patterns.zig`, `tool_registry.zig` | Shared infrastructure |
| `src/acp/` | `mod.zig`, `zed_adapter.zig` | ACP / Zed adapter |
| `src/rlm/` | `mod.zig` | RLM session management |
| `src/workspace/` | `side_git.zig` | Lightweight workspace snapshot system using git |
| `src/` | `serve_http.zig` | Optional embedded HTTP server |

---

## Code Style Guidelines

### Naming Conventions

| Construct | Convention | Example |
|-----------|------------|---------|
| Source files | `snake_case.zig` | `cache_first_loop.zig` |
| Structs / Enums / Unions | `PascalCase` | `CacheFirstLoop`, `SubAgentState` |
| Functions / Methods | `camelCase` | `streamMessage`, `initWithLocaleName` |
| Module-level constants | `PascalCase` or `UPPERCASE` short abbreviations | `Pal.fg`, `R`, `B` (ANSI codes) |
| Local variables | `snake_case` | `start_idx`, `code_lang` |
| Error sets | `PascalCase` ending in `Error` | `ZeepError`, `ReasonixError` |

### Documentation Style

- **Module-level docs** use `//!` at the top of the file.
- **Item-level docs** use `///` (used sparingly; most logic is self-documenting).
- **Section dividers** in large files use ASCII art lines of `═` or `─` with comments.

Example from `src/ui/app.zig`:
```zig
//! Zeepseek TUI — ZigZag Elm Architecture
//!
//! New main entry point using ZigZag's Model-Update-View pattern.

// ═══════════════════════════════════════════════════════════════════════
// ANSI helpers — Zenburn Noir palette
// ═══════════════════════════════════════════════════════════════════════
```

### Imports

- Every `.zig` file starts with `@import("std")`.
- C bindings are imported as `@import("c")` (produced by `translateC`).
- ZigZag is imported as `@import("zigzag")`.
- Cross-directory imports use relative paths: `@import("../utils/config.zig")`.
- `mod.zig` files re-export public members of their submodules.

### Memory Management

- **Arena allocators** are preferred for long-lived objects (e.g., `Store`, `Sandbox`, `ExecPolicy`).
- **General-purpose allocators** (`std.mem.Allocator`) are passed explicitly into structs.
- **errdefer** is used aggressively to free temporary resources on error paths.
- `std.ArrayList` is the primary growable buffer type.

### Error Handling

- A central `ZeepError` error set lives in `src/utils/error.zig`.
- Functions return error unions (`!T`) rather than result structs.
- `formatError` in `src/utils/error.zig` provides human-readable mappings.

### Compile-Time Validation

`comptime` blocks validate configuration thresholds to fail the build immediately if constants are inconsistent:

```zig
comptime {
    const cfg = CacheConfig{};
    if (cfg.fold_threshold >= cfg.fold_aggressive_threshold) {
        @compileError("fold_threshold must be < fold_aggressive_threshold");
    }
}
```

---

## Testing Instructions

### Test Organization

- **There are no tests in `tests/`** — that directory is empty.
- All tests are **inline** inside the source files they validate, using `test "description" { ... }`.
- `src/test_runner.zig` registers every module inside its `test { ... }` block via `_ = @import("...");` so that `zig build test` discovers them.
- `build.zig` sets `test_run.stdio = .inherit` for the test step — do NOT revert to `.zig_test`: Zig 0.17.1's maker `--listen=-` IPC mode deadlocks (`__ulock_wait2`) when running ~500 tests.

### Adding New Tests

When you create a new module with tests, register it inside the `test { ... }` block in `src/test_runner.zig`:

```zig
test {
    _ = @import("path/to/my_module.zig");
}
```

**IMPORTANT**: A top-level `const _x = @import(...)` outside `test` blocks is lazily ignored by Zig and does NOT run that file's tests (previously this hid stale tests and real bugs). Also do NOT change `test_run.stdio = .inherit` in `build.zig` back to `.zig_test` — maker's `--listen=-` IPC server mode deadlocks with this test graph in Zig 0.17.1.

### Test Patterns

Use `std.testing.allocator` for allocations in tests:
```zig
test "my feature" {
    const alloc = std.testing.allocator;
    var obj = try MyStruct.init(alloc);
    defer obj.deinit();
    try std.testing.expectEqual(@as(usize, 3), obj.count());
}
```

---

## Configuration and Runtime Behavior

### API Key Resolution

The DeepSeek API key is resolved in this order:
1. `/apikey <key>` command within the running session
2. `DEEPSEEK_API_KEY` environment variable
3. `~/.zeepseek/apikey` file (created automatically by `/apikey`)

### Runtime Data Directories

| Data | Location |
|------|----------|
| Session files | `~/.zeepseek/sessions/` |
| Non-interactive `ask` sessions | `~/.zeepseek/ask_sessions/` |
| Offloaded large tool results | `~/.zeepseek/tool_results/` (`<id>.txt`) |
| Optional permission rules file | `~/.zeepseek/permissions.json` (`{"rules":[{"tool","pattern","mode"}]}`) |
| User-level instructions / agent profiles | `~/.zeepseek/AGENTS.md`, `~/.zeepseek/agents/<name>/` |
| KV store data | `.zeepseek_data/` (relative to CWD) or configurable via `StoreOptions` |

### Environment Variables

| Variable | Effect |
|----------|--------|
| `DEEPSEEK_API_KEY` | Default API key |
| `ZEEPSEEK_ENDPOINT` | Override base endpoint for `ask` and safety reviewer (useful for custom proxies/tests) |
| `ZEEPSEEK_REVIEW_MODEL` | Model used by the `auto`-mode safety reviewer (default `deepseek-chat`) |
| `ZEEPSEEK_CACHE_MAX_HOT` | Hot cache entry limit |
| `ZEEPSEEK_CACHE_MAX_COLD` | Cold cache entry limit |
| `ZEEPSEEK_CACHE_TTL` | Default cache TTL in seconds |
| `ZEEPSEEK_SEMANTIC_ENABLED` | Enable semantic cache (`1` or `true`) |

---

## Security Considerations

### Sandbox System (`src/utils/sandbox.zig`)

- **Platform-specific policies**: Seatbelt (macOS), Landlock (Linux), Job Objects (Windows).
- Restricted shell operators are hard-coded: `&&`, `||`, `;`, `| sh`, `eval`, `sudo`, `mkfs`, `dd if=`, etc.
- Dangerous command patterns are rejected before execution.

### Approval Modes (`src/utils/exec_policy.zig`)

Each tool class has an `ApprovalMode`:
- `auto_allow` — execute immediately
- `auto_deny` — reject immediately
- `prompt` — require user confirmation (UI prompt)

Defaults:
| Tool Class | Default Mode |
|------------|--------------|
| `shell` | `prompt` |
| `file_read`, `glob`, `grep` | `auto_allow` |
| `file_write`, `file_edit` | `prompt` |
| `git_commit` | `prompt` |

### SideGit (`src/workspace/side_git.zig`)

Before destructive tool operations, the workspace is snapshotted in a hidden git repository (if git is available). This enables rollback if a tool call corrupts the workspace.

---

## Multi-Agent Swarm (SwarmFlow-style)

Deterministic multi-agent orchestration (inspired by jiuwenswarm SwarmFlow: control flow stays in code, not ad-hoc agent messaging):

- `swarm` tool (available in both inline shell and `zeepseek ask`): accepts `template` + `vars` OR a custom `plan` JSON (`{name, budget_tokens, max_concurrency, steps:[...]}`), plus optional `budget_tokens`, `run_id`, `resume`.
- Step kinds (5):
  - `agent`: `{kind, id, title?, prompt, session?, session_max_messages?}`. With `session` (non-empty label), multi-turn history is shared across steps with the same label (per-`SessionSlot` mutex: same label serializes, different labels run concurrently). History passes via `TaskSpec.history` → `profile_runner` `RunOptions.history_in`, sanitized & trimmed by `profile_runner.sanitizeAndTrimHistory` (drops orphan `tool` messages and incomplete `tool_calls` groups so APIs never return 400; when `session_max_messages` > 0 trims to last N messages aligned to a `user` boundary), returned via `TaskOutcome.history`, and persisted in journal.
  - `parallel`: `{kind, title, compact?, tasks:[{id, prompt, model?, profile?, session?, session_max_messages?}]}` (1..32 tasks). Bounded threads (`max_concurrency` 1..16); a failing task is isolated (`compact` default omits failures) and never cancels siblings.
  - `pipeline`: `{kind, title, items:[str] (1..32), stages:[{id, prompt, model?, profile?}] (1..8), compact?}` — item-major fan-out with NO barrier between stages: each item independently flows through all stages while sibling items are still on earlier stages. Stage prompts use `{{item}}` (current item), `{{prev}}` (prior stage output; first stage = prior step deliverable), `{{results}}` (prior step deliverable). Item failure only drops that item (step fails only if ALL items fail or budget/stop gate trips).
  - `verify`: `{kind, title, prompt (rubric), target? (default "{{prev}}"), reviewers:[{id, prompt}] (1..16), threshold? (0..1, default 1.0), max_rework? (0..5, default 2), strict? (default false), revise_prompt?, revise_model?, model?}` — parallel reviewers review `{{target}}` and end with `VERDICT: PASS` / `VERDICT: FAIL` (or return JSON `{"verdict":"pass"}`). A pass requires `pass_fraction >= threshold` AND zero failed/undecided reviewers (missing verdict or reviewer error never counts as pass). On fail, a reviser call (model `revise_model` or step model) uses `{{goal}}`/`{{draft}}`/`{{feedback}}` (or default prompt) to revise `draft`, bounded by `max_rework`. After `max_rework` without passing: fails if `strict` else returns best draft.
  - `human`: `{kind, id, title?, prompt}` — interactive HITL step; substitutes `{{prev}}`, asks via `RunOptions.human_handler` (wired in interactive shell via `shell.interactiveHumanPrompt` + `swarm_bridge.setHumanPromptFn`), and journals the answer. In non-interactive mode (`ask` / `human_handler == null`) fails cleanly with an explanatory error. Prompts across all kinds support `{{results}}` / `{{prev}}` for prior step deliverable. Only the final step's deliverable (`final_output`) is returned to the caller.
- Journal & resume: each run writes `~/.zeepseek/swarm_runs/<run_id>/journal.jsonl`. Node cache keys are deterministic plan positions (`s<step>:<id>`, `s<step>:p<i>:<task_id>`, `s<step>:pipe<item>:st<stage>`, `s<step>:v<round>:r<idx>:<rev_id>`, `s<step>:h:<id>`) + input hash `sig` (after substitution; session turns also bind history hash and item index/hash). `Journal` file/map access is serialized via `ExecCtx.journal_mutex` when worker threads (pipeline) write; main-thread steps access it after thread joins. On resume with the same `run_id`, cached nodes (including human answers and session history) replay without new model calls.
- Interrupt & HITL plumbing (`swarm_bridge.zig`): interactive shell (`makeShellHooks` → `setHumanPromptFn`) enables a stack-scoped `InterruptMonitor` thread polling stdin for Esc / Ctrl+C (lone Esc vs arrow-key escape sequences distinguished via 25ms follow-up poll). It pauses whenever `human_active` is set (so it never steals keys from `interactiveHumanPrompt`) and sets `RunOptions.stop_flag` on cancel. User interrupts return a tool message explicitly instructing the model NOT to auto-retry the swarm. Human handler is only attached when stdin is a TTY (`tcgetattr` check), so piped `zeepseek` runs fail `human` steps cleanly as non-interactive. `session_ledger` is a process-lifetime `BudgetLedger` accumulating swarm tokens across runs in the same session; optional env `ZEEPSEEK_SWARM_SESSION_BUDGET` caps total session tokens. Journal file/map access from parallel pipeline workers is serialized via `ExecCtx.journal_mutex`.
- Two-level budgets: session (`BudgetLedger`) and workflow (`budget_tokens`) ledgers checked at call entry; already-paid finished calls are still journaled and charged. Budget exhaustion returns top token-consuming phases and the `run_id` for resume.
- Built-in templates (7): `code-review`, `research`, `module-audit`, `feature-design`, `quick-scan` (`scope`/`topic`), `batch-audit` (`scope` = comma-separated file list → `pipeline` + synthesis), `verified-design` (`topic` → session `agent` + 3-reviewer `verify` gate).
- Inline shell slash command: `/swarm` lists templates; `/swarm <template> <scope-or-topic>` runs a template directly and prints the deliverable into scrollback. Type-ahead keys typed during streaming are queued (`Shell.queued_keys`) rather than dropped. Progress lines go to stderr so `ask --json` stdout remains pure JSON.

## Key Commands Inside the App

### Default Inline Shell (`zeepseek`)

The default `zeepseek` invocation opens an inline scrollback shell (fx-style): conversation, thinking (dim/gray), and tool calls print directly into native terminal scrollback without full-screen redraws. Keys: `Enter` submit, `Alt+Enter`/`Ctrl+J` continuation line, `↑`/`↓` history, `Tab` complete slash command, `Esc`/`Ctrl+C` during streaming aborts the stream, `Ctrl+D` exits.

Slash commands: `/help`, `/model [name]`, `/think`, `/permissions [ask|auto|full-access]`, `/compact`, `/copy`, `/status`, `/doctor`, `/save [name]`, `/load [name|last]` (sessions in `~/.zeepseek/inline_sessions/`), `/clear`, `/new`, `/apikey <key>`, `/exit` (`/quit`). Flag `-c`/`--continue` resumes latest session. When stdin is not a TTY, `zeepseek` reads a prompt from stdin and runs non-interactively.

### Legacy Full-screen TUI (`zeepseek --tui`)

Slash commands available in the legacy TUI (fallback only):

| Command | Description |
|---------|-------------|
| `/model <name>` | Switch LLM model |
| `/apikey <key>` | Set API key persistently |
| `/clear` | Clear conversation |
| `/compact` | Summarize old messages to reduce token usage |
| `/save` | Save current session to disk |
| `/load` | Load a saved session |
| `/sessions` | Browse and reload a saved session by id |
| `/status` | Show context usage and budget |
| `/new` | Start a fresh session |

### Non-interactive CLI (`zeepseek ask`)

`src/main.zig` dispatches `zeepseek ask [flags] <prompt>` to `src/cli/ask.zig` (non-streaming chat completions with OpenAI-compatible `tools`, `tool_choice:"auto"`). `src/cli_bridge.zig` bridges tools, `read_tool_result` result offloading, and model safety review into `ask`.

Additional tools wired into `ask` via `cli_bridge.installAskCapabilities` (TUI does NOT auto-spawn MCP servers on launch):
- **`toolbox`**: skills discovered from `<cwd>` and `~` under `.zeepseek/skills`, `.claude/skills`, `.agents/skills` (plus builtin skills), with progressive disclosure (only name + summary in the cached menu appended to system prompt; full `SKILL.md` instructions fetched on demand via `toolbox` `open`/`search`). Skill frontmatter `name`/`description` parsed from standard `SKILL.md`.
- **MCP tools (`mcp__<server>__<tool>`)**: loaded from `~/.zeepseek/mcp.json` and `<cwd>/.zeepseek/mcp.json` (Claude-Desktop `mcpServers` format with `command`/`args`/`env`, project overrides user). Each server runs as an NDJSON stdio subprocess via `src/mcp/manager.zig` + `src/mcp/stdio_transport.zig`. External tool names sanitize non-`[a-zA-Z0-9_-]` chars and map back to original MCP tool names. Failing servers are skipped and listed in `serverStatuses` without aborting startup. In `auto` mode MCP tool calls go through safety review (or allow rules).
- **`subagent`**: delegates a task to a profile-scoped subagent via `src/agent/profile_runner.zig` (`profiles.find` looks up `~/.zeepseek/agents/<name>` then `.zeepseek/agents/<name>` then builtin `main`/`agent`). Subagent tool schemas are filtered by `profile.tools` (`*` / `!name`), permission mode is only tightened (never loosened relative to parent), prompts use `append` or `replace`, nesting is capped at 2 levels. In `auto` mode spawning a `subagent` passes through safety review.


- Prompt from arguments (after `--` for leading dashes) or stdin when omitted.
- Flags: `--json`, `--quiet`, `--no-save`, `--resume <id|last>`, `--model <m>`, `--endpoint <url>`, `--system <text>`, `--permission-mode ask|auto|full-access` (`--ask`/`--auto`/`--full-access`), `--no-review`, `--max-steps <n>`, `--max-tokens <n>`.
- Exit codes: `0` success, `1` request failure / max-steps exceeded / missing API key, `2` usage error, `130`/`143` signals.
- Permissions: read-only tools run automatically; other tools need `--full-access`, OR in default `auto` mode pass `permission_rules` (`~/.zeepseek/permissions.json`) and `action_reviewer` model review (quote proof + second confirmation; held actions return feedback to the model instead of blocking).

### Project `AGENTS.md` and Large Tool Results (TUI)

- `src/utils/project_instructions.zig` loads `~/.zeepseek/AGENTS.md` and workspace `AGENTS.md` files into the system prompt once (cached, prefix-stable for prompt caching). Nested subdirectory `AGENTS.md` files are loaded once on first file-tool access and appended to that tool result (not mutating the system prompt prefix).
- `src/tools/tool_result_store.zig` offloads tool outputs >8 KiB to `~/.zeepseek/tool_results/` (preview + handle in context) and serves the `read_tool_result` tool (`id`, `query`, `offset`, `limit`; ids validated `[a-zA-Z0-9_-]`).

---

## File Reference

| File | Role |
|------|------|
| `build.zig` | Build definition — executable, test runner, module graph |
| `build.zig.zon` | Package manifest — dependency URLs and hashes |
| `src/zeepseek_c.h` | C header for `translateC` (POSIX + sandbox APIs) |
| `src/test_runner.zig` | Aggregates all inline tests for `zig build test` |
| `src/main.zig` | Process entry point — default starts inline shell; dispatches `ask`, `--tui`, `--serve` |
| `src/ui/app.zig` | Legacy full-screen TUI (fallback via `zeepseek --tui` only) |
| `src/cli/shell.zig` | **Default interactive UI** — fx-style inline scrollback shell |
| `src/cli/chat_stream.zig` | Streaming SSE client with `tools` enabled (`streamChat`, `SseAccumulator`) |
| `src/cli/line_editor.zig` | Raw-mode single-line editor + `RawMode` termios guard |
| `src/swarm/journal.zig` | Swarm WAL replay cache (`Journal`, JSONL) + two-level `BudgetGuard`/`BudgetLedger` with phase token stats |
| `src/swarm/engine.zig` | Deterministic multi-agent workflow engine (`agent`/`parallel`/`pipeline`/`verify`/`human` steps, sessions, failure isolation, budget gates, resume cache) |
| `src/swarm/templates.zig` | Built-in workflow plan templates (5 classic + `batch-audit` + `verified-design`) and `validatePlanShape` |
| `src/swarm_bridge.zig` | Connects `engine` workers to `profile_runner`, exposes `swarm` tool |
| `src/cli/ask.zig` + `src/cli_bridge.zig` | Non-interactive agent loop and bridges to tools/reviewer |
| `src/utils/project_instructions.zig`, `src/utils/permission_rules.zig`, `src/utils/action_reviewer.zig` | Project AGENTS.md loading, permission rule engine, model safety review |
| `src/utils/toolbox.zig` | Prompt-cache-friendly on-demand capability menu (`open`/`search`) |
| `src/agent/profiles.zig` | Declarative agent profiles (`profile.json` + `prompt.md`) |
| `src/mcp/client.zig` + `src/mcp/stdio_transport.zig` | MCP JSON-RPC 2.0 client (NDJSON stdio) and child-process transport |
| `readme.md` | Human-facing quick-start guide |
| `docs/ARCHITECTURE.md` | High-level architecture diagram and layer descriptions |

---

## Notes for Agents

- **Do not assume a `tests/` directory** exists for new tests. Put inline tests in the source file and register the import in `src/test_runner.zig`.
- **Do not change `build.zig.zon` hashes** unless you have verified the new tarball hash with the Zig package manager.
- **Respect the layer boundaries**: `utils` imports nothing; `storage` only imports `utils`; `net` imports `utils` and `storage`; `dispatch` imports everything below it; `ui` imports all lower layers.
- **Config thresholds** are validated at `comptime` in multiple modules. If you change one threshold, ensure the ordering invariants (e.g., `fold_warn < fold_aggressive < fold_exit < fold_emergency`) are preserved everywhere.
- **The TUI uses a custom Zenburn Noir palette** with 24-bit truecolor ANSI codes. Any new UI rendering should respect the `Pal` constants in `src/ui/app.zig` or `src/ui/theme.zig`.
