# Plugins

Plugins let you install local views and agent skills under your configuration directory without changing teia's own files.

## Built-in plugins

teia ships a few built-in plugins. Widgets and sketches are the ones today: they come with the editor, are always trusted, and are never approved or revoked. Each is taught by a tool group (widgets and sketches) and its skill only reaches conversations that have that group. Settings → Plugins lists them above the installed ones as built in, read-only.

The creation entries on the page (bot menus, the palette, the file browser) come from one catalog the server sends: the native block types and the approved installed plugins, one list for both. A new native plugin adds no page code beyond its own creation call in `runtime/teia/ui/catalog.js`.

## Folder layout

Each plugin lives in its own directory under `<config dir>/plugins/<id>/`:

```
<config dir>/plugins/<id>/
  plugin.json  # required manifest (<= 8 KB)
  view.html    # HTML view (<= 100 KB; optional when "rules" or "tools" are provided)
  SKILL.md     # optional skill for the agent (<= 64 KB; or the file named by "skill")
  tools/       # optional package tools, named in "tools"
    <name>.json      # description, parameters, required, access (<= 4 KB)
    <name>.lua       # its code (<= 16 KB)
    <name>.test.lua  # its test, always required (<= 16 KB)
  rules/       # optional delegation rules, named in "rules"
    <file>.lua       # one rule's code (<= 16 KB)
```

Limits: at most 32 plugins are loaded. A 33rd and those after it are still listed, but with `state = "problem"` and a message naming the limit, never silently dropped. Symlinks that leave `<config dir>/plugins` or the plugin folder are rejected.

## Manifest (`plugin.json`)

```json
{
  "id": "kanban",
  "title": "Kanban Board",
  "version": "1.0.0",
  "description": "Track tasks in a board backed by bot JSON documents.",
  "view": "view.html",
  "skill": "SKILL.md",
  "permissions": ["project.read"],
  "tools": ["move_card", "list_cards"],
  "rules": [
    {
      "id": "limit",
      "title": "Card limit",
      "on": "delegate",
      "run": "limit.lua",
      "settings": [
        { "key": "max", "type": "number", "default": 3 },
        { "key": "action", "type": "select", "options": ["block", "warn"], "default": "block" }
      ]
    }
  ]
}
```

- `id` (required): string, `^[a-z][a-z0-9_-]*$`, up to 40 characters, must match the folder name.
- `title` (required): non-empty string, up to 120 bytes.
- `version` (optional): string, up to 20 bytes.
- `description` (optional): string, up to 500 bytes.
- `view` (optional): plain file name (no `/`, `\`, or `..`), defaults to `"view.html"`. Optional when the plugin provides `rules` or `tools`; still required when `view` is explicitly named or when the plugin has neither `rules` nor `tools`.
- `skill` (optional): plain file name (no `/`, `\`, or `..`), defaults to `"SKILL.md"` when that file exists.
- `permissions` (optional): list of strings, each one of `project.read`, `delegate`, `delegate.rewrite` and `chat.ask`. Anything else is refused, naming the supported ones.
- `tools` (optional): list of up to 8 tool names, each `^[a-z][a-z0-9_]*$` and up to 40 characters, each with its three files in `tools/`.
- `rules` (optional): list of up to 4 rules; see [Rules](#rules).

Unknown keys are an error, including one whose value is `null`: the plugin is listed with `state = "problem"` and a message naming the key and where it was found. The same holds for a rule object, a settings field and a tool spec. A manifest or file that fails validation marks that plugin with `state = "problem"` and a `problem` message instead of breaking the listing.

## Approval

New plugins start in `pending` state. `GET /api/plugins/<id>/review` shows what is about to be trusted without approving it: the permissions it asks for, the manifest, the view, the skill, every tool file and every rule file (with the declared settings fields) as text, and the SHA-256 of each file. When the plugin was approved before, the review also carries `previous`: the stored record (`checksum`, `version`, `permissions`, `at`), so the page can mark a permission that the approved version did not have as new. Approving a plugin stores the SHA-256 of its manifest, view, skill, tool files and rule files together (and a per-file map) in the database and registers its skill (if present) at `@skills/plugins/<id>/SKILL.md`. That skill belongs to the `plugins` group and, when the plugin ships tools, to the plugin's own group (`plugins_<id>`), so it is only listed and attached in conversations that have them. `POST /api/plugins/<id>/approve` requires the `checksum` that was shown: a missing or malformed one is refused, and a checksum that no longer matches what is on disk is refused with `409`.

Editing `plugin.json`, the view, the skill, a tool file or a rule file on disk changes the checksum, which returns the plugin to `pending`, drops its skill from `@skills/`, unregisters its tools, and requires approval again before its view is served or its tools can access it. Revoking approval has the same effect. A package tool re-checks its plugin on disk on every call, so a change is refused and dropped even before anything reads the list. Approved skills are registered when the editor starts, not only when the list is first read, so they survive a restart.

Before a plugin with tools is approved, every `test.lua` runs in the sandbox (`teia --sandbox`) with the same permissions the tool will have; a plugin with a failing test is not approved and the output is shown. The test runs with the plugin's own folder as the project, so it can read the files it ships and nothing of the user's, and it can never start a worker. On a platform without a sandbox a plugin with tools cannot be approved: untested code is never approved.

A plugin with rules is checked the same way. Every `rules/<file>.lua` runs once in the sandbox (`allow = {}`, the same 2 second timeout it runs with at runtime) with a synthetic delegation and the defaults of its declared settings, and it must answer exactly `{ decision = "allow" }` or `{ decision = "deny", reason = "..." }`. Anything else — a runtime error, a timeout, no answer, an unknown decision or a deny without a reason — refuses the approval with the rule named, so a rule that could only fail closed on every real delegation is never installed. On a platform without a sandbox a plugin with rules cannot be approved either.

## Package tools

A plugin may bring its own agent tools. Each tool has three plain files in `tools/`, all confined by the same realpath and symlink rules as the plugin folder (the `tools/` folder itself may not be a link):

- `tools/<name>.json`: `description`, `parameters`, `required`, exactly like a self-made tool's `tool.json`, plus `access` (`read`, `write` or `orchestrate`, default `write`). Any other key is refused.
- `tools/<name>.lua`: the code of the tool. It gets the arguments in `args` and runs in the same isolated sandbox as `run_lua`.
- `tools/<name>.test.lua`: its test, always required. It calls `tool(args)` and checks with `assert`.

Limits: 4 KB for the JSON, 16 KB for the code and 16 KB for the test. At most 8 tools per plugin, each named `^[a-z][a-z0-9_]*$` and up to 40 characters.

An approved plugin registers each tool as `<id>__<name>` (for example `kanban__move_card`), so it can never collide with a built-in, and puts them in one group per plugin, `plugins_<id>`, which a bot can be given like any other group. Under Auto a bot gets it by default when it fits, and it shows up in the Tools popover like the built-in groups. That name is reserved against a self-made tool: if the user already has a tool named `<id>__<name>`, the plugin is listed with `state = "problem"` and a message naming the tool, and is never approved, because registering it would otherwise overwrite the user's tool and revoking the plugin would drop it. Rename the plugin or the tool. A tool of another plugin, or of the editor, is not a collision. The tool's `access` decides the capability it carries: `read` is `read_project`, `write` is `write_project` and `orchestrate` is `run_command`. The `models` and `agents` methods are never reachable.

The `permissions` a plugin was approved with are what its tools may call; anything else fails in the script with a message such as `this script may not call read`. With no permission the tools are pure:

| Permission | What it allows |
|---|---|
| `project.read` | a tool may call `read`, `list`, `find`, `search` |
| `delegate` | a tool may call `spawn`, `cancel` |
| `delegate.rewrite` | a tool gains nothing; an `on: "delegate"` rule may return `decision = "rewrite"` or `decision = "ask"` |
| `chat.ask` | a tool gains nothing; the view may call `teia.ask` / `teia.action` |

Revoking approval, changing any file on disk, or a manifest with a `problem` unregisters the tools and their group at once. Before a tool runs, it re-reads its plugin from disk: one that is pending, revoked, broken or changed at all does not run its code, drops its skill, tools and rules, and the error names the plugin to review again under Settings → Plugins. That is one scan per call, the same price a delegation rule pays.

## Rules

A rule lets an approved plugin refuse an agent delegation. A rule is advice, not an authority: the policy, the questions to the user and the outside-project checks of `delegation.lua` still decide after it, and a rule can only refuse, never allow something the policy would not.

```json
"rules": [
  {
    "id": "limit",
    "title": "Card limit",
    "on": "delegate",
    "run": "limit.lua",
    "settings": [
      { "key": "max", "type": "number", "default": 3 },
      { "key": "action", "type": "select", "options": ["block", "warn"], "default": "block" }
    ]
  }
]
```

- `id` (required): `^[a-z][a-z0-9_]*$`, up to 40 characters, unique in the plugin.
- `title` (required): non-empty string, up to 120 bytes.
- `on` (required): the hook: `"delegate"` (runs before a worker starts) or `"tool_call"` (runs before any model tool executes, receiving `tool = { name, args }` in `args`); anything else is refused.
- `run` (required): plain file name (no `/`, `\`, or `..`) inside the plugin's `rules/` folder, up to 16 KB, read and hashed like any other contributed file. The folder and the files are confined by the same realpath and symlink rules as `tools/`.
- `settings` (optional, may be empty): list of field declarations `{ key, type, label?, default? }`:
  - `key` (required): `^[a-z][a-z0-9_]*$`, unique.
  - `type` (required): `text`, `boolean`, `number`, `select`, or `list` (a list of strings).
  - `label` (optional): text up to 120 bytes, shown in the form.
  - `default` (required in practice): `""`, `false`, `0`, the first option, or `[]`. A `select` also needs `options` (a list of 1 to 20 strings) and its default must be one of them.

An unknown key in a rule object or in one of its settings fields is an error, named in the `problem` message.

Every rule of an approved plugin becomes a canvas extension type named `<plugin-id>/<rule-id>` (for example `kanban/limit`). The type is registered when the plugin is approved and dropped when it is pending, revoked, changed on disk or a problem; a built-in type is never replaced. Neither the registered type nor the page's list of approved plugins moves on its own when a file changes: both wait for the next scan or sync (opening Settings → Plugins, a package tool call, a rule check or the plugin window's Reload). The user connects it to a bot, to one conversation or to the whole workspace, exactly like the Model filter; there is no chat tool for these types. `GET /api/rule-types` lists every registered type with its `name`, `title`, `fields`, the `plugin` that contributed it, and `builtin`.

On the page, a rule is created from the bot menu (connected to that bot), from a conversation menu (connected to that conversation) or from the canvas menu (connected to the whole workspace), next to the built-in Model filter and Workflow entries. It shows up on the canvas as an extension block with the usual On/Off switch and the plugin and rule names; opening it shows a form generated from the declared `settings` fields (text, boolean, number, select or list, one item per line), with Save and Discard, and nothing is sent until Save. A type whose plugin was removed keeps its block, but can only be turned off or deleted, and shows a short message instead of a form.

### The sandbox contract

Just before a worker is authorized, the active rules of the conversation, of its bot and of the whole workspace run, each in the `run_lua` sandbox: pure code (`allow = {}`), a timeout of 2 seconds, no files, no commands, no other worker. At most 4 rules apply to one delegation; more refuse it and name the limit. If any rule is active, the worker is forced alone (`o.alone`), because its own workers would be out of reach of the rules. Off instances (`meta.off`) are skipped. Rules from plugins with `delegate.rewrite` run before deny-only rules, and policy checks still run after all rules.

The script reads `args` and returns a table:

```lua
-- args = {
--   api = 1,
--   event = "delegate",
--   settings = { ... },              -- the rule's settings for this instance
--   worker = { agent, model, effort, mode, cwd, prompt },
--   context = { bot, chat, workspace, by_user },
-- }
return { decision = "allow" }
-- or
return { decision = "deny", reason = "..." }   -- reason <= 200 bytes
-- or, only for on = "delegate" when the plugin has permission "delegate.rewrite":
return {
  decision = "rewrite",
  worker = { agent = "...", model = "...", effort = "..." }, -- at least one; never mode, cwd, or policy
  note = "...",                                              -- optional, <= 200 bytes
}
-- or
return {
  decision = "ask",
  question = "...",                                          -- <= 400 bytes
  options = {
    { label = "...", agent = "...", model = "...", effort = "..." }, -- 1 to 12 options
  },
  default = 1,                                               -- optional 1-based index
}
```

With `rewrite` or `ask`, only `agent`, `model`, and `effort` may be changed (never `mode`, `cwd`, or `policy`), and every candidate is validated before being applied. `ask` presents the options to the user via `ctx.approve` and refuses if the user declines or if no interactive approval is available.

The rule is fail-closed. Anything that is not a valid decision refuses the worker: a missing or malformed answer, a runtime error, a timeout, a non-table value, a `rewrite`/`ask` without `delegate.rewrite`, or a denial. The message names the rule (`<plugin>/<rule>`), the block id and what went wrong, so the user can turn the block off or fix the plugin. Before running, the plugin is re-read and must still be approved with the same checksum; one that became pending, revoked or broken is refused rather than silently skipped.

A rule is **not** a security boundary. It is not consulted by `teia chat`, by `teia mcp`, by `run_lua` scripts, or by the subagents an external CLI (ACP) starts on its own: it guards the delegations teia itself authorizes. It also does not replace the policy or the approval question.

## Agent tools and bot documents

The `plugins` tool group gives bots three tools (only for approved plugins):

- `list_plugins`: lists approved plugins with their id, title, description, and whether they have a skill.
- `read_plugin(id, slug)`: reads `@me/docs/plugins/<id>/<slug>.json` (up to 64 KB), or tells the bot to read `@skills/plugins/<id>/SKILL.md` if the document does not exist yet.
- `save_plugin(id, slug, data)`: validates that `data` is a JSON object or array (up to 64 KB), checks `write_home` policy/approval, and writes `@me/docs/plugins/<id>/<slug>.json`.

## The page

Settings → Plugins lists what is installed. Each entry can be expanded to review the permissions it asks for (a permission the approved version did not have is marked `new`), the manifest, the list of files with their sizes and short SHA-256 hashes, the `SKILL.md`, the view, every tool file (its JSON, its code and its test) and every rule file (its title, id, hook, file, declared settings fields and code); installing sends the checksum of what is on screen, and a changed plugin asks for a new review.

A plugin window shows one document, `@me/docs/plugins/<id>/<slug>.json` of a bot: opening that file in the bot's files, on the canvas, opens the window. A missing or empty file is `{}`. The window reads the file again every 2.5 s, so what the bot saves shows up. An empty document can be created from the bot's context menu, the sidebar, the palette or the bot panel: one entry per approved plugin (`POST /api/bots/<bot>/plugins/<id>`, refused for a plugin that is not approved), which writes `{}` and opens the window. The documents are listed next to the sketches and widgets wherever those are (the bot card, its panel, the palette); removing one goes through `POST /api/bots/<bot>/plugins/<id>/<slug>/remove`.

The view runs in `<iframe sandbox="allow-scripts">` with `default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:;`: keep scripts and styles inline; there is no network and no `localStorage`. The view, the bridge and the document are sent to the page's frame route together, which takes 160 KB: the limit of the view leaves room for the bridge and the document, but a view near 100 KB with a document near 64 KB still does not fit, and the window then says the two are too large.

### `window.teia`

It exists before the view's scripts run. It is not the widget bridge: no files, commands or blocks.

- `teia.plugin`: `{ type, slug, title }`; `type` is the plugin id.
- `teia.data()`: the current document, a copy.
- `teia.saveData(next)`: writes the whole document; `next` is an object or an array of at most 64 KB as JSON. Resolves `{ ok, error? }`. It is refused while the file on disk is not valid JSON.
- `teia.onData(fn)`: `fn(data)` runs when the document changed on disk (not after your own `saveData`). The view decides what to redraw.
- `teia.getState()`, `teia.saveState(obj)`: small view state (32 KB), kept in the browser for each bot, plugin and document.
- `teia.ask(text)`: opens the side chat and sends `text` to the bot. Only defined when the plugin was approved with `chat.ask`.
- `teia.action(name, payload?)`: sends a named action, with an optional JSON payload, to the side chat. Only defined when the plugin was approved with `chat.ask`.

`chat.ask` is the whole difference: without it the bridge does not define `teia.ask` or `teia.action` at all (calling one is a `TypeError`), and the window ignores `teia:plugin:ask` / `teia:plugin:action` coming from the frame. The side chat the user opens and types in by hand is not the bridge and needs no permission.

`ask` and `action` take up to 16000 characters, and an action name up to 120.

### What the bot is told

The first message of a side chat (`POST /api/bots/<bot>/plugins/<id>/<slug>/ask`, approved plugins only) names the plugin (title, id) and the document path, gives the action and its payload if there is one, then the user's words, and says to use `read_plugin` and `save_plugin` and, when the plugin has one, to read its `SKILL.md`. The document itself is not put in the message.
