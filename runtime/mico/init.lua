-- Public API: local mico = require("mico") (also a global in scripts).
local core = require("mico.core")
local async = require("mico.async")
local future = require("mico.future")
local worker = require("mico.worker")

local mico = {
  version = core.version,
  json = { encode = core.json_encode, decode = core.json_decode, array = core.json_array, null = core.null },
  agent = { register = worker.register, names = worker.names },
  tool = { register = require("mico.tools").register },
  go = async.go, sleep = async.sleep, wait_all = async.wait_all, wait_any = async.wait_any,
  spawn = worker.spawn,
  models = require("mico.models").list,
}

function mico.set_parallel(n)
  assert(type(n) == "number" and n >= 1 and n <= 64, "parallelism must be between 1 and 64")
  worker.max_parallel = math.floor(n)
end

mico.exec = require("mico.exec")

return mico
