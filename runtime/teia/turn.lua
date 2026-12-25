-- One agent turn: keeps what must be undone if the user cancels.
local Turn = {}
Turn.__index = Turn

function Turn.new() return setmetatable({ cancelled = false, hooks = {} }, Turn) end

-- Returns a function that unregisters it.
function Turn:on_cancel(fn)
  self.hooks[fn] = true
  return function() self.hooks[fn] = nil end
end

function Turn:cancel()
  if self.cancelled then return end
  self.cancelled = true
  local hooks = self.hooks
  self.hooks = {}
  for fn in pairs(hooks) do fn() end
end

return Turn
