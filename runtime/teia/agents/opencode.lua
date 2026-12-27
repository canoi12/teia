-- OpenCode: opencode run --format json
local core = require("teia.core")
local effort = require("teia.effort")
local exec = require("teia.exec")
local future = require("teia.future")
local util = require("teia.util")

local function parse_models(text)
  local clean = (text or ""):gsub("\27%[[%d;]*m", ""):gsub("\r", "")
  local seen, out = {}, {}
  for line in (clean .. "\n"):gmatch("([^\n]*)\n") do
    line = line:match("^%s*(.-)%s*$")
    if line:match("^[%w._-]+/[%S]+$") and not seen[line] then
      seen[line] = true
      out[#out + 1] = line
    end
  end
  if #out == 0 then return nil, "opencode listed no models" end
  return out
end

-- The levels are the variants of each model, which only the API of its server tells.
local function parse_efforts(text)
  local d = core.json_decode(text or "")
  local out = {}
  for _, m in ipairs(type(d) == "table" and type(d.data) == "table" and d.data or {}) do
    if type(m) == "table" and type(m.providerID) == "string" and type(m.id) == "string" then
      local levels = {}
      for _, v in ipairs(type(m.variants) == "table" and m.variants or {}) do levels[#levels + 1] = type(v) == "table" and v.id or v end
      out[m.providerID .. "/" .. m.id] = { levels = effort.levels(levels) }
    end
  end
  return next(out) and out or nil
end

local function learn_efforts(turn)
  for try = 1, 3 do
    local r = exec({ "opencode", "api", "get", "/api/model" }, { timeout = 10, turn = turn })
    if not r.ok then return end -- older versions have no such command
    local known = parse_efforts(r.stdout)
    if known then return effort.remember("opencode", known) end
    if try < 3 then future.sleep(0.5) end -- empty while the server is still opening the directory
  end
end

local function models(opts)
  local r = exec({ "opencode", "models" }, { timeout = 20, turn = opts and opts.turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if not r.ok then
    return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or ("exited with code " .. tostring(r.code)), 200)
  end
  local ids, err = parse_models(r.stdout)
  if ids then learn_efforts(opts and opts.turn) end
  return ids, err
end

local function parse_usage(text)
  local d = core.json_decode(text or "")
  if type(d) ~= "table" or (d.sessions == nil and d.prompts == nil and d.cost == nil and type(d.tokens) ~= "table") then
    return nil, "unrecognized opencode usage response"
  end
  local cost = tonumber(d.cost) or 0
  local sessions = tonumber(d.sessions) or 0
  local prompts = tonumber(d.prompts) or 0
  local metrics = {
    { label = "Today", value = ("$%.4f · %d sessions · %d prompts"):format(cost, sessions, prompts) },
  }
  if type(d.tokens) == "table" then
    local t = d.tokens
    local cache = type(t.cache) == "table" and t.cache or {}
    local parts = {
      util.fmt_tokens(t.input) .. " in",
      util.fmt_tokens(t.output) .. " out",
    }
    local cached = tonumber(cache.read)
    if cached and cached > 0 then
      parts[#parts + 1] = util.fmt_tokens(cached) .. " cached"
    end
    metrics[#metrics + 1] = { label = "Tokens", value = table.concat(parts, " · ") }
  end
  return { label = "OpenCode (24h)", metrics = metrics }
end

local function usage(opts)
  local r = exec({ "opencode", "stats", "--json", "--days", "1" }, { timeout = 15, turn = opts and opts.turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if not r.ok then
    return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or ("exited with code " .. tostring(r.code)), 200)
  end
  return parse_usage(r.stdout)
end

local function non_empty(v)
  return type(v) == "string" and v ~= "" and v or nil
end

local function extract_metadata_actions(meta)
  if type(meta) ~= "table" or type(meta.summary) ~= "table" then return nil end
  local actions = {}
  for _, s in ipairs(meta.summary) do
    if type(s) == "table" then
      local sname = non_empty(s.tool) or non_empty(s.name)
      if sname then
        local sst = type(s.state) == "table" and s.state or {}
        local sinp = type(sst.input) == "table" and sst.input or {}
        local sdetail = non_empty(sst.title) or non_empty(s.title)
          or non_empty(sinp.filePath) or non_empty(sinp.path)
          or non_empty(sinp.command) or non_empty(sinp.pattern) or ""
        actions[#actions + 1] = {
          name = util.utf8(util.oneline(sname, 60)),
          detail = util.utf8(util.oneline(sdetail, 120)),
          step = #actions + 1,
        }
      end
    end
  end
  if #actions == 0 then return nil end
  return actions
end

local function is_subagent_tool(name)
  if type(name) ~= "string" then return false end
  local low = name:lower()
  return low == "task" or low == "subagent"
end

local function parse_subagent_call(name, args_raw, result_raw, call_id, status)
  local args = util.decode_json_object(args_raw)
  local is_task = is_subagent_tool(name)
  local type_name = type(args) == "table" and (non_empty(args.subagent_type) or non_empty(args.agent)) or nil
  local has_subagent_args = type(args) == "table" and type_name ~= nil and non_empty(args.prompt) ~= nil
  if not is_task and not has_subagent_args then return nil end
  args = type(args) == "table" and args or {}
  local role = non_empty(args.description) or type_name or non_empty(name) or "task"
  local model = non_empty(args.model)
  local ses_id
  local res = util.decode_json_object(result_raw)
  if type(res) == "table" then
    local nested = type(res.metadata) == "table" and res.metadata or nil
    ses_id = non_empty(res.sessionId) or non_empty(res.sessionID) or non_empty(res.task_id)
      or (nested and (non_empty(nested.sessionId) or non_empty(nested.sessionID)))
  end
  if not ses_id and type(result_raw) == "string" then
    ses_id = result_raw:match("task_id:%s*(ses_[%w_-]+)")
      or result_raw:match("sessionID:%s*(ses_[%w_-]+)")
      or result_raw:match("sessionId:%s*(ses_[%w_-]+)")
      or result_raw:match('"sessionId"%s*:%s*"([^"]+)"')
      or result_raw:match('"sessionID"%s*:%s*"([^"]+)"')
      or result_raw:match('"task_id"%s*:%s*"([^"]+)"')
  end
  local cid = non_empty(call_id)
  local id = ses_id or cid
  if not id then return nil end
  local is_bg_launch = type(result_raw) == "string"
    and result_raw:match("^The subagent is working in the background") ~= nil
  local res_status
  if status == "running" or result_raw == nil then
    res_status = "running"
  elseif status == "error" or status == "failed" or (type(result_raw) == "string" and result_raw:match("^error:") ~= nil) then
    res_status = "error"
  else
    res_status = "done"
  end
  local summary
  if (res_status == "done" or res_status == "error") and not is_bg_launch and type(result_raw) == "string" and result_raw ~= "" then
    local inner = result_raw:match("<task_result>(.-)</task_result>")
    if not inner then
      inner = result_raw:gsub("</?task_result>", "")
      inner = inner:gsub("task_id:%s*ses_[%w_-]+[^\r\n]*", "")
    end
    summary = util.truncate_summary(inner)
  end
  return {
    id = id,
    call_id = cid,
    role = role,
    model = model,
    type_name = type_name,
    status = res_status,
    summary = summary,
  }
end

local function read_subagent(entry)
  if type(entry) ~= "table" then return nil end
  return {
    id = entry.id,
    call_id = entry.call_id,
    role = entry.role,
    model = entry.model,
    status = entry.status or "done",
    steps = entry.steps or 0,
    tokens_in = 0,
    tokens_out = 0,
    last_action = entry.last_action,
    actions = core.json_array(entry.actions or {}),
    summary = entry.summary,
  }
end

return {
  bin = "opencode",
  images_in_commands = false, -- its ACP leaves them out without a word (1.19.6)
  acp = { "opencode", "acp" },
  modes = { read = "plan", ask = "plan", edits = "build", commands = "build", full = "build" }, -- its own ACP mode ids
  description = "OpenCode; good at implementation and general coding tasks",
  parse_models = parse_models,
  models = models,
  parse_efforts = parse_efforts,
  efforts = function()
    local out = { ["*"] = { levels = core.json_array() } }
    for model, e in pairs(effort.remembered("opencode")) do out[model] = e end
    return out
  end,
  effort_in_model = function(model) return model:match("#(.*)$") end, -- "provider/model#high"
  parse_usage = parse_usage,
  usage = usage,
  parse_subagent_call = parse_subagent_call,
  read_subagent = read_subagent,
  command = function(o)
    if o.max_cost_usd then error("opencode has no cost limit (max_cost_usd)", 0) end
    local argv = { "opencode", "run", "--format", "json" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    -- "plan" is opencode's read-only agent; --auto approves whatever is not denied.
    if o.mode == "read" then add("--agent", "plan") else add("--auto") end
    if o.effort and not effort.valid(o.effort) then error("invalid effort", 0) end
    if o.model then add("--model", o.effort and not o.model:find("#", 1, true) and o.model .. "#" .. o.effort or o.model) end
    if o.session then add("--session", o.session) end
    add("--", o.prompt)
    return { argv = argv }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if type(ev.sessionID) == "string" then r.session_id = ev.sessionID end
    local part = type(ev.part) == "table" and ev.part or {}
    local model = (type(ev.model) == "string" and ev.model ~= "" and ev.model)
      or (type(part.model) == "string" and part.model ~= "" and part.model)
      or nil
    if not model and type(part.modelID) == "string" and part.modelID ~= "" then
      local pid = type(part.providerID) == "string" and part.providerID ~= "" and part.providerID or nil
      model = (pid and part.modelID:sub(1, #pid + 1) ~= pid .. "/") and (pid .. "/" .. part.modelID) or part.modelID
    end
    if model then r.model = model end
    if ev.type == "step_start" then
      r.text = nil -- only the last step's text is the final answer
      if r._waiting_bg and #r._waiting_bg > 0 then
        if emit then
          for _, jid in ipairs(r._waiting_bg) do
            local cid = (r._bg_subagents and r._bg_subagents[jid]) or jid
            emit({ id = cid, subagent_update = true, subagent_id = jid, status = "done" })
          end
        end
        r._waiting_bg = nil
      end
    elseif ev.type == "background_wait" then
      if type(ev.jobs) == "table" then
        r._waiting_bg = r._waiting_bg or {}
        for _, job in ipairs(ev.jobs) do
          if type(job) == "table" and (job.kind == nil or job.kind == "subagent") then
            local jid = non_empty(job.id)
            if jid then r._waiting_bg[#r._waiting_bg + 1] = jid end
          end
        end
      end
    elseif ev.type == "tool_use" and type(ev.part) == "table" then
      if emit then
        local tool = type(part.tool) == "string" and part.tool or "tool"
        local st = type(part.state) == "table" and part.state or {}
        local inp = type(st.input) == "table" and st.input or {}
        local low = tool:lower()
        local is_sub = (low == "task" or low == "subagent")
        local kind = (low == "edit" or low == "write" or low == "patch") and "edit"
          or (low == "bash" or low == "shell") and "cmd"
          or is_sub and "subagent" or "read"
        local detail = inp.filePath or inp.path or inp.command or inp.pattern
          or (is_sub and (non_empty(inp.description) or non_empty(inp.subagent_type) or non_empty(inp.agent))) or nil
        local out = (st.output ~= nil and st.output ~= core.null) and st.output or st.error
        local meta = type(st.metadata) == "table" and st.metadata or nil
        local nested_meta = meta and type(meta.metadata) == "table" and meta.metadata or nil
        local is_bg = is_sub and ((type(out) == "string" and out:match("^The subagent is working in the background") ~= nil)
          or (nested_meta ~= nil and nested_meta.status == "running"))
        local status = st.status == "error" and "error"
          or (is_bg and "running")
          or (st.status == "completed" and "done")
          or "running"
        local call_id = part.callID or part.id
        local ev_out = {
          id = call_id,
          kind = kind,
          title = tool,
          detail = detail,
          input = st.input,
          output = out,
          status = status,
        }
        if is_sub then
          ev_out.role = non_empty(inp.description) or non_empty(inp.subagent_type) or non_empty(inp.agent) or tool
          ev_out.model = non_empty(inp.model)
          if is_bg then ev_out.subagent_async = true end
          local sub_id = (meta and (non_empty(meta.sessionId) or non_empty(meta.sessionID)))
            or (nested_meta and (non_empty(nested_meta.sessionId) or non_empty(nested_meta.sessionID)))
          if not sub_id and type(out) == "string" then
            sub_id = out:match("sessionID:%s*(ses_[%w_-]+)")
              or out:match("sessionId:%s*(ses_[%w_-]+)")
              or out:match("task_id:%s*(ses_[%w_-]+)")
          end
          ev_out.subagent_id = sub_id
          ev_out.actions = (meta and extract_metadata_actions(meta)) or (nested_meta and extract_metadata_actions(nested_meta)) or nil
          if is_bg and call_id then
            r._bg_subagents = r._bg_subagents or {}
            if sub_id then r._bg_subagents[sub_id] = call_id end
          end
        end
        emit(ev_out)
      end
    elseif ev.type == "text" and type(part.text) == "string" then
      r.text = r.text and (r.text .. "\n" .. part.text) or part.text
      if emit and part.text ~= "" then
        emit({ kind = "text", title = "response", detail = part.text, input = part.text, status = "done" })
      end
    elseif ev.type == "step_finish" then
      r.requests = (r.requests or 0) + 1 -- a step is one call to the model
      if tonumber(part.cost) then r.cost_usd = (r.cost_usd or 0) + tonumber(part.cost) end
      local t = type(part.tokens) == "table" and part.tokens or {}
      local cache = type(t.cache) == "table" and t.cache or {}
      local input, output = (t.input or 0) + (cache.read or 0) + (cache.write or 0), (t.output or 0) + (t.reasoning or 0)
      r.usage = r.usage or { input = 0, output = 0, cache_hit = 0 }
      r.usage.input, r.usage.output = r.usage.input + input, r.usage.output + output
      r.usage.cache_hit = r.usage.cache_hit + (cache.read or 0)
      if input > 0 then r.context = { input = input, output = output, cache_hit = cache.read } end
    elseif ev.type == "error" then
      local e = type(ev.error) == "table" and ev.error or {}
      local data = type(e.data) == "table" and e.data or {}
      r.error = tostring(e.message or data.message or e.name or "opencode error")
    end
  end,
}
