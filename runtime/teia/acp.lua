-- Generic ACP (Agent Client Protocol) JSON-RPC 2.0 client over stdio.
local core = require("teia.core")
local effort = require("teia.effort")
local future = require("teia.future")
local util = require("teia.util")
local worker = require("teia.worker")

local DEFAULT_TIMEOUT_MS = 30000
local STDERR_TAIL = 4096
local IDLE_MS = 600000
local CANCEL_GRACE = 5 -- seconds
local GRACE_STEP_MS = 100
local LEVELS_WAIT, LEVELS_STEP = 1, 0.02 -- seconds, for the effort levels of a new model

local COMMANDS_WAIT = 3 -- seconds, after a session was opened

local M = {}
local Client = {}
Client.__index = Client

local pool = {}
local inflight = {}
local retired = {} -- out of the pool, process maybe still running

local function pool_remove(client)
  if client.pool_key and pool[client.pool_key] == client then
    pool[client.pool_key] = nil
  end
end

-- A client that left a prompt unanswered is never handed out again, so that late output cannot
-- reach a later turn. It is closed at once unless other sessions are still using it.
local function retire(client)
  pool_remove(client)
  client.retired = true
  retired[client] = true
  if next(client.handlers) == nil and next(client.pending) == nil then client:close() end
end

local function write_msg(client, tbl)
  if client.dead or not client.proc then return nil, "ACP client is closed" end
  local line, err = core.json_encode(tbl)
  if not line then return nil, "JSON encode error: " .. tostring(err) end
  if not client.proc:write(line .. "\n") then
    return nil, "failed to write to ACP process"
  end
  return true
end

local function find_handler(client, session_id)
  if session_id ~= nil and session_id ~= core.null then
    return client.handlers[session_id]
  end
  -- Fall back to the single active turn handler when a server omits sessionId.
  local k, h = next(client.handlers)
  if k ~= nil and next(client.handlers, k) == nil then return h end
  return nil
end

local function find_option(options, pred)
  for _, o in ipairs(options) do
    if type(o) == "table" and type(o.optionId) == "string" and pred(o) then
      return o.optionId
    end
  end
end

local function choose_permission_outcome(options, decision)
  options = type(options) == "table" and options or {}
  if type(decision) == "string" and decision ~= "" then
    if find_option(options, function(o) return o.optionId == decision end) then
      return { outcome = "selected", optionId = decision }
    end
  end
  if decision then
    local chosen = find_option(options, function(o) return o.kind == "allow_once" end)
      or find_option(options, function(o) return o.kind == "allow_always" end)
      or find_option(options, function(o)
        return o.optionId:lower():find("allow", 1, true)
          or (type(o.name) == "string" and o.name:lower():find("allow", 1, true))
      end)
      or find_option(options, function() return true end)
    if chosen then return { outcome = "selected", optionId = chosen } end
    return { outcome = "cancelled" }
  end
  local chosen = find_option(options, function(o) return o.kind == "reject_once" end)
    or find_option(options, function(o) return o.kind == "reject_always" end)
  if chosen then return { outcome = "selected", optionId = chosen } end
  return { outcome = "cancelled" }
end

local function handle_request(client, msg)
  -- Run in a task so waiting on user approval never blocks reading stdout.
  future.go(function()
    if client.dead then return end
    if msg.method == "session/request_permission" then
      local params = type(msg.params) == "table" and msg.params or {}
      local h = find_handler(client, params.sessionId)
      local decision = false
      if h and h.on_permission then
        local ok, res = pcall(h.on_permission, params)
        if ok then
          decision = res
        else
          io.stderr:write("teia: acp on_permission: ", tostring(res), "\n")
        end
      end
      if client.dead then return end
      local outcome = choose_permission_outcome(params.options, decision)
      write_msg(client, { jsonrpc = "2.0", id = msg.id, result = { outcome = outcome } })
    else
      write_msg(client, {
        jsonrpc = "2.0",
        id = msg.id,
        error = { code = -32601, message = "Method not found: " .. tostring(msg.method) },
      })
    end
  end)
end

-- The option for the reasoning effort in a full list of them: agents name it as they like, but it has a
-- category. Its levels depend on the model, so what comes last counts.
local function keep_effort(client, session_id, res)
  if type(res) ~= "table" or type(res.configOptions) ~= "table" or type(session_id) ~= "string" then return end
  local found
  for _, o in ipairs(res.configOptions) do
    if type(o) == "table" and o.category == "thought_level" and type(o.id) == "string" then
      local levels, usual = {}, nil
      for _, v in ipairs(type(o.options) == "table" and o.options or {}) do
        local value = type(v) == "table" and v.value
        if value == "default" then usual = value elseif effort.valid(value) then levels[#levels + 1] = value end
      end
      found = { id = o.id, value = o.currentValue, levels = levels, usual = usual }
      break
    end
  end
  client.session_effort[session_id] = found
end

local function parse_commands(list)
  local out = {}
  for _, c in ipairs(type(list) == "table" and list or {}) do
    if type(c) == "table" and type(c.name) == "string" and c.name ~= "" then
      out[#out + 1] = { name = c.name, description = c.description, hint = type(c.input) == "table" and c.input.hint or nil }
    end
  end
  return out
end

local function handle_line(client, line)
  if line == "" then return end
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

  if msg.method ~= nil and not has_id then
    if msg.method == "session/update" and type(msg.params) == "table" then
      local u = type(msg.params.update) == "table" and msg.params.update or {}
      -- Not only during a prompt: it may come with the session or after the answer.
      if u.sessionUpdate == "usage_update" and type(msg.params.sessionId) == "string" then
        local used, size = tonumber(u.used), tonumber(u.size)
        local seen = { used = used and used >= 0 and used or nil, size = size and size > 0 and size or nil }
        client.session_context[msg.params.sessionId] = seen
        local hook = client.on_context[msg.params.sessionId]
        local ok, err = pcall(hook or function() end, seen)
        if not ok then io.stderr:write("teia: acp on_context: ", tostring(err), "\n") end
      end
      if u.sessionUpdate == "available_commands_update" then client.commands = parse_commands(u.availableCommands) end
      if u.sessionUpdate == "config_option_update" then keep_effort(client, msg.params.sessionId, u) end
      local h = find_handler(client, msg.params.sessionId)
      if h and h.on_update then
        local ok, err = pcall(h.on_update, msg.params)
        if not ok then io.stderr:write("teia: acp on_update: ", tostring(err), "\n") end
      end
    end
    return
  end

  if msg.method ~= nil and has_id then
    handle_request(client, msg)
  end
end

local function extract_text(content)
  if type(content) ~= "table" then return nil end
  if (content.type == "text" or content.type == "thinking" or content.type == nil) and type(content.text) == "string" then
    return content.text
  end
  if #content > 0 then
    local out = {}
    for _, block in ipairs(content) do
      if type(block) == "table"
        and (block.type == "text" or block.type == "thinking" or block.type == nil)
        and type(block.text) == "string" then
        out[#out + 1] = block.text
      end
    end
    if #out > 0 then return table.concat(out) end
  end
  return nil
end

local function schedule_evict(client)
  if client.dead or not client.pool_key then return end
  client.evict_seq = (client.evict_seq or 0) + 1
  local seq = client.evict_seq
  local elapsed = core.hrtime() - client.last_used
  local delay = math.max(1, IDLE_MS - elapsed)
  core.timer(delay, function()
    if client.dead or client.evict_seq ~= seq then return end
    if pool[client.pool_key] ~= client and not client.retired then return end
    if core.hrtime() - client.last_used < IDLE_MS - 10 then
      return schedule_evict(client)
    end
    if next(client.handlers) ~= nil or next(client.pending) ~= nil then
      client.last_used = core.hrtime()
      return schedule_evict(client)
    end
    client:close()
  end)
end

function M.connect(argv, opts)
  opts = opts or {}
  assert(type(argv) == "table" and type(argv[1]) == "string" and argv[1] ~= "", "acp: argv is required")
  local client = setmetatable({
    argv = argv,
    cwd = opts.cwd,
    timeout_ms = opts.timeout_ms or DEFAULT_TIMEOUT_MS,
    next_id = 0,
    pending = {},
    handlers = {},
    session_context = {}, on_context = {}, -- session id -> { used, size } as last told, and who wants to know
    session_effort = {}, -- session id -> { id, value, levels, usual }, as last told
    model_set = {}, -- session id -> { effort = what session_effort had } once the model changed, until set_effort
    effort_set = {}, -- session id -> true while it runs at a level that teia chose
    session_modes = {}, -- session id -> { ids, current }, as reported when it was opened
    commands = nil, -- { { name, description, hint } }, as last told by any session
    spare = nil, -- { id, res, cwd }: a session opened only to learn the commands, for the next conversation
    dead = false,
    initialized = false,
    capabilities = nil,
    stderr = "",
    last_used = core.hrtime(),
  }, Client)

  local on_out, flush_out = util.line_splitter(function(line)
    handle_line(client, line)
  end)

  local proc, err = core.process({
    argv = util.resolve_argv(argv),
    stdin = true,
    cwd = opts.cwd,
    on_stdout = on_out,
    on_stderr = function(s)
      client.stderr = (client.stderr .. s):sub(-STDERR_TAIL)
    end,
    on_exit = function(code, signal, reason)
      flush_out()
      client.dead = true
      pool_remove(client)
      retired[client] = nil
      local parts = { "code " .. tostring(code) }
      if signal and signal ~= 0 then parts[#parts + 1] = "signal " .. tostring(signal) end
      if reason then parts[#parts + 1] = tostring(reason) end
      local msg = "ACP process exited (" .. table.concat(parts, ", ") .. ")"
      if client.stderr ~= "" then
        msg = msg .. ": " .. util.oneline(client.stderr, 200)
      end
      local pending = client.pending
      client.pending = {}
      for _, f in pairs(pending) do
        f:resolve({ error = { message = msg } })
      end
    end,
  })
  if not proc then
    client.dead = true
    return nil, err
  end
  client.proc = proc
  return client, nil
end

function Client:request(method, params, opts)
  opts = opts or {}
  if self.dead then return nil, "ACP client is closed" end
  self.last_used = core.hrtime()
  self.next_id = self.next_id + 1
  local id = self.next_id
  local f = future.new()
  self.pending[id] = f

  local ok, werr = write_msg(self, { jsonrpc = "2.0", id = id, method = method, params = params })
  if not ok then
    self.pending[id] = nil
    return nil, werr
  end
  if opts.on_sent then opts.on_sent(id) end

  local timeout_ms = opts.timeout_ms
  if timeout_ms == nil then timeout_ms = self.timeout_ms end
  local timeout_s = timeout_ms and (timeout_ms / 1000) or nil
  if not f:wait_done(timeout_s) then
    self.pending[id] = nil
    return nil, ("ACP request %s timed out after %dms"):format(tostring(method), timeout_ms)
  end

  self.last_used = core.hrtime()
  schedule_evict(self)
  local v = f.value
  if v.forced then return nil, v.forced end
  if v.error ~= nil and v.error ~= core.null then
    local msg = type(v.error) == "table" and (v.error.message or core.json_encode(v.error)) or tostring(v.error)
    return nil, msg
  end
  if v.result == nil then return true, nil end
  return v.result, nil
end

function Client:notify(method, params)
  self.last_used = core.hrtime()
  return write_msg(self, { jsonrpc = "2.0", method = method, params = params })
end

function Client:initialize()
  local res, err = self:request("initialize", {
    protocolVersion = 1,
    clientCapabilities = {},
    clientInfo = { name = "teia", version = core.version },
  })
  if not res then return nil, err end
  self.capabilities = type(res) == "table" and type(res.agentCapabilities) == "table" and res.agentCapabilities or {}
  self.initialized = true
  return res, nil
end

-- The modes of its own that an agent advertises in a session/new or session/load result: `modes`,
-- or else the config option "mode". Returns their ids, empty if it has neither, and the current one.
function M.native_modes(res)
  local ids, current = {}, nil
  if type(res) ~= "table" then return ids, current end
  local function collect(list, key)
    if type(list) ~= "table" then return end
    for _, m in ipairs(list) do
      if type(m) == "table" and type(m[key]) == "string" and m[key] ~= "" then ids[#ids + 1] = m[key] end
    end
  end
  if type(res.modes) == "table" then
    collect(res.modes.availableModes, "id")
    current = res.modes.currentModeId
  end
  if #ids == 0 and type(res.configOptions) == "table" then
    for _, o in ipairs(res.configOptions) do
      if type(o) == "table" and o.id == "mode" then
        collect(o.options, "value")
        current = o.currentValue
        break
      end
    end
  end
  if #ids == 0 or type(current) ~= "string" then current = nil end
  return ids, current
end

local function keep_modes(client, session_id, res)
  local ids, current = M.native_modes(res)
  client.session_modes[session_id] = { ids = ids, current = current }
end

function Client:new_session(cwd, mcp_servers)
  local spare = self.spare
  if spare and not mcp_servers and spare.cwd == cwd then
    self.spare = nil
    return spare.id, spare.res
  end
  local res, err = self:request("session/new", {
    cwd = cwd or self.cwd or core.cwd(),
    mcpServers = type(mcp_servers) == "table" and core.json_array(mcp_servers) or core.json_array(),
  })
  if not res then return nil, err end
  if type(res) ~= "table" or type(res.sessionId) ~= "string" or res.sessionId == "" then
    return nil, "ACP session/new returned no sessionId"
  end
  keep_modes(self, res.sessionId, res)
  keep_effort(self, res.sessionId, res)
  local known = self.session_effort[res.sessionId]
  self.fresh_effort = known and known.value or self.fresh_effort
  return res.sessionId, res
end

function Client:load_session(session_id, cwd, mcp_servers)
  local res, err = self:request("session/load", {
    sessionId = session_id,
    cwd = cwd or self.cwd or core.cwd(),
    mcpServers = type(mcp_servers) == "table" and core.json_array(mcp_servers) or core.json_array(),
  })
  if res then keep_modes(self, session_id, res); keep_effort(self, session_id, res) end
  return res, err
end

-- The model a `configOptions` array (or a `config_option_update` update) reports: the entry
-- with id "model", its currentValue.
function M.config_model(x)
  local list = type(x) == "table" and (x.configOptions or x) or nil
  if type(list) ~= "table" then return nil end
  for _, o in ipairs(list) do
    if type(o) == "table" and o.id == "model" and type(o.currentValue) == "string" and o.currentValue ~= "" then
      return o.currentValue
    end
  end
  return nil
end

function Client:set_config_option(session_id, config_id, value)
  local res, err = self:request("session/set_config_option", {
    sessionId = session_id,
    configId = config_id,
    value = value,
  })
  keep_effort(self, session_id, res)
  return res, err
end

-- Puts the session at the closest level its model has, or, with want = nil, back at what a new session
-- has. Returns the level, or nil, err.
function Client:set_effort(session_id, want)
  local changed, err = self.model_set[session_id], nil
  self.model_set[session_id] = nil
  -- An agent may tell the levels of the new model only after it said that the model was set.
  local deadline = core.hrtime() + LEVELS_WAIT * 1000
  while changed and self.session_effort[session_id] == changed.effort and core.hrtime() < deadline and not self.dead do
    future.sleep(LEVELS_STEP)
  end
  for _ = 1, 2 do
    local known = self.session_effort[session_id]
    if not known then return nil, "the model has no reasoning effort to choose" end
    local level
    if want then level = effort.fit(known.levels, want)
    else level = known.usual or self.fresh_effort and effort.fit(known.levels, self.fresh_effort) end
    if not level then return nil, want and "the model has no levels" or "the agent does not tell its default" end
    if level == known.value then
      self.effort_set[session_id] = want and true or nil
      return level
    end
    local res
    res, err = self:set_config_option(session_id, known.id, level)
    if res then
      self.effort_set[session_id] = want and true or nil
      return level
    end
    if self.session_effort[session_id] == known then break end -- the same levels would fail again
  end
  return nil, err
end

-- Agents may offer a setting only as a config option and not through its own method.
local function set_or_config(client, method, params, config_id, value)
  local res, err = client:request(method, params)
  if res or not (err and err:lower():find("method not found", 1, true)) then return res, err end
  local res2, err2 = client:set_config_option(params.sessionId, config_id, value)
  if res2 then return res2, nil end
  return nil, ("%s and session/set_config_option both failed: %s; %s"):format(method, err, tostring(err2))
end

function Client:set_model(session_id, model_id)
  local before = { effort = self.session_effort[session_id] }
  local res, err = set_or_config(self, "session/set_model", { sessionId = session_id, modelId = model_id }, "model", model_id)
  if res then self.model_set[session_id] = before end
  return res, err
end

function Client:set_mode(session_id, mode_id)
  local known = self.session_modes[session_id]
  if known and #known.ids > 0 then
    local offered = false
    for _, id in ipairs(known.ids) do offered = offered or id == mode_id end
    if not offered then
      return nil, ("the agent does not offer mode %s (it offers: %s)"):format(tostring(mode_id), table.concat(known.ids, ", "))
    end
  end
  return set_or_config(self, "session/set_mode", { sessionId = session_id, modeId = mode_id }, "mode", mode_id)
end

-- Ends the pending prompt of a session for the caller's own reason (opts.turn already covers
-- "cancelled"). The agent is told to cancel; if it has not answered within the prompt's
-- cancel_grace, the prompt returns nil, reason. An answer in time is returned as usual, so the
-- caller has to remember that it asked. false if the session has no pending prompt.
function Client:abort(session_id, reason)
  local h = self.handlers[session_id]
  if not h then return false end
  h.abort(reason)
  return true
end

function Client:prompt(session_id, text, opts)
  opts = opts or {}
  if opts.turn and opts.turn.cancelled then return nil, "cancelled" end
  if self.dead then return nil, "ACP client is closed" end
  if self.handlers[session_id] then return nil, "session already has an active prompt" end
  local blocks = { { type = "text", text = text } }
  if opts.images and opts.images[1] then
    local can = self.capabilities and self.capabilities.promptCapabilities
    if type(can) ~= "table" or can.image ~= true then return nil, "this agent does not take images" end
    for _, image in ipairs(opts.images) do blocks[#blocks + 1] = { type = "image", mimeType = image.mime, data = image.data } end
  end

  local grace = opts.cancel_grace
  if grace == nil then grace = CANCEL_GRACE end

  local chunks = {}
  local handler = {
    on_permission = opts.on_permission,
    on_update = function(params)
      -- On its own pcall: a failing hook must not cost the update it was told about.
      if opts.on_any_update then
        local ok, herr = pcall(opts.on_any_update, params)
        if not ok then io.stderr:write("teia: acp on_any_update: ", tostring(herr), "\n") end
      end
      local u = type(params.update) == "table" and params.update or nil
      if not u then return end
      local kind = u.sessionUpdate
      if kind == "agent_message_chunk" then
        local s = extract_text(u.content)
        if s then
          chunks[#chunks + 1] = s
          if opts.on_text then opts.on_text(s) end
        end
      elseif kind == "agent_thought_chunk" then
        local s = extract_text(u.content)
        if s and opts.on_thought then opts.on_thought(s) end
      elseif kind == "tool_call" or kind == "tool_call_update" then
        if opts.on_tool then
          opts.on_tool({
            id = u.toolCallId,
            title = u.title,
            kind = u.kind,
            status = u.status,
            input = u.rawInput,
            output = u.rawOutput,
            content = u.content,
          })
        end
      elseif kind == "config_option_update" then
        local model = M.config_model(u)
        if model and opts.on_config then opts.on_config({ model = model }) end
      end
    end,
  }
  self.handlers[session_id] = handler

  local id, ending, finished
  handler.abort = function(reason)
    if ending or finished then return end
    ending = true
    self:notify("session/cancel", { sessionId = session_id })
    if not grace then return end
    local deadline = core.hrtime() + grace * 1000
    -- core.timer has no handle: short steps keep an answered prompt from leaving a long timer.
    local function arm()
      if core.stopping() then return end
      core.timer(math.max(1, math.min(deadline - core.hrtime(), GRACE_STEP_MS)), function()
        if finished then return end
        if core.hrtime() < deadline then return arm() end
        local f = self.pending[id]
        if not f then return end
        self.pending[id] = nil
        self.handlers[session_id] = nil
        retire(self)
        f:resolve({ forced = reason })
      end)
    end
    arm()
  end

  local off
  if opts.turn then
    off = opts.turn:on_cancel(function() handler.abort("cancelled") end)
  end

  local res, err = self:request("session/prompt", {
    sessionId = session_id,
    prompt = core.json_array(blocks),
  }, { timeout_ms = false, on_sent = function(n) id = n end })

  finished = true
  if off then off() end
  self.handlers[session_id] = nil
  self.last_used = core.hrtime()
  schedule_evict(self)

  if not res then return nil, err end
  if type(res) ~= "table" then res = {} end
  return {
    text = table.concat(chunks),
    stop_reason = res.stopReason,
    usage = res.usage,
  }, nil
end

function Client:close()
  self.dead = true
  pool_remove(self)
  retired[self] = nil
  if self.proc then self.proc:kill() end
end

function M.supported(agent_name)
  local p = worker.profile(agent_name)
  if not p or type(p.acp) ~= "table" or type(p.acp[1]) ~= "string" or p.acp[1] == "" then
    return nil
  end
  if p.bin then
    if not util.which(p.bin) then return nil end
  elseif not core.stat(p.acp[1]) and not util.which(p.acp[1]) then
    return nil
  end
  return p.acp
end

function M.acquire(agent_name, cwd)
  cwd = cwd or core.cwd()
  local key = agent_name .. "\0" .. cwd
  local existing = pool[key]
  if existing and not existing.dead and existing.initialized then
    existing.last_used = core.hrtime()
    schedule_evict(existing)
    return existing, nil
  end

  local pending_init = inflight[key]
  if pending_init then
    pending_init:wait_done()
    local res = pending_init.value
    if res then return res[1], res[2] end
  end

  local argv = M.supported(agent_name)
  if not argv then
    return nil, "ACP is not supported for agent: " .. tostring(agent_name)
  end

  local f = future.new()
  inflight[key] = f

  local client, err = M.connect(argv, { cwd = cwd })
  if not client then
    inflight[key] = nil
    f:resolve({ nil, err })
    return nil, err
  end

  local _, ierr = client:initialize()
  if ierr then
    client:close()
    inflight[key] = nil
    f:resolve({ nil, ierr })
    return nil, ierr
  end

  client.pool_key = key
  client.last_used = core.hrtime()
  pool[key] = client
  schedule_evict(client)
  inflight[key] = nil
  f:resolve({ client, nil })
  return client, nil
end

-- What a message to this agent can start with. Agents tell it only once a session is open.
function M.commands(agent_name, cwd)
  local client, err = M.acquire(agent_name, cwd)
  if not client then return nil, err end
  if not client.commands and not client.spare then
    local id, res = client:new_session(cwd)
    if not id then return nil, res end
    client.spare = { id = id, res = res, cwd = cwd }
  end
  local deadline = core.hrtime() + COMMANDS_WAIT * 1000
  while not client.commands and not client.dead and core.hrtime() < deadline do future.sleep(LEVELS_STEP) end
  return client.commands or {}
end

-- Closes every client, pooled or retired. Runtime shutdown does not need it (teia_stop signals the
-- children); it exists for the tests and for a caller that wants to end the ACP agents itself.
function M.close_all()
  local list = {}
  for _, c in pairs(pool) do list[#list + 1] = c end
  for c in pairs(retired) do list[#list + 1] = c end
  pool = {}
  for _, c in ipairs(list) do c:close() end
end

return M
