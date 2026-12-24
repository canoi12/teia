-- `mico ui`: a read-only web page over the database, on the loopback interface.
local core = require("mico.core")
local store = require("mico.store")
local util = require("mico.util")

local DEFAULT_PORT = 7878
local MAX_TASKS, MAX_EVENTS = 100, 40
local MAX_SUMMARY, MAX_TEXT, MAX_LINE = 300, 20000, 500

local TYPES = { html = "text/html", js = "text/javascript", css = "text/css", json = "application/json", txt = "text/plain" }
local FILES = { ["/"] = "index.html", ["/app.js"] = "app.js", ["/app.css"] = "app.css", ["/vendor/preact.js"] = "preact.js" }
local REASONS = { [200] = "OK", [400] = "Bad Request", [403] = "Forbidden", [404] = "Not Found",
  [405] = "Method Not Allowed", [500] = "Internal Server Error" }
local CSP = "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; "
  .. "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

local M = {}

local function response(status, kind, body)
  return table.concat({
    ("HTTP/1.1 %d %s"):format(status, REASONS[status]),
    "Content-Type: " .. TYPES[kind] .. "; charset=utf-8",
    "Content-Length: " .. #body,
    "Connection: close",
    "Cache-Control: no-store",
    "X-Content-Type-Options: nosniff",
    "Referrer-Policy: no-referrer",
    "Content-Security-Policy: " .. CSP,
    "", body,
  }, "\r\n")
end
local function fail(status) return response(status, "txt", REASONS[status] .. "\n") end

local function clean(row)
  for k, v in pairs(row) do
    if type(v) == "string" then row[k] = util.utf8(v) end
  end
  return row
end

local function json(value) return response(200, "json", assert(core.json_encode(value))) end

local COLUMNS = "id, agent, model, mode, status, session_id, cost_usd, tokens_in, tokens_out, created_at, started_at, ended_at"

local function state()
  store.reap()
  local rows = store.query("SELECT " .. COLUMNS .. ", substr(prompt, 1, ?) AS prompt FROM tasks ORDER BY id DESC LIMIT ?",
    MAX_SUMMARY, MAX_TASKS)
  local tasks = core.json_array()
  for i = #rows, 1, -1 do tasks[#tasks + 1] = clean(rows[i]) end
  return json({ now = core.now(), tasks = tasks })
end

local function task(id)
  local t = store.query("SELECT " .. COLUMNS .. [[, substr(cwd, 1, ?) AS cwd, substr(prompt, 1, ?) AS prompt,
    substr(text, 1, ?) AS text, substr(error, 1, ?) AS error FROM tasks WHERE id = ?]],
    MAX_LINE, MAX_TEXT, MAX_TEXT, MAX_TEXT, id)[1]
  if not t then return fail(404) end
  local rows = store.query("SELECT stream, substr(line, 1, ?) AS line FROM events WHERE task_id = ? ORDER BY id DESC LIMIT ?",
    MAX_LINE, id, MAX_EVENTS)
  local events = core.json_array()
  for i = #rows, 1, -1 do events[#events + 1] = clean(rows[i]) end
  clean(t).events = events
  return json(t)
end

-- request is what arrived so far; nil asks for more.
local function handle(request, hosts, token)
  local head = request:match("^(.-\r\n)\r\n")
  if not head then return nil end
  local method, path = head:match("^(%u+) (/[^ \r\n]*) HTTP/1%.[01]\r\n")
  if not method then return fail(400) end
  local headers = {}
  for name, value in head:gmatch("\n([^:\r\n]+):[ \t]*([^\r\n]-)[ \t]*\r") do
    name = name:lower()
    if headers[name] then return fail(400) end
    headers[name] = value
  end
  -- A foreign name resolving to 127.0.0.1 (DNS rebinding) or a foreign page is refused.
  if not hosts[headers.host or ""] then return fail(403) end
  if headers.origin and headers.origin ~= "http://" .. headers.host then return fail(403) end
  if method ~= "GET" then return fail(405) end

  local file = FILES[path]
  if file then return response(200, file:match("%w+$"), assert(core.asset(file), "missing asset")) end
  if path:sub(1, 5) ~= "/api/" then return fail(404) end
  -- The files above are public; everything from the database needs the token.
  if headers["x-mico-token"] ~= token then return fail(403) end
  if path == "/api/state" then return state() end
  local id = path:match("^/api/tasks/(%d+)$")
  if id then return task(tonumber(id)) end
  return fail(404)
end

local function new_token()
  local f = assert(io.open("/dev/urandom", "rb"))
  local bytes = f:read(16)
  f:close()
  assert(bytes and #bytes == 16, "cannot read random bytes")
  return (bytes:gsub(".", function(c) return ("%02x"):format(c:byte()) end))
end

function M.start(arg)
  local port = arg == nil and DEFAULT_PORT or tonumber(arg)
  if not port or port < 0 or port > 65535 or port % 1 ~= 0 then error("usage: mico ui [port]", 0) end
  store.reap() -- fail now, not on the first request, if the database cannot be opened
  local token, hosts = new_token(), {}
  local bound, err = core.serve(port, function(request)
    local ok, res = pcall(handle, request, hosts, token)
    if ok then return res end
    io.stderr:write("mico: ui: ", util.printable(res), "\n")
    return fail(500)
  end)
  if not bound then error(("cannot listen on port %d: %s (try: mico ui 0)"):format(port, err), 0) end
  hosts["127.0.0.1:" .. bound], hosts["localhost:" .. bound] = true, true
  io.stdout:write(("mico ui: http://127.0.0.1:%d/#%s\nCtrl-C stops it.\n"):format(bound, token))
  io.stdout:flush()
end

return M
