local typedefs = require "kong.db.schema.typedefs"
-- Kyorux: secure defaults with a Kong compatibility switch (#17, #18)
local kyorux_defaults = require "kong.kyorux.defaults"


local ALGORITHMS = {
  "hmac-sha1",
  "hmac-sha256",
  "hmac-sha384",
  "hmac-sha512",
}


return {
  name = "hmac-auth",
  fields = {
    { consumer = typedefs.no_consumer },
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          { hide_credentials = { description = "An optional boolean value telling the plugin to show or hide the credential from the upstream service. Kyorux: `true` by default (the upstream gets the consumer headers, not the credential); see `kyorux_plugin_defaults`.", type = "boolean", required = true, default = kyorux_defaults.pick(true, false) }, },
          { clock_skew = { description = "Clock skew in seconds to prevent replay attacks.", type = "number", default = 300, gt = 0 }, },
          { anonymous = { description = "An optional string (Consumer UUID or username) value to use as an “anonymous” consumer if authentication fails.", type = "string" }, },
          { validate_request_body = { description = "A boolean value telling the plugin to enable body validation.", type = "boolean", required = true, default = false }, },
          { enforce_headers = { description = "A list of headers that the client should at least use for HTTP signature creation.", type = "array",
              elements = { type = "string" },
              default = {},
          }, },
          { algorithms = { description = "A list of HMAC digest algorithms that the user wants to support. Allowed values are `hmac-sha1`, `hmac-sha256`, `hmac-sha384`, and `hmac-sha512`. Kyorux: `hmac-sha1` is not allowed by default; see `kyorux_plugin_defaults`.", type = "array",
              elements = { type = "string", one_of = ALGORITHMS },
              -- Kyorux (#18): SHA-1 is broken
              default = kyorux_defaults.pick({ "hmac-sha256", "hmac-sha384", "hmac-sha512" }, ALGORITHMS),
          }, },
          { require_signed_target = { description = "Kyorux: require the method and path to be part of the signature (`@request-target` or `request-line`, whichever the client uses). Without it, a signature made for one path is valid for any other. On by default; off in `kyorux_plugin_defaults = kong`.", type = "boolean", required = true,
              -- Kyorux (#18)
              default = kyorux_defaults.pick(true, false),
          }, },
          { require_signed_date = { description = "Kyorux: require the `date` or `x-date` header (whichever the client sends) to be part of the signature. Without it, a captured request can be replayed indefinitely by changing the date. On by default; off in `kyorux_plugin_defaults = kong`.", type = "boolean", required = true,
              -- Kyorux (#18)
              default = kyorux_defaults.pick(true, false),
          }, },
          { realm = { description = "When authentication fails the plugin sends `WWW-Authenticate` header with `realm` attribute value.", type = "string", required = false }, },
        },
      },
    },
  },
}
