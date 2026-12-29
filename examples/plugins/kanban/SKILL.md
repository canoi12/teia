# Kanban

Kanban is a small task board a bot keeps as one JSON document. Each bot has its own board per document
slug, shown in a sandboxed window and editable by the bot through the plugin tools.

## Where a board lives

A board is `@me/docs/plugins/kanban/<slug>.json`, where `slug` matches `^[A-Za-z0-9_-]+$` and is up to
60 characters. The file holds one JSON object of at most 64 KB. A missing file means an empty board; the
page treats it as `{}`.

## Document schema

```json
{
  "title": "My board",
  "cards": [
    { "id": "c1", "text": "Write the parser", "column": "doing" },
    { "id": "c2", "text": "Ship it", "column": "backlog" }
  ]
}
```

- `title` (optional): string shown at the top of the board. Defaults to `Kanban` when absent.
- `cards` (optional): list of cards. `id` is a short string such as `c1`, unique in the document;
  `text` is the card body; `column` is `backlog`, `doing` or `done`. A card with an unknown or missing
  column is shown under `backlog`.

The board adds cards with ids `c<N>`, numbering after the highest `c<N>` already present.

## Reading and writing

- Read the whole document with `read_plugin(id="kanban", slug="<slug>")`. If it does not exist yet, the
  tool tells you to read this skill; start from `{}`.
- Write the whole new document with
  `save_plugin(id="kanban", slug="<slug>", data="<the full JSON as a string>")`. The `data` argument is
  the complete new object, not a patch, and must be valid JSON of at most 64 KB. Saving replaces the
  file, so read it first, change what you need and write all of it back.
- List approved plugins with `list_plugins` when you are unsure of the id.

## The add_card tool

`kanban__add_card` appends one card and returns the new document as JSON. It takes:

- `data` (required): the current board as JSON; use `{}` for an empty or missing board.
- `text` (required): the card text.
- `column` (optional): `backlog` (default), `doing` or `done`.

It reads no file: pass it what `read_plugin` returned, then save the result with `save_plugin`, for
example `save_plugin(id="kanban", slug="today", data=<the tool's return value>)`. When you only need to
rewrite a card or move one, edit the JSON you read and save it directly.

## The guard rule

The plugin ships a delegation rule, `kanban/guard`. When it is connected on the canvas and its
`block_edits` setting is on, a worker that would edit files is refused before it starts. It is advice
the user attaches to a bot, a conversation or the workspace; it changes nothing about how you read or
save a board.
