-- The logic behind ComicFit:fit, the entry point other plugins call,
-- and the table of running jobs. No KOReader requires: main.lua passes in
-- what it needs (`env` below), so the tests drive this with fakes.
--
-- KOReader makes one instance of the plugin in the file manager and another
-- in the reader, and a job started from one must carry on after switching to
-- the other. So the running jobs live here, in this module's table, which
-- every instance shares (package.loaded is shared), never on an instance.
--
-- env = {
--   saved()   -> the table saved under "comicfit" in G_reader_settings, or nil
--   online()  -> boolean (NetworkMgr:isOnline; never turns wifi on)
--   defer(fn)    run fn on a later tick (UIManager:nextTick)
--   log(msg)     (logger.info)
--   start(ctx) -> handle   optional, default cf_job.start
--   deps         optional, passed to cf_job as ctx.deps
-- }

local job = require("cf_job")
local settings = require("cf_settings")
local state = require("cf_state")

local M = {}

-- dest_path -> handle, for every job that has not yet reported on_done.
M.running = {}

-- The one place a line leaves cf_fit: scrubbed (state.scrubLog) of the
-- strings in `hidden` (the caller's login) and of URLs' logins and queries.
local function logTo(env, msg, hidden)
    if env and env.log then pcall(env.log, "comicfit: " .. state.scrubLog(msg, hidden)) end
end

-- A handle for a fit that never started a job: reports `reason` on a later
-- tick. cancel does nothing more; on_done still comes once, with `reason`.
local function failedHandle(dest_path)
    local h = { dest_path = dest_path, running = true }
    function h:cancel() end
    function h:suspend() end
    function h:offline() end
    function h:isRunning() return self.running end
    function h:isWaiting() return false end
    return h
end

-- opts = { url, username, password, dest_path, title, authors, series,
--          number, on_progress(bytes_done, bytes_total), on_done(path, reason) }
-- Returns a handle at once (handle:cancel()). on_done is called exactly once
-- and always on a later tick, never from inside fit: (dest_path, nil) when the
-- fitted book is at dest_path, or (nil, reason) when it is not.
--
-- A second fit for a dest_path whose job is still running returns that job's
-- handle and changes nothing: its callbacks are not replaced, so only the
-- first caller's on_progress and on_done are called.
function M.fit(opts, env)
    opts = type(opts) == "table" and opts or {}
    local dest_path = opts.dest_path
    local hidden = state.loginSecrets(opts.username, opts.password)
    local function note(msg) logTo(env, msg, hidden) end

    if type(dest_path) == "string" then
        local existing = M.running[dest_path]
        if existing and existing:isRunning() then
            note("already fitting this book; returning its job")
            return existing
        end
    end

    local reported = false
    local handle

    local function done(path, reason, failures, info)
        if reported then return end
        reported = true
        if handle and dest_path and M.running[dest_path] == handle then M.running[dest_path] = nil end
        if handle and handle.running ~= nil then handle.running = false end
        if type(reason) == "string" then reason = state.scrubLog(reason, hidden) end
        local msg
        if path then
            msg = "fitted, " .. tostring(failures or 0) .. " page(s) copied unchanged"
        else
            msg = "not fitted: " .. tostring(reason) .. ", " .. tostring(failures or 0)
                .. " page(s) copied unchanged so far"
            if type(info) == "table" and info.needed then
                msg = msg .. string.format(", needs %d MB, %s MB free", math.ceil(info.needed / 1048576),
                    info.free and tostring(math.floor(info.free / 1048576)) or "unknown")
            end
        end
        note(msg)
        if type(opts.on_done) == "function" then
            local ok, err = pcall(opts.on_done, path, reason)
            if not ok then note("on_done failed: " .. tostring(err)) end
        end
    end

    local function failEarly(reason)
        handle = failedHandle(dest_path)
        local ok = pcall(env.defer, function() done(nil, reason) end)
        if not ok then
            -- No way to defer: still never call back from inside fit.
            note("could not defer on_done for " .. reason)
        end
        return handle
    end

    if type(opts.url) ~= "string" or opts.url == "" or type(dest_path) ~= "string" or dest_path == "" then
        return failEarly("internal: fit needs url and dest_path")
    end

    local saved = env.saved and env.saved() or nil
    if not settings.effective(saved, false).enabled then
        return failEarly("disabled")
    end

    local ok_online, online = pcall(env.online)
    if not ok_online or not online then
        return failEarly("offline")
    end

    local start = env.start or job.start
    local ok, h = pcall(start, {
        url = opts.url,
        username = opts.username,
        password = opts.password,
        dest_path = dest_path,
        settings = saved,
        title = opts.title,
        authors = opts.authors,
        series = opts.series,
        number = opts.number,
        on_progress = opts.on_progress,
        on_done = done,
        deps = env.deps,
    })
    if not ok or type(h) ~= "table" then
        return failEarly("internal: " .. tostring(ok and "no handle" or h))
    end
    handle = h
    if not reported then M.running[dest_path] = handle end
    return handle
end

-- Every running job stops with "suspended" (the device is going to sleep).
function M.suspendAll()
    for _, h in pairs(M.running) do pcall(h.suspend, h) end
end

-- Every running job stops with "offline" (wifi went down).
function M.offlineAll()
    for _, h in pairs(M.running) do pcall(h.offline, h) end
end

-- How many jobs have not yet reported.
function M.count()
    local n = 0
    for _ in pairs(M.running) do n = n + 1 end
    return n
end

return M
