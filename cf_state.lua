-- Job state for Comic Fit: what is done, when a job may resume, the page
-- file names, ComicInfo.xml text, and a log-safe URL. Pure Lua 5.1: no ffi,
-- no KOReader.

local M = {}

local SETTING_KEYS = { "size", "grayscale", "quality", "split", "direction" }

local function copySettings(s)
    local c = {}
    for _, k in ipairs(SETTING_KEYS) do
        c[k] = s[k]
    end
    return c
end

function M.new(url, total_size, etag, settings, page_count)
    return {
        version = 1,
        url = url,
        total_size = total_size,
        etag = etag,
        settings = copySettings(settings or {}),
        page_count = page_count,
        done = {},      -- page index -> number of output files written
        failures = {},  -- page indexes copied through unchanged
    }
end

function M.markDone(st, page_index, output_count)
    st.done[page_index] = output_count
end

function M.isDone(st, page_index)
    return st.done[page_index] ~= nil
end

function M.addFailure(st, page_index)
    st.failures[#st.failures + 1] = page_index
end

-- A Lua table literal. Only strings, numbers, booleans and nested tables of
-- those are written.
local function ser(v, out)
    local t = type(v)
    if t == "string" then
        out[#out + 1] = string.format("%q", v)
    elseif t == "number" then
        out[#out + 1] = string.format("%.17g", v)
    elseif t == "boolean" then
        out[#out + 1] = tostring(v)
    elseif t == "table" then
        out[#out + 1] = "{"
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b)
            if type(a) == type(b) then return a < b end
            return type(a) == "number"
        end)
        for _, k in ipairs(keys) do
            if type(k) == "number" then
                out[#out + 1] = "[" .. string.format("%.17g", k) .. "]="
            else
                out[#out + 1] = "[" .. string.format("%q", k) .. "]="
            end
            ser(v[k], out)
            out[#out + 1] = ","
        end
        out[#out + 1] = "}"
    end
end

function M.serialize(st)
    local out = { "return " }
    ser(st, out)
    return table.concat(out)
end

local function loadSandboxed(text)
    local f
    if setfenv then
        f = loadstring(text, "=state")
        if f then setfenv(f, {}) end
    else
        f = load(text, "=state", "t", {})
    end
    return f
end

-- Parses a state file written by serialize. The text is run in an empty
-- environment, so any code in it fails; anything that doesn't come out as a
-- state table gives nil.
function M.parse(text)
    if type(text) ~= "string" or text:sub(1, 1) == "\27" then
        return nil
    end
    local f = loadSandboxed(text)
    if not f then
        return nil
    end
    -- A runaway loop in a hand-edited file must not hang the device.
    if debug and debug.sethook then
        debug.sethook(function() error("state file took too long") end, "", 1000000)
    end
    local ok, st = pcall(f)
    if debug and debug.sethook then
        debug.sethook()
    end
    if not ok or type(st) ~= "table" then
        return nil
    end
    if type(st.url) ~= "string" or type(st.total_size) ~= "number" or type(st.page_count) ~= "number"
        or type(st.settings) ~= "table" or type(st.done) ~= "table" or type(st.failures) ~= "table" then
        return nil
    end
    return st
end

local CHANGED = "The comic changed on the server."
local DIFFERENT = "The settings are different."

-- true, or false and a reason. The comic counts as unchanged when URL, total
-- size and ETag all match (both ETags missing is fine). Settings must match;
-- the reading direction only matters when pages are split.
function M.canResume(st, url, total_size, etag, settings)
    if st.url ~= url or st.total_size ~= total_size or st.etag ~= etag then
        return false, CHANGED
    end
    for _, k in ipairs(SETTING_KEYS) do
        if st.settings[k] ~= settings[k] and not (k == "direction" and not settings.split) then
            return false, DIFFERENT
        end
    end
    return true
end

-- Name order is reading order: "0001.jpg", or "0001a.jpg" / "0001b.jpg" for
-- the two halves of a split page.
function M.pageFileName(page_index, part)
    local suffix = part == 1 and "a" or part == 2 and "b" or ""
    return string.format("%04d%s.jpg", page_index, suffix)
end

local function xmlEscape(s)
    s = tostring(s)
    s = s:gsub("[%z\1-\8\11\12\14-\31]", "") -- not allowed in XML 1.0
    s = s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")
    return s
end

local function present(v)
    return v ~= nil and tostring(v) ~= ""
end

-- authors: a table of names or a string. Empty fields are left out.
function M.comicInfoXml(title, authors, series, number)
    if type(authors) == "table" then
        authors = table.concat(authors, ", ")
    end
    local out = { '<?xml version="1.0" encoding="utf-8"?>', "<ComicInfo>" }
    local function field(tag, v)
        if present(v) then
            out[#out + 1] = "  <" .. tag .. ">" .. xmlEscape(v) .. "</" .. tag .. ">"
        end
    end
    field("Title", title)
    field("Series", series)
    field("Number", number)
    field("Writer", authors)
    out[#out + 1] = "</ComicInfo>"
    return table.concat(out, "\n") .. "\n"
end

-- Scheme, host (and port) and path only: no login, query or fragment.
function M.urlForLog(url)
    url = tostring(url):match("^[^?#]*")
    local scheme, rest = url:match("^(%a[%w+.%-]*)://(.*)$")
    if not scheme then
        return "(not a url)"
    end
    local authority = rest:match("^[^/]*")
    local path = rest:sub(#authority + 1)
    authority = authority:gsub("^.*@", "")
    return scheme .. "://" .. authority .. path
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- Standard base64 with padding, in plain Lua 5.1 (no bit library): how
-- "user:password" appears in a Basic Authorization header.
function M.base64(data)
    data = tostring(data)
    local out = {}
    for i = 1, #data, 3 do
        local a, b, c = data:byte(i, i + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        local c1 = math.floor(n / 262144) % 64
        local c2 = math.floor(n / 4096) % 64
        local c3 = math.floor(n / 64) % 64
        local c4 = n % 64
        out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
            .. (b and B64:sub(c3 + 1, c3 + 1) or "=") .. (c and B64:sub(c4 + 1, c4 + 1) or "=")
    end
    return table.concat(out)
end

-- The strings that stand for a login in text: the user name, the password and
-- the base64 of "user:password" (the Basic Authorization header's value).
-- Missing or empty ones are left out.
function M.loginSecrets(username, password)
    local out = {}
    local function add(s)
        if type(s) == "string" and s ~= "" then out[#out + 1] = s end
    end
    add(username)
    add(password)
    if type(username) == "string" and type(password) == "string" and username .. password ~= "" then
        add(M.base64(username .. ":" .. password))
    end
    return out
end

local HIDDEN = "<hidden>"

-- Replaces every occurrence of `needle` in `s` (plain text, not a pattern).
local function replacePlain(s, needle)
    local out, i = {}, 1
    while true do
        local a, b = s:find(needle, i, true)
        if not a then break end
        out[#out + 1] = s:sub(i, a - 1)
        out[#out + 1] = HIDDEN
        i = b + 1
    end
    if i == 1 then return s end
    out[#out + 1] = s:sub(i)
    return table.concat(out)
end

-- The one function every log line and every failure reason shown to a person
-- goes through. Returns `text` with
--   - every non-empty string in `secrets` replaced by <hidden>, verbatim and as
--     plain text, whatever its length (so a user name of one letter hides every
--     such letter: over-hiding is fine, leaking is not); the longest first;
--   - the rest of the line after "Authorization:" or "authorization =" (any
--     case, so Proxy-Authorization too) replaced by <hidden>;
--   - every scheme://... URL cut down to urlForLog's form: no login, no query,
--     no fragment. An already urlForLog'd URL comes out unchanged, and
--     punctuation that ends a URL in a sentence is kept.
-- `secrets` may be nil. Pure: no KOReader.
function M.scrubLog(text, secrets)
    text = tostring(text)
    if type(secrets) == "table" then
        local list = {}
        for _, s in ipairs(secrets) do
            if type(s) == "string" and s ~= "" then list[#list + 1] = s end
        end
        table.sort(list, function(a, b) return #a > #b end)
        for _, s in ipairs(list) do text = replacePlain(text, s) end
    end
    text = text:gsub("([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]%s*[:=])[^\n]*", "%1 " .. HIDDEN)
    text = text:gsub("(%a[%w+.%-]*://)(%S*)", function(scheme, rest)
        local tail = rest:match("[%)%]}>\"',;:!.]*$")
        local url = scheme .. rest:sub(1, #rest - #tail)
        local clean = M.urlForLog(url)
        if clean == "(not a url)" then return HIDDEN .. tail end
        return clean .. tail
    end)
    return text
end

return M
