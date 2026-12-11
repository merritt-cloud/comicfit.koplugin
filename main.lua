--[[
Comic Fit: fits CBZ comics to this screen, page by page, so that page turns
are fast and a large comic never has to be stored whole on the device.

Three ways in:
  - OPDS: downloading a .cbz in KOReader's OPDS catalog, or in the OPDS Plus
    plugin, gives the fitted comic (cf_opds.lua). Only a download started
    from a book in the catalog is fitted; the download list and catalog
    sync keep the full-size file.
  - Local files: long-press a .cbz in the file manager, "Fit to this screen"
    (cf_local.lua). The fitted copy is written beside it; then keep both or
    replace the original.
  - Other plugins, through the call below.
OPDS and local fits wait in one queue and run one at a time (cf_queue.lua).

The call for other plugins. KOReader registers each plugin on the UI object
by its folder name (comicfit.koplugin -> self.ui.comicfit), in the file
manager and in the reader:

    local cf = self.ui.comicfit
    if cf and cf:wants(filename) then     -- a .cbz, and fitting is on
        local handle = cf:fit{ url = ..., username = ..., password = ...,
            dest_path = ..., title = ..., authors = ..., series = ..., number = ...,
            on_progress = function(bytes_done, bytes_total) end,
            on_done = function(path, reason) end }
        -- handle:cancel() stops it; on_done(nil, "cancelled") follows.
        -- handle:isRunning() is true until on_done has been called.
    end

on_done is called once, on a later tick: (dest_path, nil) when the fitted
comic is at dest_path, or (nil, reason). Reasons: "cancelled" (the caller
asked), "suspended" (the device went to sleep) and "offline" (Wi-Fi went
down), after which fitting the same comic again resumes; "space" (not
enough free space); "disabled" (fitting is off). On any other reason, fall
back to a plain download. The server must answer HTTP range requests.

Settings: Tools > Comic Fit, saved under "comicfit" in G_reader_settings;
"Fit comics from OPDS catalogs" under "comicfit_opds".
]]

local Device = require("device")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

-- KOReader puts this folder at the front of package.path only while this
-- file loads, so every module of ours is required here, at the top.
local cf_settings = require("cf_settings")
local cf_fit = require("cf_fit")
require("cf_job")
local cf_state = require("cf_state")
local cf_queue = require("cf_queue")
local cf_local = require("cf_local")
local cf_opds = require("cf_opds")

-- Every line main.lua writes to KOReader's log leaves through one of these
-- two, which scrub it (cf_state.scrubLog). Lines from cf_fit, cf_queue and
-- cf_opds were scrubbed there already; scrubbing them again changes nothing.
local function logInfo(msg)
    pcall(logger.info, cf_state.scrubLog(tostring(msg)))
end

local function logWarn(msg)
    pcall(logger.warn, cf_state.scrubLog(tostring(msg)))
end

local function log(msg)
    logInfo("comicfit: " .. tostring(msg))
end
-- The widgets: if a later KOReader breaks one, Comic Fit's own ways in stay
-- off, and fit and wants still work for other plugins.
local has_ui, cf_ui = pcall(require, "cf_ui")
if not has_ui then
    logWarn("comicfit: no UI: " .. tostring(cf_ui))
    cf_ui = nil
end

local SETTINGS_KEY = "comicfit"
local OPDS_KEY = "comicfit_opds"

local ComicFit = WidgetContainer:extend{
    name = "comicfit",
    is_doc_only = false,
    -- The version of the call other plugins use (wants, fit and the handle).
    -- It goes up only when that call changes in a way that breaks a caller.
    -- A build without this field counts as 1.
    api_version = 1,
}

function ComicFit:init()
    self.ui.menu:registerToMainMenu(self)
    -- Nothing in installHooks may stop the plugin loading: fit and wants
    -- work without it.
    local ok, err = pcall(self.installHooks, self)
    if not ok then
        logWarn("comicfit: hooks failed: " .. tostring(err))
    end
end

------------------------------------------------------------------------
-- Settings
------------------------------------------------------------------------

local function saved()
    return G_reader_settings:readSetting(SETTINGS_KEY)
end

local function screenIsColor()
    return Device:hasColorScreen() and true or false
end

local function effective()
    return cf_settings.effective(saved(), screenIsColor())
end

-- Saves one setting through cf_settings.update, which refuses bad values.
local function set(key, value)
    local new = cf_settings.update(saved(), key, value)
    if new then G_reader_settings:saveSetting(SETTINGS_KEY, new) end
end

------------------------------------------------------------------------
-- The entry point
------------------------------------------------------------------------

function ComicFit:isEnabled()
    return effective().enabled
end

function ComicFit:wants(filename)
    return cf_settings.wants(saved(), filename)
end

local fit_env = {
    saved = saved,
    online = function() return NetworkMgr:isOnline() and true or false end,
    defer = function(fn) UIManager:nextTick(fn) end,
    log = logInfo,
}

-- opts = { url, username, password, dest_path, title, authors, series,
--          number, on_progress(bytes_done, bytes_total), on_done(path, reason) }
-- Returns a handle at once; handle:cancel(). See cf_fit.fit.
function ComicFit:fit(opts)
    return cf_fit.fit(opts, fit_env)
end

-- The device is going to sleep: every running job stops with "suspended"
-- and keeps its work folder; a later fit resumes it.
function ComicFit:onSuspend()
    cf_fit.suspendAll()
end

-- Wifi went down: every running job stops with "offline".
function ComicFit:onNetworkDisconnected()
    cf_fit.offlineAll()
end

------------------------------------------------------------------------
-- Comic Fit's own ways in: OPDS downloads and local files
------------------------------------------------------------------------

-- "Fit comics from OPDS catalogs", on when never set.
local function opdsEnabled()
    return G_reader_settings:readSetting(OPDS_KEY) ~= false
end

-- Handles of the fits the queue started (weak: gone once the job is).
local ours = setmetatable({}, { __mode = "k" })

local function track(h)
    if type(h) == "table" then ours[h] = true end
    return h
end

-- True while a fit the queue did not start (another plugin's) is running.
local function busy()
    for _, h in pairs(cf_fit.running) do
        if not ours[h] then return true end
    end
    return false
end

-- One queue per Lua state (cf_queue.shared), so it carries on across the
-- file manager <-> reader switch.
local function sharedQueue()
    return cf_queue.shared{
        defer = function(fn, seconds) UIManager:scheduleIn(seconds or 0, fn) end,
        busy = busy,
        log = logInfo,
    }
end

-- The OPDS hook's canFit. The engine never makes a folder.
--
-- Built-in browser: fitted only into a folder that exists. It never makes
-- one itself (it writes straight into its download folder, opdsbrowser.lua
-- getLocalDownloadPath and downloadFile), so a missing folder goes to it as
-- is.
--
-- OPDS Plus (plusCanFit): the folder exists, or it is made here only when
-- local_path lies strictly below a base folder that exists as a directory:
-- options.base_dir (when a string) or DownloadManager.getCurrentDownloadDir
-- (browser). Like Plus's own makeFolders (core/download_manager.lua), this
-- makes nothing outside a base that is really there, so an unmounted card
-- gets no folder on the device. Otherwise the download goes to Plus as is.
local function parentOf(local_path)
    local folder = local_path:match("^(.*)/[^/]*$")
    if not folder or folder == "" then return nil end
    return folder
end

local function isDir(path)
    local lfs = require("libs/libkoreader-lfs")
    return lfs.attributes(path, "mode") == "directory"
end

local function canFit(local_path)
    local folder = parentOf(local_path)
    return not folder or isDir(folder)
end

local function plusCanFit(DownloadManager)
    return function(local_path, _is_plus, browser, options)
        local folder = parentOf(local_path)
        if not folder or isDir(folder) then return true end
        local bases = {}
        if type(options) == "table" and type(options.base_dir) == "string" then
            bases[#bases + 1] = options.base_dir
        end
        local ok, dir = pcall(DownloadManager.getCurrentDownloadDir, browser)
        if ok and type(dir) == "string" then bases[#bases + 1] = dir end
        for _, base in ipairs(bases) do
            if isDir(base) and cf_opds.isUnder(base, local_path) then
                local made, err = require("util").makePath(folder)
                if not made then log("could not make the folder: " .. tostring(err)) end
                return made and isDir(folder) or false
            end
        end
        return false
    end
end

-- The `fit` the OPDS hook calls: the public ComicFit:fit, after telling the
-- progress box when it ends, and counting the job as the queue's.
local function opdsFit(opts)
    local key = opts.dest_path
    local on_done = opts.on_done
    opts.on_done = function(path, reason)
        pcall(cf_ui.ended, key)
        if on_done then return on_done(path, reason) end
    end
    return track(ComicFit.fit(ComicFit, opts))
end

-- The OPDS browser (built-in or Plus) that asked is still the one shown.
-- Both plugins keep the shown browser in their instance's opds_browser and
-- give the browser that instance as _manager; opds_browser is nil once it
-- is closed. When that can't be read: false (Comic Fit's own note).
local function browserOpen(browser)
    local ok, open = pcall(function()
        if type(browser) ~= "table" then return false end
        local manager = browser._manager
        return type(manager) == "table" and manager.opds_browser == browser
            and UIManager:isWidgetShown(browser)
    end)
    return ok and open and true or false
end

-- OPDS Plus's own after-download steps, from its modules (each may be nil).
local function plusSteps(DownloadManager, LocalLibrary)
    local plus = {}
    -- Plus passes saveCatalogMetadata the description and the keys of
    -- options.metadata in one table (core/download_manager.lua).
    plus.saveMetadata = function(path, options)
        local metadata = { description = options.description }
        for key, value in pairs(options.metadata or {}) do
            metadata[key] = value
        end
        DownloadManager.saveCatalogMetadata(path, metadata)
    end
    if type(LocalLibrary) == "table" and type(LocalLibrary.record) == "function"
        and type(LocalLibrary.flush) == "function" then
        plus.record = function(path, url, library_id)
            LocalLibrary.record(path, url, library_id)
            LocalLibrary.flush()
        end
    end
    plus.refresh = function(browser)
        if type(browser) == "table" and type(browser.refreshDownloaded) == "function" then
            browser:refreshDownloaded()
        end
    end
    return plus
end

local hooks_installed = false

-- Wraps the OPDS downloads, once per Lua state; says in the log which hooks
-- are on.
local function installOpdsHooks(queue)
    if hooks_installed then return end
    hooks_installed = true
    local ctx = {
        enabled = opdsEnabled,
        wants = function(path) return ComicFit.wants(ComicFit, path) end,
        fit = opdsFit,
        queue = queue,
        browserOpen = browserOpen,
        canFit = canFit,
        notify = cf_ui.notify,
        log = logInfo,
    }
    local status = {}

    local ok_b, Browser = pcall(require, "opdsbrowser")
    if ok_b and type(Browser) == "table" then
        local ok, on, why = pcall(cf_opds.installBuiltin, Browser, ctx)
        status[#status + 1] = "built-in " .. ((ok and on) and "on"
            or "off (" .. tostring(ok and why or on) .. ")")
    else
        status[#status + 1] = "built-in off (not loaded)"
    end

    local ok_p, DownloadManager = pcall(require, "core.download_manager")
    if ok_p and type(DownloadManager) == "table"
        and type(DownloadManager.checkDownloadFile) == "function"
        and type(DownloadManager.saveCatalogMetadata) == "function" then
        local ok_l, LocalLibrary = pcall(require, "services.local_library_index")
        local plus_ctx = {}
        for k, v in pairs(ctx) do plus_ctx[k] = v end
        plus_ctx.plus = plusSteps(DownloadManager, ok_l and LocalLibrary or nil)
        plus_ctx.canFit = plusCanFit(DownloadManager)
        local ok, on, why = pcall(cf_opds.installPlus, DownloadManager, plus_ctx)
        status[#status + 1] = "OPDS Plus " .. ((ok and on) and "on"
            or "off (" .. tostring(ok and why or on) .. ")")
    else
        status[#status + 1] = "OPDS Plus off (not loaded)"
    end

    log("OPDS hooks: " .. table.concat(status, ", "))
end

-- Replaces the original with the fitted copy through the file manager's own
-- rename (FileManager:renameFile), so that the book's metadata folder,
-- history and collections stay with the name. The original is first set
-- aside under a name that is free, and put back if the rename fails; if it
-- cannot be put back, the note says the name it has now.
local function replaceOriginal(original, fitted)
    local ReaderUI = require("apps/reader/readerui")
    local reader = ReaderUI.instance
    if reader and reader.document and reader.document.file == original then
        cf_ui.note(T(_("%1 is open, so both files were kept."), cf_ui.nameOf(original)))
        return
    end
    local lfs = require("libs/libkoreader-lfs")
    local function exists(p) return lfs.attributes(p, "mode") ~= nil end
    local function failed()
        if exists(original) and exists(fitted) then
            cf_ui.note(T(_("Could not replace %1. Both files were kept."), cf_ui.nameOf(original)))
        else
            cf_ui.note(T(_("Could not replace %1."), cf_ui.nameOf(original)))
        end
    end
    local aside
    for i = 1, 20 do
        local name = original .. ".comicfit-old" .. (i > 1 and ("-" .. i) or "")
        if not exists(name) then aside = name; break end
    end
    if not aside then
        log("replace: no free name to set the original aside")
        failed()
        return
    end
    local ok, err = os.rename(original, aside)
    if not ok then
        log("replace: " .. tostring(err))
        failed()
        return
    end
    local FileManager = require("apps/filemanager/filemanager")
    local ok_move, moved = pcall(function()
        local fm = FileManager.instance
        if fm then
            fm:renameFile(fitted, original:match("([^/]*)$"), true)
            return lfs.attributes(original, "mode") == "file"
        end
        -- No file manager (the reader is open): the same steps its rename takes.
        if not FileManager:moveFile(fitted, original) then return false end
        require("docsettings").updateLocation(fitted, original)
        require("readhistory"):updateItem(fitted, original)
        require("readcollection"):updateItem(fitted, original)
        return true
    end)
    if ok_move and moved then
        os.remove(aside)
        return
    end
    if not ok_move then log("replace: " .. tostring(moved)) end
    if exists(original) then
        -- The fitted copy got the original's name before a later step failed.
        cf_ui.note(T(_("%1 was replaced, but not every step finished. The original is kept as %2."),
            cf_ui.nameOf(original), cf_ui.nameOf(aside)))
        return
    end
    local restored, rerr = os.rename(aside, original)
    if restored and exists(original) then
        failed()
    else
        log("replace: could not put the original back: " .. tostring(rerr))
        cf_ui.note(T(_("Could not replace %1. The original is now named %2."),
            cf_ui.nameOf(original), cf_ui.nameOf(aside)))
    end
end

local function refreshFileManager()
    local fm = require("apps/filemanager/filemanager").instance
    if fm then pcall(fm.onRefresh, fm) end
end

-- A local fit has ended: path is the fitted file, or nil and a reason.
local function localDone(original, path, reason)
    if not path then
        local what = cf_opds.decide(reason)
        if what == "none" then
            cf_ui.notify("cancelled", { path = original })
        elseif what == "paused" then
            cf_ui.notify("paused", { path = original, reason = reason })
        elseif what == "space" then
            cf_ui.notify("space", { path = original })
        else
            cf_ui.notify("failed", { path = original, reason = reason })
        end
        return
    end
    local lfs = require("libs/libkoreader-lfs")
    local original_size = lfs.attributes(original, "size")
    local fitted_size = lfs.attributes(path, "size")
    if not original_size or not fitted_size then
        refreshFileManager()
        return
    end
    if cf_local.outcome(original_size, fitted_size) == "already_fits" then
        os.remove(path)
        cf_ui.note(T(_("%1 already fits this screen. The fitted copy was removed."),
            cf_ui.nameOf(original)))
        refreshFileManager()
        return
    end
    refreshFileManager()
    cf_ui.offerReplace(original, path, { original = original_size, fitted = fitted_size },
        function(choice)
            if choice == "replace" then replaceOriginal(original, path) end
            refreshFileManager()
        end)
end

-- Queues a fit of the .cbz at `original` (the long-press button).
local function fitLocal(original)
    local queue = sharedQueue()
    local position = queue:add{
        key = original,
        needs_network = false,   -- a Wi-Fi drop leaves it queued
        start = function(report)
            return track(cf_local.fit(original, fit_env, {
                on_progress = function(bytes_done, bytes_total)
                    cf_ui.notify("progress", { path = original,
                        bytes_done = bytes_done, bytes_total = bytes_total })
                end,
                on_done = function(path, reason)
                    pcall(cf_ui.ended, original)
                    report(path, reason)
                end,
            }))
        end,
        done = function(path, reason) localDone(original, path, reason) end,
    }
    cf_ui.notify("queued", { path = original, position = position })
end

-- The file manager's long-press row: "Fit to this screen" on a .cbz.
local function fileDialogRow(fm)
    return function(file, is_file)
        if not is_file or type(file) ~= "string" or file:lower():sub(-4) ~= ".cbz" then
            return nil
        end
        return {
            {
                text = _("Fit to this screen"),
                callback = function()
                    local chooser = fm.file_chooser
                    if chooser and chooser.file_dialog then
                        UIManager:close(chooser.file_dialog)
                    end
                    fitLocal(file)
                end,
            },
        }
    end
end

-- Sets up the queue, the progress box, the long-press row (file manager
-- only) and the OPDS hooks (once per Lua state). Each part on its own: one
-- failing leaves the others, and fit and wants, working.
function ComicFit:installHooks()
    if not cf_ui then return end
    local queue = sharedQueue()
    cf_ui.setQueue(queue)
    local ok, err = pcall(cf_ui.attach)
    if not ok then log("progress box: " .. tostring(err)) end

    -- Only the file manager has addFileDialogButtons; the reader has none.
    if type(self.ui.addFileDialogButtons) == "function" then
        ok, err = pcall(self.ui.addFileDialogButtons, self.ui, "comicfit", fileDialogRow(self.ui))
        if not ok then log("file dialog row: " .. tostring(err)) end
    end

    ok, err = pcall(installOpdsHooks, queue)
    if not ok then log("OPDS hooks: " .. tostring(err)) end
end

------------------------------------------------------------------------
-- The menu: Tools > Comic Fit
------------------------------------------------------------------------

local SIZE_TEXT = {
    [1] = _("Screen"),
    [1.5] = _("1.5 × screen"),
    [2] = _("2 × screen"),
}

local function sizeText(size)
    return SIZE_TEXT[size] or T(_("%1 × screen"), size)
end

function ComicFit:menuItems()
    local function on() return effective().enabled end

    local size_items = {}
    for _, size in ipairs(cf_settings.SIZES) do
        size_items[#size_items + 1] = {
            text = sizeText(size),
            radio = true,
            checked_func = function() return effective().size == size end,
            callback = function() set("size", size) end,
        }
    end

    return {
        {
            text = _("Fit comics to this screen when downloading"),
            checked_func = on,
            callback = function() set("enabled", not effective().enabled) end,
        },
        {
            text_func = function() return T(_("Size: %1"), sizeText(effective().size)) end,
            enabled_func = on,
            sub_item_table = size_items,
        },
        {
            text_func = function()
                return T(_("Grayscale: %1"), effective().grayscale and _("on") or _("off"))
            end,
            enabled_func = on,
            sub_item_table = {
                {
                    text = _("On"),
                    radio = true,
                    checked_func = function() return effective().grayscale end,
                    callback = function() set("grayscale", true) end,
                },
                {
                    text = _("Off"),
                    radio = true,
                    checked_func = function() return not effective().grayscale end,
                    callback = function() set("grayscale", false) end,
                },
            },
        },
        {
            text_func = function() return T(_("JPEG quality: %1"), effective().quality) end,
            enabled_func = on,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local SpinWidget = require("ui/widget/spinwidget")
                UIManager:show(SpinWidget:new{
                    title_text = _("JPEG quality"),
                    info_text = _("Higher is sharper and larger. 85 suits most comics."),
                    value = effective().quality,
                    value_min = 60,
                    value_max = 95,
                    value_step = 1,
                    value_hold_step = 5,
                    default_value = 85,
                    ok_text = _("Set"),
                    callback = function(spin)
                        set("quality", math.floor(spin.value + 0.5))
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                })
            end,
        },
        {
            text = _("Split wide pages"),
            enabled_func = on,
            checked_func = function() return effective().split end,
            callback = function() set("split", not effective().split) end,
        },
        {
            text_func = function()
                return T(_("Reading direction for split pages: %1"),
                    effective().direction == "rtl" and _("right to left") or _("left to right"))
            end,
            enabled_func = function()
                local s = effective()
                return s.enabled and s.split
            end,
            separator = true,
            sub_item_table = {
                {
                    text = _("Left to right"),
                    radio = true,
                    checked_func = function() return effective().direction == "ltr" end,
                    callback = function() set("direction", "ltr") end,
                },
                {
                    text = _("Right to left"),
                    radio = true,
                    checked_func = function() return effective().direction == "rtl" end,
                    callback = function() set("direction", "rtl") end,
                },
            },
        },
        {
            text = _("Fit comics from OPDS catalogs"),
            help_text = _("Downloading a .cbz from a book in the OPDS catalog or in OPDS Plus gives the fitted comic. The download list and catalog sync keep the full-size file."),
            enabled_func = on,
            checked_func = opdsEnabled,
            callback = function() G_reader_settings:saveSetting(OPDS_KEY, not opdsEnabled()) end,
        },
        {
            text = _("Fits in progress"),
            enabled_func = function() return cf_ui ~= nil end,
            callback = function() cf_ui.showProgress() end,
        },
    }
end

function ComicFit:addToMainMenu(menu_items)
    menu_items.comicfit = {
        text = _("Comic Fit"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:menuItems() end,
    }
end

return ComicFit
