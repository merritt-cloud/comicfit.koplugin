-- Fitting a comic that is already on the device. No KOReader requires: the
-- caller passes the same `env` it gives cf_fit (see there), and this module
-- reaches the engine only through cf_fit.fit's seams:
--
--   - env.deps.fetch is a reader of the file with cf_fetch.attempt's shape
--     (body, meta | nil, err, retry), so cf_job runs unchanged over it;
--   - env.deps.fetchClose does nothing (no connection to close);
--   - env.online and env.deps.online always say yes (no network is used);
--   - env.saved reports fitting as enabled: a fit asked for by hand is not
--     gated by the "fit when downloading" switch;
--   - env.start wraps the job's handle so a Wi-Fi drop (cf_fit.offlineAll)
--     does not stop a local fit; suspend and cancel still do.
--
-- The job needs a URL: it logs it (state.urlForLog), stores it in the state
-- file and compares it on resume. A local fit uses urlFor(path), a file://
-- placeholder; fitting the same file again resumes where it stopped, as long
-- as the file's size and modification time are the same (the reader's etag).
--
-- The fitted book is written beside the original as "<name> (fitted).cbz";
-- the original is only ever read.

local fitmod = require("cf_fit")

local M = {}

-- lfs.attributes, looked up when first needed (KOReader's build, else a
-- system lfs). nil when there is none.
local lfs_attributes
local function defaultAttributes(path)
    if lfs_attributes == nil then
        lfs_attributes = false
        for _, name in ipairs({ "libs/libkoreader-lfs", "lfs" }) do
            local ok, lfs = pcall(require, name)
            if ok and type(lfs) == "table" and lfs.attributes then
                lfs_attributes = lfs.attributes
                break
            end
        end
    end
    if not lfs_attributes then return nil, "no lfs" end
    return lfs_attributes(path)
end

-- The file's size and validator, or nil when it is missing or not a file.
local function look(path, attributes)
    local ok, a = pcall(attributes, path)
    if not ok or type(a) ~= "table" then return nil end
    if a.mode ~= nil and a.mode ~= "file" then return nil end
    local size = tonumber(a.size)
    if not size then return nil end
    return size, tostring(size) .. "-" .. tostring(a.modification)
end

-- fetch(url, first, last, username, password, validator), over the file at
-- `path` (the url and login are ignored):
--   first = nil asks for the last `last` bytes (the whole file if shorter);
--   meta = { total = size, etag = "<size>-<mtime>" };
--   a missing file, or a validator that differs from the file's: nil, "changed";
--   a range not inside the file: nil, "norange";
--   a read that gives fewer bytes than asked: nil, "network: short body",
--   { kind = "network" } (cf_job retries it).
-- The file is opened and closed on each call; nothing is kept open.
function M.reader(path, io_open, attributes)
    io_open = io_open or io.open
    attributes = attributes or defaultAttributes
    return function(_url, first, last, _username, _password, validator)
        local size, etag = look(path, attributes)
        if not size then return nil, "changed" end
        if validator and validator ~= etag then return nil, "changed" end
        local a, b
        if first == nil then
            last = tonumber(last)
            if not last or last < 1 or size < 1 then return nil, "norange" end
            a, b = math.max(0, size - last), size - 1
        else
            first, last = tonumber(first), tonumber(last)
            if not first or not last or first < 0 or last < first or last > size - 1 then
                return nil, "norange"
            end
            a, b = first, last
        end
        local f = io_open(path, "rb")
        if not f then return nil, "changed" end
        local ok, body = pcall(function()
            f:seek("set", a)
            return f:read(b - a + 1)
        end)
        pcall(f.close, f)
        if not ok then
            return nil, "network: read failed: " .. tostring(body), { kind = "network" }
        end
        if type(body) ~= "string" or #body ~= b - a + 1 then
            return nil, "network: short body", { kind = "network" }
        end
        -- Changed while it was read: the bytes may be from either version.
        local size2, etag2 = look(path, attributes)
        if size2 ~= size or etag2 ~= etag then return nil, "changed" end
        return body, { total = size, etag = etag }
    end
end

-- "/a/b/Name.cbz" -> "/a/b/Name (fitted).cbz", keeping the extension's case.
function M.fittedPath(path)
    local stem, ext = path:match("^(.*[^/])(%.[^./]+)$")
    if not stem then return path .. " (fitted)" end
    return stem .. " (fitted)" .. ext
end

-- The file's name without folder or extension.
function M.titleOf(path)
    local name = path:match("([^/]*)$") or path
    return name:match("^(.+)%.[^.]+$") or name
end

-- The placeholder URL for a local file: file:// and the path, with %, ?, #
-- and space percent-encoded so the URL is one word and nothing in it reads as
-- a query or fragment (state.urlForLog and scrubLog keep it whole).
function M.urlFor(path)
    return "file://" .. path:gsub("[%%?# ]", function(c)
        return string.format("%%%02X", c:byte())
    end)
end

-- A handle that passes everything through to `h` except offline().
local function ignoreOffline(h)
    local w = {}
    function w.offline() end
    return setmetatable(w, {
        __index = function(_, k)
            local v = h[k]
            if type(v) == "function" then
                return function(_, ...) return v(h, ...) end
            end
            return v
        end,
        __newindex = function(_, k, v) h[k] = v end,
    })
end

local function copy(t)
    local out = {}
    if type(t) == "table" then for k, v in pairs(t) do out[k] = v end end
    return out
end

-- A copy of base_env for fitting the file at `path` (see the header).
-- base_env and its tables are not changed. io_open and attributes are
-- passed to reader (for tests; default io.open and lfs.attributes).
function M.env(base_env, path, io_open, attributes)
    base_env = type(base_env) == "table" and base_env or {}
    local e = copy(base_env)
    local base_saved = base_env.saved
    e.saved = function()
        local s
        if type(base_saved) == "function" then
            local ok, v = pcall(base_saved)
            if ok then s = v end
        end
        s = copy(s)
        s.enabled = true
        return s
    end
    e.online = function() return true end
    local deps = copy(base_env.deps)
    deps.fetch = M.reader(path, io_open, attributes)
    deps.fetchClose = function() end
    deps.online = function() return true end
    -- Those two describe cf_fetch's connection, which a local fit never uses.
    deps.fetchConnections, deps.fetchReuse = nil, nil
    e.deps = deps
    local base_start = base_env.start
    e.start = function(ctx)
        local start = base_start or require("cf_job").start
        local h = start(ctx)
        if type(h) ~= "table" then return h end
        return ignoreOffline(h)
    end
    return e
end

-- Fits the file at `path` to fittedPath(path). callbacks = { on_progress,
-- on_done } as for cf_fit.fit. Returns cf_fit.fit's handle.
function M.fit(path, base_env, callbacks, io_open, attributes)
    callbacks = type(callbacks) == "table" and callbacks or {}
    return fitmod.fit({
        url = M.urlFor(path),
        dest_path = M.fittedPath(path),
        title = M.titleOf(path),
        on_progress = callbacks.on_progress,
        on_done = callbacks.on_done,
    }, M.env(base_env, path, io_open, attributes))
end

-- After a fit: "already_fits" when the fitted file is not smaller than the
-- original (the caller deletes it and says so), else "offer" (keep both or
-- replace the original).
function M.outcome(original_size, fitted_size)
    if fitted_size >= original_size then return "already_fits" end
    return "offer"
end

return M
