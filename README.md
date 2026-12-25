# teia

An agent orchestrator: a small C core (event loop, processes, HTTP, limits, SQLite) with all the
logic in Lua (LuaJIT). teia reads and investigates the project itself, and delegates to other agents
whatever requires editing files or running commands.

> **Status:** `teia` is currently in **alpha (`0.1.0-alpha.1`)**. Linux is the primary platform
> (with full seccomp sandbox and systemd daemon); macOS and Windows (MinGW-w64) builds are
> experimental and tested via CI.

## Build

All you need is CMake, `make` and a C compiler. The dependencies live in
[third_party/](third_party/README.md) and are linked statically.

```sh
cmake -S . -B build
cmake --build build --target teia -j
ctest --test-dir build --output-on-failure -j3
```

The `build/teia` binary embeds the Lua runtime and depends only on libc. It needs a glibc at least
as new as the build machine's: to distribute it, build on an old distro.

## Chat

```sh
teia chat                                # conversation; -c resumes the last one in this directory
teia chat -m openrouter/vendor/model     # choose provider and model
teia ask "..."                           # a single question; --edit approves delegated edits
```

In the chat, `/model provider/model` switches models mid-conversation and keeps the history.

| Tool | What it does |
|---|---|
| `read_file`, `list_dir`, `find_files`, `search_text` | Direct reading by teia |
| `outline_file` | Lists functions, classes, types, or headings with line numbers before reading large files |
| `search_knowledge` | BM25 full-text search (SQLite FTS5) across project files and bot `@me/` knowledge |
| `edit_file`, `write_file`, `run_command` | Direct file edits (with diff preview), file writes, and shell commands after approval |
| `delegate` | Up to 8 parallel tasks for `claude`, `codex`, `opencode`, `pi`, `agy` or `hermes` |
| `read_task` | Answer, diff, raw output events, or status of a delegated task |
| `list_tasks` | Lists recent and active delegated tasks with status, duration and changes |
| `cancel_task` | Cancels a running or queued delegated task by id |
| `delete_task` | Permanently deletes a finished delegated task and its recorded events (asks approval) |
| `manage_agents` | Lists configured agents or creates, updates, or removes agent profiles |
| `list_models` | Lists configured providers, agents and their available models |
| `run_lua` | The model writes a Lua script to orchestrate with logic: steps, loops, filters |
| `save_tool` | The model turns a script into a tool of its own, kept for future conversations |

The chat asks for approval before editing or writing files, running commands, delegating an edit,
working or reading outside the project, or reading a file that looks secret (`.env`, keys,
credentials). Without a terminal, the answer is no. This covers teia's own tools; a delegated agent
follows its own CLI's rules. Whatever teia reads is sent to the configured provider.

Ctrl-C interrupts the turn and its workers. Use `/compact [focus]` in `teia chat` (or the **Compact**
button next to the context badge in the web chat) to summarize the conversation and free context,
`/usage` to inspect token and cache-hit counts, or `/clear` to start fresh.

### `run_lua` isolation

The script runs in a child process that, before receiving the code, uses seccomp to give up
everything except computing and exchanging messages with teia: no files, network, other processes or
executable memory. The child does not get your environment variables (or keys). Reading files and
delegating are requests to teia, under the same approvals as the other tools. Limits per script:
20 s of CPU, 512 MB, 32 workers and 1 hour. Whatever is still running at the end is cancelled.

It works on Linux x86-64 and ARM64. Where isolation is unavailable, the script does not run.

### Self-made tools

With `save_tool`, teia writes a tool together with a test. The test runs isolated; if it passes, teia
shows you the name, description, parameters and code, and only installs it after your approval. Not
even `--edit` replaces that approval, so a tool can only be created in `teia chat`.

An installed tool runs in the same isolated process as `run_lua`, with the same limits and approvals:
it can never do more than a script could. Tools live in `~/.config/teia/tools/<name>/`, are available in
every project and, if git is installed, keep their history there. Hand edits take effect in the next
conversation, without running the test or asking for approval.

```sh
teia tools                 # list
teia tools show <name>     # description, code and test
teia tools remove <name>
```

## Configuration

It lives in `~/.config/teia` (or `$TEIA_CONFIG_DIR`), with one file per provider and per agent:

```
config.lua            return { model = "ollama/qwen3:8b", max_parallel = 4 }
secrets.env           optional NAME=value API keys (fallback when unset; never passed to agents)
providers/<name>.lua
agents/<name>.lua
skills/<name>/SKILL.md global skills (overrides/additions over built-ins, available as `@skills/...`)
tools/<name>/          written by teia; see "Self-made tools"
```

A file named after a built-in item overrides only the fields it sets. With `base`, it starts from
another item and creates a new one. `enabled = false` hides the item.

**Providers.** Any service that speaks OpenAI's Chat Completions format and supports tools. `ollama`,
`openai`, `openrouter`, `deepseek`, `groq`, `gemini` and `cline` are built in; just set the key's
variable (`teia providers` shows its name).

```lua
-- providers/work.lua  ->  use it as work/<model>
return {
  base_url = "https://llm.example.com/v1",
  api_key_env = "WORK_API_KEY",        -- variable name; the key itself stays out of the file
  model = "default-model",             -- optional: allows plain "work"
  headers = { ["X-Team"] = "infra" },  -- optional
  extra = { temperature = 0.2 },       -- optional: additional body fields
  models_url = "https://...",          -- optional: model list, if it is not at base_url/models
  models_list = "data",                -- optional: key that holds the list there
}
```

`cline` uses the Cline Pass subscription, with the key in `CLINEPASS_API_KEY`. Pick a model from
`teia models cline`, such as `cline/cline-pass/<model>`: names without `cline-pass/` are charged to the
prepaid balance and fail with HTTP 402 if it is empty.

**Agents.** `claude`, `opencode`, `codex`, `pi`, `agy` and `hermes` are built in. Fields that are not part of the profile
(`bin`, `description`, `command`, `on_line`, `models`, `parse_models`, `usage`, `parse_usage`) become defaults for `teia.spawn`.

```lua
-- agents/opencode.lua: changes the built-in's defaults
return { model = "provider/model", timeout = 900 }

-- agents/reviewer.lua: a second agent on top of the same CLI
return { base = "claude", model = "opus", description = "careful code review" }
```

The model sees `description` and uses it to choose whom to delegate to. For a new CLI, define
`command`; see `runtime/teia/agents/` for examples.

`teia providers`, `teia agents`, `teia models <provider>`, `teia models --agent <agent> [provider]` and `teia usage [5h|24h|7d|all]` show what is available and current quota/usage stats.

The model is chosen in this order: `-m`, the resumed conversation's, `$TEIA_MODEL`, `config.lua`.
With no files at all, `TEIA_BASE_URL`, `TEIA_MODEL` and `TEIA_API_KEY` define a one-off provider.

## Scripts

```lua
local a = teia.spawn("claude",   { prompt = "Where is the parser?", cwd = repo })
local b = teia.spawn("opencode", { prompt = "List the tests",       cwd = repo })
for _, r in ipairs(teia.wait_all({ a, b })) do print(r.agent, r.status, r.text or r.error) end
```

```sh
teia script.lua args...   # run a script
teia tasks                # latest tasks
teia show 12              # one task and its answer
teia events 12            # the agent's raw output
```

### API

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

`opts`: `prompt`, `cwd`, `mode`, `model`, `session` (continues a session), `timeout` (1800 s),
`idle_timeout` (600 s without output), `max_cost_usd` (claude only), `acp` (`true` to run over ACP
instead of CLI JSONL for agents that support it, e.g. `agy`, `opencode`, `hermes`), `on_line`,
`quiet` (60 s without output give a warning in conversations and on the page; `false` turns it off).

Result: `ok`, `status` (`succeeded`, `failed`, `timeout`, `idle_timeout`, `output_limit`,
`cancelled`), `text`, `error`, `session_id`, `cost_usd`, `usage`, `duration`.
In edit mode inside a git repository, also `changes` (a summary such as `2 files, +10 -3`) and `diff`.

### Permissions

`mode = "read"` is the default and relies on each CLI's own restriction: read-only tools in claude and pi (with MCP disabled),
the `plan` agent in opencode, `--mode plan` in agy and the `read-only` sandbox in codex. `hermes` has no read-only file mode and therefore refuses `mode = "read"` (edit mode only). `mode = "edit"` allows edits; in
opencode that is `--auto`, which approves everything your configuration does not deny. teia passes
these options along but does not isolate workers itself yet.

### Core guarantees

- Each worker runs in its own process group; timeout, cancellation, Ctrl-C and script end stop the
  whole group (SIGTERM and, 2 s later, SIGKILL).
- At most 64 processes, 64 MB of output per process and 3 levels of teia inside teia.
- Prompts, conversations, answers and raw output are stored in `~/.local/state/teia/teia.db` (or
  `$TEIA_DB`) as plain text. Tasks of a teia that died show up as `interrupted`.

Limitations: an infinite loop in your own Lua script does not respond to Ctrl-C (use Ctrl-\), and a
`kill -9` on teia leaves the workers in progress running.

## MCP server

`teia mcp` exposes teia's tools over stdio (JSON-RPC 2.0 NDJSON) so external agents can delegate
work, search code/knowledge, and save bot plans without starting a second orchestrator:

```sh
teia mcp --groups orchestration,plans,search
teia mcp --bot 1 --groups orchestration,plans,search   # bot scope (adds save_plan / save_sketch)
```

Groups: `orchestration`, `plans` (bot mode), `search`, `user` (enabled by default, or via
`mcp = { groups = { ... } }` in `config.lua`), plus opt-in `code`, `bot`, and `lua`. Approvals
always deny over stdio unless `--allow-edits` is passed (which permits only `edit` approvals).

Plug it into external agents as a stdio MCP server:

- **Claude Code:** `claude mcp add teia -- teia mcp --groups orchestration,plans,search`
- **Codex:** `codex mcp add teia -- teia mcp --groups orchestration,plans,search`
- **OpenCode / Antigravity:** add a stdio server entry with `"command": "teia"` and `"args": ["mcp", "--groups", "orchestration,plans,search"]` in the agent's MCP config.

## Web page

`teia open` opens a page to operate teia from the browser. It needs the daemon, a user service that
keeps working with the terminal and the browser closed. Install it once (Linux with systemd):

```sh
teia daemon install     # writes ~/.config/systemd/user/teia.service and starts it
teia open               # in the directory of a project
```

- **Workspaces:** each has its own canvas, projects and conversations, separate from the others. A
  project can be in several. A bot lives in one. Removing a workspace, or taking a project out of one,
  keeps conversations, tasks and files: the conversations then show wherever their project is, like those
  of `teia chat`, until one workspace uses them.
- **Projects & Worktrees:** a project is a directory with conversations. Add it from the page, or with
  `teia open [dir]`, which puts it in the first workspace if it is in none. Git worktrees under a
  project can be browsed, selected for new conversations, and inspected in the built-in file explorer.
  Agents and file rules use the directory of the conversation.
- **Bots:** orchestrators with their own model, soul (who they are and how they work, written by you) and
  memory. Drag the dot of a bot to a project to let it work there; a bot can use several projects and
  reaches only those. The agents it starts there follow the limits of their own command line. Cutting the
  line takes the access away at once, though agents already at work go on until they finish or you press
  Stop.
- **Directory of a bot:** `~/.config/teia/bots/<name>/`, which the bot can read (it calls it `@me/`) and
  you can edit. It is kept when you remove the bot. `soul.md` and `memory.md` are sent to the model
  provider in every request, so keep secrets out of them. `skills/` holds instructions for kinds of work:
  the bot sees the first line of each (or its `description:`) and reads the rest when it fits. `docs/`
  holds what it writes down for later, and `history/` the notes moved out of the memory to keep it short;
  the bot reads both only when needed. The bot adds documents by itself. It asks you before changing its
  memory, saving a skill, replacing a file or deleting one. The panel of the bot shows these files and
  can delete them.
- **Plans:** bots write structured Markdown plans in `@me/docs/plans/<slug>.md` (and read `SOUL.md` /
  `MEMORY.md` in floating or modal doc windows). Plans support interactive task checkboxes, inline
  section or excerpt revision, and live execution tracking with section targeting.
- **Chat:** the same conversations as `teia chat`, with streaming, a model picker, Stop, and approvals
  with Allow and Deny. New project or bot chats can also run directly against an ACP-capable agent
  (`agy`, `opencode`, `hermes`) via its own model and persistent session with live tool calls and
  permission prompts. Several conversations can work at once; a button at the top leads to the ones
  waiting for an answer. Do not use one conversation here and in the terminal at the same moment.
- **Skills, Tools & Explorer:** open **Skills & Tools** from the top bar to view, edit, or reset
  global skills (`~/.config/teia/skills/`) and inspect or delete self-made tools. Projects, worktrees,
  and bot directories share a reusable file explorer (tree or icon grid with syntax-highlighted
  viewer/editor).
- **Usage:** click **Usage** in the top bar to open the Usage & Quota panel, showing live agent and
  provider quotas (`claude`, `codex`, `opencode`, `agy`, `openrouter`, and custom probes) alongside local
  usage tracked by `teia.db` across `5h`, `24h`, `7d`, and `All` windows, with 3-minute caching and
  manual refresh.
- **Sidebar & Palette:** the sidebar lists workspaces, bots, projects, git worktrees, and conversations,
  showing which are working or waiting for you. Press `Ctrl+K` (`Cmd+K`) to open the **Command Palette**
  and jump to any conversation, bot, project, worktree, workspace, or action.
- **Views (Graph, Canvas & Focus):** switch between the **Living Organic Graph** (spring-simulated
  floating nodes with curved edges and frosted-glass focus modals), **Focus Mode** (full-height
  conversation view with linked tasks), and the **Canvas** (free-form project boards and windows).
  Move things by their title, resize a window by its corner, minimize or close it (the conversation is
  kept). Drag the background to pan and use the wheel to zoom. Positions are saved in the database;
  "tidy up" arranges everything again.
- **Tasks:** the canvas shows the latest 100. Click one for prompt, answer, diff and raw output. Tasks started
  by scripts are grouped under "from scripts". A card turns yellow when its agent has been silent for a
  minute. From the card you can cancel one task (the conversation goes on with the others), repeat it,
  continue its session with new instructions, or remove a finished task. Tasks that you start this way ask for no other approval;
  the conversation learns about them with your next message.
- **Diff of a task:** what changed in the git repository while a task in edit mode ran, committed or not.
  That includes changes that you or other agents made there at the same time. Ignored files do not show,
  and there is no diff outside of git or when comparing takes too long. teia only reads the repository.

Put API keys in `~/.config/teia/secrets.env`, one `NAME=value` per line, and `chmod 600` it. `teia`
reads this file automatically for `ui`, `chat`, `ask`, `providers`, `models` and `daemon` as a fallback
when the variable is not already set in the environment, without passing those keys to delegated
agents. The daemon does not see the variables of your terminal and keeps the `PATH` of when it was
installed, to find the agents. Restart it after changing keys, configuration or the teia binary; the
agents at work are stopped:

```sh
systemctl --user restart teia
journalctl --user -u teia     # log
teia daemon uninstall         # conversations and tasks are kept
```

It starts with your session. `loginctl enable-linger` makes it start with the machine and outlive the
session. `teia chat`, `ask` and scripts never need the daemon.

Without systemd, or for a single sitting, `teia ui [port]` serves the same page until Ctrl-C or the
terminal closes, with a new token on every start. `teia daemon [port]` in the foreground suits any other
service manager.

The page listens on `127.0.0.1` only (port 7878) and needs a token. The address that `teia open` prints
works once, for one minute; the one of `teia ui` works while it runs. Treat both as secrets: whoever has
them can read your conversations, start agents and approve edits. The token of the daemon is in teia's
database, so programs running as your user, agents with a shell included, can reach it. The front end is
Preact + htm, embedded in the binary, with no build step; with `TEIA_RUNTIME` set, `runtime/teia/ui/` is
read from disk on every reload.

## Development

See [AGENTS.md](AGENTS.md). It is written for AI agents and applies to people too.
