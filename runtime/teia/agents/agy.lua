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

local SUBAGENT_MAX_BYTES = 2 * 1024 * 1024
local SUBAGENT_MAX_ACTIONS = 40
local ACTION_DETAIL_KEYS = { "toolSummary", "Path", "CommandLine", "Recipient", "TargetFile", "Query", "Pattern",
  "path", "command", "query", "pattern" }

local function decode_json_object(raw)
  if type(raw) == "table" then return raw end
  if type(raw) ~= "string" or raw == "" then return nil end
  local direct = core.json_decode(raw)
  if type(direct) == "table" then return direct end
  local pos = 1
  while true do
    local s = raw:find("{", pos, true)
    if not s then break end
    local e = #raw
    while e > s do
      local close = raw:sub(1, e):find("}[^}]*$")
      if not close or close < s then break end
      local ok, decoded = pcall(core.json_decode, raw:sub(s, close))
      if ok and type(decoded) == "table" then return decoded end
      e = close - 1
    end
    pos = s + 1
  end
  return nil
end

local function uri_to_path(uri)
  if type(uri) ~= "string" or uri == "" then return nil end
  local path = uri:match("^file://localhost(/.*)$") or uri:match("^file://(/.*)$")
  if not path then return nil end
  if util.is_windows and path:match("^/[A-Za-z]:/") then path = path:sub(2) end
  path = path:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  if path:find("\0", 1, true) then return nil end
  return path
end

local function non_empty(v)
  return type(v) == "string" and v ~= "" and v or nil
end

local function is_invoke_subagent(name)
  if type(name) ~= "string" then return false end
  local lname = name:lower()
  return lname == "invoke_subagent"
    or lname:find("invoke_subagent", 1, true) ~= nil
    or lname:find("invoke subagent", 1, true) ~= nil
end

local function unquote_arg(v)
  if type(v) == "string" then
    if v:sub(1, 1) == '"' and v:sub(-1) == '"' then
      local ok, decoded = pcall(core.json_decode, v)
      if ok and type(decoded) == "string" then return decoded end
      return v:sub(2, -2)
    end
    return v
  elseif type(v) == "number" or type(v) == "boolean" then
    return tostring(v)
  end
  return nil
end

local function parse_subagent_call(name, args_raw, result_raw)
  if not is_invoke_subagent(name) then return nil end
  local res = decode_json_object(result_raw)
  if type(res) ~= "table" then return nil end
  local id = non_empty(res.conversationId)
  local log_uri = non_empty(res.logAbsoluteUri)
  if not id or not log_uri then return nil end
  local log_path = uri_to_path(log_uri)
  if not log_path then return nil end
  local args = decode_json_object(args_raw) or {}
  return {
    id = id,
    role = non_empty(unquote_arg(args.Role)),
    model = non_empty(unquote_arg(args.Model)),
    type_name = non_empty(unquote_arg(args.TypeName)),
    log_path = log_path,
  }
end

local function format_action_detail(args)
  if type(args) ~= "table" then return "", false end
  for _, k in ipairs(ACTION_DETAIL_KEYS) do
    local val = unquote_arg(args[k])
    if val and val ~= "" then
      return util.oneline(val, 120), k == "toolSummary"
    end
  end
  return "", false
end

local function parse_subagent_transcript(text, meta)
  local model = meta and meta.model or nil
  local started_at, updated_at
  local steps, parsed_lines = 0, 0
  local tokens_in, tokens_out = 0, 0
  local actions = {}
  local summary, last_step
  for raw in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    if line ~= "" then
      local ok, ev = pcall(core.json_decode, line)
      if ok and type(ev) == "table" then
        parsed_lines = parsed_lines + 1
        last_step = ev
        local step_idx = tonumber(ev.step_index)
        if step_idx then
          if step_idx + 1 > steps then steps = step_idx + 1 end
        elseif parsed_lines > steps then
          steps = parsed_lines
        end
        if type(ev.created_at) == "string" and ev.created_at ~= "" then
          if not started_at then started_at = ev.created_at end
          updated_at = ev.created_at
        end
        if type(ev.model) == "string" and ev.model ~= "" then
          model = ev.model
        end
        if ev.output_tokens ~= nil then
          tokens_out = tokens_out + (tonumber(ev.output_tokens) or 0)
        end
        if ev.type == "PLANNER_RESPONSE" then
          if ev.input_tokens ~= nil or ev.cache_read_tokens ~= nil then
            tokens_in = (tonumber(ev.input_tokens) or 0) + (tonumber(ev.cache_read_tokens) or 0)
          end
          if type(ev.content) == "string" then
            local trimmed = ev.content:match("^%s*(.-)%s*$")
            if trimmed and trimmed ~= "" then
              local cut_s, was_cut = util.cut(util.utf8(trimmed), 500)
              summary = was_cut and (cut_s .. "...") or cut_s
            end
          end
          if type(ev.tool_calls) == "table" then
            local step_num = step_idx or (parsed_lines - 1)
            for _, tc in ipairs(ev.tool_calls) do
              if type(tc) == "table" and type(tc.name) == "string" and tc.name ~= "" then
                local detail, is_summary = format_action_detail(tc.args)
                actions[#actions + 1] = {
                  name = util.utf8(util.oneline(tc.name, 60)),
                  detail = util.utf8(detail),
                  step = step_num,
                  _summary = is_summary,
                }
              end
            end
          end
        end
      end
    end
  end
  local last_action
  if #actions > 0 then
    local la = actions[#actions]
    if la.detail ~= "" then
      local sep = (la._summary or la.detail:find("%s")) and ": " or " "
      last_action = la.name .. sep .. la.detail
    else
      last_action = la.name
    end
  end
  local recent_actions = {}
  local first_idx = math.max(1, #actions - SUBAGENT_MAX_ACTIONS + 1)
  for i = first_idx, #actions do
    local a = actions[i]
    recent_actions[#recent_actions + 1] = { name = a.name, detail = a.detail, step = a.step }
  end
  local status = "running"
  if last_step then
    if last_step.status == "ERROR" or last_step.status == "FAILED" then
      status = "error"
    elseif last_step.type == "PLANNER_RESPONSE" and last_step.status == "DONE"
      and (type(last_step.tool_calls) ~= "table" or #last_step.tool_calls == 0) then
      status = "done"
    end
  end
  return {
    id = meta and meta.id or nil,
    role = meta and meta.role or nil,
    model = model,
    status = status,
    started_at = started_at,
    updated_at = updated_at,
    steps = steps,
    tokens_in = tokens_in,
    tokens_out = tokens_out,
    last_action = last_action,
    actions = core.json_array(recent_actions),
    summary = summary,
  }
end

local function split_parent_base(path)
  local dir, base = path:match("^(.*)[/\\]([^/\\]+)$")
  if not dir then return nil, path end
  if dir == "" then dir = "/" end
  return dir, base
end

local function has_link_under(path, root_real)
  local cur = path
  while cur do
    local cur_real = core.realpath(cur)
    if cur_real and util.same_path(cur_real, root_real) then return false end
    local dir, base = split_parent_base(cur)
    if not dir or dir == cur then break end
    if util.is_link(dir, base) then return true end
    cur = dir
  end
  return false
end

local function safe_subagent_path(log_path, allowed_root)
  if type(log_path) ~= "string" or log_path == "" or type(allowed_root) ~= "string" or allowed_root == "" then
    return nil, false
  end
  if log_path:find("\0", 1, true) then return nil, false end
  if not log_path:match("[/\\]transcript%.jsonl$") then return nil, false end
  if ("/" .. log_path .. "/"):find("[/\\]%.%.[/\\]") then return nil, false end
  local root_real = core.realpath(allowed_root)
  if not root_real then return nil, false end
  local st = core.stat(log_path)
  if st then
    if st.type ~= "file" then return nil, false end
    local dir, base = split_parent_base(log_path)
    if not dir or util.is_link(dir, base) then return nil, false end
    local real_path = core.realpath(log_path)
    if not real_path or not util.inside(real_path, root_real) then return nil, false end
    if has_link_under(dir, root_real) then return nil, false end
    return real_path, true, st.size
  end
  -- File does not exist yet: verify the deepest existing ancestor is inside allowed_root and unlinked.
  local anc = split_parent_base(log_path)
  while anc do
    local ast = core.stat(anc)
    if ast then
      if ast.type ~= "dir" then return nil, false end
      local real_anc = core.realpath(anc)
      if not real_anc or not util.inside(real_anc, root_real) then return nil, false end
      if has_link_under(anc, root_real) then return nil, false end
      return nil, true
    end
    local parent = split_parent_base(anc)
    if not parent or parent == anc then break end
    anc = parent
  end
  return nil, false
end

local function read_transcript_tail(path, size)
  if size <= SUBAGENT_MAX_BYTES then
    return util.read_file(path, SUBAGENT_MAX_BYTES)
  end
  local f = io.open(path, "rb")
  if not f then return nil end
  f:seek("set", size - SUBAGENT_MAX_BYTES)
  local s = f:read("*a")
  f:close()
  if not s then return nil end
  local nl = s:find("\n", 1, true)
  return nl and s:sub(nl + 1) or s
end

local function read_subagent(entry, opts)
  if type(entry) ~= "table" or type(entry.log_path) ~= "string" then return nil end
  local home = util.home()
  local allowed_root = (opts and opts.allowed_root) or (home and (home .. "/.gemini/antigravity-cli/brain"))
  if not allowed_root then return nil end
  local real_path, allowed, size = safe_subagent_path(entry.log_path, allowed_root)
  if not allowed then return nil end
  if not real_path then
    return {
      id = entry.id,
      role = entry.role,
      model = entry.model,
      status = "running",
      steps = 0,
      actions = core.json_array(),
    }
  end
  local content = read_transcript_tail(real_path, size)
  if not content then return nil end
  return parse_subagent_transcript(content, entry)
end

local function discover_subagents(session_id, opts)
  if type(session_id) ~= "string" or session_id == "" or not session_id:match("^[%w_-]+$") then
    return nil
  end
  local home = util.home()
  local allowed_root = (opts and opts.allowed_root) or (home and (home .. "/.gemini/antigravity-cli/brain"))
  if not allowed_root or allowed_root == "" then return nil end
  local parent_log = allowed_root .. "/" .. session_id .. "/.system_generated/logs/transcript.jsonl"
  local real_path, allowed, size = safe_subagent_path(parent_log, allowed_root)
  if not allowed then return nil end
  if not real_path then return {} end
  local content = read_transcript_tail(real_path, size)
  if not content then return nil end
  local pending, entries, seen = {}, {}, {}
  for raw in (content .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    if line ~= "" then
      local ok, ev = pcall(core.json_decode, line)
      if ok and type(ev) == "table" then
        if ev.type == "PLANNER_RESPONSE" and type(ev.tool_calls) == "table" then
          for _, tc in ipairs(ev.tool_calls) do
            if type(tc) == "table" and is_invoke_subagent(tc.name) then
              local args = decode_json_object(tc.args) or {}
              pending[#pending + 1] = {
                role = non_empty(unquote_arg(args.Role)),
                model = non_empty(unquote_arg(args.Model)),
                type_name = non_empty(unquote_arg(args.TypeName)),
              }
            end
          end
        elseif ev.type == "GENERIC" and type(ev.content) == "string"
          and ev.content:find("conversationId", 1, true)
          and ev.content:find("logAbsoluteUri", 1, true) then
          local res = decode_json_object(ev.content)
          if type(res) == "table" then
            local id = non_empty(res.conversationId)
            local log_path = uri_to_path(res.logAbsoluteUri)
            if id and log_path then
              local meta = #pending > 0 and table.remove(pending, 1) or nil
              if not seen[id] then
                seen[id] = true
                entries[#entries + 1] = {
                  id = id,
                  role = meta and meta.role or nil,
                  model = meta and meta.model or nil,
                  type_name = meta and meta.type_name or nil,
                  log_path = log_path,
                }
              end
            end
          end
        end
      end
    end
  end
  return entries
end

return {
  bin = "agy",
  acp = { "agy", "acp" },
  description = "Antigravity; good at complex coding, planning, review and research",
  parse_models = parse_models,
  models = models,
  parse_usage = parse_usage,
  usage = usage,
  parse_subagent_call = parse_subagent_call,
  parse_subagent_transcript = parse_subagent_transcript,
  read_subagent = read_subagent,
  discover_subagents = discover_subagents,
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
