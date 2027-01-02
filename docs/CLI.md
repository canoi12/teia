# CLI, Scripting & MCP

## Terminal Chat (`teia chat` & `teia ask`)

```sh
teia chat                                # conversation; -c resumes the last one in this directory
teia chat --session 12                   # open conversation #12 (wins over -c; refuses bots/other agents)
teia chat -m openrouter/vendor/model     # choose provider and model
teia ask "..."                           # a single question; --edit approves edits (not shell-capable delegations), --read-only forbids edits and commands
```

`teia ask` also takes `-m`, `--effort`, and:

- `--stdin` — reads the question from standard input instead of the arguments.
- `--session <id>` — continues an earlier conversation.
- `--max-steps n` — the step limit of this run (0 to 1000; `0` removes it).
- `--json` — prints one JSON object per line: `init` (with `session_id`), the tool calls, errors, retries and usage,
  and at the end `result`.
- `--json --approvals` — the program that started it answers the approvals. Standard input takes one JSON object per
  line: `{"prompt": "..."}` first, then `{"id": n, "allow": true}` for each `approval` event (`"unlimited": true`
  lifts the step limit when that is the question). When input ends, the answer is no.

`teia --version` prints the version and where the runtime is.

### Terminal UI & Controls

By default, `teia chat` runs an interactive terminal UI when standard input and output are TTYs:
it streams responses above a status line (model, effort, directory, git branch when in a repository, context usage, and session cost
when reported), shows active tools with a spinner and elapsed time (and active workers in the status bar and below running tools), and keeps a prompt input history across sessions (`Up` / `Down`).
Background workers started with `delegate` do not hold the prompt: the status bar and hint show their count while you keep typing. When a worker finishes, its report starts a turn automatically if the prompt is empty and no modal is open; otherwise it rides along with your next message.
The input prompt uses `❯` (falling back to `>` when UTF-8 is unavailable), and approval prompts show a header for the requested action.
The composer is framed in a bordered box above a mode/hint line and the status bar, while finished turns commit to native terminal scrollback.
Assistant responses are rendered as terminal markdown (headings, lists, blockquotes, aligned tables, fenced code blocks with language labels and syntax highlighting for `lua`, `c`, `sh`, `js`, `py`, and common aliases like `bash` and `console`, bold, inline code, and links).
When the model emits reasoning, it is shown collapsed (`thinking ... · Ctrl+R`) and is not kept in the scrollback after the turn ends.
The opening screen shows a small text symbol, the teia name and version, model, directory, and conversation `#id`; resuming with `-c` also shows the saved conversation history.

- `Enter` sends the message; `Shift+Enter`, `Alt+Enter`, or `\` at the end of the line followed by `Enter` inserts a newline.
- `Tab` / `Shift-Tab` on a draft starting with `/` complete internal commands, skills, and tools, or cycle through open matches (`Esc` closes the list without clearing the draft).
- The `/` command picker appears while you type a slash command. In `--fullscreen`, `/help` and approvals open in a centered modal; inline mode keeps help in scrollback and approvals in the footer.
- `Up` / `Down` move across lines inside a multi-line draft and navigate session input history at the first / last line (preserving the current draft).
- `Ctrl-A` / `Ctrl-E` jump to the start / end of the line; `Ctrl-Left` / `Ctrl-Right` (`Alt-Left` / `Alt-Right`, `Alt-B` / `Alt-F`) move by word; `Alt-Backspace` deletes the previous word; `Ctrl-U` / `Ctrl-K` / `Ctrl-W` delete to start, to end, or the previous whitespace word; `Ctrl-L` clears the screen; `Ctrl-R` expands or collapses reasoning during a turn; `Esc` clears the draft.
- `y` / `n` / `a` / `u` / `Esc` answer approval prompts (`a` remembers `edit` and `cmd` approvals for the session; `u` lifts the step limit when asked; numbered choices accept `1`–`9` or arrows + `Enter`).
- `Ctrl-C` first interrupts the current turn or clears a non-empty draft; a second press exits. With an empty draft and no turn, it exits; `Ctrl-D` on an empty prompt exits.
- `--plain` or `TEIA_TERM=plain` (or `TERM=dumb`, or non-TTY input/output) falls back to plain line mode; `NO_COLOR=1` disables color without leaving the TUI.
- `--fullscreen`, `TEIA_TERM=fullscreen`, or `TEIA_FULLSCREEN=1` uses an alternate screen with its own viewport and `PageUp` / `PageDown` transcript scrolling. Native scrollback is unavailable while it is active; the session keeps up to 4000 transcript lines in memory, and inline mode remains the default. Legacy conhost stays inline.

On Windows, the TUI requires a console with VT support (Windows Terminal or modern Windows 10/11 conhost). `teia` probes console VT output and input capabilities (for features like bracketed paste) and falls back to plain mode with a notice when VT output is unavailable. Pipes, Git Bash, and mintty use plain mode (ConPTY is not used because `teia` writes directly to its own console).

### Slash Commands & Controls

- `/model [provider/model]` — switches models mid-conversation while keeping history (without an argument, `--fullscreen` opens a selectable modal and inline lists configured models).
- `/compact [focus]` — summarizes the conversation to free context (also available via the
  **Compact context** button in the conversation options of the web chat). When the context window is known
  (see `context` in [CONFIGURATION.md](CONFIGURATION.md)), teia also compacts on its own near the limit, and keeps the
  stored history.
- `/usage` — inspects token and cache-hit counts (opens in a modal in `--fullscreen`).
- `/sessions [all|<id>]` — lists conversations (ID, date, title, model, message count) and opens one (`all` lists across all directories; `--fullscreen` opens a selectable modal, inline uses `/sessions <id>`).
- `/workers` — lists delegated workers for the current conversation (opens in a modal in `--fullscreen`).
- `/clear` — starts a fresh conversation.
- `/effort [level]` — shows or changes the reasoning effort (`default` undoes the change; without an argument, `--fullscreen` opens a selectable modal).
- `/quit` or `/exit` — leaves the chat (so does `Ctrl-D`).
- `/help` — lists the commands, available skills, and tools.
- `/<skill> ...` / `/<tool> ...` — runs a turn with that skill's instructions or asks the model to use that tool.
- `Ctrl-C` — interrupts the current turn and its active workers.

## Built-in Tools & Approvals

| Tool | What it does |
|---|---|
| `read_file`, `list_dir`, `find_files`, `search_text` | Direct reading by teia |
| `outline_file` | Lists functions, classes, types, or headings with line numbers before reading large files |
| `search_knowledge` | BM25 full-text search (SQLite FTS5) across project files and bot `@me/` knowledge; scope `symbols` finds definitions, `map` lists files with their symbols |
| `read_pdf` | Reads the text of a `.pdf` page by page through poppler's `pdftotext`; a scanned PDF has no text to read |
| `edit_file`, `write_file`, `run_command` | Direct file edits (with diff preview), file writes, and shell commands after approval |
| `delegate` | Up to 8 parallel tasks for `aranha` (teia itself, always available), `claude`, `codex`, `opencode`, `pi`, `agy` or `hermes`, or run in the background (`background`) so the result arrives later |
| `read_task` | Answer, diff, raw output events, or status of a delegated task |
| `list_tasks` | Lists recent and active delegated tasks with status, duration and changes |
| `cancel_task` | Cancels a running or queued delegated task by id |
| `delete_task` | Permanently deletes finished delegated tasks and their recorded events, one (`id`) or 1 to 50 at once (`ids`) (asks approval) |
| `manage_agents` | Lists configured agents or creates, updates, or removes agent profiles |
| `list_models` | Lists configured providers, agents and their available models |
| `run_lua` | The model writes a Lua script to orchestrate with logic: steps, loops, filters |
| `save_tool` | The model turns a script into a tool of its own, kept for future conversations |

The chat asks for approval before editing or writing files, running commands, delegating an edit,
working or reading outside the project, or reading a file that looks secret (`.env`, keys,
credentials). Without a terminal (`teia ask`, scripts), the answer is no, except for edits with
`--edit` and with `teia ask --json --approvals`, where the caller answers. This covers teia's own
tools; a delegated agent follows its own CLI's rules. Whatever teia reads is sent to the configured
provider.

After 40 steps (model responses) in one turn, teia asks before going on, at any approval level. The
preference `permissions.max_steps` (Settings on the page, stored in `prefs.json`) changes the number;
`0` removes the limit. It also applies to `teia chat` and `teia ask`, which takes `--max-steps n` for one run.
`workers.max_steps` is the same for `aranha` workers. A worker of the page asks there and goes on from where it is;
started from a terminal or a script it stops, and `continue_task` or its session goes on. A model that repeats the same
call with the same result (in a row, or in a cycle within the last 12 steps, with no new change in between)
is told so the 3rd time and stopped for a question the 6th. A note on the tool result also tells it
when an identical call failed again, or when one tool keeps failing.

Tool results say what to do next: a refusal by the user is not to be repeated; `run_command` names
the timeout, a missing or non-executable command and empty output; a write that changes nothing says
so; and a `.json` or `.lua` file that stopped parsing gets a warning (the write still happens).
Providers are not agents: a provider's model runs on agent `aranha` with `model = "provider/model"`.

When the context window is small, `teia chat` and `teia ask` offer fewer of these tools and say
which (see [Configuration](CONFIGURATION.md)); `/usage` lists the set in use.

## `run_lua` Isolation

The script runs in a child process that, before receiving the code, uses seccomp to give up
everything except computing and exchanging messages with teia: no files, network, other processes,
or executable memory. The child does not receive your environment variables (or API keys). Reading
files and delegating are requests to teia, under the same approvals as the other tools.

Besides Lua's pure libraries and `print`, a script may call `teia.read`, `teia.list`, `teia.find`,
`teia.search`, `teia.agents`, `teia.models`, `teia.spawn`, `w:wait`, `w:cancel`, `teia.wait_all`,
`teia.wait_any`, `teia.go`, `teia.sleep` and `teia.json`.

Limits per script: **20 s of CPU**, **512 MB** memory, **32 workers**, and **1 hour** wall time.
Whatever is still running at the end is cancelled.

It works on Linux x86-64 and ARM64. Where isolation is unavailable, the script does not run.

## Self-Made Tools

With `save_tool`, teia writes a tool together with a test. The test runs isolated; if it passes,
teia shows you the name, description, parameters, and code, and only installs it after your
approval. Not even `--edit` replaces that approval, so a tool can only be created in `teia chat`.

An installed tool runs in the same isolated process as `run_lua`, with the same limits and
approvals: it can never do more than a script could. Tools live in `~/.config/teia/tools/<name>/`,
are available in every project, and, if git is installed, keep their history there. Hand edits take
effect in the next conversation without re-running the test or asking for approval.

```sh
teia tools                 # list
teia tools show <name>     # description, code and test
teia tools remove <name>
```

## Building & Installing a Checkout (`teia dev install`)

On Linux, `teia dev install` configures, builds (`--target teia`), validates with `--check`, and installs a
teia checkout with cmake, then reloads the daemon:

```sh
teia dev install                 # the current directory, when it is a checkout
teia dev install ~/Sources/teia
teia dev install ~/Sources/teia --prefix ~/.local --no-reload
teia dev install ~/Sources/teia --now
```

The prefix is derived from the running binary when that is `<prefix>/bin/teia`, else `~/.local`, and can be
saved as `dev.prefix`; the repository falls back to `dev.repo`. cmake output is streamed to the terminal. If
no daemon is running, the build and install finish and nothing is restarted. The same thing is in
**Settings → Developer**; see [WEB_UI.md](WEB_UI.md).

## Lua Orchestration Scripts

```lua
local a = teia.spawn("claude",   { prompt = "Where is the parser?", cwd = repo })
local b = teia.spawn("opencode", { prompt = "List the tests",       cwd = repo })
for _, r in ipairs(teia.wait_all({ a, b })) do print(r.agent, r.status, r.text or r.error) end
```

```sh
teia script.lua args...   # run a script
teia -e 'code' args...    # run code from the command line
teia --check              # self-test: everything loads and the database can be used; changes nothing
teia tasks [n]            # latest n tasks (default 20)
teia show 12              # one task and its answer
teia events 12            # the agent's raw output
```

### Script API

| Function | What it does |
|---|---|
| `teia.spawn(agent, opts)` | Starts (or queues) a worker |
| `w:wait([s])`, `w:cancel()` | Result, or `nil, "timeout"`; cancels |
| `teia.wait_all(ws, {timeout=})`, `teia.wait_any(...)` | Waits for all / the first |
| `teia.go(fn, ...)`, `teia.sleep(s)` | Concurrent Lua tasks |
| `teia.exec(argv, opts)` | Plain command: git, tests... |
| `teia.models(opts)` | Lists providers/agents or models (`agent`, `provider`, `query`, `refresh`) |
| `teia.agent.register(name, profile)` | New agent; see `runtime/teia/agents/` |
| `teia.set_parallel(n)` | Simultaneous workers (default 4) |
| `teia.json.encode/decode` | JSON |

- **`opts`:** `prompt`, `cwd`, `mode`, `model`, `session` (continues a session), `timeout`
  (1800 s), `idle_timeout` (600 s without output), `max_cost_usd` (claude only), `effort`, `acp` (`true` to
  run over ACP instead of CLI JSONL for agents that support it, e.g. `agy`, `opencode`, `hermes`),
  `on_line`, `quiet` (60 s without output gives a warning in conversations and on the page; `false`
  turns it off), `subagent_idle_cap` (agents that probe their subagents' transcripts, i.e. `agy` and
  `claude`: growing transcripts count as output for at most this many seconds without real parent
  output, default 3600; `false` for no cap, so the effective silence before an `idle_timeout` is at
  most `subagent_idle_cap + idle_timeout`), `cancel_grace` (ACP only: 5 s for the agent to answer `session/cancel` before teia
  ends the prompt itself; `false` disables that, and then a worker whose agent ignores the cancel
  waits until the agent answers or exits, since its `timeout` only sends the same cancel).
- **Result:** `ok`, `status` (`succeeded`, `failed`, `timeout`, `idle_timeout`, `output_limit`,
  `cancelled`), `text`, `error`, `session_id`, `cost_usd`, `cost_estimated` (by teia, when the agent
  does not tell its cost and the price is published), `usage`, `duration`,
  `effort` (nil when teia chose none), `requests` (calls to the model that were answered; nil when the agent does not
  tell) and `waited` (seconds of `duration` spent waiting for the user, if it asked). In edit mode inside
  a git repository, also `changes` (a summary such as `2 files, +10 -3`) and `diff`.
- **ACP model selection:** `model` is sent with `session/set_model`. Agents that do not implement it
  (OpenCode 2.6 and later) are switched through `session/set_config_option` with
  `configId = "model"`, and their `configOptions` also tell teia which model a session runs. A model
  that cannot be applied is an error, not silence.

### Permissions

`mode = "read"` is the default and relies on each CLI's own restriction: read-only tools in `claude`
and `pi` (with MCP disabled), the `plan` agent in `opencode`, `--mode plan` in `agy`, and the
`read-only` sandbox in `codex`. `hermes` has no read-only file mode and therefore refuses
`mode = "read"` (edit mode only). `mode = "edit"` allows edits; in `opencode` that is `--auto`,
which approves everything your configuration does not deny. teia passes these options along but does
not isolate workers itself yet.

Over ACP, a profile's `modes` maps levels to the agent's own mode ids: the page's approval level
(`ask`, `edits`, `commands`, `full`) and the worker's `read`/`edit` (`opencode`: `read` is `plan`,
`edit` is `build`). teia applies it on every run, before the model, since a resumed session keeps the
mode it was left in, and records the outcome in the task events. It reads the modes the agent
advertises when the session opens and refuses to send an id that is not among them. Without a
mapping, or if the id is refused, the turn still runs. Either way teia keeps answering permission
requests, and in `read` it approves only reads, searches, fetches and thinking; refusing an edit is
only enough for an agent that asks before everything that writes (`hermes` asks before edits, not
before terminal commands). An agent that cannot enforce read-only sets `no_read_only` in its
profile, which makes teia refuse `mode = "read"` (so delegating to `hermes` over ACP needs an
explicit `mode = "edit"`).

### Core Guarantees & Limitations

- Each CLI worker has its own process group; timeout, cancellation, `Ctrl-C`, and script end stop
  the whole group (`SIGTERM`, then `SIGKILL` 2 s later). Over ACP, timeout and cancellation end only
  the turn: the pooled agent process stays until it is idle for 10 minutes or teia exits.
- Ending an ACP prompt does not depend on the agent answering `session/cancel`: after 5 s teia ends
  it itself, records `cancelled`, `timeout` or `idle_timeout`, and no longer reuses that agent
  process, closing it at once if no other session is using it.
- At most 64 processes, 64 MB of output per process, and 3 levels of teia inside teia.
- Prompts, conversations, answers, and raw output are stored in `~/.local/state/teia/teia.db` (or
  `$TEIA_DB`) as plain text. Tasks of a teia that died show up as `interrupted`.
- **Limitations:** an infinite loop in your own Lua script does not respond to `Ctrl-C` (use
  `Ctrl-\`), and a `kill -9` on teia leaves the workers in progress running.

## MCP Server (`teia mcp`)

`teia mcp` exposes teia's tools over stdio (JSON-RPC 2.0 NDJSON) so external agents can delegate
work, search code/knowledge, and save bot plans without starting a second orchestrator:

```sh
teia mcp --groups orchestration,plans,search
teia mcp --bot 1 --groups orchestration,plans,search   # bot scope (adds save_plan, list_plans, read_plan)
```

The `widgets`, `sketches`, `blocks`, `workflows` and `extensions` groups exist only in `teia ui`;
`teia mcp` does not offer them and refuses their names.

Groups: `dispatch` (only `delegate`, `read_task` and `list_tasks`), `orchestration`, `plans` (bot mode), `search`, `user` (enabled by default, or via
`mcp = { groups = { ... } }` in `config.lua`), plus opt-in `code`, `basic`, `bot`, and `lua`. Approvals
always deny over stdio unless `--allow-edits` is passed (which permits only `edit` approvals).

Plug it into external agents as a stdio MCP server:

- **Claude Code:** `claude mcp add teia -- teia mcp --groups orchestration,plans,search`
- **Codex:** `codex mcp add teia -- teia mcp --groups orchestration,plans,search`
- **OpenCode / Antigravity:** add a stdio server entry with `"command": "teia"` and
  `"args": ["mcp", "--groups", "orchestration,plans,search"]` in the agent's MCP config.
