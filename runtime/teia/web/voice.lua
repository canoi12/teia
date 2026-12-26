-- Local voice-to-text transcription using whisper-cli and ffmpeg.
local bit = require("bit")
local config = require("teia.config")
local core = require("teia.core")
local exec = require("teia.exec")
local future = require("teia.future")
local prefs = require("teia.prefs")
local util = require("teia.util")

local MAX_AUDIO_BYTES = 10 * 1024 * 1024
local MAX_FINISHED_JOBS = 16
local MAX_TOTAL_JOBS = 48

local M = {}
local jobs, order = {}, {}

local B64 = {}
do
  local alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for i = 1, #alpha do B64[alpha:byte(i)] = i - 1 end
  B64[string.byte("=")] = 64
end

local function refuse(status, message) error({ status = status, message = message }, 0) end

local function env(name)
  local v = os.getenv(name)
  return v ~= "" and v or nil
end

local function basename(path)
  local name = util.basename(path)
  return name ~= "" and name or path
end

local function rm_tree(path)
  if not path or path == "" then return end
  for _, e in ipairs(core.scandir(path) or {}) do
    local child = path .. "/" .. e.name
    if e.type == "dir" then rm_tree(child) else os.remove(child) end
  end
  util.rmdir(path)
end

function M.base64_decode(str)
  if type(str) ~= "string" then error("invalid base64: expected string", 0) end
  local n = #str
  if n == 0 then return "" end
  if n % 4 ~= 0 then error("invalid base64: bad length", 0) end
  local out, k = {}, 0
  for i = 1, n, 4 do
    local a, b, c, d = str:byte(i, i + 3)
    local va, vb, vc, vd = B64[a], B64[b], B64[c], B64[d]
    if not va or not vb or not vc or not vd or va == 64 or vb == 64 then
      error("invalid base64: bad character", 0)
    end
    if vc == 64 then
      if vd ~= 64 or i + 3 ~= n then error("invalid base64: bad padding", 0) end
      k = k + 1
      out[k] = string.char(bit.bor(bit.lshift(va, 2), bit.rshift(vb, 4)))
    elseif vd == 64 then
      if i + 3 ~= n then error("invalid base64: bad padding", 0) end
      k = k + 1
      out[k] = string.char(
        bit.bor(bit.lshift(va, 2), bit.rshift(vb, 4)),
        bit.band(bit.bor(bit.lshift(vb, 4), bit.rshift(vc, 2)), 0xff)
      )
    else
      k = k + 1
      out[k] = string.char(
        bit.bor(bit.lshift(va, 2), bit.rshift(vb, 4)),
        bit.band(bit.bor(bit.lshift(vb, 4), bit.rshift(vc, 2)), 0xff),
        bit.band(bit.bor(bit.lshift(vc, 6), vd), 0xff)
      )
    end
  end
  return table.concat(out)
end

local function model_rank(name)
  local low = name:lower()
  if not low:match("^ggml%-.*%.bin$") then return nil end
  if low:find("silero", 1, true) or low:find("vad", 1, true) then return nil end
  if low == "ggml-small-q5_1.bin" then return 1 end
  if low == "ggml-small-q5_0.bin" then return 2 end
  if low:match("^ggml%-small") then return 3 end
  if low == "ggml-base-q5_1.bin" then return 4 end
  if low:match("^ggml%-base") then return 5 end
  if low == "ggml-large-v3-turbo-q5_0.bin" then return 6 end
  if low:match("^ggml%-large%-v3%-turbo") then return 7 end
  if low:match("^ggml%-medium") then return 8 end
  if low:match("^ggml%-large") then return 9 end
  if low:match("^ggml%-tiny") then return 10 end
  return 11
end

local function find_vad_model(model_path)
  local dir = model_path and model_path:match("^(.*)[/\\][^/\\]+$")
  if not dir then return nil end
  local entries = core.scandir(dir)
  if not entries then return nil end
  table.sort(entries, function(a, b) return a.name < b.name end)
  for _, e in ipairs(entries) do
    local low = e.name:lower()
    if low:match("^ggml%-silero.*%.bin$") then
      local full = dir .. "/" .. e.name
      local st = core.stat(full)
      if st and st.type == "file" then return full end
    end
  end
  return nil
end

local function default_model_dirs()
  local home = util.home() or ""
  return {
    home .. "/Sources/whisper.cpp/models",
    home .. "/.local/share/whisper",
    home .. "/.cache/whisper",
    home .. "/.config/teia/models",
    home .. "/.config/mico/models",
  }
end

local function voice_config()
  local ok, g = pcall(config.general)
  local cfg = ok and type(g) == "table" and type(g.voice) == "table" and g.voice or {}
  local pv = prefs.get("voice")
  local out = {}
  for k, v in pairs(cfg) do out[k] = v end
  for k, v in pairs(pv) do out[k] = v end
  return out
end

local function model_dirs(extra_dir)
  local dirs, seen = {}, {}
  local function add(d)
    if type(d) ~= "string" or d == "" then return end
    local exp = prefs.expand_home(d)
    if not seen[exp] then
      seen[exp] = true
      dirs[#dirs + 1] = exp
    end
  end
  add(extra_dir)
  add(voice_config().models_dir)
  for _, d in ipairs(default_model_dirs()) do add(d) end
  return dirs
end

function M.list_models(extra_dir)
  local out, seen = {}, {}
  for _, dir in ipairs(model_dirs(extra_dir)) do
    local entries = core.scandir(dir)
    if entries then
      for _, e in ipairs(entries) do
        local rank = model_rank(e.name)
        if rank then
          local full = dir .. "/" .. e.name
          local st = core.stat(full)
          if st and st.type == "file" then
            local key = core.realpath(full) or full
            if not seen[key] then
              seen[key] = true
              out[#out + 1] = { name = e.name, path = full, size = st.size, _rank = rank }
            end
          end
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a._rank ~= b._rank then return a._rank < b._rank end
    if a.name ~= b.name then return a.name < b.name end
    return a.path < b.path
  end)
  for _, m in ipairs(out) do m._rank = nil end
  return out
end

function M.pick_model(dirs)
  local best_path, best_rank
  for _, dir in ipairs(dirs or model_dirs()) do
    local entries = core.scandir(dir)
    if entries then
      table.sort(entries, function(a, b) return a.name < b.name end)
      for _, e in ipairs(entries) do
        local rank = model_rank(e.name)
        if rank and (not best_rank or rank < best_rank) then
          local full = dir .. "/" .. e.name
          local st = core.stat(full)
          if st and st.type == "file" then
            best_path, best_rank = full, rank
          end
        end
      end
    end
  end
  return best_path
end

local function find_bin(cfg_bin)
  local cfg_path = type(cfg_bin) == "string" and cfg_bin ~= "" and prefs.expand_home(cfg_bin) or nil
  local explicit = env("TEIA_WHISPER_BIN") or env("MICO_WHISPER_BIN") or cfg_path
  if explicit then
    if explicit:find("/", 1, true) then
      local st = core.stat(explicit)
      return st and st.type == "file" and explicit or nil
    end
    return util.which(explicit)
  end
  local found = util.which("whisper-cli") or util.which("whisper-cpp")
  if found then return found end
  local local_bin = (util.home() or "") .. (util.is_windows and "/.local/bin/whisper-cli.exe" or "/.local/bin/whisper-cli")
  local st = core.stat(local_bin)
  return st and st.type == "file" and local_bin or nil
end

local function resolve_threads(cfg)
  local e = tonumber(env("TEIA_WHISPER_THREADS") or env("MICO_WHISPER_THREADS"))
  if e and e >= 1 and e <= 64 and e % 1 == 0 then return e end
  if type(cfg.threads) == "number" and cfg.threads >= 1 and cfg.threads <= 64 and cfg.threads % 1 == 0 then
    return cfg.threads
  end
  return 8
end

local function resolve_vad(cfg, model)
  local silero = find_vad_model(model)
  local vad_available = silero ~= nil
    or (type(cfg.vad) == "string" and cfg.vad ~= "")
    or (type(cfg.vad) == "table" and type(cfg.vad.model) == "string" and cfg.vad.model ~= "")
  if cfg.vad == false then
    return false, vad_available, false
  elseif cfg.vad == true then
    return silero or true, vad_available, true
  elseif cfg.vad ~= nil then
    return cfg.vad, vad_available, true
  end
  return silero, vad_available, silero ~= nil
end

function M.status()
  local cfg = voice_config()
  local bin = find_bin(cfg.bin)
  local cfg_model = type(cfg.model) == "string" and cfg.model ~= "" and prefs.expand_home(cfg.model) or nil
  local explicit_model = env("TEIA_WHISPER_MODEL") or env("MICO_WHISPER_MODEL") or cfg_model
  local model
  if explicit_model then
    local st = core.stat(explicit_model)
    if st and st.type == "file" then model = explicit_model end
  else
    model = M.pick_model()
  end
  local lang = env("TEIA_WHISPER_LANG") or env("MICO_WHISPER_LANG") or (type(cfg.lang) == "string" and cfg.lang ~= "" and cfg.lang or nil) or "auto"
  local threads = resolve_threads(cfg)
  local _, vad_available, vad_enabled = resolve_vad(cfg, model)
  local ffmpeg = util.which("ffmpeg")
  local reason
  if not bin then
    reason = "whisper-cli not found"
  elseif not model then
    reason = explicit_model and ("whisper model not found: " .. explicit_model) or "no whisper model found (ggml-*.bin)"
  end
  return {
    available = bin ~= nil and model ~= nil,
    bin = bin,
    model = model,
    model_name = model and basename(model) or nil,
    lang = lang,
    threads = threads,
    vad_available = vad_available,
    vad_enabled = vad_enabled,
    ffmpeg = ffmpeg ~= nil,
    reason = reason,
  }
end

local function prune_jobs()
  local finished = 0
  for i = #order, 1, -1 do
    local job = jobs[order[i]]
    if not job then
      table.remove(order, i)
    elseif job.status == "done" or job.status == "error" then
      finished = finished + 1
      if finished > MAX_FINISHED_JOBS or #order > MAX_TOTAL_JOBS then
        rm_tree(job.tmp_dir)
        jobs[job.id] = nil
        table.remove(order, i)
      end
    end
  end
end

local function pick_ext(opts)
  local hint = type(opts.ext) == "string" and opts.ext:lower()
    or type(opts.mime) == "string" and opts.mime:lower() or ""
  if hint:find("wav", 1, true) then return ".wav" end
  if hint:find("ogg", 1, true) then return ".ogg" end
  return ".webm"
end

function M.start(opts)
  opts = type(opts) == "table" and opts or {}
  local st = M.status()
  if not st.available then refuse(400, st.reason or "voice transcription unavailable") end
  prune_jobs()
  local cfg = voice_config()
  local lang = st.lang
  if type(opts.lang) == "string" and opts.lang ~= "" then
    if not opts.lang:match("^[%w_-]+$") or #opts.lang > 16 then refuse(400, "invalid language") end
    lang = opts.lang
  end
  local id = util.random_hex()
  local tmp_dir = util.tmpdir() .. "/teia-voice-" .. id
  assert(core.mkdir(tmp_dir))
  local vad = resolve_vad(cfg, st.model)
  local job = {
    id = id,
    tmp_dir = tmp_dir,
    raw_path = tmp_dir .. "/input" .. pick_ext(opts),
    wav_path = tmp_dir .. "/audio.wav",
    bytes = 0,
    status = "uploading",
    lang = lang,
    bin = st.bin,
    model = st.model,
    model_name = st.model_name,
    threads = st.threads,
    vad = vad,
  }
  jobs[id] = job
  order[#order + 1] = id
  return { id = id }
end

function M.chunk(id, b64_data)
  local job = type(id) == "string" and jobs[id] or nil
  if not job then refuse(404, "voice job not found") end
  if job.status ~= "uploading" then refuse(409, "voice job is not accepting chunks") end
  if type(b64_data) ~= "string" then refuse(400, "missing audio chunk data") end
  local ok, raw = pcall(M.base64_decode, b64_data)
  if not ok then refuse(400, tostring(raw)) end
  if job.bytes + #raw > MAX_AUDIO_BYTES then refuse(413, "recording exceeds 10 MB limit") end
  local f, err = io.open(job.raw_path, "ab")
  if not f then refuse(500, "cannot write audio chunk: " .. tostring(err)) end
  local wok, werr = f:write(raw)
  f:close()
  if not wok then refuse(500, "cannot write audio chunk: " .. tostring(werr)) end
  job.bytes = job.bytes + #raw
  return { ok = true, bytes = job.bytes }
end

local function has_wav_header(path)
  local f = io.open(path, "rb")
  if not f then return false end
  local hdr = f:read(12)
  f:close()
  return type(hdr) == "string" and #hdr == 12 and hdr:sub(1, 4) == "RIFF" and hdr:sub(9, 12) == "WAVE"
end

local function clean_text(s)
  s = util.utf8(s or ""):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("%[BLANK_AUDIO%]", "")
  local lines = {}
  for line in (s .. "\n"):gmatch("([^\n]*)\n") do
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed ~= "" then lines[#lines + 1] = trimmed end
  end
  return table.concat(lines, "\n")
end

local function run_job(job)
  local audio_path = job.raw_path
  if not audio_path:match("%.wav$") then
    if has_wav_header(job.raw_path) then
      assert(os.rename(job.raw_path, job.wav_path))
      audio_path = job.wav_path
    else
      local ffmpeg = util.which("ffmpeg")
      if not ffmpeg then error("ffmpeg not found (required to decode recorded audio)", 0) end
      local conv = exec({
        ffmpeg, "-y", "-i", job.raw_path, "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", job.wav_path,
      }, { timeout = 30 })
      if not conv.ok then
        local detail = conv.stderr ~= "" and conv.stderr or conv.error or ("exit " .. tostring(conv.code))
        error("ffmpeg failed: " .. util.oneline(detail, 200), 0)
      end
      audio_path = job.wav_path
    end
  end
  local argv = { job.bin, "-m", job.model, "-f", audio_path, "-l", job.lang, "-nt", "-np" }
  if type(job.threads) == "number" and job.threads >= 1 then
    argv[#argv + 1] = "-t"
    argv[#argv + 1] = tostring(math.floor(job.threads))
  end
  if job.vad == true then
    argv[#argv + 1] = "--vad"
  elseif type(job.vad) == "string" and job.vad ~= "" then
    argv[#argv + 1] = "--vad"
    argv[#argv + 1] = "-vm"
    argv[#argv + 1] = job.vad
  elseif type(job.vad) == "table" then
    argv[#argv + 1] = "--vad"
    if type(job.vad.model) == "string" and job.vad.model ~= "" then
      argv[#argv + 1] = "-vm"
      argv[#argv + 1] = job.vad.model
    end
  end
  local res = exec(argv, { timeout = 120, max_output = 512 * 1024 })
  if not res.ok then
    local detail = res.stderr ~= "" and res.stderr or res.error or ("exit " .. tostring(res.code))
    error("whisper-cli failed: " .. util.oneline(detail, 200), 0)
  end
  job.text = clean_text(res.stdout)
  job.status = "done"
end

function M.finish(id)
  local job = type(id) == "string" and jobs[id] or nil
  if not job then refuse(404, "voice job not found") end
  if job.status ~= "uploading" then refuse(409, "voice job already finished") end
  if job.bytes == 0 then
    rm_tree(job.tmp_dir)
    job.status, job.error = "error", "empty recording"
    refuse(400, "empty recording")
  end
  job.status = "transcribing"
  future.go(function()
    local ok, err = xpcall(function() run_job(job) end, function(e) return tostring(e) end)
    rm_tree(job.tmp_dir)
    if not ok then
      job.status = "error"
      job.error = util.utf8(err or "transcription failed")
    end
  end)
  return { id = job.id, status = job.status }
end

function M.job(id)
  local job = type(id) == "string" and jobs[id] or nil
  if not job then refuse(404, "voice job not found") end
  return {
    id = job.id,
    status = job.status,
    text = job.text,
    error = job.error,
    model_name = job.model_name,
  }
end

return M
