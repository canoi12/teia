-- Subagent collection and bounded caching for `teia ui` chat views.
local core = require("teia.core")
local worker = require("teia.worker")

local DISCOVER_TTL_MS = 2000
local MAX_SAVED_CACHE = 100
local MAX_DISCOVER_CACHE = 100
local MAX_READ_CACHE = 200

local META_FIELDS = { "id", "call_id", "role", "model", "type_name", "status", "summary" }

local M = {}

local saved_cache = {} -- chat_id -> { rev, engine, busy, entries, seq }
local discover_cache = {} -- key -> { at, rev, entries, seq }
local read_cache = {} -- key -> { real_path, mtime, size, meta, info, seq }
local chat_discover_keys = {} -- chat_id -> { [key] = true }
local chat_read_keys = {} -- chat_id -> { [key] = true }
local seq = 0

local function next_seq()
  seq = seq + 1
  return seq
end

local function prune_cache(cache, max_entries)
  local count = 0
  for _ in pairs(cache) do count = count + 1 end
  while count > max_entries do
    local oldest_k, oldest_seq
    for k, v in pairs(cache) do
      if not oldest_seq or (v.seq or 0) < oldest_seq then
        oldest_k, oldest_seq = k, v.seq or 0
      end
    end
    if not oldest_k then break end
    cache[oldest_k] = nil
    count = count - 1
  end
end

local function track_key(map, chat_id, key)
  if chat_id == nil then return end
  local set = map[chat_id]
  if not set then
    set = {}
    map[chat_id] = set
  end
  set[key] = true
end

local function copy_actions(actions)
  if type(actions) ~= "table" then return nil end
  local out = {}
  for i, a in ipairs(actions) do
    if type(a) == "table" then
      local ac = {}
      for k, v in pairs(a) do ac[k] = v end
      out[i] = ac
    else
      out[i] = a
    end
  end
  return core.json_array(out)
end

local function copy_entry(entry)
  if type(entry) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(entry) do
    if k == "actions" then
      out[k] = copy_actions(v)
    else
      out[k] = v
    end
  end
  return out
end

local function copy_info(info)
  return copy_entry(info)
end

local function copy_meta(entry)
  local m = {}
  for _, k in ipairs(META_FIELDS) do m[k] = entry[k] end
  return m
end

local function same_meta(a, b)
  for _, k in ipairs(META_FIELDS) do
    if a[k] ~= b[k] then return false end
  end
  return true
end

local function merge_entry(entries, seen, entry)
  if type(entry) ~= "table" or not entry.id then return end
  local idx = seen[entry.id] or (entry.call_id and seen[entry.call_id])
  if idx then
    local existing = entries[idx]
    if entry.id and existing.id ~= entry.id and existing.call_id == entry.id then
      existing.id = entry.id
      seen[entry.id] = idx
    end
    if not existing.call_id and entry.call_id then
      existing.call_id = entry.call_id
      seen[entry.call_id] = idx
    end
    if not existing.role and entry.role then existing.role = entry.role end
    if not existing.model and entry.model then existing.model = entry.model end
    if not existing.type_name and entry.type_name then existing.type_name = entry.type_name end
    if not existing.log_path and entry.log_path then existing.log_path = entry.log_path end
    if entry.status then existing.status = entry.status end
    if entry.summary then existing.summary = entry.summary end
  else
    entries[#entries + 1] = entry
    seen[entry.id] = #entries
    if entry.call_id then seen[entry.call_id] = #entries end
  end
end

local function get_saved_entries(prof, opts)
  local chat_id = opts.chat_id
  local rev = opts.rev
  local engine = opts.engine or ""
  local is_busy = opts.turn ~= nil and opts.turn.busy == true
  local cached = chat_id ~= nil and saved_cache[chat_id] or nil
  if cached and cached.rev == rev and cached.engine == engine and cached.busy == is_busy then
    cached.seq = next_seq()
    return cached.entries
  end
  local saved_items = opts.items or (opts.load_items and opts.load_items()) or {}
  local parsed, pseen = {}, {}
  for _, it in ipairs(saved_items) do
    if it.role == "tool" then
      local st = it.status or (it.result == nil and not is_busy and "error" or nil)
      merge_entry(parsed, pseen, prof.parse_subagent_call(it.name, it.args, it.result, it.id, st))
    end
  end
  if chat_id ~= nil then
    saved_cache[chat_id] = {
      rev = rev,
      engine = engine,
      busy = is_busy,
      entries = parsed,
      seq = next_seq(),
    }
    prune_cache(saved_cache, MAX_SAVED_CACHE)
  end
  return parsed
end

local function get_discovered_entries(prof, opts)
  local ext_sid = opts.ext_session_id
  if not ext_sid or ext_sid == "" or type(prof.discover_subagents) ~= "function" then
    return nil
  end
  local engine = opts.engine or ""
  local rev = opts.rev
  local discover_opts = opts.discover_opts
  local scope = discover_opts and discover_opts.allowed_root or ""
  local key = engine .. "\0" .. ext_sid .. "\0" .. scope
  local now_ms = opts.now_fn and opts.now_fn() or core.hrtime()
  local ttl_ms = opts.discover_ttl_ms or DISCOVER_TTL_MS
  local cached = discover_cache[key]
  if cached and cached.rev == rev and (now_ms - cached.at) < ttl_ms then
    cached.seq = next_seq()
    return cached.entries
  end
  local ok, discovered = pcall(prof.discover_subagents, ext_sid, discover_opts)
  if not ok or type(discovered) ~= "table" then return nil end
  discover_cache[key] = {
    at = now_ms,
    rev = rev,
    entries = discovered,
    seq = next_seq(),
  }
  track_key(chat_discover_keys, opts.chat_id, key)
  prune_cache(discover_cache, MAX_DISCOVER_CACHE)
  return discovered
end

local function read_cached_subagent(prof, entry, opts)
  local read_opts = opts.read_opts
  local log_path = entry.log_path
  if type(log_path) ~= "string" or log_path == "" then
    local ok, info = pcall(prof.read_subagent, entry, read_opts)
    return ok and type(info) == "table" and info or nil
  end
  local engine = opts.engine or ""
  local scope = read_opts and read_opts.allowed_root or ""
  local key = engine .. "\0" .. (entry.id or "") .. "\0" .. log_path .. "\0" .. scope
  local real_path = core.realpath(log_path)
  local st = real_path and core.stat(real_path) or nil
  if real_path and st and st.type == "file" then
    local cached = read_cache[key]
    if cached and cached.real_path == real_path and cached.mtime == st.mtime and cached.size == st.size
      and same_meta(cached.meta, entry) then
      cached.seq = next_seq()
      return copy_info(cached.info)
    end
    local ok, info = pcall(prof.read_subagent, entry, read_opts)
    if not ok or type(info) ~= "table" then
      read_cache[key] = nil
      return nil
    end
    read_cache[key] = {
      real_path = real_path,
      mtime = st.mtime,
      size = st.size,
      meta = copy_meta(entry),
      info = copy_info(info),
      seq = next_seq(),
    }
    track_key(chat_read_keys, opts.chat_id, key)
    prune_cache(read_cache, MAX_READ_CACHE)
    return info
  end
  read_cache[key] = nil
  local ok, info = pcall(prof.read_subagent, entry, read_opts)
  return ok and type(info) == "table" and info or nil
end

function M.collect(opts)
  local t = opts.turn
  local prof = opts.profile or (opts.engine and worker.profile(opts.engine))
  local subagents, subagents_by_id = {}, {}
  if prof and type(prof.read_subagent) == "function"
    and (type(prof.parse_subagent_call) == "function" or type(prof.discover_subagents) == "function") then
    local entries, seen = {}, {}
    if type(prof.parse_subagent_call) == "function" then
      for _, e in ipairs(get_saved_entries(prof, opts)) do
        merge_entry(entries, seen, copy_entry(e))
      end
      if t and t.busy and type(t.live_tools) == "table" then
        for _, tl in ipairs(t.live_tools) do
          merge_entry(entries, seen, prof.parse_subagent_call(tl.name, tl.args, tl.result, tl.id, tl.status))
        end
      end
    end
    local discovered = get_discovered_entries(prof, opts)
    if discovered then
      for _, entry in ipairs(discovered) do
        merge_entry(entries, seen, copy_entry(entry))
      end
    end
    for _, entry in ipairs(entries) do
      local info = read_cached_subagent(prof, entry, opts)
      if info then
        subagents[#subagents + 1] = info
        if info.id then subagents_by_id[info.id] = info end
        if info.call_id then subagents_by_id[info.call_id] = info end
      end
    end
  end
  if t and t.busy and type(t.live_subagents) == "table" then
    for _, lsa in ipairs(t.live_subagents) do
      if type(lsa) == "table" and lsa.id then
        local existing = subagents_by_id[lsa.id] or (lsa.subagent_id and subagents_by_id[lsa.subagent_id])
        if existing then
          if type(lsa.model) == "string" and lsa.model ~= "" then existing.model = lsa.model end
          if (lsa.steps or 0) > 0 then existing.steps = lsa.steps end
          if type(lsa.actions) == "table" and #lsa.actions > 0 then
            existing.actions = copy_actions(lsa.actions)
          end
          if (lsa.tokens_in or 0) > 0 then existing.tokens_in = lsa.tokens_in end
          if (lsa.tokens_out or 0) > 0 then existing.tokens_out = lsa.tokens_out end
          if type(lsa.last_action) == "string" and lsa.last_action ~= "" then existing.last_action = lsa.last_action end
          if type(lsa.summary) == "string" and lsa.summary ~= "" and not existing.summary then existing.summary = lsa.summary end
          if lsa.status and lsa.status ~= "running" then existing.status = lsa.status end
        else
          local copy = {
            id = lsa.id,
            role = lsa.role,
            model = lsa.model,
            status = lsa.status or "running",
            steps = lsa.steps or 0,
            tokens_in = lsa.tokens_in or 0,
            tokens_out = lsa.tokens_out or 0,
            last_action = lsa.last_action,
            actions = copy_actions(lsa.actions or {}),
            summary = lsa.summary,
          }
          subagents[#subagents + 1] = copy
          subagents_by_id[copy.id] = copy
        end
      end
    end
  end
  if #subagents > 0 then return core.json_array(subagents) end
  return nil
end

function M.forget(chat_id)
  if chat_id == nil then return end
  saved_cache[chat_id] = nil
  local dkeys = chat_discover_keys[chat_id]
  if dkeys then
    for k in pairs(dkeys) do discover_cache[k] = nil end
    chat_discover_keys[chat_id] = nil
  end
  local rkeys = chat_read_keys[chat_id]
  if rkeys then
    for k in pairs(rkeys) do read_cache[k] = nil end
    chat_read_keys[chat_id] = nil
  end
end

function M.clear_cache()
  saved_cache = {}
  discover_cache = {}
  read_cache = {}
  chat_discover_keys = {}
  chat_read_keys = {}
end

return M
