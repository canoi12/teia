-- Cell width, tab expansion, elision, and word wrapping for UTF-8 terminal text.
-- Hand-rolled UTF-8 decoder so we never depend on system wcwidth or locale.

local M = {}

local function in_ranges(cp, ranges)
  for i = 1, #ranges, 2 do
    if cp >= ranges[i] and cp <= ranges[i + 1] then return true end
  end
  return false
end

local ZERO_WIDTH = {
  0x0300, 0x036F, -- Combining Diacritical Marks
  0x1AB0, 0x1AFF, -- Combining Diacritical Marks Extended
  0x1DC0, 0x1DFF, -- Combining Diacritical Marks Supplement
  0x200B, 0x200F, -- Zero-width space, joiners, directional marks
  0x202A, 0x202E, -- Bidi embeddings and overrides
  0x2060, 0x206F, -- Word joiner, invisible operators
  0x20D0, 0x20FF, -- Combining Diacritical Marks for Symbols
  0xFE00, 0xFE0F, -- Variation Selectors
  0xFE20, 0xFE2F, -- Combining Half Marks
  0xFEFF, 0xFEFF, -- Zero-width no-break space
  0xE0100, 0xE01EF, -- Variation Selectors Supplement
}

local WIDE = {
  0x1100, 0x115F, -- Hangul Jamo
  0x2329, 0x232A, -- Angle brackets
  0x2E80, 0x303E, -- CJK Radicals, Kangxi, CJK Symbols
  0x3041, 0x33FF, -- Hiragana, Katakana, Bopomofo, Hangul Compat, CJK Compat
  0x3400, 0x4DBF, -- CJK Unified Ideographs Extension A
  0x4E00, 0x9FFF, -- CJK Unified Ideographs
  0xA000, 0xA4CF, -- Yi Syllables and Radicals
  0xA960, 0xA97F, -- Hangul Jamo Extended-A
  0xAC00, 0xD7A3, -- Hangul Syllables
  0xF900, 0xFAFF, -- CJK Compatibility Ideographs
  0xFE10, 0xFE19, -- Vertical Forms
  0xFE30, 0xFE6F, -- CJK Compatibility Forms, Small Form Variants
  0xFF00, 0xFF60, -- Fullwidth ASCII and Punctuation
  0xFFE0, 0xFFE6, -- Fullwidth Symbol Variants
  0x1F300, 0x1FAFF, -- Emoji blocks
  0x20000, 0x2FFFD, -- CJK Unified Ideographs Extensions B-F
  0x30000, 0x3FFFD, -- CJK Unified Ideographs Extension G
}

local function is_cont(b)
  return b ~= nil and b >= 0x80 and b <= 0xBF
end

-- Decodes one UTF-8 codepoint starting at byte index i.
-- Returns next_i, codepoint (or nil if the byte at i is invalid UTF-8).
local function next_char(s, i)
  local b1 = s:byte(i)
  if not b1 then return nil, nil end
  if b1 < 0x80 then
    return i + 1, b1
  elseif b1 >= 0xC2 and b1 <= 0xDF then
    local b2 = s:byte(i + 1)
    if is_cont(b2) then
      return i + 2, (b1 - 0xC0) * 64 + (b2 - 0x80)
    end
  elseif b1 >= 0xE0 and b1 <= 0xEF then
    local b2, b3 = s:byte(i + 1, i + 2)
    if is_cont(b2) and is_cont(b3)
        and not (b1 == 0xE0 and b2 < 0xA0)
        and not (b1 == 0xED and b2 > 0x9F) then
      return i + 3, (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80)
    end
  elseif b1 >= 0xF0 and b1 <= 0xF4 then
    local b2, b3, b4 = s:byte(i + 1, i + 3)
    if is_cont(b2) and is_cont(b3) and is_cont(b4)
        and not (b1 == 0xF0 and b2 < 0x90)
        and not (b1 == 0xF4 and b2 > 0x8F) then
      return i + 4, (b1 - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80)
    end
  end
  return i + 1, nil
end

local function char_width(cp)
  if not cp then return 1 end -- Invalid bytes count as 1 cell each.
  if cp == 9 then return 1 end -- Count tab as 1 cell so unexpanded tabs never measure 0.
  if cp < 0x20 or (cp >= 0x7F and cp < 0xA0) then return 0 end
  if in_ranges(cp, ZERO_WIDTH) then return 0 end
  if in_ranges(cp, WIDE) then return 2 end
  return 1
end

local function match_csi(s, i)
  if s:byte(i) ~= 0x1B or s:byte(i + 1) ~= 0x5B then return nil end
  local j = i + 2
  local len = #s
  while j <= len do
    local b = s:byte(j)
    if b >= 0x30 and b <= 0x3F then
      j = j + 1
    elseif b >= 0x40 and b <= 0x7E then
      return j + 1
    else
      return nil
    end
  end
  return nil
end

local function update_sgr(active_sgr, seq)
  if seq:byte(-1) ~= 0x6D then return active_sgr end
  if seq == "\27[0m" or seq == "\27[m" then return nil end
  return seq
end

function M.strip(s)
  return (tostring(s or ""):gsub("\27%[[0-9:;<=>%?]*[@-~]", ""))
end

function M.width(s)
  s = tostring(s or "")
  local w, i, len = 0, 1, #s
  while i <= len do
    local csi_next = match_csi(s, i)
    if csi_next then
      i = csi_next
    else
      local ni, cp = next_char(s, i)
      w = w + char_width(cp)
      i = ni
    end
  end
  return w
end

function M.expand_tabs(s, tabstop)
  s = tostring(s or "")
  tabstop = (tabstop and tabstop >= 1) and math.floor(tabstop) or 8
  local out, col, i, len = {}, 0, 1, #s
  while i <= len do
    local csi_next = match_csi(s, i)
    if csi_next then
      out[#out + 1] = s:sub(i, csi_next - 1)
      i = csi_next
    else
      local ni, cp = next_char(s, i)
      if cp == 9 then
        local spaces = tabstop - (col % tabstop)
        out[#out + 1] = string.rep(" ", spaces)
        col = col + spaces
      elseif cp == 10 or cp == 13 then
        out[#out + 1] = s:sub(i, ni - 1)
        col = 0
      else
        out[#out + 1] = s:sub(i, ni - 1)
        col = col + char_width(cp)
      end
      i = ni
    end
  end
  return table.concat(out)
end

function M.cut(s, cols)
  s = tostring(s or "")
  cols = math.floor(cols or 0)
  if cols <= 0 then return "", M.width(s) > 0 end
  local w, i, len = 0, 1, #s
  local active_sgr = nil
  while i <= len do
    local csi_next = match_csi(s, i)
    if csi_next then
      active_sgr = update_sgr(active_sgr, s:sub(i, csi_next - 1))
      i = csi_next
    else
      local ni, cp = next_char(s, i)
      local cw = char_width(cp)
      if w + cw > cols then
        local head = s:sub(1, i - 1)
        if active_sgr then head = head .. "\27[0m" end
        return head, true
      end
      w = w + cw
      i = ni
    end
  end
  return s, false
end

function M.elide(s, cols)
  s = tostring(s or "")
  cols = math.floor(cols or 0)
  if cols < 1 then return "" end
  if M.width(s) <= cols then return s end
  local prefix = M.cut(s, cols - 1)
  return prefix .. "…"
end

local function wrap_line(s, cols, out)
  if s == "" then
    out[#out + 1] = ""
    return
  end
  local len = #s
  local line_start = 1
  local line_prefix = ""
  local line_w = 0
  local cur_sgr = nil
  local last_space_i = nil
  local last_space_next = nil
  local last_space_sgr = nil
  local trailing_empty = false
  local i = 1
  while i <= len do
    local csi_next = match_csi(s, i)
    if csi_next then
      cur_sgr = update_sgr(cur_sgr, s:sub(i, csi_next - 1))
      i = csi_next
    else
      local ni, cp = next_char(s, i)
      local cw = char_width(cp)
      if cp == 0x20 then
        if line_w + 1 > cols then
          local piece = line_prefix .. s:sub(line_start, i - 1)
          if cur_sgr then piece = piece .. "\27[0m" end
          out[#out + 1] = piece
          line_prefix = cur_sgr or ""
          line_start = ni
          line_w = 0
          last_space_i = nil
          last_space_next = nil
          last_space_sgr = nil
          trailing_empty = (ni > len)
          i = ni
        else
          last_space_i = i
          last_space_next = ni
          last_space_sgr = cur_sgr
          line_w = line_w + 1
          i = ni
        end
      elseif line_w + cw > cols then
        if last_space_i then
          local piece = line_prefix .. s:sub(line_start, last_space_i - 1)
          if last_space_sgr then piece = piece .. "\27[0m" end
          out[#out + 1] = piece
          line_prefix = last_space_sgr or ""
          line_start = last_space_next
          i = last_space_next
          cur_sgr = last_space_sgr
          line_w = 0
          last_space_i = nil
          last_space_next = nil
          last_space_sgr = nil
          trailing_empty = (line_start > len)
        elseif i > line_start then
          local piece = line_prefix .. s:sub(line_start, i - 1)
          if cur_sgr then piece = piece .. "\27[0m" end
          out[#out + 1] = piece
          line_prefix = cur_sgr or ""
          line_start = i
          line_w = 0
          trailing_empty = false
        else
          -- A wide character on cols == 1 still must make forward progress.
          local piece = line_prefix .. s:sub(line_start, ni - 1)
          if cur_sgr then piece = piece .. "\27[0m" end
          out[#out + 1] = piece
          line_prefix = cur_sgr or ""
          line_start = ni
          line_w = 0
          trailing_empty = false
          i = ni
        end
      else
        line_w = line_w + cw
        i = ni
      end
    end
  end
  if line_start <= len then
    out[#out + 1] = line_prefix .. s:sub(line_start)
  elseif trailing_empty or #out == 0 then
    -- Keep a trailing-space boundary wrap as an extra empty line so the
    -- editor cursor has a valid column on the new line.
    out[#out + 1] = ""
  end
end

function M.wrap(s, cols)
  -- Expand tabs first so wrapped lines match terminal tab stops.
  s = M.expand_tabs(s, 8)
  cols = math.floor(cols or 1)
  if cols < 1 then cols = 1 end
  local out = {}
  local pos = 1
  while true do
    local nl = s:find("\n", pos, true)
    if nl then
      wrap_line(s:sub(pos, nl - 1), cols, out)
      pos = nl + 1
    else
      wrap_line(s:sub(pos), cols, out)
      break
    end
  end
  return out
end

return M
