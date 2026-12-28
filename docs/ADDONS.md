# Add-ons

Add-ons let you install local views and agent skills under your configuration directory without changing teia's own files.

## Folder layout

Each add-on lives in its own directory under `<config dir>/addons/<id>/`:

```
<config dir>/addons/<id>/
  addon.json   # required manifest (<= 8 KB)
  view.html    # required HTML view (<= 256 KB; or the file named by "view")
  SKILL.md     # optional skill for the agent (<= 64 KB; or the file named by "skill")
```

Limits: at most 32 add-ons are scanned. Symlinks that leave `<config dir>/addons` or the add-on folder are rejected.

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

New add-ons start in `pending` state. Approving an add-on stores a checksum of its manifest, view, and skill in the database and registers its skill (if present) at `@skills/addons/<id>/SKILL.md`.

Editing `addon.json`, the view, or the skill on disk changes the checksum, which returns the add-on to `pending`, drops its skill from `@skills/`, and requires approval again before its view is served or its tools can access it. Revoking approval has the same effect.

## Agent tools and bot documents

The `addons` tool group gives bots three tools (only for approved add-ons):

- `list_addons`: lists approved add-ons with their id, title, description, and whether they have a skill.
- `read_addon(id, slug)`: reads `@me/docs/addons/<id>/<slug>.json` (up to 64 KB), or tells the bot to read `@skills/addons/<id>/SKILL.md` if the document does not exist yet.
- `save_addon(id, slug, data)`: validates that `data` is a JSON object or array (up to 64 KB), checks `write_home` policy/approval, and writes `@me/docs/addons/<id>/<slug>.json`.

## Page bridge (not built yet)

The browser-side bridge for rendering add-on views inside `/api/widget-frames` and connecting them to `@me/docs/addons/<id>/<slug>.json` is not implemented yet.
