-- Client MCP server manager: stdio and HTTP servers configured in <config>/mcp.json.
local config = require("teia.config")
local core = require("teia.core")
local future = require("teia.future")
local mcp_client = require("teia.mcp_client")
local policy = require("teia.policy")
local runlua = require("teia.runlua")
local tools = require("teia.tools")
local util = require("teia.util")

local M = {}

local MAX_SERVERS = 32
local MAX_ID = 40
local MAX_COMMAND = 500
local MAX_URL = 1000
local MAX_ARGS = 64
local MAX_ARG_LEN = 1000
local MAX_CONFIG_BYTES = 256 * 1024
local VALID_TYPES = { string = true, number = true, integer = true, boolean = true, array = true, object = true }

-- Runtime state per server id:
-- { status = "idle"|"connected"|"disabled"|"error", error = string?, tools = {...}, client = mcp_client? }
local state = {}
local registered_groups = {}

local function config_path()
  return config.dir() .. "/mcp.json"
end

local function is_array(t)
  if type(t) ~= "table" then return false end
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n == #t
end

local function normalize_args(raw)
  if raw == nil or raw == core.null then return {} end
  if not is_array(raw) then util.raise(400, "args must be a list of strings") end
  if #raw > MAX_ARGS then util.raise(400, ("args cannot exceed %d items"):format(MAX_ARGS)) end
  local out = {}
  for i, v in ipairs(raw) do
    if type(v) ~= "string" then util.raise(400, ("arg %d must be a string"):format(i)) end
    if #v > MAX_ARG_LEN then util.raise(400, ("arg %d exceeds %d bytes"):format(i, MAX_ARG_LEN)) end
    out[i] = v
  end
  return out
end

local function validate_id(id)
  if type(id) ~= "string" or id == "" or #id > MAX_ID or not id:match("^[a-z][a-z0-9_-]*$") then
    util.raise(400, ("id must match ^[a-z][a-z0-9_-]*$ and be up to %d characters"):format(MAX_ID))
  end
  return id
end

local function validate_server(body)
  if type(body) ~= "table" then util.raise(400, "request body must be a JSON object") end
  local id = validate_id(body.id)
  local transport = body.transport
  if transport == nil or transport == core.null or transport == "" then transport = "stdio" end
  if transport ~= "stdio" and transport ~= "http" then
    util.raise(400, "transport must be stdio or http")
  end
  local enabled = body.enabled
  if enabled == nil or enabled == core.null then
    enabled = true
  elseif type(enabled) ~= "boolean" then
    util.raise(400, "enabled must be a boolean")
  end
  if transport == "http" then
    local url = body.url
    if type(url) ~= "string" or not url:match("^https?://%S+$") then
      util.raise(400, "url must be a valid http(s) URL")
    end
    if #url > MAX_URL then util.raise(400, ("url exceeds %d bytes"):format(MAX_URL)) end
    return id, {
      transport = "http",
      url = url,
      enabled = enabled,
    }
  end
  local command = body.command
  if type(command) ~= "string" or not command:match("%S") then util.raise(400, "command is required") end
  if #command > MAX_COMMAND then util.raise(400, ("command exceeds %d bytes"):format(MAX_COMMAND)) end
  local args = normalize_args(body.args)
  return id, {
    transport = "stdio",
    command = command,
    args = args,
    enabled = enabled,
  }
end

local function read_config()
  local raw = util.read_file(config_path(), MAX_CONFIG_BYTES)
  if not raw or not raw:match("%S") then return {} end
  local ok, data = pcall(core.json_decode, raw)
  if not ok or type(data) ~= "table" or type(data.mcpServers) ~= "table" then return {} end
  local out = {}
  for id, s in pairs(data.mcpServers) do
    if type(id) == "string" and type(s) == "table" then
      local transport = s.transport == "http" and "http" or "stdio"
      if transport == "http" then
        if type(s.url) == "string" and s.url:match("^https?://%S+$") and #s.url <= MAX_URL then
          out[id] = {
            transport = "http",
            url = s.url,
            enabled = s.enabled ~= false,
          }
        end
      elseif type(s.command) == "string" and s.command ~= "" then
        local args = {}
        if type(s.args) == "table" then
          for _, a in ipairs(s.args) do
            if type(a) == "string" then args[#args + 1] = a end
          end
        end
        out[id] = {
          transport = "stdio",
          command = s.command,
          args = args,
          enabled = s.enabled ~= false,
        }
      end
    end
  end
  return out
end

local function write_config(servers)
  assert(core.mkdir(config.dir()))
  local encoded_servers = {}
  for id, s in pairs(servers) do
    if s.transport == "http" then
      encoded_servers[id] = {
        transport = "http",
        url = s.url,
        enabled = s.enabled ~= false,
      }
    else
      encoded_servers[id] = {
        transport = "stdio",
        command = s.command,
        args = core.json_array(s.args or {}),
        enabled = s.enabled ~= false,
      }
    end
  end
  local payload = assert(core.json_encode({ mcpServers = encoded_servers }))
  util.write_file(config_path(), payload .. "\n")
end

local function same_args(a, b)
  a = a or {}
  b = b or {}
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function close_client(id)
  local st = state[id]
  if st and st.client then
    pcall(function() st.client:close() end)
    st.client = nil
  end
end

local function unregister_tools(id)
  local group = registered_groups[id]
  if not group then return end
  local names = tools.GROUPS[group]
  if names then
    for _, name in ipairs(names) do tools.unregister(name) end
  end
  tools.unregister_group(group)
  registered_groups[id] = nil
end

local function convert_schema(schema)
  if type(schema) ~= "table" or type(schema.properties) ~= "table" then
    return {}, {}
  end
  local params = {}
  for k, p in pairs(schema.properties) do
    if type(k) == "string" and k ~= "" and type(p) == "table" then
      local ptype = p.type
      if type(ptype) == "table" then
        local picked = nil
        for _, candidate in ipairs(ptype) do
          if VALID_TYPES[candidate] then picked = candidate; break end
        end
        ptype = picked
      end
      if not VALID_TYPES[ptype] then ptype = "string" end
      local prop = { type = ptype }
      if type(p.description) == "string" and p.description ~= "" then prop.description = p.description end
      if type(p.enum) == "table" then prop.enum = p.enum end
      if type(p.items) == "table" then prop.items = p.items end
      if type(p.properties) == "table" then prop.properties = p.properties end
      if type(p.required) == "table" then prop.required = p.required end
      params[k] = prop
    end
  end
  local req = {}
  if type(schema.required) == "table" then
    for _, r in ipairs(schema.required) do
      if type(r) == "string" and params[r] ~= nil then
        req[#req + 1] = r
      end
    end
  end
  return params, req
end

local function ensure_connected(id)
  local servers = read_config()
  local s = servers[id]
  if not s or s.enabled == false then
    close_client(id)
    unregister_tools(id)
    error("MCP server " .. id .. " is not enabled", 0)
  end
  local st = state[id]
  if st and st.client and st.client:is_alive() then
    return st.client
  end
  local ok, client_or_err = pcall(mcp_client.connect, {
    transport = s.transport,
    command = s.command,
    args = s.args,
    url = s.url,
  })
  if not ok then
    state[id] = { status = "error", error = tostring(client_or_err), tools = st and st.tools or {} }
    error(client_or_err, 0)
  end
  if not st then
    st = { tools = {} }
    state[id] = st
  end
  st.client = client_or_err
  st.status = "connected"
  st.error = nil
  return client_or_err
end

local function invoke_tool(id, remote_name, args, ctx, opts)
  local decision = policy.decide_for(ctx, "run_command", "ask")
  if decision == "deny" then
    error("policy denies run_command: cannot run MCP tool " .. id .. "/" .. remote_name, 0)
  end
  if opts and opts.check then
    tools.run_checks("mcp_" .. id .. "__" .. (remote_name:gsub("[^%w_]", "_")), args or {}, ctx)
  end
  local auto = (policy.for_ctx(ctx) == nil) and policy.auto_approves(ctx and ctx.approval_mode, "cmd")
  if decision == "ask" and not auto then
    if not ctx or not ctx.approve then
      error("the user did not authorize MCP tool " .. id .. "/" .. remote_name, 0)
    end
    local encoded = core.json_encode(args or {}) or "{}"
    local prompt = ("Allow MCP tool %s/%s?\n%s"):format(id, remote_name, util.cut(encoded, 1000))
    if not ctx.approve(prompt, "cmd") then
      error("the user did not authorize MCP tool " .. id .. "/" .. remote_name, 0)
    end
  end
  if ctx and ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
  local client = ensure_connected(id)
  local off = ctx and ctx.turn and ctx.turn:on_cancel(function()
    pcall(function() client:close() end)
  end)
  local ok, res = pcall(client.call_tool, client, remote_name, args or {})
  if off then off() end
  if ctx and ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
  if not ok then error(res, 0) end
  return res
end

local function register_tools(id, tool_list)
  unregister_tools(id)
  if type(tool_list) ~= "table" or #tool_list == 0 then return end
  local group = "mcp_" .. id
  local names, seen = {}, {}
  for _, t in ipairs(tool_list) do
    local safe = type(t.name) == "string" and t.name:gsub("[^%w_]", "_") or ""
    if safe ~= "" then
      local full_name = group .. "__" .. safe
      if not seen[full_name] then
        seen[full_name] = true
        local params, req = convert_schema(t.inputSchema)
        local desc = (type(t.description) == "string" and t.description ~= "") and t.description or t.name
        local remote_name = t.name
        tools.register({
          name = full_name,
          access = "write",
          capability = "run_command",
          web = false,
          description = ("[MCP %s] %s"):format(id, desc),
          parameters = params,
          required = req,
          run = function(args, ctx)
            return invoke_tool(id, remote_name, args, ctx)
          end,
        })
        names[#names + 1] = full_name
      end
    end
  end
  if #names > 0 then
    tools.register_group({ name = group, tools = names, auto = true })
    registered_groups[id] = group
  end
end

local function format_entry(id, s)
  local st = state[id]
  local status = (s.enabled == false) and "disabled" or (st and st.status) or "idle"
  local tool_list = {}
  for _, t in ipairs(st and st.tools or {}) do
    tool_list[#tool_list + 1] = {
      name = t.name,
      description = t.description or "",
    }
  end
  return {
    id = id,
    transport = s.transport or "stdio",
    command = s.command,
    args = s.transport == "http" and nil or core.json_array(s.args or {}),
    url = s.url,
    enabled = s.enabled ~= false,
    status = status,
    error = st and st.error or nil,
    tools = core.json_array(tool_list),
  }
end

function M.list()
  local servers = read_config()
  local ids = {}
  for id in pairs(servers) do ids[#ids + 1] = id end
  table.sort(ids)
  local out = {}
  for _, id in ipairs(ids) do
    out[#out + 1] = format_entry(id, servers[id])
  end
  return { servers = core.json_array(out) }
end

function M.save(body)
  local id, entry = validate_server(body)
  local servers = read_config()
  local prev = servers[id]
  if not prev then
    local count = 0
    for _ in pairs(servers) do count = count + 1 end
    if count >= MAX_SERVERS then
      util.raise(400, ("cannot configure more than %d MCP servers"):format(MAX_SERVERS))
    end
  end
  local changed = not prev
    or prev.transport ~= entry.transport
    or prev.command ~= entry.command
    or prev.url ~= entry.url
    or not same_args(prev.args, entry.args)
  servers[id] = entry
  write_config(servers)
  if not entry.enabled or changed then
    close_client(id)
    unregister_tools(id)
    if state[id] then
      state[id].status = entry.enabled and "idle" or "disabled"
      state[id].error = nil
      if changed then state[id].tools = {} end
    end
  end
  return format_entry(id, entry)
end

function M.remove(id)
  id = validate_id(id)
  local servers = read_config()
  if not servers[id] then util.raise(404, "MCP server not found: " .. id) end
  servers[id] = nil
  write_config(servers)
  close_client(id)
  unregister_tools(id)
  state[id] = nil
  return { ok = true }
end

function M.toggle(id, enabled)
  id = validate_id(id)
  if type(enabled) ~= "boolean" then util.raise(400, "enabled must be a boolean") end
  local servers = read_config()
  local s = servers[id]
  if not s then util.raise(404, "MCP server not found: " .. id) end
  s.enabled = enabled
  write_config(servers)
  if not enabled then
    close_client(id)
    unregister_tools(id)
    if state[id] then
      state[id].status = "disabled"
      state[id].error = nil
    end
  else
    if state[id] then
      state[id].status = (state[id].client and state[id].client:is_alive()) and "connected" or "idle"
      state[id].error = nil
      if state[id].tools and #state[id].tools > 0 then
        register_tools(id, state[id].tools)
      end
    end
  end
  return format_entry(id, s)
end

function M.probe(id)
  id = validate_id(id)
  local servers = read_config()
  local s = servers[id]
  if not s then util.raise(404, "MCP server not found: " .. id) end
  close_client(id)
  local res = future.wait(future.go(function()
    local client = mcp_client.connect({
      transport = s.transport,
      command = s.command,
      args = s.args,
      url = s.url,
    })
    local ok_list, discovered = pcall(client.list_tools, client)
    if not ok_list then
      pcall(function() client:close() end)
      error(discovered, 0)
    end
    return { client = client, tools = discovered }
  end))
  if not res or not res[1] then
    local msg = tostring(res and res[2] or "probe failed")
    state[id] = { status = "error", error = msg, tools = {} }
    unregister_tools(id)
    util.raise(400, msg)
  end
  local result = res[2]
  state[id] = {
    status = "connected",
    error = nil,
    tools = result.tools,
    client = result.client,
  }
  if s.enabled ~= false then
    register_tools(id, result.tools)
  else
    unregister_tools(id)
  end
  return format_entry(id, s)
end

function M.shutdown()
  for id in pairs(state) do
    close_client(id)
    unregister_tools(id)
  end
  state = {}
end

local function check_code_mode_access(ctx, job)
  if job and job.test then error("tests cannot access MCP servers", 0) end
  if job and job.workflow then error("workflows cannot access MCP servers directly", 0) end
  if policy.decide_for(ctx, "run_command", "ask") == "deny" then
    error("policy denies run_command: cannot access MCP servers", 0)
  end
end

local function validate_server_id(id)
  if type(id) ~= "string" or id == "" or #id > MAX_ID or not id:match("^[a-z][a-z0-9_-]*$") then
    error("invalid MCP server id", 0)
  end
  return id
end

runlua.register_method("mcp_list", function(a, ctx, job)
  check_code_mode_access(ctx, job)
  local server = a and a.server
  if server == nil or server == core.null or server == "" then
    local servers = read_config()
    local ids = {}
    for id, s in pairs(servers) do
      if s.enabled ~= false then ids[#ids + 1] = id end
    end
    table.sort(ids)
    local out = {}
    for _, id in ipairs(ids) do
      local s = servers[id]
      local st = state[id]
      local tool_summaries = {}
      for _, t in ipairs(st and st.tools or {}) do
        tool_summaries[#tool_summaries + 1] = { name = t.name, description = t.description or "" }
      end
      out[#out + 1] = {
        id = id,
        transport = s.transport or "stdio",
        status = (st and st.status) or "idle",
        tools = core.json_array(tool_summaries),
      }
    end
    return core.json_array(out)
  end

  local id = validate_server_id(server)
  local servers = read_config()
  local s = servers[id]
  if not s or s.enabled == false then
    error("MCP server " .. id .. " is not enabled", 0)
  end
  local st = state[id]
  local tool_list
  if st and st.client and st.client:is_alive() and st.tools and #st.tools > 0 then
    tool_list = st.tools
  else
    if not (st and st.client and st.client:is_alive()) then
      local decision = policy.decide_for(ctx, "run_command", "ask")
      local auto = (policy.for_ctx(ctx) == nil) and policy.auto_approves(ctx and ctx.approval_mode, "cmd")
      if decision == "ask" and not auto then
        if not ctx or not ctx.approve or not ctx.approve(("Connect to MCP server %s to list its tools?"):format(id), "cmd") then
          error(("the user did not authorize connecting to MCP server %s"):format(id), 0)
        end
      end
    end
    local client = ensure_connected(id)
    local off = ctx and ctx.turn and ctx.turn:on_cancel(function()
      pcall(function() client:close() end)
    end)
    local ok, discovered = pcall(client.list_tools, client)
    if off then off() end
    if ctx and ctx.turn and ctx.turn.cancelled then error("cancelled", 0) end
    if not ok then error(discovered, 0) end
    state[id].tools = discovered
    tool_list = discovered
  end
  local detailed = {}
  for _, t in ipairs(tool_list or {}) do
    detailed[#detailed + 1] = {
      name = t.name,
      description = util.cut(util.utf8(t.description or ""), 400),
      inputSchema = t.inputSchema,
    }
  end
  return {
    id = id,
    status = state[id].status,
    tools = core.json_array(detailed),
  }
end)

runlua.register_method("mcp_call", function(a, ctx, job)
  check_code_mode_access(ctx, job)
  local id = validate_server_id(a and a.server)
  local tool = a and a.tool
  if type(tool) ~= "string" or tool == "" or #tool > 200 then
    error("invalid MCP tool name", 0)
  end
  local raw_args = a and a.args
  local clean_args
  if raw_args == nil or raw_args == core.null then
    clean_args = {}
  elseif type(raw_args) ~= "table" then
    error("args must be a table", 0)
  else
    clean_args = runlua.strip_nulls(raw_args)
  end
  local servers = read_config()
  local s = servers[id]
  if not s or s.enabled == false then
    error("MCP server " .. id .. " is not enabled", 0)
  end
  local res = invoke_tool(id, tool, clean_args, ctx, { check = true })
  return util.cut(util.utf8(tostring(res or "")), 1024 * 1024)
end)

return M
