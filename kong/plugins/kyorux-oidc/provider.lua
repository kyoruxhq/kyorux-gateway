-- Kyorux: OpenID Connect plugin (#182), calls to the provider and caches.
-- Spec: docs/specs/kyorux-oidc.md §7
--
-- Discovery documents and JWKS are kept in the `kyorux_oidc` shared
-- dictionary (injected by the configuration loader when the plugin is
-- enabled), keyed by URL and TLS settings, so instances that trust a provider
-- differently never share an entry. Parsed keys live in a per-worker LRU.
local http = require "resty.http"
local cjson = require "cjson.safe"
-- Kyorux (#226): documents fetched from the provider are decoded keeping
-- JSON arrays apart from objects (an empty `keys` object is not a list)
local kong_cjson = require "kong.tools.cjson"
local lrucache = require "resty.lrucache"
local pkey = require "resty.openssl.pkey"
local digest = require "resty.openssl.digest"
local rand = require "resty.openssl.rand"
local to_hex = require("resty.string").to_hex
local urls = require "kong.plugins.kyorux-oidc.urls"
local log = require "kong.plugins.kyorux-oidc.log"
local state = require "kong.plugins.kyorux-oidc.state"
local bounded_socket = require "kong.plugins.kyorux-oidc.bounded_socket"


local ngx = ngx
local type = type
local ipairs = ipairs
local tostring = tostring
local time = ngx.time
local sub = string.sub
local lower = string.lower
local find = string.find
local match = string.match
local gsub = string.gsub
local concat = table.concat
local tonumber = tonumber
local unpack = unpack
local min = math.min
local max = math.max
local floor = math.floor


local SHM = "kyorux_oidc"
local TLS_FAILURE = "provider TLS handshake failed (see error log)"
local STALE_GRACE = 86400  -- serve a cached document this long after a failed refresh
local MAX_DOCUMENT_SIZE = 512 * 1024


local _M = {}


-- Error kinds returned to the handler.
_M.UNAVAILABLE = "unavailable"   -- provider unreachable or invalid answer, nothing usable cached
_M.INVALID = "invalid"           -- the token or request is invalid


local keys_cache = assert(lrucache.new(256))
local docs_cache = assert(lrucache.new(64))


local function shm()
  local dict = ngx.shared[SHM]
  if not dict then
    return nil, "lua_shared_dict " .. SHM .. " is not defined"
  end
  return dict
end


local function tls_key(conf)
  -- documents fetched without TLS verification or through a proxy are never
  -- shared with instances that verify TLS or connect directly. Kyorux
  -- (#226): an unambiguous encoding (a proxy URL may contain the separator)
  -- reduced to a digest
  local raw = cjson.encode({ conf.ssl_verify == true, conf.http_proxy or "", conf.https_proxy or "" })
  return to_hex(digest.new("sha256"):final(raw))
end


local function log_throttled(key, ...)
  local dict = shm()
  if dict then
    -- Kyorux (#217): keep diagnostic keys bounded and avoid evicting live
    -- documents or leases. Under memory pressure, still report the error.
    local marker = "log:" .. to_hex(digest.new("sha256"):final(key))
    local _, err = dict:safe_add(marker, true, 60)
    if err == "exists" then
      return
    end
  end
  log.err(...)
end


-- Kyorux (#217): callers can add context to the error. The transport has
-- already logged the actionable details, including for background refreshes.
function _M.is_tls_failure(err)
  return type(err) == "string" and find(err, TLS_FAILURE, 1, true) ~= nil
end


-- Reads a response body with a size cap, so a huge or endless answer never
-- sits in memory as a whole (request_uri would read it all first), and
-- only accepts a complete one. lua-resty-http 0.17.2 frames the body by
-- chunked encoding (HTTP/1.1), else Content-Length, else the connection
-- close: a close is the normal end only of the last kind, and in the others
-- means a truncated body; and with the last kind it reports a read error
-- other than the close (a timeout) as a plain end, which the bounded
-- socket's `last_error` reveals.
local function read_capped(res, deadline, client, timeout)
  local headers = res.headers or {}
  local chunked = http.transfer_encoding_is_chunked(headers)
  if res.has_body == false then
    -- HEAD, 204, 304 (and 1xx, refused earlier): lua-resty-http reads
    -- nothing, whatever length is announced
    return ""
  end
  local declared = headers["Content-Length"]
  if declared ~= nil then
    -- Kyorux (#226): one decimal length only, checked before any read, also
    -- next to chunked: lua-resty-http 0.17.2 frames an HTTP/1.0 answer by
    -- its length even when chunked is announced, and loops forever, without
    -- yielding, on a negative length. A list of lengths or another number
    -- syntax is ambiguous framing. Spaces or tabs around the digits are
    -- allowed (the client keeps them).
    local digits = type(declared) == "string" and match(declared, "^[ \t]*(%d+)[ \t]*$")
    if not digits then
      return nil, "invalid Content-Length"
    end
    declared = tonumber(digits)
  end
  if chunked then
    -- Kyorux (#213): Transfer-Encoding overrides Content-Length (RFC 9112
    -- §6.3), as in lua-resty-http's HTTP/1.1 reader; release() closes such
    -- a connection
    declared = nil
  end
  if declared and declared > MAX_DOCUMENT_SIZE then
    return nil, "response too large"
  end
  if not res.body_reader then
    return ""
  end
  local framed = declared ~= nil or chunked
  local sock = client and client.sock
  if chunked and type(sock) == "table" then
    -- the bounded socket checks the chunked framing from here on (#209)
    sock.chunk_lines = true
  end
  local chunks, size = {}, 0
  repeat
    if deadline then
      -- a slow drip of small chunks must not outlive the caller's deadline
      local left = deadline - ngx.now()
      if left <= 0 then
        return nil, "response took too long"
      end
      if client then
        -- 0 would mean the nginx default (60 s)
        client:set_timeout(max(1, min(timeout, floor(left * 1000))))
      end
    end
    local chunk, err = res.body_reader(65536)
    if err == "closed" then
      if framed then
        return nil, "truncated response"
      end
      -- a body delimited by the connection close ends this way; the last
      -- chunk is still data
      if chunk and chunk ~= "" then
        size = size + #chunk
        if size > MAX_DOCUMENT_SIZE then
          return nil, "response too large"
        end
        chunks[#chunks + 1] = chunk
      end
      break
    end
    if err then
      return nil, err
    end
    if chunk then
      size = size + #chunk
      if size > MAX_DOCUMENT_SIZE then
        return nil, "response too large"
      end
      chunks[#chunks + 1] = chunk
    else
      -- the reader's end: complete only if no read failed on the way and
      -- the declared length arrived
      local failed = type(sock) == "table" and rawget(sock, "last_error")
      if failed then
        return nil, failed
      end
      -- Kyorux (#209): a chunked body read through the bounded socket ends
      -- only with its last chunk and trailer section
      if chunked and type(sock) == "table" and rawget(sock, "chunk_state")
         and not rawget(sock, "complete") then
        return nil, "malformed chunked body"
      end
      if not framed and res.has_body ~= false then
        -- a close-delimited body never ends without the close
        return nil, "truncated response"
      end
      if declared and size ~= declared then
        return nil, "truncated response"
      end
    end
  until not chunk
  return concat(chunks)
end


_M._read_capped = read_capped


-- Kyorux (#209): after a body read whole, returns the connection to the
-- pool or closes it. lua-resty-http does not check the end of a chunked body
-- (it consumes two bytes after the last chunk unchecked and never reads
-- trailer fields); the bounded socket does, and marks the stream complete
-- only when it ended cleanly. Any other chunked answer leaves what follows it
-- unknown: that connection is never reused. set_keepalive still closes when
-- the answer asks for it (Connection: close) or bytes are left unread.
local function release(client, res)
  local sock = client.sock
  local headers = res.headers or {}
  if http.transfer_encoding_is_chunked(headers)
     and (headers["Content-Length"] ~= nil
          -- both framings in one answer: whatever framed it, do not trust
          -- what follows (#213)
          or not (type(sock) == "table" and rawget(sock, "complete")
                  and not rawget(sock, "last_error"))) then
    return client:close()
  end
  return client:set_keepalive(60000)
end
_M._release = release


-- An endpoint URL as it may be logged: scheme, host and port only. Kyorux
-- (#226): no path either, besides user info, query and fragment: any of
-- them can carry a credential (a signed JWKS URL, a capability path).
local function loggable_url(uri)
  if type(uri) ~= "string" then
    return "-"
  end
  local scheme, authority = match(uri, "^(%a[%w+.-]*)://([^/?#]*)")
  if not scheme then
    return "(invalid URL)"
  end
  authority = gsub(authority, "^.*@", "")
  return scheme .. "://" .. authority
end
_M._loggable_url = loggable_url


-- Transport errors as they may be logged. lua-resty-http puts text from
-- the peer (a malformed status line) or from the discovery document (an
-- endpoint URL) into some of its messages; those become fixed ones.
local PEER_TEXT_ERRORS = {
  { "failed to issue CONNECT", "the proxy refused or broke the CONNECT request" },
  { "couldn't parse", "malformed response from the provider" },
  { "bad uri", "invalid endpoint URL" },
  { "failed to match the uri", "invalid endpoint URL" },
  { "schemaless URIs", "invalid endpoint URL" },
}

local function safe_error(err)
  err = tostring(err)
  for _, e in ipairs(PEER_TEXT_ERRORS) do
    if find(err, e[1], 1, true) then
      return e[2]
    end
  end
  return err
end
_M._safe_error = safe_error


-- GET or POST to the provider. Returns status, body, headers, or nil, err.
-- Same steps as resty.http's request_uri, with a capped body read.
-- `deadline` (ngx.now() value, optional) bounds the whole call; without
-- one, the call gets connect, send and read time (3 timeouts) in total.
-- Every read after connect goes through bounded_socket: headers and body
-- are limited in size, and no read outlives the deadline.
-- `opts.idempotent`: a POST that may be sent twice (token introspection);
-- a GET always may (see _M._request).
function _M.request(conf, method, uri, body, headers, deadline, opts)
  local status, data, res_headers = _M._request(conf, method, uri, body, headers, deadline, opts)
  if not status then
    return nil, safe_error(data)
  end
  return status, data, res_headers
end


-- Kyorux (#213): errors that mean a pooled connection was already closed by
-- the provider (or by a load balancer's idle timeout) when it was reused
local STALE_ERRORS = {
  ["closed"] = true,
  ["broken pipe"] = true,
  ["connection reset by peer"] = true,
  ["timeout"] = true,
}

local fresh_pools = 0
-- below this much time left (s), a new connection is not worth trying
local MIN_RETRY_TIME = 0.05


-- One attempt. Returns status, body, headers; or nil, err, stale, where
-- `stale` is true when a reused connection failed while the request was
-- sent or before any byte of the answer arrived. `fresh`: never take a
-- pooled connection, and do not pool this one.
local function attempt(conf, method, uri, body, headers, deadline, fresh)
  -- Kyorux (#217, #225): every URL is checked again before connecting, with
  -- the same rules as the schema and discovery (https except loopback with
  -- ssl_verify off, no user info or fragment): configurations stored before
  -- a rule existed, or whose schema check was skipped, are covered too.
  local uok, uerr = urls.check_provider_url(uri, conf.ssl_verify)
  if not uok then
    return nil, "provider URL " .. uerr
  end
  local client = http.new()
  local left = deadline - ngx.now()
  if left <= 0 then
    return nil, "no time left for the call"
  end
  -- Kyorux (#226): connect and the TLS handshake (armed with the connect
  -- timeout) share half of what is left, so they cannot use up the deadline
  -- twice; send and reads are re-armed with what is left (bounded socket)
  local left_ms = max(1, min(conf.timeout, floor(left * 1000)))
  client:set_timeouts(max(1, min(conf.timeout, floor(left * 500))), left_ms, left_ms)

  local parsed, perr = client:parse_uri(uri, false)
  if not parsed then
    return nil, perr
  end
  local scheme, host, port, path, query = unpack(parsed)

  local params = {
    scheme = scheme,
    host = host,
    port = port,
    ssl_verify = conf.ssl_verify,
    ssl_server_name = host,
  }
  -- Kyorux (#225): a loopback target is this host, never reached through a
  -- proxy (a plain http one would also send credentials in the clear), when
  -- the configured issuer is on loopback too (a provider on this host): a
  -- remote provider's discovery document cannot send calls past the proxy
  -- to this host's own loopback services
  local loopback_issuer = urls.url_host(conf.issuer)
  if (conf.http_proxy or conf.https_proxy)
     and not (urls.is_loopback(lower(host)) and loopback_issuer and urls.is_loopback(loopback_issuer))
  then
    params.proxy_opts = {
      http_proxy = conf.http_proxy,
      https_proxy = conf.https_proxy,
    }
  end
  if fresh then
    -- a pool name nobody uses: the connection is new, and it is closed
    -- after the call, so that pool is never created
    fresh_pools = fresh_pools + 1
    params.pool = "kyorux-oidc-fresh:" .. ngx.worker.pid() .. ":" .. fresh_pools
  end

  -- Kyorux (#217): lua-resty-http returns TCP and TLS errors through the
  -- same connect result. Observe the actual handshake, including over CONNECT.
  local ssl_socket = scheme == "https" and client.sock or nil
  local handshake_err, original_handshake
  if ssl_socket then
    original_handshake = rawget(ssl_socket, "sslhandshake")
    local sslhandshake = ssl_socket.sslhandshake
    ssl_socket.sslhandshake = function(sock, ...)
      local session, err = sslhandshake(sock, ...)
      if not session then
        handshake_err = err
      end
      return session, err
    end
  end

  local ok, err
  if ssl_socket then
    -- the socket's own method is put back on every path, also when connect
    -- raises a Lua error
    local cok, cres, cerr = pcall(client.connect, client, params)
    ssl_socket.sslhandshake = original_handshake
    if not cok then
      error(cres, 0)
    end
    ok, err = cres, cerr
  else
    ok, err = client:connect(params)
  end
  if not ok then
    if handshake_err then
      -- A certificate verification error ("<code>: <reason>") points at the
      -- chain settings. Other handshake failures (timeout, closed, protocol,
      -- host name mismatch) are ordinary provider errors, logged by the
      -- callers as such. lua-resty-core 0.1.35rc2 keeps the last OpenSSL
      -- error code in one module-level buffer, so a rare setup error after
      -- an earlier verification failure can carry a stale code: at worst
      -- the hint is shown once for it.
      if conf.ssl_verify and find(handshake_err, "^%d+: ") then
        -- Log only a validated host from the HTTP client's parser. Suppress
        -- repeats per provider and TLS settings (verification, proxies).
        local log_host = urls.parse_authority(host)
        local target = log_host and (log_host .. ":" .. port) or "[unknown host]"
        log_throttled("tls|" .. tls_key(conf) .. "|" .. host .. ":" .. port,
                      "TLS handshake with provider ", target, " failed: ", handshake_err,
                      ". Check lua_ssl_verify_depth and lua_ssl_trusted_certificate.")
        return nil, TLS_FAILURE
      end
      return nil, "TLS handshake failed: " .. tostring(handshake_err)
    end
    return nil, err
  end
  local reused = (client.sock:getreusedtimes() or 0) > 0
  local sock = bounded_socket.wrap(client.sock, deadline, conf.timeout,
                                   MAX_DOCUMENT_SIZE + bounded_socket.MAX_LINES_TOTAL)
  client.sock = sock

  local res
  res, err = client:request({
    method = method,
    path = path,
    query = query,
    body = body,
    headers = headers,
  })
  if not res then
    client:close()
    -- stale only if nothing of the answer arrived: a status line cut short
    -- is an answer
    return nil, err, reused and STALE_ERRORS[err] == true and sock.received == 0
  end
  if type(res.status) ~= "number" or res.status < 200 then
    -- Kyorux (#226): lua-resty-http returns an interim (1xx) answer as the
    -- answer, with the final one still to come on this connection: never
    -- taken as the answer, never pooled
    client:close()
    return nil, "unexpected interim response from the provider"
  end

  local data
  data, err = read_capped(res, deadline, client, conf.timeout)
  if not data then
    client:close()
    return nil, err
  end

  if fresh then
    client:close()
  else
    release(client, res)
  end
  return res.status, data, res.headers
end


function _M._request(conf, method, uri, body, headers, deadline, opts)
  -- a refresh in progress bounds every call it makes (login.lua)
  local ok_ctx, ctx = pcall(function() return ngx.ctx end)
  local outer = ok_ctx and ctx and ctx.kyorux_oidc_deadline
  if outer and (not deadline or outer < deadline) then
    deadline = outer
  end
  local own = ngx.now() + 3 * conf.timeout / 1000
  if not deadline or own < deadline then
    deadline = own
  end

  -- Kyorux (#213): only calls that may be sent twice (GET, introspection)
  -- take a pooled connection. The code exchange, refresh and revocation
  -- always use a new one, closed after the call: a pooled connection the
  -- provider or a proxy closed while idle would fail them, and they cannot
  -- be retried (the provider may have acted on the first request). They
  -- are rare (one per login, refresh or logout), so the handshake costs
  -- little, and a connection opened under a pool name of its own could not
  -- be reused by later calls anyway.
  local idempotent = method == "GET" or (opts and opts.idempotent) or false
  local status, data, extra = attempt(conf, method, uri, body, headers, deadline, not idempotent)
  if status then
    return status, data, extra
  end
  -- A pooled connection can be closed by the provider just as it is
  -- reused: one more attempt on a new connection, within the same deadline.
  ngx.update_time()
  if extra == true and idempotent and deadline - ngx.now() > MIN_RETRY_TIME then
    local first = data
    status, data, extra = attempt(conf, method, uri, body, headers, deadline, true)
    if status then
      -- nginx has already logged the failed read on the old connection as
      -- an error; this line says it was handled (docs/guides/oidc.md)
      log.notice("pooled connection to the provider was closed by the peer (",
                 first, "); retried on a new connection")
    end
    return status, data, extra
  end
  return nil, data
end


-- A provider call can take up to connect + send + read timeouts.
local function lock_wait(conf)
  return 3 * conf.timeout / 1000 + 1
end


-- Cached entry: the shared dictionary holds one snapshot per document,
-- JSON { gen, v, at, doc, d } written in a single operation, plus
-- `<key>|gen` holding its write version `v`, a random id that never
-- repeats. Each worker keeps the decoded snapshot until `<key>|gen` changes;
-- generation, fetch time and document always come from the same snapshot.
-- Kyorux (#228): the generation (`gen`, what bearer verifications and
-- parsed keys are tied to) stays the same when a fetch stores the same
-- document again (`d`, a digest of the body), so a refresh with unchanged
-- keys, which anyone can force with a random `kid`, does not drop them.
-- Snapshots written before have no `v`: their generation is their version.
local function get_entry(dict, key)
  local v = dict:get(key .. "|gen")
  if not v then
    return nil
  end
  local entry = docs_cache:get(key)
  if entry and entry.v == v then
    return entry
  end
  local raw = dict:get(key)
  local snap = raw and cjson.decode(raw)
  if type(snap) ~= "table" or type(snap.doc) ~= "table" or type(snap.at) ~= "number"
     or type(snap.gen) ~= "string"
  then
    return nil
  end
  entry = { gen = snap.gen, v = snap.v or snap.gen, fetched_at = snap.at, doc = snap.doc, digest = snap.d }
  docs_cache:set(key, entry)
  return entry
end


-- `digest`: of the fetched body; `current`: the entry it replaces, if any.
local function set_entry(dict, key, doc, now, ttl, digest, current)
  local id, rerr = rand.bytes(8)
  if not id then
    return nil, rerr
  end
  local v = to_hex(id)
  local gen = v
  if digest and current and current.digest == digest then
    gen = current.gen
  end
  -- Kyorux (#226): a document that decodes but cannot be encoded again (a
  -- number out of range) is not stored: setting nil would delete the
  -- previous snapshot while the new generation is published
  local raw, eerr = cjson.encode({ gen = gen, v = v, at = now, doc = doc, d = digest })
  if not raw then
    return nil, "cannot store the document: " .. tostring(eerr)
  end
  local ok, err = dict:set(key, raw, ttl)
  if ok then
    ok, err = dict:set(key .. "|gen", v, ttl)
  end
  if not ok then
    return nil, err
  end
  local entry = { gen = gen, v = v, fetched_at = now, doc = doc, digest = digest }
  docs_cache:set(key, entry)
  return entry
end


local function fetch_json(conf, uri, deadline)
  local status, body = _M.request(conf, "GET", uri, nil, { Accept = "application/json" }, deadline)
  if not status then
    return nil, body
  end
  if status ~= 200 then
    return nil, "status " .. status
  end
  local doc = kong_cjson.decode_with_array_mt(body)
  if type(doc) ~= "table" then
    return nil, "invalid JSON"
  end
  return doc, nil, to_hex(digest.new("sha256"):final(body))
end


-- Within the configured TTL plus the stale grace period of this instance.
local function usable(conf, entry, now)
  return entry ~= nil and (now - entry.fetched_at) < conf.jwks_cache_ttl + STALE_GRACE
end


-- Fetches and stores a document. The caller holds the refresh limiter.
-- One writer per document and node: a fetch that cannot take the lock
-- waits for the one in progress instead of racing it (an older answer
-- finishing last would replace a newer key set). A fetch never replaces a
-- document published after it started, with or without the lock.
local function refresh_now(conf, dict, kind, key, uri, validate)
  local before = get_entry(dict, key)
  local call_start = time()
  -- what the fetch may take (connect, send and read); the lease lasts that
  -- long plus its margins, so the fetch gets all of it
  local budget = lock_wait(conf)

  -- An owner-checked lease in this cache, taken with a forcible add: it
  -- never fails for lack of room (a full state dictionary would otherwise
  -- stop key refreshes), and if something evicts it, its holder publishes
  -- nothing (held() is false), so there is never more than one publisher.
  -- A fetch that outlived it never releases or overwrites the next writer's.
  local handle, lerr = state.lock("doc|" .. key, budget, budget + state.LEASE_EXTRA, SHM, true)
  if not handle then
    if lerr == "timeout" then
      return nil, "a refresh of the " .. kind .. " did not finish"
    end
    -- no lease at all (cannot happen with a defined dictionary): fetch
    -- anyway, but the answer only serves this request
    log_throttled("nolock|" .. key, "fetching ", kind, " without a lock: ", lerr)
  end
  local function unlock()
    state.unlock(handle)
  end

  local current = get_entry(dict, key)
  if current and (not before or current.v ~= before.v) and current.fetched_at >= call_start then
    -- the previous lock holder stored a newer document while this one waited
    unlock()
    return current
  end

  local doc, ferr, body_digest = fetch_json(conf, uri, handle and state.deadline(handle) or ngx.now() + budget)
  if doc then
    doc, ferr = validate(doc)
  end

  local entry
  if doc then
    -- the checks and the two writes below do not yield (state.lua)
    local now = time()
    local latest = get_entry(dict, key)
    if not handle or not state.held(handle) or (latest and latest.v) ~= (current and current.v) then
      -- no lease, a lease lost (outlived or evicted: another writer may
      -- hold it now), or another writer published while this one fetched:
      -- the published document stays; this answer only serves this request
      entry = { gen = "uncached|" .. ngx.now(), v = "uncached", fetched_at = now, doc = doc }
    else
      local serr
      entry, serr = set_entry(dict, key, doc, now, conf.jwks_cache_ttl + STALE_GRACE, body_digest, current)
      if not entry then
        log.warn("cannot cache ", kind, ": ", serr)
        -- still usable for this request, never mistaken for a cached generation
        entry = { gen = "uncached|" .. ngx.now(), v = "uncached", fetched_at = now, doc = doc }
      end
    end
  end

  unlock()

  if not entry then
    if not _M.is_tls_failure(ferr) then
      log_throttled(key, "cannot fetch ", kind, " from ", loggable_url(uri), ": ", ferr)
    end
    return nil, ferr
  end
  return entry
end


local function background_refresh(premature, conf, kind, key, uri, validate)
  if premature then
    return
  end
  local dict = ngx.shared[SHM]
  if dict then
    refresh_now(conf, dict, kind, key, uri, validate)
  end
end


-- Cached document entry ({ gen, fetched_at, doc }) with stale fallback.
--   validate(doc) -> doc or nil, err
--   force: refresh now (still rate limited by min_interval)
local function cached_document(conf, kind, uri, validate, force, min_interval)
  local dict, err = shm()
  if not dict then
    return nil, err
  end

  local key = kind .. "|" .. tls_key(conf) .. "|" .. uri
  local entry = get_entry(dict, key)
  local now = time()

  if not force and entry and (now - entry.fetched_at) < conf.jwks_cache_ttl then
    return entry
  end

  -- one refresh per URL and interval per node; everyone else uses what is
  -- cached. Forced refreshes (unknown kid) have their own limiter, so a
  -- rotation right after a regular fetch is still picked up.
  local limiter = (force and "force|" or "refresh|") .. key
  if dict:add(limiter, true, force and min_interval or 5) then
    if not force and usable(conf, entry, now) then
      -- expired but usable: refresh in the background (§7.2)
      if ngx.timer.at(0, background_refresh, conf, kind, key, uri, validate) then
        return entry
      end
    end
    local fetched, ferr = refresh_now(conf, dict, kind, key, uri, validate)
    if fetched then
      return fetched
    end
    -- Kyorux (#226): the fetch may have taken a while; the stale grace is
    -- checked against the time now
    if usable(conf, entry, time()) then
      return entry
    end
    return nil, ferr
  end

  if usable(conf, entry, now) then
    return entry
  end

  -- nothing usable: wait for the refresh another request started
  local deadline = ngx.now() + lock_wait(conf)
  repeat
    entry = get_entry(dict, key)
    if usable(conf, entry, time()) then
      return entry
    end
    if not dict:get("lock|doc|" .. key) and ngx.now() > deadline - lock_wait(conf) + 0.2 then
      -- no refresh in progress (it failed, or none started yet)
      break
    end
    ngx.sleep(0.05)
  until ngx.now() >= deadline
  return nil, "no cached " .. kind .. " and a refresh is already in progress or rate limited"
end


local ADVERTISED_ENDPOINTS = {
  "jwks_uri", "introspection_endpoint", "token_endpoint", "authorization_endpoint",
  "end_session_endpoint", "revocation_endpoint", "userinfo_endpoint",
}


local function discovery_url(conf)
  if conf.discovery_url then
    return conf.discovery_url
  end
  local issuer = conf.issuer
  if sub(issuer, -1) == "/" then
    issuer = sub(issuer, 1, -2)
  end
  return issuer .. "/.well-known/openid-configuration"
end


local function validate_discovery(conf, d)
  if d.issuer ~= conf.issuer then
    -- the discovery value is not logged: it comes from the provider
    return nil, "the issuer in discovery does not match config.issuer"
  end
  -- advertised endpoints follow the same URL rules as configured ones
  for _, name in ipairs(ADVERTISED_ENDPOINTS) do
    if d[name] ~= nil then
      local ok, err = urls.check_provider_url(d[name], conf.ssl_verify)
      if not ok then
        return nil, "discovery " .. name .. " " .. err
      end
    end
  end
  return d
end
_M._validate_discovery = validate_discovery


-- Discovery document, or nil when the configuration names every endpoint
-- it needs (`jwks_uri` and, if used, `introspection_endpoint`).
function _M.discovery(conf, need)
  if need == "jwks_uri" and conf.jwks_uri then
    return nil
  end
  if need == "introspection_endpoint" and conf.introspection_endpoint then
    return nil
  end

  local uri = discovery_url(conf)
  local entry, err = cached_document(conf, "discovery", uri, function(d)
    return validate_discovery(conf, d)
  end)
  if not entry then
    return nil, err
  end
  -- cached documents are shared by URL: validate against this instance's
  -- issuer on every use, not only when fetched
  return validate_discovery(conf, entry.doc)
end


function _M.endpoint(conf, name)
  if conf[name] then
    return conf[name]
  end
  local doc, err = _M.discovery(conf, name)
  if not doc then
    return nil, err
  end
  local value = doc[name]
  if type(value) ~= "string" or value == "" then
    return nil, "discovery has no " .. name
  end
  return value
end


-- JWK checks (§9.5): matching key type for the algorithm, no private keys.
local KTY = {
  RS256 = "RSA", RS384 = "RSA", RS512 = "RSA",
  PS256 = "RSA", PS384 = "RSA", PS512 = "RSA",
  ES256 = "EC", ES384 = "EC", ES512 = "EC",
  EdDSA = "OKP",
}
local CRV = { ES256 = "P-256", ES384 = "P-384", ES512 = "P-521" }
local PRIVATE_MEMBERS = { "d", "p", "q", "dp", "dq", "qi", "oth", "k" }


local function jwk_usable(jwk, alg)
  if type(jwk) ~= "table" or jwk.kty ~= KTY[alg] then
    return false
  end
  if CRV[alg] and jwk.crv ~= CRV[alg] then
    return false
  end
  if alg == "EdDSA" and jwk.crv ~= "Ed25519" and jwk.crv ~= "Ed448" then
    return false
  end
  if jwk.use ~= nil and jwk.use ~= "sig" then
    return false
  end
  if jwk.alg ~= nil and jwk.alg ~= alg then
    return false
  end
  -- RFC 7517 §4.3: when the operations are listed, verification must be one
  if jwk.key_ops ~= nil then
    if type(jwk.key_ops) ~= "table" then
      return false
    end
    local verify = false
    for _, op in ipairs(jwk.key_ops) do
      if op == "verify" then
        verify = true
      end
    end
    if not verify then
      return false
    end
  end
  for _, m in ipairs(PRIVATE_MEMBERS) do
    if jwk[m] ~= nil then
      return false
    end
  end
  return true
end


local function validate_jwks(doc)
  local keys = doc.keys
  if type(keys) ~= "table" then
    return nil, "JWKS has no keys"
  end
  -- Kyorux (#226): a JSON array (fetch_json keeps arrays apart from
  -- objects): an object of keys, even an empty one, would be read as no
  -- keys and replace a usable key set
  if getmetatable(keys) ~= kong_cjson.array_mt then
    return nil, "JWKS keys is not an array"
  end
  return doc
end


local function load_key(conf, jwks_uri, gen, jwk)
  -- same isolation as the shared cache (URL and TLS settings), plus a hash
  -- of the whole JWK
  local raw = cjson.encode(jwk)
  local cache_key = tls_key(conf) .. "|" .. jwks_uri .. "|" .. tostring(gen) .. "|"
                    .. to_hex(digest.new("sha256"):final(raw))
  local key = keys_cache:get(cache_key)
  if key then
    return key
  end
  local k, err = pkey.new(raw, { format = "JWK" })
  if not k then
    return nil, err
  end
  keys_cache:set(cache_key, k, 3600)
  return k
end


local function find_key(jwks, alg, kid)
  local candidates = {}
  for _, jwk in ipairs(jwks.keys) do
    if jwk_usable(jwk, alg) and (kid == nil or jwk.kid == kid) then
      candidates[#candidates + 1] = jwk
    end
  end
  if kid == nil and #candidates ~= 1 then
    -- a token without `kid` is only accepted when exactly one key fits
    return nil
  end
  return candidates[1]
end


-- Kyorux: use the same discovery and JWKS refresh path on hits and misses.
local function jwks_document(conf)
  local jwks_uri, err = _M.endpoint(conf, "jwks_uri")
  if not jwks_uri then
    return nil, err
  end

  local entry, ferr = cached_document(conf, "jwks", jwks_uri, validate_jwks)
  if not entry then
    return nil, ferr
  end
  return entry, jwks_uri
end


-- Public key for (alg, kid). Returns key, nil, nil, generation
-- or nil, kind, err.
function _M.signing_key(conf, alg, kid)
  local entry, jwks_uri = jwks_document(conf)
  if not entry then
    return nil, _M.UNAVAILABLE, jwks_uri
  end

  local jwk = find_key(entry.doc, alg, kid)
  if not jwk and kid ~= nil then
    -- unknown kid: one forced refresh per jwks_refresh_min_interval (§7.2)
    local refreshed = cached_document(conf, "jwks", jwks_uri, validate_jwks,
                                      true, conf.jwks_refresh_min_interval)
    if refreshed and refreshed.gen ~= entry.gen then
      entry = refreshed
      jwk = find_key(entry.doc, alg, kid)
    end
  end

  if not jwk then
    return nil, _M.INVALID, "no usable key for the token's alg and kid"
  end

  local key, kerr = load_key(conf, jwks_uri, entry.gen, jwk)
  if not key then
    return nil, _M.INVALID, "cannot load JWK: " .. tostring(kerr)
  end
  -- the key set's generation: a token verified with this key is reused only
  -- while it is current (bearer.lua, #206)
  return key, nil, nil, entry.gen
end


-- The generation of the JWKS that signing_key would use now, or nil, kind,
-- err when it would fail the same way. A fetch that stores a body differing
-- from the stored one (SHA-256) creates a new generation (set_entry, #228),
-- so a stored key set without a removed key always has a new one; a
-- byte-identical body keeps it.
function _M.jwks_gen(conf)
  local entry, err = jwks_document(conf)
  if not entry then
    return nil, _M.UNAVAILABLE, err
  end
  return entry.gen
end


-- Client authentication for token and introspection endpoints.
function _M.client_auth(conf, body, headers)
  if conf.client_auth_method == "client_secret_basic" then
    headers.Authorization = "Basic " .. ngx.encode_base64(
      ngx.escape_uri(conf.client_id) .. ":" .. ngx.escape_uri(conf.client_secret or ""))
  elseif conf.client_auth_method == "client_secret_post" then
    body.client_id = conf.client_id
    body.client_secret = conf.client_secret
  else
    body.client_id = conf.client_id
  end
end


-- for tests
function _M._reset()
  keys_cache:flush_all()
  docs_cache:flush_all()
  for _, name in ipairs({ SHM, state.DICT }) do
    local dict = ngx.shared[name]
    if dict then
      dict:flush_all()
    end
  end
end


_M._jwk_usable = jwk_usable
_M._find_key = find_key
_M._cached_document = cached_document
_M._validate_jwks = validate_jwks
_M._set_entry = set_entry
_M._tls_key = tls_key
_M._discovery_url = discovery_url


return _M
