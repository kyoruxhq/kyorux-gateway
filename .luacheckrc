std             = "ngx_lua"
unused_args     = false
redefined       = false
max_line_length = false


globals = {
    "_KONG",
    "kong",
    "ngx.IS_CLI",
}


not_globals = {
    "string.len",
    "table.getn",
}


ignore = {
    "6.", -- ignore whitespace warnings
}


exclude_files = {
    "spec/fixtures/invalid-module.lua",
    "spec-old-api/fixtures/invalid-module.lua",
    "bazel-bin",
    "bazel-out",
    "bazel-kong",
}

files["kong/tools/kong-lua-sandbox.lua"] = {
     read_globals = {
        "_ENV",
        "table.pack",
        "table.unpack",
     }
}


files["kong/hooks.lua"] = {
    read_globals = {
        "table.pack",
        "table.unpack",
    }
}


files["kong/db/schema/entities/workspaces.lua"] = {
    read_globals = {
        "table.unpack",
    }
}


files["kong/plugins/ldap-auth/*.lua"] = {
    read_globals = {
        "bit.mod",
        "string.pack",
        "string.unpack",
    },
}


files["spec/**/*.lua"] = {
    std = "ngx_lua+busted",
}

files["**/*_test.lua"] = {
    std = "ngx_lua+busted",
}

files["spec-old-api/**/*.lua"] = {
    std = "ngx_lua+busted",
}

-- wrk calls these Lua globals and exposes its request API as `wrk`.
-- keys.lua and vs.lua inject `id` through thread:set during setup.
files["kyorux/perf/wrk/keys.lua"] = {
    globals = { "setup", "init", "request", "done", "wrk.headers.apikey" },
    read_globals = { "wrk.format", "id" },
}

-- wrk shares the response counters through thread:get in done().
files["kyorux/perf/wrk/multi.lua"] = {
    globals = { "setup", "init", "request", "response", "done", "s2", "sother" },
    read_globals = { "wrk.format", "id" },
}

files["kyorux/perf/wrk/open.lua"] = {
    globals = { "done" },
}

files["kyorux/perf/wrk/platform.lua"] = files["kyorux/perf/wrk/multi.lua"]

files["kyorux/perf/wrk/vs.lua"] = {
    globals = {
        "setup", "init", "request", "done", "wrk.method", "wrk.body",
        "wrk.headers.Content-Type", "wrk.headers.apikey",
        "wrk.headers.x-client", "wrk.headers.X-Forwarded-For",
    },
    read_globals = { "wrk.format", "id" },
}
