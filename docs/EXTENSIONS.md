# Extensions

In `teia ui`, an agent reads this same text as the skill `@skills/extensions/SKILL.md`, so `read_file("@skills/extensions/SKILL.md")` works in any project, with no teia repository open. The editor ships the skill: `teia chat` and `teia ask` in a terminal do not have it.

An **extension** adds behavior to a place on the canvas. In code a *type* registers what it does, which settings it takes
and whether a chat may write it. Each *instance* is a canvas block of kind `extension` whose `meta` holds
`{ type, settings }`, connected by its `parent_key` to:

- `bot:<id>` — every conversation of that bot;
- `chat:<id>` — one conversation;
- `all:<workspace>` — every conversation of the workspace;
- `workspace:<n>` (or empty) — connected to nothing: the settings are kept but never used.

The user can also turn one **off where it is**, with the button in its block (`off: true` in `meta`). It keeps its settings
and its place and does nothing: a filter that is off does not count as the filter of that bot or conversation, and a
workflow does not run, by hand or by its schedule. `read_extension` and `read_workflow` say which are off. A chat may edit
one, with approval, and it stays off: there is no tool to turn one on or off, so tell the user to do it.

Three types exist. A type declares what it allows with `many` (several per place), `bots` (only to bots) and `workspace`
(it can be `all:<workspace>`):

| Type | Title | Flags | Can connect to |
|---|---|---|---|
| `model-filter` | Model filter | `workspace` | bot, conversation, `all:<workspace>`; one per place |
| `worker-pick` | Worker picker | `workspace` | bot, conversation, `all:<workspace>`; one per place |
| `workflow` | Workflow | `many`, `bots` | a bot only; several per bot |

The page's own form writes any of them. A chat writes only the types that opted in with `tool_write` + `describe` —
today the model filter and the worker picker, through `read_extension` / `save_extension`. Workflows have their own
`read_workflow` / `save_workflow`.

## Model filter

Before a worker starts, the user says who does it, agent, model and effort, for each task, among the options of its
*kind*. The model that delegates says the kind; it cannot choose who works. An agent and model it names, if they are among
the options of the kind, are only the one marked "suggested" and preselected in the question. When no filter reached by the conversation has options, nothing changes.

### Settings

`settings.types` is a list of kinds. Each kind has a `name`, a `when` (the model decides the kind by this text), a list
of `options` of `{ agent, model, effort }`, and an optional `always` = the number of the option to use without asking.

```json
{
  "types": [
    { "name": "Planning", "when": "delivers a plan or a decision and changes no files",
      "options": [ { "agent": "aranha", "model": "" }, { "agent": "claude", "model": "opus", "effort": "high" } ] },
    { "name": "Implementation", "when": "changes files, few of them, as already described",
      "options": [ { "agent": "aranha", "model": "" } ], "always": 1 }
  ]
}
```

`model: ""` means the agent's default model. `effort` is the reasoning effort and may be left out: then the worker follows
Settings, or goes on with the effort of the session it continues. The same agent and model with two efforts are two
options. Saving refuses an effort that the agent and model do not take, and says which they do; an agent with no such
choice, or a model whose name already sets it (`pi` `provider/model:high`), takes none. If the levels of a model change
later, the closest level below is used and the conversation says so. Limits, checked before anything is asked: up to 8 kinds, any number of options per
kind, `name` 40 bytes, `when` 200 bytes; in an option, `agent` 80 bytes, `model` 200, `effort` 32. Two kinds with the same
name are refused, ignoring case and treating spaces, hyphens and underscores alike (`Simple change`, `simple_change`), as
is the same option twice in a kind. `always` must point to an option
in its own list. A kind with no options is not offered. A conversation's own filter is used before its bot's, and that
before the workspace's; when a conversation and its bot both have one, only the options in both are offered; an option of the bot without an effort allows any.

### Creating one on the canvas

Right-click a bot, a conversation or the canvas and choose **Model filter**. In the block: **Works on** (Nothing (off),
The whole workspace, a bot, a conversation), one fieldset per kind (name, when), one row per option (agent, model and effort, with the levels of that model),
and **Start** (Ask me every time, or Always one option). Save writes it. An empty filter does nothing until a kind has
an option.

### Reading and editing one from a chat

`read_extension` lists the extensions visible here, or shows one by `id`: its type, title, target and whether it is
writable, followed by the model filter's rendering. With `type`, the list has only that type. `save_extension` creates one (`type`, `parent_key`, `settings`) or
replaces one (`id` plus what changes). `settings` always replaces all settings, so send the whole object. A save that
would change nothing is refused.

In the question before workers start, the user can also move a task to another kind, and use one choice for all the
tasks of a kind.

```text
save_extension, creating in a conversation:
{ "type": "model-filter", "parent_key": "chat:7", "title": "Model filter",
  "settings": { "types": [ { "name": "Research", "when": "reads something and reports what it found; changes no files",
    "options": [ { "agent": "aranha", "model": "" } ] } ] } }
```

Two rules the tool enforces: `always` cannot be set from chat (it would skip the user's own question about who runs a
task), and replacing the settings clears any `always` that was there, because the new settings carry none. The user can
mark it again in the answer to a question or in the form.

## Worker picker

The worker picker is the dynamic extension for the same question as the model filter: who does each task. Its
settings carry only the kinds of task (up to 12), with no pre-registered options. The choice of agent, model, effort
and ACP mode is made for each request: from the recent global choices of that kind, filtered and ordered, or by
assembling one by hand. ACP has three states in the answer: absent keeps what the request brought, `true` asks for
ACP where the agent profile supports it, and `false` forces CLI.

```json
{
  "types": [
    { "name": "Planning", "when": "delivers a plan or a decision about what to do; changes no files" },
    { "name": "Test", "when": "runs, writes, or fixes tests and reports the results",
      "always": { "agent": "opencode", "model": "", "effort": "low", "acp": true } }
  ]
}
```

Each kind has a `name` (40 bytes, unique ignoring case and treating spaces, hyphens and underscores alike) and a
`when` (200 bytes, how the model chooses the kind). There are no duplicate or empty names. An optional `always` is an
object `{ agent, model, effort?, acp? }`, validated like an option of the model filter: the agent profile must exist,
`acp: true` requires a profile with ACP, and an `effort` must be accepted by the agent and model. Only the user may
set `always` (the page form or the answer to the question); chat writes refuse it, and replacing the settings clears
any `always` that was there (the approval says so). An `always` skips the question only while it still works right
now: the agent is available, ACP and effort are accepted, the plan passes, and the last task of that agent, model and
ACP combination did not end in `failed`, `timeout`, `idle_timeout` or `output_limit`. When it is unavailable or
failed, the picker falls back to asking.

The question's view lists the available agents with their default model and ACP support, the kinds with their recent
choices already filtered (available agents, supported ACP, accepted efforts, failed combinations last) and marked
`last_failed`, and each task with its kind, prompt, continuation agent and the model's suggestion with `valid` and
`note`. Recent choices are global, kept in the store under `worker-pick-recent`, grouped by the normalized kind name:
up to 8 per kind and 64 kinds (the least recently used kind is dropped). They are deduplicated by agent, model, effort
and ACP state (true, false or absent). A broken stored value reads as empty and never takes the question down.

Precedence: a model filter with options (priority 10) chooses before the worker picker (priority 20). When the model
filter is off or has no options, the worker picker takes over. The worker picker follows the same resolution order
and targets as the model filter (`chat:<id>`, then `bot:<id>`, then `all:<workspace>`). Multi-chat and a global block
are out of scope.

## Workflow

A workflow is one Lua script connected to a bot, run in steps that survive a restart. It is created and edited from a
chat with `save_workflow` and read with `read_workflow`; **the user approves every version, with the whole code**.
`save_extension` refuses a workflow and says to use those two.

- `read_workflow` without `id` lists `- #id title`; with `id` it shows the title, the sites, the schedule, how the last
  run ended, and then the whole code.
- `save_workflow` takes `id` (omit to create), `title` and `code` (both required), `sites` (names `flow.fetch` may
  read) and `at` (`09:00` every day, or `09:00 weekdays`). A bot cannot start one: only the user runs it from its block.
  A scheduled run starts while teia is open; if it was closed at that time, it runs once when teia opens. Workers of a
  run that began by itself always ask.
- Limits: `code` up to 16,000 bytes, and it must compile; up to 20 `sites`, each a plain domain name such as
  `example.com` (no scheme, port or path), and none ending in `.local`, `.localhost` or `.internal`.

## Widgets are not extensions

Widgets live in the bot's own assets, `@me/docs/widgets/<slug>.html`, kept by `service/bot_assets.lua`. A bot changes
them with `save_widget` (new or whole rewrite) and `edit_widget` (a literal replacement); `read_widget` / `list_widgets`
read them. The model is told to **always** use those tools instead of pasting HTML. Their writes go through the bot's
`write_home` policy (not `write_prompt_state`), so its approval level decides whether they ask or are refused. They are
not extensions, and the blocks API and `save_block` never write an extension.

## Who may touch what

For the **model filter** and the **worker picker**, the types a chat may write:

| Caller | `bot:<own>` | `chat:<own>` | `all:<workspace>` | off | another bot |
|---|---|---|---|---|---|
| Bot chat | read/write | read/write | read/write, approval warns | form only | refused |
| Project chat | not visible | read/write | read/write, approval warns | form only | refused |
| Canvas form | write | write | write | write | write (any bot of the workspace) |

For the **workflow**: a bot chat reads and saves its own (`bot:<own>`); `save_workflow` always targets the bot of the
conversation; a project chat has no workflow tools. The form on the canvas edits its name, whole code, sites and
schedule, and connects it to a bot or to nothing; the button in its block turns it off where it is. It is never connected
to a conversation or to `all:<workspace>`.

The invariants, in code:

- The page form writes every extension. Chat reaches only the bot's own key, the current conversation and the workspace
  one; anything else is refused, not asked.
- A chat tool writes only a type that opted in with `tool_write` and a `describe`; unknown or non-opted types are refused.
- Widgets, `save_block` and the blocks API never write an extension: `blocks.update` refuses an extension unless
  `extensions.lua` calls it, and `save_block` cannot create a block of kind `extension`.
- Nothing is saved without the user's approval. Both tools validate before asking, ask with an options table, so no
  approval level can answer silently, and re-check after the answer, in case the block moved or was
  removed. If the user edited it meanwhile, nothing is saved and the tool says so: read it again and redo the change.
- The approval shows what the extension was and what it will be (Before / After), and says the whole workspace when the
  target is `all:<workspace>`.
- Chat never sets `always`, and replacing the settings of a model filter or worker picker clears it.
- Turning on or off, disconnecting and deleting are canvas-only; there is no delete tool.

## Examples

Creating a model filter from a project chat:

```text
read_extension ->
(no extensions here)
Writable here with save_extension: model-filter
save_extension:
{ "type": "model-filter", "parent_key": "chat:7",
  "settings": { "types": [ { "name": "Research", "when": "reads or looks for something and reports what it found; changes no files",
    "options": [ { "agent": "aranha", "model": "" } ] } ] } }
The user sees: Save a new model-filter "Model filter" on chat:7 (this conversation). ... Kinds (1): ...
```

Editing the `when` of an existing filter from a bot chat:

```text
read_extension { "id": 12 } ->
#12 [model-filter] "Model filter"
target: bot:3 (this bot)
writable here: yes

Kinds (2):
1. Planning
   when: ...
save_extension with id 12 and the whole settings, one "when" changed:
{ "id": 12, "settings": { "types": [ { "name": "Planning", "when": "delivers a plan; often ends the task", "options": [ { "agent": "aranha", "model": "" } ] } ] } }
The user sees: Replace model-filter #12 "Model filter" on bot:3 (this bot).
Before: Kinds (2): ... After: Kinds (2): ...
```

Saving a workflow from a bot chat:

```text
read_workflow -> "- #4 Daily news"
save_workflow:
{ "id": 4, "title": "Daily news",
  "sites": ["example.com"],
  "at": "09:00 weekdays",
  "code": "local page = flow.step(\"read\", function() return flow.fetch(\"https://example.com/feed.xml\") end)\nreturn page" }
The user sees: Replace this workflow?

Daily news
sites: example.com
schedule: 09:00, weekdays

<the whole code>
```
