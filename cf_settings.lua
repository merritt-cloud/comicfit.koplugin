-- Effective Comic Fit settings from whatever is saved. Pure: no KOReader.

local sizing = require("cf_sizing")

local M = {}

local DEFAULTS = sizing.DEFAULTS

-- saved: the table under `comicfit` in G_reader_settings, or nil.
-- screen_is_color: whether the device screen shows colour.
-- Fills defaults, resolves grayscale = nil to "on for a grayscale screen",
-- clamps quality to 60..95, and falls back to the default for any value of
-- the wrong type.
function M.effective(saved, screen_is_color)
    saved = type(saved) == "table" and saved or {}
    local out = {}

    out.enabled = true
    if type(saved.enabled) == "boolean" then out.enabled = saved.enabled end

    out.size = (type(saved.size) == "number" and saved.size > 0) and saved.size or DEFAULTS.size

    if type(saved.grayscale) == "boolean" then
        out.grayscale = saved.grayscale
    else
        out.grayscale = not screen_is_color
    end

    local q = DEFAULTS.quality
    if type(saved.quality) == "number" and saved.quality == saved.quality then
        q = math.floor(saved.quality)
        if q < 60 then q = 60 elseif q > 95 then q = 95 end
    end
    out.quality = q

    out.split = type(saved.split) == "boolean" and saved.split or DEFAULTS.split

    out.direction = (saved.direction == "ltr" or saved.direction == "rtl") and saved.direction or DEFAULTS.direction

    return out
end

-- The sizes the menu offers, as multiples of the screen.
M.SIZES = { 1, 1.5, 2 }

-- What `update` accepts for each key.
local VALID = {
    enabled = function(v) return type(v) == "boolean" end,
    size = function(v)
        for _, s in ipairs(M.SIZES) do if v == s then return true end end
        return false
    end,
    grayscale = function(v) return type(v) == "boolean" end,
    quality = function(v) return type(v) == "number" and v == math.floor(v) and v >= 60 and v <= 95 end,
    split = function(v) return type(v) == "boolean" end,
    direction = function(v) return v == "ltr" or v == "rtl" end,
}

-- A new saved table: `saved`'s known keys with `key` set to `value`.
-- Returns nil, "bad setting" for an unknown key or a value it doesn't allow,
-- so a bad value is never saved. Never changes `saved` itself.
function M.update(saved, key, value)
    local check = VALID[key]
    if not check or not check(value) then return nil, "bad setting" end
    local out = {}
    if type(saved) == "table" then
        for k in pairs(VALID) do
            if saved[k] ~= nil then out[k] = saved[k] end
        end
    end
    out[key] = value
    return out
end

-- Whether a download should be fitted: processing is on and the name ends
-- in .cbz, any case.
function M.wants(saved, filename)
    if type(filename) ~= "string" then return false end
    if not M.effective(saved, false).enabled then return false end
    return filename:lower():sub(-4) == ".cbz"
end

return M
