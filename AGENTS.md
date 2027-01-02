# Working on teia

teia is a general-purpose code agent that can also run others: a small C core, one binary with its libraries
linked statically (system libc apart), plus a Lua
(LuaJIT) runtime and the web page, read from a tree of files beside it. [README.md](README.md) covers usage. This file is for
agents that change the code.

## Rules

- **Everything in the repository is in English**: comments, messages, prompts, docs, tests, commits.
- **C provides mechanisms, Lua decides policy.** Before adding C, check that Lua cannot do it with
  what `teia.core` already offers. C only knows callbacks; coroutines live in `future.lua`.
- **Hard limits live in C** (`src/teia.h`). Lua may tighten them, never loosen them.
- **No new dependencies without the user's approval**, and nothing from the system: libraries are
  vendored in `third_party/`. Do not edit code under `third_party/`.
- Keep it small. Prefer deleting or reusing code to adding layers. Comments explain why, not what.
- **Parts that only know what they are allowed to**: `runtime/teia/web/` (web server) uses `runtime/teia/service/`
  (what the editor keeps and does), which uses `runtime/teia/` (the headless agent, which runs alone). `runtime/teia/term/`
  (terminal REPL for `teia chat`) also uses only `runtime/teia/`. `runtime/teia/ui/` is the page. Only `boot.lua` starts
  them all, and the agent does not name the tools the editor adds (`service/canvas_tools.lua`) or `teia.term`. `tests/layers.py` fails otherwise. See
  [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).
- Do not commit, push or change files outside the task unless the user asked for it.

## Build and test

```sh
cmake -S . -B build && cmake --build build --target teia -j
ctest --test-dir build --output-on-failure -j3
```

A change to C also needs a clean run under ASan and UBSan:

```sh
cmake -S . -B build-asan -DTEIA_SANITIZE=ON && cmake --build build-asan --target teia -j
ctest --test-dir build-asan --output-on-failure -j3
```

`TEIA_RUNTIME=$PWD/runtime build/teia ...` loads the Lua files from disk, so Lua changes need no
rebuild while you iterate. Rebuild before finishing: the tests use the Lua files and the page copied to
`build/runtime`. Lua files are read when first required, so restart what is running after a build.

Set `TEIA_DB` to a scratch file (or `:memory:`) and `TEIA_CONFIG_DIR` to an empty directory when you
try things by hand, so you do not touch the user's history or depend on their configuration.

| Suite | Covers |
|---|---|
| `tests/run.lua` | Runtime: JSON, workers, limits, concurrency, `run_lua`, CLI output parsers |
| `tests/cli.sh` | Exit codes, signals, orphans, crash recovery |
| `tests/layers.py` | The agent, the service of the editor and the web server only depend on those below them |
| `tests/ui.py` | `teia ui` over real sockets: token, host and origin checks, limits, shutdown |
| `tests/webchat.py` | Chat of `teia ui` against a fake provider and a fake agent: approvals, stop, workspaces, bots, tasks (cancel, repeat, continue, diff), canvas layout, abuse |
| `tests/daemon.py` | `teia daemon` and `teia open` with a fake systemctl; database upgrades |
| `tests/lan.py` | The page in the local network: TLS, certificates, who is refused. Skips without a private address |
| `tests/agent.py` | Agent loop and chat against a fake provider and a fake agent, on a real pty |

The tests never call a real model. If you change an agent profile or a prompt, also try it against
the real CLI and say so in your report.

## Map

| Path | Role |
|---|---|
| `src/main.c` | Startup, event loop, signals, timers, where the runtime tree is, loader of `teia.*` |
| `src/process.c` | Child processes: groups, timeouts, output limits |
| `src/http.c`, `json.c`, `db.c`, `fs.c` | Async HTTP, JSON, SQLite, files and stdin |
| `src/tty.c` | POSIX and Win32 terminal size, raw mode, `tty_info`, `tty_alt`, SIGWINCH, and terminal restore |
| `src/sandbox.c` | `teia --sandbox`: seccomp jail for untrusted Lua |
| `src/serve.c`, `src/tls.c` | Request/response server: loopback, and over TLS on a private address; certificates. A handler answers with a string, or returns `{ head, path, offset, length }` and `serve.c` streams that file body with HTTP Range under `TEIA_MAX_STREAM`, `TEIA_STREAM_CHUNK`, `TEIA_STREAM_IDLE_MS`, `TEIA_STREAM_MAX_MS` and `TEIA_MAX_STREAMS` |
| `runtime/teia/web/ui.lua`, `ui/` | `teia ui`: routes and access checks; the page (Preact + htm, no build) |
| `runtime/teia/web/ui_files.lua` | Finds the files of the page: `<config dir>/runtime/teia/ui` first, then `core.runtime/teia/ui` |
| `runtime/teia/service/ui_overrides.lua`, `ui_tools.lua` | The user's overrides of the page: the allowed names and types, the git history, and the opt-in `editor` tool group and its `editor/SKILL.md` skill (`list_ui_files`, `read_ui_file`, `edit_ui_file`, `write_ui_file`, `revert_ui_file`); its tools always ask and follow `write_prompt_state` |
| `runtime/teia/ui/bot_styles.js`, `ui/themes/base/`, `ui/themes/teia/` | Lists the looks of the bots; one file each in `bots/` of a scene (`base` owns `block`) |
| `runtime/teia/ui/parts.js`, `fx.js`, `links.js` | Load the files of a scene (a directory of `themes/` with code) that draw the canvas, run them on every frame, and shape the threads |
| `runtime/teia/ui/scene_view.js`, `elements.js` | Run the `scene.js` of a scene in place of the canvas, with labels and windows over it; describe the elements to what draws them |
| `runtime/teia/ui/theme.js`, `ui/shades.css`, `ui/themes/` | Themes: `themes/base/` is the root scene (icons, ultimate fallback) and `themes/teia/` extends it; one file each in `colors/` of a scene: icons (`Svg`) and colors (`var(--name)`, `tint` on canvases). No fixed colors or inline SVG elsewhere |
| `runtime/teia/web/reload.lua` | `teia reload`: runs `teia --check` with what is on disk, waits until nobody works, then `core.restart()` runs the binary again in the same process |
| `runtime/teia/web/dev.lua` | `teia dev install` and the Settings → Developer job: configure, build, `--check`, `cmake --install`, then restart the daemon; one job at a time, its output bounded |
| `runtime/teia/web/daemon.lua` | `teia daemon install`, `teia open`, `teia reload`, `teia phone`; the systemd unit |
| `runtime/teia/web/phones.lua`, `lan.lua`, `qr.lua`, `ui/phone.js`, `ui/pair.js` | Phones by the local network or Tailscale Serve: who is let in, codes and keys, QR codes; the panel on the computer and the first screen of the phone |
| `runtime/teia/service/webchat.lua`, `webchat_acp.lua`, `webchat_assets.lua`, `webchat_cli.lua`, `webchat_codex.lua`, `webchat_plans.lua`, `webchat_sketches.lua`, `webchat_subagents.lua`, `webchat_widgets.lua` | Workspaces, projects, and page conversations: turns, ACP/CLI/Codex direct chats, bot assets, plans, sketches, subagents, widgets, approvals, layout |
| `runtime/teia/service/tasks.lua`, `settings.lua` | The workers as the page shows them, what waits for the user, one worker in detail; what Settings shows |
| `runtime/teia/service/canvas_tools.lua`, `bot_assets.lua`, `blocks.lua`, `block_types.lua` | What the editor adds to the agent (tool groups, role, skills); the tools for sketches, widgets and blocks; the catalog of artifact/plugin types the page can show, with the built-in ones marked native |
| `runtime/teia/service/assistant.lua`, `admin_tools.lua` | The editor's assistant: the global bot with no workspace, its soul, groups and policy; the `admin` tool group that creates and organizes workspaces, projects and bots, every write always asked with the kind `canvas` |
| `runtime/teia/service/plugins.lua`, `plugin_rules.lua`, `plugin_tools.lua`, `ui/rule_form.js`, `docs/PLUGINS.md` | Local plugins under `<config dir>/plugins/<id>/` (manifest, view, skill, rules, checksum approval, package tools under `tools/`); delegation rules contributed by a plugin and run in the sandbox; bot tools for plugin documents; the generated form of a rule on the page; the plugins guide |
| `runtime/teia/service/extensions.lua`, `model_filter.lua`, `worker_pick.lua`, `guardrails.lua`, `extension_tools.lua`, `extensions_guide.lua`, `ui/extensions.js` | Extensions on the canvas; the model filter, the worker picker and built-in guardrails (`model-guard`, `protected-paths`, `command-safety`, `prompt-gate`); the chat tools that read and save them; its form and its question; the `guardrails/SKILL.md` built-in skill |
| `runtime/teia/service/workflows.lua`, `workflow_tools.lua`, `ui/workflow.js` | Workflows: runs, steps, questions and schedule; the tools and the skill of the bots; the block |
| `runtime/teia/service/closing.lua`, `ui/closed.js` | When finished workers leave the canvas; the list of closed ones and the questions about them. Deleting all of them at once is `remove_closed` in `tasks.lua` (`POST /api/closed-tasks/remove`) |
| `runtime/teia/service/files_api.lua`, `voice.lua` | Scoped UI file explorer API, local Whisper voice-to-text |
| `runtime/teia/service/pdf_api.lua` | Short-lived URLs for the PDFs the explorer shows in the browser's own viewer; display only |
| `runtime/teia/service/voice_live.lua`, `whisper_server.lua` | Text while the person speaks (pieces, pauses, careful rereading); the whisper-server that keeps the model loaded |
| `runtime/teia/usage.lua`, `skills.lua`, `models.lua` | Usage/quota probes, global skills (built-in and user, the `pdf` one included, each attached to the tool groups it belongs to), provider/agent model discovery |
| `runtime/teia/ui/graph.js`, `physics.js`, `overlay.js` | Organic spring-graph canvas, 2D physics simulation, frosted-glass focus modals |
| `runtime/teia/ui/drag.js`, `screen.js`, `back.js` | Dragging and the two-finger zoom, for every place that drags; what changes on small screens and with a finger; the back button closing what lies over the page |
| `runtime/teia/ui/settings_panel.js`, `settings_*.js` | Settings: the list of tabs, and one component for each (`settings_dev.js` is Developer); what they share is in `settings_fields.js` |
| `runtime/teia/tuning.lua` | Context limit, compaction point and temperature saved for each provider and model |
| `runtime/teia/ui/catalog.js`, `canvas.js`, `sidebar.js`, `focus.js`, `palette.js`, `chat.js`, `workers.js`, `bot.js`, `task.js` | The creation entries of a bot from the artifact/plugin catalog of `/api/home`, and the one small mapping to the call that creates each one; shared icons and helpers, sidebar, Focus mode, `Ctrl+K` palette, conversation window and its workers, bot/task panels; `app.js` joins them |
| `runtime/teia/ui/conversation.js`, `drafts.js`, `copy.js` | Whose conversation it is, and its header and workers in Focus mode and over the canvas; messages not sent yet, kept in the browser; copying |
| `runtime/teia/commands.lua`, `service/webchat_suggest.lua`, `ui/suggest.js` | What `/name` calls (skills and tools in teia, the own commands of an external agent); what the page offers after `@` and `/`; the list over the message |
| `runtime/teia/images.lua`, `service/images_api.lua`, `ui/images.js` | Images of the messages: checked and kept in the database, messages hold their ids; how the page sends them in pieces; pasting and showing them |
| `runtime/teia/ui/plan.js`, `botdoc.js`, `filetree.js`, `filegrid.js`, `explorer.js`, `highlight.js`, `skills_panel.js`, `usage.js` | Interactive plans, bot docs, file tree/grid/explorer, syntax highlighting, skills/tools manager, usage panel |
| `runtime/teia/ui/inbox.js`, `notify.js` | What waits for the user, answered there; the count in the title and the notifications. A hidden page asks only `/api/inbox`, which must not close workers |
| `runtime/teia/ui/installed.js`, `sw.js`, `app/` | The page as an installed app: install tab, service worker (only says that teia is stopped and takes the click on a notification to the page), manifest and icons |
| `runtime/teia/ui/index.html`, `app.css`, `api.js`, `teia_bot.js` | The page's shell and styles; its requests to the server and its token; the floating Teia panel: the editor's assistant in a `<Chat>` of its own, and the point-at-an-element mode |
| `runtime/teia/ui/contextmenu.js`, `picker.js`, `markdown.js` | Right-click menu and prompt modal; choosing the agent and model; Markdown built as elements, never markup |
| `runtime/teia/ui/sketch.js`, `widget.js`, `artifact_shell.js`, `voice.js` | Windows of a sketch and of a sandboxed widget, each with its chat; the shared side-chat base (state, tabs, body); the microphone button |
| `runtime/teia/ui/plugin.js`, `settings_plugins.js` | The window of a plugin (sandboxed view over one JSON document of a bot, its bridge and side chat); the Settings tab that reviews each plugin (manifest, files with SHA-256, skill and view) before installing or revoking it |
| `runtime/teia/ui/pdf.js` | The PDF window: a same-origin iframe with the browser's own viewer, reload and open in a new tab |
| `runtime/teia/boot.lua` | Command line |
| `runtime/teia/mcp.lua`, `mcp_client.lua`, `service/mcp_servers.lua`, `service/mcp_discover.lua`, `ui/settings_mcp.js` | `teia mcp`: MCP server over stdio (stdout carries only the protocol); client MCP stdio/HTTP manager, read-only agent discovery, `/api/mcp/servers` and `/api/mcp/discovered` routes, and Settings MCP tab |
| `runtime/teia/store.lua` | SQLite schema, its upgrades and queries |
| `runtime/teia/prefs.lua`, `turn.lua`, `util.lua` | Preferences saved in `<config dir>/prefs.json`, never keys; what one agent turn undoes when cancelled; shared helpers |
| `runtime/teia/init.lua` | Public script API (`teia.*`) |
| `runtime/teia/future.lua`, `async.lua` | Scheduler; `go`, `wait_all`, `wait_any` (shared with the sandbox) |
| `runtime/teia/acp.lua`, `worker.lua`, `subagent_watch.lua` | ACP JSON-RPC 2.0 client over stdio; queue and lifecycle of external agents; the shared watchdog that keeps a silent parent alive while its subagents' transcripts grow |
| `runtime/teia/changes.lua`, `diff.lua`, `exec.lua`, `outline.lua`, `search.lua`, `symbols.lua` | Git worktrees and task diffs, unified diff, plain commands, code outlines, SQLite FTS5 BM25 search, symbol index of the project and compact repo map |
| `runtime/teia/agent.lua`, `llm.lua`, `chat.lua` | Agent loop, provider client, headless `teia ask` and turn plumbing |
| `runtime/teia/term/` | Terminal front-end (`init.lua`, `chat.lua`, `chat_ui.lua`, `history.lua`, `sessions.lua`, `workers.lua`, `full.lua`, `plain.lua`, `input.lua`, `hl.lua`): interactive `teia chat` REPL |
| `runtime/teia/context.lua` | The model's context window (from the provider or a local server): sizes tool results, pruning and automatic compaction |
| `runtime/teia/instructions.lua` | What goes in every request unasked: the `AGENTS.md` of the project, within a limit, and the role the chosen tools give a conversation |
| `runtime/teia/prices.lua`, `catalog.lua` | Cost estimated from the prices that providers publish; what was last told about the models, kept in files |
| `runtime/teia/effort.lua` | Reasoning effort: what is saved for each agent and model, and the levels a model has (`efforts` of the profile) |
| `runtime/teia/config.lua` | Built-in plus user providers and agents |
| `runtime/teia/bots.lua` | Soul, memory, own directory and reach of the bots; `update_memory`, `write_own_file`, `delete_own_file` |
| `runtime/teia/files.lua`, `delegation.lua` | Access rules shared by the tools and `run_lua` |
| `runtime/teia/policy.lua` | Capability presets (the four levels plus the bot orchestrator, listed by `presets()` for the page) and permission decisions (`allow`, `ask`, `deny`); what a level answers by itself and what a policy says of a question of an agent |
| `runtime/teia/tools.lua`, `tools_fs.lua`, `tools_code.lua`, `tools_agents.lua`, `tools_models.lua`, `tools_search.lua`, `tools_pdf.lua`, `tools_lua.lua` | Model tools: FS/outline, direct code edits/commands, delegation/agents, models, FTS5 search (`search_knowledge`, also `symbols` and `map` scopes), PDF text, `run_lua` |
| `runtime/teia/pdf.lua` | The text and page count of a PDF through poppler's `pdftotext` and `pdfinfo`, when installed: page specs, clamping and scanned detection |
| `runtime/teia/edit.lua` | Literal replacement and its guiding errors, shared by `edit_file` and `edit_widget` |
| `runtime/teia/tools_user.lua` | Self-made tools: `save_tool`, loading, `teia tools` |
| `runtime/teia/runlua.lua`, `sandbox.lua` | Outer and inner sides of `run_lua` and self-made tools |
| `runtime/teia/agents/`, `providers/` | One file per built-in |

## Security invariants

Changes that touch these need a test that tries to break them.

- The boundary of `run_lua` is the **process**, not the Lua environment. Treat every message from the
  child as hostile and validate it in `runlua.lua`. If the lockdown fails, nothing runs.
- Every path from a model goes through `files.resolve`; every delegation through `delegation.plan`
  and `delegation.authorize`. Do not add a second way in. Their requests pass `delegation.requests` first.
  `delegation.choose` and `delegation.gate` may refuse a worker or change its agent there, and never let one through.
- Extensions (`service/extensions.lua`, guide `docs/EXTENSIONS.md`) are never written by a widget, `save_block`
  or the blocks API: the page's own form writes them, and only the types that opt in with `tool_write` + `describe`
  can be written from a chat, by `save_workflow` (whole code shown) and `save_extension` (model filters and worker pickers). Both declare
  `write_prompt_state`, ask with an options table so no approval level answers silently, validate before asking and
  re-check after, reach only the bot's own key, the current conversation and the workspace one, and never `always`
  (which would skip the user's question about who runs a task). One that cannot be read refuses.
- A workflow runs in the process of `run_lua`, with its rules. A bot cannot start one. `flow.fetch` only reads the sites
  of its settings over https and follows no redirect; workers of a run that began by itself are always asked.
- Plugins (`service/plugins.lua`, guide `docs/PLUGINS.md`) are read only from `<config dir>/plugins/<id>/`, and never
  through a link. Approval is the SHA-256 of an unambiguous serialization of the manifest, the view, the skill, the tool
  files and the rule files (plus a per-file map) in `store.setting("plugins")`: any change on disk returns one to
  `pending`, drops its skill from `@skills/` and refuses its view and its tools (a package tool re-checks the plugin on
  disk on every call). Approving requires the checksum the user reviewed, and runs the test of every tool and every rule
  in the sandbox first: a platform without one cannot approve a plugin that has either. A phone may read the list, the review and the
  view but never approve or revoke. Only the page approves or revokes. Documents of a plugin are
  `@me/docs/plugins/<id>/<slug>.json`, written by `save_plugin` alone, under `write_home`.
- Rules of an approved plugin (`on: "delegate"` or `on: "tool_call"`) run pure in `run_lua` and answer a table (`{ decision = "allow" }` or
  `{ decision = "deny", reason = "..." }`); `on: "delegate"` rules with the explicit `delegate.rewrite` permission may also return
  `rewrite` or `ask` (changing only `agent`, `model`, and `effort`, validated by the core, running before deny-only rules and
  re-checked against policy). Other rules may only refuse a plan or tool call, never change it, and one that is missing an
  answer, errors or times out refuses. The plugin is re-read before each run and must still be approved with the same
  checksum, or the rule refuses and names the block to turn off. A rule is not a security boundary: it does not apply to
  `teia chat`, `teia mcp`, `run_lua` scripts or the subagents an external CLI starts on its own. At most 4 active rules
  per delegation or tool call; any active delegate rule forces `o.alone`. Built-in guardrails (`service/guardrails.lua`)
  apply on the same hooks and scopes (`chat`, `bot`, `all:<workspace>`).
- A step that started a worker or a conversation never runs again by itself after a crash: the user decides.
- A bot reaches only the projects connected to it (`ctx.roots`, read from the store on every use) and the
  tasks of its own conversations. Outside of them access is refused, not asked.
- A bot also reads its own directory (`ctx.home`, `@me/`) and writes there only through the tools in
  `bots.lua`, never through links; agents cannot be started in it. What reaches later prompts (memory,
  skills) always asks and shows the exact text. Do not put names or contents of `docs/` and `history/` in the prompt.
- The `AGENTS.md` of a project is the only file of it that enters a prompt by itself: a regular file really inside the
  project, and only when the policy allows `read_project`. It is a file of the project like any other, so the approval level decides who may edit it.
- Self-made tools are data to the core: it parses `tool.json` and never loads `run.lua` or `test.lua`
  outside the sandbox. Installing one needs a passing test and an explicit approval that shows
  everything the model will see later.
- `teia ui` listens on loopback, and on a private address only while the user has the local network turned on
  (Phone access), always over TLS. C refuses any other address and any peer outside private networks. It checks `Host` and `Origin`. Without the token it gives nothing
  from the database and starts nothing. Only `POST` with a JSON body acts. The token of the
  daemon never goes to its log or to a command line: `teia open` passes a code that works once, for one
  minute (10 with `--link`, which opens no browser). The installed app keeps a key (`app_key` in `settings`) that only gets the token and can be removed.
  The page builds elements from text, never markup, `markdown.js` included.
- Besides those, `teia ui` answers only to the name Tailscale Serve forwards, for the account of this computer
  (`Tailscale-User-Login`, never Funnel), over https. In both ways of a phone the token is refused: each phone has its own key, given
  for a code shown on the computer, and cannot give access to others. A key of one way does not work in the other, and a
  request of either is never taken for a local one. The authority of teia signs only private addresses and `.local`
  names, and its key (`lan` in `settings`) never leaves the database.
- The runtime tree (`core.runtime`) is `$TEIA_RUNTIME`, or `runtime/` or `../share/teia/runtime` from the binary. One
  found without the variable must belong to the user or root and not be writable by group or others, or teia does not start.
- `require` finds `teia.*` only there: never in `<config dir>/runtime/`, the current directory, the directory of a script,
  `LUA_PATH` or `LUA_CPATH`. One that is missing or does not load is an error, not a reason to look elsewhere.
- Files of the page are served without the token: only plain names of known types, never through links that
  leave their directory. The only service worker is the shipped `sw.js`, and it stores nothing. Those of the user run with all the page can do, so `edit_file` and `write_file`
  always ask there, whatever the approval level, and `/safe/` never serves them.
- Approval is asked on the terminal or on the page, one question at a time, and an answer names the
  question it is for. With neither (`teia ask`, scripts), the answer is no. A CLI agent asks through the
  `approvals` of its profile (`claude.lua`); one without them runs read-only when the level is **Ask**. A worker asks the same way, only when
  `worker.interactive` says that a page is there to answer (`Worker:answer`).
- Text from models and workers goes through `util.printable` before it reaches the terminal, and
  through `util.utf8` before it reaches JSON.
- API keys come from environment variables. Never print, store or pass them to workers explicitly.

## Pitfalls

- `error("message", 0)` is for the user or the model and shows no traceback. Plain `error("message")`
  adds `file:line:` and is for bugs.
- Functions that wait (`teia.sleep`, `w:wait`, `Future:wait_done`) only work inside a task started by
  `future.go` / `teia.go`.
- An error inside a C callback ends the process on purpose. Catch it in Lua if it is expected.
- A `tool_call` without an answer makes providers reject the history; see `repair` in `agent.lua`.
- `changes.lua` must never write in the repository of the user: its index and objects go to a temporary directory.
- A worker stores its result before the diff is ready; its future resolves after. Nothing in Lua is scheduled
  once teia is stopping.
- `chats.workspace_id` may be NULL (terminal, removed workspace): the conversation shows in every workspace
  that holds its project, and the first to send from joins it.
- The page refers to its own files with relative paths: an absolute one breaks `/safe/`.
- Schema changes in `store.lua` must bump `VERSION` and upgrade old databases (`upgrade`, `tests/daemon.py`).
- `ctx.cwd` is nil for a bot, which has several projects: turn paths from a model into real ones with `files.lua`.
- The daemon serves many projects: use `ctx.cwd` or the directory of the conversation, never `core.cwd()`.

## Skills

`.agents/skills/` holds step-by-step guides (`.claude/skills` links to the same directory):

- `teia-cli`: run teia from another agent and read its results
- `teia-scripts`: write orchestration scripts
- `teia-extend`: add an agent, a provider or a tool

Update the skill, README.md and this file when you change behavior they describe.
