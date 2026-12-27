-- `teia daemon` and `teia open`: the web page as a background service of the user.
-- The daemon is `teia ui` with a lasting token; systemd does the rest (start, restart, logs).
local config = require("teia.config")
local core = require("teia.core")
local future = require("teia.future")
local teia = require("teia")
local store = require("teia.store")
local util = require("teia.util")

local M = {}
local UNIT = "teia.service"

local function unit_path()
  local base = os.getenv("XDG_CONFIG_HOME")
  if not base or base == "" then base = assert(util.home(), "set HOME or USERPROFILE") .. "/.config" end
  return base .. "/systemd/user", base .. "/systemd/user/" .. UNIT
end

-- One systemd word. % and $ would be expanded; a line break would start another directive.
local function quote(s, command)
  if s:find("[%c]") then error("cannot use in a service: " .. s:gsub("%c", "?"), 0) end
  s = s:gsub('[\\"]', "\\%0"):gsub("%%", "%%%%")
  if command then s = s:gsub("%$", "$$$$") end
  return '"' .. s .. '"'
end

function M.unit(port)
  local env = {}
  -- A service starts with a bare environment: agents are found through the PATH of now.
  for _, k in ipairs({ "PATH", "TEIA_DB", "MICO_DB", "TEIA_CONFIG_DIR", "MICO_CONFIG_DIR", "XDG_STATE_HOME", "XDG_CONFIG_HOME" }) do
    local v = os.getenv(k)
    if v and v ~= "" then env[#env + 1] = "Environment=" .. quote(k .. "=" .. v) end
  end
  return table.concat({
    "# Written by `teia daemon install`; running it again replaces this file.",
    "[Unit]",
    "Description=teia, code agent",
    "StartLimitIntervalSec=60",
    "StartLimitBurst=5",
    "",
    "[Service]",
    "ExecStart=" .. quote(assert(core.exepath()), true) .. " daemon" .. (port and " " .. port or ""),
    table.concat(env, "\n"),
    "EnvironmentFile=-" .. ((config.dir() .. "/secrets.env"):gsub("%%", "%%%%")),
    "WorkingDirectory=%h",
    "Restart=on-failure",
    "RestartSec=5",
    "# teia stops its own agents; systemd only kills what is left.",
    "KillMode=mixed",
    "TimeoutStopSec=15",
    "SuccessExitStatus=130 143",
    "",
    "[Install]",
    "WantedBy=default.target",
    "",
  }, "\n")
end

local function systemctl(...)
  local r = teia.exec({ "systemctl", "--user", ... }, { timeout = 30 })
  if not r.ok then
    error("systemctl --user " .. table.concat({ ... }, " ") .. ": " .. (r.error or r.stderr:gsub("%s+$", "")), 0)
  end
end

local function require_linux()
  if util.is_macos or util.is_windows then
    error("teia daemon (systemd) is only supported on Linux; run `teia ui` directly on this platform", 0)
  end
end

function M.install(port)
  require_linux()
  local dir, path = unit_path()
  local text = M.unit(port)
  assert(core.mkdir(dir))
  local f = assert(io.open(path, "w"))
  assert(f:write(text) and f:close())
  systemctl("daemon-reload")
  systemctl("enable", UNIT)
  systemctl("restart", UNIT) -- also picks up a new binary or a new unit
  print(("teia runs in the background now and starts with your session.\n\n"
    .. "  teia open                     open the page\n"
    .. "  systemctl --user status teia  is it running?\n"
    .. "  journalctl --user -u teia     log\n\n"
    .. "It does not see the variables of your terminal: put API keys in\n%s/secrets.env,\n"
    .. "one NAME=value per line, readable only by you, and run `systemctl --user restart teia`."):format(config.dir()))
end

function M.uninstall()
  require_linux()
  local _, path = unit_path()
  if not core.stat(path) then error("the service is not installed", 0) end
  systemctl("disable", "--now", UNIT)
  assert(os.remove(path))
  systemctl("daemon-reload")
  print("the service was removed; conversations and tasks are kept")
end

-- Where the running daemon answers, or nil.
function M.running()
  local d = core.json_decode(store.setting("daemon") or "")
  return type(d) == "table" and core.alive(d.pid) and d or nil
end

local function post(d, path, body)
  local done, out = future.new(), {}
  core.http({
    url = ("http://127.0.0.1:%d%s"):format(d.port, path), method = "POST", idle_s = 5, body = assert(core.json_encode(body)),
    headers = { "Content-Type: application/json", "X-Teia-Token: " .. d.token },
    on_data = function(s) out[#out + 1] = s end,
    on_done = function(status, err) done:resolve({ status = status, err = err }) end,
  })
  done:wait_done()
  local r, data = done.value, core.json_decode(table.concat(out))
  if r.status == 200 and type(data) == "table" then return data end
  error(r.err and "the daemon did not answer: " .. r.err
    or type(data) == "table" and data.error or "the daemon answered " .. tostring(r.status), 0)
end

-- safe: the page as teia ships it, without the changes of the user.
function M.open(dir, safe)
  local d = M.running()
  if not d then error("the daemon is not running; use `teia daemon install`, or `teia ui` for a page that lasts while the terminal does", 0) end
  local fragment = ""
  if dir or not util.same_path(core.cwd(), util.home()) then
    local path, err = core.realpath(dir or core.cwd())
    if not path then error(err, 0) end
    fragment = "&project=" .. post(d, "/api/projects", { path = path }).id
  end
  -- Command lines are visible to other programs, so the address carries a code that works once.
  local url = ("http://127.0.0.1:%d/%s#code=%s%s"):format(d.port, safe and "safe/" or "", post(d, "/api/codes", {}).code, fragment)
  print(url .. "\n(works once, for one minute)")
  local open_cmd = util.is_macos and { "open", url }
    or util.is_windows and { "rundll32.exe", "url.dll,FileProtocolHandler", url }
    or { "xdg-open", url }
  teia.exec(open_cmd, { timeout = 10 })
end

-- What a command of Tailscale answers in JSON.
local function tailscale(...)
  if not util.which("tailscale") then error("Tailscale is not installed: https://tailscale.com/download (here and on the phone, with the same account)", 0) end
  local r = teia.exec({ "tailscale", ... }, { timeout = 15 })
  local out = r.ok and core.json_decode(r.stdout)
  if type(out) ~= "table" then error("tailscale " .. table.concat({ ... }, " ") .. ": " .. util.printable(r.error or r.stderr:gsub("%s+$", "")), 0) end
  return out
end

-- `teia phone`: checks Tailscale, which the user sets up, and shows a code that connects one phone.
function M.phone()
  local d = M.running()
  if not d then error("the daemon is not running; use `teia daemon install`", 0) end
  local status = tailscale("status", "--json")
  if status.BackendState ~= "Running" then error("Tailscale is not connected: run `sudo tailscale up`", 0) end
  local me = type(status.Self) == "table" and status.Self or {}
  local host = tostring(me.DNSName or ""):gsub("%.$", ""):lower()
  local user
  for id, u in pairs(type(status.User) == "table" and status.User or {}) do
    if tonumber(id) and tonumber(id) == tonumber(me.UserID) then user = u end -- as numbers: they may not fit one exactly
  end
  if type(me.Tags) == "table" and me.Tags[1] or type(user) ~= "table" then
    error("this computer has no Tailscale account of its own (it is tagged), so teia cannot tell who is asking", 0)
  end
  if type(status.CertDomains) ~= "table" or not status.CertDomains[1] then
    error("turn on MagicDNS and HTTPS Certificates first: https://login.tailscale.com/admin/dns", 0)
  end
  local serve = tailscale("serve", "status", "--json")
  local at = host .. ":443"
  if type(serve.AllowFunnel) == "table" and serve.AllowFunnel[at] then
    error("Tailscale Funnel publishes this address on the internet: turn it off with `tailscale funnel --https=443 off`", 0)
  end
  local web = type(serve.Web) == "table" and serve.Web[at]
  local root = type(web) == "table" and type(web.Handlers) == "table" and web.Handlers["/"]
  local to = type(root) == "table" and root.Proxy
  if to ~= "http://127.0.0.1:" .. d.port and to ~= "http://localhost:" .. d.port then
    error((to and "https://" .. host .. " already leads to " .. util.printable(tostring(to)) .. "; to use it for teia" or "one step is missing")
      .. (": run\n\n  sudo tailscale serve --bg %d\n\nand then `teia phone` again"):format(d.port), 0)
  end
  local code = post(d, "/api/phones/code", { host = host, login = user.LoginName }).code
  print(("On the phone, with Tailscale connected, open\n\n  https://%s/\n\nand type this code (works once, for 10 minutes):\n\n  %s %s\n"):format(host, code:sub(1, 4), code:sub(5)))
  print("On an iPhone, add the page to the Home Screen first and type the code there: the app does not share access with Safari.")
end

-- args: what follows "daemon". The server itself is started by boot.lua.
function M.command(args)
  local port = args[2] and (tonumber(args[2]) or error("invalid port: " .. args[2], 0))
  if port and (port < 1 or port > 65535 or port % 1 ~= 0) then error("invalid port: " .. args[2], 0) end
  if args[1] == "install" then return M.install(port) end
  if args[1] == "uninstall" then return M.uninstall() end
end

return M
