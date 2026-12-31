-- Built-in guides for canvas guardrails (model filters, worker picker + built-in rules) and workflows,
-- split into dedicated skills by tool group. docs/EXTENSIONS.md stays intact on disk.
local skills = require("teia.skills")

skills.register("guardrails/SKILL.md", [=[---
name: guardrails
description: Model filters, worker picker and built-in guardrails: canvas scopes, rules, and editing them from chat.
---

# Guardrails & Model Filters

An extension adds behavior to a place on the canvas as a block of kind `extension` (`meta = { type, settings }`), connected by `parent_key` to:
- `bot:<id>` — every conversation of that bot;
- `chat:<id>` — one conversation;
- `all:<workspace>` — every conversation of the workspace;
- `workspace:<n>` (or empty) — disconnected: settings are kept but never used.

The user can also turn a block **off** (`off: true` in `meta`). It keeps its settings and place and does nothing. Turning on/off, disconnecting, and deleting are canvas-only; there is no delete or toggle tool.

## Model filter (`model-filter`)

One per place (`workspace` flag: may target `bot:<id>`, `chat:<id>`, or `all:<workspace>`). Before a worker starts, the user chooses agent, model, and effort among the options of the task's *kind*. The delegating model names the kind (and may suggest an option), but cannot pick who works.

### Settings
`settings.types` is a list of kinds (up to 8). Each kind has:
- `name` (<= 40 bytes; unique ignoring case, spaces, hyphens, and underscores),
- `when` (<= 200 bytes; how the model chooses the kind),
- `options`: list of `{ agent, model, effort? }` (`agent` <= 80 bytes, `model` <= 200, `effort` <= 32; `model: ""` = agent's default; no duplicate option in a kind; `effort` must be accepted by that agent/model),
- `always` (optional 1-based index into `options` to skip asking).

Resolution order: `chat:<id>` before `bot:<id>` before `all:<workspace>`. When both `chat:<id>` and `bot:<id>` have a filter, only options present in both are offered (a bot option without `effort` allows any).

### Reading and editing from chat
- `read_extension`: lists visible extensions here (filterable by `type`), or shows one by `id` with its target, writability, and rendered settings.
- `save_extension`: creates (`type`, `parent_key`, `title?`, `settings`) or replaces (`id` plus changes). `settings` always replaces the whole object, so send the full `settings`. No-op saves are refused.

```json
{ "type": "model-filter", "parent_key": "chat:7", "title": "Model filter",
  "settings": { "types": [ { "name": "Research", "when": "reads and reports findings; changes no files",
    "options": [ { "agent": "aranha", "model": "" } ] } ] } }
```

## Worker picker (`worker-pick`)

The dynamic alternative to the model filter, one per place (`workspace` flag). Its `settings.types` are only kinds (up to 12), each with `name` (<= 40 bytes, unique by normalized name), `when` (<= 200 bytes), and optional `always = { agent, model, effort?, acp? }`. There are no pre-registered options: for each request the user picks who works, from the recent choices of that kind or by assembling agent, model, effort and ACP. ACP has three states: absent keeps the request's, `true` uses ACP where the profile supports it, `false` forces CLI. Recent choices are global per normalized kind (8 per kind, 64 kinds, in `worker-pick-recent`), filtered to available agents and accepted efforts, with last-failed combinations last; a broken value reads as empty.

`always` is optional, only the user sets it (chat refuses it), and it is used only while the agent is available and the combination is valid and did not just fail; otherwise the picker asks. Resolution order is `chat:<id>` before `bot:<id>` before `all:<workspace>`. A model filter with options wins first; when it is off or empty, the worker picker takes over.

Read and edit it with `read_extension` / `save_extension`, like the model filter:

```json
{ "type": "worker-pick", "parent_key": "chat:7", "title": "Worker picker",
  "settings": { "types": [ { "name": "Research", "when": "reads and reports; changes no files" } ] } }
```

## Built-in guardrails

Registered under plugin `guardrails`, configured via the canvas form (read-only from chat; `save_extension` refuses them):
- `guardrails/model-guard` (`delegate` hook): `blocked_models`, `blocked_agents`, `read_only_agents`.
- `guardrails/protected-paths` (`tool_call` hook): `paths` prefixes, `block_read`.
- `guardrails/command-safety` (`tool_call` hook): `blocked_patterns`.
- `guardrails/prompt-gate` (`delegate` hook): `min_chars`, `edit_only`.

## Security & approval invariants
- Chat reaches only `bot:<own>`, `chat:<own>`, and `all:<workspace>` (project chats cannot see `bot:<own>`); anything else is refused.
- Every write validates before asking, asks the user with Before / After (using an options table so no approval level answers silently; warns when targeting `all:<workspace>`), and re-checks after.
- Chat never sets `always`, and replacing a model filter's or worker picker's `settings` clears any existing `always`.
]=], { groups = { "extensions" } })
