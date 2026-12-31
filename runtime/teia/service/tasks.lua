-- The workers, as the editor shows them: those on the canvas, what waits for the user, one in detail.
local closing = require("teia.service.closing")
local core = require("teia.core")
local store = require("teia.store")
local util = require("teia.util")
local webchat = require("teia.service.webchat")
local worker = require("teia.worker")

local MAX_TASKS, MAX_EVENTS = 100, 40
local MAX_SUMMARY, MAX_TEXT, MAX_LINE = 300, 20000, 500
local COLUMNS = "id, agent, cwd, model, mode, acp, status, session_id, cost_usd, cost_estimated, tokens_in, tokens_out, tokens_cached, context_used, context_size, effort, requests, waited_ms, created_at, started_at, ended_at, chat_id, changes, closed"
local MAX_OPEN, MAX_CLOSED = 50, 200

local M = {}

local function clean(row)
  for k, v in pairs(row) do
    if type(v) == "string" then row[k] = util.utf8(v) end
  end
  if row.acp ~= nil then row.acp = row.acp == 1 end
  return row
end

-- which: SQL for the ids of the tasks, about ids. Gives them for the page, with what each one asks.
local function tasks_for_page(which, ids, proj_list)
  -- A task belongs to the project of its conversation, even when it works in a subdirectory or worktree.
  local rows = store.query("SELECT " .. COLUMNS .. [[, substr(prompt, 1, ?) AS prompt, (SELECT p.id FROM projects p
      WHERE p.path = ifnull((SELECT c.cwd FROM chats c WHERE c.id = tasks.chat_id), tasks.cwd)) AS project,
      ifnull((SELECT c.cwd FROM chats c WHERE c.id = tasks.chat_id), tasks.cwd) AS owner_cwd,
      (SELECT c.workspace_id FROM chats c WHERE c.id = tasks.chat_id) AS workspace, (SELECT c.bot_id FROM chats c WHERE c.id = tasks.chat_id) AS bot,
      substr(error, 1, 200) AS error,
      CASE status WHEN 'running' THEN ifnull((SELECT at FROM events WHERE task_id = tasks.id ORDER BY id DESC LIMIT 1), started_at) END AS heard_at
    FROM tasks WHERE id IN (]] .. which .. [[)
    ORDER BY status IN ('queued', 'running') DESC, id DESC LIMIT ?]],
    MAX_SUMMARY, core.json_encode(ids), MAX_TASKS)
  table.sort(rows, function(a, b) return a.id > b.id end) -- the limit never leaves out one that works
  local tasks, now = core.json_array(), core.now()
  for i = #rows, 1, -1 do
    local t, w = clean(rows[i]), worker.live[rows[i].id]
    if not t.project and t.owner_cwd then t.project = webchat.project_for_cwd(t.owner_cwd, proj_list) end
    t.owner_cwd = nil
    local limit = worker.QUIET
    if w then limit = w.opts.quiet end
    if w then
      -- A live worker knows its own silence: subagent progress counts as activity.
      local silence = w:silence()
      if silence and limit and silence >= limit then t.quiet = silence * 1000 end
    elseif t.heard_at and limit and now - t.heard_at >= limit * 1000 then
      t.quiet = now - t.heard_at
    end
    t.heard_at = nil
    local q = w and w.questions[1]
    if q then
      t.quiet = nil
      t.ask = { id = q.id, question = q.text, at = q.at, limit = q.limit, more = #w.questions - 1 }
    end
    tasks[#tasks + 1] = t
  end
  return tasks, now
end

-- What waits for the user, for a page that nobody is looking at. It must not call closing.sweep: that
-- page may have a worker open, and does not say so.
function M.inbox()
  store.reap()
  local asking = core.json_array()
  for id, w in pairs(worker.live) do
    if w.questions[1] then asking[#asking + 1] = id end
  end
  local tasks, now = tasks_for_page([[SELECT id FROM tasks WHERE closed IS NULL AND status NOT IN ('queued', 'running', 'succeeded', 'cancelled')
    UNION SELECT value FROM json_each(?)]], asking, store.projects())
  return { now = now, tasks = tasks, active = webchat.active() }
end

-- list: the ids of the tasks that the page has open, separated by commas. It gets those even if closed.
function M.state(list)
  store.reap()
  local open, ids = {}, core.json_array()
  for id in (list or ""):gmatch("%d+") do
    id = tonumber(id)
    if #ids < MAX_OPEN and id < 2 ^ 53 and not open[id] then open[id] = true; ids[#ids + 1] = id end
  end
  local closes_at = closing.sweep(open)
  local proj_list = store.projects()
  local tasks, now = tasks_for_page([[SELECT id FROM tasks WHERE closed IS NULL UNION SELECT id FROM tasks WHERE closed = 0
      UNION SELECT value FROM json_each(?)]], ids, proj_list)
  for _, t in ipairs(tasks) do t.closes_at = closes_at(t) end
  local closed = core.json_array()
  for _, c in ipairs(store.closed_counts()) do
    closed[#closed + 1] = clean({ chat_id = c.chat_id, cwd = c.dir, n = c.n,
      project = c.dir and webchat.project_for_cwd(c.dir, proj_list) or nil })
  end
  return { now = now, tasks = tasks, closed = closed }
end

-- Closed tasks of a conversation, or those that no conversation started in a directory.
function M.closed(q)
  local chat = tonumber(q.chat)
  if not chat and not q.cwd then util.raise(400, "chat or cwd is required") end
  local rows = store.query("SELECT " .. COLUMNS .. ", substr(prompt, 1, ?) AS prompt FROM tasks WHERE closed = 1 AND "
    .. (chat and "chat_id = ?" or "chat_id IS NULL AND cwd = ?") .. " ORDER BY id DESC LIMIT ?",
    MAX_SUMMARY, chat or q.cwd, MAX_CLOSED)
  local out = core.json_array()
  for i, t in ipairs(rows) do out[i] = clean(t) end
  return { tasks = out }
end

-- Deletes every closed task of one owner: {chat = id}, or {cwds = {dir, ...}} for those without a conversation.
function M.remove_closed(b)
  local key, value
  if type(b) == "table" then
    key, value = next(b)
    if key ~= nil and next(b, key) ~= nil then key = nil end
  end
  local where, arg
  if key == "chat" and type(value) == "number" then
    where, arg = "chat_id = ?", value
  elseif key == "cwds" and type(value) == "table" and #value > 0 then
    -- JSON null is a truthy sentinel, and it would bind as SQL NULL: check the type of each one.
    for _, cwd in ipairs(value) do
      if type(cwd) ~= "string" or not cwd:match("%S") then util.raise(400, "cwds must be non-blank strings") end
    end
    where, arg = "chat_id IS NULL AND cwd IN (SELECT value FROM json_each(?))", core.json_encode(value)
  else
    util.raise(400, "give either chat (a number) or cwds (a non-empty list)")
  end
  local ids, skipped = core.json_array(), 0
  for _, t in ipairs(store.query("SELECT id, status FROM tasks WHERE closed = 1 AND " .. where, arg)) do
    -- A closed one may still work, or be computing its diff: it stays.
    if t.status == "queued" or t.status == "running" or worker.live[t.id] then
      skipped = skipped + 1
    else
      ids[#ids + 1] = t.id
    end
  end
  store.delete_tasks(ids)
  for _, id in ipairs(ids) do worker.forget(id) end
  return { deleted = ids, skipped = skipped }
end

function M.view(id)
  local t = store.query("SELECT " .. COLUMNS .. [[, substr(prompt, 1, ?) AS prompt,
    substr(text, 1, ?) AS text, substr(error, 1, ?) AS error, diff FROM tasks WHERE id = ?]],
    MAX_TEXT, MAX_TEXT, MAX_TEXT, id)[1]
  if not t then return nil end
  local rows = store.query("SELECT stream, substr(line, 1, ?) AS line FROM events WHERE task_id = ? ORDER BY id DESC LIMIT ?",
    MAX_LINE, id, MAX_EVENTS)
  local events = core.json_array()
  for i = #rows, 1, -1 do events[#events + 1] = clean(rows[i]) end
  local act = worker.activity(id)
  if not act and t.agent then
    local ev_rows = store.query("SELECT line FROM events WHERE task_id = ? AND stream = 'stdout' ORDER BY id ASC LIMIT 2000", id)
    if #ev_rows > 0 then
      local lines = {}
      for i = 1, #ev_rows do lines[i] = ev_rows[i].line end
      act = worker.replay_activity(t.agent, lines)
    end
  end
  local activity = core.json_array()
  for _, ev in ipairs(act or {}) do
    activity[#activity + 1] = clean({
      at = ev.at, started_at = ev.started_at, id = ev.id, kind = ev.kind, title = ev.title,
      detail = ev.detail, input = ev.input, output = ev.output, status = ev.status,
    })
  end
  if t.status == "running" then
    local lc, ld = worker.live_diff(id)
    if lc then t.changes = lc end
    if ld then t.diff = ld; t.live_diff = true end
  end
  clean(t).events = events
  t.activity = activity
  return t
end

return M
