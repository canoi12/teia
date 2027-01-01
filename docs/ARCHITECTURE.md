# Architecture: Agent, Editor Service, Web

teia has three parts in one program, and the page. Each part only knows those below it, so the agent
runs alone and what the editor does is not tied to HTTP.

## Layers

```
runtime/teia/ui/       Page (Preact + htm, Living Organic Graph canvas, panels, editors)
runtime/teia/web/      Web server (routes, access, files and themes of the page, daemon, phones)
runtime/teia/service/  Service of the editor (workspaces, conversations, workers, canvas tools, voice)
runtime/teia/term/     Terminal front-end (`teia chat` REPL; sibling of `service/`/`web/`, uses only the agent)
runtime/teia/          Agent (headless: CLI `teia ask`, scripts, MCP, workers, tools)
```

### 1. Agent (`runtime/teia/`)

Everything required to run teia as a standalone terminal agent, script runner, or MCP server:
- Scheduler & primitives: `boot.lua`, `init.lua`, `future.lua`, `async.lua`, `config.lua`, `prefs.lua`, `util.lua`
- Storage & git: `store.lua`, `images.lua`, `changes.lua`, `diff.lua`, `exec.lua`, `outline.lua`, `search.lua`, `symbols.lua`
- Agent loop & providers: `agent.lua`, `instructions.lua`, `llm.lua`, `turn.lua`, `chat.lua`, `models.lua`, `usage.lua`,
  `context.lua`, `effort.lua`, `tuning.lua`, `prices.lua`, `catalog.lua`, `providers/`
- Delegation & external agents: `worker.lua`, `acp.lua`, `delegation.lua`, `agents/`
- Tools & isolation: `policy.lua`, `files.lua`, `tools.lua`, `tools_*.lua`, `commands.lua`, `edit.lua`, `runlua.lua`,
  `sandbox.lua`, `skills.lua`, `mcp.lua`
- Bots & orchestration: `bots.lua` (identity, soul, memory, project roots, skills, and orchestration plans)

**Reasoning:** `llm.lua` keeps what a model sends as reasoning (`reasoning_content`, `reasoning`,
`reasoning_details`) and `agent.lua` returns it, unchanged, to the same provider only; requests
without tools carry none, and local servers get only that of tool calls. A request refused over
reasoning is repeated once, with a placeholder or without reasoning, and that is remembered per
provider until teia exits. The page does not show it.

**Dependency rule:** the agent never requires `teia.term.*`, `teia.service.*`, or `teia.web.*`;
`term/` requires only the agent (and never `service/` or `web/`); and `service/` never requires `teia.web.*`.
`tests/layers.py` checks these rules. The exception is `boot.lua`, the command line, which loads `teia.term.chat`
for `teia chat` and `service/`/`web/` only for `teia ui`, `teia daemon`, `teia open`, `teia reload`, and
`teia phone`. Running `teia ask`, `teia script.lua`, or `teia mcp` loads none of them.

**What the agent offers to who runs it**, without knowing who that is:
- The turn ui: `text`, `tool`/`tool_end`, `notify`, `retry`, `reason`, `approve` and `used`, all optional for
  whoever draws it. Two UIs implement it: the terminal (`term/`) and the page (`service/webchat.lua`).
- `tools.register`, `tools.register_group`: tools and the group that turns them on. Groups added this way
  are not offered by `teia mcp`. A saved choice that names a group of the editor is kept in the terminal,
  where it allows nothing.
- `instructions.register_builder`, `skills.register`, `bots.register_prompt_hook`: the role those tools give
  a conversation, the skill that teaches them, and lines for the prompt of a bot.
- `delegation.kinds`, `delegation.choose`, `delegation.gate`: the kinds of task that `delegate` asks for; the
  requests of one call together, whose agent and model may be replaced; each plan, before it starts. They may
  wait, and refuse with `error("reason", 0)`; the reason goes to who asked. None approves: policy and
  questions still apply. `service/model_filter.lua` sets them.

### 2. Terminal Front-end (`runtime/teia/term/`)

Interactive REPL for `teia chat`, while headless `teia ask` stays in the agent layer (`chat.lua`):
- `init.lua` — selects the terminal mode (`"plain"` today; a future TUI will sit alongside it)
- `chat.lua` — `teia chat` options, session setup, slash commands, and prompt loop
- `plain.lua` — line-oriented text and approval UI
- `input.lua` — process-wide async `core.stdin` line reader with approval line holding

`term/` uses only the agent layer (`tests/layers.py` enforces this), making it a sibling of the web editor (`service/`, `web/`, `ui/`).

### 3. Editor Service (`runtime/teia/service/`)

- `webchat.lua`, `webchat_acp.lua`, `webchat_cli.lua`, `webchat_codex.lua`, `webchat_suggest.lua`,
  `webchat_subagents.lua` — conversations: turns, queue, approvals, workspaces and layout
- `tasks.lua`, `closing.lua` — workers as the page shows them, what waits for the user, when finished ones leave the canvas;
  `tasks.lua` also deletes all the closed ones of a conversation or a project at once
- `settings.lua` — what Settings shows
- `webchat_plans.lua`, `webchat_sketches.lua`, `webchat_widgets.lua`, `webchat_assets.lua` — plans, sketches and widgets
- `canvas_tools.lua` — what the editor adds to the agent: groups, role and skills of the canvas
- `bot_assets.lua` — avatar, sketches and widgets of a bot, and the sketch and widget tools
- `blocks.lua` — canvas blocks of a workspace, project, bot or widget, and their tools
- `extensions.lua`, `model_filter.lua`, `extension_tools.lua` — extensions: a type registers its settings, what it does and
  whether a chat may write it with `tool_write` + `describe`; each use is a block of kind `extension` with its own settings,
  connected to a bot, a conversation or a workspace, or turned off. `extension_tools.lua` adds the chat tools `read_extension`
  and `save_extension`. The model filter is the first; the guide is `docs/EXTENSIONS.md`, served as the skill
  `extensions/SKILL.md` by `extensions_guide.lua`
- `workflows.lua`, `workflow_tools.lua` — workflows, another extension: a Lua script in steps kept in `workflow_steps`. A
  question ends the process; the answer runs the script again from the start, and finished steps give back what they gave.
  `watch` takes over what a dead teia left and starts what the schedules ask for
- `files_api.lua`, `images_api.lua`, `pdf_api.lua` — files for the explorer and widgets; images of the messages in pieces; short-lived URLs of the PDFs the page shows
- `voice.lua`, `voice_live.lua`, `whisper_server.lua` — speech to text on this computer

### 4. Web Server (`runtime/teia/web/`)

- `ui.lua` — loopback HTTP server, token and origin checks, routes
- `ui_files.lua` — the files and themes of the page: the user's first, then the shipped ones
- `daemon.lua` — systemd user service, `teia open`, `teia reload` and `teia phone`
- `reload.lua` — the daemon side of `teia reload`: checks the new version, waits for who works, starts again
- `phones.lua`, `lan.lua`, `qr.lua` — phones: who is let in, codes and keys, certificates, QR codes

A handler answers with one response string. It may instead return a table `{ head, path, offset, length, size }`,
and `serve.c` streams that file body in `TEIA_STREAM_CHUNK` pieces with HTTP Range; those streams are bounded
by `TEIA_STREAM_IDLE_MS`, `TEIA_STREAM_MAX_MS`, `TEIA_MAX_STREAMS` and `TEIA_MAX_STREAM` (`core.max_stream`
for Lua, which may tighten it, never raise it).

### 5. Page (`runtime/teia/ui/`)

Browser UI served from files outside the binary (no build step): `web/ui_files.lua` looks in the
directory of the user first and then in the shipped one, file by file. `themes/teia/` holds the
parts a scene can replace: the icons, the base colors and the files that draw the canvas (bots,
other elements, threads). Other directories of `themes/` with code are scenes: they replace them one
by one. The files of `colors/` in a scene are its themes of colors. `parts.js` loads the parts that
draw and puts the default in place of one that fails; `fx.js` runs them on every frame. One with a
`scene.js` replaces the canvas itself: `scene_view.js` runs it and keeps the labels and windows over
it. The server writes the colors of the chosen theme into `theme.css`, `shades.css` mixes the rest
from them, and `theme.js` gives the page the icons.

## Keeping the Parts Clean

**Orchestration stays in Core; what the editor adds lives in `service/`.**
- Capabilities that improve multi-agent orchestration, planning, or token efficiency (such as
  structured plans, soul/memory, skills, and delegation) belong in Core so CLI, scripts, and MCP
  benefit from them too.
- Purely visual or IDE-specific features (canvas layout, visual styling/avatars, sketches,
  widgets, voice dictation) belong in `service/` and `ui/`.
