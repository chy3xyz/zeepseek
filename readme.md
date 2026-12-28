# Zeepseek

Terminal client for the DeepSeek API. One static binary, Zig 0.17.

```bash
zig build -Doptimize=ReleaseFast
export DEEPSEEK_API_KEY=sk-...
./zig-out/bin/zeepseek
```

## Inline terminal shell (default)

Like `fx`, the default interface prints directly into your terminal's native scrollback instead of repainting a full-screen TUI — so scrolling, searching, and copy (including tmux) work normally.

- **Streaming + thinking**: replies stream token-by-token; reasoning (`thinking`) prints in dim gray in real time. Press `Esc` or `Ctrl+C` during streaming to interrupt.
- **Tools and permissions**: `ask`/`auto`/`full-access` permission modes (default `auto` uses permission rules + model safety review; `/permissions <mode>` switches). MCP tools from `mcp.json`, `toolbox` skills, and profile subagents work here too.
- **Editing**: `Enter` sends, `Alt+Enter` or `Ctrl+J` adds a line, `↑`/`↓` recall history, `Tab` completes `/` commands, `Ctrl+C` on empty prompt clears / double-press quits, `Ctrl+D` quits.
- **Slash commands**: `/help`, `/model`, `/think`, `/permissions`, `/swarm`, `/compact`, `/copy`, `/status`, `/doctor`, `/save`, `/load`, `/clear`, `/new`, `/apikey`, `/exit`.
- **Resume**: `zeepseek -c` (or `--continue`) resumes the latest session.
- Legacy full-screen TUI remains available as `zeepseek --tui`.

`/apikey <key>` stores a key in `~/.zeepseek/apikey` when the environment variable is unset. Inline sessions live in `~/.zeepseek/inline_sessions/`.

The manual is the `docs/` tree. `zdoc docs` builds it, and `zdoc` serves it while you edit.

```bash
zdoc docs --title Zeepseek
```

`zeepseek --serve [port]` listens on port 8787 instead of opening the terminal UI.

## Non-interactive `ask` (scripts and CI)

```bash
# Prints only the final answer on stdout when piped; progress on stderr
./zig-out/bin/zeepseek ask "explain this repository"

# Structured JSON output with token usage and tool calls
./zig-out/bin/zeepseek ask --json "summarize recent changes" | jq -r .final_output

# Continue the most recent saved ask session
./zig-out/bin/zeepseek ask --resume last "now add tests"
```

Exit codes: `0` success, `1` request failure or max steps exceeded, `2` usage error.

Permissions in `ask`:
- Read-only tools (`file_read`, `glob`, `grep`, `git_status`, `git_log`, `git_diff`, `web_search`, `web_scrape`) and ultra-safe shell commands (`ls`, `pwd`, `git status`, plain `echo`) run directly.
- In default `auto` mode, other actions are checked against optional rules in `~/.zeepseek/permissions.json` and then a model safety review (`reviewer` model, configurable via `ZEEPSEEK_REVIEW_MODEL`, checked twice with verbatim quote proof). Held actions return feedback to the agent rather than blocking.
- Use `--full-access` to allow all tool calls, `--ask` to only allow allowlisted read-only actions, or `--no-review` to disable model review.

## Project instructions and large tool results

- Zeepseek loads `~/.zeepseek/AGENTS.md` and workspace `AGENTS.md` files automatically. Nested subdirectory `AGENTS.md` files load once when a file tool first touches that directory.
- Tool outputs larger than 8 KiB are stored in `~/.zeepseek/tool_results/` with a preview and id; retrieve or search them via `read_tool_result`.

## Skills (`toolbox`), MCP, and subagents in `ask`

- **Skills (progressive disclosure)**: skills in `.zeepseek/skills`, `.claude/skills`, and `.agents/skills` (workspace or home) plus built-ins are listed by name and summary in a `toolbox` menu appended to the system prompt. The model fetches full `SKILL.md` instructions only when it needs them via the `toolbox` tool.
- **MCP servers**: configure servers in `~/.zeepseek/mcp.json` or `.zeepseek/mcp.json` using the standard format:
  ```json
  { "mcpServers": { "math": { "command": "python3", "args": ["-u", "server.py"], "env": {} } } }
  ```
  In `zeepseek ask`, their tools appear as `mcp__<server>__<tool>` (calls in `auto` mode pass safety review or permission rules).
- **Subagents**: `ask` exposes a `subagent` tool that runs a bounded subagent loop with a profile from `~/.zeepseek/agents/<name>/` (`profile.json` + `prompt.md`) or `.zeepseek/agents/<name>/`. Profiles restrict tools (`tools`, `*`, `!name`), tighten permission mode, and append or replace the system prompt.

## Multi-agent Swarm workflows

Zeepseek includes a deterministic workflow engine (`src/swarm/engine.zig`) for running parallel specialist agents plus a synthesis step, inspired by SwarmFlow:

- In chat, ask for a workflow or use `/swarm` to see built-in templates: `code-review`, `research`, `module-audit`, `feature-design`, `quick-scan`, `batch-audit` (comma-separated file list), and `verified-design` (multi-turn drafting + reviewer quality gate). Run one directly with e.g. `/swarm code-review src/cli` or ask in natural language (the model calls the `swarm` tool).
- Custom plans are JSON with `steps` of five kinds:
  - `"agent"` (`session` label enables multi-turn memory across steps, `session_max_messages` caps replayed history at clean user-turn boundaries; tool-call history is auto-sanitized to avoid API 400 errors) and `"parallel"` fan-out.
  - `"pipeline"` runs each item through ordered `stages` without a cross-item barrier (`{{item}}` = current item, `{{prev}}` = previous stage output).
  - `"verify"` runs parallel reviewers on `{{target}}` (expecting `VERDICT: PASS` / `VERDICT: FAIL`) and automatically revises via feedback up to `max_rework` rounds.
  - `"human"` pauses for your input in the interactive shell (answers are journaled for resume; non-interactive `ask` fails that step cleanly with guidance).
- **Interruptible**: press `Esc` or `Ctrl+C` during a Swarm run in the interactive shell to stop launching further tasks and cancel the workflow cleanly (in-flight calls finish first). Arrow keys do not trigger abort.
- **Resumable**: every step's result is written to `~/.zeepseek/swarm_runs/<run_id>/journal.jsonl`. Re-running with `run_id` (or `resume: true`) replays completed unchanged nodes from disk without calling the model.
- **Token budgets**: set `budget_tokens` to cap a run's token spend (tracked alongside session budgets). Runs that hit budget return the cause and `run_id` so you can resume later.
