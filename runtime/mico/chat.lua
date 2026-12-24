-- Terminal: `mico chat` (conversa) e `mico ask` (uma pergunta).
local agent = require("mico.agent")
local config = require("mico.config")
local core = require("mico.core")
local future = require("mico.future")
local store = require("mico.store")
local Turn = require("mico.turn")
local util = require("mico.util")

local M = {}

-- Entrada por linhas. Quem espera recebe a proxima linha; nil no fim.
local lines, waiter, eof, started, partial = {}, nil, false, false, ""
local function start_input()
  if started then return end
  started = true
  core.stdin(function(s)
    if not s then
      if partial ~= "" then lines[#lines + 1] = partial; partial = "" end
      eof = true
    else
      partial = partial .. s
      while true do
        local l, rest = partial:match("^([^\n]*)\n(.*)$")
        if not l then break end
        lines[#lines + 1], partial = (l:gsub("\r$", "")), rest
      end
    end
    if waiter and (lines[1] or eof) then
      local w = waiter
      waiter = nil
      w:resolve(table.remove(lines, 1))
    end
  end)
end
local function read_line(turn)
  if not turn and lines[1] then return table.remove(lines, 1) end
  if eof and not lines[1] then return nil end
  -- Com turn (aprovacao), linhas digitadas antes da pergunta nao valem como resposta.
  local held = lines
  lines = {}
  local f = future.new()
  waiter = f
  start_input()
  local off = turn and turn:on_cancel(function() waiter = nil; f:resolve(nil) end)
  f:wait_done()
  if off then off() end
  for i = #held, 1, -1 do table.insert(lines, 1, held[i]) end
  return f.value
end

local function make_ui(opts)
  local color = core.isatty(2) and not os.getenv("NO_COLOR")
  local fresh = true -- o cursor esta no inicio da linha?
  local function info(s)
    if not fresh then io.stdout:write("\n"); fresh = true end
    io.stdout:flush()
    s = util.printable(s)
    io.stderr:write(color and "\27[2m" or "", s, color and "\27[0m" or "", "\n")
  end
  local ui = { info = info, notify = info }
  function ui.text(s)
    s = util.printable(s)
    if s == "" then return end
    io.stdout:write(s)
    io.stdout:flush()
    fresh = s:sub(-1) == "\n"
  end
  function ui.finish() if not fresh then io.stdout:write("\n"); io.stdout:flush(); fresh = true end end
  function ui.tool(name, args) if name ~= "delegate" then info(("* %s %s"):format(name, util.oneline(args, 100))) end end
  function ui.tool_error(name, msg) info(("! %s: %s"):format(name, util.oneline(msg, 200))) end
  function ui.retry(err, s) info(("! %s; tentando de novo em %.0fs"):format(util.oneline(err, 200), s)) end

  -- Ferramentas rodam em paralelo; as perguntas, uma por vez.
  local last = future.new()
  last:resolve(true)
  function ui.approve(question, kind)
    if not opts.interactive then return kind == "edit" and opts.approve_edits == true end
    local turn, mine, before = opts.turn(), future.new(), last
    last = mine
    before:wait_done()
    local answer
    if not turn.cancelled then
      info("")
      io.stderr:write("? ", util.printable(question), " [s/N] ")
      answer = read_line(turn)
    end
    mine:resolve(true)
    answer = (answer or ""):lower():match("^%s*(%S*)")
    return answer == "s" or answer == "sim" or answer == "y" or answer == "yes"
  end
  return ui
end

local current -- turno em andamento
local function run_turn(session, input, ui)
  current = Turn.new()
  local turn = current
  local ok, text, err = pcall(session.run, session, input, turn, ui)
  current = nil
  ui.finish()
  if not ok then error(text, 0) end
  if err then ui.info(err == "cancelado" and "(interrompido)" or "erro: " .. err) end
  return text
end

local function interrupts()
  core.on_interrupt(function()
    if not current or current.cancelled then return false end -- sem turno, ou segundo Ctrl-C: sai
    current:cancel()
    return true
  end)
end

local HELP = [[
/limpar          comeca uma conversa nova
/modelo [provider/modelo]   mostra ou troca o modelo
/sair            termina (ou Ctrl-D)
Ctrl-C interrompe o turno; fora de um turno, sai.]]

function M.chat(args)
  local resume, ref
  local i = 2
  while args[i] do
    if args[i] == "-c" or args[i] == "--continuar" then resume = true
    elseif args[i] == "-m" then i = i + 1; ref = args[i] or error("-m precisa de provider/modelo", 0)
    else error("opcao desconhecida: " .. args[i], 0) end
    i = i + 1
  end
  local cwd = core.cwd()
  local tty = core.isatty(0)
  local ui = make_ui({ interactive = tty, turn = function() return current end })
  local chat, used
  if resume then chat, used = store.last_chat(cwd) end
  -- Uma conversa retomada segue no modelo em que estava, se ele ainda existir.
  local provider
  if used and not ref and not os.getenv("MICO_BASE_URL") then
    local ok, p = pcall(config.model, used)
    if ok then provider = p else ui.info("! " .. tostring(p) .. "; usando o modelo padrao") end
  end
  provider = provider or config.model(ref)
  if resume and not chat then ui.info("nenhuma conversa anterior neste diretorio; comecando uma nova") end
  local session = agent.new({ provider = provider, cwd = cwd, resume = chat })
  interrupts()
  ui.info(("mico %s - %s - %s%s"):format(core.version, provider.ref, cwd,
    chat and (" - continuando (%d mensagens)"):format(#session.messages) or ""))
  if tty then ui.info("/ajuda mostra os comandos") end
  while true do
    if tty then io.stdout:write("\n> "); io.stdout:flush() end
    local line = read_line()
    if not line then break end
    local cmd, rest = line:match("^/(%S*)%s*(.-)%s*$")
    if not cmd then
      if line:match("%S") then run_turn(session, line, ui) end
    elseif cmd == "sair" or cmd == "quit" or cmd == "exit" then break
    elseif cmd == "limpar" or cmd == "clear" then
      session = agent.new({ provider = provider, cwd = cwd })
      ui.info("conversa nova")
    elseif cmd == "modelo" or cmd == "model" then
      if rest ~= "" then
        local ok, p = pcall(config.model, rest)
        if ok then provider = p; session:set_provider(p) else ui.info("erro: " .. tostring(p)) end
      end
      ui.info("modelo: " .. provider.ref)
    else ui.info(HELP) end
  end
  if tty then io.stdout:write("\n") end
end

-- Sai com 0 se houve resposta. Sem terminal para perguntar, edicao exige --editar.
function M.ask(args)
  local words, approve_edits, ref = {}, false, nil
  local i = 2
  while args[i] do
    if args[i] == "--editar" then approve_edits = true
    elseif args[i] == "-m" then i = i + 1; ref = args[i] or error("-m precisa de provider/modelo", 0)
    else words[#words + 1] = args[i] end
    i = i + 1
  end
  local prompt = table.concat(words, " ")
  if prompt == "" then error("uso: mico ask [-m provider/modelo] [--editar] \"pergunta\"", 0) end
  local ui = make_ui({ interactive = false, approve_edits = approve_edits, turn = function() return current end })
  local session = agent.new({ provider = config.model(ref), cwd = core.cwd() })
  interrupts()
  return run_turn(session, prompt, ui) and 0 or 1
end

return M
