-- Futures e o escalonador de corrotinas. O C so conhece callbacks; a parte
-- "parece sincrono" acontece inteira aqui.
local core = require("mico.core")

local M = {}
local tasks = setmetatable({}, { __mode = "k" }) -- corrotinas criadas por M.go
local ready, draining = {}, false

local Future = {}
Future.__index = Future
M.Future = Future

function M.new()
  return setmetatable({ done = false, callbacks = {} }, Future)
end

-- Fila FIFO: head aponta o proximo, tail o ultimo.
local head, tail = 1, 0
local function enqueue(fn, arg)
  tail = tail + 1
  ready[tail] = { fn = fn, arg = arg }
end

local function drain()
  if draining then return end
  draining = true
  while head <= tail and not core.stopping() do
    local item = ready[head]
    ready[head] = nil
    head = head + 1
    item.fn(item.arg)
  end
  draining = false
end

function Future:on_done(fn)
  if self.done then enqueue(fn, self); drain() else self.callbacks[#self.callbacks + 1] = fn end
end

function Future:resolve(value)
  if self.done then return end
  self.done, self.value = true, value
  for _, fn in ipairs(self.callbacks) do enqueue(fn, self) end
  self.callbacks = nil
  drain()
end

-- Suspende a corrotina atual ate `subscribe` chamar wake(valor).
local function suspend(subscribe)
  local co = coroutine.running()
  if not co or not tasks[co] then
    error("esta funcao so pode esperar dentro de uma tarefa do mico (mico.go)", 3)
  end
  local woken = false
  subscribe(function(value)
    if woken then return end
    woken = true
    enqueue(function() M.resume(co, value) end)
    drain()
  end)
  return coroutine.yield()
end

function M.resume(co, value)
  local ok, err = coroutine.resume(co, value)
  if not ok then error(err, 0) end -- M.go ja captura erros da tarefa; aqui e bug
end

-- Espera qualquer future por ate `timeout` segundos. true se terminou.
function Future:wait_done(timeout)
  if self.done then return true end
  return suspend(function(wake)
    self:on_done(function() wake(true) end)
    if timeout then core.timer(timeout * 1000, function() wake(false) end) end
  end)
end

function M.sleep(seconds)
  suspend(function(wake) core.timer(seconds * 1000, wake) end)
end

-- Roda fn em uma corrotina. O valor do future e { ok, ... } ou { false, erro }.
function M.go(fn, ...)
  local future, args, n = M.new(), { ... }, select("#", ...)
  local co = coroutine.create(function()
    future:resolve({ xpcall(function() return fn(unpack(args, 1, n)) end, function(e)
      -- Mensagem sem "arquivo:linha:" veio de error(msg, 0): e para o usuario, sem traceback.
      if type(e) ~= "string" or not e:find("^[^\n]-:%d+: ") then return e end
      return debug.traceback(e, 2)
    end) })
  end)
  tasks[co] = true
  enqueue(function() M.resume(co) end)
  drain()
  return future
end

return M
