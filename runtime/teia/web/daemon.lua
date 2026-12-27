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

-- Where the running daemon answers, or nil. peek: without upgrading its database.
function M.running(peek)
  local d = core.json_decode((peek and store.peek_setting or store.setting)("daemon") or "")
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
-- link: only print the address, for the browser the user wants; it lasts longer, to be pasted by hand.
function M.open(dir, options)
  local d = M.running()
  if not d then error("the daemon is not running; use `teia daemon install`, or `teia ui` for a page that lasts while the terminal does", 0) end
  local fragment = ""
  if dir or not util.same_path(core.cwd(), util.home()) then
    local path, err = core.realpath(dir or core.cwd())
    if not path then error(err, 0) end
    fragment = "&project=" .. post(d, "/api/projects", { path = path }).id
  end
  -- Command lines are visible to other programs, so the address carries a code that works once.
  local url = ("http://127.0.0.1:%d/%s#code=%s%s"):format(d.port, options.safe and "safe/" or "", post(d, "/api/codes", { link = options.link }).code, fragment)
  print(url)
  -- Apart from the address, so `teia open --link | wl-copy` copies only that.
  io.stderr:write(options.link and "(works once, for 10 minutes)\n" or "(works once, for one minute)\n")
  if options.link then return end
  local open_cmd = util.is_macos and { "open", url }
    or util.is_windows and { "rundll32.exe", "url.dll,FileProtocolHandler", url }
    or { "xdg-open", url }
  teia.exec(open_cmd, { timeout = 10 })
end

-- `teia reload [--now]`: follows the daemon until it is back with the new code.
function M.reload(now)
  local d = M.running(true)
  if not d then error("the daemon is not running", 0) end
  if not d.run then error("the daemon that is running cannot reload yet; this once, use `systemctl --user restart teia`, which stops who is working", 0) end
  local shown, stopped = nil, 0
  local r = post(d, "/api/reload", { start = true, now = now })
  while true do
    if r.state == "failed" then error("the new version does not start, so the daemon goes on with the one it had:\n\n" .. util.printable(r.error or ""), 0) end
    if now then stopped = #r.working
    elseif r.state == "waiting" then
      local list = "  " .. util.printable(table.concat(r.working, "\n  "))
      if list ~= shown then
        shown = list
        print(("waiting for:\n%s\n(Ctrl-C gives up; `teia reload --now` stops them)"):format(list))
        io.stdout:flush()
      end
    end
    teia.sleep(0.3)
    local ok, res = pcall(post, d, "/api/reload", {})
    if not ok then break end -- it left between two questions
    r = res
  end
  local limit = core.hrtime() + 20000
  while core.hrtime() < limit do
    local at = M.running(true)
    if at and at.run ~= d.run then
      print("teia reloaded" .. (stopped > 0 and ("; it stopped what was working: %d"):format(stopped) or ""))
      return
    end
    teia.sleep(0.2)
  end
  error("the daemon stopped to reload and did not come back; see `journalctl --user -u teia`", 0)
end

-- `teia phone`: the QR code and the code that connect one phone, on the terminal. way: "lan", or Tailscale.
function M.phone(way)
  if way and way ~= "lan" then error("usage: teia phone [lan]", 0) end
  local d = M.running()
  if not d then error("the daemon is not running; use `teia daemon install`", 0) end
  local invite
  if way == "lan" then invite = post(d, "/api/phones/lan/code", {}) end
  local found, missing
  if not invite then found, missing = require("teia.web.phones").setup(d.port) end
  if not invite and not found then
    error(missing.text .. (missing.command and "\n\n  " .. missing.command or "") .. (missing.link and "\n\n  " .. missing.link or ""), 0)
  end
  invite = invite or post(d, "/api/phones/code", { host = found.host, login = found.login })
  if core.isatty(1) then
    -- Two rows of the drawing in each line, dark on light whatever the colors of the terminal.
    local qr, half = invite.qr, { ["00"] = " ", ["10"] = "▀", ["01"] = "▄", ["11"] = "█" }
    local empty = ("0"):rep(#qr[1])
    for y = -1, #qr + 2, 2 do
      local top, low = qr[y] or empty, qr[y + 1] or empty
      local line = (top:gsub("()(.)", function(x, on) return half[on .. low:sub(x, x)] end))
      print("\27[30;107m  " .. line .. "  \27[0m")
    end
  end
  print(("Point the camera of the phone at the QR code, with %s. Or open\n\n  https://%s/\n\nand type this code:\n\n  %s %s\n\nIt works once, for 10 minutes.")
    :format(way == "lan" and "it on the same network" or "Tailscale connected there", invite.host, invite.code:sub(1, 4), invite.code:sub(5)))
end

-- args: what follows "daemon". The server itself is started by boot.lua.
function M.command(args)
  local port = args[2] and (tonumber(args[2]) or error("invalid port: " .. args[2], 0))
  if port and (port < 1 or port > 65535 or port % 1 ~= 0) then error("invalid port: " .. args[2], 0) end
  if args[1] == "install" then return M.install(port) end
  if args[1] == "uninstall" then return M.uninstall() end
end

return M
