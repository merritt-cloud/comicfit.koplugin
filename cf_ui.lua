-- Every widget Comic Fit shows: the progress box for the fit that runs, the
-- notes when a fit ends, the "keep both or replace" question after a local
-- fit, and opening a book. KOReader modules are required here and in
-- main.lua only.
--
-- KOReader makes one plugin instance in the file manager and another in the
-- reader, and a fit carries on across the switch. So the state below (the
-- box, whether it was hidden, the last progress) lives in this module, which
-- every instance shares, never on an instance.
--
-- Nothing here blocks: the box is redrawn from a scheduled task, at most once
-- every REDRAW seconds whatever the number of progress events (e-ink).
-- Every file name and reason shown or logged passes through state.scrubLog.

local BD = require("ui/bidi")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Font = require("ui/font")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local state = require("cf_state")

local M = {}

-- Seconds between two redraws of the progress box, at least.
M.REDRAW = 1

local queue            -- the shared cf_queue queue (M.setQueue)
local box, box_line    -- the progress box and its percentage line, or nil
local box_key          -- the queue key the box shows
local hidden = false   -- "Hide" was pressed; cleared when no fit is left
local stopping         -- the key "Cancel" was pressed for, until it ends
local redraw_due = false
local progress = {}    -- { key, done, total } of the last progress event
local notes = {}       -- notes waiting to be shown together
local notes_due = false

local function log(msg)
    pcall(logger.info, "comicfit: ui: " .. state.scrubLog(msg))
end

-- The file's name, without folder, safe to show.
local function nameOf(path)
    local name = type(path) == "string" and (path:match("([^/]*)$") or path) or "?"
    return BD.filename(state.scrubLog(name))
end

function M.setQueue(q)
    queue = q
end

------------------------------------------------------------------------
-- Notes
------------------------------------------------------------------------

-- A short note that goes away by itself.
local function toast(text)
    Notification:notify(text, Notification.SOURCE_ALWAYS_SHOW)
end

-- A note that stays until tapped. Notes asked for in the same tick (a queue
-- that drains on suspend reports every waiting comic at once) are shown as
-- one.
local function note(text)
    notes[#notes + 1] = text
    if notes_due then return end
    notes_due = true
    UIManager:nextTick(function()
        notes_due = false
        local all = table.concat(notes, "\n\n")
        notes = {}
        if all ~= "" then UIManager:show(InfoMessage:new{ text = all }) end
    end)
end

------------------------------------------------------------------------
-- The progress box
------------------------------------------------------------------------

local function closeBox()
    if box then
        local b = box
        box, box_line, box_key = nil, nil, nil
        pcall(UIManager.close, UIManager, b)
    end
end

local function percentText(key)
    local text
    if progress.key == key and tonumber(progress.total) and progress.total > 0 then
        local pct = math.floor(100 * (tonumber(progress.done) or 0) / progress.total)
        text = T(_("%1 % done"), math.max(0, math.min(100, pct)))
    else
        text = _("Starting…")
    end
    local waiting = queue and #queue:waiting() or 0
    if waiting > 0 then
        text = text .. " · " .. T(_("%1 more waiting"), waiting)
    end
    return text
end

local function hide()
    hidden = true
    closeBox()
end

local function openBox(key)
    closeBox()
    local b
    b = ButtonDialog:new{
        title = T(_("Fitting %1"), nameOf(key)),
        title_align = "center",
        buttons = { {
            {
                text = _("Cancel"),
                callback = function()
                    stopping = key
                    closeBox()
                    if queue then queue:cancel(key) end
                end,
            },
            {
                text = _("Hide"),
                callback = hide,
            },
        } },
        -- A tap outside the box, or Back, hides it too; the fit carries on.
        tap_close_callback = function()
            hidden = true
            box, box_line, box_key = nil, nil, nil
        end,
    }
    local line = TextWidget:new{
        text = percentText(key),
        face = Font:getFace("infofont"),
        max_width = b:getAddedWidgetAvailableWidth(),
        not_focusable = true,
    }
    b:addWidget(line)
    box, box_line, box_key = b, line, key
    UIManager:show(b)
end

local function draw()
    local key = queue and queue:running()
    if not key then
        closeBox()
        return
    end
    if hidden or key == stopping then return end
    if box and box_key == key and UIManager:isWidgetShown(box) then
        box_line:setText(percentText(key))
        local b = box
        UIManager:setDirty(b, function() return "ui", b.movable.dimen end)
    else
        openBox(key)
    end
end

-- Redraws on a later tick, at most once every REDRAW seconds.
local function requestDraw()
    if redraw_due then return end
    redraw_due = true
    UIManager:scheduleIn(M.REDRAW, function()
        redraw_due = false
        local ok, err = pcall(draw)
        if not ok then log("progress box: " .. tostring(err)) end
    end)
end

-- "Fits in progress" in the menu: shows the box again.
function M.showProgress()
    hidden = false
    local key = queue and queue:running()
    if key and key == stopping then
        -- Cancel was tapped; the fit has not ended yet.
        UIManager:show(InfoMessage:new{ text = T(_("Stopping %1…"), nameOf(key)), timeout = 3 })
    elseif key then
        local ok, err = pcall(draw)
        if not ok then log("progress box: " .. tostring(err)) end
    else
        UIManager:show(InfoMessage:new{ text = _("No comic is being fitted."), timeout = 3 })
    end
end

-- A new file manager or reader is starting: the box, if any, is under it now.
-- Closes it; the next progress event shows it again on top unless hidden.
function M.attach()
    closeBox()
    if queue and queue:running() then requestDraw() end
end

-- The fit for `key` has ended (called before its result is acted on).
function M.ended(key)
    if box_key == key then closeBox() end
    if stopping == key then stopping = nil end
    if progress.key == key then progress = {} end
    if queue and #queue:waiting() == 0 then hidden = false end
end

------------------------------------------------------------------------
-- notify: the events of cf_opds (and of local fits, see main.lua)
------------------------------------------------------------------------

local REASON = {
    suspended = _("the device went to sleep"),
    offline = _("Wi-Fi is off"),
}

local function reasonText(reason)
    return REASON[reason] or state.scrubLog(tostring(reason or "?"))
end

-- kind: "queued", "progress", "done_closed", "paused", "space", "fallback",
-- "cancelled", and for local fits "failed". info.path always.
function M.notify(kind, info)
    info = type(info) == "table" and info or {}
    local path = info.path
    if kind == "queued" then
        if (tonumber(info.position) or 1) > 1 then
            toast(T(_("%1 will be fitted after the comics before it."), nameOf(path)))
        else
            toast(T(_("Fitting %1…"), nameOf(path)))
        end
    elseif kind == "progress" then
        progress = { key = path, done = info.bytes_done, total = info.bytes_total }
        if not hidden then requestDraw() end
    elseif kind == "done_closed" then
        UIManager:show(ConfirmBox:new{
            text = T(_("Saved:\n%1"), nameOf(path)),
            ok_text = _("Open"),
            cancel_text = _("Close"),
            ok_callback = function() M.open(path) end,
        })
    elseif kind == "paused" then
        note(T(_("Paused fitting %1: %2. Start it again to carry on where it stopped."),
            nameOf(path), reasonText(info.reason)))
    elseif kind == "space" then
        note(T(_("Not enough space to fit %1."), nameOf(path)))
    elseif kind == "fallback" then
        log("not fitted: " .. tostring(info.reason))
        toast(T(_("Could not fit %1. Downloading it as it is."), nameOf(path)))
    elseif kind == "failed" then
        log("not fitted: " .. tostring(info.reason))
        note(T(_("Could not fit %1: %2"), nameOf(path), reasonText(info.reason)))
    elseif kind == "cancelled" then
        toast(T(_("Stopped fitting %1."), nameOf(path)))
    end
end

------------------------------------------------------------------------
-- After a local fit
------------------------------------------------------------------------

local function sizeText(n)
    return util.getFriendlySize(tonumber(n) or 0) or "?"
end

-- Asks whether to keep both files or replace the original with the fitted
-- one. sizes = { original = bytes, fitted = bytes }. on_choice("keep") or
-- on_choice("replace"); closing the question keeps both.
function M.offerReplace(original, fitted, sizes, on_choice)
    sizes = type(sizes) == "table" and sizes or {}
    local answered = false
    local function choose(what)
        if answered then return end
        answered = true
        local ok, err = pcall(on_choice, what)
        if not ok then log("after the fit: " .. tostring(err)) end
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("%1 is fitted to this screen.\n\nOriginal: %2\nFitted: %3\n\nThe fitted copy is %4."),
            nameOf(original), sizeText(sizes.original), sizeText(sizes.fitted), nameOf(fitted)),
        ok_text = _("Replace original"),
        cancel_text = _("Keep both"),
        ok_callback = function() choose("replace") end,
        cancel_callback = function() choose("keep") end,
    })
end

-- A note that stays until tapped (used by main.lua after a local fit).
function M.note(text)
    note(text)
end

M.nameOf = nameOf

------------------------------------------------------------------------
-- Opening a book from the file manager or the reader
------------------------------------------------------------------------

function M.open(path)
    local ok, err = pcall(function()
        local ui = require("apps/filemanager/filemanager").instance
            or require("apps/reader/readerui").instance
        if not ui then return end
        require("apps/filemanager/filemanagerutil").openFile(ui, path, nil, true)
    end)
    if not ok then log("open: " .. tostring(err)) end
end

return M
