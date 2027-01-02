-- Durable record of runs, tasks and events.
local core = require("teia.core")
local util = require("teia.util")

local M = {}
local db, run_id

-- Only creates what is missing, so it also upgrades an old database; new columns go in upgrade().
-- tasks.delivered: NULL = sync task (or legacy row), 0 = background task not yet given to model, 1 = given (or discarded).
local VERSION = 30
local SCHEMA = [[
CREATE TABLE IF NOT EXISTS runs (
  id INTEGER PRIMARY KEY, pid INTEGER NOT NULL, script TEXT, cwd TEXT,
  status TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER);
CREATE TABLE IF NOT EXISTS tasks (
  id INTEGER PRIMARY KEY, run_id INTEGER NOT NULL REFERENCES runs(id),
  agent TEXT NOT NULL, model TEXT, mode TEXT, cwd TEXT, prompt TEXT, status TEXT NOT NULL,
  text TEXT, error TEXT, session_id TEXT, exit_code INTEGER, cost_usd REAL,
  tokens_in INTEGER, tokens_out INTEGER,
  tokens_cached INTEGER, -- part of tokens_in read from the cache; NULL when the agent does not tell
  cost_estimated REAL, -- by teia (prices.lua), only when the agent does not tell cost_usd
  context_used INTEGER, context_size INTEGER, -- after its last call to the model
  created_at INTEGER NOT NULL, started_at INTEGER, ended_at INTEGER,
  chat_id INTEGER REFERENCES chats(id), by_user INTEGER, changes TEXT, diff TEXT,
  effort TEXT, -- '' when teia chose none, NULL when it is not known
  acp INTEGER, -- 1 started over ACP, 0 CLI, NULL not specified or legacy
  requests INTEGER, -- answers of the model; NULL when the agent does not tell
  waited_ms INTEGER, -- part of its time spent waiting for the user
  -- off the canvas: 1 closed, 0 brought back by the user, NULL up to closing.lua
  closed INTEGER,
  delivered INTEGER);
CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY, task_id INTEGER NOT NULL REFERENCES tasks(id),
  at INTEGER NOT NULL, stream TEXT NOT NULL, line TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS tasks_run ON tasks(run_id);
CREATE INDEX IF NOT EXISTS events_task ON events(task_id);
CREATE TABLE IF NOT EXISTS chats (
  id INTEGER PRIMARY KEY, cwd TEXT NOT NULL, model TEXT, created_at INTEGER NOT NULL,
  workspace_id INTEGER REFERENCES workspaces(id), bot_id INTEGER,
  delegate_agent TEXT, delegate_model TEXT, tokens_in INTEGER, tokens_out INTEGER, tokens_cached INTEGER, context_size INTEGER,
  engine TEXT, ext_session_id TEXT, tool_groups TEXT, effort TEXT, policy TEXT, approval_mode TEXT, worker_level TEXT);
CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY, chat_id INTEGER NOT NULL REFERENCES chats(id),
  at INTEGER NOT NULL, json TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS messages_chat ON messages(chat_id);
CREATE TABLE IF NOT EXISTS images (
  id TEXT PRIMARY KEY, chat_id INTEGER, mime TEXT NOT NULL, data TEXT NOT NULL, created_at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS images_chat ON images(chat_id, created_at);
CREATE TABLE IF NOT EXISTS projects (
  id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS workspaces (
  id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, created_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS workspace_projects (
  workspace_id INTEGER NOT NULL REFERENCES workspaces(id), project_id INTEGER NOT NULL REFERENCES projects(id),
  PRIMARY KEY (workspace_id, project_id));
CREATE TABLE IF NOT EXISTS canvas (
  workspace_id INTEGER NOT NULL REFERENCES workspaces(id), key TEXT NOT NULL, json TEXT NOT NULL,
  PRIMARY KEY (workspace_id, key));
CREATE TABLE IF NOT EXISTS bots (
  id INTEGER PRIMARY KEY AUTOINCREMENT, workspace_id INTEGER REFERENCES workspaces(id),
  name TEXT NOT NULL, dir TEXT NOT NULL UNIQUE, model TEXT, color TEXT, avatar TEXT, style TEXT, policy TEXT, label TEXT, tool_groups TEXT, created_at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS bot_projects (
  bot_id INTEGER NOT NULL REFERENCES bots(id), project_id INTEGER NOT NULL REFERENCES projects(id),
  PRIMARY KEY (bot_id, project_id));
CREATE TABLE IF NOT EXISTS blocks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  workspace_id INTEGER NOT NULL REFERENCES workspaces(id),
  parent_key TEXT NOT NULL,
  kind TEXT NOT NULL,
  title TEXT NOT NULL,
  body TEXT,
  meta TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS blocks_workspace ON blocks(workspace_id);
CREATE TABLE IF NOT EXISTS workflow_runs ( -- see service/workflows.lua; code is what it ran, whatever the block says now
  id INTEGER PRIMARY KEY AUTOINCREMENT, block_id INTEGER NOT NULL, bot_id INTEGER NOT NULL, title TEXT NOT NULL, code TEXT NOT NULL,
  started_by TEXT NOT NULL, status TEXT NOT NULL, owner INTEGER REFERENCES runs(id), -- the teia that is running it
  value TEXT, output TEXT, error TEXT, started_at INTEGER NOT NULL, ended_at INTEGER);
CREATE INDEX IF NOT EXISTS workflow_runs_block ON workflow_runs(block_id);
CREATE INDEX IF NOT EXISTS workflow_runs_status ON workflow_runs(status);
CREATE TABLE IF NOT EXISTS workflow_steps (
  id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER NOT NULL REFERENCES workflow_runs(id), name TEXT NOT NULL,
  kind TEXT NOT NULL, status TEXT NOT NULL, effects INTEGER, -- 1: it started something that must not start twice by itself
  value TEXT, error TEXT, question TEXT, chat_id INTEGER, started_at INTEGER NOT NULL, ended_at INTEGER, UNIQUE (run_id, name));
CREATE TABLE IF NOT EXISTS workflow_state (block_id INTEGER PRIMARY KEY, memory TEXT, slot INTEGER); -- slot: the last time of its schedule
CREATE TABLE IF NOT EXISTS input_history (
  id INTEGER PRIMARY KEY AUTOINCREMENT, text TEXT NOT NULL, at INTEGER NOT NULL);
]]

local function upgrade(h)
  -- The rebuild of bots drops a referenced table; foreign keys stay off for the whole upgrade, as
  -- SQLite recommends, and are put back before the connection is used again.
  local fk = h:query("PRAGMA foreign_keys")[1].foreign_keys
  if fk == 1 then h:exec("PRAGMA foreign_keys = OFF") end
  h:exec("BEGIN IMMEDIATE") -- two teia instances may open an old database at the same time
  local version = h:query("PRAGMA user_version")[1].user_version
  if version < VERSION then
    h:exec(SCHEMA)
    if version > 0 and version < 3 then
      h:exec("ALTER TABLE tasks ADD COLUMN chat_id INTEGER REFERENCES chats(id)")
      h:exec("INSERT OR IGNORE INTO projects (path, created_at) SELECT cwd, min(created_at) FROM chats GROUP BY cwd ORDER BY 2")
    end
    h:exec("CREATE INDEX IF NOT EXISTS tasks_chat ON tasks(chat_id)")
    if version < 5 then
      if version > 0 then h:exec("ALTER TABLE chats ADD COLUMN workspace_id INTEGER REFERENCES workspaces(id)") end
      -- What was there before workspaces goes to the first one, but for projects taken off the canvas.
      h:query("INSERT INTO workspaces (name, created_at) VALUES ('main', ?)", core.now())
      if version == 4 then
        h:exec([[INSERT INTO workspace_projects SELECT 1, id FROM projects WHERE NOT EXISTS (SELECT 1 FROM layout
            WHERE key = 'project:' || projects.id AND json_extract(json, '$.hidden'));
          INSERT INTO canvas SELECT 1, key, json_remove(json, '$.hidden') FROM layout;
          DROP TABLE layout;]])
      else
        h:exec("INSERT INTO workspace_projects SELECT 1, id FROM projects")
      end
      h:exec([[UPDATE chats SET workspace_id = 1 WHERE cwd IN
        (SELECT path FROM projects JOIN workspace_projects ON project_id = projects.id)]])
    end
    if version > 0 and version < 6 then h:exec("ALTER TABLE chats ADD COLUMN bot_id INTEGER") end
    if version > 0 and version < 7 then
      h:exec("ALTER TABLE tasks ADD COLUMN by_user INTEGER; ALTER TABLE tasks ADD COLUMN changes TEXT; ALTER TABLE tasks ADD COLUMN diff TEXT")
    end
    if version > 0 and version < 8 then
      h:exec("ALTER TABLE chats ADD COLUMN delegate_agent TEXT; ALTER TABLE chats ADD COLUMN delegate_model TEXT; ALTER TABLE chats ADD COLUMN tokens_in INTEGER; ALTER TABLE chats ADD COLUMN tokens_out INTEGER")
    end
    if version > 0 and version < 9 then
      h:exec("ALTER TABLE chats ADD COLUMN tokens_cached INTEGER")
    end
    if version > 0 and version < 10 then
      h:exec("ALTER TABLE chats ADD COLUMN engine TEXT; ALTER TABLE chats ADD COLUMN ext_session_id TEXT")
    end
    if version > 0 and version < 11 then
      local has_color = false
      for _, col in ipairs(h:query("PRAGMA table_info(bots)")) do
        if col.name == "color" then has_color = true; break end
      end
      if not has_color then h:exec("ALTER TABLE bots ADD COLUMN color TEXT") end
    end
    if version > 0 and version < 12 then
      local has_avatar = false
      for _, col in ipairs(h:query("PRAGMA table_info(bots)")) do
        if col.name == "avatar" then has_avatar = true; break end
      end
      if not has_avatar then h:exec("ALTER TABLE bots ADD COLUMN avatar TEXT") end
    end
    if version > 0 and version < 13 then
      local has_style = false
      for _, col in ipairs(h:query("PRAGMA table_info(bots)")) do
        if col.name == "style" then has_style = true; break end
      end
      if not has_style then h:exec("ALTER TABLE bots ADD COLUMN style TEXT") end
    end
    if version > 0 and version < 15 then
      local has_tool_groups = false
      for _, col in ipairs(h:query("PRAGMA table_info(chats)")) do
        if col.name == "tool_groups" then has_tool_groups = true; break end
      end
      if not has_tool_groups then h:exec("ALTER TABLE chats ADD COLUMN tool_groups TEXT") end
    end
    if version > 0 and version < 16 then
      local has_closed = false
      for _, col in ipairs(h:query("PRAGMA table_info(tasks)")) do
        if col.name == "closed" then has_closed = true; break end
      end
      if not has_closed then h:exec("ALTER TABLE tasks ADD COLUMN closed INTEGER") end
    end
    if version > 0 and version < 17 then
      local has_size = false
      for _, col in ipairs(h:query("PRAGMA table_info(chats)")) do
        if col.name == "context_size" then has_size = true; break end
      end
      if not has_size then h:exec("ALTER TABLE chats ADD COLUMN context_size INTEGER") end
      -- For the other agents these held the sum of all the calls of a turn, not what is in the context.
      h:exec("UPDATE chats SET tokens_in = NULL, tokens_out = NULL, tokens_cached = NULL WHERE engine IS NOT NULL AND engine <> 'codex'")
    end
    if version > 0 and version < 18 then
      local has_effort = false
      for _, col in ipairs(h:query("PRAGMA table_info(chats)")) do
        if col.name == "effort" then has_effort = true; break end
      end
      if not has_effort then h:exec("ALTER TABLE chats ADD COLUMN effort TEXT") end
    end
    if version > 0 and version < 19 then
      local has_policy = false
      for _, col in ipairs(h:query("PRAGMA table_info(bots)")) do
        if col.name == "policy" then has_policy = true; break end
      end
      if not has_policy then h:exec("ALTER TABLE bots ADD COLUMN policy TEXT") end
    end
    if version > 0 and version < 20 then
      local has_policy = false
      for _, col in ipairs(h:query("PRAGMA table_info(chats)")) do
        if col.name == "policy" then has_policy = true; break end
      end
      if not has_policy then h:exec("ALTER TABLE chats ADD COLUMN policy TEXT") end
    end
    if version > 0 and version < 24 then
      local has = {}
      for _, col in ipairs(h:query("PRAGMA table_info(tasks)")) do has[col.name] = true end
      for _, col in ipairs({ "effort TEXT", "requests INTEGER", "waited_ms INTEGER", "tokens_cached INTEGER",
        "cost_estimated REAL", "context_used INTEGER", "context_size INTEGER" }) do
        if not has[col:match("^%S+")] then h:exec("ALTER TABLE tasks ADD COLUMN " .. col) end
      end
    end
    if version > 0 and version < 25 then
      local has_label = false
      for _, col in ipairs(h:query("PRAGMA table_info(bots)")) do
        if col.name == "label" then has_label = true; break end
      end
      if not has_label then h:exec("ALTER TABLE bots ADD COLUMN label TEXT") end
    end
    if version > 0 and version < 26 then
      local has = {}
      for _, col in ipairs(h:query("PRAGMA table_info(chats)")) do has[col.name] = true end
      for _, col in ipairs({ "approval_mode TEXT", "worker_level TEXT" }) do
        if not has[col:match("^%S+")] then h:exec("ALTER TABLE chats ADD COLUMN " .. col) end
      end
    end
    if version > 0 and version < 27 then
      -- SQLite cannot drop NOT NULL, so bots is rebuilt. The saved sequence is restored after the
      -- rename, or an id of a removed bot could be used again (see remove_bot below).
      local seq = h:query("SELECT seq FROM sqlite_sequence WHERE name = 'bots'")[1]
      h:exec([[
        CREATE TABLE bots_new (
          id INTEGER PRIMARY KEY AUTOINCREMENT, workspace_id INTEGER REFERENCES workspaces(id),
          name TEXT NOT NULL, dir TEXT NOT NULL UNIQUE, model TEXT, color TEXT, avatar TEXT, style TEXT, policy TEXT, label TEXT, tool_groups TEXT, created_at INTEGER NOT NULL);
        INSERT INTO bots_new (id, workspace_id, name, dir, model, color, avatar, style, policy, label, tool_groups, created_at)
          SELECT id, workspace_id, name, dir, model, color, avatar, style, policy, label, NULL, created_at FROM bots;
        DROP TABLE bots;
        ALTER TABLE bots_new RENAME TO bots;
      ]])
      if seq then h:query("UPDATE sqlite_sequence SET seq = ? WHERE name = 'bots'", seq.seq) end
    end
    if version > 0 and version < 28 then
      local has_acp = false
      for _, col in ipairs(h:query("PRAGMA table_info(tasks)")) do
        if col.name == "acp" then has_acp = true; break end
      end
      if not has_acp then h:exec("ALTER TABLE tasks ADD COLUMN acp INTEGER") end
    end
    if version > 0 and version < 30 then
      local has_delivered = false
      for _, col in ipairs(h:query("PRAGMA table_info(tasks)")) do
        if col.name == "delivered" then has_delivered = true; break end
      end
      if not has_delivered then h:exec("ALTER TABLE tasks ADD COLUMN delivered INTEGER") end
    end
    -- The page asks for these on every poll; without it each one would read all answers and diffs.
    h:exec("CREATE INDEX IF NOT EXISTS tasks_closed ON tasks(closed, chat_id, cwd, status, ended_at)")
    h:exec("PRAGMA user_version = " .. VERSION)
  end
  h:exec("COMMIT")
  if fk == 1 then h:exec("PRAGMA foreign_keys = ON") end
end

local function env(name)
  local v = os.getenv(name)
  return v ~= "" and v or nil
end

local function default_path()
  local base = env("XDG_STATE_HOME")
  if not base then
    base = assert(util.home(), "set HOME, USERPROFILE, TEIA_DB or MICO_DB") .. "/.local/state"
  end
  local teia_db = base .. "/teia/teia.db"
  if core.stat(teia_db) then return teia_db end
  local mico_db = base .. "/mico/mico.db"
  if core.stat(mico_db) then return mico_db end
  assert(core.mkdir(base .. "/teia"))
  return teia_db
end

-- A dead teia (kill -9, power loss) leaves "running" tasks behind.
local function reap(h)
  for _, run in ipairs(h:query("SELECT id, pid FROM runs WHERE status = 'running'")) do
    -- A reload keeps the process id: one of ours that is not the current run is from before it.
    if not core.alive(run.pid) or run.pid == core.pid() and run.id ~= run_id then
      h:query("UPDATE tasks SET status = 'interrupted', ended_at = ? WHERE run_id = ? AND status IN ('queued','running')",
        core.now(), run.id)
      h:query("UPDATE runs SET status = 'interrupted', ended_at = ? WHERE id = ?", core.now(), run.id)
    end
  end
end

function M.path() return env("TEIA_DB") or env("MICO_DB") or default_path() end

local function conn()
  if db then return db end
  local path = M.path()
  local h = assert(core.db(path))
  -- Fails at once, without waiting, if another teia is opening a database that is not in WAL yet.
  -- The mode stays in the file, so whoever comes next can set it.
  pcall(h.query, h, "PRAGMA journal_mode = WAL")
  h:exec("PRAGMA synchronous = NORMAL")
  local version = h:query("PRAGMA user_version")[1].user_version
  if version > VERSION then error("database created by a newer version of teia: " .. path, 0) end
  if version < VERSION then upgrade(h) end
  db = h
  reap(db)
  return db
end

-- Whether this version can use the database, without changing it: an upgrade is tried on a copy.
function M.check()
  local path = M.path()
  if path == ":memory:" or not core.stat(path) then return end
  local h = assert(core.db(path))
  local version = h:query("PRAGMA user_version")[1].user_version
  if version > VERSION then error("database created by a newer version of teia: " .. path, 0) end
  if version == VERSION then return end
  local dir = path .. ".check-" .. util.random_hex()
  assert(core.mkdir(dir)) -- only for the user, as the copy has all that the database has
  local ok, err = pcall(function()
    h:query("VACUUM INTO ?", dir .. "/db")
    local copy = assert(core.db(dir .. "/db"))
    upgrade(copy)
  end)
  for _, e in ipairs(core.scandir(dir) or {}) do os.remove(dir .. "/" .. e.name) end
  core.rmdir(dir)
  if not ok then error("cannot upgrade the database: " .. tostring(err), 0) end
end

-- A setting, read without upgrading the database: a teia of another version may be using it.
function M.peek_setting(key)
  if not core.stat(M.path()) then return nil end
  local ok, rows = pcall(function() return assert(core.db(M.path())):query("SELECT value FROM settings WHERE key = ?", key) end)
  return ok and rows[1] and rows[1].value or nil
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
  local acp = t.acp == true and 1 or (t.acp == false and 0 or nil)
  conn():query([[INSERT INTO tasks (run_id, agent, model, effort, mode, cwd, prompt, chat_id, by_user, acp, delivered, status, created_at)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', ?)]], run_id, t.agent, t.model, t.effort, t.mode, t.cwd, t.prompt, t.chat, t.by_user and 1 or nil, acp, t.delivered, core.now())
  return db:last_id()
end

function M.start_task(id)
  db:query("UPDATE tasks SET status = 'running', started_at = ? WHERE id = ?", core.now(), id)
end

function M.set_task_model(id, model)
  conn():query("UPDATE tasks SET model = ? WHERE id = ?", model, id)
end

function M.set_task_effort(id, effort)
  conn():query("UPDATE tasks SET effort = ? WHERE id = ?", effort, id)
end

-- What r, the result of a worker so far, tells of its use of the model.
function M.set_task_use(id, r)
  local usage, context = r.usage or {}, r.context or {}
  conn():query([[UPDATE tasks SET requests = ?, tokens_in = ?, tokens_out = ?, tokens_cached = ?, cost_usd = ?, cost_estimated = ?,
    context_used = ?, context_size = ? WHERE id = ?]], r.requests, usage.input, usage.output, usage.cache_hit, r.cost_usd, r.cost_estimated,
    context.input and context.input + (context.output or 0), context.size or r.context_size, id)
end

function M.end_task(id, r)
  M.set_task_use(id, r)
  local model = type(r.model) == "string" and r.model ~= "" and r.model or nil
  db:query([[UPDATE tasks SET status = ?, model = coalesce(?, model), text = ?, error = ?, session_id = ?, exit_code = ?,
    waited_ms = ?, ended_at = ? WHERE id = ?]],
    r.status, model, r.text, r.error, r.session_id, r.exit_code,
    r.waited and math.floor(r.waited * 1000 + 0.5) or nil, core.now(), id)
end

function M.set_changes(id, summary, diff)
  db:query("UPDATE tasks SET changes = ?, diff = ? WHERE id = ?", summary, diff, id)
end

function M.set_closed(id, value)
  conn():query("UPDATE tasks SET closed = ? WHERE id = ?", value, id)
end

-- Ended tasks that the cleanup may still close, newest first.
function M.closable_tasks()
  return conn():query([[SELECT id, status, chat_id, cwd, ended_at FROM tasks
    WHERE closed IS NULL AND status NOT IN ('queued', 'running') ORDER BY id DESC]])
end

-- How many are closed, by conversation, or by directory for those without one.
function M.closed_counts()
  return conn():query([[SELECT chat_id, CASE WHEN chat_id IS NULL THEN cwd END AS dir, count(*) AS n
    FROM tasks WHERE closed = 1 GROUP BY 1, 2]])
end

-- The last tasks that the user started from the page in a conversation, whose model did not see them.
function M.user_tasks(chat)
  return conn():query([[SELECT id, agent, status, substr(prompt, 1, 200) AS prompt FROM tasks
    WHERE chat_id = ? AND by_user = 1 ORDER BY id DESC LIMIT 5]], chat)
end

function M.event(id, stream, line)
  db:query("INSERT INTO events (task_id, at, stream, line) VALUES (?, ?, ?, ?)", id, core.now(), stream, line)
end

function M.setting(key)
  local row = conn():query("SELECT value FROM settings WHERE key = ?", key)[1]
  return row and row.value
end
function M.set_setting(key, value) conn():query("INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)", key, value) end

-- All of fn or nothing.
local function transaction(fn)
  conn():exec("BEGIN IMMEDIATE")
  local ok, err = pcall(fn)
  db:exec(ok and "COMMIT" or "ROLLBACK")
  if not ok then error(err, 0) end
end

-- A workspace is a canvas with some projects and its own conversations. A conversation without a
-- workspace (from the terminal, or left behind by a removal) shows wherever its project is.
function M.workspaces() return conn():query("SELECT id, name FROM workspaces ORDER BY id") end
function M.workspace(id) return conn():query("SELECT id, name FROM workspaces WHERE id = ?", id)[1] end
function M.create_workspace(name)
  conn():query("INSERT INTO workspaces (name, created_at) VALUES (?, ?)", name, core.now())
  return db:last_id()
end
function M.rename_workspace(id, name) conn():query("UPDATE workspaces SET name = ? WHERE id = ?", name, id) end
-- Those whose block is gone.
local function forget_workflows()
  db:query("DELETE FROM workflow_steps WHERE run_id IN (SELECT id FROM workflow_runs WHERE block_id NOT IN (SELECT id FROM blocks))")
  db:query("DELETE FROM workflow_runs WHERE block_id NOT IN (SELECT id FROM blocks)")
  db:query("DELETE FROM workflow_state WHERE block_id NOT IN (SELECT id FROM blocks)")
end
function M.remove_workspace(id)
  transaction(function()
    db:query("UPDATE chats SET workspace_id = NULL WHERE workspace_id = ?", id)
    db:query("DELETE FROM blocks WHERE workspace_id = ?", id)
    forget_workflows()
    db:query("DELETE FROM canvas WHERE workspace_id = ?", id)
    db:query("DELETE FROM workspace_projects WHERE workspace_id = ?", id)
    db:query("DELETE FROM workspaces WHERE id = ?", id)
  end)
end

function M.placements() return conn():query("SELECT workspace_id, project_id FROM workspace_projects ORDER BY 1, 2") end
function M.workspace_of(project)
  local row = conn():query("SELECT min(workspace_id) AS id FROM workspace_projects WHERE project_id = ?", project)[1]
  return row and row.id
end
-- Without a workspace, a project that is in none goes to the first.
function M.place_project(project, workspace)
  workspace = workspace or M.workspace_of(project) or M.workspaces()[1].id
  conn():query("INSERT OR IGNORE INTO workspace_projects (workspace_id, project_id) VALUES (?, ?)", workspace, project)
  return workspace
end
function M.unplace_project(project, workspace)
  transaction(function()
    db:query("DELETE FROM workspace_projects WHERE workspace_id = ? AND project_id = ?", workspace, project)
    db:query([[UPDATE chats SET workspace_id = NULL WHERE workspace_id = ?
      AND cwd = (SELECT path FROM projects WHERE id = ?)]], workspace, project)
    db:query("DELETE FROM bot_projects WHERE project_id = ? AND bot_id IN (SELECT id FROM bots WHERE workspace_id = ?)", project, workspace)
  end)
end

-- A bot lives in a workspace, or in none: the editor's assistant is the global bot. dir names the
-- directory with its soul and memory; see bots.lua and service/assistant.lua.
function M.bots() return conn():query("SELECT id, workspace_id, name, dir, model, color, avatar, style, policy, label, tool_groups FROM bots ORDER BY id") end
function M.bot(id) return conn():query("SELECT id, workspace_id AS workspace, name, dir, model, color, avatar, style, policy, label, tool_groups FROM bots WHERE id = ?", id)[1] end
-- The bot with no workspace: the editor's own assistant. The first one, if a database has several.
function M.global_bot()
  return conn():query("SELECT id, workspace_id AS workspace, name, dir, model, color, avatar, style, policy, label, tool_groups FROM bots WHERE workspace_id IS NULL ORDER BY id LIMIT 1")[1]
end
function M.bot_dir_used(dir) return conn():query("SELECT 1 FROM bots WHERE dir = ?", dir)[1] ~= nil end
function M.create_bot(workspace, name, dir, policy)
  conn():query("INSERT INTO bots (workspace_id, name, dir, policy, created_at) VALUES (?, ?, ?, ?, ?)", workspace, name, dir, policy, core.now())
  return db:last_id()
end
function M.set_bot_tool_groups(id, tool_groups) conn():query("UPDATE bots SET tool_groups = ? WHERE id = ?", tool_groups, id) end
function M.update_bot(id, name, model, color, avatar, style, policy, label)
  conn():query("UPDATE bots SET name = ?, model = ?, color = ?, avatar = ?, style = ?, policy = ?, label = ? WHERE id = ?", name, model, color, avatar, style, policy, label, id)
end
-- Its conversations keep the id, which is never used again, so nothing else can continue them.
-- They keep their settings, connected to nothing: ids of conversations are used again.
local function disconnect_extensions(parent_key)
  db:query("UPDATE blocks SET parent_key = 'workspace:' || workspace_id WHERE parent_key = ? AND kind = 'extension'", parent_key)
end
function M.remove_bot(id)
  transaction(function()
    db:query("DELETE FROM bot_projects WHERE bot_id = ?", id)
    disconnect_extensions("bot:" .. id)
    db:query("DELETE FROM bots WHERE id = ?", id)
  end)
end
function M.bot_links() return conn():query("SELECT bot_id, project_id FROM bot_projects ORDER BY 1, 2") end
function M.bot_projects(id)
  return conn():query("SELECT p.id, p.path FROM bot_projects JOIN projects p ON p.id = project_id WHERE bot_id = ? ORDER BY p.id", id)
end
function M.link_bot(bot, project, on)
  conn():query(on and "INSERT OR IGNORE INTO bot_projects (bot_id, project_id) VALUES (?, ?)"
    or "DELETE FROM bot_projects WHERE bot_id = ? AND project_id = ?", bot, project)
end

-- Where things are on the canvas of a workspace. items: key -> JSON text, or false to forget it.
function M.layout(workspace) return conn():query("SELECT key, json FROM canvas WHERE workspace_id = ?", workspace) end

-- For each workspace, a text that is another one after any change to its blocks.
function M.blocks_marks()
  local out = {}
  for _, r in ipairs(conn():query("SELECT workspace_id AS w, count(*) || '.' || sum(id) || '.' || max(updated_at) AS mark FROM blocks GROUP BY 1")) do
    out[r.w] = r.mark
  end
  return out
end
function M.blocks(workspace_id)
  return conn():query(
    "SELECT id, workspace_id, parent_key, kind, title, body, meta, created_at, updated_at FROM blocks WHERE workspace_id = ? ORDER BY id",
    workspace_id
  )
end

function M.block(id)
  return conn():query(
    "SELECT id, workspace_id, parent_key, kind, title, body, meta, created_at, updated_at FROM blocks WHERE id = ?",
    id
  )[1]
end

function M.create_block(workspace_id, parent_key, kind, title, body, meta_json)
  local now = core.now()
  conn():query(
    "INSERT INTO blocks (workspace_id, parent_key, kind, title, body, meta, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    workspace_id, parent_key, kind, title, body, meta_json, now, now
  )
  return db:last_id()
end

function M.update_block(id, kind, title, body, meta_json)
  conn():query(
    "UPDATE blocks SET kind = ?, title = ?, body = ?, meta = ?, updated_at = ? WHERE id = ?",
    kind, title, body, meta_json, core.now(), id
  )
end

function M.delete_block(id)
  transaction(function()
    db:query("DELETE FROM blocks WHERE id = ? OR parent_key = 'block:' || ?", id, id)
    forget_workflows()
  end)
end

function M.delete_blocks_by_parent(workspace_id, parent_key)
  conn():query("DELETE FROM blocks WHERE workspace_id = ? AND parent_key = ? AND kind <> 'extension'", workspace_id, parent_key)
end
function M.extensions_of(parent_key)
  return conn():query("SELECT id, workspace_id, title, meta FROM blocks WHERE parent_key = ? AND kind = 'extension' ORDER BY id", parent_key)
end
function M.move_block(id, parent_key) conn():query("UPDATE blocks SET parent_key = ? WHERE id = ?", parent_key, id) end
function M.save_layout(workspace, items)
  transaction(function()
    for key, json in pairs(items) do
      if json then db:query("INSERT OR REPLACE INTO canvas (workspace_id, key, json) VALUES (?, ?, ?)", workspace, key, json)
      else db:query("DELETE FROM canvas WHERE workspace_id = ? AND key = ?", workspace, key) end
    end
  end)
end

function M.first_message(chat)
  local row = conn():query("SELECT json FROM messages WHERE chat_id = ? ORDER BY id LIMIT 1", chat)[1]
  return row and row.json
end

-- A project is a directory with conversations; the one used last comes first.
function M.add_project(path)
  conn():query("INSERT OR IGNORE INTO projects (path, created_at) VALUES (?, ?)", path, core.now())
  return conn():query("SELECT id FROM projects WHERE path = ?", path)[1].id
end
function M.project(id) return conn():query("SELECT id, path FROM projects WHERE id = ?", id)[1] end
function M.projects()
  return conn():query([[SELECT p.id, p.path FROM projects p LEFT JOIN chats c ON c.cwd = p.path
    LEFT JOIN messages m ON m.chat_id = c.id GROUP BY p.id ORDER BY max(p.created_at, ifnull(max(m.at), 0)) DESC]])
end

-- cwd is the project or worktree, or, for a conversation with a bot, the directory of the bot.
function M.create_chat(cwd, model, workspace, bot, engine, project_cwd)
  M.prune_empty_chats()
  if not bot then M.add_project(project_cwd or cwd) end
  conn():query("INSERT INTO chats (cwd, model, workspace_id, bot_id, engine, created_at) VALUES (?, ?, ?, ?, ?, ?)",
    cwd, model, workspace, bot, engine, core.now())
  return db:last_id()
end

-- A conversation the page opened has said nothing yet: its first message picks the agent and the directory.
function M.set_chat_blank(id, engine, cwd)
  local blank = "id = ? AND NOT EXISTS (SELECT 1 FROM messages WHERE chat_id = ?)"
  if engine ~= nil then conn():query("UPDATE chats SET engine = ? WHERE " .. blank, engine, id, id) end
  if cwd ~= nil then conn():query("UPDATE chats SET cwd = ? WHERE " .. blank, cwd, id, id) end
end

function M.last_chat(cwd)
  local row = conn():query([[SELECT id, model FROM chats c WHERE cwd = ? AND bot_id IS NULL
    AND EXISTS (SELECT 1 FROM messages WHERE chat_id = c.id) ORDER BY id DESC LIMIT 1]], cwd)[1]
  if row then return row.id, row.model end
end

function M.chat(id)
  return conn():query([[SELECT c.id, c.cwd, c.model, c.workspace_id AS workspace, c.bot_id AS bot, p.id AS project,
    c.delegate_agent, c.delegate_model, c.tokens_in, c.tokens_out, c.tokens_cached, c.context_size, c.engine, c.ext_session_id,
    c.tool_groups, c.effort, c.policy, c.approval_mode, c.worker_level FROM chats c
    LEFT JOIN projects p ON p.path = c.cwd AND c.bot_id IS NULL WHERE c.id = ?]], id)[1]
end

-- A conversation the page opened and closed without a message waits a week for one, then goes.
local EMPTY_CHAT_MS = 7 * 24 * 3600 * 1000

-- Latest conversations, with the first message of each. One without a message yet is listed too, after
-- the ones with something in them, so that the window the page just opened is there without being the first.
local TELLING = "EXISTS (SELECT 1 FROM messages WHERE chat_id = c.id)"
local function listing(where, args, limit)
  if type(limit) ~= "number" or limit < 1 then limit = 50 end
  local columns = [[SELECT id, cwd, model, engine,
      (SELECT json FROM messages WHERE chat_id = c.id ORDER BY id LIMIT 1) AS first,
      (SELECT max(id) FROM messages WHERE chat_id = c.id) AS last,
      coalesce((SELECT max(at) FROM messages WHERE chat_id = c.id), created_at) AS updated_at
    FROM chats c WHERE ]] .. where
  local tail = (" ORDER BY updated_at DESC, last DESC, id DESC LIMIT %.0f"):format(limit)
  local out = conn():query(columns .. " AND " .. TELLING .. tail, unpack(args))
  local empty = conn():query(columns .. (" AND NOT %s AND created_at > %.0f"):format(TELLING, core.now() - EMPTY_CHAT_MS) .. tail,
    unpack(args))
  for _, row in ipairs(empty) do out[#out + 1] = row end
  return out
end
function M.chats(cwd, workspace, limit)
  return listing("bot_id IS NULL AND cwd = ? AND ifnull(workspace_id, ?) = ?", { cwd, workspace, workspace }, limit)
end
function M.chats_in(cwds, workspace, limit)
  if #cwds == 0 then return {} end
  local marks, args = {}, {}
  for i, p in ipairs(cwds) do
    marks[i] = "?"
    args[i] = p
  end
  args[#args + 1] = workspace
  args[#args + 1] = workspace
  return listing("bot_id IS NULL AND cwd IN (" .. table.concat(marks, ",") .. ") AND ifnull(workspace_id, ?) = ?", args, limit)
end
function M.bot_chats(bot, limit)
  return listing("bot_id = ? AND ?", { bot, 1 }, limit)
end

-- Separate from listing(): terminal chats have workspace_id = NULL (which listing's
-- ifnull(workspace_id, ?) = ? misses when workspace is nil) and we only want teia's own
-- non-empty agent conversations (no bots, no external agents).
function M.recent_chats(cwd, limit)
  if type(limit) ~= "number" or limit < 1 then limit = 50 end
  local where = "c.bot_id IS NULL AND (c.engine IS NULL OR c.engine = '') AND EXISTS (SELECT 1 FROM messages WHERE chat_id = c.id)"
  local args = {}
  if cwd then
    where = where .. " AND c.cwd = ?"
    args[1] = cwd
  end
  local sql = ([[SELECT id, cwd, model,
      (SELECT json FROM messages WHERE chat_id = c.id ORDER BY id LIMIT 1) AS first,
      (SELECT count(*) FROM messages WHERE chat_id = c.id) AS messages,
      coalesce((SELECT max(at) FROM messages WHERE chat_id = c.id), created_at) AS updated_at
    FROM chats c WHERE %s ORDER BY updated_at DESC, id DESC LIMIT %.0f]]):format(where, limit)
  return conn():query(sql, unpack(args))
end

-- Changes whenever a message is added or removed.
function M.chat_rev(id)
  local r = conn():query("SELECT count(*) AS n, max(id) AS last FROM messages WHERE chat_id = ?", id)[1]
  return ("%d-%d"):format(r.n, r.last or 0)
end

function M.last_messages(id, limit)
  return conn():query([[SELECT at, json FROM (SELECT id, at, json FROM messages WHERE chat_id = ?
    ORDER BY id DESC LIMIT ?) ORDER BY id]], id, limit)
end

function M.set_chat_workspace(id, workspace) conn():query("UPDATE chats SET workspace_id = ? WHERE id = ?", workspace, id) end
-- The size of the context belongs to the model.
function M.set_chat_model(id, model)
  conn():query("UPDATE chats SET context_size = CASE WHEN model IS ? THEN context_size END, model = ? WHERE id = ?", model, model, id)
end
function M.set_chat_ext_session(id, ext_session_id) conn():query("UPDATE chats SET ext_session_id = ? WHERE id = ?", ext_session_id, id) end
function M.set_chat_delegate(id, agent, model) conn():query("UPDATE chats SET delegate_agent = ?, delegate_model = ? WHERE id = ?", agent, model, id) end
function M.set_chat_effort(id, effort) conn():query("UPDATE chats SET effort = ? WHERE id = ?", effort, id) end
function M.set_chat_tool_groups(id, tool_groups) conn():query("UPDATE chats SET tool_groups = ? WHERE id = ?", tool_groups, id) end
function M.set_chat_policy(id, policy_json) conn():query("UPDATE chats SET policy = ? WHERE id = ?", policy_json, id) end
function M.set_chat_permissions(id, approval_mode, worker_level)
  conn():query("UPDATE chats SET approval_mode = ?, worker_level = ? WHERE id = ?", approval_mode, worker_level, id)
end
-- What is in the context after the last call, not what the turn spent. size: of the context, when an
-- agent of its own says it; nil keeps the last one.
function M.set_chat_usage(id, tokens_in, tokens_out, tokens_cached, size)
  conn():query("UPDATE chats SET tokens_in = ?, tokens_out = ?, tokens_cached = ?, context_size = ifnull(?, context_size) WHERE id = ?",
    tokens_in, tokens_out, tokens_cached, size, id)
end

function M.messages(chat) return conn():query("SELECT json FROM messages WHERE chat_id = ? ORDER BY id", chat) end

function M.replace_messages(chat, list)
  transaction(function()
    -- Advance beyond the highest existing row id so chat_rev always changes even on the only/latest chat.
    local prev = db:query("SELECT ifnull(max(id), 0) AS m FROM messages")[1].m
    db:query("DELETE FROM messages WHERE chat_id = ?", chat)
    local now = core.now()
    for i, json in ipairs(list) do
      db:query("INSERT INTO messages (id, chat_id, at, json) VALUES (?, ?, ?, ?)", prev + i, chat, now, json)
    end
  end)
end

-- at: when it was sent, if that was not now. Kept out of the JSON, which goes to the model.
function M.add_message(chat, json, at)
  conn():query("INSERT INTO messages (chat_id, at, json) VALUES (?, ?, ?)", chat, at or core.now(), json)
  return db:last_id()
end
function M.update_message(id, json) conn():query("UPDATE messages SET json = ? WHERE id = ?", json, id) end
-- An image belongs to no conversation until a message with it is sent. Those of messages never sent go after a while.
local UNSENT_MS = 7 * 24 * 3600 * 1000
function M.add_image(id, mime, data)
  conn():query("DELETE FROM images WHERE chat_id IS NULL AND created_at < ?", core.now() - UNSENT_MS)
  conn():query("INSERT INTO images (id, mime, data, created_at) VALUES (?, ?, ?, ?)", id, mime, data, core.now())
end
function M.image(id) return conn():query("SELECT id, mime, data FROM images WHERE id = ?", id)[1] end
function M.claim_image(id, chat) conn():query("UPDATE images SET chat_id = ? WHERE id = ? AND chat_id IS NULL", chat, id) end
function M.delete_message(id) conn():query("DELETE FROM messages WHERE id = ?", id) end

function M.delete_tasks(ids)
  if not ids or #ids == 0 then return end
  local list = core.json_encode(ids)
  transaction(function()
    db:query("DELETE FROM events WHERE task_id IN (SELECT value FROM json_each(?))", list)
    db:query("DELETE FROM canvas WHERE key IN (SELECT 'task:' || value FROM json_each(?))", list)
    db:query("DELETE FROM tasks WHERE id IN (SELECT value FROM json_each(?))", list)
  end)
end

function M.delete_task(id) M.delete_tasks({ id }) end

function M.undelivered_tasks(chat)
  return conn():query("SELECT * FROM tasks WHERE chat_id = ? AND delivered = 0 AND status NOT IN ('queued', 'running') ORDER BY id", chat)
end

function M.mark_tasks_delivered(ids)
  if not ids or #ids == 0 then return end
  conn():query("UPDATE tasks SET delivered = 1 WHERE id IN (SELECT value FROM json_each(?))", core.json_encode(ids))
end

function M.delete_chat(id)
  transaction(function()
    db:query("UPDATE tasks SET chat_id = NULL WHERE chat_id = ?", id)
    db:query("DELETE FROM messages WHERE chat_id = ?", id)
    db:query("DELETE FROM images WHERE chat_id = ?", id)
    db:query("DELETE FROM canvas WHERE key = ?", "chat:" .. id)
    disconnect_extensions("chat:" .. id)
    db:query("DELETE FROM chats WHERE id = ?", id)
  end)
end

-- The windows the page opened without ever sending anything, after a week. Those with workers stay.
function M.prune_empty_chats()
  local old = conn():query([[SELECT c.id FROM chats c WHERE c.created_at < ?
    AND NOT EXISTS (SELECT 1 FROM messages WHERE chat_id = c.id)
    AND NOT EXISTS (SELECT 1 FROM tasks WHERE chat_id = c.id)]], core.now() - EMPTY_CHAT_MS)
  for _, row in ipairs(old) do M.delete_chat(row.id) end
  return #old
end

-- Empties a conversation: its messages and images go, and an external agent starts a new session next time.
function M.clear_chat(id)
  transaction(function()
    db:query("DELETE FROM messages WHERE chat_id = ?", id)
    db:query("DELETE FROM images WHERE chat_id = ?", id)
    db:query("UPDATE chats SET ext_session_id = NULL, tokens_in = NULL, tokens_out = NULL, tokens_cached = NULL WHERE id = ?", id)
  end)
end

-- Terminal prompt history is kept in SQLite so concurrent `teia chat` sessions share it without races,
-- and pruned to a bounded tail so the table never grows without limit.
local INPUT_HISTORY_MAX = 500

function M.add_input_history(text, max_keep)
  if type(text) ~= "string" or not text:match("%S") then return end
  max_keep = max_keep or INPUT_HISTORY_MAX
  transaction(function()
    local last = db:query("SELECT text FROM input_history ORDER BY id DESC LIMIT 1")[1]
    if last and last.text == text then return end
    db:query("INSERT INTO input_history (text, at) VALUES (?, ?)", text, core.now())
    db:query("DELETE FROM input_history WHERE id NOT IN (SELECT id FROM input_history ORDER BY id DESC LIMIT ?)", max_keep)
  end)
end

function M.input_history(limit)
  limit = limit or INPUT_HISTORY_MAX
  local rows = conn():query(
    "SELECT text FROM (SELECT id, text FROM input_history ORDER BY id DESC LIMIT ?) ORDER BY id ASC",
    limit
  )
  local out = {}
  for i = 1, #rows do out[i] = rows[i].text end
  return out
end

return M
