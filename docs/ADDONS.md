# Add-ons

Add-ons let you install local views and agent skills under your configuration directory without changing teia's own files.

## Folder layout

Each add-on lives in its own directory under `<config dir>/addons/<id>/`:

```
<config dir>/addons/<id>/
  addon.json   # required manifest (<= 8 KB)
  view.html    # required HTML view (<= 100 KB; or the file named by "view")
  SKILL.md     # optional skill for the agent (<= 64 KB; or the file named by "skill")
```

Limits: at most 32 add-ons are loaded. A 33rd and those after it are still listed, but with `state = "problem"` and a message naming the limit, never silently dropped. Symlinks that leave `<config dir>/addons` or the add-on folder are rejected.

## Manifest (`addon.json`)

```json
{
  "id": "kanban",
  "title": "Kanban Board",
  "version": "1.0.0",
  "description": "Track tasks in a board backed by bot JSON documents.",
  "view": "view.html",
  "skill": "SKILL.md",
  "permissions": []
}
```

- `id` (required): string, `^[a-z][a-z0-9_-]*$`, up to 40 characters, must match the folder name.
- `title` (required): non-empty string, up to 120 bytes.
- `version` (optional): string, up to 20 bytes.
- `description` (optional): string, up to 500 bytes.
- `view` (optional): plain file name (no `/`, `\`, or `..`), defaults to `"view.html"`.
- `skill` (optional): plain file name (no `/`, `\`, or `..`), defaults to `"SKILL.md"` when that file exists.
- `permissions` (optional): list of strings. No permission exists yet, so only `[]` is valid.

Unknown keys are ignored. A manifest or file that fails validation marks that add-on with `state = "problem"` and a `problem` message instead of breaking the listing.

## Approval

New add-ons start in `pending` state. `GET /api/addons/<id>/review` shows what is about to be trusted without approving it: the manifest, the view and the skill as text, and the SHA-256 of each file. Approving an add-on stores the SHA-256 of its manifest, view, and skill together (and a per-file map) in the database and registers its skill (if present) at `@skills/addons/<id>/SKILL.md`. `POST /api/addons/<id>/approve` requires the `checksum` that was shown: a missing or malformed one is refused, and a checksum that no longer matches what is on disk is refused with `409`.

Editing `addon.json`, the view, or the skill on disk changes the checksum, which returns the add-on to `pending`, drops its skill from `@skills/`, and requires approval again before its view is served or its tools can access it. Revoking approval has the same effect. Approved skills are registered when the editor starts, not only when the list is first read, so they survive a restart.

## Agent tools and bot documents

The `addons` tool group gives bots three tools (only for approved add-ons):

- `list_addons`: lists approved add-ons with their id, title, description, and whether they have a skill.
- `read_addon(id, slug)`: reads `@me/docs/addons/<id>/<slug>.json` (up to 64 KB), or tells the bot to read `@skills/addons/<id>/SKILL.md` if the document does not exist yet.
- `save_addon(id, slug, data)`: validates that `data` is a JSON object or array (up to 64 KB), checks `write_home` policy/approval, and writes `@me/docs/addons/<id>/<slug>.json`.

## The page

Settings → Add-ons lists what is installed. Each entry can be expanded to review the manifest, the list of files with their sizes and short SHA-256 hashes, the `SKILL.md` and the view; installing sends the checksum of what is on screen, and a changed add-on asks for a new review.

An add-on window shows one document, `@me/docs/addons/<id>/<slug>.json` of a bot: opening that file in the bot's files, on the canvas, opens the window. A missing or empty file is `{}`. The window reads the file again every 2.5 s, so what the bot saves shows up.

The view runs in `<iframe sandbox="allow-scripts">` with `default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:;`: keep scripts and styles inline; there is no network and no `localStorage`. The view, the bridge and the document are sent to the page's frame route together, which takes 160 KB: the limit of the view leaves room for the bridge and the document, but a view near 100 KB with a document near 64 KB still does not fit, and the window then says the two are too large.

### `window.teia`

It exists before the view's scripts run. It is not the widget bridge: no files, commands or blocks.

- `teia.addon`: `{ type, slug, title }`; `type` is the add-on id.
- `teia.data()`: the current document, a copy.
- `teia.saveData(next)`: writes the whole document; `next` is an object or an array of at most 64 KB as JSON. Resolves `{ ok, error? }`. It is refused while the file on disk is not valid JSON.
- `teia.onData(fn)`: `fn(data)` runs when the document changed on disk (not after your own `saveData`). The view decides what to redraw.
- `teia.getState()`, `teia.saveState(obj)`: small view state (32 KB), kept in the browser for each bot, add-on and document.
- `teia.ask(text)`: opens the side chat and sends `text` to the bot.
- `teia.action(name, payload?)`: sends a named action, with an optional JSON payload, to the side chat.

`ask` and `action` take up to 16000 characters, and an action name up to 120.

### What the bot is told

The first message of a side chat (`POST /api/bots/<bot>/addons/<id>/<slug>/ask`, approved add-ons only) names the add-on (title, id) and the document path, gives the action and its payload if there is one, then the user's words, and says to use `read_addon` and `save_addon` and, when the add-on has one, to read its `SKILL.md`. The document itself is not put in the message.
