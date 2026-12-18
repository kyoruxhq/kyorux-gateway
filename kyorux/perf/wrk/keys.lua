-- Random consumer key per request. KEYS = number of consumers loaded by decK.
local nkeys = tonumber(os.getenv("KEYS") or "200")
local t = {}
setup = function(thread) thread:set("id", #t); table.insert(t, thread) end
init = function() math.randomseed(os.time() + id * 7919) end
request = function()
  wrk.headers["apikey"] = string.format("bench-key-%05d-0123456789abcdef", math.random(0, nkeys - 1))
  return wrk.format(nil)
end
done = function(summary, latency, requests)
  io.write(string.format("RESULT rps=%.0f p50=%.2f p90=%.2f p99=%.2f errors=%d non2xx=%d\n",
    summary.requests / (summary.duration / 1e6),
    latency:percentile(50) / 1000, latency:percentile(90) / 1000, latency:percentile(99) / 1000,
    summary.errors.connect + summary.errors.read + summary.errors.write + summary.errors.timeout,
    summary.errors.status))
end
