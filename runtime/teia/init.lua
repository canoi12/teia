-- Public API: local teia = require("teia") (also a global in scripts).
local core = require("teia.core")
local async = require("teia.async")
local future = require("teia.future")
local worker = require("teia.worker")

local teia = {
  version = core.version,
  json = { encode = core.json_encode, decode = core.json_decode, array = core.json_array, null = core.null },
  agent = { register = worker.register, names = worker.names },
  tool = { register = require("teia.tools").register },
  go = async.go, sleep = async.sleep, wait_all = async.wait_all, wait_any = async.wait_any,
  spawn = worker.spawn,
  models = require("teia.models").list,
}

function teia.set_parallel(n)
  assert(type(n) == "number" and n >= 1 and n <= 64, "parallelism must be between 1 and 64")
  worker.max_parallel = math.floor(n)
end

teia.exec = require("teia.exec")

return teia
