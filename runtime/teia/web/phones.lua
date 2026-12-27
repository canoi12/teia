-- Phones that use the page, by one of two ways:
--   tailscale  Tailscale Serve forwards https://<this computer>.ts.net to the loopback port and says whose
--              device is asking. teia answers there only to the account of this computer.
--   lan        the listener of the local network (lan.lua), which anyone in it reaches.
-- Each phone has a key of its own, given for a short code and good for one way; the token of the daemon never
-- leaves by here.
local core = require("teia.core")
local exec = require("teia.exec")
local future = require("teia.future")
local lan = require("teia.web.lan")
local qr = require("teia.web.qr")
local store = require("teia.store")
local util = require("teia.util")

local M = {}
local CODE_MS, TRIES = 10 * 60000, 5
local MAX_PHONES = 20
local SEEN_MS = 10 * 60000 -- how old the time of the last use may get before it is saved again
local pending -- the code that waits for a phone: { code, way, expires, tries }
local invite = {} -- what the page shows while it connects one: see M.invite

-- { host, login, phones = { { id, key, name, way, added, seen } } }
local function read()
  local saved = core.json_decode(store.setting("phones") or "")
  if type(saved) ~= "table" then saved = {} end
  saved.phones = core.json_array(type(saved.phones) == "table" and saved.phones or {})
  return saved
end
local function write(saved) store.set_setting("phones", core.json_encode(saved)) end

-- Whether a request that came through Tailscale may see anything. The login header is written by
-- Tailscale, which removes the one a client sends; it does not write it for the internet (Funnel).
function M.allows(headers)
  local saved = read()
  return saved.host ~= nil and (headers.host or ""):lower() == saved.host
    and saved.login ~= nil and headers["tailscale-user-login"] == saved.login
    and not headers["tailscale-funnel-request"]
end

local function make_code(way, host)
  if #read().phones >= MAX_PHONES then util.raise(409, "too many phones: remove one in Phone access") end
  local n = 0
  for b in assert(core.random(6)):gmatch(".") do n = (n * 256 + b:byte()) % 2 ^ 45 end
  pending = { code = ("%08d"):format(n % 1e8), way = way, expires = core.hrtime() + CODE_MS, tries = 0 }
  local url = ("https://%s/#phone=%s"):format(host, pending.code) -- the browser never sends what follows the #
  return { code = pending.code, host = host, url = url, qr = core.json_array(qr(url)) }
end

function M.lan_code()
  local host = lan.host()
  if not host then util.raise(409, lan.state().problem or "the local network is off: turn it on in Phone access") end
  return make_code("lan", host)
end

-- A new code for one phone. host and login come from `tailscale status`, on this computer.
function M.new_code(host, login)
  if type(host) ~= "string" or #host > 253 or not host:match("^[%l%d%-]+%.[%l%d%-%.]*%l$") then util.raise(400, "invalid Tailscale name") end
  if type(login) ~= "string" or login == "" or #login > 320 or login:find("[%c]") then util.raise(400, "invalid Tailscale account") end
  local saved = read()
  if saved.host ~= host or saved.login ~= login then
    saved.host, saved.login = host, login
    write(saved)
  end
  return make_code("tailscale", host)
end

local function tailscale(...)
  local r = exec({ "tailscale", ... }, { timeout = 15 })
  local out = r.ok and core.json_decode(r.stdout)
  if type(out) == "table" then return out end
  return nil, { text = "Tailscale did not answer: " .. util.oneline(util.utf8(r.error or r.stderr), 200) }
end

-- Whether Tailscale, which the user sets up, leads to this port. Returns { host, login, ip }, or nil and the
-- step that is missing: { text, command, link }. Waits, so it runs inside a task.
function M.setup(port)
  if not util.which("tailscale") then
    return nil, { text = "Install Tailscale on this computer and on the phone, signed in to the same account.", link = "https://tailscale.com/download" }
  end
  local status, failed = tailscale("status", "--json")
  if not status then return nil, failed end
  if status.BackendState ~= "Running" then return nil, { text = "Connect Tailscale on this computer.", command = "sudo tailscale up" } end
  local me = type(status.Self) == "table" and status.Self or {}
  local host = tostring(me.DNSName or ""):gsub("%.$", ""):lower()
  local user
  for id, u in pairs(type(status.User) == "table" and status.User or {}) do
    if tonumber(id) and tonumber(id) == tonumber(me.UserID) then user = u end -- as numbers: they may not fit one exactly
  end
  if type(me.Tags) == "table" and me.Tags[1] or type(user) ~= "table" then
    return nil, { text = "This computer has no Tailscale account of its own (it is tagged), so teia cannot tell who is asking." }
  end
  if type(status.CertDomains) ~= "table" or not status.CertDomains[1] then
    return nil, { text = "Turn on MagicDNS and HTTPS Certificates in Tailscale. The name of this computer goes to a public list of certificates.",
      link = "https://login.tailscale.com/admin/dns" }
  end
  local serve
  serve, failed = tailscale("serve", "status", "--json")
  if not serve then return nil, failed end
  local at = host .. ":443"
  if type(serve.AllowFunnel) == "table" and serve.AllowFunnel[at] then
    return nil, { text = "Tailscale Funnel publishes this address on the internet. Turn it off.", command = "sudo tailscale funnel --https=443 off" }
  end
  local web = type(serve.Web) == "table" and serve.Web[at]
  local root = type(web) == "table" and type(web.Handlers) == "table" and web.Handlers["/"]
  local to = type(root) == "table" and root.Proxy
  if to ~= "http://127.0.0.1:" .. port and to ~= "http://localhost:" .. port then
    return nil, { command = "sudo tailscale serve --bg " .. port, text = to
      and ("Tailscale already leads to %s. This makes it lead to teia instead."):format(util.oneline(util.utf8(tostring(to)), 100))
      or "Let Tailscale lead to teia. It stays on after a restart." }
  end
  return { host = host, login = user.LoginName, ip = type(me.TailscaleIPs) == "table" and me.TailscaleIPs[1] or nil }
end

local function ready(new, ip)
  invite = { state = "ready", way = pending.way, host = new.host, ip = ip, code = new.code, url = new.url, qr = new.qr, pending = pending }
end

-- Starts connecting a phone from the page, which follows it through M.list().
function M.invite(way)
  if way == "lan" then ready(M.lan_code()); return M.list() end
  if way ~= "tailscale" then util.raise(400, 'way must be "lan" or "tailscale"') end
  if invite.state == "checking" then return M.list() end
  local mine = { state = "checking", way = way }
  invite = mine
  future.go(function()
    local found, missing = M.setup(M.port)
    if invite ~= mine then return end -- the other way was chosen meanwhile
    if not found then invite = { state = "missing", way = way, missing = missing }; return end
    ready(M.new_code(found.host, found.login), found.ip)
  end):on_done(function(f)
    if f.value[1] then return end
    local e = f.value[2]
    if not util.is_status_error(e) then io.stderr:write("teia: phones: ", util.printable(e), "\n") end
    invite = { state = "missing", way = way, missing = { text = util.is_status_error(e) and e.message or "Could not check Tailscale." } }
  end)
  return M.list()
end

-- The key for a phone that has the code, or nil. A code works once and dies after a few wrong ones.
function M.pair(way, code, name)
  local p = pending
  if not p or p.way ~= way then return nil end
  if core.hrtime() > p.expires then pending = nil; return nil end
  if code ~= p.code then
    p.tries = p.tries + 1
    if p.tries >= TRIES then pending = nil end
    return nil
  end
  pending = nil
  if invite.pending == p then invite = { state = "connected", way = way } end
  local saved, id = read(), 0
  for _, d in ipairs(saved.phones) do id = math.max(id, d.id) end
  name = util.oneline(util.utf8(util.printable(name or "")), 40)
  local phone = { id = id + 1, key = util.random_hex(), name = name ~= "" and name or "Phone", way = way, added = core.now(), seen = core.now() }
  saved.phones[#saved.phones + 1] = phone
  write(saved)
  return phone.key
end

function M.known(way, key)
  if not key or key == "" then return false end
  local saved = read()
  for _, d in ipairs(saved.phones) do
    if d.key == key and (d.way or "tailscale") == way then
      if core.now() - d.seen > SEEN_MS then d.seen = core.now(); write(saved) end
      return true
    end
  end
  return false
end

-- What the page shows, without the keys.
function M.list()
  local saved, out = read(), core.json_array()
  for i, d in ipairs(saved.phones) do out[i] = { id = d.id, name = d.name, way = d.way or "tailscale", added = d.added, seen = d.seen } end
  if invite.pending and (invite.pending ~= pending or core.hrtime() > pending.expires) then invite = { state = "expired", way = invite.way } end
  local shown = {}
  for k, v in pairs(invite) do if k ~= "pending" then shown[k] = v end end
  return { phones = out, invite = shown, lan = lan.state() }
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
