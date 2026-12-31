-- Structural code-outline extractor for large files.
local util = require("teia.util")

local M = {}
local MAX_SYMBOLS = 200

local EXT_LANG = {
  lua = "lua",
  js = "js", mjs = "js", cjs = "js", jsx = "js", ts = "js", tsx = "js",
  py = "py",
  rs = "rs",
  c = "c", h = "c", cpp = "c", cc = "c", hpp = "c",
  go = "go",
  md = "md",
  sh = "sh", bash = "sh",
}

local C_SKIP = {
  ["if"] = true, ["for"] = true, ["while"] = true, ["switch"] = true, ["return"] = true,
  ["else"] = true, ["do"] = true, ["sizeof"] = true, ["typeof"] = true, ["typedef"] = true,
}

local function detect_lang(path_or_ext)
  if type(path_or_ext) ~= "string" then return nil end
  local low = path_or_ext:lower()
  local ext = low:match("%.([^./\\]+)$")
  if not ext and not low:find("[./\\]") then ext = low end
  return ext and EXT_LANG[ext] or nil
end

local function each_line(s)
  if s == "" then return function() return nil end end
  local pos, len = 1, #s
  return function()
    if pos > len then return nil end
    local nl = s:find("\n", pos, true)
    local line
    if nl then
      line = s:sub(pos, nl - 1)
      pos = nl + 1
    else
      line = s:sub(pos)
      pos = len + 1
    end
    return (line:gsub("\r$", ""))
  end
end

local function strip_brace(s) return (s:gsub("%s*{%s*$", "")) end

local function match_lua(t)
  local name = t:match("^local%s+function%s+([%w_.:]+)") or t:match("^function%s+([%w_.:]+)")
  if name then return "fn", t, name end
  name = t:match("^local%s+([%w_]+)%s*=%s*function%s*%(") or t:match("^([%w_.]+)%s*=%s*function%s*%(")
  if name then return "fn", t, name end
end

local function match_js(t)
  local p = t:gsub("^export%s+", ""):gsub("^default%s+", ""):gsub("^declare%s+", "")
  local q = p:gsub("^async%s+", "")
  local name = q:match("^function%*?%s+([%w_$]+)")
  if name or q:match("^function%*?%s*%(") then
    return "fn", strip_brace(t), name or (t:match("^export%s+default%s+") and "default" or nil)
  end
  local cls = p:gsub("^abstract%s+", "")
  name = cls:match("^class%s+([%w_$]+)")
  if name then return "class", strip_brace(t), name end
  name = p:match("^interface%s+([%w_$]+)")
  if name then return "interface", strip_brace(t), name end
  name = p:match("^type%s+([%w_$]+)%s*[=<]")
  if name then return "type", strip_brace(t), name end
  local vname, rhs = p:match("^const%s+([%w_$]+)%s*=%s*(.+)$")
  if not vname then vname, rhs = p:match("^let%s+([%w_$]+)%s*=%s*(.+)$") end
  if not vname then vname, rhs = p:match("^var%s+([%w_$]+)%s*=%s*(.+)$") end
  if rhs then
    rhs = rhs:gsub("^async%s+", "")
    local _, rest = rhs:match("^(%b())(.*)$")
    if rest and (rest:match("^%s*=>") or rest:match("^%s*:[^=]+=>")) then
      return "fn", strip_brace(t), vname
    end
  end
end

local function match_py(t)
  local name = t:match("^async%s+def%s+([%w_]+)") or t:match("^def%s+([%w_]+)")
  if name then return "fn", t, name end
  name = t:match("^class%s+([%w_]+)")
  if name then return "class", t, name end
end

local function match_rs(t)
  local p = t:gsub("^pub%s*%b()%s*", ""):gsub("^pub%s+", "")
  p = p:gsub("^unsafe%s+", ""):gsub("^async%s+", "")
  local fn_p = p:gsub("^const%s+", "")
  local name = fn_p:match("^fn%s+([%w_]+)")
  if name then return "fn", strip_brace(t), name end
  for _, kw in ipairs({ "struct", "enum", "trait", "mod" }) do
    name = p:match("^" .. kw .. "%s+([%w_]+)")
    if name then return kw, strip_brace(t), name end
  end
  if p:match("^impl[%s<]") then
    local impl_name = p:match("^impl%s+([%w_:]+)") or p:match("^impl%s*%b<>%s*([%w_:]+)")
    return "impl", strip_brace(t), impl_name
  end
end

local function match_c(t, raw)
  local macro_name = t:match("^#%s*define%s+([%w_]+)")
  if macro_name then return "macro", (t:gsub("%s*\\%s*$", "")), macro_name end
  local td, kw, rest = t:match("^(typedef%s+)([%w_]+)%s+(.*)$")
  if not kw then kw, rest = t:match("^([%w_]+)%s+(.*)$") end
  if kw == "struct" or kw == "enum" or kw == "union" or kw == "class" then
    local has_name = rest:match("^([%w_]+)")
    local paren, brace = t:find("(", 1, true), t:find("{", 1, true)
    local is_fn = not td and paren and (not brace or paren < brace)
    if has_name and not is_fn and (td or not t:match(";%s*$")) then
      return kw, strip_brace(t), has_name
    end
  end
  if raw:match("^%s") or t == "" or t:match("^[#/*}\"]") or t:match(";%s*$") then return end
  local pre = t:match("^(.-)%(")
  if not pre or pre == "" or pre:find("[;=\"]") then return end
  local first, callee = pre:match("^([%w_]+)"), pre:match("([%w_]+)%s*$")
  if not callee or C_SKIP[first] or C_SKIP[callee] then return end
  return "fn", strip_brace(t), pre:match("([%w_:]+)%s*$")
end

local function match_go(t)
  if t:match("^func%s+") then
    local recv, mname = t:match("^func%s*(%b())%s*([%w_]+)")
    local name
    if recv and mname then
      local rtype = recv:match("([%w_]+)%s*%)$")
      name = rtype and (rtype .. "." .. mname) or mname
    else
      name = t:match("^func%s+([%w_]+)")
    end
    return "fn", strip_brace(t), name
  end
  local name, rest = t:match("^type%s+([%w_]+)(.*)$")
  if rest then
    if rest:match("%f[%w]struct%f[%W]") then return "struct", strip_brace(t), name end
    if rest:match("%f[%w]interface%f[%W]") then return "interface", strip_brace(t), name end
  end
end

local function match_sh(t)
  local name = t:match("^function%s+([%w_-]+)") or t:match("^([%w_-]+)%s*%(%s*%)%s*{?%s*$")
  if name then return "fn", strip_brace(t), name end
end

local MATCHERS = { lua = match_lua, js = match_js, py = match_py, rs = match_rs, c = match_c, go = match_go, sh = match_sh }

function M.extract(text, path_or_ext)
  local lang = detect_lang(path_or_ext)
  local symbols, total, truncated = {}, 0, false
  local fence_char, fence_len
  local matcher = lang and MATCHERS[lang]

  for raw in each_line(text or "") do
    total = total + 1
    if lang and not truncated then
      local t = raw:match("^%s*(.-)%s*$")
      local kind, sig, name
      if lang == "md" then
        local fence = t:match("^(`+)") or t:match("^(~+)")
        if fence and #fence >= 3 then
          if not fence_char then
            fence_char, fence_len = fence:sub(1, 1), #fence
          elseif fence:sub(1, 1) == fence_char and #fence >= fence_len and t:match("^" .. fence_char .. "+%s*$") then
            fence_char, fence_len = nil, nil
          end
        elseif not fence_char then
          local hashes, title = t:match("^(#+)%s+(.+)$")
          if hashes and #hashes >= 1 and #hashes <= 4 and title ~= "" then
            kind, sig, name = "h" .. #hashes, t, title
          end
        end
      elseif t ~= "" then
        kind, sig, name = matcher(t, raw)
      end
      if kind then
        if #symbols >= MAX_SYMBOLS then
          truncated = true
        else
          symbols[#symbols + 1] = { line = total, kind = kind, sig = util.oneline(sig, 120), name = name }
        end
      end
    end
  end

  return { total_lines = total, symbols = symbols, truncated = truncated }
end

function M.format(res)
  if #res.symbols == 0 then
    return ("%d lines, no structural symbols found"):format(res.total_lines)
  end
  local out = { ("%d lines, %d symbols:"):format(res.total_lines, #res.symbols) }
  for i, s in ipairs(res.symbols) do
    out[i + 1] = ("L%d  %s  %s"):format(s.line, s.kind, s.sig)
  end
  if res.truncated then
    out[#out + 1] = ("[truncated at %d symbols]"):format(MAX_SYMBOLS)
  end
  return table.concat(out, "\n")
end

return M
