-- Delegacao para agentes externos.
local core = require("mico.core")
local store = require("mico.store")
local tools = require("mico.tools")
local util = require("mico.util")
local worker = require("mico.worker")

local MAX_TASKS, MAX_TEXT = 8, 8000

local function describe(r)
  local head = ("tarefa #%d (%s): %s em %.0fs"):format(r.id, r.agent, r.status, r.duration or 0)
  if r.error then head = head .. "\nerro: " .. r.error end
  if r.stderr and not r.ok then head = head .. "\nstderr: " .. util.cut(r.stderr, 1500) end
  local text, was_cut = util.cut(r.text or "", MAX_TEXT)
  if was_cut then text = text .. ("\n[cortado; use read_task com id=%d e offset=%d]"):format(r.id, #text) end
  return head .. (text ~= "" and "\n\n" .. text or "")
end

tools.register({
  name = "delegate",
  description = "Entrega tarefas a agentes de codigo externos, em paralelo, e espera todas terminarem. "
    .. "Cada agente comeca sem saber nada desta conversa: o prompt precisa ser completo.",
  parameters = {
    tasks = {
      type = "array", description = "De 1 a " .. MAX_TASKS .. " tarefas independentes entre si",
      items = {
        type = "object", required = { "prompt" },
        properties = {
          agent = { type = "string", description = "Nome do agente (dispensavel com continue_task)" },
          prompt = { type = "string", description = "Instrucoes completas: contexto, arquivos, resultado esperado" },
          mode = { type = "string", enum = { "read", "edit" }, description = "read (padrao) so investiga; edit altera arquivos e pede aprovacao ao usuario" },
          cwd = { type = "string", description = "Diretorio de trabalho (padrao: o do projeto)" },
          model = { type = "string", description = "So se o usuario pedir um modelo especifico" },
          continue_task = { type = "integer", description = "Continua a sessao de uma tarefa anterior, pelo id" },
        },
      },
    },
  },
  required = { "tasks" },
  run = function(a, ctx)
    if #a.tasks < 1 or #a.tasks > MAX_TASKS then error("envie de 1 a " .. MAX_TASKS .. " tarefas", 0) end
    local plans = {}
    for i, t in ipairs(a.tasks) do
      if type(t) ~= "table" then error("cada tarefa deve ser um objeto", 0) end
      local o = { mode = "read" }
      for _, k in ipairs({ "agent", "prompt", "mode", "cwd", "model" }) do
        local v = t[k]
        if v ~= nil and v ~= core.null then
          if type(v) ~= "string" then error(k .. " deve ser string", 0) end
          if v ~= "" then o[k] = v end
        end
      end
      if t.continue_task ~= nil and t.continue_task ~= core.null then
        local old = store.query("SELECT agent, session_id, cwd, model FROM tasks WHERE id = ?", tonumber(t.continue_task))[1]
        if not old or not old.session_id then error("a tarefa " .. tostring(t.continue_task) .. " nao tem sessao para continuar", 0) end
        o.agent, o.session, o.cwd, o.model = old.agent, old.session_id, old.cwd, o.model or old.model
      end
      if not o.cwd then o.cwd = ctx.cwd
      elseif o.cwd:sub(1, 1) ~= "/" then o.cwd = ctx.cwd .. "/" .. o.cwd end
      plans[i] = o
    end
    -- Valida e aprova tudo antes de iniciar qualquer uma.
    for i, o in ipairs(plans) do
      local ok, err = pcall(worker.validate, o.agent, o)
      if not ok then error(("tarefa %d: %s"):format(i, tostring(err)), 0) end
      if o.mode == "edit" and not ctx.approve(("Permitir que %s edite arquivos em %s?\n%s"):format(o.agent, o.cwd, o.prompt), "edit") then
        error(("o usuario nao autorizou a tarefa %d (edicao); nenhuma foi iniciada"):format(i), 0)
      end
    end
    if ctx.turn.cancelled then error("cancelado", 0) end
    local workers, offs = {}, {}
    for i, o in ipairs(plans) do
      local w = worker.spawn(o.agent, o)
      workers[i] = w
      offs[i] = ctx.turn:on_cancel(function() w:cancel() end)
      ctx.notify(("-> #%d %s (%s): %s"):format(w.id, o.agent, o.mode, util.oneline(o.prompt, 90)))
      w.future:on_done(function()
        local r = w.result
        ctx.notify(("<- #%d %s: %s em %.0fs%s%s"):format(r.id, r.agent, r.status, r.duration,
          r.cost_usd and (", $%.4f"):format(r.cost_usd) or "", r.error and " - " .. util.oneline(r.error, 120) or ""))
      end)
    end
    local out = {}
    for i, w in ipairs(workers) do out[i] = describe(w:wait()); offs[i]() end
    return table.concat(out, "\n\n---\n\n")
  end,
})

tools.register({
  name = "read_task",
  description = "Le a resposta completa de uma tarefa ja delegada.",
  parameters = {
    id = { type = "integer", description = "Id da tarefa" },
    offset = { type = "integer", description = "Byte inicial (padrao 0)" },
  },
  required = { "id" },
  run = function(a)
    local t = store.query("SELECT * FROM tasks WHERE id = ?", a.id)[1]
    if not t then error("tarefa nao encontrada", 0) end
    local rest = (t.text or ""):sub((a.offset or 0) + 1)
    local text, was_cut = util.cut(rest, 24000)
    return ("tarefa #%d (%s): %s\n%s\n%s"):format(t.id, t.agent, t.status, t.error or "", text)
      .. (was_cut and ("\n[continua em offset=%d]"):format((a.offset or 0) + #text) or "")
  end,
})
