-- Keeps one whisper-server (whisper.cpp) with its model loaded, for live dictation. Without a GPU
-- it is stopped again: voice.lua then runs whisper-cli for each recording, as it does by default.
local core = require("teia.core")
local future = require("teia.future")
local util = require("teia.util")

local LOAD_SECONDS = 60
local RETRY_MS = 60 * 1000
local REPLY_SECONDS = 60

local M = {}
local current -- { key, proc, base, state = "loading" | "ready" | "failed", error, gpu }

function M.find_bin(explicit)
  explicit = os.getenv("TEIA_WHISPER_SERVER") or explicit
  local function file(path)
    local st = core.stat(path)
    return st and st.type == "file" and path or nil
  end
  if explicit and explicit ~= "" then
    if explicit:find("/", 1, true) then return file(explicit) end
    return util.which(explicit)
  end
  local home, exe = util.home() or "", util.is_windows and ".exe" or ""
  return util.which("whisper-server") or file(home .. "/.local/bin/whisper-server" .. exe)
    or file(home .. "/Sources/whisper.cpp/build-vulkan/bin/whisper-server" .. exe)
    or file(home .. "/Sources/whisper.cpp/build/bin/whisper-server" .. exe)
end

local function fail(srv, reason)
  if srv.state == "failed" then return end
  srv.state, srv.error, srv.failed_at = "failed", reason, core.hrtime()
  if srv.proc then srv.proc:kill() end
end

local function launch(want, key)
  -- whisper-server has no authentication and answers any origin: only who knows the path reaches it.
  local a, b = assert(core.random(2)):byte(1, 2)
  local port, path = 20000 + (a * 256 + b) % 30000, "/" .. util.random_hex()
  local srv = { key = key, state = "loading", base = ("http://127.0.0.1:%d%s"):format(port, path), log = "" }
  local argv = { want.bin, "-m", want.model, "-l", want.lang, "-t", tostring(want.threads),
    "--host", "127.0.0.1", "--port", tostring(port), "--request-path", path }
  if type(want.vad) == "string" then
    argv[#argv + 1] = "--vad"
    argv[#argv + 1] = "-vm"
    argv[#argv + 1] = want.vad
  end
  local err
  srv.proc, err = core.process({
    argv = util.resolve_argv(argv),
    on_stderr = function(s)
      if srv.state ~= "loading" then return end
      srv.log = (srv.log .. s):sub(-16384)
      srv.gpu = srv.gpu or srv.log:match("whisper_backend_init_gpu: using (%S+) backend")
    end,
    on_exit = function() fail(srv, "whisper-server stopped") end,
  })
  if not srv.proc then
    fail(srv, err)
    return srv
  end
  future.go(function()
    local deadline = core.hrtime() + LOAD_SECONDS * 1000
    while srv.state == "loading" do
      if util.http_get(srv.base .. "/health") == 200 and srv.state == "loading" then
        if not srv.gpu then return fail(srv, "no GPU found by whisper-server") end
        srv.state, srv.log = "ready", ""
      elseif core.hrtime() > deadline then
        return fail(srv, "whisper-server took too long to load")
      else
        future.sleep(0.2)
      end
    end
  end)
  return srv
end

-- want: { bin, model, lang, threads, vad }, or nil to unload the model. The same request again
-- only starts what failed a while ago.
function M.sync(want)
  local key = want and table.concat({ want.bin, want.model, want.lang, want.threads, tostring(want.vad) }, "\0")
  if current and current.key == key
    and not (current.state == "failed" and core.hrtime() - current.failed_at > RETRY_MS) then return end
  if current then fail(current, "replaced") end
  current = want and launch(want, key) or nil
end

function M.ready() return current ~= nil and current.state == "ready" end

function M.status()
  if not current then return { state = "off" } end
  return { state = current.state, gpu = current.gpu, error = current.error }
end

local function u32(n)
  return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

local function wav(pcm)
  return "RIFF" .. u32(36 + #pcm) .. "WAVEfmt " .. u32(16) .. "\1\0\1\0" .. u32(16000) .. u32(32000)
    .. "\2\0\16\0data" .. u32(#pcm) .. pcm
end

-- pcm: 16 kHz mono, 16 bits. careful: slower, with fewer errors. Returns the text, or nil and an error. Only inside a task.
function M.transcribe(pcm, prompt, lang, careful)
  local srv = current
  if not (srv and srv.state == "ready") then return nil, "whisper-server is not ready" end
  local boundary, parts = "teia" .. util.random_hex(), {}
  local function field(name, value, extra)
    parts[#parts + 1] = ('--%s\r\nContent-Disposition: form-data; name="%s"%s\r\n\r\n'):format(boundary, name, extra or "")
    parts[#parts + 1] = value
    parts[#parts + 1] = "\r\n"
  end
  field("response_format", "text")
  field("no_timestamps", "true")
  field("language", lang)
  field("prompt", prompt)
  -- The encoder always works on 30 s (1500 steps) unless told less: most of the time of a short piece.
  field("audio_ctx", tostring(careful and 1500 or math.min(1500, math.max(512, math.ceil(#pcm / 32000 * 50) + 128))))
  field("file", wav(pcm), '; filename="audio.wav"\r\nContent-Type: audio/wav')
  parts[#parts + 1] = "--" .. boundary .. "--\r\n"
  local done, out = future.new(), {}
  core.http({
    url = srv.base .. "/inference", method = "POST", idle_s = REPLY_SECONDS,
    headers = { "Content-Type: multipart/form-data; boundary=" .. boundary, "Expect:" },
    body = table.concat(parts),
    on_data = function(s) out[#out + 1] = s end,
    on_done = function(status, err) done:resolve({ status = status, err = err }) end,
  })
  done:wait_done()
  local text = table.concat(out)
  if done.value.err or done.value.status ~= 200 or text:find('^%s*{"error"') then
    return nil, "whisper-server: " .. util.oneline(done.value.err or text, 200)
  end
  return text
end

return M
