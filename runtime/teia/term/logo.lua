-- The TEIA wordmark drawn in block letters for the chat banner.
-- Plain text only: the caller paints the lines.

local M = {}

-- ANSI Shadow block letters, 28 cells wide and 6 rows tall.
local BLOCK = {
  "████████╗███████╗██╗ █████╗",
  "╚══██╔══╝██╔════╝██║██╔══██╗",
  "   ██║   █████╗  ██║███████║",
  "   ██║   ██╔══╝  ██║██╔══██║",
  "   ██║   ███████╗██║██║  ██║",
  "   ╚═╝   ╚══════╝╚═╝╚═╝  ╚═╝",
}

-- The same word in plain ASCII, 21 cells wide and 5 rows tall.
local ASCII = {
  "##### ##### ###   #  ",
  "  #   #      #   # # ",
  "  #   ####   #  #####",
  "  #   #      #  #   #",
  "  #   ##### ### #   #",
}

-- The wordmark keeps one spare column on the right so its last glyph never
-- sits on the edge of the terminal.
local BLOCK_NEED = 29
local ASCII_NEED = 22

-- Returns the lines of the wordmark that fit in cols, or {} when none do.
function M.lines(cols, is_utf)
  cols = tonumber(cols) or 0
  local art, need = ASCII, ASCII_NEED
  if is_utf then art, need = BLOCK, BLOCK_NEED end
  if cols < need then return {} end
  local out = {}
  for i, line in ipairs(art) do out[i] = line end
  return out
end

return M
