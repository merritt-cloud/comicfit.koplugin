-- Zip index parser for Comic Fit. Pure Lua 5.1: no ffi, no bit library, no
-- KOReader. Reads the end of a zip (end-of-central-directory record, and the
-- ZIP64 one when present), the central directory, and local file headers.
--
-- All offsets are plain Lua numbers (doubles hold 2^53, enough for any file);
-- 64-bit fields are read as lo + hi * 2^32. Errors are the strings
-- "not a zip", "unsupported" or "truncated".

local M = {}

local byte, sub, find = string.byte, string.sub, string.find

local function u16(s, p)
    local a, b = byte(s, p, p + 1)
    return a + b * 256
end

local function u32(s, p)
    local a, b, c, d = byte(s, p, p + 3)
    return a + b * 256 + c * 65536 + d * 16777216
end

local function u64(s, p)
    return u32(s, p) + u32(s, p + 4) * 4294967296
end

local SIG_EOCD = "PK\5\6"
local SIG_LOC64 = "PK\6\7"
local SIG_EOCD64 = "PK\6\6"
local SIG_CENTRAL = "PK\1\2"
local SIG_LOCAL = "PK\3\4"

local FFFF, FFFFFFFF = 0xFFFF, 0xFFFFFFFF

-- Last position (1-based) of the plain string `needle` in `s`, or nil.
local function rfind(s, needle)
    local pos = #s - #needle + 1
    while pos >= 1 do
        if sub(s, pos, pos + #needle - 1) == needle then
            return pos
        end
        pos = pos - 1
    end
    return nil
end

-- tail: the last bytes of the file (or all of it); total_size: the whole
-- file's size. Returns { cd_offset, cd_size, count, cd_bytes | nil }.
-- cd_bytes is set when the whole directory is inside `tail`; otherwise the
-- caller fetches cd_offset .. cd_offset + cd_size - 1.
function M.parseTail(tail, total_size)
    local tail_start = total_size - #tail -- file offset of tail[1]
    -- The comment after the record is up to 65535 bytes, so walk back through
    -- candidates until one's comment length fits exactly where the file ends.
    local pos
    local from = #tail
    while true do
        local p = rfind(sub(tail, 1, from), SIG_EOCD)
        if not p then
            return nil, "not a zip"
        end
        if p + 21 <= #tail and p + 21 + u16(tail, p + 20) <= #tail then
            pos = p
            break
        end
        from = p + #SIG_EOCD - 2 -- search again strictly before p
        if from < 1 then
            return nil, "not a zip"
        end
    end

    local count = u16(tail, pos + 10)
    local cd_size = u32(tail, pos + 12)
    local cd_offset = u32(tail, pos + 16)

    if count == FFFF or cd_size == FFFFFFFF or cd_offset == FFFFFFFF then
        local lp = pos - 20
        if lp < 1 or sub(tail, lp, lp + 3) ~= SIG_LOC64 then
            -- A genuine zip64 file always has the locator right before the
            -- end record; without it this is a count/size we can't trust.
            if lp < 1 then
                return nil, "truncated"
            end
            return nil, "unsupported"
        end
        local e64_file_offset = u64(tail, lp + 8)
        local e64 = e64_file_offset - tail_start + 1
        if e64 < 1 or e64 + 55 > #tail then
            return nil, "truncated"
        end
        if sub(tail, e64, e64 + 3) ~= SIG_EOCD64 then
            return nil, "not a zip"
        end
        count = u64(tail, e64 + 32)
        cd_size = u64(tail, e64 + 40)
        cd_offset = u64(tail, e64 + 48)
    end

    if cd_offset + cd_size > total_size then
        return nil, "not a zip"
    end

    local info = { cd_offset = cd_offset, cd_size = cd_size, count = count }
    local first = cd_offset - tail_start + 1
    if first >= 1 and first + cd_size - 1 <= #tail then
        info.cd_bytes = sub(tail, first, first + cd_size - 1)
    end
    return info
end

-- Reads ZIP64 values from an extra field block, in the order the format
-- fixes: uncompressed size, compressed size, local header offset, each
-- present only when its 32-bit field was all ones. Malformed extra data is
-- ignored (the caller falls back to the 32-bit values).
local function zip64Extra(extra, need_usize, need_csize, need_offset)
    local p = 1
    while p + 3 <= #extra do
        local id, size = u16(extra, p), u16(extra, p + 2)
        local body = p + 4
        if body + size - 1 > #extra then
            return nil
        end
        if id == 1 then
            local q = body
            local usize, csize, offset
            if need_usize then
                if q + 7 > body + size - 1 then return nil end
                usize = u64(extra, q); q = q + 8
            end
            if need_csize then
                if q + 7 > body + size - 1 then return nil end
                csize = u64(extra, q); q = q + 8
            end
            if need_offset then
                if q + 7 > body + size - 1 then return nil end
                offset = u64(extra, q); q = q + 8
            end
            return usize, csize, offset
        end
        p = body + size
    end
    return nil
end

-- cd_bytes: the central directory; count: its record count. Returns entries
-- in directory order: { name, method, encrypted, csize, usize, offset }.
-- Names ending in "/" are skipped.
function M.parseDirectory(cd_bytes, count)
    local entries = {}
    local p = 1
    for _ = 1, count do
        if p + 45 > #cd_bytes then
            return nil, "truncated"
        end
        if sub(cd_bytes, p, p + 3) ~= SIG_CENTRAL then
            return nil, "not a zip"
        end
        local flags = u16(cd_bytes, p + 8)
        local method = u16(cd_bytes, p + 10)
        local csize = u32(cd_bytes, p + 20)
        local usize = u32(cd_bytes, p + 24)
        local nlen = u16(cd_bytes, p + 28)
        local elen = u16(cd_bytes, p + 30)
        local clen = u16(cd_bytes, p + 32)
        local offset = u32(cd_bytes, p + 42)
        local name_at = p + 46
        local next_p = name_at + nlen + elen + clen
        if next_p - 1 > #cd_bytes then
            return nil, "truncated"
        end
        local name = sub(cd_bytes, name_at, name_at + nlen - 1)

        local nu, nc, no = usize == FFFFFFFF, csize == FFFFFFFF, offset == FFFFFFFF
        if nu or nc or no then
            local extra = sub(cd_bytes, name_at + nlen, name_at + nlen + elen - 1)
            local z_us, z_cs, z_off = zip64Extra(extra, nu, nc, no)
            usize = z_us or usize
            csize = z_cs or csize
            offset = z_off or offset
        end

        if sub(name, -1) ~= "/" then
            entries[#entries + 1] = {
                name = name,
                method = method,
                -- bit 0: encrypted; bit 6: strong encryption
                encrypted = (flags % 2 == 1) or (math.floor(flags / 64) % 2 == 1),
                csize = csize,
                usize = usize,
                offset = offset,
            }
        end
        p = next_p
    end
    return entries
end

-- buf: bytes that contain a local file header at 1-based position pos.
-- Returns the 1-based position of the entry's data. The data offset comes
-- from the local header's own name and extra lengths, which often differ
-- from the central directory's.
function M.dataStart(buf, pos)
    if pos < 1 or pos + 29 > #buf then
        return nil, "truncated"
    end
    if sub(buf, pos, pos + 3) ~= SIG_LOCAL then
        return nil, "not a zip"
    end
    local nlen = u16(buf, pos + 26)
    local elen = u16(buf, pos + 28)
    if pos + 29 + nlen + elen > #buf then
        return nil, "truncated"
    end
    return pos + 30 + nlen + elen
end

return M
