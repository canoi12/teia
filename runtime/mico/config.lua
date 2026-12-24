-- Configuracao modular, em ~/.config/mico (ou $MICO_CONFIG_DIR):
--   config.lua            geral: { model = "provider/modelo", max_parallel = 4 }
--   providers/<nome>.lua  um provider por arquivo
--   agents/<nome>.lua     um agente por arquivo
-- Cada arquivo devolve uma tabela. Com o nome de um embutido, so troca os campos
-- informados; com `base = "outro"`, parte de outro item e cria um novo.
local core = require("mico.core")
local M = {}

local function env(name)
  local v = os.getenv(name)
  return v ~= "" and v or nil
end

function M.dir()
  return env("MICO_CONFIG_DIR") or (env("XDG_CONFIG_HOME") or (os.getenv("HOME") or "") .. "/.config") .. "/mico"
end

local function load_table(path)
  local chunk, err = loadfile(path)
  if not chunk then error("configuracao invalida: " .. err, 0) end
  local ok, t = pcall(chunk)
  if not ok then error("configuracao invalida: " .. tostring(t), 0) end
  if type(t) ~= "table" then error("configuracao invalida: " .. path .. " deve devolver uma tabela", 0) end
  return t
end

local GENERAL = { model = "string", max_parallel = "number" }
local general
function M.general()
  if general then return general end
  local path = M.dir() .. "/config.lua"
  local t = core.stat(path) and load_table(path) or {}
  for k, v in pairs(t) do
    if not GENERAL[k] then
      error(("%s: campo desconhecido: %s (providers e agentes ficam em providers/*.lua e agents/*.lua)"):format(path, tostring(k)), 0)
    end
    if type(v) ~= GENERAL[k] then error(("%s: %s deve ser %s"):format(path, k, GENERAL[k]), 0) end
  end
  general = t
  return t
end

-- Junta embutidos e arquivos do usuario de um tipo ("providers" ou "agents").
local function collect(kind)
  local builtin, user, out = {}, {}, {}
  for _, mod in ipairs(core.modules) do
    local name = mod:match("^mico%." .. kind .. "%.(.+)$")
    if name then builtin[name] = require(mod) end
  end
  local dir = M.dir() .. "/" .. kind
  for _, e in ipairs(core.scandir(dir) or {}) do
    local name = e.name:match("^([%w_-]+)%.lua$")
    if name then user[name] = load_table(dir .. "/" .. name .. ".lua") end
  end
  local function resolve(name, seen)
    if out[name] then return out[name] end
    if seen[name] then error(("%s/%s.lua: base circular"):format(dir, name), 0) end
    seen[name] = true
    local t = {}
    local own = user[name]
    local parent = builtin[name]
    if own and own.base then
      if not (builtin[own.base] or user[own.base]) then
        error(("%s/%s.lua: base desconhecida: %s"):format(dir, name, tostring(own.base)), 0)
      end
      parent = own.base == name and builtin[name] or resolve(own.base, seen)
    end
    for _, src in ipairs({ parent or {}, own or {} }) do
      for k, v in pairs(src) do if k ~= "base" then t[k] = v end end
    end
    if parent and own and own.base and own.base ~= name and own.enabled == nil then t.enabled = nil end
    t.name = name
    out[name] = t
    return t
  end
  for name in pairs(builtin) do resolve(name, {}) end
  for name in pairs(user) do resolve(name, {}) end
  for name, t in pairs(out) do if t.enabled == false then out[name] = nil end end
  return out
end

local cache = {}
local function all(kind)
  cache[kind] = cache[kind] or collect(kind)
  return cache[kind]
end

local function sorted_names(t)
  local names = {}
  for name in pairs(t) do names[#names + 1] = name end
  table.sort(names)
  return names
end

function M.agents() return all("agents") end

-- Lista ordenada para exibicao: { name, base_url, model, description, key_env, ready }
function M.providers()
  local out, ps = {}, all("providers")
  for _, name in ipairs(sorted_names(ps)) do
    local p = ps[name]
    out[#out + 1] = { name = name, base_url = p.base_url, model = p.model, description = p.description,
      key_env = p.api_key_env, ready = not p.api_key_env or env(p.api_key_env) ~= nil }
  end
  return out
end

-- Provider pronto para uso, sem exigir modelo.
function M.provider(name)
  local p = all("providers")[name]
  if not p then
    error(("provider desconhecido: %s (disponiveis: %s)"):format(tostring(name), table.concat(sorted_names(all("providers")), ", ")), 0)
  end
  if type(p.base_url) ~= "string" then error("o provider " .. name .. " precisa de base_url", 0) end
  local out = {}
  for k, v in pairs(p) do out[k] = v end
  if p.api_key_env then
    out.api_key = env(p.api_key_env)
    if not out.api_key then error(("o provider %s precisa da variavel de ambiente %s"):format(name, p.api_key_env), 0) end
  end
  out.base_url = p.base_url:gsub("/+$", "")
  return out
end

-- "provider/modelo" (o modelo pode conter /), ou so "provider" se ele tiver modelo padrao.
-- Sem ref: MICO_MODEL, depois `model` de config.lua.
function M.model(ref)
  local base = env("MICO_BASE_URL")
  if not ref and base then -- atalho sem nenhum arquivo
    local model = env("MICO_MODEL") or error("MICO_BASE_URL tambem exige MICO_MODEL", 0)
    return { name = "env", base_url = (base:gsub("/+$", "")), model = model, api_key = env("MICO_API_KEY"), ref = "env/" .. model }
  end
  ref = ref or env("MICO_MODEL") or M.general().model
  if not ref then
    error("escolha um modelo em " .. M.dir() .. '/config.lua:\n\n  return { model = "ollama/qwen3:8b" }\n\n'
      .. "ou use -m provider/modelo. Veja `mico providers` e `mico models <provider>`.", 0)
  end
  local name, model = ref:match("^([^/]+)/(.+)$")
  local p = M.provider(name or ref)
  p.model = model or p.model
  if not p.model then error(("informe o modelo: %s/<modelo> (veja `mico models %s`)"):format(ref, ref), 0) end
  p.ref = p.name .. "/" .. p.model
  return p
end

return M
