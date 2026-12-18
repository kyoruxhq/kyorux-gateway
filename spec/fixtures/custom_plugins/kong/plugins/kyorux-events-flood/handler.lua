-- Test plugin for #58: every request invalidates `count` unrelated cache keys
-- locally; each invalidation is broadcast to the other workers through the
-- worker events queue, which overflows when count > queue length.
local Flood = {
  PRIORITY = 1000,
  VERSION = "0.1.0",
}


function Flood:access(conf)
  for i = 1, conf.count do
    kong.cache:invalidate_local("kyorux-events-flood:" .. i)
  end
  return kong.response.exit(200, { flooded = conf.count })
end


return Flood
