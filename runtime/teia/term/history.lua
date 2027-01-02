-- Build and render a bounded, display-only transcript for resumed chats.
local md = require("teia.term.md")
local util = require("teia.util")
local width = require("teia.term.width")

local M = {}

local function printable(s, limit, utf)
  if type(s) ~= "string" then return "" end
  s = util.printable(s)
  if #s > limit then s = s:sub(1, limit) .. (utf ~= false and "…" or "...") end
  return s
end

function M.build(messages, opts)
  opts = opts or {}
  local max_entries = math.max(1, opts.max_entries or 60)
  local max_text = opts.max_text or 4000
  local max_args = opts.max_args or 400
  local max_result = opts.max_result or 400
  local entries, calls = {}, {}
  for _, m in ipairs(messages or {}) do
    if type(m) == "table" and not m.teia_compacted_ack and not m.mico_compacted_ack then
      if m.role == "tool" then
        local entry = calls[m.tool_call_id]
        if entry then entry.text = printable(m.content, max_result, opts.utf) end
      elseif m.role == "user" then
        local text = type(m.content) == "string" and printable(m.content, max_text, opts.utf) or ""
        if text == "" and type(m.teia_images) == "table" and #m.teia_images > 0 then
          text = #m.teia_images == 1 and "[image]" or ("[" .. #m.teia_images .. " images]")
        end
        if text ~= "" then entries[#entries + 1] = { role = "user", text = text } end
      elseif m.role == "assistant" then
        local text = type(m.content) == "string" and printable(m.content, max_text, opts.utf) or ""
        if text ~= "" then
          entries[#entries + 1] = { role = (m.teia_compacted or m.mico_compacted) and "summary" or "assistant", text = text }
        end
        for _, call in ipairs(m.tool_calls or {}) do
          local f = type(call) == "table" and call["function"] or nil
          if f then
            local entry = { role = "tool", id = call.id, name = printable(f.name, 120, opts.utf), args = printable(f.arguments, max_args, opts.utf) }
            entries[#entries + 1] = entry
            if call.id then calls[call.id] = entry end
          end
        end
      end
    end
  end
  local omitted = math.max(0, #entries - max_entries)
  if omitted > 0 then
    local kept = {}
    for i = omitted + 1, #entries do kept[#kept + 1] = entries[i] end
    entries = kept
  end
  return entries, omitted
end

function M.render(entries, opts)
  opts = opts or {}
  local cols = math.max(1, opts.cols or 80)
  local th, utf = opts.theme, opts.utf ~= false
  local out = {}
  local function add(line, style)
    if style then line = th.paint(style, line) end
    out[#out + 1] = width.elide(line, cols)
  end
  if (opts.omitted or 0) > 0 then
    add((utf and "… " or "... ") .. opts.omitted .. " earlier messages", "dim")
  end
  for _, entry in ipairs(entries or {}) do
    local lines = {}
    if entry.role == "user" then
      local wrapped = width.wrap(entry.text, math.max(1, cols - 2))
      for i, line in ipairs(wrapped) do
        lines[#lines + 1] = i == 1 and (utf and "❯ " or "> ") .. line or "  " .. line
      end
    elseif entry.role == "assistant" then
      local view = md.new({ cols = cols, theme = th, utf = utf, max_lines = 200 })
      view:feed(entry.text)
      lines = view:render()
    elseif entry.role == "summary" then
      lines[#lines + 1] = th.paint("dim", "(summary)")
      local wrapped = width.wrap(entry.text, cols)
      for _, line in ipairs(wrapped) do lines[#lines + 1] = th.paint("dim", line) end
    elseif entry.role == "tool" then
      local label = (utf and "· " or "* ") .. (entry.name or "tool")
      if entry.args and entry.args ~= "" then label = label .. " " .. entry.args end
      lines[#lines + 1] = th.paint("code", width.elide(label, cols))
      if entry.text and entry.text ~= "" then
        local first = entry.text:match("([^\n]*)") or ""
        lines[#lines + 1] = th.paint("dim", width.elide((utf and "  — " or "  - ") .. first, cols))
      end
    end
    if #lines > 0 then
      if #out > 0 and out[#out] ~= "" then out[#out + 1] = "" end
      for _, line in ipairs(lines) do out[#out + 1] = line end
    end
  end
  local max_total = math.max(1, opts.max_total or 600)
  if #out > max_total then
    local skipped = #out - max_total + 1
    local kept = { th.paint("dim", (utf and "… " or "... ") .. skipped .. " earlier lines") }
    for i = skipped + 1, #out do kept[#kept + 1] = out[i] end
    out = kept
  end
  return out
end

return M
