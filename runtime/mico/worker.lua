-- Workers: um agente externo rodando uma tarefa em um processo filho.
local core = require("mico.core")
local future = require("mico.future")
local store = require("mico.store")
local util = require("mico.util")

local M = { max_parallel = 4 }
local profiles = {}
local queue, running = {}, 0

local MODES = { read = true, edit = true }
local STDERR_TAIL = 4096

-- profile = {
--   command = function(opts) -> { argv = {...}, stdin = string?, env = {...}? }
--   on_line = function(line, result)   -- opcional; sem ele, stdout inteiro vira result.text
-- }
-- opts.mode chega como "read" ou "edit"; o perfil deve recusar (error) o que nao
-- conseguir garantir.
function M.register(name, profile)
  assert(type(name) == "string" and name ~= "", "nome de agente invalido")
  assert(type(profile) == "table" and type(profile.command) == "function", "perfil precisa de command(opts)")
  profiles[name] = profile
end

function M.names()
  local out = {}
  for name in pairs(profiles) do out[#out + 1] = name end
  table.sort(out)
  return out
end

-- Agente vindo da configuracao: campos de perfil de um lado, o resto e padrao de spawn.
local PROFILE = { bin = true, description = true, command = true, on_line = true }
local META = { name = true, enabled = true }
function M.configure(name, conf)
  local profile = { defaults = {} }
  for k, v in pairs(conf) do
    if PROFILE[k] then profile[k] = v elseif not META[k] then profile.defaults[k] = v end
  end
  if type(profile.command) ~= "function" then
    error(('agente %s: defina command(opts) ou base = "claude", por exemplo'):format(name), 0)
  end
  M.register(name, profile)
end

-- Agentes cujo binario existe nesta maquina.
function M.available()
  local out = {}
  for _, name in ipairs(M.names()) do
    local p = profiles[name]
    if not p.bin or util.which(p.bin) then out[#out + 1] = { name = name, description = p.description, bin = p.bin, defaults = p.defaults } end
  end
  return out
end

-- Junta pedacos e entrega linhas completas.
local function line_splitter(fn)
  local parts = {}
  return function(chunk)
    local from = 1
    while true do
      local nl = chunk:find("\n", from, true)
      if not nl then break end
      parts[#parts + 1] = chunk:sub(from, nl - 1)
      fn((table.concat(parts):gsub("\r$", "")))
      parts, from = {}, nl + 1
    end
    if from <= #chunk then parts[#parts + 1] = chunk:sub(from) end
  end, function()
    if parts[1] then fn(table.concat(parts)); parts = {} end
  end
end

local Worker = {}
Worker.__index = Worker

local pump

local function finish(w, result)
  if w.result then return end
  result.id, result.agent = w.id, w.agent
  result.ok = result.status == "succeeded"
  result.duration = w.started and (core.hrtime() - w.started) / 1000 or 0
  w.status, w.result = result.status, result
  store.end_task(w.id, result)
  w.future:resolve(result)
end

local function start(w)
  local profile, opts = w.profile, w.opts
  local result, plain, errtail = {}, {}, ""
  local parse_error

  local on_out, flush_out = line_splitter(function(line)
    store.event(w.id, "stdout", line)
    if not profile.on_line then
      plain[#plain + 1] = line
    elseif not parse_error then
      local ok, err = pcall(profile.on_line, line, result)
      if not ok then parse_error = "erro ao interpretar a saida: " .. tostring(err) end
    end
    if opts.on_line then
      local ok, err = pcall(opts.on_line, line)
      if not ok then io.stderr:write("mico: on_line: ", tostring(err), "\n") end
    end
  end)
  local on_err, flush_err = line_splitter(function(line)
    store.event(w.id, "stderr", line)
    errtail = (errtail .. line .. "\n"):sub(-STDERR_TAIL)
  end)

  local cmd = w.command
  w.started = core.hrtime()
  local proc, err = core.process({
    argv = cmd.argv, stdin = cmd.stdin, env = cmd.env, cwd = opts.cwd,
    timeout_ms = opts.timeout and opts.timeout * 1000,
    idle_ms = opts.idle_timeout and opts.idle_timeout * 1000,
    max_output = opts.max_output,
    on_stdout = on_out, on_stderr = on_err,
    on_exit = function(code, signal, reason)
      flush_out(); flush_err()
      running = running - 1
      result.exit_code = code
      if not profile.on_line then result.text = table.concat(plain, "\n") end
      if reason then
        result.status = reason
        result.error = "encerrado pelo mico: " .. reason
      else
        if signal ~= 0 then
          result.error = "processo morto pelo sinal " .. signal
        elseif parse_error then
          result.error = parse_error
        elseif not result.error and code ~= 0 then
          result.error = "saiu com codigo " .. code
        elseif not result.error and profile.on_line and result.text == nil then
          result.error = "o agente terminou sem resposta final"
        end
        result.status = result.error and "failed" or "succeeded"
      end
      if errtail ~= "" then result.stderr = errtail end
      finish(w, result)
      pump()
    end,
  })
  if not proc then return finish(w, { status = "failed", error = err }) end
  running = running + 1
  w.proc, w.status = proc, "running"
  store.start_task(w.id)
end

function pump()
  while running < M.max_parallel and queue[1] and not core.stopping() do
    local w = table.remove(queue, 1)
    if not w.result then start(w) end
  end
end

-- Completa e confere as opcoes sem iniciar nada. Erra com mensagem clara.
function M.validate(agent, opts)
  local profile = profiles[agent]
  if not profile then
    error(("agente desconhecido: %s (disponiveis: %s)"):format(tostring(agent), table.concat(M.names(), ", ")), 0)
  end
  local o = {}
  for k, v in pairs(profile.defaults or {}) do o[k] = v end
  for k, v in pairs(opts or {}) do o[k] = v end
  o.mode = o.mode or "read"
  if not MODES[o.mode] then error('mode deve ser "read" ou "edit"', 0) end
  if type(o.prompt) ~= "string" or o.prompt == "" then error("prompt e obrigatorio", 0) end
  o.cwd = o.cwd or core.cwd()
  if o.timeout == nil then o.timeout = 1800 end -- `false` desliga
  if o.idle_timeout == nil then o.idle_timeout = 600 end
  return o, profile, profile.command(o)
end

function M.spawn(agent, opts)
  local o, profile, command = M.validate(agent, opts)
  local w = setmetatable({
    agent = agent, profile = profile, opts = o, status = "queued",
    command = command, future = future.new(),
  }, Worker)
  w.id = store.create_task({ agent = agent, model = o.model, mode = o.mode, cwd = o.cwd, prompt = o.prompt })
  queue[#queue + 1] = w
  pump()
  return w
end

-- Sem timeout: devolve o resultado. Com timeout estourado: nil, "timeout" (o worker segue).
function Worker:wait(timeout)
  if self.future:wait_done(timeout) then return self.result end
  return nil, "timeout"
end

function Worker:cancel()
  if self.result then return false end
  if self.proc then return self.proc:kill() end
  finish(self, { status = "cancelled", error = "cancelado antes de iniciar" })
  return true
end

-- Na saida do mico, o que nem comecou tambem precisa de um estado final.
function M.cancel_queued()
  for _, w in ipairs(queue) do
    if not w.result then finish(w, { status = "cancelled", error = "o mico encerrou antes de iniciar" }) end
  end
  queue = {}
end

return M
