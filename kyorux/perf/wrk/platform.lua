-- Multi-service platform mix (kyorux/perf/platform): weighted requests across
-- eight services, JSON and multipart bodies, random tenant API key per request.
local consumers = tonumber(os.getenv("CONSUMERS") or "200")
local KB, MB = 1024, 1024 * 1024
local BOUNDARY = "----kyoruxperf7MA4YWxkTrZu0gW"

local function multipart(field, filename, ctype, size)
  return table.concat({
    "--", BOUNDARY, "\r\n",
    'Content-Disposition: form-data; name="', field, '"; filename="', filename, '"\r\n',
    "Content-Type: ", ctype, "\r\n\r\n", string.rep("A", size), "\r\n",
    "--", BOUNDARY, "--\r\n" })
end
local function photo_json(size) return '{"photo":"' .. string.rep("A", size) .. '"}' end

-- weight (percent), method, path, body builder (nil = no body)
local MIX = {
  -- image analysis 25 %
  { 9, "POST", "/images/v1/compare", function() return photo_json(600 * KB), "application/json" end },
  { 6, "POST", "/images/v1/inspect", function() return photo_json(600 * KB), "application/json" end },
  { 5, "POST", "/images/v1/templates", function() return photo_json(400 * KB), "application/json" end },
  { 5, "POST", "/images/v1/templates/compare", function() return photo_json(300 * KB), "application/json" end },
  -- video analysis 5 %
  { 2, "POST", "/videos/v1/analyze", function() return multipart("video", "v.mp4", "video/mp4", 6 * MB), "multipart/form-data; boundary=" .. BOUNDARY end },
  { 2, "POST", "/videos/v1/frames", function() return multipart("video", "v.mp4", "video/mp4", 5 * MB), "multipart/form-data; boundary=" .. BOUNDARY end },
  { 1, "POST", "/videos/v1/inspect", function() return multipart("video", "v.webm", "video/webm", 8 * MB), "multipart/form-data; boundary=" .. BOUNDARY end },
  -- onboarding uploads 20 %
  { 4, "POST", "/onboarding/v1/cases", function() return '{"type":"standard","country":"ES"}', "application/json" end },
  { 8, "POST", "/onboarding/v1/cases/documents", function() return multipart("document", "doc.jpg", "image/jpeg", 2 * MB), "multipart/form-data; boundary=" .. BOUNDARY end },
  { 6, "POST", "/onboarding/v1/cases/images", function() return multipart("image", "img.jpg", "image/jpeg", 700 * KB), "multipart/form-data; boundary=" .. BOUNDARY end },
  { 2, "PUT", "/onboarding/v1/cases/close", function() return '{"close":true}', "application/json" end },
  -- status and results 15 %
  { 10, "GET", "/onboarding/v1/cases/status" },
  { 5, "GET", "/onboarding/v1/cases/results" },
  -- audio analysis 10 %
  { 6, "POST", "/audio/v1/compare", function() return multipart("audio", "a.wav", "audio/wav", 200 * KB), "multipart/form-data; boundary=" .. BOUNDARY end },
  { 2, "POST", "/audio/v1/search", function() return multipart("audio", "a.wav", "audio/wav", 200 * KB), "multipart/form-data; boundary=" .. BOUNDARY end },
  { 2, "POST", "/audio/v1/templates", function() return multipart("audio", "a.wav", "audio/wav", 300 * KB), "multipart/form-data; boundary=" .. BOUNDARY end },
  -- accounts 5 %
  { 2, "POST", "/accounts/v1/users/codes", function() return photo_json(300 * KB), "application/json" end },
  { 1, "POST", "/accounts/v1/users", function() return photo_json(50 * KB), "application/json" end },
  { 1, "POST", "/accounts/v1/users/verify", function() return photo_json(400 * KB), "application/json" end },
  { 1, "GET", "/accounts/v1/users/profile" },
  -- signatures 5 %
  { 2, "POST", "/signatures/v1/requests", function() return '{"document":"contract.pdf","signers":1}', "application/json" end },
  { 2, "POST", "/signatures/v1/requests/sign", function() return multipart("image", "s.jpg", "image/jpeg", 600 * KB), "multipart/form-data; boundary=" .. BOUNDARY end },
  { 1, "GET", "/signatures/v1/requests/document" },
  -- file downloads 10 %, reports 5 %
  { 7, "GET", "/files/v1/objects" },
  { 3, "GET", "/files/v1/objects/metadata" },
  { 3, "GET", "/reports/v1/usage" },
  { 2, "GET", "/reports/v1/summary" },
}

local t = {}
setup = function(thread) thread:set("id", #t); table.insert(t, thread) end

local cumulative, total, bodies = {}, 0, {}
init = function()
  math.randomseed(os.time() + id * 7919)
  for i, m in ipairs(MIX) do
    total = total + m[1]; cumulative[i] = total
    if m[4] then bodies[i] = { m[4]() } end   -- built once per thread
  end
end

request = function()
  local r, i = math.random(1, total), 1
  while cumulative[i] < r do i = i + 1 end
  local m = MIX[i]
  local headers = { apikey = string.format("tenant-key-%03d-0123456789abcdef", math.random(0, consumers - 1)) }
  local body = bodies[i]
  if body then headers["Content-Type"] = body[2] end
  return wrk.format(m[2], m[3], headers, body and body[1] or nil)
end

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
  io.write(string.format("RESULT rps=%.1f p50=%.0f p90=%.0f p99=%.0f errors=%d non2xx=%d s2xx=%d sother=%d MB_in=%.0f\n",
    summary.requests / (summary.duration / 1e6),
    latency:percentile(50) / 1000, latency:percentile(90) / 1000, latency:percentile(99) / 1000,
    summary.errors.connect + summary.errors.read + summary.errors.write + summary.errors.timeout,
    summary.errors.status, s2xx, sother, summary.bytes / 1048576))
end
