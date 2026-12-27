# Architecture: Core vs Web IDE

teia is split into three distinct layers so the headless agent runtime and the visual web IDE can
evolve independently without leaking responsibilities across the boundary.

## Layers

```
runtime/teia/        Core agent runtime (headless: CLI, scripts, MCP, workers, tools)
runtime/teia/web/    Web server & IDE backend (HTTP routes, daemon, canvas, voice, UI blocks)
runtime/teia/ui/     Web frontend (Preact + htm, Living Organic Graph canvas, panels, editors)
```

### 1. Core Agent Runtime (`runtime/teia/`)

Everything required to run teia as a standalone terminal agent, script runner, or MCP server:
- Scheduler & primitives: `boot.lua`, `init.lua`, `future.lua`, `async.lua`, `config.lua`, `prefs.lua`, `util.lua`
- Storage & git: `store.lua`, `changes.lua`, `diff.lua`, `exec.lua`, `outline.lua`, `search.lua`
- Agent loop & providers: `agent.lua`, `instructions.lua`, `llm.lua`, `turn.lua`, `chat.lua`, `models.lua`, `usage.lua`, `providers/`
- Delegation & external agents: `worker.lua`, `acp.lua`, `delegation.lua`, `agents/`
- Tools & isolation: `files.lua`, `tools.lua`, `tools_*.lua`, `edit.lua`, `runlua.lua`, `sandbox.lua`, `skills.lua`, `mcp.lua`
- Bots & orchestration: `bots.lua` (identity, soul, memory, project roots, skills, and orchestration plans)

**Reasoning:** `llm.lua` keeps what a model sends as reasoning (`reasoning_content`, `reasoning`,
`reasoning_details`) and `agent.lua` returns it, unchanged, to the same provider only; requests
without tools carry none, and local servers get only that of tool calls. A request refused over
reasoning is repeated once, with a placeholder or without reasoning, and that is remembered per
provider until teia exits. The page does not show it.

**Dependency rule:** Core modules MUST NEVER `require("teia.web.*")`. Running `teia chat`,
`teia ask`, `teia script.lua`, or `teia mcp` loads zero web server, daemon, or UI code.

### 2. Web / IDE Backend (`runtime/teia/web/`)

Loaded lazily by `boot.lua` only for `teia ui`, `teia daemon`, and `teia open`:
- `ui.lua` — loopback HTTP server, token/origin checks, static asset serving, route dispatch
- `ui_files.lua` — finds the files of the page: the user's first, then the shipped ones
- `daemon.lua` — systemd user service management, `teia open` and `teia phone`
- `phones.lua` — phones, by the local network or Tailscale Serve: setup, who is let in, codes and keys
- `lan.lua` — the page in the local network: turning it on, teia's own certificates, the address
- `qr.lua` — QR codes for short texts
- `webchat.lua`, `webchat_acp.lua`, `webchat_cli.lua` — browser-facing conversation turns and workspace state
- `webchat_plans.lua`, `webchat_sketches.lua`, `webchat_widgets.lua` — interactive IDE block backends
- `bot_assets.lua` — UI-only bot asset storage (avatar, sketches, widgets) and the sketch and widget tools
- `blocks.lua` — generic workspace/project/bot/widget canvas block store
- `files_api.lua` — scoped file tree/read/write endpoints for the UI explorer and widgets
- `voice.lua` — local Whisper speech-to-text endpoint; falls back to `whisper-cli` for each recording
- `voice_live.lua`, `whisper_server.lua` — text while the person speaks, with the model kept loaded

### 3. Web Frontend (`runtime/teia/ui/`)

Browser UI served from files outside the binary (no build step): `web/ui_files.lua` looks in the
directory of the user first and then in the shipped one, file by file. `themes/teia/` holds the
parts a scene can replace: the icons, the base colors and the files that draw the canvas (bots,
other elements, threads). Other directories of `themes/` with code are scenes: they replace them one
by one. The files of `colors/` in a scene are its themes of colors. `parts.js` loads the parts that
draw and puts the default in place of one that fails; `fx.js` runs them on every frame. One with a
`scene.js` replaces the canvas itself: `scene_view.js` runs it and keeps the labels and windows over
it. The server writes the colors of the chosen theme into `theme.css`, `shades.css` mixes the rest
from them, and `theme.js` gives the page the icons.

## Keeping Core vs IDE Clean (Roadmap)

1. **Orchestration stays in Core; UI interactivity lives in `web/`**
   - Capabilities that improve multi-agent orchestration, planning, or token efficiency (such as
     structured plans, soul/memory, skills, and delegation) belong in Core so CLI, scripts, and MCP
     benefit from them too.
   - Purely visual or IDE-specific features (canvas layout, visual styling/avatars, sketches,
     widgets, voice dictation) belong in `web/` and `ui/`.

2. **Decoupled UI-only block storage from `bots.lua`**
   - Purely visual/interactive block persistence (`sketches`, `widgets`, `avatar`) and the sketch and widget tools live in `runtime/teia/web/bot_assets.lua` (and generic canvas blocks in `runtime/teia/web/blocks.lua`), keeping `bots.lua` focused on agent orchestration.

3. **Next: Dynamic Canvas Blocks (workspace / project / widget-spawnable blocks)**
   - Introduce a generic block registry (`runtime/teia/web/blocks/` + `runtime/teia/ui/blocks/`)
     backed by a generic `blocks` store (scoped to a workspace, project, bot, or parent block).
   - Allow Widgets (via `window.teia.blocks.*`) and IDE-level tools to spawn custom blocks directly
     onto the Canvas (for example, a news/research widget spawning clickable story cards on the
     canvas that the user can curate, drag, delete, or turn into a new chat).
