-- Claude Code: claude -p --output-format stream-json
local core = require("teia.core")
local exec = require("teia.exec")
local util = require("teia.util")

local function parse_models(text)
  local d = core.json_decode(text or "")
  if type(d) ~= "table" or type(d.catalog) ~= "table" or type(d.catalog.config) ~= "table"
    or type(d.catalog.config.models) ~= "table" then
    return nil
  end
  local seen, out = {}, {}
  for _, m in ipairs(d.catalog.config.models) do
    if type(m) == "table" and m.section == "main" and type(m.short_name) == "string" and m.short_name ~= "" then
      local alias = m.short_name:lower()
      if not seen[alias] then
        seen[alias] = true
        out[#out + 1] = alias
      end
    end
  end
  for _, m in ipairs(d.catalog.config.models) do
    if type(m) == "table" and type(m.id) == "string" and m.id ~= "" and m.section ~= "deprecated" then
      if not seen[m.id] then
        seen[m.id] = true
        out[#out + 1] = m.id
      end
    end
  end
  return #out > 0 and out or nil
end

local function claude_dir()
  local cfg_dir = os.getenv("CLAUDE_CONFIG_DIR")
  if not cfg_dir or cfg_dir == "" then cfg_dir = (util.home() or "") .. "/.claude" end
  return cfg_dir
end

-- The OAuth token of the subscription login, from the file usage() also reads. macOS keeps the login in
-- the keychain instead, where this does not see it: a Mac without CLAUDE_CODE_OAUTH_TOKEN looks like no login.
local function oauth_token()
  local raw = util.read_file(claude_dir() .. "/.credentials.json", 128 * 1024)
  local d = raw and core.json_decode(raw)
  local oauth = type(d) == "table" and type(d.claudeAiOauth) == "table" and d.claudeAiOauth
  return oauth and type(oauth.accessToken) == "string" and oauth.accessToken ~= "" and oauth.accessToken or nil
end

-- The catalog of models that the CLI keeps, the newest one. nil before its first use.
local function catalog()
  local dir = claude_dir() .. "/cache/model-catalog"
  local best_ts, best = -1, nil
  for _, e in ipairs(core.scandir(dir) or {}) do
    if e.type == "file" and e.name:match("%-cc%.json$")
      and not e.name:match("%.badges%.json$") and not e.name:match("%-ccd%.json$")
      and not e.name:match("^published%-") then
      local raw = util.read_file(dir .. "/" .. e.name, 2 * 1024 * 1024)
      if raw then
        local d = core.json_decode(raw)
        local ts = type(d) == "table" and tonumber(d.fetchedAt) or 0
        if ts > best_ts and parse_models(raw) then best_ts, best = ts, raw end
      end
    end
  end
  return best
end

local function models() return parse_models(catalog()) or { "opus", "sonnet", "haiku" } end

local EFFORT_LEVELS = { "low", "medium", "high", "xhigh", "max" }
local EFFORTS = {}
for _, level in ipairs(EFFORT_LEVELS) do EFFORTS[level] = true end

local function parse_efforts(text)
  local out = { ["*"] = { levels = EFFORT_LEVELS } }
  if not parse_models(text) then return out end
  for _, m in ipairs(core.json_decode(text).catalog.config.models) do
    local rt = type(m) == "table" and type(m.id) == "string" and type(m.runtime) == "table" and m.runtime
    if rt then
      local e = { levels = core.json_array() }
      for _, level in ipairs(type(rt.effort_levels) == "table" and rt.effort_levels or {}) do
        if EFFORTS[level] then e.levels[#e.levels + 1] = level end
      end
      if EFFORTS[rt.default_effort] then e.default = rt.default_effort end
      out[m.id] = e
      local alias = m.section == "main" and type(m.short_name) == "string" and m.short_name:lower() or ""
      if alias ~= "" and not out[alias] then out[alias] = { levels = e.levels, default = e.default, id = m.id } end
    end
  end
  return out
end

local function add_window(windows, label, t)
  if type(t) ~= "table" then return end
  local pct = tonumber(t.utilization)
  if not pct then return end
  local win = { label = label, used_pct = pct }
  if type(t.resets_at) == "string" or type(t.resets_at) == "number" then win.resets_at = t.resets_at end
  windows[#windows + 1] = win
end

local function parse_usage(body)
  local d = core.json_decode(body or "")
  if type(d) ~= "table" then return nil, "unrecognized claude usage response" end
  local windows, metrics = {}, {}
  add_window(windows, "5h", d.five_hour)
  add_window(windows, "7d", d.seven_day)
  add_window(windows, "7d Opus", d.seven_day_opus)
  add_window(windows, "7d Sonnet", d.seven_day_sonnet)
  if type(d.extra_usage) == "table" and d.extra_usage.is_enabled == true then
    local ex = d.extra_usage
    if tonumber(ex.utilization) then add_window(windows, "Extra", ex) end
    local used, limit = tonumber(ex.used_credits), tonumber(ex.monthly_limit)
    if used and limit then
      metrics[#metrics + 1] = { label = "Extra credits", value = ("%g / %g"):format(used, limit) }
    elseif used then
      metrics[#metrics + 1] = { label = "Extra credits", value = ("%g"):format(used) }
    end
  end
  if #windows == 0 and #metrics == 0 then return nil, "unrecognized claude usage response" end
  return { label = "Claude", windows = windows, metrics = metrics }
end

local function usage(opts)
  local token = oauth_token()
  if not token then return nil, "no Claude OAuth credentials" end
  local status, body, err = util.http_get("https://api.anthropic.com/api/oauth/usage", {
    "Authorization: Bearer " .. token,
    "anthropic-beta: oauth-2025-04-20",
    "Accept: application/json",
  }, { idle_s = 10, turn = opts and opts.turn })
  if not status then return nil, err end
  if status ~= 200 then return nil, ("HTTP %d"):format(status) end
  return parse_usage(body)
end

local SUBAGENT_MAX_BYTES = 2 * 1024 * 1024
local SUBAGENT_MAX_ACTIONS = 40
local EDIT_TOOLS = { Edit = true, Write = true, MultiEdit = true, NotebookEdit = true }
local SUBAGENT_TOOLS = { Agent = true, Task = true }

local function non_empty(v)
  return type(v) == "string" and v ~= "" and v or nil
end

-- Whether a login of the subscription is here, without starting a process: command() is also called
-- synchronously, outside a coroutine, where waiting would block.
local function subscription_login()
  return non_empty(os.getenv("CLAUDE_CODE_OAUTH_TOKEN")) ~= nil or oauth_token() ~= nil
end

-- The environment of the child process. Claude Code uses any ANTHROPIC_API_KEY it finds instead of the
-- subscription login, and ANTHROPIC_AUTH_TOKEN over that key: false removes a variable it would inherit
-- (src/process.c), so the choice holds. A variable in the `env` block of ~/.claude/settings.json is out
-- of reach here. nil leaves the environment as it is.
local function auth_env(auth)
  auth = auth or "auto"
  if auth ~= "subscription" and auth ~= "api" and auth ~= "auto" then
    error("claude auth must be subscription, api or auto", 0)
  end
  local key
  if auth ~= "subscription" then key = require("teia.config").secret("ANTHROPIC_API_KEY") end
  if auth == "subscription" or (auth == "auto" and subscription_login()) then
    return { ANTHROPIC_API_KEY = false, ANTHROPIC_AUTH_TOKEN = false }
  end
  if auth == "api" and not key then error("claude auth api needs ANTHROPIC_API_KEY (environment or secrets.env)", 0) end
  if key then return { ANTHROPIC_API_KEY = key, ANTHROPIC_AUTH_TOKEN = false } end
  return nil
end

local function extract_content(c)
  if type(c) == "string" then return c end
  if type(c) ~= "table" then return nil end
  local parts = {}
  for _, blk in ipairs(c) do
    if type(blk) == "table" and blk.type == "text" and type(blk.text) == "string" then
      parts[#parts + 1] = blk.text
    end
  end
  if #parts > 0 then return table.concat(parts, "\n") end
  return c
end

local function tool_kind(name)
  if SUBAGENT_TOOLS[name] then return "subagent" end
  if EDIT_TOOLS[name] then return "edit" end
  if name == "Bash" then return "cmd" end
  return "read"
end

local function tool_detail(inp)
  if type(inp) ~= "table" then return nil end
  return non_empty(inp.file_path) or non_empty(inp.path) or non_empty(inp.command)
    or non_empty(inp.pattern) or non_empty(inp.query) or non_empty(inp.description)
    or non_empty(inp.subagent_type) or non_empty(inp.url)
end

-- The last call: what it read, cached or not. The count of what it wrote comes later (stream_event);
-- the one in the message is a placeholder.
local function set_context(r, message)
  local u = message.usage
  if type(u) ~= "table" then return end
  local cached = tonumber(u.cache_read_input_tokens) or 0
  local input = (tonumber(u.input_tokens) or 0) + (tonumber(u.cache_creation_input_tokens) or 0) + cached
  if input == 0 then return end -- a message Claude Code made up, such as an API error
  local old = r.context
  local same = old and old.id ~= nil and old.id == message.id -- one answer comes in several messages
  if message.id ~= nil and not same then -- those of its subagents do not come here
    r.requests = (r.requests or 0) + 1
    -- What it wrote only comes with the result.
    r.usage = { input = (r.usage and r.usage.input or 0) + input, cache_hit = (r.usage and r.usage.cache_hit or 0) + cached }
  end
  r.context = { id = message.id, input = input, output = same and old.output or nil, cache_hit = cached > 0 and cached or nil }
end

-- modelUsage also has the models of the subagents.
local function context_size(usage, model)
  if type(usage) ~= "table" or not model then return end
  local function bare(name) return (tostring(name):gsub("%[1m%]$", "")) end
  local function size(u) return type(u) == "table" and tonumber(u.contextWindow) or nil end
  if size(usage[model]) then return size(usage[model]) end
  for name, u in pairs(usage) do
    if bare(name) == bare(model) then return size(u) end
  end
end


-- Permission questions over stdin and stdout, the protocol of the Claude Agent SDK
-- (--permission-prompt-tool stdio). Only a chat of `teia ui` uses it: see command().
local MAX_QUESTION = 8000
local approvals = {}

-- Everything the user is about to allow: fields without a place of their own go as JSON.
local function question_text(inp)
  local rest, out = {}, {}
  for k, v in pairs(inp) do rest[k] = v end
  local function take(k, before)
    local v = non_empty(inp[k])
    if not v then return end
    rest[k] = nil
    out[#out + 1] = (before or "") .. v
  end
  take("command"); take("file_path"); take("notebook_path"); take("url")
  take("old_string", "--- old\n"); take("new_string", "+++ new\n"); take("content")
  if next(rest) ~= nil then out[#out + 1] = core.json_encode(rest) end
  local text = table.concat(out, "\n")
  return util.cap_question(text, MAX_QUESTION)
end

-- One line of output -> nil, { finished = true }, { withdrawn = id } or a request:
-- { id, name, kind, input, text }, with refuse = reason when nobody should be asked.
function approvals.read(line)
  if not line:find('"control_', 1, true) and not line:find('"result"', 1, true) then return nil end
  local ev = core.json_decode(line)
  if type(ev) ~= "table" then return nil end
  if ev.type == "result" and not non_empty(ev.parent_tool_use_id) then return { finished = true } end
  local id = non_empty(ev.request_id)
  if not id then return nil end
  if ev.type == "control_cancel_request" then return { withdrawn = id } end
  if ev.type ~= "control_request" then return nil end
  local q = type(ev.request) == "table" and ev.request or {}
  if q.subtype ~= "can_use_tool" then return { id = id, unsupported = true, refuse = "not supported by teia" } end
  local name = non_empty(q.tool_name)
  local req = { id = id, name = name or "tool", kind = tool_kind(name), input = type(q.input) == "table" and q.input or {} }
  -- Allow or Deny cannot answer it.
  if name == "AskUserQuestion" then req.refuse = "Questions cannot be shown here: ask in your answer and stop." end
  req.text = question_text(req.input)
  return req
end

function approvals.answer(req, allow, why)
  local response = { request_id = req.id }
  if req.unsupported then
    response.subtype, response.error = "error", why
  else
    response.subtype = "success"
    response.response = allow and { behavior = "allow", updatedInput = req.input }
      or { behavior = "deny", message = why or "The user denied this." }
  end
  return core.json_encode({ type = "control_response", response = response }) .. "\n"
end

local function extract_subagent_ids(result_raw)
  local agent_id, output_file
  local res = util.decode_json_object(result_raw)
  if type(res) == "table" then
    agent_id = non_empty(res.agentId) or non_empty(res.agent_id)
    output_file = non_empty(res.output_file) or non_empty(res.outputFile)
  end
  if type(result_raw) == "string" and result_raw ~= "" then
    agent_id = agent_id
      or result_raw:match('"agentId"%s*:%s*"([^"]+)"')
      or result_raw:match('"agent_id"%s*:%s*"([^"]+)"')
      or result_raw:match("agentId:%s*([%w_-]+)")
    output_file = output_file
      or result_raw:match('"output_file"%s*:%s*"([^"]+)"')
      or result_raw:match('"outputFile"%s*:%s*"([^"]+)"')
      or result_raw:match("output_file:%s*([^\r\n%s]+)")
      or result_raw:match("([^\r\n%s]+[/\\]projects[/\\][^\r\n%s]+[/\\]subagents[/\\]agent%-[%w_-]+%.jsonl)")
  end
  return agent_id, output_file, res
end

local function parse_subagent_call(name, args_raw, result_raw, call_id, status)
  if not SUBAGENT_TOOLS[name] then return nil end
  local args = util.decode_json_object(args_raw) or {}
  local role = non_empty(args.description) or non_empty(args.subagent_type) or name
  local model = non_empty(args.model)
  local type_name = non_empty(args.subagent_type)
  local agent_id, output_file, res = extract_subagent_ids(result_raw)
  local cid = non_empty(call_id)
  local id = agent_id or cid
  if not id then return nil end
  local is_async_launch = type(result_raw) == "string"
    and result_raw:match("^Async agent launched successfully") ~= nil
  local res_status
  if status == "error" or status == "failed" or (type(result_raw) == "string" and result_raw:match("^error:") ~= nil) then
    res_status = "error"
  elseif status == "running" or result_raw == nil or is_async_launch then
    res_status = "running"
  else
    res_status = "done"
  end
  local summary
  if (res_status == "done" or res_status == "error") and not is_async_launch then
    if type(res) == "table" then
      summary = util.truncate_summary(non_empty(res.summary) or non_empty(res.result) or non_empty(res.content) or non_empty(res.message))
    end
    if not summary and type(result_raw) == "string" then
      summary = util.truncate_summary(result_raw)
    end
  end
  return {
    id = id,
    call_id = cid,
    role = role,
    model = model,
    type_name = type_name,
    status = res_status,
    summary = summary,
    log_path = output_file,
  }
end

local function parse_subagent_transcript(text, meta)
  local model = meta and meta.model or nil
  local started_at, updated_at
  local steps = 0
  local tokens_in, tokens_out = 0, 0
  local actions, pending_tools = {}, {}
  local summary = meta and meta.summary or nil
  local result_done, result_error, last_ev = false, false, nil
  for raw in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:gsub("\r$", "")
    if line ~= "" then
      local ok, ev = pcall(core.json_decode, line)
      if ok and type(ev) == "table" then
        last_ev = ev
        local ts = non_empty(ev.timestamp) or non_empty(ev.created_at)
        if ts then
          if not started_at then started_at = ts end
          updated_at = ts
        end
        if ev.type == "assistant" and type(ev.message) == "table" then
          local msg_model = non_empty(ev.message.model)
          if msg_model then model = msg_model end
          if type(ev.message.usage) == "table" then
            local u = ev.message.usage
            local tin = (tonumber(u.input_tokens) or 0) + (tonumber(u.cache_creation_input_tokens) or 0) + (tonumber(u.cache_read_input_tokens) or 0)
            if tin > 0 or u.input_tokens ~= nil then tokens_in = tin end
            tokens_out = tokens_out + (tonumber(u.output_tokens) or 0)
          end
          if ev.isApiErrorMessage == true then result_error = true end
          if type(ev.message.content) == "table" then
            for _, b in ipairs(ev.message.content) do
              if type(b) == "table" then
                if b.type == "tool_use" then
                  steps = steps + 1
                  local bname = non_empty(b.name) or "tool"
                  local d = tool_detail(b.input)
                  actions[#actions + 1] = {
                    name = util.utf8(util.oneline(bname, 60)),
                    detail = d and util.utf8(util.oneline(d, 120)) or "",
                    step = steps,
                  }
                  if non_empty(b.id) then pending_tools[b.id] = true end
                elseif b.type == "text" then
                  local sum = util.truncate_summary(b.text)
                  if sum then
                    steps = steps + 1
                    summary = sum
                  end
                end
              end
            end
          end
        elseif ev.type == "user" and type(ev.message) == "table" and type(ev.message.content) == "table" then
          for _, b in ipairs(ev.message.content) do
            if type(b) == "table" and b.type == "tool_result" and non_empty(b.tool_use_id) then
              pending_tools[b.tool_use_id] = nil
            end
          end
        elseif ev.type == "result" then
          result_done = true
          local sum = util.truncate_summary(ev.result)
          if sum then summary = sum end
          if ev.is_error == true or (type(ev.subtype) == "string" and ev.subtype ~= "success") then
            result_error = true
          end
        end
      end
    end
  end
  local last_action
  if #actions > 0 then
    local la = actions[#actions]
    last_action = la.detail ~= "" and (la.name .. " " .. la.detail) or la.name
  end
  local recent_actions = {}
  local first_idx = math.max(1, #actions - SUBAGENT_MAX_ACTIONS + 1)
  for i = first_idx, #actions do
    recent_actions[#recent_actions + 1] = actions[i]
  end
  local status = "running"
  if result_error or (meta and meta.status == "error") then
    status = "error"
  elseif result_done
    or (last_ev and last_ev.type == "assistant" and type(last_ev.message) == "table" and last_ev.message.stop_reason == "end_turn")
    or (meta and meta.status == "done" and next(pending_tools) == nil) then
    status = "done"
  end
  return {
    id = meta and meta.id or nil,
    call_id = meta and meta.call_id or nil,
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

local function validate_subagent_path(log_path, opts)
  if type(log_path) ~= "string" or log_path == "" then return nil end
  local allowed_root = (opts and opts.allowed_root) or claude_dir()
  local target, pattern = log_path, "%.jsonl$"
  -- Claude launches async subagents with a /tasks/<id>.output symlink pointing into ~/.claude/.../subagents/.
  if target:match("[/\\]tasks[/\\][%w_-]+%.output$") then
    if target:find("\0", 1, true)
      or (target:sub(1, 1) ~= "/" and not target:match("^[A-Za-z]:[/\\]"))
      or ("/" .. target .. "/"):find("[/\\]%.%.[/\\]") then
      return nil
    end
    target = core.realpath(target)
    if not target then return nil end
    pattern = "[/\\]subagents[/\\]agent%-[%w_-]+%.jsonl$"
  end
  return util.safe_subagent_path(target, allowed_root, pattern)
end

local function read_subagent(entry, opts)
  if type(entry) ~= "table" then return nil end
  if type(entry.log_path) == "string" and entry.log_path ~= "" then
    local real_path, allowed, size = validate_subagent_path(entry.log_path, opts)
    if not allowed then return nil end
    if not real_path then
      return {
        id = entry.id,
        call_id = entry.call_id,
        role = entry.role,
        model = entry.model,
        status = entry.status or "running",
        steps = 0,
        tokens_in = 0,
        tokens_out = 0,
        actions = core.json_array(),
        summary = entry.summary,
      }
    end
    local content = util.read_tail(real_path, size, SUBAGENT_MAX_BYTES)
    if not content then return nil end
    return parse_subagent_transcript(content, entry)
  end
  return {
    id = entry.id,
    call_id = entry.call_id,
    role = entry.role,
    model = entry.model,
    status = entry.status or "done",
    steps = entry.steps or 0,
    tokens_in = entry.tokens_in or 0,
    tokens_out = entry.tokens_out or 0,
    last_action = entry.last_action,
    actions = core.json_array(entry.actions or {}),
    summary = entry.summary,
  }
end

-- A stamp that changes when the transcript grows, or nil when it is missing or refused.
local function probe_subagent(entry, opts)
  if type(entry) ~= "table" then return nil end
  local real_path, allowed, size, mtime = validate_subagent_path(entry.log_path, opts)
  if not allowed or not real_path then return nil end
  return tostring(size) .. ":" .. tostring(mtime)
end

-- Commands of its terminal that do nothing here, or that change what teia already keeps (model, effort, session).
local NOT_HERE = {}
for _, name in ipairs({ "agents", "autocompact", "clear", "color", "config", "effort", "fast", "focus", "heapdump", "list-agents",
  "mcp", "model", "output-style", "reload-plugins", "reload-skills", "rename", "workflow-launch-exec" }) do NOT_HERE[name] = true end

local function parse_commands(text)
  for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
    local d = line:find('"control_response"', 1, true) and core.json_decode(line)
    local r = type(d) == "table" and type(d.response) == "table" and d.response.response
    if type(r) == "table" and type(r.commands) == "table" then
      local out = {}
      for _, c in ipairs(r.commands) do
        if type(c) == "table" and type(c.name) == "string" and not (c.builtin == true and (NOT_HERE[c.name] or c.name:sub(1, 2) == "__")) then
          out[#out + 1] = { name = c.name, description = non_empty(c.menuDescription) or c.description, hint = non_empty(c.argumentHint) }
        end
      end
      return out
    end
  end
end

-- It answers this before any call to a model, and leaves no session behind.
local function commands(cwd)
  local r = exec({ "claude", "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose" }, { cwd = cwd, timeout = 30,
    stdin = core.json_encode({ type = "control_request", request_id = "teia-commands", request = { subtype = "initialize" } }) .. "\n" })
  local list = parse_commands(r.stdout)
  if list then return list end
  return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or "claude did not list its commands", 200)
end

return {
  bin = "claude",
  parse_commands = parse_commands,
  commands = commands,
  description = "Claude Code; good at complex code, review and investigation",
  -- Which credentials the child takes: "subscription" (the Claude Code login), "api" (the key of
  -- ANTHROPIC_API_KEY), or "auto": the subscription when a login is found, else that key. See auth_env.
  auth = "auto",
  parse_models = parse_models,
  models = models,
  parse_efforts = parse_efforts,
  efforts = function() return parse_efforts(catalog()) end,
  parse_usage = parse_usage,
  usage = usage,
  parse_subagent_call = parse_subagent_call,
  parse_subagent_transcript = parse_subagent_transcript,
  read_subagent = read_subagent,
  probe_subagent = probe_subagent,
  approvals = approvals,
  -- In a worker (no --permission-prompt-tool), --permission-mode acceptEdits accepts edits while leaving shell commands refused.
  separates_shell = true,
  -- o.live: also the events of the API, the only ones with what each call wrote.
  -- o.images: { { mime, data } }, in base64; the result says that it took them with images = true.
  -- o.ask ("ask" or "edits"): the caller answers questions; the result says so with approvals = true
  -- and stdin is then only the first line of an input that must stay open.
  command = function(o)
    local env = auth_env(o.auth)
    local argv = { "claude", "-p", "--output-format", "stream-json", "--verbose" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    if o.ask then
      add("--input-format", "stream-json", "--permission-prompt-tool", "stdio",
        "--permission-mode", o.ask == "edits" and "acceptEdits" or "manual")
    elseif o.mode == "read" then
      add("--permission-mode", "dontAsk", "--tools", "Read,Grep,Glob", "--strict-mcp-config")
    else
      add("--permission-mode", "acceptEdits")
    end
    if o.live then add("--include-partial-messages") end
    if o.model then add("--model", o.model) end
    if o.effort then
      if not EFFORTS[o.effort] then error("effort must be low, medium, high, xhigh or max", 0) end
      add("--effort", o.effort)
    end
    if o.session then add("--resume", o.session) end
    if o.max_cost_usd then add("--max-budget-usd", tostring(o.max_cost_usd)) end
    local pictures = o.images and o.images[1] and o.images
    if o.ask or pictures then
      local content = util.utf8(o.prompt)
      if pictures then
        content = {}
        for _, image in ipairs(pictures) do
          content[#content + 1] = { type = "image", source = { type = "base64", media_type = image.mime, data = image.data } }
        end
        content[#content + 1] = { type = "text", text = util.utf8(o.prompt) } -- last: it looks for a command there
        if not o.ask then add("--input-format", "stream-json") end
      end
      local message = { type = "user", message = { role = "user", content = content } }
      return { argv = argv, stdin = core.json_encode(message) .. "\n", env = env, approvals = o.ask and true or nil, images = pictures and true or nil }
    end
    return { argv = argv, stdin = o.prompt, env = env }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    local parent_id = non_empty(ev.parent_tool_use_id)
    if not parent_id and type(ev.session_id) == "string" then r.session_id = ev.session_id end
    if ev.type == "system" and ev.subtype == "init" and not parent_id and type(ev.model) == "string" and ev.model ~= "" then
      r.model = ev.model
    elseif ev.type == "system" and ev.subtype == "task_notification" and not parent_id then
      if emit and ev.tool_use_id then
        emit({
          id = ev.tool_use_id,
          subagent_update = true,
          subagent_id = non_empty(ev.task_id),
          log_path = non_empty(ev.output_file) or non_empty(ev.outputFile),
          status = (ev.status == "completed" or ev.status == "done") and "done" or "error",
          summary = non_empty(ev.summary),
        })
      end
    elseif ev.type == "system" and ev.subtype == "compact_boundary" and not parent_id then
      r.context = nil -- unknown until the next call
    elseif ev.type == "stream_event" then
      local e = type(ev.event) == "table" and ev.event or {}
      if not parent_id and e.type == "message_delta" and r.context and type(e.usage) == "table" then
        r.context.output = tonumber(e.usage.output_tokens)
      end
    elseif ev.type == "assistant" and type(ev.message) == "table" then
      local msg_model = non_empty(ev.message.model)
      if not parent_id and msg_model then
        r.model = msg_model
      end
      if not parent_id then set_context(r, ev.message) end
      if emit then
        local tokens_in, tokens_out
        if parent_id and type(ev.message.usage) == "table" then
          local u = ev.message.usage
          local tin = (tonumber(u.input_tokens) or 0) + (tonumber(u.cache_creation_input_tokens) or 0) + (tonumber(u.cache_read_input_tokens) or 0)
          if tin > 0 or u.input_tokens ~= nil then tokens_in = tin end
          tokens_out = tonumber(u.output_tokens)
        end
        local usage_sent = false
        if type(ev.message.content) == "table" then
          for _, b in ipairs(ev.message.content) do
            if type(b) == "table" then
              if b.type == "tool_use" then
                local name = type(b.name) == "string" and b.name or "tool"
                local inp = type(b.input) == "table" and b.input or {}
                if parent_id then
                  emit({
                    parent_id = parent_id,
                    id = b.id,
                    kind = tool_kind(name),
                    title = name,
                    detail = tool_detail(inp),
                    input = b.input,
                    model = msg_model,
                    tokens_in = not usage_sent and tokens_in or nil,
                    tokens_out = not usage_sent and tokens_out or nil,
                    status = "running",
                  })
                  usage_sent = true
                elseif SUBAGENT_TOOLS[name] then
                  local desc = non_empty(inp.description)
                  local stype = non_empty(inp.subagent_type)
                  local role = desc or stype or "Subagent"
                  local detail = (desc and stype and #stype <= 24) and (stype .. ": " .. desc) or (desc or stype)
                  emit({
                    id = b.id,
                    kind = "subagent",
                    title = name,
                    detail = detail,
                    role = role,
                    model = non_empty(inp.model),
                    input = b.input,
                    status = "running",
                  })
                else
                  emit({
                    id = b.id,
                    kind = tool_kind(name),
                    title = name,
                    detail = inp.file_path or inp.path or inp.command or inp.pattern,
                    input = b.input,
                    status = "running",
                  })
                end
              elseif b.type == "text" and type(b.text) == "string" and b.text ~= "" then
                if parent_id then
                  emit({
                    parent_id = parent_id,
                    kind = "text",
                    title = "response",
                    detail = b.text,
                    input = b.text,
                    model = msg_model,
                    tokens_in = not usage_sent and tokens_in or nil,
                    tokens_out = not usage_sent and tokens_out or nil,
                    status = "done",
                  })
                  usage_sent = true
                else
                  emit({ kind = "text", title = "response", detail = b.text, input = b.text, status = "done" })
                end
              end
            end
          end
        end
        if parent_id and not usage_sent and (msg_model or tokens_in or tokens_out) then
          emit({ parent_id = parent_id, model = msg_model, tokens_in = tokens_in, tokens_out = tokens_out })
        end
      end
    elseif emit and not parent_id and ev.type == "user" and type(ev.message) == "table" and type(ev.message.content) == "table" then
      local tur = type(ev.tool_use_result) == "table" and ev.tool_use_result or nil
      local tur_async = tur ~= nil and (tur.isAsync == true or tur.status == "async_launched")
      local tur_agent = tur and (non_empty(tur.agentId) or non_empty(tur.agent_id)) or nil
      local tur_file = tur and (non_empty(tur.outputFile) or non_empty(tur.output_file)) or nil
      local tur_model = tur and non_empty(tur.resolvedModel) or nil
      for _, b in ipairs(ev.message.content) do
        if type(b) == "table" and b.type == "tool_result" and b.tool_use_id then
          local out = extract_content(b.content)
          local agent_id, output_file = extract_subagent_ids(out)
          agent_id = tur_agent or agent_id
          output_file = tur_file or output_file
          local is_async = not b.is_error and (tur_async or (type(out) == "string" and out:match("^Async agent launched successfully") ~= nil))
          emit({
            id = b.tool_use_id,
            output = out,
            subagent_id = agent_id,
            log_path = output_file,
            model = tur_model,
            subagent_async = is_async or nil,
            status = b.is_error and "error" or (is_async and "running" or "done"),
          })
        end
      end
    elseif ev.type == "result" and not parent_id then
      if type(ev.result) == "string" then r.text = ev.result end
      r.cost_usd = tonumber(ev.total_cost_usd)
      r.context_size = context_size(ev.modelUsage, r.model)
      if type(ev.usage) == "table" then
        local u = ev.usage
        r.usage = {
          input = (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0) + (u.cache_read_input_tokens or 0),
          output = u.output_tokens,
          cache_hit = tonumber(u.cache_read_input_tokens),
        }
      end
      if ev.is_error == true or (type(ev.subtype) == "string" and ev.subtype ~= "success") then
        r.error = r.text or ev.subtype or "claude error"
      end
    end
  end,
}
