return {
  ["/kyorux-text-api"] = {
    GET = function()
      ngx.header["Content-Type"] = "text/plain"
      ngx.say("token=text-endpoint-secret-0123")
      return ngx.exit(200)
    end,
  },
}
