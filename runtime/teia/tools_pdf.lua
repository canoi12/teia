-- read_pdf: the text of a PDF, page by page, through the tools of poppler (see pdf.lua).
local core = require("teia.core")
local files = require("teia.files")
local pdf = require("teia.pdf")
local tools = require("teia.tools")
local util = require("teia.util")

local MAX_PAGES = 20
local MAX_CHARS = 60000
local DEFAULT_PAGES = "1-5"

local function page_list(pages)
  local out = {}
  for i, p in ipairs(pages) do
    out[i] = p.first == p.last and tostring(p.first) or ("%d-%d"):format(p.first, p.last)
  end
  return table.concat(out, ",")
end

local function page_count(pages)
  local n = 0
  for _, p in ipairs(pages) do n = n + (p.last - p.first + 1) end
  return n
end

tools.register({
  name = "read_pdf", access = "read",
  description = "Reads the text of a PDF page by page. It only reads PDFs with embedded text; a scanned PDF has none.",
  parameters = {
    path = { type = "string", description = "A .pdf file, absolute or relative to the project" },
    pages = { type = "string", description = "A page, a range or a list: 7, 10-20, 1,4,9-12. Default: the first 5. Read a small range first, then check the page count to choose the rest (max 20 at a time)." },
  },
  required = { "path" },
  run = function(a, ctx)
    if a.path:lower():sub(-4) ~= ".pdf" then
      error(("not a .pdf file: %s (read_pdf reads PDFs only; use read_file for text)"):format(a.path), 0)
    end
    if not pdf.binaries().pdftotext then
      error("pdftotext is not installed; install poppler-utils (it provides pdftotext and pdfinfo) and try again. Nothing else is needed.", 0)
    end
    local full = files.resolve(a.path, ctx)
    local st = core.stat(full)
    if not st then error(full .. ": no such file", 0) end
    if st.type ~= "file" then error(full .. ": not a regular file (it is a " .. st.type .. ")", 0) end

    -- Best effort: without pdfinfo the page count is unknown and the caller still works.
    local total = pdf.info(full)
    local pages, err = pdf.parse_pages(a.pages or DEFAULT_PAGES, total)
    if not pages then error(err, 0) end
    local n = page_count(pages)
    if n > MAX_PAGES then
      error(("read_pdf reads at most %d pages at a time, and you asked for %d; ask for a smaller range (each call costs context)")
        :format(MAX_PAGES, n), 0)
    end

    local head = ("%s: %s %s%s"):format(full, n == 1 and "page" or "pages", page_list(pages),
      total and (" of " .. total) or "")
    local parts = {}
    for i, p in ipairs(pages) do
      local text, why = pdf.text(full, p.first, p.last)
      if not text then error(why, 0) end
      parts[i] = text
    end
    local body = table.concat(parts, "\n")

    if pdf.looks_scanned(body) then
      return head .. "\n\nno extractable text: this is likely a scanned or image-only PDF, whose pages are pictures. "
        .. "read_pdf can only read PDFs with embedded text, so say this to the user instead of guessing."
    end

    -- The model's output budget, within a ceiling of our own: a read costs context like any other.
    local cap = math.min(ctx.max_output or MAX_CHARS, MAX_CHARS)
    local text, cut = util.cut(body, cap)
    local out = { head, "", text }
    if cut then
      out[#out + 1] = ""
      out[#out + 1] = ("[text cut: %d characters dropped; ask for a smaller page range to read the rest]"):format(#body - #text)
    end
    return table.concat(out, "\n")
  end,
})
