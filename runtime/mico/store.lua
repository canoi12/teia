-- Durable record of runs, tasks and events.
local core = require("mico.core")

local M = {}
local db, run_id

-- Only creates what is missing, so it also upgrades an old database.
local VERSION = 2
local SCHEMA = [[
CREATE TABLE IF NOT EXISTS runs (
  id INTEGER PRIMARY KEY, pid INTEGER NOT NULL, script TEXT, cwd TEXT,
  status TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER);
CREATE TABLE IF NOT EXISTS tasks (
  id INTEGER PRIMARY KEY, run_id INTEGER NOT NULL REFERENCES runs(id),
  agent TEXT NOT NULL, model TEXT, mode TEXT, cwd TEXT, prompt TEXT, status TEXT NOT NULL,
  text TEXT, error TEXT, session_id TEXT, exit_code INTEGER, cost_usd REAL,
  tokens_in INTEGER, tokens_out INTEGER,
  created_at INTEGER NOT NULL, started_at INTEGER, ended_at INTEGER);
CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY, task_id INTEGER NOT NULL REFERENCES tasks(id),
  at INTEGER NOT NULL, stream TEXT NOT NULL, line TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS tasks_run ON tasks(run_id);
CREATE INDEX IF NOT EXISTS events_task ON events(task_id);
CREATE TABLE IF NOT EXISTS chats (
  id INTEGER PRIMARY KEY, cwd TEXT NOT NULL, model TEXT, created_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY, chat_id INTEGER NOT NULL REFERENCES chats(id),
  at INTEGER NOT NULL, json TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS messages_chat ON messages(chat_id);
PRAGMA user_version = 2;
]]

local function default_path()
  local base = os.getenv("XDG_STATE_HOME")
  if not base or base == "" then
    base = assert(os.getenv("HOME"), "set HOME or MICO_DB") .. "/.local/state"
  end
  local dir = base .. "/mico"
  assert(core.mkdir(dir))
  return dir .. "/mico.db"
end

-- A dead mico (kill -9, power loss) leaves "running" tasks behind.
local function reap(h)
  for _, run in ipairs(h:query("SELECT id, pid FROM runs WHERE status = 'running'")) do
    if not core.alive(run.pid) then
      h:query("UPDATE tasks SET status = 'interrupted', ended_at = ? WHERE run_id = ? AND status IN ('queued','running')",
        core.now(), run.id)
      h:query("UPDATE runs SET status = 'interrupted', ended_at = ? WHERE id = ?", core.now(), run.id)
    end
  end
end

local function conn()
  if db then return db end
  local path = os.getenv("MICO_DB")
  if not path or path == "" then path = default_path() end
  local h = assert(core.db(path))
  h:query("PRAGMA journal_mode = WAL")
  h:exec("PRAGMA synchronous = NORMAL")
  local version = h:query("PRAGMA user_version")[1].user_version
  if version > VERSION then error("database created by a newer version of mico: " .. path, 0) end
  if version < VERSION then h:exec(SCHEMA) end
  db = h
  reap(db)
  return db
end

function M.query(sql, ...) return conn():query(sql, ...) end

-- Also for long-lived readers, which outlive the runs they are watching.
function M.reap() reap(conn()) end

function M.begin_run(script)
  conn():query("INSERT INTO runs (pid, script, cwd, status, started_at) VALUES (?, ?, ?, 'running', ?)",
    core.pid(), script, core.cwd(), core.now())
  run_id = db:last_id()
  return run_id
end

function M.end_run(status)
  if run_id then
    db:query("UPDATE runs SET status = ?, ended_at = ? WHERE id = ?", status, core.now(), run_id)
  end
end

function M.create_task(t)
  conn():query([[INSERT INTO tasks (run_id, agent, model, mode, cwd, prompt, status, created_at)
    VALUES (?, ?, ?, ?, ?, ?, 'queued', ?)]], run_id, t.agent, t.model, t.mode, t.cwd, t.prompt, core.now())
  return db:last_id()
end

function M.start_task(id)
  db:query("UPDATE tasks SET status = 'running', started_at = ? WHERE id = ?", core.now(), id)
end

function M.end_task(id, r)
  local usage = r.usage or {}
  db:query([[UPDATE tasks SET status = ?, text = ?, error = ?, session_id = ?, exit_code = ?,
    cost_usd = ?, tokens_in = ?, tokens_out = ?, ended_at = ? WHERE id = ?]],
    r.status, r.text, r.error, r.session_id, r.exit_code, r.cost_usd, usage.input, usage.output, core.now(), id)
end

function M.event(id, stream, line)
  db:query("INSERT INTO events (task_id, at, stream, line) VALUES (?, ?, ?, ?)", id, core.now(), stream, line)
end

function M.create_chat(cwd, model)
  conn():query("INSERT INTO chats (cwd, model, created_at) VALUES (?, ?, ?)", cwd, model, core.now())
  return db:last_id()
end

function M.last_chat(cwd)
  local row = conn():query([[SELECT id, model FROM chats c WHERE cwd = ?
    AND EXISTS (SELECT 1 FROM messages WHERE chat_id = c.id) ORDER BY id DESC LIMIT 1]], cwd)[1]
  if row then return row.id, row.model end
end

-- One conversation, only if it belongs to that directory.
function M.chat(id, cwd)
  return conn():query("SELECT id, model FROM chats WHERE id = ? AND cwd = ?", id, cwd)[1]
end

-- Latest conversations that have messages, with the first message of each.
function M.chats(cwd, limit)
  return conn():query([[SELECT * FROM (SELECT id, model,
      (SELECT json FROM messages WHERE chat_id = c.id ORDER BY id LIMIT 1) AS first,
      (SELECT max(id) FROM messages WHERE chat_id = c.id) AS last FROM chats c WHERE cwd = ?)
    WHERE last IS NOT NULL ORDER BY last DESC LIMIT ?]], cwd, limit)
end

-- Changes whenever a message is added or removed.
function M.chat_rev(id)
  local r = conn():query("SELECT count(*) AS n, max(id) AS last FROM messages WHERE chat_id = ?", id)[1]
  return ("%d-%d"):format(r.n, r.last or 0)
end

function M.last_messages(id, limit)
  return conn():query([[SELECT json FROM (SELECT id, json FROM messages WHERE chat_id = ?
    ORDER BY id DESC LIMIT ?) ORDER BY id]], id, limit)
end

function M.set_chat_model(id, model) conn():query("UPDATE chats SET model = ? WHERE id = ?", model, id) end

function M.messages(chat) return conn():query("SELECT json FROM messages WHERE chat_id = ? ORDER BY id", chat) end

function M.add_message(chat, json)
  conn():query("INSERT INTO messages (chat_id, at, json) VALUES (?, ?, ?)", chat, core.now(), json)
  return db:last_id()
end
function M.update_message(id, json) conn():query("UPDATE messages SET json = ? WHERE id = ?", json, id) end
function M.delete_message(id) conn():query("DELETE FROM messages WHERE id = ?", id) end

return M
