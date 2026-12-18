-- Production-like request: apikey + client header + X-Forwarded-For.
-- BODY_KB > 0 sends a POST with that many KB (selfie/document upload), else GET by id.
local nkeys = tonumber(os.getenv("KEYS") or "200")
local body_kb = tonumber(os.getenv("BODY_KB") or "0")
local t = {}
setup = function(thread) thread:set("id", #t); table.insert(t, thread) end
init = function()
  math.randomseed(os.time() + id * 7919)
  if body_kb > 0 then
    wrk.method = "POST"
    wrk.body = string.rep("A", body_kb * 1024)
    wrk.headers["Content-Type"] = "application/octet-stream"
  end
end
request = function()
  wrk.headers["apikey"] = string.format("bench-key-%05d-0123456789abcdef", math.random(0, nkeys - 1))
  wrk.headers["x-client"] = "sdk-android-5.2"
  wrk.headers["X-Forwarded-For"] = string.format("83.%d.%d.%d", math.random(0,255), math.random(0,255), math.random(1,254))
  local path = "/api/v1/items"
  if body_kb == 0 then path = path .. string.format("/%08x%08x%08x%08x", math.random(0, 0x7fffffff), math.random(0, 0x7fffffff), math.random(0, 0x7fffffff), math.random(0, 0x7fffffff)) end
  return wrk.format(nil, path)
end
done = function(summary, latency, requests)
  io.write(string.format("RESULT rps=%.0f p50=%.2f p90=%.2f p99=%.2f errors=%d non2xx=%d\n",
    summary.requests / (summary.duration / 1e6),
    latency:percentile(50) / 1000, latency:percentile(90) / 1000, latency:percentile(99) / 1000,
    summary.errors.connect + summary.errors.read + summary.errors.write + summary.errors.timeout,
    summary.errors.status))
end
