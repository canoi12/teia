-- Usage and quota tracking: local database stats and modular per-agent / per-provider quota probes.
local config = require("mico.config")
local core = require("mico.core")
local future = require("mico.future")
local store = require("mico.store")
local util = require("mico.util")
local worker = require("mico.worker")

local M = {}

local TTL_MS = 180000 -- 3 minutes
M.WINDOWS = {
  ["5h"] = 5 * 3600 * 1000,
  ["24h"] = 24 * 3600 * 1000,
  ["7d"] = 7 * 24 * 3600 * 1000,
  ["all"] = 0,
}

local function by_kind_name(a, b)
  if a.kind ~= b.kind then return a.kind < b.kind end
  return a.name < b.name
end

local function collect_probes(opts)
  local probes = {}
  for _, a in ipairs(worker.available()) do
    local p = worker.profile(a.name)
    if p and type(p.usage) == "function" then
      probes[#probes + 1] = {
        kind = "agent",
        name = a.name,
        fn = function() return p.usage(opts or {}) end,
      }
    end
  end
  for _, p in ipairs(config.providers()) do
    if p.ready then
      local ok, prov = pcall(config.provider, p.name)
      if ok and prov and type(prov.usage) == "function" then
        probes[#probes + 1] = {
          kind = "provider",
          name = p.name,
          fn = function() return prov.usage(prov, opts or {}) end,
        }
      end
    end
  end
  return probes
end

local function normalize_item(probe, ok, res, err)
  local item = {
    id = probe.kind .. ":" .. probe.name,
    kind = probe.kind,
    name = probe.name,
    label = probe.name,
    windows = core.json_array(),
    metrics = core.json_array(),
  }
  if not ok then
    item.error = util.utf8(util.oneline(tostring(res), 200))
    return item
  end
  if type(res) ~= "table" then
    item.error = util.utf8(util.oneline(tostring(err or "unavailable"), 200))
    return item
  end
  if type(res.label) == "string" and res.label ~= "" then item.label = util.utf8(res.label) end
  if type(res.plan) == "string" and res.plan ~= "" then item.plan = util.utf8(res.plan) end
  if type(res.note) == "string" and res.note ~= "" then item.note = util.utf8(res.note) end
  if type(res.windows) == "table" then
    for _, w in ipairs(res.windows) do
      local pct = type(w) == "table" and tonumber(w.used_pct)
      if pct then
        local win = {
          label = util.utf8(tostring(w.label or "Window")),
          used_pct = math.min(100, math.max(0, pct)),
        }
        if type(w.resets_at) == "string" or type(w.resets_at) == "number" then
          win.resets_at = w.resets_at
        end
        item.windows[#item.windows + 1] = win
      end
    end
  end
  if type(res.metrics) == "table" then
    for _, m in ipairs(res.metrics) do
      if type(m) == "table" and m.label ~= nil and m.value ~= nil then
        item.metrics[#item.metrics + 1] = {
          label = util.utf8(tostring(m.label)),
          value = util.utf8(tostring(m.value)),
        }
      end
    end
  end
  return item
end

function M.local_stats(window)
  window = window or "24h"
  local span = M.WINDOWS[window]
  if span == nil then
    error(("invalid usage window: %s (expected 5h, 24h, 7d, or all)"):format(tostring(window)), 0)
  end
  local since = span > 0 and (core.now() - span) or 0
  local agent_rows = store.query([[SELECT agent,
    count(*) AS tasks,
    sum(CASE WHEN status='succeeded' THEN 1 ELSE 0 END) AS succeeded,
    sum(CASE WHEN status='failed' THEN 1 ELSE 0 END) AS failed,
    sum(ifnull(tokens_in, 0)) AS tokens_in,
    sum(ifnull(tokens_out, 0)) AS tokens_out,
    sum(ifnull(cost_usd, 0)) AS cost_usd,
    sum(CASE WHEN started_at IS NOT NULL AND ended_at IS NOT NULL THEN ended_at - started_at ELSE 0 END) AS duration_ms
    FROM tasks WHERE created_at >= ? GROUP BY agent ORDER BY tasks DESC, agent ASC]], since)
  local agents = core.json_array()
  local totals = {
    tasks = 0, succeeded = 0, failed = 0,
    tokens_in = 0, tokens_out = 0, cost_usd = 0, duration_ms = 0,
    chats = 0, chat_tokens_in = 0, chat_tokens_out = 0, chat_tokens_cached = 0,
  }
  for _, r in ipairs(agent_rows) do
    local row = {
      agent = util.utf8(tostring(r.agent)),
      tasks = r.tasks or 0,
      succeeded = r.succeeded or 0,
      failed = r.failed or 0,
      tokens_in = r.tokens_in or 0,
      tokens_out = r.tokens_out or 0,
      cost_usd = r.cost_usd or 0,
      duration_ms = r.duration_ms or 0,
    }
    agents[#agents + 1] = row
    totals.tasks = totals.tasks + row.tasks
    totals.succeeded = totals.succeeded + row.succeeded
    totals.failed = totals.failed + row.failed
    totals.tokens_in = totals.tokens_in + row.tokens_in
    totals.tokens_out = totals.tokens_out + row.tokens_out
    totals.cost_usd = totals.cost_usd + row.cost_usd
    totals.duration_ms = totals.duration_ms + row.duration_ms
  end

  local chat_rows = store.query([[SELECT ifnull(model, '(default)') AS model,
    count(*) AS chats,
    sum(ifnull(tokens_in, 0)) AS tokens_in,
    sum(ifnull(tokens_out, 0)) AS tokens_out,
    sum(ifnull(tokens_cached, 0)) AS tokens_cached
    FROM chats WHERE created_at >= ? AND tokens_in IS NOT NULL GROUP BY model ORDER BY tokens_in DESC, model ASC]], since)
  local chats = core.json_array()
  for _, r in ipairs(chat_rows) do
    local row = {
      model = util.utf8(tostring(r.model)),
      chats = r.chats or 0,
      tokens_in = r.tokens_in or 0,
      tokens_out = r.tokens_out or 0,
      tokens_cached = r.tokens_cached or 0,
    }
    chats[#chats + 1] = row
    totals.chats = totals.chats + row.chats
    totals.chat_tokens_in = totals.chat_tokens_in + row.tokens_in
    totals.chat_tokens_out = totals.chat_tokens_out + row.tokens_out
    totals.chat_tokens_cached = totals.chat_tokens_cached + row.tokens_cached
  end

  return { window = window, agents = agents, chats = chats, totals = totals }
end

local cached_items, pending, fetched_hr, updated_at = core.json_array(), 0, nil, nil

function M.clear_cache()
  cached_items, pending, fetched_hr, updated_at = core.json_array(), 0, nil, nil
end

-- Non-blocking cache for `mico ui`: never calls wait_done() from HTTP handlers.
function M.quotas(refresh)
  local stale = not fetched_hr or (core.hrtime() - fetched_hr >= TTL_MS)
  if (refresh or stale) and pending == 0 then
    local probes = collect_probes()
    fetched_hr = core.hrtime()
    if #probes == 0 then
      cached_items = core.json_array()
      updated_at = core.now()
    else
      local next_items = core.json_array()
      if not updated_at then cached_items = next_items end
      pending = #probes
      for _, probe in ipairs(probes) do
        future.go(probe.fn):on_done(function(f)
          next_items[#next_items + 1] = normalize_item(probe, f.value[1], f.value[2], f.value[3])
          pending = pending - 1
          if pending == 0 then
            table.sort(next_items, by_kind_name)
            cached_items = next_items
            updated_at = core.now()
          end
        end)
      end
    end
  end
  return { items = cached_items, loading = pending > 0, updated_at = updated_at }
end

-- Blocking parallel probe runner for `mico usage` (must run inside future.go).
function M.quotas_sync(opts)
  local probes = collect_probes(opts)
  local futures = {}
  for i, probe in ipairs(probes) do
    futures[i] = future.go(probe.fn)
  end
  local items = core.json_array()
  for i, f in ipairs(futures) do
    f:wait_done()
    items[#items + 1] = normalize_item(probes[i], f.value[1], f.value[2], f.value[3])
  end
  table.sort(items, by_kind_name)
  return { items = items, loading = false, updated_at = core.now() }
end

local function parse_iso_ms(s)
  local y, mo, d, h, mi, se, tz = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)[^Z+-]*(.*)$")
  if not y then return nil end
  local off = 0
  if tz ~= "" and tz ~= "Z" and tz ~= "z" then
    local sign, th, tm = tz:match("^([+-])(%d%d):?(%d%d)$")
    if not sign then return nil end
    off = (tonumber(th) * 3600 + tonumber(tm) * 60) * (sign == "-" and -1 or 1)
  end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  if mo <= 2 then y = y - 1 end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return (days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(se) - off) * 1000
end

function M.format_reset(resets_at, now_ms)
  if resets_at == nil then return "" end
  local target = type(resets_at) == "number" and resets_at or (type(resets_at) == "string" and parse_iso_ms(resets_at))
  if not target then return util.printable(tostring(resets_at)) end
  local diff_s = math.floor((target - (now_ms or core.now())) / 1000)
  if diff_s <= 60 then return "resets soon" end
  local days = math.floor(diff_s / 86400)
  local hours = math.floor((diff_s % 86400) / 3600)
  local mins = math.floor((diff_s % 3600) / 60)
  if days > 0 then return ("resets in %dd %dh"):format(days, hours) end
  if hours > 0 then return ("resets in %dh %dm"):format(hours, mins) end
  return ("resets in %dm"):format(mins)
end

local function bar(pct, width)
  width = width or 10
  local filled = math.floor(pct / 100 * width + 0.5)
  if filled < 0 then filled = 0 elseif filled > width then filled = width end
  return ("█"):rep(filled) .. ("░"):rep(width - filled)
end

function M.print_report(quotas, loc)
  local now_ms = core.now()
  if #quotas.items > 0 then
    print("Quotas & Limits:")
    for _, item in ipairs(quotas.items) do
      local title = util.printable(item.label or item.name)
      if item.plan then title = title .. " (" .. util.printable(item.plan) .. ")" end
      print("  " .. title)
      if item.error then
        print("    unavailable: " .. util.printable(item.error))
      end
      for _, w in ipairs(item.windows) do
        local pct = math.floor(w.used_pct + 0.5)
        local rst = M.format_reset(w.resets_at, now_ms)
        print(("    %-12s [%s] %3d%%%s"):format(util.printable(w.label), bar(w.used_pct, 10), pct,
          rst ~= "" and ("  " .. rst) or ""))
      end
      for _, m in ipairs(item.metrics) do
        print(("    %-12s %s"):format(util.printable(m.label), util.printable(m.value)))
      end
      if item.note then
        print("    " .. util.printable(item.note))
      end
    end
  end

  print(("\nLocal usage (%s):"):format(loc.window))
  if #loc.agents == 0 and #loc.chats == 0 then
    print("  (no usage recorded)")
    return
  end
  if #loc.agents > 0 then
    print(("  %-12s %6s %10s %10s %10s"):format("agent", "tasks", "tokens_in", "tokens_out", "cost"))
    for _, a in ipairs(loc.agents) do
      print(("  %-12s %6d %10s %10s %10s"):format(
        util.printable(a.agent), a.tasks,
        util.fmt_tokens(a.tokens_in), util.fmt_tokens(a.tokens_out),
        a.cost_usd > 0 and ("$%.4f"):format(a.cost_usd) or "-"))
    end
    if #loc.agents > 1 then
      local t = loc.totals
      print(("  %-12s %6d %10s %10s %10s"):format(
        "total", t.tasks,
        util.fmt_tokens(t.tokens_in), util.fmt_tokens(t.tokens_out),
        t.cost_usd > 0 and ("$%.4f"):format(t.cost_usd) or "-"))
    end
  end
  if #loc.chats > 0 then
    print(("\nChats (%s):"):format(loc.window))
    print(("  %-28s %6s %10s %10s %10s"):format("model", "chats", "tokens_in", "tokens_out", "cached"))
    for _, c in ipairs(loc.chats) do
      print(("  %-28s %6d %10s %10s %10s"):format(
        util.oneline(c.model, 28), c.chats,
        util.fmt_tokens(c.tokens_in), util.fmt_tokens(c.tokens_out), util.fmt_tokens(c.tokens_cached)))
    end
  end
end

return M
