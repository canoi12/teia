-- Claude Code: claude -p --output-format stream-json
local core = require("teia.core")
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
  if not cfg_dir or cfg_dir == "" then cfg_dir = (os.getenv("HOME") or "") .. "/.claude" end
  return cfg_dir
end

local function models()
  local dir = claude_dir() .. "/cache/model-catalog"
  local best_ts, best_ids = -1, nil
  for _, e in ipairs(core.scandir(dir) or {}) do
    if e.type == "file" and e.name:match("%-cc%.json$")
      and not e.name:match("%.badges%.json$") and not e.name:match("%-ccd%.json$")
      and not e.name:match("^published%-") then
      local raw = util.read_file(dir .. "/" .. e.name, 2 * 1024 * 1024)
      if raw then
        local d = core.json_decode(raw)
        local ts = type(d) == "table" and tonumber(d.fetchedAt) or 0
        local ids = parse_models(raw)
        if ids and ts > best_ts then
          best_ts, best_ids = ts, ids
        end
      end
    end
  end
  return best_ids or { "opus", "sonnet", "haiku" }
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

return { label = "Claude", windows = windows, metrics = metrics }
end

local function usage(opts)
  local raw = util.read_file(claude_dir() .. "/.credentials.json", 128 * 1024)
  local d = raw and core.json_decode(raw)
  local oauth = type(d) == "table" and type(d.claudeAiOauth) == "table" and d.claudeAiOauth
  local token = oauth and type(oauth.accessToken) == "string" and oauth.accessToken ~= "" and oauth.accessToken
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

return {
  bin = "claude",
  description = "Claude Code; good at complex code, review and investigation",
  parse_models = parse_models,
  models = models,
  parse_usage = parse_usage,
  usage = usage,
  command = function(o)
    local argv = { "claude", "-p", "--output-format", "stream-json", "--verbose" }
    local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    if o.mode == "read" then
      add("--permission-mode", "dontAsk", "--tools", "Read,Grep,Glob", "--strict-mcp-config")
    else
      add("--permission-mode", "acceptEdits")
    end
    if o.model then add("--model", o.model) end
    if o.session then add("--resume", o.session) end
    if o.max_cost_usd then add("--max-budget-usd", tostring(o.max_cost_usd)) end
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

return { argv = argv, stdin = o.prompt }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if type(ev.session_id) == "string" then r.session_id = ev.session_id end
    if ev.type == "system" and ev.subtype == "init" and type(ev.model) == "string" and ev.model ~= "" then
      r.model = ev.model
    elseif ev.type == "assistant" and type(ev.message) == "table" then
      if type(ev.message.model) == "string" and ev.message.model ~= "" then
        r.model = ev.message.model
      end
      if emit and type(ev.message.content) == "table" then
        for _, b in ipairs(ev.message.content) do
          if type(b) == "table" then
            if b.type == "tool_use" then
              local name = type(b.name) == "string" and b.name or "tool"
              local kind = (name == "Edit" or name == "Write" or name == "MultiEdit" or name == "NotebookEdit") and "edit"
                or name == "Bash" and "cmd" or "read"
              local inp = type(b.input) == "table" and b.input or {}
              local detail = inp.file_path or inp.path or inp.command or inp.pattern
              emit({ id = b.id, kind = kind, title = name, detail = detail, input = b.input, status = "running" })
            elseif b.type == "text" and type(b.text) == "string" and b.text ~= "" then
              emit({ kind = "text", title = "response", detail = b.text, input = b.text, status = "done" })
            end
          end
        end
      end
    elseif emit and ev.type == "user" and type(ev.message) == "table" and type(ev.message.content) == "table" then
      for _, b in ipairs(ev.message.content) do
        if type(b) == "table" and b.type == "tool_result" and b.tool_use_id then
          emit({ id = b.tool_use_id, output = extract_content(b.content), status = b.is_error and "error" or "done" })
        end
      end
    elseif ev.type == "result" then
      if type(ev.result) == "string" then r.text = ev.result end
      r.cost_usd = tonumber(ev.total_cost_usd)
      if type(ev.usage) == "table" then
        local u = ev.usage
        r.usage = {
          input = (u.input_tokens or 0) + (u.cache_creation_input_tokens or 0) + (u.cache_read_input_tokens or 0),
          output = u.output_tokens,
        }
      end
      if ev.is_error == true or (type(ev.subtype) == "string" and ev.subtype ~= "success") then
        r.error = r.text or ev.subtype or "claude error"
      end
    end
  end,
}
