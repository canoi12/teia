-- Codex: codex exec --json
local core = require("teia.core")
local effort = require("teia.effort")
local exec = require("teia.exec")
local util = require("teia.util")

-- Without this note, codex often takes "read-only" to mean it cannot even read, and gives up.
local READ_NOTE = "Use your shell tool (cat, ls, rg) to read whatever files you need; "
  .. "the sandbox only blocks writes.\n\n"

local function parse_models(text)
  local d = core.json_decode(text or "")
  if type(d) ~= "table" or type(d.models) ~= "table" then
    return nil, "codex returned unrecognized model catalog"
  end
  local seen, listed, all = {}, {}, {}
  for _, m in ipairs(d.models) do
    if type(m) == "table" and type(m.slug) == "string" and m.slug ~= "" and not seen[m.slug] then
      seen[m.slug] = true
      all[#all + 1] = m.slug
      if m.visibility == "list" then listed[#listed + 1] = m.slug end
    end
  end
  local out = #listed > 0 and listed or all
  if #out == 0 then return nil, "codex listed no models" end
  return out
end

local function codex_dir()
  local dir = os.getenv("CODEX_HOME")
  if not dir or dir == "" then dir = (util.home() or "") .. "/.codex" end
  return dir
end

local function models(opts)
  local r = exec({ "codex", "debug", "models" }, { timeout = 15, turn = opts and opts.turn })
  if r.reason == "cancelled" then return nil, "cancelled" end
  if r.ok then
    local ids = parse_models(r.stdout)
    if ids and #ids > 0 then return ids end
  end
  local raw = util.read_file(codex_dir() .. "/models_cache.json", 4 * 1024 * 1024)
  if raw then return parse_models(raw) end
  return nil, util.oneline(r.stderr ~= "" and r.stderr or r.error or "could not list codex models", 200)
end

local function parse_efforts(text)
  local out = { ["*"] = { levels = { "low", "medium", "high", "xhigh" } } }
  local d = core.json_decode(text or "")
  for _, m in ipairs(type(d) == "table" and type(d.models) == "table" and d.models or {}) do
    if type(m) == "table" and type(m.slug) == "string" and type(m.supported_reasoning_levels) == "table" then
      local e = { levels = core.json_array() }
      for _, l in ipairs(m.supported_reasoning_levels) do
        local level = type(l) == "table" and l.effort or l
        if effort.valid(level) then e.levels[#e.levels + 1] = level end
      end
      if effort.valid(m.default_reasoning_level) then e.default = m.default_reasoning_level end
      out[m.slug] = e
    end
  end
  return out
end

local function efforts()
  return parse_efforts(util.read_file(codex_dir() .. "/models_cache.json", 4 * 1024 * 1024))
end

local function window_label(sec)
  if sec == 18000 then return "5h" end
  if sec == 604800 then return "7d" end
  if sec and sec >= 86400 then return ("%dd"):format(math.floor(sec / 86400 + 0.5)) end
  if sec and sec >= 3600 then return ("%dh"):format(math.floor(sec / 3600 + 0.5)) end
  return "Window"
end

local function iso_or_ms(v)
  if type(v) == "number" then return v < 1e12 and v * 1000 or v end
  if type(v) == "string" and v ~= "" then return v end
  return nil
end

local function add_window(windows, w)
  if type(w) ~= "table" or not tonumber(w.used_percent) then return end
  windows[#windows + 1] = {
    label = window_label(tonumber(w.limit_window_seconds)),
    used_pct = tonumber(w.used_percent),
    resets_at = iso_or_ms(w.reset_at),
  }
end

local function parse_usage(body)
  local d = core.json_decode(body or "")
  if type(d) ~= "table" then return nil, "unrecognized codex usage response" end
  local windows, metrics = {}, {}
  if type(d.rate_limit) == "table" then
    add_window(windows, d.rate_limit.primary_window)
    add_window(windows, d.rate_limit.secondary_window)
  end
  if type(d.credits) == "table" and d.credits.has_credits == true
    and d.credits.balance ~= nil and d.credits.balance ~= core.null then
    metrics[#metrics + 1] = { label = "Credits", value = tostring(d.credits.balance) }
  end
  if #windows == 0 and #metrics == 0 then return nil, "unrecognized codex usage response" end
  return {
    label = "Codex",
    plan = type(d.plan_type) == "string" and d.plan_type ~= "" and d.plan_type or nil,
    windows = windows,
    metrics = metrics,
  }
end

local function usage(opts)
  local raw = util.read_file(codex_dir() .. "/auth.json", 128 * 1024)
  local d = raw and core.json_decode(raw)
  local tokens = type(d) == "table" and type(d.tokens) == "table" and d.tokens
  local token = tokens and type(tokens.access_token) == "string" and tokens.access_token ~= "" and tokens.access_token
  if not token then return nil, "no Codex OAuth credentials" end
  local headers = {
    "Authorization: Bearer " .. token,
    "Accept: application/json",
  }
  if type(tokens.account_id) == "string" and tokens.account_id ~= "" then
    headers[#headers + 1] = "ChatGPT-Account-Id: " .. tokens.account_id
  end
  local status, body, err = util.http_get("https://chatgpt.com/backend-api/wham/usage", headers,
    { idle_s = 10, turn = opts and opts.turn })
  if not status then return nil, err end
  if status ~= 200 then return nil, ("HTTP %d"):format(status) end
  return parse_usage(body)
end

local function non_empty(v)
  if v == nil or v == core.null or v == "" then return nil end
  return v
end

-- The enabled ones of an answer to skills/list, each name once.
local function parse_skills(res)
  local out, seen = {}, {}
  for _, place in ipairs(type(res) == "table" and type(res.data) == "table" and res.data or {}) do
    for _, s in ipairs(type(place) == "table" and type(place.skills) == "table" and place.skills or {}) do
      if type(s) == "table" and type(s.name) == "string" and type(s.path) == "string" and s.enabled ~= false and not seen[s.name] then
        seen[s.name] = true
        local short = type(s.interface) == "table" and s.interface.shortDescription
        out[#out + 1] = { name = s.name, path = s.path, description = type(short) == "string" and short or s.description }
      end
    end
  end
  return out
end

-- Its skills. The commands of its terminal, such as /review, do not exist in the app-server.
local function commands(cwd)
  local client, err = require("teia.acp").connect({ "codex", "app-server", "--stdio" }, { cwd = cwd, timeout_ms = 20000 })
  if not client then return nil, err end
  local res
  res, err = client:request("initialize", { clientInfo = { name = "teia", version = core.version } })
  if res then
    client:notify("initialized")
    res, err = client:request("skills/list", { cwds = { cwd } })
  end
  client:close()
  if not res then return nil, err end
  return parse_skills(res)
end

return {
  bin = "codex",
  parse_skills = parse_skills,
  commands = commands,
  description = "Codex; good at implementation, debugging and review",
  parse_models = parse_models,
  models = models,
  parse_efforts = parse_efforts,
  efforts = efforts,
  parse_usage = parse_usage,
  usage = usage,
  price_ref = function(model) return "openrouter/openai/" .. model end,
  resumed_total = true,
  approvals = { protocol = "app-server" },
  command = function(o)
    if o.max_cost_usd then error("codex has no cost limit (max_cost_usd)", 0) end
    local argv = { "codex", "exec", "--json", "--skip-git-repo-check",
      "--sandbox", o.mode == "read" and "read-only" or "workspace-write" }
    if o.model then argv[#argv + 1] = "--model"; argv[#argv + 1] = o.model end
    if o.effort then
      if not effort.valid(o.effort) then error("invalid effort", 0) end
      -- --effort does the same, but only in newer versions.
      argv[#argv + 1] = "-c"; argv[#argv + 1] = ('model_reasoning_effort="%s"'):format(o.effort)
    end
    if o.session then argv[#argv + 1] = "resume"; argv[#argv + 1] = o.session end
    argv[#argv + 1] = "-" -- prompt on standard input
    return { argv = argv, stdin = (o.mode == "read" and READ_NOTE or "") .. o.prompt }
  end,
  on_line = function(line, r, emit)
    local ev = core.json_decode(line)
    if type(ev) ~= "table" then return end
    if type(ev.model) == "string" and ev.model ~= "" then
      r.model = ev.model
    elseif type(ev.item) == "table" and type(ev.item.model) == "string" and ev.item.model ~= "" then
      r.model = ev.item.model
    end
    if ev.type == "thread.started" then
      r.session_id = ev.thread_id
    elseif (ev.type == "item.started" or ev.type == "item.completed") and type(ev.item) == "table" then
      local it = ev.item
      if ev.type == "item.completed" and it.type == "agent_message" then
        r.text = it.text
      end
      if emit then
        local st = ev.type == "item.started" and "running" or (it.status == "failed" and "error" or "done")
        if it.type == "command_execution" then
          local out
          if ev.type == "item.completed" then
            out = non_empty(it.aggregated_output) or non_empty(it.output)
            if out == nil and it.exit_code ~= nil and it.exit_code ~= core.null then
              out = "exit code: " .. tostring(it.exit_code)
            end
          end
          emit({ id = it.id, kind = "cmd", title = "bash", detail = it.command, input = it.command, output = out, status = st })
        elseif it.type == "file_change" then
          local paths
          if type(it.changes) == "table" then
            local list = {}
            for _, c in ipairs(it.changes) do
              local p = type(c) == "string" and c or (type(c) == "table" and type(c.path) == "string" and c.path)
              if p then list[#list + 1] = p end
            end
            if #list > 0 then paths = table.concat(list, ", ") end
          end
          emit({ id = it.id, kind = "edit", title = "file_change", detail = paths or it.path, input = it.changes or it.path, status = st })
        elseif it.type == "agent_message" and ev.type == "item.completed" and type(it.text) == "string" and it.text ~= "" then
          emit({ id = it.id, kind = "text", title = "response", detail = it.text, input = it.text, status = "done" })
        end
      end
    elseif ev.type == "turn.completed" then
      r.error = nil -- earlier errors were recovered from
      if type(ev.usage) == "table" then
        local u = ev.usage
        r.usage = { input = u.input_tokens, output = u.output_tokens, cache_hit = tonumber(u.cached_input_tokens),
          cache_write = tonumber(u.cache_write_input_tokens) }
      end
    elseif ev.type == "error" or ev.type == "turn.failed" then
      local e = type(ev.error) == "table" and ev.error or ev
      r.error = tostring(e.message or "codex error")
    end
  end,
}
