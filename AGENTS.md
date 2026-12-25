# Working on mico

mico is an agent orchestrator: a small C core plus a Lua (LuaJIT) runtime embedded in one static
binary. [README.md](README.md) covers usage. This file is for agents that change the code.

## Rules

- **Everything in the repository is in English**: comments, messages, prompts, docs, tests, commits.
- **C provides mechanisms, Lua decides policy.** Before adding C, check that Lua cannot do it with
  what `mico.core` already offers. C only knows callbacks; coroutines live in `future.lua`.
- **Hard limits live in C** (`src/mico.h`). Lua may tighten them, never loosen them.
- **No new dependencies without the user's approval**, and nothing from the system: libraries are
  vendored in `third_party/`. Do not edit code under `third_party/`.
- Keep it small. Prefer deleting or reusing code to adding layers. Comments explain why, not what.
- Do not commit, push or change files outside the task unless the user asked for it.

## Build and test

```sh
cmake -S . -B build && cmake --build build --target mico -j
ctest --test-dir build --output-on-failure -j3
```

A change to C also needs a clean run under ASan and UBSan:

```sh
cmake -S . -B build-asan -DMICO_SANITIZE=ON && cmake --build build-asan --target mico -j
ctest --test-dir build-asan --output-on-failure -j3
```

`MICO_RUNTIME=$PWD/runtime build/mico ...` loads the Lua files from disk, so Lua changes need no
rebuild while you iterate. Rebuild before finishing: the tests use the embedded copy.

Set `MICO_DB` to a scratch file (or `:memory:`) and `MICO_CONFIG_DIR` to an empty directory when you
try things by hand, so you do not touch the user's history or depend on their configuration.

| Suite | Covers |
|---|---|
| `tests/run.lua` | Runtime: JSON, workers, limits, concurrency, `run_lua`, CLI output parsers |
| `tests/cli.sh` | Exit codes, signals, orphans, crash recovery |
| `tests/ui.py` | `mico ui` over real sockets: token, host and origin checks, limits, shutdown |
| `tests/webchat.py` | Chat of `mico ui` against a fake provider and a fake agent: approvals, stop, workspaces, bots, tasks (cancel, repeat, continue, diff), canvas layout, abuse |
| `tests/daemon.py` | `mico daemon` and `mico open` with a fake systemctl; database upgrades |
| `tests/agent.py` | Agent loop and chat against a fake provider and a fake agent, on a real pty |

The tests never call a real model. If you change an agent profile or a prompt, also try it against
the real CLI and say so in your report.

## Map

| Path | Role |
|---|---|
| `src/main.c` | Startup, event loop, signals, timers, embedded module loader |
| `src/process.c` | Child processes: groups, timeouts, output limits |
| `src/http.c`, `json.c`, `db.c`, `fs.c` | Async HTTP, JSON, SQLite, files and stdin |
| `src/sandbox.c` | `mico --sandbox`: seccomp jail for untrusted Lua |
| `src/serve.c` | Loopback-only request/response server |
| `runtime/mico/ui.lua`, `ui/` | `mico ui`: routes and access checks; the page (Preact + htm, no build) |
| `runtime/mico/daemon.lua` | `mico daemon install`, `mico open`; the systemd unit |
| `runtime/mico/webchat.lua`, `webchat_acp.lua`, `webchat_plans.lua` | Workspaces, projects, and page conversations: turns, ACP direct chats, plans, approvals, layout |
| `runtime/mico/files_api.lua`, `usage.lua`, `skills.lua`, `models.lua` | Scoped UI file explorer API, usage/quota probes, global skills, provider/agent model discovery |
| `runtime/mico/ui/layout.js`, `graph.js`, `physics.js`, `overlay.js` | Pure canvas layout, organic spring-graph canvas, 2D physics simulation, frosted-glass focus modals |
| `runtime/mico/ui/canvas.js`, `sidebar.js`, `focus.js`, `palette.js`, `chat.js`, `bot.js`, `task.js` | Canvas, sidebar, Focus mode, `Ctrl+K` palette, conversation window, bot/task panels; `app.js` joins them |
| `runtime/mico/ui/plan.js`, `botdoc.js`, `filetree.js`, `filegrid.js`, `explorer.js`, `highlight.js`, `skills_panel.js`, `usage.js` | Interactive plans, bot docs, file tree/grid/explorer, syntax highlighting, skills/tools manager, usage panel |
| `runtime/mico/boot.lua` | Command line |
| `runtime/mico/init.lua` | Public script API (`mico.*`) |
| `runtime/mico/future.lua`, `async.lua` | Scheduler; `go`, `wait_all`, `wait_any` (shared with the sandbox) |
| `runtime/mico/acp.lua`, `worker.lua` | ACP JSON-RPC 2.0 client over stdio; queue and lifecycle of external agents |
| `runtime/mico/changes.lua`, `diff.lua`, `exec.lua`, `outline.lua`, `search.lua` | Git worktrees and task diffs, unified diff, plain commands, code outlines, SQLite FTS5 BM25 search |
| `runtime/mico/agent.lua`, `llm.lua`, `chat.lua` | Agent loop, provider client, terminal |
| `runtime/mico/config.lua` | Built-in plus user providers and agents |
| `runtime/mico/bots.lua` | Soul, memory, own directory and reach of the bots; `update_memory`, `write_own_file`, `delete_own_file` |
| `runtime/mico/files.lua`, `delegation.lua` | Access rules shared by the tools and `run_lua` |
| `runtime/mico/tools.lua`, `tools_fs.lua`, `tools_code.lua`, `tools_agents.lua`, `tools_models.lua`, `tools_search.lua`, `tools_lua.lua` | Model tools: FS/outline, direct code edits/commands, delegation/agents, models, FTS5 search, `run_lua` |
| `runtime/mico/tools_user.lua` | Self-made tools: `save_tool`, loading, `mico tools` |
| `runtime/mico/runlua.lua`, `sandbox.lua` | Outer and inner sides of `run_lua` and self-made tools |
| `runtime/mico/agents/`, `providers/` | One file per built-in |

## Security invariants

Changes that touch these need a test that tries to break them.

- The boundary of `run_lua` is the **process**, not the Lua environment. Treat every message from the
  child as hostile and validate it in `runlua.lua`. If the lockdown fails, nothing runs.
- Every path from a model goes through `files.resolve`; every delegation through `delegation.plan`
  and `delegation.authorize`. Do not add a second way in.
- A bot reaches only the projects connected to it (`ctx.roots`, read from the store on every use) and the
  tasks of its own conversations. Outside of them access is refused, not asked.
- A bot also reads its own directory (`ctx.home`, `@me/`) and writes there only through the tools in
  `bots.lua`, never through links; agents cannot be started in it. What reaches later prompts (memory,
  skills) always asks and shows the exact text. Do not put names or contents of `docs/` and `history/` in the prompt.
- Self-made tools are data to the core: it parses `tool.json` and never loads `run.lua` or `test.lua`
  outside the sandbox. Installing one needs a passing test and an explicit approval that shows
  everything the model will see later.
- `mico ui` listens on loopback only and checks `Host` and `Origin`. Without the token it gives nothing
  from the database and starts nothing. Only `POST` with a JSON body acts. The token of the
  daemon never goes to its log or to a command line: `mico open` passes a code that works once, for one
  minute. The page builds elements from text, never markup, `markdown.js` included.
- Approval is asked on the terminal or on the page, one question at a time, and an answer names the
  question it is for. With neither (`mico ask`, scripts), the answer is no.
- Text from models and workers goes through `util.printable` before it reaches the terminal, and
  through `util.utf8` before it reaches JSON.
- API keys come from environment variables. Never print, store or pass them to workers explicitly.

## Pitfalls

- `error("message", 0)` is for the user or the model and shows no traceback. Plain `error("message")`
  adds `file:line:` and is for bugs.
- Functions that wait (`mico.sleep`, `w:wait`, `Future:wait_done`) only work inside a task started by
  `future.go` / `mico.go`.
- An error inside a C callback ends the process on purpose. Catch it in Lua if it is expected.
- A `tool_call` without an answer makes providers reject the history; see `repair` in `agent.lua`.
- `changes.lua` must never write in the repository of the user: its index and objects go to a temporary directory.
- A worker stores its result before the diff is ready; its future resolves after. Nothing in Lua is scheduled
  once mico is stopping.
- `chats.workspace_id` may be NULL (terminal, removed workspace): the conversation shows in every workspace
  that holds its project, and the first to send from joins it.
- A new file of the page goes in `MICO_ASSETS` (`CMakeLists.txt`) and in `FILES` (`ui.lua`).
- Schema changes in `store.lua` must bump `VERSION` and upgrade old databases (`upgrade`, `tests/daemon.py`).
- `ctx.cwd` is nil for a bot, which has several projects: turn paths from a model into real ones with `files.lua`.
- The daemon serves many projects: use `ctx.cwd` or the directory of the conversation, never `core.cwd()`.

## Skills

`.agents/skills/` holds step-by-step guides (`.claude/skills` links to the same directory):

- `mico-cli`: run mico from another agent and read its results
- `mico-scripts`: write orchestration scripts
- `mico-extend`: add an agent, a provider or a tool

Update the skill, README.md and this file when you change behavior they describe.
