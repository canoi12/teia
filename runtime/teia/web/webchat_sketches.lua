-- Bot sketch CRUD and "Ask bot" prompt builder for `teia ui`.
local bot_assets = require("teia.web.bot_assets")
local bots = require("teia.bots")
local core = require("teia.core")
local util = require("teia.util")

return function(deps)
  local bot = deps.bot
  local refuse = deps.refuse
  local send = deps.send

  local S = {}

  local function sketch_call(fn, ...)
    local ok, res = pcall(fn, ...)
    if ok then return res end
    local msg = tostring(res)
    if msg:find("invalid", 1, true) or msg:find("up to", 1, true) or msg:find("must be", 1, true)
      or msg:find("each sketch", 1, true) or msg:find("arrow element", 1, true) then
      refuse(400, msg)
    elseif msg:find("no such file", 1, true) then
      refuse(404, msg)
    else
      refuse(409, msg)
    end
  end

  local function fence_for(s)
    local max_run = 2
    for ticks in tostring(s or ""):gmatch("(`+)") do
      if #ticks > max_run then max_run = #ticks end
    end
    return string.rep("`", max_run + 1)
  end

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

  function S.list_sketches(bot_id)
    return { sketches = core.json_array(bot_assets.sketches(bot(bot_id))) }
  end

  function S.get_sketch(bot_id, slug)
    return sketch_call(bot_assets.read_sketch, bot(bot_id), slug)
  end

  function S.create_sketch(bot_id, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    if b.slug ~= nil and type(b.slug) ~= "string" then refuse(400, "slug must be a string") end
    if b.title ~= nil and type(b.title) ~= "string" then refuse(400, "title must be a string") end
    if b.data ~= nil and type(b.data) ~= "table" then refuse(400, "data must be an object") end
    local title = (b.title and b.title:match("%S"))
      and util.oneline(b.title, 120):match("^%s*(.-)%s*$") or "Untitled sketch"
    local slug = (b.slug and b.slug ~= "") and bots.slugify(b.slug, "sketch")
      or bot_assets.unique_sketch_slug(bot_row, title)
    local payload = b.data and {
      version = 1,
      title = b.data.title or title,
      elements = b.data.elements or core.json_array(),
    } or {
      version = 1,
      title = title,
      elements = core.json_array(),
    }
    local saved = sketch_call(bot_assets.save_sketch, bot_row, slug, payload)
    local full = sketch_call(bot_assets.read_sketch, bot_row, saved.slug)
    return { slug = saved.slug, path = saved.path, title = saved.title, data = full.data }
  end

  function S.update_sketch(bot_id, slug, body)
    local bot_row = bot(bot_id)
    body = type(body) == "table" and body or {}
    local data = type(body.data) == "table" and body.data or (body.elements ~= nil and body or nil)
    if type(data) ~= "table" then refuse(400, "sketch data must be an object") end
    return sketch_call(bot_assets.save_sketch, bot_row, slug, data)
  end

  function S.ask_sketch(bot_id, slug, b)
    b = type(b) == "table" and b or {}
    local bot_row = bot(bot_id)
    if type(b.instruction) ~= "string" or not b.instruction:match("%S") then
      refuse(400, "provide an instruction")
    end
    if b.model ~= nil and type(b.model) ~= "string" then refuse(400, "model must be a string") end
    if b.engine ~= nil and type(b.engine) ~= "string" then refuse(400, "engine must be a string") end
    local sk = sketch_call(bot_assets.read_sketch, bot_row, slug)
    if not sk.exists then refuse(404, "sketch not found") end

    local bot_dir = core.realpath(bots.dir(bot_row)) or bots.dir(bot_row)
    local me_path = "@me/docs/sketches/" .. slug .. ".sketch.json"
    local real_path = bot_dir .. "/docs/sketches/" .. slug .. ".sketch.json"
    local encoded = assert(core.json_encode(sk.data, true))
    local fence = fence_for(encoded)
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

    local is_acp = type(b.engine) == "string" and b.engine ~= "" and b.engine ~= "teia" and b.engine ~= "mico" and b.engine ~= "aranha"
    local ref = (b.model ~= nil and b.model ~= "") and b.model or (not is_acp and bot_row.model or nil)
    local res = send(nil, { bot = bot_id }, prompt, ref, {
      engine = b.engine,
      approval_mode = b.approval_mode,
      delegate_agent = b.delegate_agent,
      delegate_model = b.delegate_model,
    })
    return { slug = slug, chat_id = res.id, id = res.id }
  end

  function S.remove_sketch(bot_id, slug)
    sketch_call(bot_assets.remove_sketch, bot(bot_id), slug)
    return { ok = true }
  end

  return S
end
