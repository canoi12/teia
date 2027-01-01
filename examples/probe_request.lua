-- Sends a request of a chosen size to a provider through the same path the chat uses
-- (llm.complete -> core.http), to see whether a large body gets there whole.
--
--   teia examples/probe_request.lua [--model provider/model] [--repeat n] [KB ...]
--
-- Defaults: synthetic/hf:deepseek-ai/DeepSeek-V4.1-Flash-1214, KB = 100 300 440 460 480 520 600 800.
-- The key comes from the usual place (SYNTHETIC_API_KEY or <config dir>/secrets.env).
-- The question is one message of "x": it compresses well, and max_tokens = 1 keeps the cost tiny.
local core = require("teia.core")
local config = require("teia.config")
local llm = require("teia.llm")
local Turn = require("teia.turn")

local DEFAULT_REF = "synthetic/hf:deepseek-ai/DeepSeek-V4.1-Flash-1214"
local ref, repeat_n, sizes = nil, 1, {}
local i = 1
while i <= #arg do
  if arg[i] == "--model" then ref, i = arg[i + 1], i + 2
  elseif arg[i] == "--repeat" then repeat_n, i = tonumber(arg[i + 1]) or 1, i + 2
  else sizes[#sizes + 1] = tonumber(arg[i]) or 100; i = i + 1 end
end
if #sizes == 0 then sizes = { 100, 300, 440, 460, 480, 520, 600, 800 } end

-- Without --model, TEIA_BASE_URL/TEIA_MODEL or the config file choose; then the usual default.
local ok, provider = pcall(config.model, ref)
if not ok then
  if ref or os.getenv("TEIA_BASE_URL") or os.getenv("TEIA_MODEL") then error(provider, 0) end
  provider = config.model(DEFAULT_REF)
end
provider.extra = { max_tokens = 1 } -- the answer is not what we are testing

print(("model %s (%s), %d request(s) per size"):format(provider.ref, provider.base_url, repeat_n))
for _, kb in ipairs(sizes) do
  local messages = { { role = "user", content = string.rep("x", kb * 1024) } }
  for n = 1, repeat_n do
    local t0 = core.hrtime()
    local msg, info = llm.complete(provider, messages, nil, { turn = Turn.new(), on_text = function() end })
    local ms = math.floor(core.hrtime() - t0)
    if not msg then
      print(("%5d KB content, try %d: FAILED in %d ms: %s"):format(kb, n, ms, tostring(info)))
    else
      print(("%5d KB content, try %d: ok in %d ms (answer %d bytes, finish %s)"):format(
        kb, n, ms, #tostring(msg.content or ""), tostring((info or {}).finish)))
    end
  end
end
