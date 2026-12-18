-- Kyorux: OpenID Connect plugin (#182), socket wrapper for provider calls.
-- Spec: docs/specs/kyorux-oidc.md §7.3
--
-- lua-resty-http reads the status line and headers with receive("*l"),
-- which has no length limit, and every read re-arms the socket timeout, so
-- a provider that drips its answer, or sends an endless header, holds the
-- request and its memory. (A proxy's answer to CONNECT is read inside
-- connect, before this wrapper, with the call's socket timeouts.) This wrapper replaces the client's
-- socket after connect: every read is served from receiveany() through a
-- small buffer, each read gets only what is left of the call's deadline,
-- a line (status, header, chunk size, trailer) is at most MAX_LINE bytes,
-- the status line and headers together at most MAX_LINES_TOTAL (trailers
-- the same, apart), and the whole answer at most `max_bytes`.
-- Kyorux (#209): it also checks the framing of a chunked body, so a
-- connection whose chunked answer ended cleanly can go back to the pool.
local ngx = ngx
local type = type
local setmetatable = setmetatable
local sub = string.sub
local find = string.find
local match = string.match
local gsub = string.gsub
local min = math.min
local max = math.max
local floor = math.floor


local MAX_LINE = 8192
local MAX_LINES_TOTAL = 64 * 1024
local READ_SIZE = 16384


local _M = {}
_M.MAX_LINE = MAX_LINE
_M.MAX_LINES_TOTAL = MAX_LINES_TOTAL


local methods = {}


local mt = {
  __index = function(self, k)
    local m = methods[k]
    if m then
      return m
    end
    -- anything else (send, settimeout(s), getreusedtimes...) goes to the
    -- real socket
    local inner = self.inner
    local v = inner[k]
    if type(v) == "function" then
      return function(_, ...)
        return v(inner, ...)
      end
    end
    return v
  end,
}


-- what is left of the deadline as a socket timeout (ms), or nil when none
local function arm(self)
  if not self.deadline then
    return true
  end
  local left = self.deadline - ngx.now()
  if left <= 0 then
    return nil, "timeout"
  end
  -- 0 would mean the nginx default (60 s)
  self.inner:settimeout(max(1, min(self.timeout, floor(left * 1000))))
  return true
end


-- Kyorux (#226): sending the request is bounded by the deadline too, not
-- only reading the answer
function methods:send(data)
  local ok, err = arm(self)
  if not ok then
    return nil, err
  end
  return self.inner:send(data)
end


-- Appends at least one byte to the buffer. Returns true, or nil, err.
-- Every failed read is remembered in `last_error`: lua-resty-http drops
-- some of them (a timeout while reading a body delimited by the connection
-- close looks like its end), and the caller checks it.
local function fill(self, want)
  local ok, err = arm(self)
  if not ok then
    self.last_error = err
    return nil, err
  end
  local data
  data, err = self.inner:receiveany(min(READ_SIZE, max(1, want or READ_SIZE)))
  if not data then
    self.last_error = err
    return nil, err
  end
  self.received = self.received + #data
  if self.received > self.max_bytes then
    self.last_error = "response too large"
    return nil, "response too large"
  end
  self.buf = self.buf .. data
  return true
end


local function take(self, n)
  local out = sub(self.buf, 1, n)
  self.buf = sub(self.buf, n + 1)
  return out
end


-- What each kind of line counts against: the status line and headers share
-- MAX_LINES_TOTAL, trailer fields get the same amount of their own, and
-- chunk-size lines only MAX_LINE each and the response size limit, so a
-- valid body in many small chunks is not refused (#213).
local BUDGETS = {
  head = { "lines", "response headers too large" },
  trailer = { "trailer_lines", "response trailers too large" },
}


-- One line from the buffer, without its LF (a CR before it is kept), or
-- nil, err, partial. `kind`: "head" (default), "trailer" or "size".
local function raw_line(self, kind)
  local budget = BUDGETS[kind or "head"]
  while true do
    local i = find(self.buf, "\n", 1, true)
    if i then
      if i - 1 > MAX_LINE then
        return nil, "response line too long", ""
      end
      if budget then
        local used = self[budget[1]] + i
        self[budget[1]] = used
        if used > MAX_LINES_TOTAL then
          return nil, budget[2], ""
        end
      end
      return sub(take(self, i), 1, -2)
    end
    if #self.buf > MAX_LINE then
      return nil, "response line too long", ""
    end
    local ok, err = fill(self)
    if not ok then
      return nil, err, take(self, #self.buf)
    end
  end
end


-- Exactly n bytes, or nil, err, partial.
local function raw_bytes(self, n)
  while #self.buf < n do
    local ok, err = fill(self, n - #self.buf)
    if not ok then
      return nil, err, take(self, #self.buf)
    end
  end
  return take(self, n)
end


-- Chunked bodies (RFC 9112 §7.1). lua-resty-http reads them with
-- receive("*l") for each chunk-size line, receive(n) for the data and
-- receive(2) for the CRLF after each chunk and after the last one, but it
-- ignores that last read's result and never reads trailer fields, so it
-- cannot tell a correctly framed end. These reads go through `chunk_*`
-- below, which check the framing: the size line is hex digits (optionally
-- followed by chunk extensions) ending in CRLF, the data has exactly that
-- size, a CRLF follows it, and the trailer section after the last chunk is
-- read and dropped (RFC 9110 §6.5) within the line limits and the deadline.
-- Only then is the stream `complete`, and only a complete stream may go back
-- to the pool. Any other read fails and is kept in `last_error`, which the
-- caller checks because lua-resty-http drops the error of its last read.
-- States: size -> data -> crlf -> size ... -> trailers -> done; or failed.
local MALFORMED = "malformed chunked body"
-- 8 significant hex digits: 4 GB, far above any size limit
local MAX_SIZE_DIGITS = 8


local function chunk_fail(self, err)
  if self.chunk_state == "failed" then
    -- lua-resty-http may read on after an error it ignored: keep the first
    return nil, self.last_error, ""
  end
  self.chunk_state = "failed"
  self.last_error = err
  return nil, err, ""
end


local function chunk_size_line(self)
  if self.chunk_state ~= "size" then
    return chunk_fail(self, MALFORMED)
  end
  local line, err, partial = raw_line(self, "size")
  if not line then
    self.chunk_state = "failed"
    self.last_error = err == "closed" and "truncated response" or err
    return nil, err, partial
  end
  -- chunk-size [ chunk-ext ] CRLF; BWS is allowed before the ";"
  local digits = match(line, "^(%x+)[ \t]*\r$")
                 or match(line, "^(%x+)[ \t]*;[^\r]*\r$")
  if not digits then
    return chunk_fail(self, MALFORMED)
  end
  digits = gsub(digits, "^0+", "")
  if #digits > MAX_SIZE_DIGITS then
    return chunk_fail(self, "response too large")
  end
  local size = tonumber(digits, 16) or 0
  -- what can still be read: the limit minus what was read, plus what is
  -- read but still in the buffer
  if size > self.max_bytes - self.received + #self.buf then
    return chunk_fail(self, "response too large")
  end
  if size > 0 then
    self.chunk_state = "data"
    self.chunk_left = size
    return digits
  end
  self.chunk_state = "trailers"
  return "0"
end


-- trailer fields, read and dropped up to the empty line that ends them
local function chunk_trailers(self)
  while true do
    local line, err = raw_line(self, "trailer")
    if not line then
      return chunk_fail(self, err == "closed" and "truncated response" or err)
    end
    if line == "\r" then
      self.chunk_state = "done"
      self.complete = true
      return "\r\n"
    end
    -- field-name ":" field-value CRLF
    if not match(line, "^[%w!#$%%&'*+.^_`|~-]+:[^\r]*\r$") then
      return chunk_fail(self, MALFORMED)
    end
  end
end


local function chunk_bytes(self, n)
  local st = self.chunk_state
  if st == "data" then
    if n > self.chunk_left then
      return chunk_fail(self, MALFORMED)
    end
    local data, err, partial = raw_bytes(self, n)
    if not data then
      self.chunk_state = "failed"
      return nil, err, partial
    end
    self.chunk_left = self.chunk_left - n
    if self.chunk_left == 0 then
      self.chunk_state = "crlf"
    end
    return data
  end
  if n ~= 2 then
    return chunk_fail(self, MALFORMED)
  end
  if st == "crlf" then
    local data, err = raw_bytes(self, 2)
    if not data then
      return chunk_fail(self, err == "closed" and "truncated response" or err)
    end
    if data ~= "\r\n" then
      return chunk_fail(self, MALFORMED)
    end
    self.chunk_state = "size"
    return data
  end
  if st == "trailers" then
    return chunk_trailers(self)
  end
  return chunk_fail(self, MALFORMED)
end


-- receive("*l"), receive(n) and receive("*a"), with ngx_lua's results:
-- data; or nil, err, partial.
function methods:receive(pattern)
  if self.chunk_lines and not self.chunk_state then
    -- set by the caller once the headers are read: a chunked body follows
    self.chunk_state = "size"
  end

  if pattern == nil or pattern == "*l" then
    if self.chunk_state then
      return chunk_size_line(self)
    end
    local line, err, partial = raw_line(self)
    if not line then
      return nil, err, partial
    end
    -- like ngx_lua: no LF, and every CR is dropped
    return (gsub(line, "\r", ""))
  end

  if type(pattern) == "number" then
    local n = floor(pattern)
    if n <= 0 then
      return ""
    end
    if self.chunk_state then
      return chunk_bytes(self, n)
    end
    return raw_bytes(self, n)
  end

  if pattern == "*a" then
    if self.chunk_state then
      return chunk_fail(self, MALFORMED)
    end
    while true do
      local ok, err = fill(self)
      if not ok then
        if err == "closed" then
          return take(self, #self.buf)
        end
        return nil, err, take(self, #self.buf)
      end
    end
  end

  return nil, "unsupported receive pattern"
end


function methods:receiveany(n)
  if #self.buf > 0 then
    return take(self, min(n, #self.buf))
  end
  local ok, err = fill(self, n)
  if not ok then
    return nil, err
  end
  return take(self, min(n, #self.buf))
end


function methods:receiveuntil()
  return nil, "receiveuntil is not supported on provider sockets"
end


function methods:setkeepalive(...)
  if #self.buf > 0 then
    -- bytes past the response: the connection is not reusable
    return self.inner:close()
  end
  if self.chunk_lines and (not self.complete or self.last_error) then
    -- a chunked body whose end was not seen whole: what follows is unknown
    return self.inner:close()
  end
  return self.inner:setkeepalive(...)
end


-- `deadline`: ngx.now() value or nil; `timeout`: the configured socket
-- timeout (ms); `max_bytes`: limit for everything read.
function _M.wrap(sock, deadline, timeout, max_bytes)
  return setmetatable({
    inner = sock,
    deadline = deadline,
    timeout = timeout,
    max_bytes = max_bytes,
    buf = "",
    received = 0,
    lines = 0,
    trailer_lines = 0,
    last_error = false,
    -- chunked body: set by the caller (chunk_lines), then by the reads
    chunk_lines = false,
    chunk_state = false,
    chunk_left = 0,
    complete = false,
  }, mt)
end


return _M
