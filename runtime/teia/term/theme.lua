-- Named ANSI SGR styles for the terminal UI.
-- No fixed color or escape sequence should live outside this module.
--
-- Palette (16-color SGR so terminals keep their own color scheme):
--   dim     2    secondary text
--   bold    1    emphasis
--   accent  36   cyan: interactive highlights
--   ok      32   green: success and approvals
--   err     31   red: errors and denials
--   warn    33   yellow: warnings and pending state
--   code    35   magenta: inline code
--   key     1;36 bold cyan: keybindings
--   badge   1;34 bold blue: labels and tags
--   quote   2;3  dim italic: blockquotes
--   heading 1;37 bold white: section headings
--   link    4;36 underlined cyan: links and paths
--   muted   90   bright black: de-emphasized metadata

local M = {}

M.reset = "\27[0m"

local STYLES = {
  dim = "\27[2m",
  bold = "\27[1m",
  accent = "\27[36m",
  ok = "\27[32m",
  err = "\27[31m",
  warn = "\27[33m",
  code = "\27[35m",
  key = "\27[1;36m",
  badge = "\27[1;34m",
  quote = "\27[2;3m",
  heading = "\27[1;37m",
  link = "\27[4;36m",
  muted = "\27[90m",
}

local colored = true

function M.enabled(is_color)
  if is_color ~= nil then colored = not not is_color end
  return colored
end

local function resolve(style)
  if type(style) ~= "string" then
    error("theme style must be a string", 0)
  end
  local seqs = {}
  for name in style:gmatch("%S+") do
    local s = STYLES[name]
    if not s then error("unknown theme style: " .. name, 0) end
    seqs[#seqs + 1] = s
  end
  return table.concat(seqs)
end

function M.paint(style, text)
  local seq = resolve(style)
  text = tostring(text or "")
  if not colored or seq == "" then return text end
  return seq .. text .. M.reset
end

function M.new(is_color)
  local on = not not is_color
  return {
    enabled = function(v)
      if v ~= nil then on = not not v end
      return on
    end,
    paint = function(style, text)
      local seq = resolve(style)
      text = tostring(text or "")
      if not on or seq == "" then return text end
      return seq .. text .. M.reset
    end,
  }
end

return M
