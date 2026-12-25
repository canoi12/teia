-- Delegation rules, shared by the delegate tool and run_lua.
local core = require("teia.core")
local files = require("teia.files")
local future = require("teia.future")
local store = require("teia.store")
local util = require("teia.util")
local worker = require("teia.worker")
local M = {}

local FIELDS = { agent = "string", prompt = "string", mode = "string", cwd = "string", model = "string",
  continue_task = "number", timeout = "number", idle_timeout = "number", acp = "boolean" }

-- An earlier task, by id. A bot only knows its own.
function M.task(id, ctx)
  local t = store.query("SELECT t.*, c.bot_id FROM tasks t LEFT JOIN chats c ON c.id = t.chat_id WHERE t.id = ?", id)[1]
  if not t or ctx.bot and t.bot_id ~= ctx.bot.id then error(("task %d not found"):format(id), 0) end
  return t
end

-- Model request -> worker.spawn options. Only what is in FIELDS gets through.
function M.plan(t, ctx)
  if type(t) ~= "table" then error("each task must be an object", 0) end
  local o = {}
  for k, want in pairs(FIELDS) do
    local v = t[k]
    if v ~= nil and v ~= core.null and v ~= "" then
      if type(v) ~= want then error(("%s must be a %s"):format(k, want), 0) end
      if want == "number" and v <= 0 then error(k .. " must be positive", 0) end
      o[k] = v
    end
  end
  o.mode = o.mode or "read"
  if o.continue_task then
    local old = M.task(o.continue_task, ctx)
    if not old.session_id then error(("task %d has no session to continue"):format(o.continue_task), 0) end
    o.agent, o.session, o.cwd, o.model = old.agent, old.session_id, old.cwd, o.model or old.model
    o.continue_task = nil
  else
    if not o.agent and ctx and ctx.delegate_agent then o.agent = ctx.delegate_agent end
    if not o.model and ctx and ctx.delegate_model and o.agent == ctx.delegate_agent then o.model = ctx.delegate_model end
  end
  o.cwd = files.absolute(o.cwd, ctx)
  worker.validate(o.agent, o)
  return o
end

-- Working outside the project needs approval in any mode (files.resolve asks or fails).
function M.authorize(o, ctx)
  o.cwd = files.resolve(o.cwd, ctx, "Delegate to " .. o.agent .. " in")
  if files.own(o.cwd, ctx) then error("agents cannot work in your own directory; write there with write_own_file", 0) end
  return o.mode ~= "edit"
    or ctx.approve(("Allow %s to edit files in %s?\n%s"):format(o.agent, o.cwd, o.prompt), "edit")
end

-- Starts it, reports on screen and cancels it along with the turn.
function M.start(o, ctx)
  if ctx.turn.cancelled then error("cancelled", 0) end
  o.chat = ctx.chat -- not one of FIELDS: a model cannot choose it
  local w = worker.spawn(o.agent, o)
  local off = ctx.turn:on_cancel(function() w:cancel() end)
  ctx.notify(("-> #%d %s (%s): %s"):format(w.id, o.agent, o.mode, util.oneline(o.prompt, 90)))
  local limit = w.opts.quiet
  if limit then
    future.go(function()
      local told = false
      while not w.future:wait_done(math.max(0.2, limit / 4)) do
        local s = w:silence() or 0
        if s >= limit and not told then
          ctx.notify(("! #%d %s: no output for %.0fs, it may be stuck%s"):format(w.id, o.agent, s,
            w.opts.idle_timeout and ("; stops by itself after %.0fs without output"):format(w.opts.idle_timeout) or ""))
        end
        told = s >= limit
      end
    end)
  end
  w.future:on_done(function()
    off()
    local r = w.result
    ctx.notify(("<- #%d %s: %s in %.0fs%s%s"):format(r.id, r.agent, r.status, r.duration,
      r.cost_usd and (", $%.4f"):format(r.cost_usd) or "", r.error and " - " .. util.oneline(r.error, 120) or ""))
  end)
  return w
end

return M
