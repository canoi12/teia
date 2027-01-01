-- Line-by-line syntax highlighter for terminal code blocks.
-- Pure, no I/O, linear time per line; uses only theme styles:
--   dim          comments
--   ok           strings
--   accent       numbers and shell variables
--   bold accent  language keywords
--   key          function calls (name()
--   code         everything else (and unknown languages)

local theme = require("teia.term.theme")

local M = {}

local function word_set(list)
  local s = {}
  for i = 1, #list do s[list[i]] = true end
  return s
end

local LUA_SPEC = {
  line_comment = "--",
  strings = { ['"'] = true, ["'"] = true },
  keywords = word_set({
    "local", "function", "end", "if", "then", "for", "while", "return",
    "nil", "true", "false", "do", "and", "or", "not", "elseif", "else",
    "in", "repeat", "until", "break", "goto",
  }),
}

local C_SPEC = {
  line_comment = "//",
  block_comment = true,
  strings = { ['"'] = true, ["'"] = true },
  keywords = word_set({
    "int", "char", "void", "return", "if", "else", "for", "while",
    "struct", "static", "const", "long", "short", "unsigned", "signed",
    "double", "float", "typedef", "enum", "union", "switch", "case",
    "break", "continue", "default", "sizeof", "NULL",
  }),
}

local SH_SPEC = {
  line_comment = "#",
  strings = { ['"'] = true, ["'"] = false, ["`"] = true }, -- false = no backslash escape in single quotes
  dollar = true,
  keywords = word_set({
    "if", "then", "fi", "elif", "else", "for", "in", "do", "done",
    "while", "until", "case", "esac", "function", "echo", "export",
    "local", "return", "exit", "true", "false",
  }),
}

local JS_SPEC = {
  line_comment = "//",
  block_comment = true,
  strings = { ['"'] = true, ["'"] = true, ["`"] = true },
  keywords = word_set({
    "const", "let", "var", "function", "return", "if", "else", "for",
    "while", "class", "new", "import", "export", "from", "async",
    "await", "try", "catch", "throw", "null", "undefined", "true", "false",
  }),
}

local PY_SPEC = {
  line_comment = "#",
  strings = { ['"'] = true, ["'"] = true },
  keywords = word_set({
    "def", "class", "if", "else", "elif", "for", "while", "return",
    "import", "from", "as", "in", "is", "not", "and", "or",
    "None", "True", "False", "try", "except", "finally", "with",
    "pass", "break", "continue", "lambda", "yield",
  }),
}

local LANGS = {
  lua = LUA_SPEC,
  c = C_SPEC, h = C_SPEC, cpp = C_SPEC, ["c++"] = C_SPEC, cc = C_SPEC, cxx = C_SPEC,
  sh = SH_SPEC, bash = SH_SPEC, zsh = SH_SPEC, shell = SH_SPEC, console = SH_SPEC,
  js = JS_SPEC, javascript = JS_SPEC, ts = JS_SPEC, typescript = JS_SPEC, jsx = JS_SPEC, tsx = JS_SPEC,
  py = PY_SPEC, python = PY_SPEC,
}

local function resolve_lang(lang)
  if type(lang) ~= "string" then return nil end
  local name = lang:match("^%s*(%S+)")
  if not name then return nil end
  return LANGS[name:lower()]
end

function M.lang(lang)
  return resolve_lang(lang) ~= nil
end

local function is_ident_start(b)
  return (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95
end

local function is_digit(b)
  return b >= 48 and b <= 57
end

local function is_ident_cont(b)
  return is_ident_start(b) or is_digit(b)
end

local function is_hex(b)
  return is_digit(b) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102)
end

local function scan_string(s, i, quote_b, allow_esc)
  local n = #s
  local j = i + 1
  while j <= n do
    local b = s:byte(j)
    if allow_esc and b == 92 then -- '\'
      j = j + 2
    elseif b == quote_b then
      return j
    else
      j = j + 1
    end
  end
  return n
end

local function scan_number(s, i)
  local n = #s
  local j = i
  if s:byte(i) == 48 and (s:byte(i + 1) == 120 or s:byte(i + 1) == 88) and is_hex(s:byte(i + 2) or 0) then
    j = i + 2
    while j <= n and (is_hex(s:byte(j)) or s:byte(j) == 95) do j = j + 1 end
    return j - 1
  end
  while j <= n and (is_digit(s:byte(j)) or s:byte(j) == 95) do j = j + 1 end
  if j < n and s:byte(j) == 46 and is_digit(s:byte(j + 1)) then
    j = j + 1
    while j <= n and (is_digit(s:byte(j)) or s:byte(j) == 95) do j = j + 1 end
  end
  if j <= n and (s:byte(j) == 101 or s:byte(j) == 69) then
    local k = j + 1
    if k <= n and (s:byte(k) == 43 or s:byte(k) == 45) then k = k + 1 end
    if k <= n and is_digit(s:byte(k)) then
      j = k
      while j <= n and (is_digit(s:byte(j)) or s:byte(j) == 95) do j = j + 1 end
    end
  end
  return j - 1
end

function M.line(lang, text, th)
  th = th or theme
  text = tostring(text or "")
  if text == "" then return "" end

  local spec = resolve_lang(lang)
  if not spec then return th.paint("code", text) end

  local out = {}
  local plain_start = nil
  local i, n = 1, #text

  local function flush_plain(up_to)
    if plain_start and plain_start <= up_to then
      out[#out + 1] = th.paint("code", text:sub(plain_start, up_to))
      plain_start = nil
    end
  end

  local function emit(s, e, style)
    flush_plain(s - 1)
    out[#out + 1] = th.paint(style, text:sub(s, e))
    i = e + 1
  end

  local lc = spec.line_comment
  local lc_len = lc and #lc or 0

  while i <= n do
    local b = text:byte(i)
    local ch = text:sub(i, i)

    if lc and text:sub(i, i + lc_len - 1) == lc then
      emit(i, n, "dim")
    elseif spec.block_comment and b == 47 and text:byte(i + 1) == 42 then -- '/*'
      local _, ce = text:find("*/", i + 2, true)
      emit(i, ce or n, "dim")
    elseif spec.strings[ch] ~= nil then
      local e = scan_string(text, i, b, spec.strings[ch])
      emit(i, e, "ok")
    elseif spec.dollar and b == 36 then -- '$'
      if text:byte(i + 1) == 123 then -- '${...}'
        local close = text:find("}", i + 2, true)
        emit(i, close or n, "accent")
      elseif is_ident_start(text:byte(i + 1) or 0) then
        local e = i + 1
        while e < n and is_ident_cont(text:byte(e + 1)) do e = e + 1 end
        emit(i, e, "accent")
      else
        plain_start = plain_start or i
        i = i + 1
      end
    elseif is_digit(b) then
      local e = scan_number(text, i)
      emit(i, e, "accent")
    elseif is_ident_start(b) then
      local e = i
      while e < n and is_ident_cont(text:byte(e + 1)) do e = e + 1 end
      local word = text:sub(i, e)
      if spec.keywords[word] then
        emit(i, e, "bold accent")
      elseif text:byte(e + 1) == 40 then -- '('
        emit(i, e, "key")
      else
        plain_start = plain_start or i
        i = e + 1
      end
    else
      plain_start = plain_start or i
      i = i + 1
    end
  end

  flush_plain(n)
  return table.concat(out)
end

return M
