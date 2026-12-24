-- Pergunta a mesma coisa a dois agentes em paralelo e pede a um terceiro que consolide.
-- uso: mico examples/duas_opinioes.lua "pergunta" [diretorio] [modelo do opencode]
local pergunta = assert(arg[1], 'uso: mico duas_opinioes.lua "pergunta" [diretorio] [modelo do opencode]')
local cwd = arg[2]

local respostas = mico.wait_all({
  mico.spawn("claude", { prompt = pergunta, cwd = cwd, model = "sonnet", timeout = 300 }),
  mico.spawn("opencode", { prompt = pergunta, cwd = cwd, model = arg[3], timeout = 300, idle_timeout = 90 }),
})

local partes = {}
for _, r in ipairs(respostas) do
  print(("[%s] %s em %.1fs%s"):format(r.agent, r.status, r.duration, r.error and " - " .. r.error or ""))
  if r.ok then partes[#partes + 1] = ("## Resposta de %s\n%s"):format(r.agent, r.text) end
end
if #partes == 0 then error("nenhum agente respondeu", 0) end
if #partes == 1 then print("\n" .. partes[1]); return end

local final = mico.spawn("claude", {
  cwd = cwd, model = "sonnet", timeout = 300,
  prompt = "Pergunta: " .. pergunta .. "\n\n" .. table.concat(partes, "\n\n")
    .. "\n\nConsolide em uma unica resposta e aponte onde as duas discordam.",
}):wait()
print("\n" .. (final.text or final.error))
return final.ok and 0 or 1
