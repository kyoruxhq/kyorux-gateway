-- Kyorux: OpenID Connect plugin (#182), per-node coordination state.
-- Spec: docs/specs/kyorux-oidc.md §7.1
--
-- The `kyorux_oidc_state` shared dictionary holds what must not disappear
-- under cache pressure: logout records and locks. Only requests of logged-in
-- users write records there (a logout, a new login over an old one, a
-- rejected refresh); anything an anonymous request can trigger (used login
-- states, refresh results) stays in the cache. Every
-- write to it uses safe_add or safe_set, so nothing in it is ever evicted
-- (a full dictionary refuses new entries instead). Caches (documents,
-- introspection answers, refresh results) stay in `kyorux_oidc`.
--
-- Locks are leases with an owner. A shared-dictionary call is atomic, but a
-- check followed by a write is two calls, and another worker (another
-- process) can run in between. Nothing between them yields, so that gap is
-- only CPU time; a lease counts as held only while it has more than MARGIN
-- seconds left, so it cannot expire, and be taken by another worker, inside
-- that gap. This assumes the worker process is not suspended for MARGIN
-- seconds or more between the two calls (the shared dictionary has no
-- compare-and-set); a stall that long (swap, a frozen VM) could let a late
-- worker act on a lease that has passed to another (#228). The check
-- itself reads the owner and the TTL separately, so it reads the owner again
-- after the TTL (held), or the TTL could be a successor's.
local rand = require "resty.openssl.rand"
local to_hex = require("resty.string").to_hex


local ngx = ngx


local _M = {}


_M.DICT = "kyorux_oidc_state"
-- Kyorux (#228): refresh locks of cookie-stored sessions live apart from the
-- logout records: a state dictionary full of records (each kept until its
-- login's deadline) would otherwise stop every refresh on the node
_M.LOCKS = "kyorux_oidc_locks"
_M.MARGIN = 1


function _M.dict(name)
  name = name or _M.DICT
  local dict = ngx.shared[name]
  if not dict then
    return nil, "lua_shared_dict " .. name .. " is not defined"
  end
  return dict
end


-- When each dictionary of this worker last swept its expired entries.
local last_sweep = {}


-- safe_add or safe_set ("add" or "set") in the state dictionary, or in
-- `dict_name`. A full dictionary first gives up its expired entries
-- (safe_* reclaims at most two of them per call), at most once a second
-- per worker: a sweep walks the whole dictionary under its lock when
-- nothing in it has expired. Returns true; false when add found the key;
-- or nil, err.
function _M.write(op, key, value, ttl, dict_name, forcible)
  local dict, err = _M.dict(dict_name)
  if not dict then
    return nil, err
  end
  local f
  if forcible then
    -- a cache entry: may evict others, so it never fails for lack of room
    f = op == "add" and dict.add or dict.set
  else
    f = op == "add" and dict.safe_add or dict.safe_set
  end
  local ok
  ok, err = f(dict, key, value, ttl)
  if not ok and err == "no memory" then
    local name = dict_name or _M.DICT
    local now = ngx.now()
    if now - (last_sweep[name] or 0) >= 1 then
      last_sweep[name] = now
      dict:flush_expired(100)
      ok, err = f(dict, key, value, ttl)
    end
  end
  if ok then
    return true
  end
  if err == "exists" then
    return false
  end
  return nil, err
end


function _M.get(key)
  local dict, err = _M.dict()
  if not dict then
    return nil, err
  end
  return dict:get(key)
end


-- Takes the lease `key` for `hold` seconds, waiting up to `wait` seconds,
-- in the state dictionary or in `dict_name`, written with safe_add (it never
-- evicts anything) or, `forcible`, with add (it never fails for lack of
-- room; a lease something evicts is simply lost: held() is false and its
-- holder writes nothing). Returns a handle; or nil, err ("timeout" when
-- another owner kept it).
function _M.lock(key, wait, hold, dict_name, forcible)
  local id = rand.bytes(16)
  if not id then
    return nil, "cannot generate a lock owner"
  end
  local handle = { key = "lock|" .. key, owner = to_hex(id), dict = dict_name or _M.DICT }
  local deadline = ngx.now() + wait
  repeat
    local ok, err = _M.write("add", handle.key, handle.owner, hold, handle.dict, forcible)
    if ok then
      handle.expires = ngx.now() + hold
      return handle
    end
    if ok == nil then
      return nil, err
    end
    ngx.sleep(0.05)
  until ngx.now() >= deadline
  return nil, "timeout"
end


-- Whether the lease is still this handle's, with more than MARGIN seconds
-- left. Call it right before the write it protects, with nothing that
-- yields in between. In a cache (a forcible lease), the read also makes the
-- lease the most recently used entry (ngx_lua 0.10.32rc7 shdict.c:220), and
-- eviction takes the least recently used first, so it cannot be evicted in
-- that gap unless every other entry goes first.
function _M.held(handle)
  -- the worker's cached clock can lag under load; expiry is judged on the
  -- current time, as the worker that may take the lease next would see it
  ngx.update_time()
  local dict = handle and ngx.shared[handle.dict or _M.DICT]
  if not dict or dict:get(handle.key) ~= handle.owner then
    return false
  end
  local ttl = dict:ttl(handle.key)
  -- the owner and the TTL are two reads: between them the lease may expire
  -- and a successor take it with a fresh TTL. Owners are random and never
  -- reused, so the owner read again after the TTL proves that the TTL was
  -- this lease's (#228).
  if dict:get(handle.key) ~= handle.owner then
    return false
  end
  return ttl ~= nil and ttl > _M.MARGIN
end


-- Releases the lease if it is still this handle's; a lease about to expire
-- is left to expire (another worker may take it right then).
function _M.unlock(handle)
  if not handle or handle.released then
    return
  end
  handle.released = true
  if _M.held(handle) then
    ngx.shared[handle.dict or _M.DICT]:delete(handle.key)
  end
end


-- The deadline for the calls made under a lease: MARGIN plus one second
-- before it expires. Callers take the lease for their own budget plus
-- LEASE_EXTRA, so the deadline is their budget.
_M.LEASE_EXTRA = _M.MARGIN + 1

function _M.deadline(handle)
  return (handle.expires or ngx.now()) - _M.LEASE_EXTRA
end


return _M
