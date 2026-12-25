-- MCP (Model Context Protocol) JSON-RPC 2.0 stdio server.
-- Stdout is strictly JSON-RPC 2.0 NDJSON; diagnostics go to stderr.
local bots = require("teia.bots")
local config = require("teia.config")
local core = require("teia.core")
local future = require("teia.future")
local store = require("teia.store")
local tools = require("teia.tools")
local Turn = require("teia.turn")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}

local PROTOCOL_VERSION = "2024-11-05"
local EOF_GRACE_MS = 2000

M.GROUPS = {
  orchestration = { "delegate", "list_tasks", "read_task", "cancel_task", "delete_task", "list_models", "manage_agents" },
  plans = { "save_plan", "save_sketch", "save_widget" },
  search = { "search_knowledge", "outline_file", "read_file", "list_dir", "search_text", "find_files" },
  code = { "edit_file", "write_file", "run_command" },
  bot = { "update_memory", "write_own_file", "delete_own_file" },
  lua = { "run_lua" },
  user = true,
}

M.DEFAULT_GROUPS = { "orchestration", "plans", "search", "user" }

local function group_names()
  local out = {}
  for k in pairs(M.GROUPS) do out[#out + 1] = k end
  table.sort(out)
  return table.concat(out, ", ")
end

local function split_groups(raw)
  if type(raw) ~= "string" or not raw:match("%S") then
    error("--groups requires a comma-separated list (" .. group_names() .. ")", 0)
  end
  local out = {}
  for part in (raw .. ","):gmatch("([^,]*),") do
    local g = part:match("^%s*(.-)%s*$")
    if g == "" then error("empty group name in --groups", 0) end
    out[#out + 1] = g
  end
  return out
end

local function resolve_groups(groups)
  if groups == nil then
    local cfg = config.general().mcp
    groups = (type(cfg) == "table" and cfg.groups ~= nil) and cfg.groups or M.DEFAULT_GROUPS
  end
  if type(groups) ~= "table" then
    error("mcp.groups must be a list of group names", 0)
  end
  local total = 0
  for _ in pairs(groups) do total = total + 1 end
  if total ~= #groups then
    error("mcp.groups must be a list of group names", 0)
  end
  local names, include_user, list = {}, false, {}
  for _, g in ipairs(groups) do
    local spec = type(g) == "string" and M.GROUPS[g]
    if not spec then
      error(("unknown MCP group: %s (available: %s)"):format(tostring(g), group_names()), 0)
    end
    list[#list + 1] = g
    if spec == true then
      include_user = true
    else
      for _, name in ipairs(spec) do names[name] = true end
    end
  end
  return { names = names, user = include_user, list = list }
end
M.resolve_groups = resolve_groups

function M.parse_args(args)
  local opts = { allow_edits = false }
  local i = 2
  while i <= #args do
    local a = args[i]
    local flag, inline = a:match("^(%-%-[^=]+)=(.*)$")
    flag = flag or a
    local function next_val()
      if inline ~= nil then return inline end
      i = i + 1
      local v = args[i]
      if not v then error(flag .. " requires a value", 0) end
      return v
    end
    if a == "--help" or a == "-h" then
      opts.help = true
      return opts
    elseif flag == "--cwd" then
      opts.cwd = next_val()
    elseif flag == "--bot" then
      opts.bot_id = next_val()
    elseif flag == "--groups" then
      opts.groups = split_groups(next_val())
    elseif a == "--allow-edits" then
      opts.allow_edits = true
    else
      error("unknown option for teia mcp: " .. tostring(a), 0)
    end
    i = i + 1
  end

  if opts.bot_id ~= nil then
    if opts.cwd ~= nil then error("--cwd cannot be used with --bot", 0) end
    local id = tonumber(opts.bot_id)
    if not id or id < 1 or math.floor(id) ~= id then
      error("invalid --bot id: " .. tostring(opts.bot_id), 0)
    end
    local bot = store.bot(id)
    if not bot then error("bot not found: " .. tostring(id), 0) end
    opts.bot = bot
    opts.bot_id = nil
  elseif opts.cwd ~= nil then
    local st = core.stat(opts.cwd)
    if not st or st.type ~= "dir" then
      error("missing or invalid --cwd directory: " .. tostring(opts.cwd), 0)
    end
    opts.cwd = core.realpath(opts.cwd) or opts.cwd
  else
    opts.cwd = core.cwd()
  end

  resolve_groups(opts.groups)
  return opts
end

local function default_write(tbl)
  if core.stopping() then return end
  local line, err = core.json_encode(tbl)
  if not line then
    io.stderr:write("teia mcp: json_encode error: ", tostring(err), "\n")
    return
  end
  io.stdout:write(line, "\n")
  io.stdout:flush()
end

local function send_result(send, id, result)
  local msg = { jsonrpc = "2.0", id = id, result = result }
  send(msg)
  return msg
end

local function send_error(send, id, code, message)
  local msg = { jsonrpc = "2.0", id = id, error = { code = code, message = util.utf8(tostring(message)) } }
  send(msg)
  return msg
end

local function tool_result(text, ok)
  return {
    content = core.json_array({ { type = "text", text = util.utf8(tostring(text)) } }),
    isError = not ok,
  }
end

local function is_allowed(srv, name)
  local t = tools.get(name)
  if not t or (t.bot and not srv.ctx.bot) then return false end
  if srv.allowed.names[name] then return true end
  return srv.allowed.user and t.user == true
end

function M.allowed_specs(srv)
  local out = {}
  for _, spec in ipairs(tools.specs(srv.ctx)) do
    local f = spec["function"]
    if is_allowed(srv, f.name) then
      out[#out + 1] = {
        name = f.name,
        description = f.description,
        inputSchema = f.parameters,
      }
    end
  end
  return core.json_array(out)
end

function M.new(opts)
  opts = opts or {}
  local bot = opts.bot
  if type(bot) == "number" or (not bot and opts.bot_id ~= nil) then
    local id = tonumber(bot or opts.bot_id)
    bot = id and store.bot(id) or error("bot not found: " .. tostring(bot or opts.bot_id), 0)
  end
  local allow_edits = opts.allow_edits == true
  local ctx = {
    cwd = not bot and (opts.cwd or core.cwd()) or nil,
    bot = bot,
    home = bot and bots.dir(bot) or nil,
    roots = bot and function() return bots.roots(bot) end or nil,
    notify = function(s) io.stderr:write("teia mcp: ", util.printable(s), "\n") end,
    -- Never approve memory, write, delete, tool, cmd, read, steps, or nil over stdio.
    approve = function(_, kind) return allow_edits and kind == "edit" end,
  }
  return {
    ctx = ctx,
    allowed = resolve_groups(opts.groups),
    write = opts.write or default_write,
    active = 0,
    inflight = {},
    turns = {},
    eof = false,
    stopped = false,
  }
end

local function finish_shutdown(srv)
  if srv.stopped then return end
  srv.stopped = true
  for turn in pairs(srv.turns) do turn:cancel() end
  worker.cancel_queued()
  store.end_run("finished")
  core.stop(0)
end

function M.handle_message(srv, msg, write)
  local send = write or srv.write
  if type(msg) ~= "table" then
    return send_error(send, core.null, -32600, "Invalid Request")
  end
  local has_id = msg.id ~= nil and msg.id ~= core.null
  if (msg.jsonrpc ~= nil and msg.jsonrpc ~= "2.0") or type(msg.method) ~= "string" or msg.method == "" then
    return send_error(send, has_id and msg.id or core.null, -32600, "Invalid Request")
  end
  if not has_id then
    if msg.method == "notifications/cancelled" and type(msg.params) == "table" and msg.params.requestId ~= nil then
      local turn = srv.inflight[msg.params.requestId]
      if turn then turn:cancel() end
    end
    return nil
  end

  local method = msg.method
  if method == "initialize" then
    return send_result(send, msg.id, {
      protocolVersion = PROTOCOL_VERSION,
      capabilities = { tools = {} },
      serverInfo = { name = "teia", version = core.version },
    })
  elseif method == "ping" then
    return send_result(send, msg.id, {})
  elseif method == "tools/list" then
    return send_result(send, msg.id, { tools = M.allowed_specs(srv) })
  elseif method == "tools/call" then
    local params = msg.params
    if type(params) ~= "table" or type(params.name) ~= "string" or params.name == "" then
      return send_error(send, msg.id, -32602, "Invalid params: tool name is required")
    end
    local args = params.arguments
    if args == core.null then args = nil end
    if args ~= nil and type(args) ~= "table" then
      return send_error(send, msg.id, -32602, "Invalid params: arguments must be an object")
    end
    local raw = args == nil and "{}" or core.json_encode(args)
    if not raw or raw:sub(1, 1) ~= "{" then
      return send_error(send, msg.id, -32602, "Invalid params: arguments must be a JSON object")
    end
    if not is_allowed(srv, params.name) then
      return send_result(send, msg.id, tool_result("error: unknown or disallowed tool: " .. params.name, false))
    end

    local turn = Turn.new()
    local call_ctx = setmetatable({ turn = turn }, { __index = srv.ctx })
    srv.active = srv.active + 1
    srv.inflight[msg.id] = turn
    srv.turns[turn] = true
    local fut = future.go(function()
      return tools.call(params.name, raw, call_ctx)
    end)
    local resp
    fut:on_done(function(f)
      if srv.inflight[msg.id] == turn then srv.inflight[msg.id] = nil end
      srv.turns[turn] = nil
      srv.active = srv.active - 1
      if not srv.stopped then
        if f.value[1] then
          resp = send_result(send, msg.id, tool_result(f.value[2], f.value[3]))
        else
          resp = send_result(send, msg.id, tool_result("error: " .. tostring(f.value[2]), false))
        end
      end
      if srv.eof and srv.active == 0 then finish_shutdown(srv) end
    end)
    return resp, fut
  else
    return send_error(send, msg.id, -32601, "Method not found: " .. tostring(method))
  end
end

function M.serve(opts)
  local srv = M.new(opts)
  local on_chunk, flush = util.line_splitter(function(line)
    if not line:match("%S") then return end
    local msg, err = core.json_decode(line)
    if type(msg) ~= "table" then
      send_error(srv.write, core.null, -32700, "Parse error: " .. tostring(err or "invalid JSON"))
      return
    end
    M.handle_message(srv, msg)
  end)

  core.stdin(function(chunk)
    if not chunk then
      flush()
      srv.eof = true
      if srv.active == 0 then
        finish_shutdown(srv)
      else
        core.timer(EOF_GRACE_MS, function() finish_shutdown(srv) end)
      end
      return
    end
    on_chunk(chunk)
  end)
end

return M
