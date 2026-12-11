-- Fitting comics downloaded in an OPDS catalog: KOReader's own OPDS browser
-- and the OPDS Plus plugin. No KOReader requires: main.lua finds the two
-- tables and passes in what the hook needs (`ctx` below), so the tests drive
-- this with fakes.
--
-- Both send a download through one function, which this module wraps:
--   built-in: OPDSBrowser:downloadFile(local_path, remote_url, username,
--             password, caller_callback)   (a method on the browser class)
--   Plus:     DownloadManager.downloadFile(browser, local_path, remote_url,
--             username, password, caller_callback, options)
-- The arguments line up: the browser first (self for the built-in), then the
-- same five, then Plus's options.
--
-- Only a catalog download is taken over: one whose callback is the
-- browser's own file_downloaded_callback, the function both browsers pass
-- for a book tapped in the catalog (built-in opdsbrowser.lua; Plus
-- ui/dialogs/book_info_dialog.lua and download_builder.lua). KOReader sets
-- that field once, when the browser is made (OPDSBrowser:new in each
-- plugin's main.lua), so it is the same function at every call. Everything
-- else goes to the original: the download list's own "Download" button
-- passes a callback that removes the list entry by its index at tap time,
-- which would remove the wrong entry if called minutes later; the download
-- list, catalog sync and Plus's batch download pass no callback and run in
-- a forked child process, where a queued fit would die with the child.
-- Anything not taken over goes to the original with exactly the arguments
-- it came with, and its return values come back unchanged.
--
-- ctx.canFit, when given, has the last word: false (or an error) sends the
-- download to the original. main.lua uses it for the destination folder.
--
-- The login goes no further than the browser itself would send it. The
-- built-in browser sends it to any download address, so its downloads are
-- fitted whatever the host. OPDS Plus 1.7.0 sends it only to the catalog's
-- own origin (plusSendsLogin below); a Plus download whose address it would
-- not send the login to goes to the original, untouched.
--
-- ctx = {
--   enabled() -> boolean      "Fit comics from OPDS catalogs"
--   wants(path) -> boolean    ComicFit:wants (a .cbz, and fitting is on)
--   fit(opts) -> handle       ComicFit:fit (cf_fit.fit's options)
--   queue                     a cf_queue queue (shared with local files)
--   browserOpen(browser) -> boolean   the browser that asked is still shown
--   canFit(local_path, is_plus, browser, options) -> boolean   optional;
--                             false: download as is
--   notify(kind, info)        "queued", "progress", "done_closed", "paused",
--                             "space", "fallback", "cancelled"; info.path
--                             always, and bytes_done, bytes_total, position,
--                             reason when they apply
--   plus = { saveMetadata(path, options), record(path, url, library_id),
--            refresh(browser) } | nil     OPDS Plus's after-download steps
--   log(msg)
-- }

local state = require("cf_state")

local M = {}

local MARK = "_comicfit_original"

-- What to do when a fit ends with `reason` (nil reason: see "fallback").
function M.decide(reason)
    if reason == "cancelled" then return "none" end
    if reason == "suspended" or reason == "offline" then return "paused" end
    if reason == "space" then return "space" end
    return "fallback"
end

local NOTE = { none = "cancelled", paused = "paused", space = "space", fallback = "fallback" }

local function logTo(ctx, msg)
    if type(ctx) == "table" and type(ctx.log) == "function" then
        pcall(ctx.log, "comicfit: opds: " .. state.scrubLog(msg))
    end
end

local function notify(ctx, kind, info)
    if type(ctx.notify) ~= "function" then return end
    local ok, err = pcall(ctx.notify, kind, info)
    if not ok then logTo(ctx, "notify " .. kind .. " failed: " .. tostring(err)) end
end

-- Calls fn(...) when it is a function; logs (scrubbed) if it throws.
local function step(ctx, what, fn, ...)
    if type(fn) ~= "function" then return end
    local ok, err = pcall(fn, ...)
    if not ok then logTo(ctx, what .. " failed: " .. tostring(err)) end
end

local function ask(fn, ...)
    if type(fn) ~= "function" then return false end
    local ok, v = pcall(fn, ...)
    return ok and v and true or false
end

local function titleOf(path)
    local name = path:match("([^/]*)$") or path
    return name:match("^(.+)%.[^.]+$") or name
end

local function isHttp(u)
    if type(u) ~= "string" then return false end
    local lower = u:sub(1, 8):lower()
    return lower:sub(1, 7) == "http://" or lower == "https://"
end

-- The origin of an address, as OPDS Plus's RequestHeaders.originKey works it
-- out (utils/request_headers.lua): "<scheme>://<host>:<port>", scheme and host
-- lower-cased, the port filled in (80, 443). Stricter than Plus: nil for any
-- address whose host the fetcher (socket.url.parse, which takes a login up to
-- the first "@") could read differently from this, so the login never goes to
-- a host this did not see. Refused: anything but http and https; whitespace or
-- a control character anywhere; in the authority (between "://" and the first
-- "/", "?" or "#"), an "@", "\", "%" or any character outside letters, digits,
-- "." and "-", an IPv6 literal in [ ] of hex digits, ":" and ".", and an
-- optional ":<digits>"; and a "?" or "#" straight after the authority.
local DEFAULT_PORTS = { http = 80, https = 443 }

function M.originKey(u)
    if type(u) ~= "string" or u:find("[%c%s]") then return nil end
    local scheme, rest = u:match("^(%a[%w+.-]*)://(.*)$")
    scheme = scheme and scheme:lower()
    if not DEFAULT_PORTS[scheme] then return nil end
    local authority, after = rest:match("^([^/?#]*)(.?)")
    if after == "?" or after == "#" then return nil end
    local host, port
    if authority:sub(1, 1) == "[" then
        host, port = authority:match("^(%[[%x:.]+%])(.*)$")
    else
        host, port = authority:match("^([A-Za-z0-9.-]+)(.*)$")
    end
    if not host then return nil end
    if port ~= "" then
        port = port:match("^:(%d+)$")
        if not port then return nil end
    end
    return scheme .. "://" .. host:lower() .. ":" .. (tonumber(port) or DEFAULT_PORTS[scheme])
end

-- True when `path` lies strictly below the folder `base`: both absolute,
-- base with any trailing "/" removed and one added, path starting with that
-- prefix and longer than it, and no segment of either empty, "." or ".."
-- (so "/a/books2" is not under "/a/books", and ".." cannot climb out).
-- main.lua uses it to decide where it may make a missing OPDS Plus folder.
local function cleanSegments(p)
    for seg in p:gmatch("[^/]*") do
        if seg == "." or seg == ".." then return false end
    end
    return true
end

function M.isUnder(base, path)
    if type(base) ~= "string" or type(path) ~= "string" then return false end
    if base:sub(1, 1) ~= "/" or path:sub(1, 1) ~= "/" then return false end
    local prefix = base:gsub("/+$", "") .. "/"
    if not cleanSegments(prefix) or prefix:find("//", 1, true) then return false end
    if #path <= #prefix or path:sub(1, #prefix) ~= prefix then return false end
    local rest = path:sub(#prefix + 1)
    for seg in (rest .. "/"):gmatch("([^/]*)/") do
        if seg == "" or seg == "." or seg == ".." then return false end
    end
    return true
end

local function filled(v)
    return v ~= nil and v ~= ""
end

-- True when OPDS Plus would send this login to remote_url, or there is no
-- login to send. Plus's rule (core/download_manager.lua downloadFile and
-- services/http_client.lua basicCredentialsFor): the origin is
-- options.basic_auth_origin, or when that is nil the browser's
-- root_catalog_url, or else false; false, or anything that has no origin,
-- withholds the login; otherwise it goes only to an address of the same
-- origin.
function M.plusSendsLogin(browser, remote_url, username, password, options)
    if not filled(username) and not filled(password) then return true end
    local origin
    if type(options) == "table" then origin = options.basic_auth_origin end
    if origin == nil then
        origin = type(browser) == "table" and browser.root_catalog_url or false
    end
    local key = M.originKey(origin)
    return key ~= nil and M.originKey(remote_url) == key
end

-- OPDS Plus's own steps after a file is saved, in its order; each only if
-- present, none fatal. The refresh belongs to the record step, as in Plus.
local function plusAfter(ctx, browser, local_path, remote_url, options)
    local plus = type(ctx.plus) == "table" and ctx.plus or {}
    local opts = type(options) == "table" and options or nil
    local settings = type(browser) == "table" and browser.settings or nil
    local save = not (type(settings) == "table" and settings.save_book_description == false)
    if save and opts and (opts.description or opts.metadata) then
        step(ctx, "save metadata", plus.saveMetadata, local_path, options)
    end
    if not (opts and opts.record == false) then
        step(ctx, "record", plus.record, local_path, remote_url, opts and opts.library_id)
        step(ctx, "refresh", plus.refresh, browser)
    end
end

local function makeWrapper(original, ctx, is_plus)
    return function(...)
        local browser, local_path, remote_url, username, password, caller_callback, options = ...
        if type(caller_callback) ~= "function" or type(browser) ~= "table"
            or caller_callback ~= browser.file_downloaded_callback
            or type(local_path) ~= "string"
            or not ask(ctx.enabled) or not ask(ctx.wants, local_path) or not isHttp(remote_url) then
            return original(...)
        end
        if ctx.canFit ~= nil and not ask(ctx.canFit, local_path, is_plus, browser, options) then
            logTo(ctx, "not fitting into this folder; downloading as is")
            return original(...)
        end
        if is_plus and not M.plusSendsLogin(browser, remote_url, username, password, options) then
            logTo(ctx, "OPDS Plus keeps the login for its catalog's own server; downloading as is")
            return original(...)
        end
        local n = select("#", ...)
        local args = { ... }
        local unpackf = table.unpack or unpack

        -- The original download, for a fit that failed. With the browser
        -- gone, its callback would act on a browser that no longer exists,
        -- so a note stands in for it.
        local function fallback()
            if not ask(ctx.browserOpen, browser) then
                args[6] = function(path)
                    notify(ctx, "done_closed", { path = path or local_path })
                end
            end
            local ok, err = pcall(original, unpackf(args, 1, n))
            if not ok then logTo(ctx, "original download failed: " .. tostring(err)) end
        end

        local function done(path, reason)
            if path then
                if is_plus then plusAfter(ctx, browser, local_path, remote_url, options) end
                if ask(ctx.browserOpen, browser) then
                    step(ctx, "callback", caller_callback, local_path)
                else
                    notify(ctx, "done_closed", { path = local_path })
                end
                return
            end
            local what = M.decide(reason)
            notify(ctx, NOTE[what], { path = local_path, reason = reason })
            if what == "fallback" then
                logTo(ctx, "not fitted (" .. tostring(reason) .. "), downloading as is")
                fallback()
            end
        end

        local item = {
            key = local_path,
            start = function(report)
                return ctx.fit{
                    url = remote_url,
                    username = username,
                    password = password,
                    dest_path = local_path,
                    title = titleOf(local_path),
                    on_progress = function(bytes_done, bytes_total)
                        notify(ctx, "progress", { path = local_path, bytes_done = bytes_done, bytes_total = bytes_total })
                    end,
                    on_done = function(path, reason) report(path, reason) end,
                }
            end,
            done = done,
        }
        local position = ctx.queue:add(item)
        notify(ctx, "queued", { path = local_path, position = position })
        return true
    end
end

M.MARK = MARK

local function badCtx(ctx)
    if type(ctx) ~= "table" or type(ctx.queue) ~= "table" or type(ctx.fit) ~= "function" then
        return "no queue or fit"
    end
end

-- The wrapper install() puts in place of `original`, for a caller that does
-- the replacing itself (main.lua, which installs a trampoline at start-up and
-- builds this on the first .cbz). nil and the reason when ctx is no good.
function M.wrap(original, ctx, is_plus)
    local why = badCtx(ctx)
    if why then
        logTo(ctx, "wrap off: " .. why)
        return nil, why
    end
    return makeWrapper(original, ctx, is_plus)
end

local function install(t, ctx, name, is_plus)
    if type(t) == "table" and t[MARK] ~= nil then return true end
    local why
    if type(t) ~= "table" then
        why = "not found"
    elseif t.downloadFile == nil then
        why = "no downloadFile"
    elseif type(t.downloadFile) ~= "function" then
        why = "downloadFile is not a function"
    else
        why = badCtx(ctx)
    end
    if why then
        logTo(ctx, name .. " hook off: " .. why)
        return false, why
    end
    local original = t.downloadFile
    t[MARK] = original
    t.downloadFile = makeWrapper(original, ctx, is_plus)
    logTo(ctx, name .. " hook on")
    return true
end

-- The built-in browser: OPDSBrowser (require("opdsbrowser")).
function M.installBuiltin(Browser, ctx)
    return install(Browser, ctx, "built-in", false)
end

-- OPDS Plus: its DownloadManager module table (require("core.download_manager")).
function M.installPlus(DownloadManager, ctx)
    return install(DownloadManager, ctx, "OPDS Plus", true)
end

-- Puts the original back (for the tests).
function M.uninstall(t)
    if type(t) ~= "table" or t[MARK] == nil then return end
    t.downloadFile = t[MARK]
    t[MARK] = nil
end

return M
