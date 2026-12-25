-- OpenCode: opencode run --format json
local core = require("teia.core")
local exec = require("teia.exec")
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

local function models(opts)
  local r = exec({ "opencode", "models" }, { timeout = 20, turn = opts and opts.turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if not r.ok then
    return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or ("exited with code " .. tostring(r.code)), 200)
  end
  return parse_models(r.stdout)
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

return {
  bin = "opencode",
  acp = { "opencode", "acp" },
  description = "OpenCode; good at implementation and general coding tasks",
  parse_models = parse_models,
  models = models,
  parse_usage = parse_usage,
  usage = usage,
  command = function(o)
    if o.max_cost_usd then error("opencode has no cost limit (max_cost_usd)", 0) end
    local argv = { "opencode", "run", "--format", "json" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    -- "plan" is opencode's read-only agent; --auto approves whatever is not denied.
    if o.mode == "read" then add("--agent", "plan") else add("--auto") end
    if o.model then add("--model", o.model) end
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
    elseif ev.type == "tool_use" and type(ev.part) == "table" then
      if emit then
        local tool = type(part.tool) == "string" and part.tool or "tool"
        local st = type(part.state) == "table" and part.state or {}
        local inp = type(st.input) == "table" and st.input or {}
        local low = tool:lower()
        local kind = (low == "edit" or low == "write" or low == "patch") and "edit"
          or (low == "bash" or low == "shell") and "cmd" or "read"
        local detail = inp.filePath or inp.path or inp.command or inp.pattern
        local status = st.status == "error" and "error" or st.status == "completed" and "done" or "running"
        local out = (st.output ~= nil and st.output ~= core.null) and st.output or st.error
        emit({ id = part.callID or part.id, kind = kind, title = tool, detail = detail, input = st.input, output = out, status = status })
      end
    elseif ev.type == "text" and type(part.text) == "string" then
      r.text = r.text and (r.text .. "\n" .. part.text) or part.text
      if emit and part.text ~= "" then
        emit({ kind = "text", title = "response", detail = part.text, input = part.text, status = "done" })
      end
    elseif ev.type == "step_finish" then
      r.cost_usd = (r.cost_usd or 0) + (tonumber(part.cost) or 0)
      local t = type(part.tokens) == "table" and part.tokens or {}
      local cache = type(t.cache) == "table" and t.cache or {}
      r.usage = r.usage or { input = 0, output = 0 }
      r.usage.input = r.usage.input + (t.input or 0) + (cache.read or 0) + (cache.write or 0)
      r.usage.output = r.usage.output + (t.output or 0) + (t.reasoning or 0)
    elseif ev.type == "error" then
      local e = type(ev.error) == "table" and ev.error or {}
      local data = type(e.data) == "table" and e.data or {}
      r.error = tostring(e.message or data.message or e.name or "opencode error")
    end
  end,
}
