-- Inline terminal compositor: permanent scrollback via commit() and a
-- synchronized, height-capped live footer region via live().

local core = require("teia.core")

local M = {}

local Screen = {}
Screen.__index = Screen

local function default_out(s)
  io.stdout:write(s)
  io.stdout:flush()
end

local function default_cols()
  local c = core.tty_size and core.tty_size(1)
  return c or 80
end

local function default_rows()
  if not core.tty_size then return 24 end
  local _, r = core.tty_size(1)
  return r or 24
end

local function same_lines(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function clip_lines(lines, max_rows)
  local n = #lines
  if n <= max_rows then
    local copy = {}
    for i = 1, n do copy[i] = lines[i] end
    return copy
  end
  -- Keep the tail so the prompt/bottom of the live region stays visible.
  local out = {}
  local start = n - max_rows + 1
  for i = start, n do
    out[#out + 1] = lines[i]
  end
  return out
end

function M.new(opts)
  opts = opts or {}
  return setmetatable({
    _out = opts.out or default_out,
    _sync = opts.sync ~= false,
    _paste = opts.paste ~= false,
    _cols = opts.cols or default_cols,
    _rows = opts.rows or default_rows,
    _paint = opts.paint,
    _timer = opts.timer or core.timer,
    _live = {},
    _cursor_up = 0,
    _entered = false,
    _pending = false,
    _dirty = false,
    _gen = 0,
    _closed = false,
  }, Screen)
end

function Screen:enter()
  if self._entered then return end
  self._entered = true
  self._out("\27[?25l" .. (self._paste and "\27[?2004h" or ""))
end

function Screen:leave()
  if not self._entered then return end
  self._entered = false
  self._out((self._paste and "\27[?2004l" or "") .. "\27[?25h")
end

function Screen:_clear_live_seq()
  local max_rows = math.max(0, (self._rows() or 24) - 1)
  local up = math.max(0, math.min(#self._live, max_rows) - (self._cursor_up or 0))
  local prefix = (self._cursor_up or 0) > 0 and "\r" or ""
  if up > 0 then
    return prefix .. "\27[" .. up .. "A\27[J"
  end
  if #self._live > 0 then
    return prefix .. "\27[J"
  end
  return ""
end

function Screen:clear()
  self._live = {}
  self._cursor_up = 0
  self._out("\27[2J\27[H")
end

function Screen:commit(lines)
  lines = lines or {}
  local buf = {}
  local clear = self:_clear_live_seq()
  if clear ~= "" then buf[#buf + 1] = clear end
  for i = 1, #lines do
    buf[#buf + 1] = lines[i]
    buf[#buf + 1] = "\r\n"
  end
  self._live = {}
  self._cursor_up = 0
  if #buf > 0 then
    self._out(table.concat(buf))
  end
end

function Screen:live(lines, cursor)
  lines = lines or {}
  local max_rows = math.max(0, (self._rows() or 24) - 1)
  -- Hard rule: live region never exceeds rows - 1 lines; slice from the top.
  local next_live = clip_lines(lines, max_rows)
  local next_cursor_up = 0
  local cursor_col = nil
  if cursor and #next_live > 0 and max_rows > 0 then
    local offset = math.max(0, #lines - max_rows)
    local row = cursor.row - offset
    if row >= 1 and row <= #next_live then
      next_cursor_up = #next_live - row + 1
      cursor_col = math.max(1, cursor.col or 1)
    end
  end
  if same_lines(next_live, self._live) and next_cursor_up == (self._cursor_up or 0)
      and cursor_col == self._cursor_col then
    return
  end

  local up = math.max(0, math.min(#self._live, max_rows) - (self._cursor_up or 0))
  local buf = { self._sync and "\27[?2026h" or "" }
  if (self._cursor_up or 0) > 0 then
    buf[#buf + 1] = "\r"
  end
  if up > 0 then
    buf[#buf + 1] = "\27[" .. up .. "A"
  end
  buf[#buf + 1] = "\27[J"
  for i = 1, #next_live do
    buf[#buf + 1] = next_live[i]
    buf[#buf + 1] = "\r\n"
  end
  if next_cursor_up > 0 then
    buf[#buf + 1] = "\27[" .. next_cursor_up .. "A\27[" .. cursor_col .. "G\27[?25h"
  elseif self._cursor_col then
    buf[#buf + 1] = "\27[?25l"
  end
  if self._sync then buf[#buf + 1] = "\27[?2026l" end
  self._live = next_live
  self._cursor_up = next_cursor_up
  self._cursor_col = cursor_col
  self._out(table.concat(buf))
end

function Screen:set_repaint(fn)
  self._repaint = fn
end

function Screen:touch()
  if self._closed then return end
  self._dirty = true
  if self._pending then return end
  self._pending = true
  local gen = self._gen
  self._timer(33, function()
    if self._closed or gen ~= self._gen then return end
    self._pending = false
    if not self._dirty then return end
    self._dirty = false
    local paint = self._repaint or self._paint
    if paint then
      local lines, cursor = paint()
      self:live(lines, cursor)
    end
  end)
end

function Screen:close()
  self._closed = true
  self._gen = self._gen + 1
  self._pending = false
  self._dirty = false
  local clear = self:_clear_live_seq()
  self._live = {}
  self._cursor_up = 0
  self._cursor_col = nil
  if clear ~= "" then self._out(clear) end
  self:leave()
end

return M
