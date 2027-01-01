-- Pure ANSI/UTF-8 key decoder without I/O.
-- Splits across feed() calls are buffered; a lone Esc is held for esc_ms and
-- emitted by flush() once the timeout elapses.

local core = require("teia.core")

local M = {}

local CSI_KEYS = {
  ["\27[A"] = "up",
  ["\27[B"] = "down",
  ["\27[C"] = "right",
  ["\27[D"] = "left",
  ["\27[H"] = "home",
  ["\27[F"] = "end",
  ["\27[Z"] = "shift-tab",
  ["\27[1~"] = "home",
  ["\27[3~"] = "delete",
  ["\27[4~"] = "end",
  ["\27[5~"] = "page-up",
  ["\27[6~"] = "page-down",
  ["\27[7~"] = "home",
  ["\27[8~"] = "end",
  ["\27[13;2u"] = "shift-enter",
}

local SS3_KEYS = {
  ["\27OA"] = "up",
  ["\27OB"] = "down",
  ["\27OC"] = "right",
  ["\27OD"] = "left",
  ["\27OH"] = "home",
  ["\27OF"] = "end",
}

local PASTE_START = "\27[200~"
local PASTE_END = "\27[201~"

local function utf8_len(b1)
  if b1 < 0x80 then return 1 end
  if b1 >= 0xC2 and b1 <= 0xDF then return 2 end
  if b1 >= 0xE0 and b1 <= 0xEF then return 3 end
  if b1 >= 0xF0 and b1 <= 0xF4 then return 4 end
  return 0
end

local function is_cont(b)
  return b ~= nil and b >= 0x80 and b <= 0xBF
end

-- Creates a stateful decoder.
-- opts.esc_ms (default 30): milliseconds before a lone Esc resolves to "esc".
-- opts.now (default core.hrtime): clock returning milliseconds.
function M.new(opts)
  opts = opts or {}
  local esc_ms = opts.esc_ms or 30
  local now = opts.now or core.hrtime

  local buf = ""
  local in_paste = false
  local paste_buf = ""
  local esc_at = nil

  local obj = {}

  local function decode_esc(events)
    local len = #buf
    if len == 1 then
      if not esc_at then esc_at = now() end
      return false
    end
    local b2 = buf:byte(2)
    if b2 == 0x5B then -- '[' CSI
      local i = 3
      while i <= len do
        local b = buf:byte(i)
        if b >= 0x40 and b <= 0x7E then
          local seq = buf:sub(1, i)
          buf = buf:sub(i + 1)
          esc_at = nil
          if seq == PASTE_START then
            in_paste = true
            paste_buf = ""
          else
            local key = CSI_KEYS[seq]
            if key then
              events[#events + 1] = { key = key }
            else
              events[#events + 1] = { key = "unknown", text = seq }
            end
          end
          return true
        elseif b < 0x20 or b > 0x3F then
          -- Unexpected byte inside CSI: emit what we have as unknown and re-sync.
          events[#events + 1] = { key = "unknown", text = buf:sub(1, i - 1) }
          buf = buf:sub(i)
          esc_at = nil
          return true
        end
        i = i + 1
      end
      return false
    elseif b2 == 0x4F then -- 'O' SS3
      if len < 3 then return false end
      local seq = buf:sub(1, 3)
      buf = buf:sub(4)
      esc_at = nil
      local key = SS3_KEYS[seq]
      if key then
        events[#events + 1] = { key = key }
      else
        events[#events + 1] = { key = "unknown", text = seq }
      end
      return true
    elseif b2 == 0x1B then -- Esc followed by Esc
      events[#events + 1] = { key = "esc" }
      buf = buf:sub(2)
      esc_at = (#buf == 1) and now() or nil
      return true
    elseif b2 == 13 or b2 == 10 then
      events[#events + 1] = { key = "alt-enter" }
      buf = buf:sub(3)
      esc_at = nil
      return true
    elseif (b2 >= 0x61 and b2 <= 0x7A) or (b2 >= 0x41 and b2 <= 0x5A) then
      events[#events + 1] = { key = "alt-" .. string.char(b2):lower() }
      buf = buf:sub(3)
      esc_at = nil
      return true
    else
      events[#events + 1] = { key = "unknown", text = buf:sub(1, 2) }
      buf = buf:sub(3)
      esc_at = nil
      return true
    end
  end

  local function decode_one(events)
    if in_paste then
      local s, e = paste_buf:find(PASTE_END, 1, true)
      if s then
        local text = paste_buf:sub(1, s - 1)
        buf = paste_buf:sub(e + 1) .. buf
        paste_buf = ""
        in_paste = false
        events[#events + 1] = { key = "paste", text = text }
        return true
      end
      -- Keep up to #PASTE_END - 1 bytes in paste_buf? No, keep all of paste_buf
      -- until PASTE_END arrives; move incoming buf into paste_buf first.
      return false
    end

    if buf == "" then return false end
    local b1 = buf:byte(1)
    if b1 == 0x1B then
      return decode_esc(events)
    end
    esc_at = nil
    if b1 == 13 or b1 == 10 then
      buf = buf:sub(2)
      events[#events + 1] = { key = "enter" }
      return true
    elseif b1 == 9 then
      buf = buf:sub(2)
      events[#events + 1] = { key = "tab" }
      return true
    elseif b1 == 8 or b1 == 127 then
      buf = buf:sub(2)
      events[#events + 1] = { key = "backspace" }
      return true
    elseif b1 >= 1 and b1 <= 26 then
      buf = buf:sub(2)
      events[#events + 1] = { key = "ctrl-" .. string.char(96 + b1) }
      return true
    elseif b1 < 0x20 then
      buf = buf:sub(2)
      events[#events + 1] = { key = "unknown", text = string.char(b1) }
      return true
    else
      local n = utf8_len(b1)
      if n == 0 then
        buf = buf:sub(2)
        events[#events + 1] = { key = "unknown", text = string.char(b1) }
        return true
      elseif #buf < n then
        return false
      end
      for j = 2, n do
        if not is_cont(buf:byte(j)) then
          buf = buf:sub(2)
          events[#events + 1] = { key = "unknown", text = string.char(b1) }
          return true
        end
      end
      local ch = buf:sub(1, n)
      buf = buf:sub(n + 1)
      events[#events + 1] = { key = "text", text = ch }
      return true
    end
  end

  function obj.feed(a, b)
    local bytes = (a == obj) and b or a
    if type(bytes) == "string" and bytes ~= "" then
      if in_paste then
        paste_buf = paste_buf .. bytes
      else
        buf = buf .. bytes
      end
    end
    local events = {}
    while true do
      if in_paste and buf ~= "" then
        paste_buf = paste_buf .. buf
        buf = ""
      end
      if not decode_one(events) then break end
    end
    return events
  end

  function obj.flush()
    if not in_paste and buf == "\27" and esc_at and (now() - esc_at >= esc_ms) then
      buf = ""
      esc_at = nil
      return { { key = "esc" } }
    end
    return {}
  end

  return obj
end

return M
