-- Kyorux: Kyorux-specific utilities (#2).

local rand = require "resty.openssl.rand"
local admin_auth = require "kong.kyorux.admin_auth"


local TOKEN_BYTES = 32


local function base64url(bin)
  return (ngx.encode_base64(bin):gsub("%+", "-"):gsub("/", "_"):gsub("=", ""))
end


local function admin_token(args)
  local name = args.name
  local role = args.role

  local hash = string.rep("0", 64)
  local _, err = admin_auth.parse_token_line(name .. ":" .. role .. ":" .. hash)
  if err then
    error(err)
  end

  local bin = assert(rand.bytes(TOKEN_BYTES))
  local token = base64url(bin)
  local line = name .. ":" .. role .. ":" .. admin_auth.sha256_hex(token)

  print("Token (shown only once, store it in your secrets manager):")
  print("")
  print("  " .. token)
  print("")
  print("Add this line to kyorux_admin_auth_tokens or kyorux_admin_auth_tokens_file:")
  print("")
  print("  " .. line)
  print("")
  print("Use it with:  -H 'Kong-Admin-Token: <token>'")
  print("        or:   deck ... --headers 'Kong-Admin-Token:<token>'")
end


local function execute(args)
  if args.command == "admin-token" then
    admin_token(args)
    os.exit(0)
  end

  error("unknown command '" .. args.command .. "'")
end


local lapp = [[
Usage: kong kyorux COMMAND [OPTIONS]

Kyorux utilities.

The available commands are:
  admin-token                       Generate an Admin API token and print it
                                    with the hashed configuration entry.
                                    Needs no running Kong and no database.

Options:
 --name           (default admin)   Token name, shown in the audit log.
 --role           (default rw)      Token role: ro (read-only) or rw.
]]


return {
  lapp = lapp,
  execute = execute,
  sub_commands = {
    ["admin-token"] = true,
  },
}
