-- One fit at a time, in the order asked for: the queue that OPDS downloads
-- and local files share. No KOReader requires: main.lua passes in what it
-- needs (`env` below), so the tests drive this with a fake scheduler.
--
-- env = {
--   defer(fn, seconds)   run fn later (UIManager:scheduleIn); 0 means soon
--   busy() -> boolean    true while a fit this queue did not start is running
--                        (the call another plugin makes); the queue waits for
--                        it, looking again every POLL seconds, and never
--                        delays it
--   log(msg)             optional (logger.info)
-- }
--
-- item = {
--   key = string                       one item per key (the destination path)
--   start = function(report) -> handle begins the fit; must call
--                                      report(path, reason) exactly once when it
--                                      ends (a second call is ignored);
--                                      handle:cancel()
--   done = function(path, reason)      called once with what the item ended
--                                      with: (path, nil) or (nil, reason)
--   needs_network = false              optional: the fit uses no network (a
--                                      local file), so "offline" leaves it
--                                      queued
-- }
--
-- Positions count from 1: the running item (or the one about to start) is 1,
-- the next is 2, and so on.
--
-- When an item ends with "suspended", the items still waiting would end the
-- same way, so each gets done(nil, reason) and the queue empties. When one
-- ends with "offline", so does each waiting item that needs the network;
-- those with needs_network = false stay queued, and the queue goes on with
-- them. A start that throws counts as ending with
-- "internal: <error>" (scrubbed); the queue carries on with the next item.

local state = require("cf_state")

local M = {}

-- Seconds between looks while env.busy() says another fit is running.
M.POLL = 1

-- Reasons that end every waiting item too.
local DRAINS = { suspended = true, offline = true }

local function logTo(env, msg)
    if env and type(env.log) == "function" then
        pcall(env.log, "comicfit: queue: " .. state.scrubLog(msg))
    end
end

local Queue = {}
Queue.__index = Queue

function M.new(env)
    env = type(env) == "table" and env or {}
    local q = setmetatable({}, Queue)
    q._env = env
    q._waiting = {}       -- items not yet started, in order
    q._current = nil      -- { item, handle, ended } while one runs
    q._pump_due = false   -- a pump is scheduled
    return q
end

-- Calls fn(...) and logs (scrubbed) if it throws.
local function safely(q, what, fn, ...)
    if type(fn) ~= "function" then return end
    local ok, err = pcall(fn, ...)
    if not ok then logTo(q._env, what .. " failed: " .. tostring(err)) end
end

function Queue:_schedule(seconds)
    if self._pump_due then return end
    self._pump_due = true
    local q = self
    local ok, err = pcall(self._env.defer, function()
        q._pump_due = false
        q:_pump()
    end, seconds or 0)
    if not ok then
        self._pump_due = false
        logTo(self._env, "could not schedule: " .. tostring(err))
    end
end

-- Starts the next item, unless one runs or another plugin's fit is busy.
function Queue:_pump()
    if self._current or #self._waiting == 0 then return end
    local okb, busy = pcall(self._env.busy)
    if okb and busy then return self:_schedule(M.POLL) end
    local item = table.remove(self._waiting, 1)
    local cur = { item = item, ended = false }
    self._current = cur
    local q = self
    local function report(path, reason)
        if cur.ended then return end
        cur.ended = true
        q:_finish(cur, path, reason)
    end
    local ok, h = pcall(item.start, report)
    if not ok then
        report(nil, "internal: " .. state.scrubLog(tostring(h)))
        return
    end
    cur.handle = h
    -- A start that ended at once already reported; one that gave nothing to
    -- cancel and never reports would stall the queue, so it counts as ended.
    if not cur.ended and type(h) ~= "table" then
        report(nil, "internal: start gave no handle")
    end
end

function Queue:_finish(cur, path, reason)
    if self._current == cur then self._current = nil end
    safely(self, "done", cur.item.done, path, reason)
    if not path and DRAINS[reason] and #self._waiting > 0 then
        local keep, drop = {}, {}
        for _, it in ipairs(self._waiting) do
            if reason == "offline" and it.needs_network == false then
                keep[#keep + 1] = it
            else
                drop[#drop + 1] = it
            end
        end
        self._waiting = keep
        if #drop > 0 then
            logTo(self._env, "dropping " .. #drop .. " waiting fit(s): " .. tostring(reason))
        end
        for _, it in ipairs(drop) do safely(self, "done", it.done, nil, reason) end
    end
    if #self._waiting > 0 then self:_schedule(0) end
end

-- Adds an item; returns its position. A key already queued or running keeps
-- its place and nothing is added.
function Queue:add(item)
    local base = self._current and 1 or 0
    if self._current and self._current.item.key == item.key then return 1 end
    for i, it in ipairs(self._waiting) do
        if it.key == item.key then return base + i end
    end
    self._waiting[#self._waiting + 1] = item
    local pos = base + #self._waiting
    if not self._current then self:_schedule(0) end
    return pos
end

-- Cancels the running item through its handle (it then reports as usual), or
-- removes a waiting one and calls its done(nil, "cancelled").
function Queue:cancel(key)
    local cur = self._current
    if cur and cur.item.key == key then
        local h = cur.handle
        if type(h) == "table" and type(h.cancel) == "function" then
            safely(self, "cancel", h.cancel, h)
        end
        return
    end
    for i, it in ipairs(self._waiting) do
        if it.key == key then
            table.remove(self._waiting, i)
            safely(self, "done", it.done, nil, "cancelled")
            return
        end
    end
end

function Queue:running()
    return self._current and self._current.item.key or nil
end

function Queue:waiting()
    local out = {}
    for i, it in ipairs(self._waiting) do out[i] = it.key end
    return out
end

-- One queue per Lua state, shared by every plugin instance (the file manager
-- and the reader each make one), created on the first call; later calls get
-- the same queue whatever env they pass.
local shared
function M.shared(env)
    if not shared then shared = M.new(env) end
    return shared
end

return M
