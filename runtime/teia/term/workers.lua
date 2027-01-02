-- Live and persisted worker formatting for the terminal UI.
local core = require("teia.core")
local store = require("teia.store")
local util = require("teia.util")
local width = require("teia.term.width")
local worker = require("teia.worker")

local M = {}

local function pad(s, target)
  local w = width.width(s)
  if w >= target then return s end
  return s .. string.rep(" ", target - w)
end

local function format_last(list)
  if type(list) ~= "table" or #list == 0 then return nil end
  local entry = list[#list]
  if type(entry) ~= "table" then return nil end
  local title = entry.title or entry.kind or "tool"
  local extra = (type(entry.detail) == "string" and entry.detail ~= "" and entry.detail)
    or (type(entry.input) == "string" and entry.input ~= "" and entry.input)
    or nil
  local raw = extra and (title .. " " .. extra) or title
  local out = util.oneline(raw, 60)
  return out ~= "" and out or nil
end

function M.live(snapshot, activity_fn, now)
  if type(snapshot) ~= "table" then return {} end
  now = now or core.hrtime()
  local ids = {}
  for id in pairs(snapshot) do
    ids[#ids + 1] = id
  end
  table.sort(ids, function(a, b)
    if type(a) == type(b) and (type(a) == "number" or type(a) == "string") then
      return a < b
    end
    return tostring(a) < tostring(b)
  end)
  local out = {}
  for _, id in ipairs(ids) do
    local w = snapshot[id]
    local opts = w.opts or {}
    local model = w.seen_model or opts.model
    local elapsed_s = w.started and math.max(0, (now - w.started) / 1000) or nil
    local last = type(activity_fn) == "function" and format_last(activity_fn(id)) or nil
    out[#out + 1] = {
      id = id,
      agent = w.agent,
      model = model,
      mode = opts.mode,
      status = w.status,
      elapsed_s = elapsed_s,
      last = last,
    }
  end
  return out
end

function M.live_list(now)
  return M.live(worker.live, worker.activity, now)
end

function M.recent(limit, opts)
  opts = opts or {}
  limit = math.max(1, math.min(50, math.floor(limit or 20)))
  local sql = "SELECT id, agent, model, mode, status, prompt, started_at, ended_at, chat_id FROM tasks"
  local args = {}
  if opts.chat_id then
    sql = sql .. " WHERE chat_id = ?"
    args[#args + 1] = opts.chat_id
  elseif opts.cwd then
    sql = sql .. " WHERE cwd = ?"
    args[#args + 1] = opts.cwd
  end
  sql = sql .. " ORDER BY id DESC LIMIT ?"
  args[#args + 1] = limit
  return store.query(sql, unpack(args))
end

function M.label(row, now)
  now = now or core.now()
  local st = util.printable(row.status or "unknown")
  local agent = util.printable(row.agent or "?")
  if row.model and row.model ~= "" then
    agent = agent .. "[" .. util.printable(row.model) .. "]"
  end
  local dur = row.started_at and ("%.1fs"):format(math.max(0, ((row.ended_at or now) - row.started_at) / 1000)) or "-"
  local prompt = util.printable(util.oneline(row.prompt or "", 60))
  local parts = { st, dur, agent }
  if prompt ~= "" then
    parts[#parts + 1] = '"' .. prompt .. '"'
  end
  return table.concat(parts, "  ")
end

function M.line(row, _is_utf, now)
  now = now or core.now()
  local mark = row.live and "* " or "  "
  local id_col = pad("#" .. tostring(row.id or ""), 5)
  local st_col = pad(util.printable(row.status or "unknown"), 12)
  local dur = row.started_at and ("%.1fs"):format(math.max(0, ((row.ended_at or now) - row.started_at) / 1000)) or "-"
  local dur_col = pad(dur, 7)
  local agent = util.printable(row.agent or "?")
  if row.model and row.model ~= "" then
    agent = agent .. "[" .. util.printable(row.model) .. "]"
  end
  local prompt = util.printable(util.oneline(row.prompt or "", 60))
  local tail = prompt ~= "" and (agent .. '  "' .. prompt .. '"') or agent
  return mark .. id_col .. "  " .. st_col .. "  " .. dur_col .. "  " .. tail
end

return M
