-- The page on the local network, for phones, when the user turns it on. Always https, with a certificate that
-- teia signs itself: the browser of the phone warns until the authority of teia (/teia.crt) is installed there.
-- C only takes addresses of private networks (serve.c), and that authority can sign nothing else (tls.c).
local core = require("teia.core")
local future = require("teia.future")
local store = require("teia.store")
local util = require("teia.util")

local M = {}
local CHECK_S = 20 -- how often to look for another address: the router may give one
local CERT_DAYS, RENEW_DAYS = 397, 30 -- phones refuse certificates that last too long
local DAY_MS = 86400000
local running -- { ip, port, host } while it listens
local problem -- why it does not
local serve_page, port -- set by M.start
local watching = false

local function read()
  local saved = core.json_decode(store.setting("lan") or "")
  return type(saved) == "table" and saved or {}
end
local function write(saved) store.set_setting("lan", core.json_encode(saved)) end

-- The authority lasts, so a phone installs it once; the certificate changes with the address.
local function certificate(ip)
  local saved = read()
  if not saved.ca then
    saved.ca_name = "CN=teia " .. util.random_hex(4) .. ",O=teia"
    saved.ca, saved.ca_key = assert(core.tls_certificate(saved.ca_name, 3650, {}))
  end
  -- Its name is not the address: some check a name against what the authority may sign as if it were a site.
  if saved.ip ~= ip or not saved.cert or core.now() > saved.expires - RENEW_DAYS * DAY_MS then
    saved.cert, saved.key = assert(core.tls_certificate("CN=teia", CERT_DAYS, { issuer = saved.ca_name, issuer_key = saved.ca_key, ip = ip }))
    saved.ip, saved.expires = ip, core.now() + CERT_DAYS * DAY_MS
  end
  write(saved)
  return saved
end

local function close()
  core.serve_lan_close()
  running = nil
end

-- Brings the listener to what the user chose and to the address of now.
local function sync()
  if not read().on then
    if running then close() end
    problem = nil
    return
  end
  local ip = core.lan_address()
  if running and running.ip == ip then return end
  if running then close() end
  if not ip then problem = "This computer is not on a local network now."; return end
  local saved = certificate(ip)
  local bound, err = core.serve_lan(ip, port, saved.cert, saved.key, function(request) return serve_page(request, running.host) end)
  if not bound then problem = ("Could not listen on %s:%d: %s"):format(ip, port, err); return end
  running, problem = { ip = ip, port = bound, host = ip .. ":" .. bound }, nil
end

local function watch()
  if watching then return end
  watching = true
  future.go(function()
    while read().on do
      future.sleep(CHECK_S)
      sync()
    end
    watching = false
  end)
end

-- handler(request, host) answers what arrives by this way.
function M.start(at, handler)
  port, serve_page = at, handler
  if not read().on then return end
  sync()
  if problem then io.stderr:write("teia: local network: ", problem, "\n") end
  watch()
end

function M.turn(on)
  if type(on) ~= "boolean" then util.raise(400, "on must be true or false") end
  local saved = read()
  saved.on = on
  write(saved)
  sync()
  if on then watch() end
end

function M.host() return running and running.host end
function M.authority() return read().ca end

function M.state()
  return { on = read().on == true, host = running and running.host, problem = problem }
end

return M
