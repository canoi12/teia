-- Antigravity: agy --output-format stream-json
local core = require("teia.core")
local exec = require("teia.exec")
local util = require("teia.util")

local EDIT_TOOLS = {
  write_file = true,
  write_to_file = true,
  replace_file_content = true,
  multi_replace_file_content = true,
  sed_file = true,
  notebook_edit = true,
}

local CMD_TOOLS = {
  run_command = true,
  send_command_input = true,
}

local GROUP_PREFIX = {
  ["Gemini Models"] = "Gemini",
  ["Claude and GPT models"] = "Claude/GPT",
}

local function parse_models(text)
  local clean = (text or ""):gsub("\27%[[%d;]*m", ""):gsub("\r", "")
  local seen, out = {}, {}
  for line in (clean .. "\n"):gmatch("([^\n]*)\n") do
    local id = line:match("^([%w._:-]+)\t")
    if id and not seen[id] then
      seen[id] = true
      out[#out + 1] = id
    end
  end
  if #out == 0 then return nil, "agy listed no models" end
  return out
end

local function models(opts)
  local r = exec({ "agy", "models" }, { timeout = 20, turn = opts and opts.turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if not r.ok then
    return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or ("exited with code " .. tostring(r.code)), 200)
  end
  return parse_models(r.stdout)
end

local function parse_usage(body)
  local d = core.json_decode(body or "")
  local groups = type(d) == "table" and type(d.command) == "table"
    and type(d.command.data) == "table" and d.command.data.groups
  if type(groups) ~= "table" then return nil, "unrecognized agy usage response" end
  local windows = {}
  for _, g in ipairs(groups) do
    if type(g) == "table" and type(g.buckets) == "table" then
      local name = type(g.name) == "string" and g.name or ""
      local prefix = GROUP_PREFIX[name] or name
      for _, b in ipairs(g.buckets) do
        local rem = type(b) == "table" and tonumber(b.remaining_fraction)
        if rem then
          local win = b.window == "weekly" and "7d"
            or (type(b.window) == "string" and b.window ~= "" and b.window)
            or (type(b.name) == "string" and b.name ~= "" and b.name)
            or "Limit"
          local label = prefix ~= "" and (prefix .. " " .. win) or win
          windows[#windows + 1] = {
            label = label,
            used_pct = math.max(0, math.min(100, (1 - rem) * 100)),
            resets_at = type(b.reset_time) == "string" and b.reset_time ~= "" and b.reset_time or nil,
          }
        end
      end
    end
  end
  if #windows == 0 then return nil, "unrecognized agy usage response" end
  return { label = "Antigravity", windows = windows }
end

local function usage(opts)
  local r = exec({ "agy", "usage", "--json" }, { timeout = 15, turn = opts and opts.turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if not r.ok then
    return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or ("exited with code " .. tostring(r.code)), 200)
  end
  return parse_usage(r.stdout)
end

return {
  bin = "agy",
  acp = { "agy", "acp" },
  description = "Antigravity; good at complex coding, planning, review and research",
  parse_models = parse_models,
  models = models,
  parse_usage = parse_usage,
  usage = usage,
  command = function(o)
    if o.max_cost_usd then error("agy has no cost limit (max_cost_usd)", 0) end
    local argv = {
      "agy", "--output-format", "stream-json", "--disable-slash-commands",
      "--mode", o.mode == "read" and "plan" or "accept-edits",
    }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    if o.model then add("--model", o.model) end
    if o.session then add("--resume", o.session) end
    -- Attach prompt to -p= because agy's -p consumes the next flag if separated.
    add("-p=" .. o.prompt)
    return { argv = argv }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if type(ev.conversation_id) == "string" and ev.conversation_id ~= "" then
      r.session_id = ev.conversation_id
    end
    if ev.event == "init" and type(ev.init) == "table" and type(ev.init.model) == "string" and ev.init.model ~= "" then
      r.model = ev.init.model
    elseif ev.event == "step_update" and type(ev.step_update) == "table" then
      local s = ev.step_update
      if type(s.conversation_id) == "string" and s.conversation_id ~= "" then
        r.session_id = s.conversation_id
      end
      if emit then
        local id = s.step_index ~= nil and tostring(s.step_index) or nil
        if s.step_type == "tool" then
          local info = type(s.tool_info) == "table" and s.tool_info or nil
          local name = (type(s.tool_name) == "string" and s.tool_name ~= "" and s.tool_name)
            or (info and type(info.name) == "string" and info.name ~= "" and info.name)
            or "tool"
          local params = info and type(info.parameters) == "table" and info.parameters or {}
          local kind = EDIT_TOOLS[name] and "edit" or CMD_TOOLS[name] and "cmd" or "read"
          local detail = params.Path or params.TargetFile or params.AbsolutePath
            or params.CommandLine or params.Query or params.Pattern or ""
          if type(detail) ~= "string" then detail = "" end
          local status = s.state == "ACTIVE" and "running"
            or (s.state == "ERROR" or s.state == "FAILED") and "error"
            or "done"
          local out = (s.tool_result ~= nil and s.tool_result ~= core.null and s.tool_result)
            or (info and info.output ~= nil and info.output ~= core.null and info.output)
            or s.error
          emit({ id = id, kind = kind, title = name, detail = detail, input = params, output = out, status = status })
        elseif s.step_type == "agent_response" and type(s.text_delta) == "string" and s.text_delta ~= "" then
          emit({ id = id, kind = "text", title = "response", detail = s.text_delta, input = s.text_delta, append = true, status = "done" })
        end
      end
    elseif ev.event == "result" and type(ev.result) == "table" then
      local res = ev.result
      if type(res.conversation_id) == "string" and res.conversation_id ~= "" then
        r.session_id = res.conversation_id
      end
      if type(res.response) == "string" then r.text = res.response end
      if type(res.usage) == "table" then
        local u = res.usage
        r.usage = {
          input = (tonumber(u.input_tokens) or 0) + (tonumber(u.cache_read_tokens) or 0),
          output = tonumber(u.output_tokens) or 0,
        }
      end
      if res.status ~= "SUCCESS" then
        r.error = (type(res.error) == "string" and res.error ~= "" and res.error)
          or (type(res.response) == "string" and res.response ~= "" and res.response)
          or tostring(res.status or "agy error")
      end
    end
  end,
}
