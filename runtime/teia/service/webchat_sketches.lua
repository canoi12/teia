-- Bot sketch CRUD and "Ask bot" prompt builder for `teia ui`.
local bot_assets = require("teia.service.bot_assets")
local bots = require("teia.bots")
local core = require("teia.core")
local util = require("teia.util")
local webchat_assets = require("teia.service.webchat_assets")

return function(deps)
  local bot = deps.bot
  local S = {}

  local base = webchat_assets.crud(deps, {
    list_key = "sketches",
    not_found = "sketch not found",
    fallback = "sketch",
    list = bot_assets.sketches,
    read = bot_assets.read_sketch,
    remove = bot_assets.remove_sketch,
    unique_slug = bot_assets.unique_sketch_slug,
  })

  local function summarize_sketch(data)
    local elems = type(data) == "table" and type(data.elements) == "table" and data.elements or {}
    local by_id, boxes, texts, arrows = {}, 0, 0, 0
    local lines = {}
    for _, el in ipairs(elems) do
      if type(el) == "table" and type(el.id) == "string" then by_id[el.id] = el end
      if type(el) == "table" and el.type == "box" then
        boxes = boxes + 1
        lines[#lines + 1] = ("- Box %s: %q (%d,%d %dx%d)"):format(
          el.id or "?", el.label or "", math.floor(el.x or 0), math.floor(el.y or 0),
          math.floor(el.w or 180), math.floor(el.h or 96))
      elseif type(el) == "table" and el.type == "text" then
        texts = texts + 1
        lines[#lines + 1] = ("- Text %s: %q (%d,%d)"):format(
          el.id or "?", el.label or "", math.floor(el.x or 0), math.floor(el.y or 0))
      elseif type(el) == "table" and el.type == "arrow" then
        arrows = arrows + 1
      end
    end
    for _, el in ipairs(elems) do
      if type(el) == "table" and el.type == "arrow" then
        local src = by_id[el.from] and by_id[el.from].label or el.from or "?"
        local dst = by_id[el.to] and by_id[el.to].label or el.to or "?"
        local lbl = (type(el.label) == "string" and el.label ~= "") and (" [" .. el.label .. "]") or ""
        lines[#lines + 1] = ("- Arrow %s: %s -> %s%s"):format(el.id or "?", src, dst, lbl)
      end
    end
    local head = ("Summary: %d boxes, %d text notes, %d arrows."):format(boxes, texts, arrows)
    if #lines == 0 then return head .. " (empty canvas)" end
    return head .. "\n" .. table.concat(lines, "\n")
  end

  S.list_sketches = base.list
  S.get_sketch = base.get
  S.remove_sketch = base.remove

  function S.create_sketch(bot_id, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    webchat_assets.check_strings(b, { "slug", "title" })
    if b.data ~= nil and type(b.data) ~= "table" then util.raise(400, "data must be an object") end
    local title = (b.title and b.title:match("%S"))
      and util.oneline(b.title, 120):match("^%s*(.-)%s*$") or "Untitled sketch"
    local slug = base.resolve_slug(bot_row, b.slug, title)
    local payload = b.data and {
      version = 1,
      title = b.data.title or title,
      elements = b.data.elements or core.json_array(),
    } or {
      version = 1,
      title = title,
      elements = core.json_array(),
    }
    local saved = bot_assets.save_sketch(bot_row, slug, payload)
    local full = bot_assets.read_sketch(bot_row, saved.slug)
    return { slug = saved.slug, path = saved.path, title = saved.title, data = full.data }
  end

  function S.update_sketch(bot_id, slug, body)
    local bot_row = bot(bot_id)
    body = type(body) == "table" and body or {}
    local data = type(body.data) == "table" and body.data or (body.elements ~= nil and body or nil)
    if type(data) ~= "table" then util.raise(400, "sketch data must be an object") end
    return bot_assets.save_sketch(bot_row, slug, data)
  end

  function S.ask_sketch(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    webchat_assets.require_nonempty_string(b.instruction, "provide an instruction")
    webchat_assets.check_strings(b, { "model", "engine" })
    local _, sk = base.read_existing(bot_id, slug)

    local bot_dir = core.realpath(bots.dir(bot_row)) or bots.dir(bot_row)
    local me_path = "@me/docs/sketches/" .. slug .. ".sketch.json"
    local real_path = bot_dir .. "/docs/sketches/" .. slug .. ".sketch.json"
    local encoded = assert(core.json_encode(sk.data, true))
    local fence = util.fence_for(encoded)
    local prompt = table.concat({
      ("Sketch `%s` (%s) at `%s` (file path: `%s`):"):format(sk.title, slug, me_path, real_path),
      "",
      summarize_sketch(sk.data),
      "",
      "Sketch JSON:",
      fence .. "json",
      encoded,
      fence,
      "",
      "User request:",
      b.instruction,
      "",
      ("If you update the sketch, save valid JSON (elements: box, text, arrow) via `save_sketch(slug=%q, title=..., elements=...)` to `%s` (or write directly to `%s`)."):format(slug, me_path, real_path),
    }, "\n")

    local res = webchat_assets.send_prompt(deps, bot_id, bot_row, b, prompt, true)
    return { slug = slug, chat_id = res.id, id = res.id }
  end

  return S
end
