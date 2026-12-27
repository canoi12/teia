-- QR codes for short texts (ISO/IEC 18004): byte mode, correction level L, versions 1 to 11 (321 bytes).
local bit = require("bit")
local band, bxor, rshift, lshift = bit.band, bit.bxor, bit.rshift, bit.lshift

-- By version: codewords in all, correction codewords per block, blocks, centers of the alignment patterns.
local VERSIONS = {
  { 26, 7, 1, {} }, { 44, 10, 1, { 6, 18 } }, { 70, 15, 1, { 6, 22 } }, { 100, 20, 1, { 6, 26 } },
  { 134, 26, 1, { 6, 30 } }, { 172, 18, 2, { 6, 34 } }, { 196, 20, 2, { 6, 22, 38 } }, { 242, 24, 2, { 6, 24, 42 } },
  { 292, 30, 2, { 6, 26, 46 } }, { 346, 18, 4, { 6, 28, 50 } }, { 404, 20, 4, { 6, 30, 54 } },
}

local EXP, LOG = {}, {}
do
  local x = 1
  for i = 0, 254 do
    EXP[i], LOG[x] = x, i
    x = lshift(x, 1)
    if x > 255 then x = bxor(x, 0x11D) end
  end
end
local function mul(a, b)
  if a == 0 or b == 0 then return 0 end
  return EXP[(LOG[a] + LOG[b]) % 255]
end

-- The remainder of the data over the generator of this degree (Reed-Solomon).
local function correction(data, degree)
  local gen, root = {}, 1
  for i = 1, degree do gen[i] = i == degree and 1 or 0 end
  for _ = 1, degree do
    for j = 1, degree do gen[j] = bxor(mul(gen[j], root), gen[j + 1] or 0) end
    root = mul(root, 2)
  end
  local rest = {}
  for i = 1, degree do rest[i] = 0 end
  for _, b in ipairs(data) do
    local factor = bxor(b, table.remove(rest, 1))
    rest[degree] = 0
    for i = 1, degree do rest[i] = bxor(rest[i], mul(gen[i], factor)) end
  end
  return rest
end

-- Every codeword, data and correction, in the order they are drawn.
local function codewords(text, version)
  local total, ecc, blocks = unpack(VERSIONS[version], 1, 3)
  local capacity, bits = total - ecc * blocks, {}
  local function put(value, n) for i = n - 1, 0, -1 do bits[#bits + 1] = band(rshift(value, i), 1) end end
  put(4, 4)
  put(#text, version < 10 and 8 or 16)
  for i = 1, #text do put(text:byte(i), 8) end
  put(0, math.min(4, capacity * 8 - #bits))
  put(0, -#bits % 8)
  local data = {}
  for i = 1, #bits, 8 do
    local b = 0
    for j = i, i + 7 do b = b * 2 + bits[j] end
    data[#data + 1] = b
  end
  local pad = 0xEC
  while #data < capacity do data[#data + 1] = pad; pad = bxor(pad, 0xEC, 0x11) end

  local parts, checks, at, short = {}, {}, 1, math.floor(capacity / blocks)
  for i = 1, blocks do -- the last blocks hold what does not divide
    local n = short + (i > blocks - capacity % blocks and 1 or 0)
    parts[i] = { unpack(data, at, at + n - 1) }
    checks[i] = correction(parts[i], ecc)
    at = at + n
  end
  local out = {}
  for i = 1, short + 1 do for _, p in ipairs(parts) do out[#out + 1] = p[i] end end
  for i = 1, ecc do for _, c in ipairs(checks) do out[#out + 1] = c[i] end end
  return out
end

local MASKS = {
  [0] = function(x, y) return (x + y) % 2 == 0 end,
  function(_, y) return y % 2 == 0 end,
  function(x) return x % 3 == 0 end,
  function(x, y) return (x + y) % 3 == 0 end,
  function(x, y) return (math.floor(x / 3) + math.floor(y / 2)) % 2 == 0 end,
  function(x, y) return x * y % 2 + x * y % 3 == 0 end,
  function(x, y) return (x * y % 2 + x * y % 3) % 2 == 0 end,
  function(x, y) return ((x + y) % 2 + x * y % 3) % 2 == 0 end,
}

-- How hard a drawing is to read: long runs, squares, shapes like the corners, and too much of one color.
local function penalty(rows)
  local size, score, dark = #rows, 0, 0
  local columns = {}
  for x = 1, size do
    local c = {}
    for y = 1, size do c[y] = rows[y]:sub(x, x) end
    columns[x] = table.concat(c)
  end
  for _, lines in ipairs({ rows, columns }) do
    for _, line in ipairs(lines) do
      for _, run in ipairs({ "0+", "1+" }) do
        for s in line:gmatch(run) do if #s >= 5 then score = score + #s - 2 end end
      end
      for _, shape in ipairs({ "10111010000", "00001011101" }) do
        local from = line:find(shape, 1, true)
        while from do score = score + 40; from = line:find(shape, from + 1, true) end
      end
    end
  end
  for y = 1, size do
    dark = dark + select(2, rows[y]:gsub("1", ""))
    for x = 1, size - 1 do
      local pair = rows[y]:sub(x, x + 1)
      if y < size and (pair == "00" or pair == "11") and rows[y + 1]:sub(x, x + 1) == pair then score = score + 3 end
    end
  end
  return score + math.floor(math.abs(dark / size / size - 0.5) * 20) * 10
end

-- text -> rows of "1" (dark) and "0", without the light margin of 4 that must go around it.
return function(text)
  local version
  for v, spec in ipairs(VERSIONS) do
    if #text + (v < 10 and 2 or 3) <= spec[1] - spec[2] * spec[3] then version = v; break end
  end
  if not version then error("the text is too long for a QR code") end
  local size, centers = version * 4 + 17, VERSIONS[version][4]
  local dark, fixed = {}, {} -- by y * size + x; fixed ones are not data
  local function set(x, y, on) dark[y * size + x], fixed[y * size + x] = on, true end

  for i = 0, size - 1 do set(6, i, i % 2 == 0); set(i, 6, i % 2 == 0) end
  for _, c in ipairs({ { 3, 3 }, { size - 4, 3 }, { 3, size - 4 } }) do
    for dy = -4, 4 do
      for dx = -4, 4 do
        local x, y, d = c[1] + dx, c[2] + dy, math.max(math.abs(dx), math.abs(dy))
        if x >= 0 and x < size and y >= 0 and y < size then set(x, y, d ~= 2 and d ~= 4) end
      end
    end
  end
  for i, cy in ipairs(centers) do
    for j, cx in ipairs(centers) do
      local corner = i == 1 and (j == 1 or j == #centers) or i == #centers and j == 1
      if not corner then
        for dy = -2, 2 do for dx = -2, 2 do set(cx + dx, cy + dy, math.max(math.abs(dx), math.abs(dy)) ~= 1) end end
      end
    end
  end
  if version >= 7 then
    local rest = version
    for _ = 1, 12 do rest = bxor(lshift(rest, 1), rshift(rest, 11) * 0x1F25) end
    local info = version * 4096 + rest
    for i = 0, 17 do
      local on, a, b = band(rshift(info, i), 1) == 1, size - 11 + i % 3, math.floor(i / 3)
      set(a, b, on); set(b, a, on)
    end
  end
  local function format(mask) -- level L is 01
    local data = 8 + mask
    local rest = data
    for _ = 1, 10 do rest = bxor(lshift(rest, 1), rshift(rest, 9) * 0x537) end
    local info = bxor(data * 1024 + rest, 0x5412)
    local function on(i) return band(rshift(info, i), 1) == 1 end
    for i = 0, 5 do set(8, i, on(i)) end
    set(8, 7, on(6)); set(8, 8, on(7)); set(7, 8, on(8))
    for i = 9, 14 do set(14 - i, 8, on(i)) end
    for i = 0, 7 do set(size - 1 - i, 8, on(i)) end
    for i = 8, 14 do set(8, size - 15 + i, on(i)) end
    set(8, size - 8, true)
  end
  format(0) -- takes the room

  local words, i = codewords(text, version), 0
  local up, right = true, size - 1
  while right >= 1 do
    if right == 6 then right = 5 end
    for step = 0, size - 1 do
      local y = up and size - 1 - step or step
      for x = right, right - 1, -1 do
        if not fixed[y * size + x] then
          local word = words[math.floor(i / 8) + 1]
          dark[y * size + x] = word ~= nil and band(rshift(word, 7 - i % 8), 1) == 1
          i = i + 1
        end
      end
    end
    up, right = not up, right - 2
  end

  local data_only = {}
  for k in pairs(dark) do data_only[k] = not fixed[k] end
  local best, least
  for mask = 0, 7 do
    format(mask)
    local rows = {}
    for y = 0, size - 1 do
      local row = {}
      for x = 0, size - 1 do
        local on = dark[y * size + x]
        if data_only[y * size + x] and MASKS[mask](x, y) then on = not on end
        row[x + 1] = on and "1" or "0"
      end
      rows[y + 1] = table.concat(row)
    end
    local score = penalty(rows)
    if not least or score < least then best, least = rows, score end
  end
  return best
end
