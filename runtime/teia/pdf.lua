-- Reading the text of a PDF with the tools of poppler, when they are installed. No PDF parser lives
-- here: pdftotext and pdfinfo do the work, found with util.which or pointed at by TEIA_PDFTOTEXT and
-- TEIA_PDFINFO (a stub in the tests). Nothing of the page or of the editor belongs in this layer.
local core = require("teia.core")
local exec = require("teia.exec")
local util = require("teia.util")

local M = {}

local INFO_TIMEOUT = 10
local TEXT_TIMEOUT = 20
local MAX_TEXT_BYTES = 200 * 1024 -- hard bound on what the program may print
local SCANNED_CHARS = 20 -- fewer non-whitespace characters than this: nothing to read

-- Tests point at a stub without touching the environment. set_binaries(nil) resets it.
local injected

function M.set_binaries(bins)
  injected = bins
end

-- An override must name an existing file: when it does not, the program is missing, never a fallback
-- to PATH, so a test can say "no pdftotext" with one variable.
local function find(env, name)
  local path = os.getenv(env)
  if path and path ~= "" then
    local st = core.stat(path)
    return st and st.type == "file" and path or nil
  end
  return util.which(name)
end

-- { pdftotext = path or nil, pdfinfo = path or nil }.
function M.binaries()
  if injected then return { pdftotext = injected.pdftotext, pdfinfo = injected.pdfinfo } end
  return { pdftotext = find("TEIA_PDFTOTEXT", "pdftotext"), pdfinfo = find("TEIA_PDFINFO", "pdfinfo") }
end

-- "7", "10-20", "1,4,9-12"; a reversed range reads the same as its opposite. With total known, an
-- interval is clamped to it and the ones past it are dropped. Returns intervals, or nil and why the
-- spec was refused (the message goes to the model).
function M.parse_pages(spec, total)
  if type(spec) ~= "string" or not spec:match("%S") then
    return nil, "no pages given; use a page or a range like 3 or 10-20"
  end
  if total and (total < 1 or total ~= math.floor(total)) then total = nil end
  local out = {}
  for part in (spec .. ","):gmatch("([^,]*),") do
    local item = part:match("^%s*(.-)%s*$")
    if item == "" then
      return nil, ("empty page in %q; use 3, 10-20 or a list like 1,4,9-12"):format(spec)
    end
    local first, last = item:match("^(%d+)%s*%-%s*(%d+)$")
    if not first then first, last = item:match("^(%d+)$"), item:match("^(%d+)$") end
    if not first then
      return nil, ("%q is not a page or a range; use 3, 10-20 or a list like 1,4,9-12"):format(item)
    end
    first, last = tonumber(first), tonumber(last)
    if first < 1 or last < 1 then return nil, ("pages start at 1, got %q"):format(item) end
    if first > last then first, last = last, first end
    if total then
      if first <= total then
        if last > total then last = total end
        out[#out + 1] = { first = first, last = last }
      end
    else
      out[#out + 1] = { first = first, last = last }
    end
  end
  if #out == 0 then
    return nil, total and ("the document has only %d pages"):format(total) or "no pages to read"
  end
  return out
end

-- The page count from pdfinfo, or nil when the program is missing, fails or the PDF is encrypted.
-- Never an error: a caller works without it.
function M.info(path)
  local pdfinfo = M.binaries().pdfinfo
  if not pdfinfo then return nil end
  local r = exec({ pdfinfo, path }, { timeout = INFO_TIMEOUT, max_output = 64 * 1024 })
  if not r.ok then return nil end
  return tonumber(r.stdout:match("Pages:%s*(%d+)"))
end

-- The text of pages first..last (1-based) through pdftotext, which writes to stdout with the last
-- argument "-". Returns the text, or nil and why it could not be read.
function M.text(path, first, last, opts)
  opts = opts or {}
  local pdftotext = M.binaries().pdftotext
  if not pdftotext then
    return nil, "pdftotext is not installed; install poppler-utils (it provides pdftotext and pdfinfo) and try again. Nothing else is needed."
  end
  local r = exec({ pdftotext, "-enc", "UTF-8", "-f", tostring(first), "-l", tostring(last), path, "-" },
    { timeout = opts.timeout or TEXT_TIMEOUT, max_output = opts.max_output or MAX_TEXT_BYTES })
  if r.ok then return r.stdout end
  local why = ((r.stderr or "") .. (r.error or "")):lower()
  if why:find("encrypt", 1, true) or why:find("password", 1, true) then
    return nil, "the PDF is encrypted or password-protected; read_pdf cannot read it"
  end
  if r.reason == "output_limit" then
    return nil, ("the text of pages %d-%d is too large to read at once; ask for a smaller page range"):format(first, last)
  end
  local detail = (r.stderr or r.error or ""):gsub("%s+$", "")
  return nil, "pdftotext could not read the PDF: " .. (detail ~= "" and detail or "it may be broken")
end

-- Few or no non-whitespace characters: an empty page or a scanned image, not readable text.
function M.looks_scanned(text)
  if type(text) ~= "string" then return true end
  local _, count = text:gsub("%S", "")
  return count < SCANNED_CHARS
end

return M
