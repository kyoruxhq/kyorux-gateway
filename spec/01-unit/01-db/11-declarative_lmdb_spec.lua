local helpers
local buffer
local kong_global
local conf_loader
local declarative
local DB

local kong


local ngx_log = ngx.log
local ngx_debug = ngx.DEBUG
local lmdb_mlcache
do
  local resty_mlcache = require "kong.resty.mlcache"
  lmdb_mlcache = assert(resty_mlcache.new("lmdb_mlcache", "lmdb_mlcache", {
    lru_size = 1000,
    ttl      = 0,
    neg_ttl  = 0,
    resurrect_ttl = 30,
    ipc      = {
      register_listeners = function(events)
        ngx_log(ngx_debug, "register lmdb worker events ", tostring(events))
      end,
      broadcast = function(channel, data)
        ngx_log(ngx_debug, "broadcast lmdb worker events ", tostring(channel), tostring(data))
      end
    },
  }))
  lmdb_mlcache:purge(true)

  _G.lmdb_mlcache = lmdb_mlcache
end

local function mocking_lmdb_transaction()
  local _lmdb_txn = {}
  local _lmdb_txn_mt = { __index = _lmdb_txn }
  function _lmdb_txn.begin(x)
    ngx_log(ngx_debug, "new lmdb: ", x)
    local self = {
      cache = lmdb_mlcache,
      DEFAULT_DB = "_default",
      pending = {}, -- Kyorux: Stage writes until the transaction commits.
    }
    return setmetatable(self, _lmdb_txn_mt)
  end

  function _lmdb_txn:db_drop(delete, db)
    ngx_log(ngx_debug, "drop db = ", db or self.DEFAULT_DB, ", delete = ", delete)
    self.drop = true
    return true
  end

  function _lmdb_txn:set(key, value, db)
    ngx_log(ngx_debug, "set db = ", db or self.DEFAULT_DB, ", ", key, " = ", value)
    table.insert(self.pending, { key, value })
    return true
  end

  function _lmdb_txn:get(key, db)
    ngx_log(ngx_debug, "get db = ", db or self.DEFAULT_DB, ", key = ", key)
    self[#self + 1] = { key = key }
  end

  function _lmdb_txn:commit()
    ngx_log(ngx_debug, "commit lmdb transactions")
    if self.drop then
      self.cache:purge(true)
    end
    for _, entry in ipairs(self.pending) do
      self.cache:set(entry[1], nil, entry[2])
    end
    for _, op in ipairs(self) do
      op.result = self.cache:get(op.key)
    end
    return true
  end

  _G.package.loaded["resty.lmdb.transaction"] = _lmdb_txn
end

local function mocking_lmdb()
  local _lmdb = {
    cache = lmdb_mlcache,
    DEFAULT_DB = "_default"
  }
  local _lmdb_mt = { __index = _lmdb, }

  function _lmdb.get(key, db)
    ngx_log(ngx_debug, "get db = ", db or _lmdb.DEFAULT_DB, ", key = ", key)
    return _lmdb.cache:get(key)
  end

  setmetatable(_lmdb, _lmdb_mt)

  _G.package.loaded["resty.lmdb"] = _lmdb
end

local function unmocking()
  _G.package.loaded["resty.lmdb.transaction"] = nil
  _G["resty.lmdb.transaction"] = nil

  _G.package.loaded["resty.lmdb"] = nil
  _G["resty.lmdb"] = nil
end

describe("#off preserve nulls", function()
  local dc
  local PLUGIN_NAME = "preserve-nulls"
  local PASSWORD = "fti-110"
  local YAML_CONTENTS = string.format([=[
    _format_version: '3.0'
    services:
    - name: fti-110
      url: http://localhost/ip
      routes:
      - name: fti-110
        paths:
        - /fti-110
        plugins:
        - name: basic-auth
          config:
            hide_credentials: false
        - name: preserve-nulls
          config:
            request_header: "Hello-Foo"
            response_header: "Bye-Bar"
            large: ~
            ttl: null
    consumers:
    - username: fti-110
      custom_id: fti-110-cid
      basicauth_credentials:
      - username: fti-110
        password: %s
      keyauth_credentials:
      - key: fti-5260
  ]=], PASSWORD)

  lazy_setup(function()
    mocking_lmdb_transaction()
    require "resty.lmdb.transaction"
    mocking_lmdb()
    require "resty.lmdb"

    helpers = require "spec.helpers"
    kong = _G.kong
    kong.core_cache = nil

    buffer      = require "string.buffer"
    kong_global = require "kong.global"
    conf_loader = require "kong.conf_loader"
    declarative = require "kong.db.declarative"
    DB = require "kong.db"
    local kong_config = assert(conf_loader(helpers.test_conf_path, {
      database = "off",
      plugins = "bundled," .. PLUGIN_NAME,
    }))

    local db = assert(DB.new(kong_config))
    assert(db:init_connector())
    db.plugins:load_plugin_schemas(kong_config.loaded_plugins)
    db.vaults:load_vault_schemas(kong_config.loaded_vaults)
    kong.db = db

    dc = assert(declarative.new_config(kong_config))
    kong.configuration = kong_config
    kong.worker_events = kong.worker_events or
                         kong.cache and kong.cache.worker_events or
                         assert(kong_global.init_worker_events(kong.configuration))
    kong.cluster_events = kong.cluster_events or
                          kong.cache and kong.cache.cluster_events or
                          assert(kong_global.init_cluster_events(kong.configuration, kong.db))
    kong.cache = kong.cache or
                 assert(kong_global.init_cache(kong.configuration, kong.cluster_events, kong.worker_events))
    kong.core_cache = assert(kong_global.init_core_cache(kong.configuration, kong.cluster_events, kong.worker_events))

    kong.cache.worker_events = kong.cache.worker_events or kong.worker_events
    kong.cache.cluster_events = kong.cache.cluster_events or kong.cluster_events
  end)

  lazy_teardown(function()
    unmocking()
  end)

  it("when loading into LMDB", function()
    local null = ngx.null
    local concat = table.concat

    local dc_table, _, _, current_hash = assert(dc:unserialize(YAML_CONTENTS, "yaml"))
    assert.are_equal(PASSWORD, dc_table.consumers[1].basicauth_credentials[1].password)

    local entities, _, _, meta, new_hash = assert(dc:parse_table(dc_table, current_hash))
    assert.is_not_falsy(meta._transform)
    assert.are_equal(current_hash, new_hash)

    for _,v in pairs(entities.plugins) do
      if v.name == PLUGIN_NAME then
        assert.are_equal(v.config.large, null)
        assert.are_equal(v.config.ttl, null)
        break
      end
    end

    assert(declarative.load_into_cache(entities, meta, current_hash))

    local id, item = next(entities.basicauth_credentials)

    -- format changed after incremental sync
    local cache_key = concat({
      "basicauth_credentials|",
      item.ws_id,
      "|*|",
      id
    })

    local lmdb = require "resty.lmdb"
    local value, err, hit_lvl = lmdb.get(cache_key)
    assert.is_nil(err)
    assert.are_equal(hit_lvl, 1)

    local cached_item = buffer.decode(value)
    assert.are_not_same(cached_item, item)
    assert.are_equal(cached_item.id, item.id)
    assert.are_equal(cached_item.username, item.username)
    assert.are_not_equal(PASSWORD, cached_item.password)
    assert.are_not_equal(cached_item.password, item.password)

    for _, plugin in pairs(entities.plugins) do
      if plugin.name == PLUGIN_NAME then

        -- format changed after incremental sync
        cache_key = concat({
          "plugins|",
          plugin.ws_id,
          "|route|",
          plugin.route.id,
          "|",
          plugin.id
        })
        value, err, hit_lvl = lmdb.get(cache_key)
        assert.is_nil(err)
        assert.are_equal(hit_lvl, 1)

        -- get value by the index key
        cached_item = buffer.decode(lmdb.get(value))

        assert.are_same(cached_item, plugin)
        assert.are_equal(cached_item.config.large, null)
        assert.are_equal(cached_item.config.ttl, null)

        break
      end
    end

  end)

  -- Kyorux: Check both default-workspace indexes after a rejected import.
  it("keeps the active default workspace when an LMDB commit fails", function()
    local lmdb = require "resty.lmdb"
    local txn = require "resty.lmdb.transaction"
    local constants = require "kong.constants"
    local workspace_key = constants.DECLARATIVE_DEFAULT_WORKSPACE_KEY
    local previous_workspace = kong.default_workspace
    local begin
    finally(function()
      if begin then
        begin:revert()
      end
      kong.default_workspace = previous_workspace
    end)

    local function config(workspace, prefix)
      local input = assert(dc:unserialize(YAML_CONTENTS, "yaml"))
      input.workspaces = { { name = "default", id = workspace } }
      input.vaults = { { name = "env", prefix = prefix } }
      return dc:parse_table(input)
    end

    local active_ws = "3c863310-78c1-4108-888a-922f636196f4"
    local candidate_ws = "5407c86d-d055-4c12-868a-2d3265e6bf23"
    local active, _, _, active_meta, active_hash =
      assert(config(active_ws, "previous-vault"))
    local candidate, _, _, candidate_meta, candidate_hash =
      assert(config(candidate_ws, "candidate-vault"))
    local active_plugin = select(2, next(active.plugins))
    local candidate_plugin = select(2, next(candidate.plugins))

    assert(declarative.load_into_cache(active, active_meta, active_hash))
    assert.equals(active_ws, kong.default_workspace)

    local workspace_at_commit
    local rejected = txn.begin(512)
    function rejected:commit()
      workspace_at_commit = kong.default_workspace
      return nil, "MDB_MAP_FULL"
    end
    begin = stub(txn, "begin").returns(rejected)
    local ok, err = declarative.load_into_cache(candidate, candidate_meta,
                                               candidate_hash)
    begin:revert()
    begin = nil

    assert.is_nil(ok)
    assert.equals("MDB_MAP_FULL", err)
    assert.equals(active_ws, lmdb.get(workspace_key))
    assert.equals(active_hash, declarative.get_current_hash())
    assert.equals(active_ws, kong.default_workspace)
    assert.equals(active_ws, workspace_at_commit)
    local plugin = assert(kong.db.plugins:select_by_cache_key(active_plugin))
    assert.equals(active_plugin.id, plugin.id)
    local vault = assert(kong.db.vaults:select_by_prefix("previous-vault"))
    assert.equals("previous-vault", vault.prefix)

    local _, _, default_ws = assert(declarative.load_into_cache(candidate,
                                                               candidate_meta,
                                                               candidate_hash))
    assert.equals(candidate_ws, default_ws)
    assert.equals(candidate_ws, kong.default_workspace)
    assert.equals(candidate_ws, lmdb.get(workspace_key))
    assert.equals(candidate_hash, declarative.get_current_hash())
    plugin = assert(kong.db.plugins:select_by_cache_key(candidate_plugin))
    assert.equals(candidate_plugin.id, plugin.id)
    vault = assert(kong.db.vaults:select_by_prefix("candidate-vault"))
    assert.equals("candidate-vault", vault.prefix)
  end)

  it("retries a failed worker notification for the same configuration", function()
    local events = require "kong.runloop.events"
    local post = require("kong.api.routes.config")["/config"].POST
    local config = [[
      _format_version: "3.0"
      consumers:
      - username: retry-worker-notification
    ]]
    local _, _, _, hash = assert(dc:unserialize(config))
    local attempts = 0
    local notify = stub(events, "declarative_reconfigure_notify", function()
      attempts = attempts + 1
      if attempts == 1 then
        return nil, "simulated worker notification failure"
      end
      return true
    end)
    local response = stub(kong.response, "exit", function(status)
      return status
    end)
    local timer = stub(ngx.timer, "at").returns(true)
    local previous_config = kong.db.declarative_config
    kong.db.declarative_config = dc
    finally(function()
      kong.db.declarative_config = previous_config
      timer:revert()
      response:revert()
      notify:revert()
    end)

    local function submit()
      return post({ params = { check_hash = "1", config = config } })
    end

    assert.equals(500, submit())
    assert.equals(hash, declarative.get_current_hash())
    assert.equals(1, attempts)
    assert.equals(201, submit())
    assert.equals(2, attempts)
    assert.equals(304, submit())
    assert.equals(2, attempts)
  end)

end)
