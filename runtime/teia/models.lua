-- Unified model discovery across teia's LLM providers and external agents.
local config = require("teia.config")
local core = require("teia.core")
local llm = require("teia.llm")
local util = require("teia.util")
local worker = require("teia.worker")

local M = {}

local TTL_MS = 300000
local MAX_LINES = 60
local MAX_BYTES = 6000
local cache = {}

local function copy(t)
  local out = {}
  for i, v in ipairs(t) do out[i] = v end
  return out
end

function M.clear_cache() cache = {} end

function M.of_provider(name, opts)
  local known = false
  for _, q in ipairs(config.providers()) do known = known or q.name == name end
  local agent = not known and (worker.profile(name) and name or worker.profile(tostring(name):lower()) and name:lower())
  if agent then error(('%s is an agent, not a provider: use list_models agent="%s"'):format(name, agent), 0) end
  local p = config.provider(name, true)
  local meta = { ready = not p.api_key_env or p.api_key ~= nil, key_env = p.api_key_env, default = p.model }
  local key = "provider:" .. name
  local entry = cache[key]
  if entry and not (opts and opts.refresh) and core.hrtime() - entry.at < TTL_MS then
    return copy(entry.ids), meta
  end
  local ids, err = llm.models(p, opts)
  if not ids then return nil, err end
  local out = {}
  for i, id in ipairs(ids) do out[i] = name .. "/" .. id end
  cache[key] = { ids = copy(out), at = core.hrtime() }
  return out, meta
end

function M.of_agent(name, opts)
  local profile = worker.profile(name)
  if not profile then error(worker.unknown_agent(name), 0) end
  if profile.bin and not util.which(profile.bin) then
    return nil, ("agent %s is not installed (missing binary: %s)"):format(name, profile.bin)
  end
  local meta = { default = profile.defaults and profile.defaults.model }
  if type(profile.models) == "table" then
    local out = {}
    for _, id in ipairs(profile.models) do
      if type(id) == "string" then out[#out + 1] = id end
    end
    return out, meta
  end
  if type(profile.models) ~= "function" then
    return nil, ("agent %s does not support listing models"):format(name), meta
  end
  local key = "agent:" .. name
  local entry = cache[key]
  if entry and not (opts and opts.refresh) and core.hrtime() - entry.at < TTL_MS then
    return copy(entry.ids), meta
  end
  local ids, err = profile.models(opts or {})
  if not ids then return nil, err end
  cache[key] = { ids = copy(ids), at = core.hrtime() }
  return copy(ids), meta
end

function M.progress_of_agent(name)
  local profile = worker.profile(name)
  if not profile or type(profile.models_progress) ~= "function" then return nil end
  local ids = profile.models_progress()
  return type(ids) == "table" and copy(ids) or nil
end

function M.subproviders(ids)
  local counts, names = {}, {}
  for _, id in ipairs(ids) do
    local prefix = id:match("^([^/]+)/.+")
    if prefix then
      if not counts[prefix] then names[#names + 1] = prefix end
      counts[prefix] = (counts[prefix] or 0) + 1
    end
  end
  table.sort(names)
  local out = {}
  for i, name in ipairs(names) do out[i] = { name = name, count = counts[name] } end
  return out
end

function M.filter(ids, provider, query)
  local subs = M.subproviders(ids)
  local info = { subproviders = subs }
  local out = {}
  if provider and provider ~= "" then
    if #subs == 0 then
      info.provider_ignored = true
      out = copy(ids)
    else
      local want = provider:lower()
      for _, id in ipairs(ids) do
        if (id:match("^([^/]+)/") or ""):lower() == want then out[#out + 1] = id end
      end
      if #out == 0 then info.provider_missing = true end
    end
  else
    out = copy(ids)
  end
  if query and query ~= "" then
    local q = query:lower()
    local matched = {}
    for _, id in ipairs(out) do
      if id:lower():find(q, 1, true) then matched[#matched + 1] = id end
    end
    out = matched
  end
  return out, info
end

function M.overview()
  local agents = {}
  for _, a in ipairs(worker.available()) do
    local p = worker.profile(a.name)
    local has_acp = p ~= nil and p.acp ~= nil
    local has_cli = p ~= nil and type(p.command) == "function" and type(p.on_line) == "function"
    agents[#agents + 1] = {
      name = a.name,
      description = a.description,
      default = a.defaults and a.defaults.model,
      listable = p ~= nil and p.models ~= nil,
      acp = has_acp,
      direct = has_acp or has_cli,
      asks = has_acp or p ~= nil and type(p.approvals) == "table", -- can ask for approval in the middle of a turn
    }
  end
  return { providers = config.providers(), agents = agents }
end

function M.list(opts)
  opts = opts or {}
  local agent = opts.agent ~= "" and opts.agent or nil
  local provider = opts.provider ~= "" and opts.provider or nil
  local query = opts.query ~= "" and opts.query or nil
  if not agent and not provider then
    if query then error("specify agent or provider when using query", 0) end
    return M.overview()
  end
  if agent then
    local ids, err = M.of_agent(agent, opts)
    if not ids then error(err, 0) end
    return (M.filter(ids, provider, query))
  end
  local ids, err = M.of_provider(provider, opts)
  if not ids then error(err, 0) end
  return (M.filter(ids, nil, query))
end

local function subprovider_summary(subs)
  local parts = {}
  for i, s in ipairs(subs) do parts[i] = ("%s (%d)"):format(s.name, s.count) end
  return table.concat(parts, ", ")
end

local function format_list(lines, items, narrow)
  local total = #items
  local bytes = #table.concat(lines, "\n")
  local shown = 0
  for i, id in ipairs(items) do
    local more = i < total
    local reserve_lines = more and 1 or 0
    local reserve_bytes = more and 90 or 0
    if #lines + 1 + reserve_lines > MAX_LINES or bytes + 1 + #id + reserve_bytes > MAX_BYTES then
      break
    end
    lines[#lines + 1] = id
    bytes = bytes + 1 + #id
    shown = shown + 1
  end
  if shown < total then
    lines[#lines + 1] = ("[showing %d of %d models; narrow with %s]"):format(shown, total, narrow)
  end
  return table.concat(lines, "\n")
end

function M.format_tool(args, ctx)
  args = args or {}
  local agent = args.agent ~= "" and args.agent or nil
  local provider = args.provider ~= "" and args.provider or nil
  local query = args.query ~= "" and args.query or nil
  local opts = { refresh = args.refresh == true, turn = ctx and ctx.turn }

  if not agent and not provider then
    if query then
      error("specify agent or provider when using query; call list_models with no arguments to see available providers and agents", 0)
    end
    local ov = M.overview()
    local lines = { "Providers:" }
    if #ov.providers == 0 then
      lines[#lines + 1] = "  (none)"
    else
      for _, p in ipairs(ov.providers) do
        local status = p.ready and "ready" or ("missing " .. (p.key_env or "key"))
        local def = p.model and (", default: " .. p.model) or ""
        local desc = p.description and (" - " .. p.description) or ""
        lines[#lines + 1] = ("  %s (%s%s)%s"):format(p.name, status, def, desc)
      end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Installed agents:"
    if #ov.agents == 0 then
      lines[#lines + 1] = "  (none)"
    else
      for _, a in ipairs(ov.agents) do
        local meta = {}
        if a.default then meta[#meta + 1] = "default: " .. a.default end
        if not a.listable then meta[#meta + 1] = "no model list" end
        local tag = #meta > 0 and (" (" .. table.concat(meta, ", ") .. ")") or ""
        local desc = a.description and (" - " .. a.description) or ""
        lines[#lines + 1] = ("  %s%s%s"):format(a.name, tag, desc)
      end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = 'Call list_models with provider="<name>" or agent="<name>" (optionally query="...") to list models.'
    return table.concat(lines, "\n")
  end

  if agent then
    local ids, meta_or_err, extra = M.of_agent(agent, opts)
    if not ids then
      if extra then
        local out = ("agent: %s (%s)"):format(agent, meta_or_err)
        if extra.default then out = out .. "\ndefault: " .. extra.default end
        return out
      end
      error(meta_or_err, 0)
    end
    local filtered, info = M.filter(ids, provider, query)
    local header = ("agent: %s (%d models)%s"):format(agent, #filtered, meta_or_err.default and (", default: " .. meta_or_err.default) or "")
    if info.provider_missing then
      return header .. "\n" .. ('No models in agent %s for provider "%s". Available providers: %s.'):format(agent, provider, subprovider_summary(info.subproviders))
    end
    local lines = { header }
    if #info.subproviders > 1 and not provider then
      lines[#lines + 1] = "providers: " .. subprovider_summary(info.subproviders)
    end
    if info.provider_ignored then
      lines[#lines + 1] = ("note: agent %s does not group models by provider"):format(agent)
    end
    local hint = (worker.profile(agent) or {}).model_hint
    if hint then lines[#lines + 1] = "note: " .. hint end
    if #filtered == 0 then
      lines[#lines + 1] = query and ('No models matching query "%s".'):format(query) or "No models found."
      return table.concat(lines, "\n")
    end
    local narrow = (provider or #info.subproviders <= 1) and 'query="..."' or 'provider="..." or query="..."'
    return format_list(lines, filtered, narrow)
  end

  local ids, meta = M.of_provider(provider, opts)
  if not ids then error(meta, 0) end
  local filtered = M.filter(ids, nil, query)
  local header = ("provider: %s (%d models)%s%s"):format(
    provider, #filtered,
    meta.default and (", default: " .. meta.default) or "",
    not meta.ready and (", missing " .. (meta.key_env or "key")) or "")
  local lines = { header }
  if #filtered == 0 then
    lines[#lines + 1] = query and ('No models matching query "%s".'):format(query) or "No models found."
    return table.concat(lines, "\n")
  end
  return format_list(lines, filtered, 'query="..."')
end

return M
