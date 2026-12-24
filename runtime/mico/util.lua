local core = require("mico.core")
local M = {}

-- Troca bytes que nao formam UTF-8 valido; JSON nao aceita o resto.
function M.utf8(s)
  if core.json_encode(s) then return s end
  local out, i, n = {}, 1, #s
  while i <= n do
    local b = s:byte(i)
    local len = b < 0x80 and 1 or b >= 0xC2 and b < 0xE0 and 2 or b >= 0xE0 and b < 0xF0 and 3 or b >= 0xF0 and b < 0xF5 and 4
    local c = len and s:sub(i, i + len - 1)
    if c and #c == len and core.json_encode(c) then
      out[#out + 1] = c
      i = i + len
    else
      out[#out + 1] = "\239\191\189"
      i = i + 1
    end
  end
  return table.concat(out)
end

-- Texto de modelos e workers nao pode mandar sequencias de escape ao terminal.
function M.printable(s)
  return (tostring(s):gsub("[%z\1-\8\11-\31\127]", ""):gsub("\194[\128-\159]", ""))
end

-- Corta em ate n bytes sem partir um caractere.
function M.cut(s, n)
  if #s <= n then return s, false end
  while n > 0 and s:byte(n + 1) >= 0x80 and s:byte(n + 1) < 0xC0 do n = n - 1 end
  return s:sub(1, n), true
end

function M.oneline(s, n)
  local c, was_cut = M.cut(M.printable(s or ""):gsub("%s+", " "), n)
  return was_cut and c .. "..." or c
end

function M.which(bin)
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    local st = core.stat(dir .. "/" .. bin)
    if st and st.type == "file" then return dir .. "/" .. bin end
  end
end

return M
