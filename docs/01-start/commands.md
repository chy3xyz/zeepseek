---
order: 3
---

# Commands

Type the command in the composer, or pick it from `Ctrl+P`. A command with no extra text can be `/name`. Arguments come after a space.

| Command | What it does |
|---|---|
| `/help` | Help modal |
| `/apikey`, `/key` | Store the API key |
| `/model <name>` | Model for the next request |
| `/models` | Names the program knows |
| `/provider` | Switch host and set its key |
| `/providers` | List configured hosts |
| `/new` | Rotate to an empty session |
| `/clear` | Same as `/new`: the old file stays on disk |
| `/save` | Write the session now |
| `/load` | Load a session file |
| `/sessions` | Pick a saved session |
| `/compact` | Ask the model to summarize older turns, when a key is set |
| `/status` | Process status |
| `/context` | Token counts for this conversation |
| `/workspace` | Current working directory |
| `/note` | Save or list notes |
| `/memory` | Save or list agent memory |
| `/skills` | Installed skills |
| `/subagents <goal>` | One completion for that goal, off the UI thread |
| `/rsi` | One self-improvement step. It runs after a failed assistant turn, and does nothing useful before that |
| `/think` | Show or hide reasoning |
| `/tools` | Show or hide tool rows |
| `/theme` | Prompt for a theme name |
| `/sandbox` | Sandbox status |
| `/doctor` | Build, config, network, storage, and sandbox checks |
| `/top`, `/bottom` | Scroll the transcript |
| `/exit` | Quit |

`/compact` keeps the recent exchange and replaces what came before with a short summary. `/rsi` edits prompts and tool order for the next try. It does not change model weights.
