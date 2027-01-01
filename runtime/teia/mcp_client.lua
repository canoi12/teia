-- MCP (Model Context Protocol) JSON-RPC 2.0 client (stdio and Streamable HTTP).
local core = require("teia.core")
local future = require("teia.future")
local util = require("teia.util")

local PROTOCOL_VERSION = "2024-11-05"
local DEFAULT_TIMEOUT_MS = 20000
local MAX_TOOLS = 200
local MAX_PAGES = 10
local STDERR_TAIL = 4096

local M = {}
local Client = {}
Client.__index = Client
local HttpClient = {}
HttpClient.__index = HttpClient

local function write_msg(client, tbl)
  if client.dead or not client.proc then return nil, "MCP client is closed" end
  local line, err = core.json_encode(tbl)
  if not line then return nil, "JSON encode error: " .. tostring(err) end
  if not client.proc:write(line .. "\n") then
    return nil, "failed to write to MCP process"
  end
  return true
end

local function handle_line(client, line)
  if not line:match("%S") then return end
  local msg = core.json_decode(line)
  if type(msg) ~= "table" then return end
  local has_id = msg.id ~= nil and msg.id ~= core.null

  if has_id and not msg.method then
    local f = client.pending[msg.id]
    if f then
      client.pending[msg.id] = nil
      f:resolve({ result = msg.result, error = msg.error })
    end
    return
  end

  if has_id and msg.method ~= nil then
    write_msg(client, {
      jsonrpc = "2.0",
      id = msg.id,
      error = { code = -32601, message = "Method not found: " .. tostring(msg.method) },
    })
  end
end

local function reject_pending(client, message)
  local pending = client.pending
  client.pending = {}
  for _, f in pairs(pending) do
    f:resolve({ error = { message = message } })
  end
end

function Client:is_alive()
  return not self.dead and self.proc ~= nil
end

function Client:close()
  if self.dead then return end
  self.dead = true
  reject_pending(self, "MCP client closed")
  if self.proc then
    self.proc:kill()
    self.proc = nil
  end
end

function Client:notify(method, params)
  return write_msg(self, { jsonrpc = "2.0", method = method, params = params })
end

function Client:request(method, params, timeout_ms)
  if self.dead or not self.proc then error("MCP client is closed", 0) end
  local ms = timeout_ms or DEFAULT_TIMEOUT_MS
  self.next_id = self.next_id + 1
  local id = self.next_id
  local f = future.new()
  self.pending[id] = f

  local ok, werr = write_msg(self, { jsonrpc = "2.0", id = id, method = method, params = params })
  if not ok then
    self.pending[id] = nil
    error(werr, 0)
  end

  if not f:wait_done(ms / 1000) then
    self.pending[id] = nil
    error(("MCP request %s timed out after %dms"):format(tostring(method), ms), 0)
  end

  local v = f.value
  if v.error ~= nil and v.error ~= core.null then
    local msg = type(v.error) == "table" and (v.error.message or core.json_encode(v.error)) or tostring(v.error)
    error(util.utf8(msg), 0)
  end
  return v.result
end

function Client:list_tools(timeout_ms)
  local out = {}
  local cursor = nil
  for _ = 1, MAX_PAGES do
    local params = cursor and { cursor = cursor } or {}
    local res = self:request("tools/list", params, timeout_ms)
    if type(res) ~= "table" or type(res.tools) ~= "table" then break end
    for _, t in ipairs(res.tools) do
      if type(t) == "table" and type(t.name) == "string" and t.name ~= "" then
        out[#out + 1] = {
          name = t.name,
          description = type(t.description) == "string" and t.description or "",
          inputSchema = type(t.inputSchema) == "table" and t.inputSchema or { type = "object", properties = {} },
        }
        if #out >= MAX_TOOLS then return out end
      end
    end
    cursor = type(res.nextCursor) == "string" and res.nextCursor ~= "" and res.nextCursor or nil
    if not cursor then break end
  end
  return out
end

function Client:call_tool(name, args, timeout_ms)
  local res = self:request("tools/call", {
    name = name,
    arguments = type(args) == "table" and args or {},
  }, timeout_ms)

  local text = nil
  if type(res) == "table" and type(res.content) == "table" then
    local parts = {}
    for _, item in ipairs(res.content) do
      if type(item) == "table" and item.type == "text" and type(item.text) == "string" then
        parts[#parts + 1] = item.text
      end
    end
    if #parts > 0 then text = table.concat(parts, "\n") end
  end
  if text == nil then
    text = res ~= nil and (core.json_encode(res) or "") or ""
  end
  text = util.utf8(text)

  if type(res) == "table" and res.isError == true then
    error(text ~= "" and text or "MCP tool returned an error", 0)
  end
  return text
end

local function http_post(url, payload, timeout_ms, session_id, client)
  local body, jerr = core.json_encode(payload)
  if not body then return nil, nil, "JSON encode error: " .. tostring(jerr) end

  local headers = {
    "Content-Type: application/json",
    "Accept: application/json, text/event-stream",
    util.expect_header(body),
  }
  if session_id and session_id ~= "" then
    headers[#headers + 1] = "Mcp-Session-Id: " .. session_id
  end

  local done, out = future.new(), {}
  local req, herr = core.http({
    url = url,
    method = "POST",
    headers = headers,
    body = body,
    idle_s = math.max(1, math.ceil((timeout_ms or DEFAULT_TIMEOUT_MS) / 1000)),
    on_data = function(s) out[#out + 1] = s end,
    on_done = function(status, err) done:resolve({ status = status, err = err }) end,
  })
  if not req then
    return nil, nil, herr or "failed to start HTTP request"
  end

  local key = {}
  if client and client.inflight then
    client.inflight[key] = function()
      req:cancel()
      done:resolve({ cancelled = true })
    end
  end
  done:wait_done()
  if client and client.inflight then
    client.inflight[key] = nil
  end

  if done.value.cancelled then
    return nil, nil, "MCP client closed"
  end
  local resp_body = table.concat(out)
  if done.value.err then
    return nil, resp_body, tostring(done.value.err)
  end
  return done.value.status, resp_body, nil
end

local function decode_http_response(resp_body, expected_id)
  if type(resp_body) ~= "string" or not resp_body:match("%S") then return nil end
  if resp_body:match("^%s*[%{%[]") then
    local ok, msg = pcall(core.json_decode, resp_body)
    if ok and type(msg) == "table" then return msg end
    return nil
  end

  local last_obj = nil
  local event_lines = {}
  local function flush_event()
    if #event_lines == 0 then return nil end
    local ok, msg = pcall(core.json_decode, table.concat(event_lines, "\n"))
    event_lines = {}
    if ok and type(msg) == "table" then
      last_obj = msg
      if expected_id ~= nil and msg.id == expected_id then
        return msg
      end
    end
    return nil
  end

  for line in (resp_body .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local data = line:match("^data:%s?(.*)")
    if data ~= nil then
      event_lines[#event_lines + 1] = data
    elseif line == "" then
      local matched = flush_event()
      if matched then return matched end
    end
  end
  local matched = flush_event()
  if matched then return matched end
  if last_obj then return last_obj end

  local ok, msg = pcall(core.json_decode, resp_body)
  if ok and type(msg) == "table" then return msg end
  return nil
end

function HttpClient:is_alive()
  return not self.dead
end

function HttpClient:close()
  if self.dead then return end
  self.dead = true
  local inflight = self.inflight
  self.inflight = {}
  for _, cancel in pairs(inflight) do
    pcall(cancel)
  end
end

function HttpClient:notify(method, params)
  if self.dead then return nil, "MCP client is closed" end
  local status, resp_body, err = http_post(self.url, {
    jsonrpc = "2.0",
    method = method,
    params = params,
  }, DEFAULT_TIMEOUT_MS, self.session_id, self)
  if err then return nil, err end
  if status == 200 or status == 202 or status == 204 then
    return true
  end
  return nil, ("MCP HTTP %d: %s"):format(status, util.oneline(util.printable(resp_body or ""), 200))
end

function HttpClient:request(method, params, timeout_ms)
  if self.dead then error("MCP client is closed", 0) end
  local ms = timeout_ms or DEFAULT_TIMEOUT_MS
  self.next_id = self.next_id + 1
  local id = self.next_id

  local status, resp_body, err = http_post(self.url, {
    jsonrpc = "2.0",
    id = id,
    method = method,
    params = params,
  }, ms, self.session_id, self)
  if err then error(util.utf8(err), 0) end

  local msg = decode_http_response(resp_body, id)
  if status < 200 or status >= 300 then
    if type(msg) == "table" and msg.error ~= nil and msg.error ~= core.null then
      local emsg = type(msg.error) == "table" and (msg.error.message or core.json_encode(msg.error)) or tostring(msg.error)
      error(util.utf8(emsg), 0)
    end
    error(("MCP HTTP %d: %s"):format(status, util.oneline(util.printable(resp_body or ""), 200)), 0)
  end

  if type(msg) ~= "table" then
    error("invalid JSON-RPC response from MCP server", 0)
  end
  if msg.error ~= nil and msg.error ~= core.null then
    local emsg = type(msg.error) == "table" and (msg.error.message or core.json_encode(msg.error)) or tostring(msg.error)
    error(util.utf8(emsg), 0)
  end
  return msg.result
end

HttpClient.list_tools = Client.list_tools
HttpClient.call_tool = Client.call_tool

function M.connect(spec, timeout_ms)
  if type(spec) ~= "table" then
    error("mcp_client: spec table is required", 0)
  end
  if spec.transport == "http" then
    if type(spec.url) ~= "string" or not spec.url:match("^https?://") then
      error("mcp_client: valid http(s) url is required", 0)
    end
    local client = setmetatable({
      transport = "http",
      url = spec.url,
      session_id = spec.session_id,
      next_id = 0,
      dead = false,
      server_info = nil,
      inflight = {},
    }, HttpClient)

    local ok, init_res = pcall(client.request, client, "initialize", {
      protocolVersion = PROTOCOL_VERSION,
      capabilities = {},
      clientInfo = { name = "teia", version = "0.1" },
    }, timeout_ms)
    if not ok then
      client:close()
      error(init_res, 0)
    end

    local nok, nerr = client:notify("notifications/initialized", {})
    if not nok then
      client:close()
      error(nerr, 0)
    end

    client.server_info = type(init_res) == "table" and init_res.serverInfo or nil
    return client
  end

  if type(spec.command) ~= "string" or spec.command == "" then
    error("mcp_client: command is required", 0)
  end
  local argv = { spec.command }
  if type(spec.args) == "table" then
    for _, a in ipairs(spec.args) do
      argv[#argv + 1] = tostring(a)
    end
  end

  local client = setmetatable({
    next_id = 0,
    pending = {},
    dead = false,
    stderr = "",
    server_info = nil,
    proc = nil,
  }, Client)

  local on_out, flush_out = util.line_splitter(function(line)
    handle_line(client, line)
  end)

  local proc, err = core.process({
    argv = util.resolve_argv(argv),
    stdin = true,
    cwd = spec.cwd,
    env = spec.env,
    on_stdout = on_out,
    on_stderr = function(s)
      client.stderr = (client.stderr .. s):sub(-STDERR_TAIL)
    end,
    on_exit = function(code, signal, reason)
      flush_out()
      client.dead = true
      client.proc = nil
      local parts = { "code " .. tostring(code) }
      if signal and signal ~= 0 then parts[#parts + 1] = "signal " .. tostring(signal) end
      if reason then parts[#parts + 1] = tostring(reason) end
      local msg = "MCP process exited (" .. table.concat(parts, ", ") .. ")"
      if client.stderr ~= "" then
        msg = msg .. ": " .. util.oneline(util.printable(client.stderr), 200)
      end
      reject_pending(client, msg)
    end,
  })
  if not proc then
    client.dead = true
    error(err or "failed to start MCP process", 0)
  end
  client.proc = proc

  local ok, init_res = pcall(client.request, client, "initialize", {
    protocolVersion = PROTOCOL_VERSION,
    capabilities = {},
    clientInfo = { name = "teia", version = "0.1" },
  }, timeout_ms)
  if not ok then
    client:close()
    error(init_res, 0)
  end

  local nok, nerr = client:notify("notifications/initialized", {})
  if not nok then
    client:close()
    error(nerr, 0)
  end

  client.server_info = type(init_res) == "table" and init_res.serverInfo or nil
  return client
end

return M
