-- Text of a recording while it is still being made. Whisper reads whole pieces, so the audio since
-- the last pause is read again and again (`partial`), and a pause settles it (`settled`). Whisper errs
-- less with more around each word: settled pieces are read once more together, up to 25 s at a time.
local core = require("teia.core")
local exec = require("teia.exec")
local future = require("teia.future")
local util = require("teia.util")

local RATE = 32000 -- bytes per second: 16 kHz, 16 bits
local FRAME = 1600 -- bytes: 50 ms
local MIN_NEW = RATE * 0.5
local MIN_PIECE, MIN_PAUSE = 50, 10 -- frames: a pause of 0.5 s ends a piece of 2.5 s or more
local LONG_PAUSE = 30 -- frames: ends a shorter one too
local MAX_PIECE = 240 -- frames: 12 s
local MAX_GROUP = RATE * 25 -- Whisper takes up to 30 s at once
local QUIET = 80 -- of 32768: below this nobody speaks
local CONTEXT = 200 -- bytes of settled text given back to Whisper

local M = {}
local Session = {}
Session.__index = Session

local function levels(pcm)
  local out = {}
  for f = 1, math.floor(#pcm / FRAME) do
    local sum, n = 0, 0
    for i = (f - 1) * FRAME + 1, f * FRAME, 8 do -- one sample in four is enough for loudness
      local lo, hi = pcm:byte(i, i + 1)
      local v = lo + hi * 256
      if v >= 32768 then v = v - 65536 end
      sum, n = sum + v * v, n + 1
    end
    out[f] = math.sqrt(sum / n)
  end
  return out
end

-- Where to end the piece, in bytes; nil to wait for more. The second result says nobody spoke.
function M.cut(pcm)
  local lv = levels(pcm)
  if #lv == 0 then return nil, true end
  local sorted = { unpack(lv) }
  table.sort(sorted)
  local floor, loud = sorted[math.ceil(#sorted * 0.1)], sorted[math.max(1, #sorted - 2)] -- one click is not speech
  if loud < QUIET then return nil, true end
  local limit, run, best = math.max(QUIET, floor + (loud - floor) * 0.15), 0, nil
  local spoken = 0
  for f = 1, math.min(#lv, MAX_PIECE) do
    if lv[f] < limit then run = run + 1 else run, spoken = 0, spoken + 1 end
    if spoken > 2 and run >= (f - run >= MIN_PIECE and MIN_PAUSE or LONG_PAUSE) then best = f - math.floor(run / 2) end
  end
  if not best and #lv >= MAX_PIECE then -- no pause: the quietest moment of the second half
    for f = MAX_PIECE / 2, MAX_PIECE - 1 do
      if not best or lv[f] + lv[f + 1] < lv[best] + lv[best + 1] then best = f end
    end
  end
  return best and best * FRAME, false
end

local function clean(text)
  return (util.utf8(text):gsub("%[BLANK_AUDIO%]", ""):gsub("%s+", " "):match("^%s*(.-)%s*$"))
end

local function join(a, b) return a == "" and b or b == "" and a or a .. " " .. b end

function Session:read(pcm, before, careful)
  local tail = before
  if #tail > CONTEXT then tail = tail:sub(-CONTEXT):match("%s(.*)$") or "" end
  local text, err = self.transcribe(pcm, join(self.terms, tail), careful)
  if not text then error(err, 0) end
  return clean(text)
end

-- Replaces the text of the settled pieces by a careful reading of all of them, with `more` after them.
function Session:reread(more)
  local pcm = self.group .. (more or "")
  if #pcm > 0 then self.before = join(self.before, self:read(pcm, self.before, true)) end
  self.group, self.settled = "", self.before
end

function Session:step(last)
  self.pcm = self.pcm .. table.concat(self.fresh)
  self.fresh, self.fresh_bytes = {}, 0
  while true do
    local cut, silent = M.cut(self.pcm)
    if silent then
      if last then self:reread() end
      self.pcm, self.partial = self.pcm:sub(-RATE), "" -- the start of a word may be in it
      return
    elseif last and #self.group + #self.pcm <= MAX_GROUP then
      self:reread(self.pcm)
      self.partial = ""
      return
    elseif cut then
      if #self.group + cut > MAX_GROUP then self:reread() end
      local piece = self.pcm:sub(1, cut)
      self.settled = join(self.settled, self:read(piece, self.settled))
      self.group, self.pcm, self.partial = self.group .. piece, self.pcm:sub(cut + 1), ""
    elseif last then
      self:reread() -- too long together: the rest goes alone
      self:reread(self.pcm)
      self.partial = ""
      return
    else
      self.partial = self:read(self.pcm, self.settled)
      return
    end
  end
end

function Session:run()
  while true do
    local last = self.ended
    if last or self.fresh_bytes >= MIN_NEW then
      self:step(last)
      if last then return end
    else
      self.wake = future.new()
      self.wake:wait_done()
    end
  end
end

local function wake(self) if self.wake then self.wake:resolve(true) end end

function Session:feed(raw)
  if self.proc then self.proc:write(raw) end
end

-- raw: the file with the whole recording, which gives what the decoder still had not. Returns the
-- whole text, or nil and an error. Only inside a task.
function Session:finish(raw)
  self.closing = true
  if self.proc then self.proc:kill() end
  local r = exec({ self.ffmpeg, "-loglevel", "error", "-i", raw, "-ar", "16000", "-ac", "1", "-f", "s16le", "pipe:1" }, { timeout = 30 })
  if not r.ok then self.broken = "ffmpeg failed: " .. util.oneline(r.stderr ~= "" and r.stderr or tostring(r.error or r.reason or r.code), 200) end
  self.fresh[#self.fresh + 1] = r.stdout:sub(self.decoded + 1)
  self.ended = true
  wake(self)
  self.done:wait_done()
  local ok, err = self.done.value[1], self.done.value[2]
  if not ok then return nil, tostring(err) end
  if self.broken then return nil, self.broken end
  return self.settled
end

-- opts: { ffmpeg, terms, transcribe = function(pcm, prompt, careful) -> text | nil, err }
function M.new(opts)
  local self = setmetatable({
    terms = opts.terms or "", transcribe = opts.transcribe,
    ffmpeg = opts.ffmpeg, decoded = 0, settled = "", partial = "", pcm = "",
    before = "", group = "", -- text already read carefully; audio of the settled pieces after it
    fresh = {}, fresh_bytes = 0,
  }, Session)
  local err
  self.proc, err = core.process({
    argv = util.resolve_argv({ opts.ffmpeg, "-loglevel", "error", "-fflags", "nobuffer", "-probesize", "4096", "-analyzeduration", "0",
      "-i", "pipe:0", "-ar", "16000", "-ac", "1", "-f", "s16le", "-flush_packets", "1", "pipe:1" }),
    stdin = true,
    idle_ms = 30 * 1000, -- the page went away in the middle of a recording
    on_stdout = function(s)
      if self.closing then return end
      self.decoded = self.decoded + #s
      self.fresh[#self.fresh + 1] = s
      self.fresh_bytes = self.fresh_bytes + #s
      if self.fresh_bytes >= MIN_NEW then wake(self) end
    end,
    on_exit = function() self.proc = nil end,
  })
  if not self.proc then return nil, err end
  self.done = future.go(function() self:run() end)
  return self
end

return M
