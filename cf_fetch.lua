-- Range requests for Comic Fit, over LuaSocket: one attempt per call.
--
-- fetch.attempt(url, first, last, username, password, validator)
--   -> body, meta
--   |  nil, err, retry
-- first = nil with last = n asks for the last n bytes. validator (an ETag or
-- Last-Modified string) is sent as If-Range; a 200 in reply gives "changed".
-- meta = { total, etag, last_modified }.
--
-- Nothing here waits or retries: one call makes one request (plus at most
-- MAX_REDIRECTS same-host redirects, which are followed at once). The retry
-- policy and its waits live in cf_job, which reschedules the request on
-- KOReader's main loop instead of sleeping on it. `retry` says what kind of
-- failure this was:
--   nil                                   final: never retry
--   { kind = "network" }                  a network error, a 5xx or a short
--                                         body; counts toward the three
--   { kind = "ratelimit", after = n|nil } a 429; `after` is Retry-After in
--                                         seconds, nil when absent or not a
--                                         number of seconds
-- Errors: "norange", "redirect", "auth" (401), "blocked" (403 or an html
-- body), "changed", "network: <detail>" (retry or final, as above).
--
-- Memory: the body is gathered as LuaSocket's small chunks and joined once;
-- the chunk list is dropped as soon as it is joined, so the peak is about
-- twice the range asked for (2 x cf_job.MAX_BATCH). A body is never allowed
-- to grow past the range asked for plus BODY_SLACK: a server that ignores
-- the range and sends the whole file (a 200, perhaps hundreds of MB) is cut
-- off there and gets "changed" or "norange" (or "blocked" for an html body),
-- instead of filling the device's memory.
--
-- The sink also enforces socketutil's total timeout, as KOReader's own
-- table_sink does (a timeout is a retryable network error).
--
-- Never logs or returns the login, an Authorization header or the URL.
--
-- One connection, kept (added 2026-12-10, after a device run spent about
-- 53 of its 104 s of fetching on a new TCP and TLS connection per request):
-- requests to the same scheme, host and port go over one kept connection.
--   - How: socket.http.request takes a `create` function in the request
--     table and calls it once per request (http.open: create(), then
--     settimeout(http.TIMEOUT), then connect). Ours returns a thin wrapper
--     around the kept socket: connect does nothing once it is connected,
--     close does nothing, everything else goes to the socket. The kept
--     socket itself is made by the library's own scheme table
--     (socket.http.schemes[scheme].create, LuaSocket 3.1), exactly as the
--     library makes it when no `create` is given: socket.tcp for http (which
--     KOReader's socketutil patches to carry its timeouts), ssl.https.tcp for
--     https (LuaSec's defaults: TLS settings, SNI and certificate checking
--     are whatever KOReader has today). The request says Connection:
--     keep-alive, TE (LuaSocket's own default is "close, TE").
--   - Timeouts: http.open calls settimeout(http.TIMEOUT) on every request,
--     and socketutil:set_timeout sets http.TIMEOUT first, so a kept socket
--     gets the block timeout for each request as a new one would. The sink
--     below enforces the total timeout per request, as before.
--   - Kept only after a 206 whose body was read whole by its length
--     (Content-Length, not chunked), from an HTTP/1.1 reply that didn't say
--     Connection: close. Anything else (an error, a timeout, a body that was
--     too long, a redirect, any other status) really closes it. A connection
--     idle more than IDLE_LIMIT seconds, or for another scheme, host or port,
--     is closed and a new one opened.
--   - A kept connection the server has closed meanwhile shows up as a
--     failure before any trusted reply (an error other than a timeout with
--     no body received, a 408, or no status line). That request is sent
--     once more at once on a new connection, inside the same attempt, so
--     cf_job's retries never see it. A failure on a new connection, and a
--     timeout on any (a slow server, not a closed one: sending it again at
--     once would block the interface for a second timeout), is reported as
--     before, and cf_job's next attempt gets a new connection.
--   - M.close() closes and forgets the connection; cf_job calls it when a
--     job ends. A forked worker never calls into this module; the kept
--     socket stays referenced here, so a child's collector never finalizes
--     it (LuaSec's finalizer would send a TLS close_notify on the shared
--     connection), and M.markChild() makes a child leave it alone for good.
--   - Without what this needs (no socket.http.schemes, a proxy set, or a
--     socket.http.request that never calls our create), every request opens
--     its own connection, as before. M.reuseStatus() says which.

local M = {}

local socket_http = require("socket.http")
local has_socketutil, socketutil = pcall(require, "socketutil")
if not has_socketutil then socketutil = nil end

M.MAX_REDIRECTS = 3
M.BODY_SLACK = 65536   -- room past the range for an error or redirect page
M.IDLE_LIMIT = 60      -- seconds: a connection idle longer is not reused

-- Seconds, for the idle limit (replaceable by the tests).
M.clock = function()
    local ok, socket = pcall(require, "socket")
    if ok and type(socket) == "table" and socket.gettime then return socket.gettime() end
    return os.time()
end

local conn = nil       -- the kept connection: { key, factory, sock, connected, last }
local opened = 0       -- connections opened (connects tried, or requests made
                       -- without a kept connection: each opens its own) since load
local quiet = 0        -- requests sent again after a stale kept connection
local in_child = false
local create_ignored = false   -- socket.http.request didn't call our create

-- The library's scheme particulars for `scheme`, or nil, why.
local function schemeDef(scheme)
    if in_child then return nil, "in a child process" end
    if create_ignored then return nil, "socket.http ignores create" end
    if socket_http.PROXY then return nil, "a proxy is set" end
    local schemes = socket_http.schemes
    if type(schemes) ~= "table" then return nil, "no socket.http.schemes" end
    local def = schemes[scheme]
    if type(def) ~= "table" or type(def.create) ~= "function" or not tonumber(def.port) then
        return nil, "no " .. tostring(scheme) .. " scheme"
    end
    return def
end

-- "scheme://host:port", lower case, with the scheme's default port.
local function keyOf(url, def)
    local scheme, authority = url:match("^(%a[%w+.-]*)://([^/?#]*)")
    if not scheme then return nil end
    authority = authority:gsub("^.*@", ""):lower()
    local host, port
    if authority:sub(1, 1) == "[" then
        host, port = authority:match("^(%[[^%]]*%]):?(%d*)$")
    else
        host, port = authority:match("^([^:]*):?(%d*)$")
    end
    if not host or host == "" then return nil end
    if port == "" then port = tostring(def.port) end
    return scheme:lower() .. "://" .. host .. ":" .. port
end

local function schemeOf(url)
    local s = type(url) == "string" and url:match("^(%a[%w+.-]*)://")
    return s and s:lower() or nil
end

-- Really closes the kept connection and forgets it. In a child, nothing.
local function drop()
    if in_child then return end
    local c = conn
    conn = nil
    if not c or not c.sock then return end
    local s = c.sock
    c.sock = nil
    pcall(function()
        if type(s.close) == "function" then
            s:close()
        elseif type(s) == "table" and s.sock and s.sock.close then
            -- LuaSec's connection before its handshake: the bare TCP socket
            s.sock:close()
        end
    end)
end

-- What socket.http gets as the socket: the kept one, opened on first use.
local function wrapperFor(c)
    local under = c.sock
    local w = {}
    function w.connect(_, host, port)
        if c.connected then return 1 end
        opened = opened + 1
        local r, e = under:connect(host, port)
        if r then c.connected = true end
        return r, e
    end
    function w.close() return 1 end
    return setmetatable(w, { __index = function(_, name)
        local f = under[name]
        if type(f) ~= "function" then return f end
        return function(_, ...) return f(under, ...) end
    end })
end

local function createFor(c)
    return function()
        c.asked = true
        if not c.sock then
            local s, err = c.factory()
            if not s then return nil, err end
            c.sock = s
        end
        return wrapperFor(c)
    end
end

-- A new (not yet opened) connection, or nil when the scheme's create
-- fails (then the request goes the old way and fails as it always did).
local function newConn(key, def)
    -- For https, {} is the params table LuaSec fills with its defaults
    -- (protocol, options, verify) and mode = "client": what it gets from a
    -- request table that names none of its settings, as ours never do.
    local ok, factory = pcall(def.create, {})
    if not ok or type(factory) ~= "function" then return nil end
    return { key = key, factory = factory, last = M.clock() }
end

local function hostOf(url)
    local authority = url:match("^%a[%w+.-]*://([^/?#]*)")
    if not authority then return nil end
    return (authority:gsub("^.*@", ""):lower())
end

local function sameHostTarget(url, location)
    if type(location) ~= "string" or location == "" then return nil end
    if location:sub(1, 1) == "/" and location:sub(2, 2) ~= "/" then
        local base = url:match("^(%a[%w+.-]*://[^/?#]*)")
        return base and (base .. location) or nil
    end
    -- An absolute target must keep the scheme as well as the host (changed
    -- 2026-12-10): https -> http would send the login in clear text.
    local scheme = location:match("^(%a[%w+.-]*)://")
    if not scheme or scheme:lower() ~= (url:match("^(%a[%w+.-]*)://") or ""):lower() then return nil end
    local h = hostOf(location)
    if h and h == hostOf(url) then return location end
    return nil
end

local function lowerKeys(headers)
    local out = {}
    for k, v in pairs(headers or {}) do out[tostring(k):lower()] = v end
    return out
end

-- One HTTP exchange, over c (the kept connection) when given. Returns
-- code, headers, body, info | nil, detail, nil, info. info = { seen (body
-- chunks that reached the sink), status (the status line), overflow (true
-- when the body passed `limit` bytes and was dropped), first (the body's
-- first byte) }.
local function request(url, headers, username, password, limit, c)
    local chunks, got, first, over, seen = {}, 0, nil, false, 0
    local started = os.time()
    local function sink(chunk)
        if chunk == nil or chunk == "" or over then return 1 end
        seen = seen + 1
        -- KOReader's own sinks (socketutil.table_sink) are what enforce its
        -- total timeout; this one does the same.
        local total = socketutil and tonumber(socketutil.total_timeout)
        if total and total >= 0 and os.time() - started > total then
            return nil, "total timeout"
        end
        first = first or chunk:sub(1, 1)
        got = got + #chunk
        if got > limit then
            over, chunks = true, {}
            return nil, "body too long"
        end
        chunks[#chunks + 1] = chunk
        return 1
    end
    local hdrs = headers
    if c then
        hdrs = {}
        for k, v in pairs(headers) do hdrs[k] = v end
        hdrs["Connection"] = "keep-alive, TE"
    end
    local req = {
        url = url,
        method = "GET",
        headers = hdrs,
        sink = sink,
        redirect = false,
    }
    if c then req.create = createFor(c) end
    if username and username ~= "" then
        req.user = username
        req.password = password
    end
    if socketutil then
        pcall(function()
            socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        end)
    end
    local ok, r, code, resp_headers, status = pcall(socket_http.request, req)
    if socketutil then pcall(function() socketutil:reset_timeout() end) end
    local info = { seen = seen, status = status, first = first, detail = (not ok) and r or code }
    if over then info.overflow = true; return nil, "body too long", nil, info end
    if not ok then chunks = nil; return nil, (tostring(r):gsub("https?://%S+", "<url>")), nil, info end
    if r == nil then chunks = nil; return nil, (tostring(code):gsub("https?://%S+", "<url>")), nil, info end
    if type(code) ~= "number" then chunks = nil; return nil, "no status", nil, info end
    if type(status) ~= "string" then info.status = nil end
    local body = table.concat(chunks)
    chunks = nil   -- the pieces can go now; only the joined body is kept
    return code, lowerKeys(resp_headers), body, info
end

-- A failure on a kept connection that says only that the server had
-- closed it: nothing trusted came back.
local function stale(code, info)
    if info.overflow then return false end
    if not code then
        -- LuaSocket says "timeout"; LuaSec says "wantread" or "wantwrite".
        local d = tostring(info.detail):lower()
        if d:find("timeout", 1, true) or d:find("wantread", 1, true) or d:find("wantwrite", 1, true) then
            return false
        end
        return info.seen == 0
    end
    return code == 408 or info.status == nil
end

-- One exchange, over the kept connection when that is on, with the one
-- quiet retry on a new connection (see the header). Returns request's
-- values and the connection used (nil without reuse).
local function exchange(target, headers, username, password, limit)
    local def = schemeDef(schemeOf(target))
    local key = def and keyOf(target, def)
    if not key then
        drop()
        opened = opened + 1
        return request(target, headers, username, password, limit, nil)
    end
    if conn and (conn.key ~= key or M.clock() - conn.last > M.IDLE_LIMIT) then drop() end
    local reused = conn ~= nil and conn.connected == true
    if not conn then conn = newConn(key, def) end
    local c = conn
    if not c then opened = opened + 1; return request(target, headers, username, password, limit, nil) end
    local code, h, body, info = request(target, headers, username, password, limit, c)
    if reused and stale(code, info) then
        quiet = quiet + 1
        drop()
        conn = newConn(key, def)
        c = conn
        if not c then opened = opened + 1; return request(target, headers, username, password, limit, nil) end
        code, h, body, info = request(target, headers, username, password, limit, c)
    end
    if code and not c.asked then
        -- socket.http.request made its own socket: reuse can't work here.
        create_ignored = true
        opened = opened + 1
        drop()
        return code, h, body, info, nil
    end
    return code, h, body, info, c
end

-- May the connection carry another request after this reply (a 206 read
-- whole by its length)?
local function keepable(h, body, info)
    if type(info.status) ~= "string" or not info.status:match("^HTTP/1%.[1-9]") then return false end
    if tonumber(h["content-length"]) ~= #body then return false end
    local te = h["transfer-encoding"]
    if te and te:lower() ~= "identity" then return false end
    local connection = (h["connection"] or ""):lower()
    if connection:find("close", 1, true) then return false end
    return true
end

function M.attempt(url, first, last, username, password, validator)
    local headers = {
        ["Range"] = first and ("bytes=" .. first .. "-" .. last) or ("bytes=-" .. last),
        ["Accept-Encoding"] = "identity",
    }
    if validator then headers["If-Range"] = validator end
    local expected = first and (last - first + 1) or nil
    local limit = (expected or last) + M.BODY_SLACK

    local target, redirects = url, 0
    while true do
        local code, h, body, info, c = exchange(target, headers, username, password, limit)
        -- Every way out but a whole 206 closes the connection.
        if c and not (code == 206) then drop() end
        if not code and info.overflow then
            -- More than was asked for: the range was ignored.
            if info.first == "<" then return nil, "blocked" end
            return nil, validator and "changed" or "norange"
        elseif not code then
            return nil, "network: " .. tostring(h), { kind = "network" }
        elseif code == 429 then
            local after = tonumber(h["retry-after"])
            return nil, "network: rate limited", { kind = "ratelimit", after = after }
        elseif code >= 300 and code < 400 then
            redirects = redirects + 1
            local nxt = redirects <= M.MAX_REDIRECTS and sameHostTarget(target, h.location) or nil
            if not nxt then return nil, "redirect" end
            target = nxt
        elseif code == 401 then
            return nil, "auth"
        elseif code == 403 then
            return nil, "blocked"
        elseif code >= 500 then
            return nil, "network: http " .. code, { kind = "network" }
        elseif code == 200 or code == 206 then
            if body:sub(1, 1) == "<" then if c then drop() end; return nil, "blocked" end
            if code == 200 then
                return nil, validator and "changed" or "norange"
            end
            local a, b, total = (h["content-range"] or ""):match("bytes%s+(%d+)%-(%d+)/(%d+)")
            if not a then if c then drop() end; return nil, "norange" end
            local want = expected or (tonumber(b) - tonumber(a) + 1)
            if #body ~= want then
                if c then drop() end
                return nil, "network: short body", { kind = "network" }
            end
            if c then
                if keepable(h, body, info) then c.last = M.clock() else drop() end
            end
            return body, {
                total = tonumber(total),
                etag = h["etag"],
                last_modified = h["last-modified"],
            }
        else
            return nil, "network: http " .. code
        end
    end
end

-- Closes and forgets the kept connection (cf_job: when a job ends).
function M.close()
    drop()
end

-- Connections opened since this module loaded: connects tried on kept
-- connections, plus one per request made without one.
function M.connections()
    return opened
end

-- Requests sent again on a new connection after a stale kept one.
function M.quietRetries()
    return quiet
end

-- Whether requests to `url` would share a connection: true | false, why.
-- Says nothing about the URL itself.
function M.reuseStatus(url)
    local def, why = schemeDef(schemeOf(url))
    if not def then return false, why end
    if not keyOf(url, def) then return false, "no host" end
    return true
end

-- In a forked child: never touch the parent's connection again (not even
-- to close it), and open no kept ones.
function M.markChild()
    in_child = true
end

-- For the tests: forget everything (closing nothing).
function M._reset()
    conn, opened, quiet, in_child, create_ignored = nil, 0, 0, false, false
end

return M
