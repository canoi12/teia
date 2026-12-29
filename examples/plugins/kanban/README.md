# Kanban (example plugin)

A one-folder sample that exercises the whole plugin path: a sandboxed view, an agent skill, a package
tool and a delegation rule.

- **View (`view.html`)**: a three-column board (Backlog / Doing / Done). Add a card, move it between
  columns, delete it, and ask the bot to summarise the board. Everything is inline HTML, CSS and JS,
  and it talks to the page only through the `window.teia` bridge. The board is saved through
  `teia.saveData`, and a "Hide Done" toggle uses `teia.getState`/`teia.saveState`.
- **Skill (`SKILL.md`)**: tells a bot the document schema, where the board lives
  (`@me/docs/plugins/kanban/<slug>.json`) and how to read it with `read_plugin` and rewrite it with
  `save_plugin`.
- **Tool (`tools/add_card.*`)**: a sandboxed tool, `kanban__add_card`, that appends a card to a board
  JSON string and returns the new JSON. Its mandatory test runs before approval.
- **Rule (`rules/guard.lua`)**: a pure delegation rule, `kanban/guard`, that refuses workers that would
  edit files while `block_edits` is on.

## Install it

1. Copy this folder to your teia configuration directory, keeping the id as the folder name:
   - Linux: `~/.config/teia/plugins/kanban/`
   - macOS: `~/Library/Application Support/teia/plugins/kanban/`
   - Windows: `%APPDATA%\teia\plugins\kanban\`
2. In teia, open **Settings → Plugins**. The plugin is listed as pending.
3. Press **Review**, read the permissions, the view, the skill, the tool and its test and the rule, then
   press **Install what I reviewed**. Installing runs the tool's test and checks the rule in the
   sandbox first; a failure leaves the plugin pending.
4. Once approved, connect the `kanban/guard` rule from the bot menu, a conversation menu or the canvas
   menu like any other extension, if you want it to refuse editing workers.

## Create a document

A board is one document per bot: `@me/docs/plugins/kanban/<slug>.json`. Create one with **New Kanban**
from the bot's context menu, the sidebar, the palette or the bot panel, then open it to get the board
window. Or let the bot create it: ask it to read `@skills/plugins/kanban/SKILL.md` and then call
`save_plugin(id="kanban", slug="<slug>", data="{}")`.

Editing any file of the plugin on disk changes its checksum and returns it to pending, so review and
install it again.
