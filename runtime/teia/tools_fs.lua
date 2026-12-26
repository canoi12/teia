-- teia's own tools, all read-only.
local core = require("teia.core")
local files = require("teia.files")
local outline = require("teia.outline")
local skills = require("teia.skills")
local tools = require("teia.tools")
local util = require("teia.util")

local MAX_BYTES = 24000
local MAX_OUTLINE_BYTES = 512 * 1024
local MORE = "[search stopped at the limit; narrow it down]"

local function is_skills_path(p)
  return type(p) == "string" and (p == "@skills" or p:sub(1, 8) == "@skills/")
end

tools.register({
  name = "read_file", access = "read",
  description = "Reads a text file and returns numbered lines.",
  parameters = {
    path = { type = "string", description = "Path, absolute or relative to the project (or @skills/...)" },
    offset = { type = "integer", description = "First line (default 1)" },
    limit = { type = "integer", description = "Number of lines (default 400)" },
  },
  required = { "path" },
  run = function(a, ctx)
    local s = is_skills_path(a.path) and skills.read(a.path) or files.read(files.resolve(a.path, ctx))
    local first, limit = math.max(1, a.offset or 1), math.max(1, a.limit or 400)
    local out, size, n, more = {}, 0, 0, nil
    for l in files.lines(s) do
      n = n + 1
      if n >= first and not more then
        local text, was_cut = util.cut(l, 2000)
        if n >= first + limit or size > MAX_BYTES then
          more = n
        else
          out[#out + 1] = n .. "\t" .. text .. (was_cut and " [line cut]" or "")
          size = size + #text
        end
      end
    end
    if n == 0 then return "(empty file)" end
    if #out == 0 then return ("(the file has only %d lines)"):format(n) end
    if more then out[#out + 1] = ("[continues: use offset=%d; the file has %d lines]"):format(more, n) end
    return table.concat(out, "\n")
  end,
})

tools.register({
  name = "list_dir", access = "read",
  description = "Lists a directory. Directories end in /.",
  parameters = { path = { type = "string", description = "Directory (default: project root)" } },
  run = function(a, ctx)
    if is_skills_path(a.path) then error("@skills/ cannot be listed; check the system prompt for available skills", 0) end
    local list, out = files.list(files.resolve(a.path, ctx)), {}
    for i, e in ipairs(list) do
      if i > 500 then out[#out + 1] = ("[%d more items]"):format(#list - 500); break end
      out[i] = e.name .. (e.type == "dir" and "/" or e.type == "link" and "@" or "")
    end
    return #out > 0 and table.concat(out, "\n") or "(empty)"
  end,
})

tools.register({
  name = "find_files", access = "read",
  description = "Finds files whose path contains the given text (case-insensitive). Skips .git, node_modules, build and the like.",
  parameters = {
    name = { type = "string", description = "Part of the name or path, e.g. parser or .lua" },
    path = { type = "string", description = "Where to look (default: project root)" },
  },
  required = { "name" },
  run = function(a, ctx)
    local out, partial = files.find(a.name, files.resolve(a.path, ctx), ctx, 200)
    if partial then out[#out + 1] = MORE end
    return #out > 0 and table.concat(out, "\n") or "no files found"
  end,
})

tools.register({
  name = "search_text", access = "read",
  description = "Searches file contents for literal text. Returns file:line: content.",
  parameters = {
    query = { type = "string", description = "Literal text (not a regex)" },
    path = { type = "string", description = "Directory or file (default: project root)" },
    name = { type = "string", description = "Only files whose path contains this, e.g. .lua" },
    ignore_case = { type = "boolean", description = "Case-insensitive" },
  },
  required = { "query" },
  run = function(a, ctx)
    local found, partial, skipped = files.search(a.query, {
      root = files.resolve(a.path, ctx), name = a.name, ignore_case = a.ignore_case, limit = 200, max_bytes = MAX_BYTES,
    }, ctx)
    local out = {}
    for i, m in ipairs(found) do out[i] = ("%s:%d: %s"):format(m.file, m.line, m.text) end
    if partial then out[#out + 1] = MORE end
    if skipped > 0 then out[#out + 1] = ("[%d files that look secret were skipped]"):format(skipped) end
    return #out > 0 and table.concat(out, "\n") or "nothing found"
  end,
})

tools.register({
  name = "outline_file", access = "read",
  description = "Lists functions, classes, types, or headings in a file with 1-based line numbers. Use this before read_file on large files to jump directly to the lines you need.",
  parameters = {
    path = { type = "string", description = "File path" },
  },
  required = { "path" },
  run = function(a, ctx)
    if is_skills_path(a.path) then error("@skills/ files are short; read them with read_file", 0) end
    local full = files.resolve(a.path, ctx, "Outline")
    local st, err = core.stat(full)
    if not st then error(err, 0) end
    if st.type ~= "file" then error(full .. ": not a regular file", 0) end
    if st.size > MAX_OUTLINE_BYTES then
      error(("%s: file too large (%d bytes; max %d)"):format(full, st.size, MAX_OUTLINE_BYTES), 0)
    end
    local raw = util.read_file(full, MAX_OUTLINE_BYTES)
    if not raw then error(full .. ": cannot read file", 0) end
    if raw:sub(1, 8000):find("%z") then error(full .. ": binary file", 0) end
    return outline.format(outline.extract(raw, full))
  end,
})
