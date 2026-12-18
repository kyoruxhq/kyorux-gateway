-- Kyorux: secure plugin defaults with a Kong compatibility switch (#15).
--
-- Plugin schemas ask this module for the default of a field that Kyorux
-- hardens. `kyorux_plugin_defaults = kyorux` (default) gives the secure value;
-- `kyorux_plugin_defaults = kong` gives Kong 3.9.4's value, so a migration from
-- Kong behaves exactly as before.
--
-- Defaults only apply when a plugin is created (Kong stores the full config)
-- or when a declarative file omits the field (DB-less, decK). Plugins that
-- already exist in a migrated database keep their stored values.
--
-- Schemas are loaded once per process, after the configuration; contexts
-- without a configuration (some CLI paths, unit tests) get the secure value.

local _M = {}


local function mode()
  local conf = kong and kong.configuration
  local m = conf and conf.kyorux_plugin_defaults
  if m == "kong" then
    return "kong"
  end
  return "kyorux"
end


--- Default for a hardened field.
-- @param kyorux_value secure value (Kyorux)
-- @param kong_value value in Kong 3.9.4 (may be nil: no default)
function _M.pick(kyorux_value, kong_value)
  if mode() == "kong" then
    return kong_value
  end
  return kyorux_value
end


_M.mode = mode


return _M
