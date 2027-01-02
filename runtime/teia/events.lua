-- Conversation-level registry for background worker notices and shared result formatting.
-- Event shapes delivered to listeners:
--   { kind = "task", id = <task id>, status = <status>, agent = <agent>, text = <one-line notice> }
--   { kind = "notice", text = <text> } -- UI-only notice (on_ask, quiet worker); never starts a turn
local util = require("teia.util")

local M = {}
local MAX_TEXT = 8000
local listeners = {}

-- Registers fn(ev) for chat_id and returns an idempotent unsubscribe function.
function M.watch(chat_id, fn)
  assert(chat_id ~= nil, "chat_id required")
  assert(type(fn) == "function", "listener must be a function")
  local list = listeners[chat_id]
  if not list then
    list = {}
    listeners[chat_id] = list
  end
  local entry = { fn = fn }
  list[#list + 1] = entry
  local removed = false
  return function()
    if removed then return end
    removed = true
    local cur = listeners[chat_id]
    if not cur then return end
    for i = #cur, 1, -1 do
      if cur[i] == entry then
        table.remove(cur, i)
        break
      end
    end
    if #cur == 0 then listeners[chat_id] = nil end
  end
end

function M.listening(chat_id)
  return chat_id ~= nil and listeners[chat_id] ~= nil and #listeners[chat_id] > 0
end

function M.notify(chat_id, ev)
  if chat_id == nil then return false end
  local list = listeners[chat_id]
  if not list or #list == 0 then return false end
  local snap = {}
  for i = 1, #list do snap[i] = list[i].fn end
  -- One broken listener must not stop the others, nor the worker completion that reports it.
  for i = 1, #snap do pcall(snap[i], ev) end
  -- True when at least one listener was called, whether it failed or not.
  return true
end

-- note: what to know about its effort.
function M.describe(r, max, note)
  local head = ("task #%d (%s): %s in %.0fs"):format(r.id, r.agent, r.status, r.duration or 0)
  if r.error then head = head .. "\nerror: " .. r.error end
  if note then head = head .. "\nnote: " .. note end
  if r.changes then head = head .. "\nchanges in the repository meanwhile: " .. r.changes end
  if r.stderr and not r.ok then head = head .. "\nstderr: " .. util.cut(r.stderr, 1500) end
  local text, was_cut = util.cut(r.text or "", max)
  if was_cut then text = text .. ("\n[cut; use read_task with id=%d and offset=%d]"):format(r.id, #text) end
  return head .. (text ~= "" and "\n\n" .. text or "")
end

-- Formats a list of { r = <worker result>, note = <optional effort note> } with equal shares when needed.
function M.format(list, max)
  if #list == 0 then return "" end
  local total = 0
  for _, item in ipairs(list) do
    total = total + math.min(#(item.r.text or ""), MAX_TEXT)
  end
  local share = total <= max and MAX_TEXT or math.min(MAX_TEXT, math.max(300, math.floor(max / #list) - 300))
  local out = {}
  for i, item in ipairs(list) do
    out[i] = M.describe(item.r, share, item.note)
  end
  return table.concat(out, "\n\n---\n\n")
end

-- Converts DB rows of `tasks` into the list shape expected by M.format.
function M.from_rows(rows)
  local list = {}
  for i, row in ipairs(rows) do
    local dur = (row.started_at and row.ended_at) and math.max(0, (row.ended_at - row.started_at) / 1000) or 0
    list[i] = {
      r = {
        id = row.id,
        agent = row.agent,
        model = row.model,
        mode = row.mode,
        status = row.status,
        ok = row.status == "succeeded",
        duration = dur,
        text = row.text,
        error = row.error,
        changes = row.changes,
      },
    }
  end
  return list
end

return M
