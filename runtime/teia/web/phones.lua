-- Phones that use the page through Tailscale Serve, which forwards https://<this computer>.ts.net to the
-- loopback port and says whose device is asking. teia answers there only to the account of this computer.
-- Each phone has a key of its own, given for a short code; the token of the daemon never leaves by here.
local core = require("teia.core")
local store = require("teia.store")
local util = require("teia.util")

local M = {}
local CODE_MS, TRIES = 10 * 60000, 5
local MAX_PHONES = 20
local SEEN_MS = 10 * 60000 -- how old the time of the last use may get before it is saved again
local pending -- the code that waits for a phone: { code, expires, tries }

-- { host, login, phones = { { id, key, name, added, seen } } }
local function read()
  local saved = core.json_decode(store.setting("phones") or "")
  if type(saved) ~= "table" then saved = {} end
  saved.phones = core.json_array(type(saved.phones) == "table" and saved.phones or {})
  return saved
end
local function write(saved) store.set_setting("phones", core.json_encode(saved)) end

-- Whether a request that reached the address of Tailscale may see anything. The login header is written by
-- Tailscale, which removes the one a client sends; it does not write it for the internet (Funnel).
function M.allows(headers)
  local saved = read()
  return saved.host ~= nil and (headers.host or ""):lower() == saved.host
    and saved.login ~= nil and headers["tailscale-user-login"] == saved.login
    and not headers["tailscale-funnel-request"]
end

-- A new code for one phone. host and login come from `tailscale status`, on this computer.
function M.new_code(host, login)
  if type(host) ~= "string" or #host > 253 or not host:match("^[%l%d%-]+%.[%l%d%-%.]*%l$") then util.raise(400, "invalid Tailscale name") end
  if type(login) ~= "string" or login == "" or #login > 320 or login:find("[%c]") then util.raise(400, "invalid Tailscale account") end
  local saved = read()
  if #saved.phones >= MAX_PHONES then util.raise(409, "too many phones: remove one in Settings > Install") end
  if saved.host ~= host or saved.login ~= login then
    saved.host, saved.login = host, login
    write(saved)
  end
  local n = 0
  for b in assert(core.random(6)):gmatch(".") do n = (n * 256 + b:byte()) % 2 ^ 45 end
  pending = { code = ("%08d"):format(n % 1e8), expires = core.hrtime() + CODE_MS, tries = 0 }
  return { code = pending.code }
end

-- The key for a phone that has the code, or nil. A code works once and dies after a few wrong ones.
function M.pair(code, name)
  local p = pending
  if not p then return nil end
  if core.hrtime() > p.expires then pending = nil; return nil end
  if code ~= p.code then
    p.tries = p.tries + 1
    if p.tries >= TRIES then pending = nil end
    return nil
  end
  pending = nil
  local saved, id = read(), 0
  for _, d in ipairs(saved.phones) do id = math.max(id, d.id) end
  name = util.oneline(util.utf8(util.printable(name or "")), 40)
  local phone = { id = id + 1, key = util.random_hex(), name = name ~= "" and name or "Phone", added = core.now(), seen = core.now() }
  saved.phones[#saved.phones + 1] = phone
  write(saved)
  return phone.key
end

function M.known(key)
  if not key or key == "" then return false end
  local saved = read()
  for _, d in ipairs(saved.phones) do
    if d.key == key then
      if core.now() - d.seen > SEEN_MS then d.seen = core.now(); write(saved) end
      return true
    end
  end
  return false
end

-- Without the keys.
function M.list()
  local saved, out = read(), core.json_array()
  for i, d in ipairs(saved.phones) do out[i] = { id = d.id, name = d.name, added = d.added, seen = d.seen } end
  return { host = saved.host, phones = out }
end

function M.remove(id)
  local saved = read()
  for i, d in ipairs(saved.phones) do
    if d.id == id then
      table.remove(saved.phones, i)
      write(saved)
      return M.list()
    end
  end
  util.raise(404, "no such phone")
end

return M
