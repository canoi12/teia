-- Ferramentas proprias do mico, todas somente leitura.
local core = require("mico.core")
local future = require("mico.future")
local tools = require("mico.tools")
local util = require("mico.util")

local MAX_BYTES, MAX_FILE, MAX_VISIT = 24000, 2 * 1024 * 1024, 50000
local SKIP = {}
for _, d in ipairs({ ".git", ".hg", ".svn", "node_modules", "target", "build", "dist", "__pycache__", ".venv", "venv", ".cache" }) do SKIP[d] = true end

-- Conteudo lido vai para o provider; o que parece segredo so sai com aprovacao.
local function secret(path)
  local name = path:match("[^/]*$"):lower()
  if name:match("^%.env") and not name:match("example$") and not name:match("sample$") then return true end
  return name:match("%.pem$") or name:match("%.key$") or name:match("^id_%w+$") or name:match("credentials")
    or name:match("^secrets?%.") or name == ".netrc" or name == ".npmrc" or name == ".pgpass"
    or path:find("/.ssh/", 1, true) or path:find("/.gnupg/", 1, true) or path:find("/.aws/", 1, true)
end

local function inside(path, root)
  return path == root or root == "/" or path:sub(1, #root + 1) == root .. "/"
end

-- Caminho real (links resolvidos), com aprovacao quando sai do projeto ou parece segredo.
local function resolve(path, ctx)
  path = path or "."
  if path:find("%z") then error("caminho invalido", 0) end
  if path:sub(1, 2) == "~/" then path = os.getenv("HOME") .. path:sub(2) end
  if path:sub(1, 1) ~= "/" then path = ctx.cwd .. "/" .. path end
  local real, err = core.realpath(path)
  if not real then error(err, 0) end
  local why = not inside(real, assert(core.realpath(ctx.cwd))) and "fora do projeto" or secret(real) and "parece conter segredos"
  if why and not ctx.approve(("Ler %s (%s)?"):format(real, why), "read") then
    error("o usuario nao autorizou ler " .. real .. " (" .. why .. ")", 0)
  end
  return real
end

local function sorted(dir)
  local list, err = core.scandir(dir)
  if not list then return nil, err end
  table.sort(list, function(a, b) return a.name < b.name end)
  return list
end

-- Visita arquivos em profundidade. visit(caminho, relativo) devolve true para parar.
local function walk(root, ctx, visit)
  local n, stopped = 0, false
  local function go(dir, rel)
    for _, e in ipairs(sorted(dir) or {}) do
      if stopped then return end
      local p, r = dir .. "/" .. e.name, rel .. e.name
      if e.type == "dir" then
        if not SKIP[e.name] then go(p, r .. "/") end
      elseif e.type == "file" then
        n = n + 1
        if n % 200 == 0 then future.sleep(0) end -- devolve o controle ao event loop
        if ctx.turn.cancelled then error("cancelado", 0) end
        if n > MAX_VISIT or visit(p, r) then stopped = true end
      end
    end
  end
  go(root, "")
  return n > MAX_VISIT
end

local function slurp(path)
  local st, err = core.stat(path)
  if not st then return nil, err end
  if st.type ~= "file" then return nil, "nao e um arquivo comum" end
  if st.size > MAX_FILE then return nil, ("arquivo grande demais (%d bytes)"):format(st.size) end
  local f, e = io.open(path, "rb")
  if not f then return nil, e end
  local s = f:read("*a") or ""
  f:close()
  if s:sub(1, 8000):find("%z") then return nil, "arquivo binario" end
  return s
end

local function lines(s) return (s == "" or s:sub(-1) == "\n") and s:gmatch("([^\n]*)\n") or (s .. "\n"):gmatch("([^\n]*)\n") end

tools.register({
  name = "read_file",
  description = "Le um arquivo de texto e devolve as linhas numeradas.",
  parameters = {
    path = { type = "string", description = "Caminho, relativo ao projeto ou absoluto" },
    offset = { type = "integer", description = "Primeira linha (padrao 1)" },
    limit = { type = "integer", description = "Quantidade de linhas (padrao 400)" },
  },
  required = { "path" },
  run = function(a, ctx)
    local s, err = slurp(resolve(a.path, ctx))
    if not s then error(a.path .. ": " .. err, 0) end
    local first, limit = math.max(1, a.offset or 1), math.max(1, a.limit or 400)
    local out, size, n, more = {}, 0, 0, nil
    for l in lines(s) do
      n = n + 1
      if n >= first and not more then
        local text, was_cut = util.cut(l, 2000)
        if n >= first + limit or size > MAX_BYTES then
          more = n
        else
          out[#out + 1] = n .. "\t" .. text .. (was_cut and " [linha cortada]" or "")
          size = size + #text
        end
      end
    end
    if n == 0 then return "(arquivo vazio)" end
    if #out == 0 then return ("(o arquivo tem so %d linhas)"):format(n) end
    if more then out[#out + 1] = ("[continua: use offset=%d; o arquivo tem %d linhas]"):format(more, n) end
    return table.concat(out, "\n")
  end,
})

tools.register({
  name = "list_dir",
  description = "Lista um diretorio. Diretorios terminam em /.",
  parameters = { path = { type = "string", description = "Diretorio (padrao: raiz do projeto)" } },
  run = function(a, ctx)
    local list, err = sorted(resolve(a.path, ctx))
    if not list then error(err, 0) end
    local out = {}
    for i, e in ipairs(list) do
      if i > 500 then out[#out + 1] = ("[mais %d itens]"):format(#list - 500); break end
      out[i] = e.name .. (e.type == "dir" and "/" or e.type == "link" and "@" or "")
    end
    return #out > 0 and table.concat(out, "\n") or "(vazio)"
  end,
})

tools.register({
  name = "find_files",
  description = "Procura arquivos cujo caminho contem o texto dado (sem diferenciar maiusculas). Ignora .git, node_modules, build e afins.",
  parameters = {
    name = { type = "string", description = "Trecho do nome ou caminho, ex.: parser ou .lua" },
    path = { type = "string", description = "Onde procurar (padrao: raiz do projeto)" },
  },
  required = { "name" },
  run = function(a, ctx)
    local want, out = a.name:lower(), {}
    local partial = walk(resolve(a.path, ctx), ctx, function(_, rel)
      if rel:lower():find(want, 1, true) then out[#out + 1] = rel end
      return #out >= 200
    end)
    if #out >= 200 or partial then out[#out + 1] = "[busca interrompida no limite; refine]" end
    return #out > 0 and table.concat(out, "\n") or "nenhum arquivo encontrado"
  end,
})

tools.register({
  name = "search_text",
  description = "Busca um texto literal no conteudo dos arquivos. Devolve arquivo:linha: conteudo.",
  parameters = {
    query = { type = "string", description = "Texto literal (nao e regex)" },
    path = { type = "string", description = "Diretorio ou arquivo (padrao: raiz do projeto)" },
    name = { type = "string", description = "So arquivos cujo caminho contem isto, ex.: .lua" },
    ignore_case = { type = "boolean", description = "Ignora maiusculas/minusculas" },
  },
  required = { "query" },
  run = function(a, ctx)
    if a.query == "" then error("query vazia", 0) end
    local q = a.ignore_case and a.query:lower() or a.query
    local out, size, skipped = {}, 0, 0
    local function visit(path, rel)
      if a.name and not rel:lower():find(a.name:lower(), 1, true) then return end
      if secret(path) then skipped = skipped + 1; return end
      local s = slurp(path)
      if not s then return end
      if not (a.ignore_case and s:lower() or s):find(q, 1, true) then return end
      local n = 0
      for l in lines(s) do
        n = n + 1
        if (a.ignore_case and l:lower() or l):find(q, 1, true) then
          out[#out + 1] = ("%s:%d: %s"):format(rel, n, util.cut(l, 300))
          size = size + #out[#out]
          if #out >= 200 or size > MAX_BYTES then return true end
        end
      end
    end
    local root = resolve(a.path, ctx)
    local partial
    if core.stat(root).type == "file" then visit(root, a.path) else partial = walk(root, ctx, visit) end
    if #out >= 200 or size > MAX_BYTES or partial then out[#out + 1] = "[busca interrompida no limite; refine]" end
    if skipped > 0 then out[#out + 1] = ("[%d arquivos com cara de segredo foram ignorados]"):format(skipped) end
    return #out > 0 and table.concat(out, "\n") or "nada encontrado"
  end,
})
