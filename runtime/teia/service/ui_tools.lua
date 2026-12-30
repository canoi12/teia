-- The editor tool group: what lets a conversation change the page itself. An overridden file of the
-- page runs unsandboxed in the browser with the session token, so every write declares
-- write_prompt_state (never allow) and is always put to the user, whatever the approval level.
local diff = require("teia.diff")
local edit = require("teia.edit")
local files = require("teia.files")
local future = require("teia.future")
local policy = require("teia.policy")
local skills = require("teia.skills")
local tools = require("teia.tools")
local ui_overrides = require("teia.service.ui_overrides")
local util = require("teia.util")

local MAX_READ = 24000
local MAX_PREVIEW = 20000

tools.register_group({ name = "editor", opt_in = true,
  tools = { "list_ui_files", "read_ui_file", "edit_ui_file", "write_ui_file", "revert_ui_file" } })

skills.register("editor/SKILL.md", [[---
name: editor
description: Change the web page itself by overriding its files under <config dir>/runtime/teia/ui/, with a git history and a reload of the page.
---

# Changing the Interface

The page reads two trees with the same layout, file by file:

- `<config dir>/runtime/teia/ui/` — what the user changed or added; it wins.
- `runtime/teia/ui/` beside the binary (or `$TEIA_RUNTIME`) — what teia ships.

Only the files you copy or create live in the user tree; every other file still comes from what teia
ships, so an override does not freeze the page. Lua modules under `teia.*` cannot be overridden this
way: that needs the repository and `teia dev install`.

## Tools
- `list_ui_files(dir?)`: every served file with its state (`shipped`, `overridden`, `user`) and size.
- `read_ui_file(path, offset?, limit?)`: numbered lines, saying whether they are the user's copy or the
  shipped one.
- `edit_ui_file(path, old_text, new_text, replace_all?)`: literal replacement; if there is no override
  yet, the shipped file is copied first.
- `write_ui_file(path, content)`: a new file or a full rewrite.
- `revert_ui_file(path)`: deletes the user's copy so the shipped one shows again.

Every change asks the user with a diff and is kept in a git repository inside the user tree (when git
is installed): one commit per write or revert. The page shows a "Reload the page" chip when the tree
changes, since a browser reload is what picks it up.

## What is safe, what is risky
- Safe: a new theme (`themes/<scene>/colors/<id>.json`), `style.css` of a scene, icons of a theme
  (`themes/<scene>/icons/<name>.svg`), texts, a new scene or a new file of one, and libraries under
  `lib/`.
- Risky: `app.js`, `index.html`, `api.js`, `theme.js`. A broken change there breaks the whole page;
  `/safe/` and `teia open --safe` show the shipped page when that happens.

## House rules
- No fixed colors and no inline SVG in the page: colors and icons come from the theme
  (`var(--name)`, `Svg`). A theme's colors live in its `colors/*.json`, checked when it is read.
- Import other files with relative `./` paths: an absolute path breaks `/safe/`.
- Never set `innerHTML` or `dangerouslySetInnerHTML`; build elements from text.
- The files of the page are served **without** the token, like the rest of the page: never put
  secrets, API keys or private data in them.
- `sw.js` cannot be overridden: the page always serves the worker teia ships.
- A page file may be up to 256 KB and must be text (`html`, `js`, `css`, `json`, `svg`).
- When shell access is available, check JavaScript before saving it:
  `node --input-type=module --check < file.js` (optional).
]], { groups = { "editor" } })

local function deny_write(ctx)
  if policy.decide_for(ctx, "write_prompt_state", "ask") == "deny" then
    error("policy denies write_prompt_state: the interface cannot be changed here", 0)
  end
end

local function ask(ctx, question)
  if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
  if not ctx.approve or not ctx.approve(util.cap_question(question, MAX_PREVIEW), "interface") then
    error("the user did not authorize the change to the interface", 0)
  end
end

-- Calls of one response run in parallel: two changes to one file would both start from the same
-- content and the second would overwrite the first.
local function with_lock(ctx, path, fn)
  local locks = ctx.turn and ctx.turn.locks or {}
  if ctx.turn then ctx.turn.locks = locks end
  local key, mine = util.path_key(path), future.new()
  local before = locks[key]
  locks[key] = mine
  if before then before:wait_done() end
  local ok, res = pcall(function()
    if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
    return fn()
  end)
  if locks[key] == mine then locks[key] = nil end
  mine:resolve(true)
  if not ok then error(res, 0) end
  return res
end

local function origin_note(origin)
  if origin == "shipped" then return "as teia ships it" end
  if origin == "user" then return "your override" end
  return "your override of a shipped file"
end

tools.register({
  name = "list_ui_files", access = "read", web = true,
  description = "Lists the files of the page and, for each, whether it comes from the user's interface overrides or from what teia ships.",
  parameters = {
    dir = { type = "string", description = "Only this directory of the page (default: the whole page)" },
  },
  run = function(a)
    local list, truncated = ui_overrides.list(a.dir)
    if #list == 0 then
      return "(no page files" .. (a.dir and (" under " .. a.dir) or "") .. ")"
    end
    local out = {}
    for i, f in ipairs(list) do
      out[i] = ("- %s [%s, %d bytes]"):format(f.path, f.state, f.size)
    end
    return table.concat(out, "\n")
      .. (truncated and ("\n... (more than %d files; narrow it with dir)"):format(ui_overrides.MAX_LIST) or "")
  end,
})

tools.register({
  name = "read_ui_file", access = "read", web = true,
  description = "Reads a file of the page as numbered lines, saying whether it is the user's copy or the one teia ships.",
  parameters = {
    path = { type = "string", description = "Path of the file inside the page, e.g. \"app.js\"" },
    offset = { type = "integer", description = "First line (default 1)" },
    limit = { type = "integer", description = "Number of lines (default: what fits)" },
  },
  required = { "path" },
  run = function(a, ctx)
    if not ui_overrides.plain(a.path) then
      error("invalid page path: use plain names, without \"..\" or hidden parts", 0)
    end
    if not ui_overrides.TEXT[ui_overrides.extension(a.path)] then
      error(a.path .. " is not a text file of the page", 0)
    end
    local body = ui_overrides.read(a.path)
    if not body then error("no such page file: " .. a.path, 0) end
    local origin = ui_overrides.origin(a.path) or "shipped"
    local max = ctx.max_output or MAX_READ
    return ("# %s (%s)\n"):format(a.path, origin_note(origin)) .. files.numbered(body, a.offset, a.limit, max, max)
  end,
})

tools.register({
  name = "edit_ui_file", access = "write", capability = "write_prompt_state", web = true,
  advice = "read the page file again (read_ui_file) and copy old_text exactly, or rewrite it with write_ui_file",
  description = "Replaces exact literal text in a file of the page, overriding what teia ships. Asks approval with a diff.",
  parameters = {
    path = { type = "string", description = "Path of the file inside the page, e.g. \"app.js\"" },
    old_text = { type = "string", description = "Exact literal text to find and replace" },
    new_text = { type = "string", description = "Replacement text" },
    replace_all = { type = "boolean", description = "Replace every occurrence instead of requiring a unique match" },
  },
  required = { "path", "old_text", "new_text" },
  run = function(a, ctx)
    deny_write(ctx)
    if not ui_overrides.plain(a.path) then
      error("invalid page path: use plain names, without \"..\" or hidden parts", 0)
    end
    if a.old_text == "" then error("old_text cannot be empty", 0) end
    if a.old_text == a.new_text then error("new_text is identical to old_text", 0) end
    return with_lock(ctx, a.path, function()
      local old = ui_overrides.read(a.path)
      if not old then error("no such page file: " .. a.path, 0) end
      local new, n = edit.replace(old, a.old_text, a.new_text, a.replace_all, a.path, true)
      ui_overrides.check_write(a.path, new) -- validate before asking
      ask(ctx, ("Override %s in the interface of the page?\n%s")
        :format(a.path, diff.unified(old, new, a.path, { max_bytes = MAX_PREVIEW })))
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
      if (ui_overrides.read(a.path) or "") ~= old then error(a.path .. " changed while waiting for approval", 0) end
      local res = ui_overrides.write(a.path, new)
      return ("overrode %s (%d replacement%s%s); the page picks it up on reload\n%s"):format(
        a.path, n, n == 1 and "" or "s", res.commit and "" or " (without git history)",
        diff.unified(old, new, a.path, { max_bytes = MAX_PREVIEW }))
    end)
  end,
})

tools.register({
  name = "write_ui_file", access = "write", capability = "write_prompt_state", web = true,
  description = "Creates or overwrites a file of the page in the user's tree, overriding what teia ships. Asks approval with a diff or a preview.",
  parameters = {
    path = { type = "string", description = "Path of the file inside the page, e.g. \"lib/helpers.js\"" },
    content = { type = "string", description = "Full content of the file (text, up to 256 KB)" },
  },
  required = { "path", "content" },
  run = function(a, ctx)
    deny_write(ctx)
    ui_overrides.check_write(a.path, a.content) -- validate before asking
    return with_lock(ctx, a.path, function()
      local old = ui_overrides.read(a.path)
      local question
      if old then
        question = ("Overwrite %s in the interface of the page?\n%s")
          :format(a.path, diff.unified(old, a.content, a.path, { max_bytes = MAX_PREVIEW }))
      else
        question = ("Create %s in the interface of the page?\n%s"):format(a.path, a.content)
      end
      ask(ctx, question)
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
      if (ui_overrides.read(a.path) or "") ~= (old or "") then error(a.path .. " changed while waiting for approval", 0) end
      if a.content == old then return ("no changes: %s already has this content"):format(a.path) end
      local res = ui_overrides.write(a.path, a.content)
      return ("%s %s (%d bytes%s); the page picks it up on reload"):format(
        old and "overwrote" or "created", a.path, #a.content, res.commit and "" or ", without git history")
    end)
  end,
})

tools.register({
  name = "revert_ui_file", access = "write", capability = "write_prompt_state", web = true,
  description = "Deletes the user's copy of a file of the page so the one teia ships shows again. Asks approval with a diff.",
  parameters = {
    path = { type = "string", description = "Path of the overridden file inside the page" },
  },
  required = { "path" },
  run = function(a, ctx)
    deny_write(ctx)
    if not ui_overrides.plain(a.path) then
      error("invalid page path: use plain names, without \"..\" or hidden parts", 0)
    end
    if a.path == "sw.js" then error("sw.js is always served from the tree teia ships", 0) end
    return with_lock(ctx, a.path, function()
      local user = ui_overrides.user_content(a.path)
      if user == nil then error(a.path .. " has no override to revert", 0) end
      local preview
      if ui_overrides.TEXT[ui_overrides.extension(a.path)] then
        local shipped = ui_overrides.read(a.path, true) or ""
        preview = diff.unified(user, shipped, a.path, { max_bytes = MAX_PREVIEW })
      else
        preview = ("(the user's copy has %d bytes and will be deleted)"):format(#user)
      end
      ask(ctx, ("Revert %s to the file teia ships?\n%s"):format(a.path, preview))
      if ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
      if (ui_overrides.user_content(a.path) or "") ~= user then error(a.path .. " changed while waiting for approval", 0) end
      local res = ui_overrides.revert(a.path)
      return ("reverted %s to the file teia ships%s; the page picks it up on reload"):format(
        a.path, res.commit and "" or " (without git history)")
    end)
  end,
})
