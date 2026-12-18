-- Random backend per request. N = backends; KIND = h (HTTP) or s (HTTPS).
local n = tonumber(os.getenv("N") or "200")
local kind = os.getenv("KIND") or "h"
local t = {}
setup = function(thread) thread:set("id", #t); table.insert(t, thread) end
init = function() math.randomseed(os.time() + id * 7919) end
-- QUERY: optional query string, e.g. a sentinel that must never reach the
-- keepalive warning (#141 review)
local query = os.getenv("QUERY")
local suffix = query and ("?" .. query) or ""
request = function() return wrk.format("GET", string.format("/%s/%d%s", kind, math.random(0, n - 1), suffix)) end
-- Status histogram (#141 review): wrk's errors.status only counts >= 400, so
-- 1xx/3xx answers would pass as valid. Counted per thread, summed in done().
s2, sother = 0, 0   -- globals: thread:get() reads only globals
response = function(status)
  if status >= 200 and status < 300 then s2 = s2 + 1 else sother = sother + 1 end
end
local function statuses()
  local a, b = 0, 0
  for _, thread in ipairs(t) do a = a + (thread:get("s2") or 0); b = b + (thread:get("sother") or 0) end
  return a, b
end

done = function(summary, latency)
  local s2xx, sother = statuses()
  io.write(string.format("RESULT rps=%.0f p50=%.2f p90=%.2f p99=%.2f errors=%d non2xx=%d s2xx=%d sother=%d\n",
    summary.requests / (summary.duration / 1e6),
    latency:percentile(50) / 1000, latency:percentile(90) / 1000, latency:percentile(99) / 1000,
    summary.errors.connect + summary.errors.read + summary.errors.write + summary.errors.timeout,
    summary.errors.status, s2xx, sother))
end
