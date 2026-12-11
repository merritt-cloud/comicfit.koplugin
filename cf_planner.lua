-- Batch planner for Comic Fit. Pure Lua 5.1: no ffi, no KOReader.
-- Turns a zip's directory entries into the pages to convert (in reading
-- order) and the byte-range batches to fetch (in file order).

local M = {}

local lower, byte, sub = string.lower, string.byte, string.sub

local GAP_LIMIT = 256 * 1024 -- skipped bytes a batch will fetch along rather than split
-- The most bytes a well-formed entry can take beyond its compressed data:
-- the largest local header (30 bytes, then a name and an extra field of up
-- to 65535 bytes each) and a ZIP64 data descriptor with its signature (24).
-- An entry's range never runs further than this past its data (added
-- 2026-12-10): a crafted file with a huge gap after a small entry would
-- otherwise make a batch, held in memory, of any size.
M.ENTRY_SLACK = 30 + 65535 + 65535 + 24

local function isDigit(b)
    return b ~= nil and b >= 48 and b <= 57
end

-- Case-insensitive, digit runs compared as numbers ("ch2/9" < "ch10/1").
local function naturalCompare(a, b)
    a, b = lower(a), lower(b)
    local i, j = 1, 1
    local la, lb = #a, #b
    while i <= la and j <= lb do
        local ca, cb = byte(a, i), byte(b, j)
        if isDigit(ca) and isDigit(cb) then
            local ie, je = i, j
            while isDigit(byte(a, ie + 1)) do ie = ie + 1 end
            while isDigit(byte(b, je + 1)) do je = je + 1 end
            local da = sub(a, i, ie):gsub("^0+", "")
            local db = sub(b, j, je):gsub("^0+", "")
            if #da ~= #db then
                return #da < #db and -1 or 1
            end
            if da ~= db then
                return da < db and -1 or 1
            end
            i, j = ie + 1, je + 1
        else
            if ca ~= cb then
                return ca < cb and -1 or 1
            end
            i, j = i + 1, j + 1
        end
    end
    if i <= la then return 1 end
    if j <= lb then return -1 end
    return 0
end

function M.naturalLess(a, b)
    local c = naturalCompare(a, b)
    if c ~= 0 then
        return c < 0
    end
    return a < b -- same ignoring case and leading zeros: keep the order stable
end

local function baseName(name)
    return name:match("([^/]*)$")
end

local function isPage(name)
    local ext = lower(name):match("%.([%w]+)$")
    if ext ~= "jpg" and ext ~= "jpeg" and ext ~= "png" and ext ~= "webp" then
        return false
    end
    -- macOS resource forks are named like pages but are not images.
    if sub(name, 1, 9) == "__MACOSX/" or sub(baseName(name), 1, 2) == "._" then
        return false
    end
    return true
end

local function isComicInfo(name)
    return lower(baseName(name)) == "comicinfo.xml"
end

local function supported(e)
    return not e.encrypted and (e.method == 0 or e.method == 8)
end

-- entries: from zipindex.parseDirectory. cd_offset: where the central
-- directory starts. max_batch: bytes a batch may span (a bigger single entry
-- is a batch of its own). max_entry: compressed bytes above which an entry is
-- passed through unconverted. max_inflate (optional): inflated bytes above
-- which a deflated entry is streamed like an oversized one.
-- Returns { pages, extras, batches } or nil, "no pages" | "unsupported".
function M.plan(entries, cd_offset, max_batch, max_entry, max_inflate)
    -- end_offset for every entry: the byte before the next entry's header in
    -- the file, or the byte before the directory for the last one, but never
    -- more than ENTRY_SLACK past its data.
    local by_offset = {}
    for i, e in ipairs(entries) do by_offset[i] = e end
    table.sort(by_offset, function(x, y) return x.offset < y.offset end)
    for i, e in ipairs(by_offset) do
        local nxt = by_offset[i + 1]
        e.end_offset = math.min((nxt and nxt.offset or cd_offset) - 1, e.offset + e.csize + M.ENTRY_SLACK - 1)
    end

    local pages, comic_infos = {}, {}
    for _, e in ipairs(entries) do
        if isPage(e.name) then
            pages[#pages + 1] = e
        elseif isComicInfo(e.name) and supported(e) then
            comic_infos[#comic_infos + 1] = e
        end
    end
    if #pages == 0 then
        return nil, "no pages"
    end
    for _, e in ipairs(pages) do
        if not supported(e) then
            return nil, "unsupported"
        end
    end

    table.sort(pages, function(x, y) return M.naturalLess(x.name, y.name) end)
    table.sort(comic_infos, function(x, y) return M.naturalLess(x.name, y.name) end)
    for i, e in ipairs(pages) do e.index = i end
    local extras = {}
    if comic_infos[1] then extras[1] = comic_infos[1] end

    local wanted = {}
    for _, e in ipairs(pages) do wanted[#wanted + 1] = e end
    for _, e in ipairs(extras) do wanted[#wanted + 1] = e end
    table.sort(wanted, function(x, y) return x.offset < y.offset end)
    for _, e in ipairs(wanted) do
        if e.csize > max_entry or (max_inflate and e.method == 8 and e.usize > max_inflate) then
            e.passthrough = true
        end
    end

    local batches, cur = {}, nil
    for _, e in ipairs(wanted) do
        local joins = cur ~= nil
            and not e.passthrough and not cur.has_passthrough
            and e.offset - cur.last - 1 < GAP_LIMIT
            and e.end_offset - cur.first + 1 <= max_batch
        if joins then
            cur.entries[#cur.entries + 1] = e
            cur.last = e.end_offset
        else
            cur = { first = e.offset, last = e.end_offset, entries = { e }, has_passthrough = e.passthrough or false }
            batches[#batches + 1] = cur
        end
    end
    for _, b in ipairs(batches) do b.has_passthrough = nil end

    return { pages = pages, extras = extras, batches = batches }
end

return M
