-- Registro de ferramentas oferecidas ao modelo.
local core = require("mico.core")
local M = {}
local tools, order = {}, {}

-- t = { name, description, parameters = {nome = {type, description, ...}}, required = {...},
--       run = function(args, ctx) -> texto }
-- Um error("...", 0) dentro de run volta ao modelo como mensagem de erro.
function M.register(t)
  assert(type(t.name) == "string" and t.name:match("^[%w_-]+$"), "nome de ferramenta invalido")
  assert(type(t.run) == "function", "ferramenta precisa de run")
  if not tools[t.name] then order[#order + 1] = t.name end
  tools[t.name] = t
end

function M.specs()
  local out = {}
  for i, name in ipairs(order) do
    local t = tools[name]
    out[i] = { type = "function", ["function"] = {
      name = name, description = t.description,
      parameters = { type = "object", properties = t.parameters or {}, required = core.json_array(t.required or {}) },
    } }
  end
  return out
end

local function check(t, args)
  for _, k in ipairs(t.required or {}) do
    if args[k] == nil then error("falta o argumento obrigatorio: " .. k, 0) end
  end
  for k, v in pairs(args) do
    local p = (t.parameters or {})[k]
    if not p then error("argumento desconhecido: " .. tostring(k), 0) end
    local want = (p.type == "integer") and "number" or (p.type == "array" or p.type == "object") and "table" or p.type
    if type(v) ~= want then error(("%s deve ser %s"):format(k, p.type), 0) end
  end
end

-- raw e o JSON vindo do modelo. Devolve texto, ok.
function M.call(name, raw, ctx)
  local t = tools[name]
  if not t then return "erro: ferramenta desconhecida: " .. tostring(name), false end
  local args = raw:match("%S") and core.json_decode(raw) or not raw:match("%S") and {} or nil
  if type(args) ~= "table" then return "erro: os argumentos nao sao um objeto JSON valido", false end
  for k, v in pairs(args) do if v == core.null then args[k] = nil end end
  local ok, r = xpcall(function() check(t, args); return t.run(args, ctx) end, function(e) return tostring(e) end)
  if not ok then return "erro: " .. r, false end
  return tostring(r), true
end

return M
