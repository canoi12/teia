-- Full-screen terminal compositor with an in-memory transcript.

local core = require("teia.core")
local width = require("teia.term.width")

local M = {}
local Full = {}
Full.__index = Full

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

local function copy_lines(lines)
  local out = {}
  for i = 1, #(lines or {}) do out[i] = tostring(lines[i] or "") end
  return out
end

function M.new(opts)
  opts = opts or {}
  return setmetatable({
    _out = opts.out or default_out,
    _cols = opts.cols or default_cols,
    _rows = opts.rows or default_rows,
    _paint = opts.paint,
    _timer = opts.timer or core.timer,
    _sync = opts.sync ~= false,
    _paste = opts.paste ~= false,
    _utf = opts.utf ~= false,
    _dim = opts.dim or function(s) return s end,
    _max_transcript = math.max(1, opts.max_transcript or 4000),
    _transcript = {},
    _head = 1,
    _count = 0,
    _tail = {},
    _footer = {},
    _cursor = nil,
    _scroll = 0,
    _last_rows = nil,
    _last_cols = nil,
    _last_height = nil,
    _last_cursor_state = nil,
    _entered = false,
    _closed = false,
    _pending = false,
    _dirty = false,
    _gen = 0,
  }, Full)
end

function Full:enter()
  if self._entered then return end
  self._entered = true
  if core.tty_alt then core.tty_alt(true) end
  self._last_rows = nil
  self._out("\27[?1049h\27[?25l" .. (self._paste and "\27[?2004h" or "") .. "\27[2J\27[H")
  self:paint_now()
end

function Full:leave()
  if not self._entered then return end
  self._entered = false
  self._out((self._paste and "\27[?2004l" or "") .. "\27[?25h\27[?1049l")
  if core.tty_alt then core.tty_alt(false) end
end

local function transcript_line(self, i)
  return self._transcript[((self._head + i - 2) % self._max_transcript) + 1]
end

function Full:commit(lines)
  lines = lines or {}
  for i = 1, #lines do
    if self._count < self._max_transcript then
      local at = ((self._head + self._count - 1) % self._max_transcript) + 1
      self._transcript[at] = tostring(lines[i] or "")
      self._count = self._count + 1
    else
      self._transcript[self._head] = tostring(lines[i] or "")
      self._head = (self._head % self._max_transcript) + 1
    end
  end
  if self._scroll > 0 then self._scroll = self._scroll + #lines end
  self:touch()
end

function Full:live(lines, cursor)
  self._footer = copy_lines(lines)
  self._cursor = cursor and { row = cursor.row, col = cursor.col } or nil
  self:paint_now()
end

function Full:tail(lines)
  self._tail = copy_lines(lines)
  self:paint_now()
end

local function content_lines(self)
  local out = {}
  for i = 1, self._count do out[i] = transcript_line(self, i) end
  for i = 1, #self._tail do out[#out + 1] = self._tail[i] end
  return out
end

function Full:scrolled()
  return self._scroll
end

function Full:scroll_by(n)
  local rows = math.max(1, self._rows() or 24)
  local footer_h = math.min(#self._footer, rows >= 8 and rows - 3 or math.max(1, rows - 1))
  local max_scroll = math.max(0, self._count + #self._tail - (rows - footer_h))
  self._scroll = math.max(0, math.min(max_scroll, self._scroll - (tonumber(n) or 0)))
  self:paint_now()
end

function Full:scroll_page(dir)
  local rows = math.max(1, self._rows() or 24)
  local footer_h = math.min(#self._footer, rows >= 8 and rows - 3 or math.max(1, rows - 1))
  self:scroll_by((tonumber(dir) or 0) * math.max(1, rows - footer_h - 1))
end

function Full:scroll_to_bottom()
  self._scroll = 0
  self:paint_now()
end

function Full:clear()
  self._last_rows = nil
  self._out("\27[2J\27[H")
  self:paint_now()
end

function Full:reset()
  self._transcript = {}
  self._head = 1
  self._count = 0
  self._tail = {}
  self._scroll = 0
  self._last_rows = nil
  self:paint_now()
end

function Full:paint_now()
  local rows = math.max(1, math.floor(self._rows() or 24))
  local cols = math.max(1, math.floor(self._cols() or 80))
  if rows ~= self._last_height or cols ~= self._last_cols then self._last_rows = nil end
  local footer_h
  if rows >= 8 then footer_h = math.min(#self._footer, rows - 3)
  else footer_h = math.min(#self._footer, math.max(1, rows - 1)) end
  footer_h = math.max(0, math.min(rows, footer_h))
  local viewport_h = rows - footer_h
  local content = content_lines(self)
  local max_scroll = math.max(0, #content - viewport_h)
  self._scroll = math.max(0, math.min(max_scroll, self._scroll))
  local frame = {}
  local end_at = #content - self._scroll
  local start_at = end_at - viewport_h + 1
  local pad = math.max(0, 1 - start_at)
  for _ = 1, math.min(viewport_h, pad) do frame[#frame + 1] = "" end
  for i = math.max(1, start_at), end_at do
    if #frame >= viewport_h then break end
    frame[#frame + 1] = content[i] or ""
  end
  while #frame < viewport_h do table.insert(frame, 1, "") end
  if self._scroll > 0 and viewport_h > 0 then
    local label = self._utf and ("↓ " .. self._scroll .. " lines below · PageDown")
      or ("| " .. self._scroll .. " lines below | PageDown")
    frame[viewport_h] = self._dim(label)
  end

  local footer_offset = math.max(0, #self._footer - footer_h)
  for i = footer_offset + 1, #self._footer do frame[#frame + 1] = self._footer[i] end
  while #frame < rows do frame[#frame + 1] = "" end
  while #frame > rows do table.remove(frame, 1) end

  local next_rows = {}
  for i = 1, rows do
    local line = width.cut(frame[i] or "", cols)
    next_rows[i] = line .. "\27[0m"
  end
  local changed = {}
  for i = 1, rows do
    if not self._last_rows or self._last_rows[i] ~= next_rows[i] then changed[#changed + 1] = i end
  end
  local cursor_row, cursor_col
  if self._cursor and self._cursor.row then
    local relative = self._cursor.row - footer_offset
    if relative >= 1 and relative <= footer_h then
      cursor_row = viewport_h + relative
      cursor_col = math.max(1, math.min(cols, math.floor(self._cursor.col or 1)))
    end
  end
  local cursor_state = cursor_row and (cursor_row .. ":" .. cursor_col) or "hidden"
  local cursor_changed = cursor_state ~= self._last_cursor_state
  if #changed > 0 or cursor_changed then
    local buf = { "\27[?7l" }
    if self._sync then buf[#buf + 1] = "\27[?2026h" end
    for _, r in ipairs(changed) do
      buf[#buf + 1] = ("\27[%d;1H\27[2K"):format(r)
      buf[#buf + 1] = next_rows[r]
    end
    if cursor_row then
      buf[#buf + 1] = ("\27[%d;%dH\27[?25h"):format(cursor_row, cursor_col)
    else
      buf[#buf + 1] = "\27[?25l"
    end
    if self._sync then buf[#buf + 1] = "\27[?2026l" end
    buf[#buf + 1] = "\27[?7h"
    self._out(table.concat(buf))
  end
  self._last_rows = next_rows
  self._last_cols = cols
  self._last_height = rows
  self._last_cursor_state = cursor_state
end

function Full:touch()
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
    if self._paint then self:live(self._paint()) else self:paint_now() end
  end)
end

function Full:close()
  if self._closed then return end
  self._closed = true
  self._gen = self._gen + 1
  self._pending = false
  self._dirty = false
  self:leave()
end

return M
