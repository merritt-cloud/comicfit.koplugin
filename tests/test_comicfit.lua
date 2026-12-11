-- Tests for the Comic Fit plugin's modules, in plain Lua (5.1/LuaJIT, as
-- KOReader runs). The pure modules (cf_zipindex, cf_planner, cf_sizing, cf_state) need no
-- KOReader and no ffi; cf_inflate and cf_png's reader need LuaJIT with ffi and a system
-- zlib, the codec also libturbojpeg, and are skipped otherwise (cf_png's header probe
-- runs everywhere). From the repo root:
--
--   luajit tests/test_comicfit.lua
--   lua5.1 tests/test_comicfit.lua
--
-- Fixture zips are built here as byte strings by makeZip, and PNGs by
-- makePng. Any login or token a test needs is built at run time, never
-- written as a literal.

local here = (debug.getinfo(1, "S").source:match("^@(.*)[/\\][^/\\]*$")) or "."
package.path = here .. "/../?.lua;" .. package.path

local failures, count, skipped = 0, 0, 0
local function test(name, fn)
    count = count + 1
    local ok, err = pcall(fn)
    if ok then
        print("ok   " .. name)
    else
        failures = failures + 1
        print("FAIL " .. name .. ": " .. tostring(err))
    end
end

local function skip(name, why)
    skipped = skipped + 1
    print("skip " .. name .. ": " .. why)
end

local function eq(actual, expected, what)
    if actual ~= expected then
        error((what or "value") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
    end
end

-- Little-endian unsigned integer of `bytes` bytes (doubles hold 2^53).
local function le(n, bytes)
    local t = {}
    for i = 1, bytes do
        t[i] = string.char(n % 256)
        n = math.floor(n / 256)
    end
    return table.concat(t)
end

-- A real, valid zip as a string. Each entry is
-- {name, data, method, usize, extra_local, extra_central}; data is written as
-- given (stored, or already-deflated bytes when method is 8). opts:
-- zip64 (ZIP64 end record, and ZIP64 sizes/offset in every directory
-- record), encrypted (sets the encryption flag), comment (archive comment).
local function makeZip(entries, opts)
    opts = opts or {}
    local flags = opts.encrypted and 1 or 0
    local body, central, pos = {}, {}, 0
    for _, e in ipairs(entries) do
        local method = e.method or 0
        local usize = e.usize or #e.data
        local el = e.extra_local or ""
        local lh = "PK\3\4" .. le(20, 2) .. le(flags, 2) .. le(method, 2) .. le(0, 2) .. le(0x21, 2)
            .. le(0, 4) .. le(#e.data, 4) .. le(usize, 4) .. le(#e.name, 2) .. le(#el, 2) .. e.name .. el
        local offset = pos
        body[#body + 1] = lh .. e.data
        pos = pos + #lh + #e.data

        local ec = e.extra_central or ""
        local cs, us, off = #e.data, usize, offset
        if opts.zip64 then
            ec = "\1\0" .. le(24, 2) .. le(usize, 8) .. le(#e.data, 8) .. le(offset, 8) .. ec
            cs, us, off = 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF
        end
        central[#central + 1] = "PK\1\2" .. le(20, 2) .. le(20, 2) .. le(flags, 2) .. le(method, 2)
            .. le(0, 2) .. le(0x21, 2) .. le(0, 4) .. le(cs, 4) .. le(us, 4) .. le(#e.name, 2)
            .. le(#ec, 2) .. le(0, 2) .. le(0, 2) .. le(0, 2) .. le(0, 4) .. le(off, 4) .. e.name .. ec
    end
    local cd = table.concat(central)
    local cd_offset = pos
    local out = { table.concat(body), cd }
    local n = #entries
    local comment = opts.comment or ""
    if opts.zip64 then
        local e64_offset = cd_offset + #cd
        out[#out + 1] = "PK\6\6" .. le(44, 8) .. le(45, 2) .. le(45, 2) .. le(0, 4) .. le(0, 4)
            .. le(n, 8) .. le(n, 8) .. le(#cd, 8) .. le(cd_offset, 8)
        out[#out + 1] = "PK\6\7" .. le(0, 4) .. le(e64_offset, 8) .. le(1, 4)
        out[#out + 1] = "PK\5\6" .. le(0, 2) .. le(0, 2) .. le(0xFFFF, 2) .. le(0xFFFF, 2)
            .. le(0xFFFFFFFF, 4) .. le(0xFFFFFFFF, 4) .. le(#comment, 2) .. comment
    else
        out[#out + 1] = "PK\5\6" .. le(0, 2) .. le(0, 2) .. le(n, 2) .. le(n, 2)
            .. le(#cd, 4) .. le(cd_offset, 4) .. le(#comment, 2) .. comment
    end
    return table.concat(out)
end

-- n bytes that don't repeat in any short pattern (a stand-in for image data).
local function noise(n, seed)
    local t, x = {}, seed or 1
    for i = 1, n do
        x = (x * 69069 + 1) % 4294967296   -- exact in doubles: below 2^49
        t[i] = string.char(math.floor(x / 16777216))
    end
    return table.concat(t)
end

-- Raw deflate of `data` through the system zlib (LuaJIT ffi only), or nil
-- when there is no ffi or zlib. Only the tests deflate; the plugin inflates.
local rawDeflate, zlibDeflate
do
    local ok_ffi, ffi = pcall(require, "ffi")
    local z
    if ok_ffi then
        for _, name in ipairs({ "z", "libz.so.1", "libz.so" }) do
            local ok, lib = pcall(ffi.load, name)
            if ok then z = lib; break end
        end
    end
    if z then
        pcall(ffi.cdef, [[
typedef struct z_stream_s {
    const unsigned char *next_in; unsigned int avail_in; unsigned long total_in;
    unsigned char *next_out; unsigned int avail_out; unsigned long total_out;
    const char *msg; void *state; void *zalloc; void *zfree; void *opaque;
    int data_type; unsigned long adler; unsigned long reserved;
} z_stream;]])
        pcall(ffi.cdef, "const char *zlibVersion(void);")
        pcall(ffi.cdef, "int deflateInit2_(z_stream *strm, int level, int method, int windowBits,"
            .. " int memLevel, int strategy, const char *version, int stream_size);")
        pcall(ffi.cdef, "int deflate(z_stream *strm, int flush);")
        pcall(ffi.cdef, "int deflateEnd(z_stream *strm);")
        rawDeflate = function(data)
            local strm = ffi.new("z_stream")
            assert(z.deflateInit2_(strm, 6, 8, -15, 8, 0, z.zlibVersion(), ffi.sizeof(strm)) == 0)
            local cap = #data + math.floor(#data / 100) + 1024
            local out = ffi.new("unsigned char[?]", cap)
            strm.next_in, strm.avail_in = data, #data
            strm.next_out, strm.avail_out = out, cap
            local rc = z.deflate(strm, 4)   -- Z_FINISH
            local n = tonumber(strm.total_out)
            z.deflateEnd(strm)
            assert(rc == 1, "deflate did not finish: " .. rc)
            return ffi.string(out, n)
        end
        -- The same, zlib-wrapped (windowBits 15), as a PNG's image data is.
        zlibDeflate = function(data, level)
            local strm = ffi.new("z_stream")
            assert(z.deflateInit2_(strm, level or 6, 8, 15, 8, 0, z.zlibVersion(), ffi.sizeof(strm)) == 0)
            local cap = #data + math.floor(#data / 100) + 1024
            local out = ffi.new("unsigned char[?]", cap)
            strm.next_in, strm.avail_in = data, #data
            strm.next_out, strm.avail_out = out, cap
            local rc = z.deflate(strm, 4)   -- Z_FINISH
            local n = tonumber(strm.total_out)
            z.deflateEnd(strm)
            assert(rc == 1, "deflate did not finish: " .. rc)
            return ffi.string(out, n)
        end
    end
end

------------------------------------------------------------------------
-- PNG files for the row-by-row reader (cf_png), built here
------------------------------------------------------------------------

local function be32(n)
    return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
                       math.floor(n / 256) % 256, n % 256)
end

-- CRC-32 as PNG uses it: zlib's when it loads, else table-driven with
-- LuaJIT's bit library, else 0 (plain Lua runs only the header probe, which
-- reads no CRC).
local crc32
do
    local ok_ffi, ffi = pcall(require, "ffi")
    local ok_inf, inf = pcall(require, "cf_inflate")
    local ok_bit, bit = pcall(require, "bit")
    if ok_ffi and ok_inf and inf.available then
        crc32 = function(s) return inf.crc32(0, ffi.cast("const unsigned char *", s), #s) end
    elseif ok_bit then
        local band, bxor, rshift = bit.band, bit.bxor, bit.rshift
        local T = {}
        for i = 0, 255 do
            local c = i
            for _ = 1, 8 do
                if band(c, 1) == 1 then c = bxor(0xEDB88320, rshift(c, 1)) else c = rshift(c, 1) end
            end
            T[i] = c
        end
        crc32 = function(s)
            local c = 0xFFFFFFFF
            for i = 1, #s do c = bxor(T[band(bxor(c, s:byte(i)), 255)], rshift(c, 8)) end
            c = bxor(c, 0xFFFFFFFF)
            if c < 0 then c = c + 4294967296 end
            return c
        end
    else
        crc32 = function() return 0 end
    end
end

local function adler32(s)
    local a, b = 1, 0
    for i = 1, #s do
        a = (a + s:byte(i)) % 65521
        b = (b + a) % 65521
    end
    return b * 65536 + a
end

-- A zlib stream of `data` in stored blocks of at most `block` bytes, with
-- its Adler-32: needs no zlib, and corrupting a byte of it leaves a stream
-- only the checksum can catch.
local function zlibStored(data, block)
    block = math.min(block or 65535, 65535)
    local out = { "\120\1" }
    local i, n = 1, #data
    repeat
        local piece = data:sub(i, i + block - 1)
        i = i + #piece
        out[#out + 1] = string.char(i > n and 1 or 0) .. le(#piece, 2) .. le(65535 - #piece, 2) .. piece
    until i > n
    out[#out + 1] = be32(adler32(data))
    return table.concat(out)
end

local function pngChunk(t, d) return be32(#d) .. t .. d .. be32(crc32(t .. d)) end

local PNG_BPP = { [0] = 1, [2] = 3, [3] = 1, [4] = 2, [6] = 4 }

-- One scanline filtered with type ft (0-4; anything else is written as is,
-- behind that filter byte). cur and prev are byte tables, 1-based.
local function filterRow(ft, cur, prev, bpp)
    local out = { string.char(ft) }
    for i = 1, #cur do
        local x = cur[i]
        local a = i > bpp and cur[i - bpp] or 0
        local b = prev[i] or 0
        local c = i > bpp and prev[i - bpp] or 0
        local v = x
        if ft == 1 then v = x - a
        elseif ft == 2 then v = x - b
        elseif ft == 3 then v = x - math.floor((a + b) / 2)
        elseif ft == 4 then
            local p = a + b - c
            local pa, pb, pc = math.abs(p - a), math.abs(p - b), math.abs(p - c)
            v = x - ((pa <= pb and pa <= pc) and a or (pb <= pc and b or c))
        end
        out[#out + 1] = string.char(v % 256)
    end
    return table.concat(out)
end

-- A PNG as a string. o: w, h, ctype, depth (8), interlace (0); the pixels
-- as o.px(x, y) -> { sample, ... } in the file's layout (one palette index
-- for ctype 3; at depths 1, 2 and 4 packed first pixel high, rows padded
-- to a byte), or o.rows[y + 1] = the unfiltered scanline as a string;
-- o.filter: a type, or function(y) -> type (default 0); o.plte, o.trns:
-- chunk data; o.z(raw) -> zlib stream (default zlibStored); o.idat_size:
-- split the stream into IDAT chunks this big; o.before, o.after: lists of
-- extra chunks (strings) before and after the IDATs; o.iend = false: none.
local function makePng(o)
    local depth = o.depth or 8
    local bpp = depth < 8 and 1 or (PNG_BPP[o.ctype] or 1)
    local filter = o.filter or 0
    local parts, prev = {}, {}
    for y = 0, o.h - 1 do
        local ft = type(filter) == "function" and filter(y) or filter
        local cur
        if o.rows then
            if filter == 0 then
                parts[#parts + 1] = "\0" .. o.rows[y + 1]
            else
                cur = {}
                local row = o.rows[y + 1]
                for i = 1, #row do cur[i] = row:byte(i) end
            end
        else
            cur = {}
            if depth < 8 then
                for i = 1, math.ceil(o.w * depth / 8) do cur[i] = 0 end
                for x = 0, o.w - 1 do
                    local b = x * depth
                    local i = math.floor(b / 8) + 1
                    cur[i] = cur[i] + o.px(x, y)[1] * 2 ^ (8 - depth - b % 8)
                end
            else
                for x = 0, o.w - 1 do
                    for _, v in ipairs(o.px(x, y)) do cur[#cur + 1] = v end
                end
            end
        end
        if cur then
            parts[#parts + 1] = filterRow(ft, cur, prev, bpp)
            prev = cur
        end
    end
    local raw = table.concat(parts)
    local zdata = (o.z or zlibStored)(raw)
    local out = { "\137PNG\r\n\026\n",
        pngChunk("IHDR", be32(o.w) .. be32(o.h) .. string.char(o.depth or 8, o.ctype, 0, 0, o.interlace or 0)) }
    for _, c in ipairs(o.before or {}) do out[#out + 1] = c end
    if o.plte then out[#out + 1] = pngChunk("PLTE", o.plte) end
    if o.trns then out[#out + 1] = pngChunk("tRNS", o.trns) end
    local size = o.idat_size or math.max(#zdata, 1)
    local i = 1
    repeat
        out[#out + 1] = pngChunk("IDAT", zdata:sub(i, i + size - 1))
        i = i + size
    until i > #zdata
    for _, c in ipairs(o.after or {}) do out[#out + 1] = c end
    if o.iend ~= false then out[#out + 1] = pngChunk("IEND", "") end
    return table.concat(out), raw
end

------------------------------------------------------------------------
-- Task 1: zip index parser
------------------------------------------------------------------------
local zipindex = require("cf_zipindex")

test("tail of a small zip gives the directory inline", function()
    local z = makeZip{ {name="a.jpg", data="AAAA"}, {name="b.jpg", data="BB"} }
    local info = assert(zipindex.parseTail(z, #z))
    eq(info.count, 2); eq(#info.cd_bytes, info.cd_size)
    local e = assert(zipindex.parseDirectory(info.cd_bytes, info.count))
    eq(e[1].name, "a.jpg"); eq(e[1].csize, 4); eq(e[1].method, 0); eq(e[1].offset, 0)
    eq(e[2].name, "b.jpg")
end)
test("directory larger than the tail is reported, not parsed", function()
    local names = {}
    for i = 1, 900 do names[i] = {name = ("chapter-%04d/"):format(i) .. ("x"):rep(80) .. ".jpg", data = "A"} end
    local z = makeZip(names)
    local info = assert(zipindex.parseTail(z:sub(-65536), #z))
    eq(info.cd_bytes, nil); eq(info.count, 900)
    assert(zipindex.parseDirectory(z:sub(info.cd_offset + 1, info.cd_offset + info.cd_size), 900))
end)
test("zip64 end record is followed", function()
    local z = makeZip({ {name="a.jpg", data="AAAA"} }, {zip64 = true})
    local info = assert(zipindex.parseTail(z, #z)); eq(info.count, 1)
end)
test("zip64 sizes and offset in a directory record are read", function()
    local z = makeZip({ {name="a.jpg", data="AAAA"}, {name="b.jpg", data="BBBBBB"} }, {zip64 = true})
    local info = assert(zipindex.parseTail(z, #z))
    local e = assert(zipindex.parseDirectory(info.cd_bytes, info.count))
    eq(e[1].csize, 4); eq(e[1].usize, 4); eq(e[1].offset, 0)
    eq(e[2].csize, 6); eq(e[2].offset, 30 + 5 + 4)
end)
test("zip64 end record outside the tail is truncated", function()
    local z = makeZip({ {name="a.jpg", data=("A"):rep(500)} }, {zip64 = true})
    local info, err = zipindex.parseTail(z:sub(-30), #z); eq(info, nil); eq(err, "truncated")
end)
test("data start comes from the local header, not the directory", function()
    local z = makeZip{ {name="a.jpg", data="AAAA", extra_local=("e"):rep(28), extra_central=""} }
    eq(z:sub(zipindex.dataStart(z, 1), zipindex.dataStart(z, 1) + 3), "AAAA")
end)
test("encrypted and odd methods are flagged", function()
    local z = makeZip({ {name="a.jpg", data="AAAA"} }, {encrypted = true})
    local info = zipindex.parseTail(z, #z)
    eq(zipindex.parseDirectory(info.cd_bytes, 1)[1].encrypted, true)
    z = makeZip{ {name="a.jpg", data="AAAA", method=12} }
    info = zipindex.parseTail(z, #z)
    local e = zipindex.parseDirectory(info.cd_bytes, 1)[1]
    eq(e.method, 12); eq(e.encrypted, false)
end)
test("not a zip", function()
    local info, err = zipindex.parseTail(("x"):rep(500), 500); eq(info, nil); eq(err, "not a zip")
end)
test("a trailing zip comment is tolerated", function()
    local z = makeZip({ {name="a.jpg", data="AAAA"} }, {comment = ("c"):rep(300)})
    eq(assert(zipindex.parseTail(z, #z)).count, 1)
end)
test("folder entries are skipped and junk extra fields tolerated", function()
    local z = makeZip{ {name="ch1/", data=""}, {name="ch1/a.jpg", data="AAAA", extra_central=("e"):rep(11)} }
    local info = assert(zipindex.parseTail(z, #z))
    local e = assert(zipindex.parseDirectory(info.cd_bytes, info.count))
    eq(#e, 1); eq(e[1].name, "ch1/a.jpg")
end)
test("a cut-off directory is truncated", function()
    local z = makeZip{ {name="a.jpg", data="AAAA"}, {name="b.jpg", data="BB"} }
    local info = assert(zipindex.parseTail(z, #z))
    local e, err = zipindex.parseDirectory(info.cd_bytes:sub(1, 60), 2); eq(e, nil); eq(err, "truncated")
end)

------------------------------------------------------------------------
-- Task 2: batch planner
------------------------------------------------------------------------
local planner = require("cf_planner")

-- Entries with made-up offsets and sizes: 1000 bytes apart, 900 each.
local function entriesOf(names)
    local out = {}
    for i, name in ipairs(names) do
        out[i] = { name = name, method = 0, encrypted = false, csize = 900, usize = 900, offset = (i - 1) * 1000 }
    end
    return out
end

-- Entries at given offsets: { {name, offset, size}, ... }.
local function entriesAt(list)
    local out = {}
    for i, t in ipairs(list) do
        out[i] = { name = t[1], method = 0, encrypted = false, csize = t[3], usize = t[3], offset = t[2] }
    end
    return out
end

test("natural order", function()
    assert(planner.naturalLess("ch2/9.jpg", "ch10/1.jpg"))
    assert(planner.naturalLess("p2.jpg", "P10.jpg"))
    assert(not planner.naturalLess("b.jpg", "a.jpg"))
end)
test("pages are filtered and ordered by full path", function()
    local p = assert(planner.plan(entriesOf{ "ch10/1.jpg", "ch2/9.JPG", "Thumbs.db", "ComicInfo.xml", "ch2/10.webp" }, 99999, 8*1024*1024, 64*1024*1024))
    eq(p.pages[1].name, "ch2/9.JPG"); eq(p.pages[2].name, "ch2/10.webp"); eq(p.pages[3].name, "ch10/1.jpg")
    eq(#p.pages, 3); eq(p.extras[1].name, "ComicInfo.xml")
    eq(p.pages[1].index, 1); eq(p.pages[3].index, 3)
end)
test("batches follow file offset and stop at the size limit", function()
    -- three 3 MB entries stored in the order c, a, b
    local p = assert(planner.plan(entriesAt{ {"c.jpg", 0, 3e6}, {"a.jpg", 3e6+100, 3e6}, {"b.jpg", 6e6+200, 3e6} }, 9e6+300, 8*1024*1024, 64*1024*1024))
    eq(#p.batches, 2); eq(p.batches[1].first, 0); eq(p.batches[1].entries[1].name, "c.jpg")
    eq(p.batches[2].last, 9e6+299)
    eq(p.pages[1].name, "a.jpg")
end)
test("an oversized entry is its own batch and passed through", function()
    local p = assert(planner.plan(entriesAt{ {"a.jpg", 0, 70e6}, {"b.jpg", 70e6+50, 1000} }, 70e6+2000, 8*1024*1024, 64*1024*1024))
    eq(#p.batches, 2); eq(p.batches[1].entries[1].passthrough, true)
end)
test("no pages", function()
    local p, err = planner.plan(entriesOf{ "readme.txt" }, 500, 8*1024*1024, 64*1024*1024); eq(p, nil); eq(err, "no pages")
end)
test("an encrypted page is unsupported", function()
    local e = entriesOf{ "a.jpg" }; e[1].encrypted = true
    local p, err = planner.plan(e, 500, 8*1024*1024, 64*1024*1024); eq(p, nil); eq(err, "unsupported")
end)
test("a page with an odd compression method is unsupported", function()
    local e = entriesOf{ "a.jpg" }; e[1].method = 12
    local p, err = planner.plan(e, 500, 8*1024*1024, 64*1024*1024); eq(p, nil); eq(err, "unsupported")
end)
test("a skipped entry in a small gap rides along, a big gap ends the batch", function()
    -- a, (skipped 100 KB readme), b, then a 1 MB hole, then c
    local p = assert(planner.plan(entriesAt{ {"a.jpg", 0, 1000}, {"readme.txt", 1100, 100e3}, {"b.jpg", 101200, 1000}, {"junk.bin", 102300, 1e6}, {"c.jpg", 1102400, 1000} }, 1103500, 8*1024*1024, 64*1024*1024))
    eq(#p.batches, 2); eq(#p.batches[1].entries, 2); eq(p.batches[1].last, 102299)
    eq(p.batches[2].first, 1102400); eq(p.batches[2].last, 1103499)
end)
test("every page and extra is in exactly one batch, with its end offset", function()
    local p = assert(planner.plan(entriesAt{ {"b.jpg", 500, 100}, {"ComicInfo.xml", 0, 400}, {"a.jpg", 1000, 100} }, 2000, 8*1024*1024, 64*1024*1024))
    local seen = 0
    for _, b in ipairs(p.batches) do seen = seen + #b.entries end
    eq(seen, 3)
    eq(p.extras[1].end_offset, 499); eq(p.pages[1].name, "a.jpg"); eq(p.pages[1].end_offset, 1999)
end)
test("mac resource fork entries are not pages", function()
    local p = assert(planner.plan(entriesOf{ "a.jpg", "__MACOSX/._a.jpg", "ch1/._b.jpg", "b.jpg" }, 99999, 8*1024*1024, 64*1024*1024))
    eq(#p.pages, 2)
end)
-- Crafted files (2026-12-10): a batch's range runs to the next entry's
-- header, so a small entry with a huge gap after it must not make a huge
-- in-memory fetch.
local MB = 1024 * 1024
test("a small entry with a huge gap after it is not fetched past its own data", function()
    local p = assert(planner.plan(entriesAt{ {"a.jpg", 0, 1000}, {"b.jpg", 500 * MB, 1000} }, 500 * MB + 2000, 2 * MB, 8 * MB))
    eq(#p.batches, 2)
    for _, b in ipairs(p.batches) do
        assert(b.last - b.first + 1 <= 8 * MB, "a batch of " .. (b.last - b.first + 1) .. " bytes")
        assert(b.last - b.first + 1 <= 1000 + planner.ENTRY_SLACK, "fetched past the entry")
    end
    eq(p.batches[1].entries[1].passthrough, nil, "still converted, in memory")
    -- an entry near MAX_ENTRY with a gap: one entry's worth, not the gap
    p = assert(planner.plan(entriesAt{ {"a.jpg", 0, 7 * MB}, {"b.jpg", 300 * MB, 1000} }, 300 * MB + 2000, 2 * MB, 8 * MB))
    eq(p.batches[1].last, 7 * MB + planner.ENTRY_SLACK - 1)
    -- small entries with gaps just under the join limit still stay within the batch limit
    local list = {}
    for i = 1, 20 do list[i] = { i .. ".jpg", (i - 1) * 300000, 1000 } end
    p = assert(planner.plan(entriesAt(list), 20 * 300000, 2 * MB, 8 * MB))
    for _, b in ipairs(p.batches) do assert(b.last - b.first + 1 <= 2 * MB, "a batch of " .. (b.last - b.first + 1)) end
end)
test("legitimate gaps (local headers, extra fields, data descriptors) plan exactly as before", function()
    -- each entry followed by its next one's header: 30 + name + 16-byte descriptor,
    -- and one with the largest local header the format allows
    local list, off = {}, 0
    for i = 1, 6 do
        list[i] = { i .. ".jpg", off, 1500 * i }
        off = off + 1500 * i + 30 + 5 + 16
    end
    list[7] = { "7.jpg", off, 1000 }
    off = off + 1000 + planner.ENTRY_SLACK
    list[8] = { "8.jpg", off, 1000 }
    local cd = off + 1000 + 24
    local p = assert(planner.plan(entriesAt(list), cd, 2 * MB, 8 * MB))
    for i, e in ipairs(p.pages) do
        eq(e.end_offset, (list[i + 1] and list[i + 1][2] or cd) - 1, "end offset of " .. e.name)
    end
    eq(#p.batches, 1); eq(p.batches[1].first, 0); eq(p.batches[1].last, cd - 1)
end)
test("a deflated entry that inflates past the in-memory limit is streamed; a stored one is not", function()
    local e = entriesAt{ {"a.jpg", 0, 1000}, {"b.jpg", 2000, 1000}, {"c.jpg", 4000, 1000} }
    e[1].method, e[1].usize = 8, 16 * MB + 1   -- claims more than the limit
    e[2].method, e[2].usize = 8, 16 * MB       -- at the limit: in memory, as before
    e[3].usize = 1e12                          -- stored: usize is never allocated
    local p = assert(planner.plan(e, 6000, 2 * MB, 8 * MB, 16 * MB))
    eq(p.pages[1].passthrough, true); eq(p.pages[2].passthrough, nil); eq(p.pages[3].passthrough, nil)
    eq(#p.batches, 2); eq(#p.batches[1].entries, 1); eq(#p.batches[2].entries, 2)
    -- no limit given: as before
    e = entriesAt{ {"a.jpg", 0, 1000} }; e[1].method, e[1].usize = 8, 1e12
    p = assert(planner.plan(e, 2000, 2 * MB, 8 * MB))
    eq(p.pages[1].passthrough, nil)
end)

------------------------------------------------------------------------
-- Task 3: sizing
------------------------------------------------------------------------
local sizing = require("cf_sizing")

test("box is portrait and scaled", function()
    local w, h = sizing.box(1648, 1236, 1.5); eq(w, 1854); eq(h, 2472)
end)
test("a tall page fits the box and keeps its shape", function()
    local o = sizing.outputs(3000, 4500, {split=false}, 1236, 1648)
    eq(#o, 1); eq(o[1].out_w, 1098); eq(o[1].out_h, 1648)
end)
test("a wide page is fitted to the box turned sideways", function()
    local o = sizing.outputs(4000, 3000, {split=false}, 1236, 1648)
    eq(o[1].out_w, 1648); eq(o[1].out_h, 1236)
end)
test("a split wide page gives two halves in reading order", function()
    local o = sizing.outputs(4000, 3000, {split=true, direction="rtl"}, 1236, 1648)
    eq(#o, 2); eq(o[1].x, 2000); eq(o[2].x, 0); eq(o[1].w, 2000); eq(o[1].out_h, 1648)
end)
test("a split left to right starts with the left half; a tall page is not split", function()
    local o = sizing.outputs(4001, 3000, {split=true, direction="ltr"}, 1236, 1648)
    eq(#o, 2); eq(o[1].x, 0); eq(o[1].w, 2000); eq(o[2].x, 2000); eq(o[2].w, 2001)
    eq(#sizing.outputs(3000, 4500, {split=true, direction="ltr"}, 1236, 1648), 1)
end)
test("never upscale", function()
    local o = sizing.outputs(600, 800, {split=false}, 1236, 1648); eq(o[1].out_w, 600); eq(o[1].out_h, 800)
end)
test("jpeg decode scale", function()
    eq(sizing.jpegDenom(3000, 4500, 1098, 1648), 2)
    eq(sizing.jpegDenom(1200, 1700, 1098, 1648), 1)
    eq(sizing.jpegDenom(9000, 13500, 1098, 1648), 8)
end)
test("box factor: the largest whole block size that never upscales an output", function()
    -- The device's 40 MB spread, 6900 x 4912, on the Paperwhite 5 box
    local one = sizing.outputs(6900, 4912, { split = false }, 1236, 1648)
    eq(one[1].out_w, 1648); eq(one[1].out_h, 1173); eq(sizing.boxFactor(one), 4)
    local two = sizing.outputs(6900, 4912, { split = true, direction = "rtl" }, 1236, 1648)
    eq(two[1].out_w, 1157); eq(two[1].out_h, 1648); eq(sizing.boxFactor(two), 2)
    -- each output, split halves included, keeps at least its size after reduction
    for _, case in ipairs({ { 6900, 4912, true }, { 6901, 4913, true }, { 3001, 4500, false }, { 2000, 1500, true },
                            { 9000, 13500, false }, { 1, 1, false }, { 1237, 1649, false } }) do
        local outs = sizing.outputs(case[1], case[2], { split = case[3] }, 1236, 1648)
        local k = sizing.boxFactor(outs)
        for _, p in ipairs(outs) do
            -- emit's crop of the reduced page: rounded outward
            local cw = math.min(math.ceil(case[1] / k), math.ceil((p.x + p.w) / k)) - math.floor(p.x / k)
            local ch = math.ceil(p.h / k)
            assert(cw >= p.out_w and ch >= p.out_h, ("k %d upscales %dx%d"):format(k, case[1], case[2]))
        end
        local bigger = true
        for _, p in ipairs(outs) do
            if math.ceil(p.w / (k + 1)) < p.out_w or math.ceil(p.h / (k + 1)) < p.out_h then bigger = false end
        end
        eq(bigger and k < math.max(case[1], case[2]), false, "k + 1 would do too")
    end
    eq(sizing.boxFactor(sizing.outputs(600, 800, { split = false }, 1236, 1648)), 1, "already fits")
end)
test("copy rule", function()
    local small = sizing.outputs(600, 800, {split=false}, 1236, 1648)
    eq(sizing.canCopy("jpeg", false, small, 600, 800, true), true)
    eq(sizing.canCopy("jpeg", true,  small, 600, 800, true), false)   -- colour page, grayscale on
    eq(sizing.canCopy("jpeg", true,  small, 600, 800, false), true)
    eq(sizing.canCopy("png",  false, small, 600, 800, true), false)   -- always re-encoded
    eq(sizing.canCopy("jpeg", false, sizing.outputs(3000, 4500, {split=false}, 1236, 1648), 3000, 4500, true), false)
end)
test("estimate grows with quality and colour", function()
    assert(sizing.estimateBytes(100, 1236, 1648, 95, true) > sizing.estimateBytes(100, 1236, 1648, 70, true))
    assert(sizing.estimateBytes(100, 1236, 1648, 85, false) > sizing.estimateBytes(100, 1236, 1648, 85, true))
end)
test("defaults", function()
    eq(sizing.DEFAULTS.size, 1); eq(sizing.DEFAULTS.grayscale, nil); eq(sizing.DEFAULTS.quality, 85)
    eq(sizing.DEFAULTS.split, false); eq(sizing.DEFAULTS.direction, "ltr")
end)

------------------------------------------------------------------------
-- Task 6: state, resume rules and ComicInfo
------------------------------------------------------------------------
local state = require("cf_state")

test("state round trip", function()
    local st = state.new("https://h/opds/download/5/cbz/", 1000, '"e1"', sizing.DEFAULTS, 3)
    state.markDone(st, 1, 1); state.markDone(st, 2, 2); state.addFailure(st, 3)
    local back = assert(state.parse(state.serialize(st)))
    eq(state.isDone(back, 2), true); eq(state.isDone(back, 3), false); eq(#back.failures, 1)
end)
test("state round trip keeps every field", function()
    local st = state.new("https://h/a?x=\"1\"\n", 5e9, '"e\\1"', {size=1.5, grayscale=false, quality=70, split=true, direction="rtl"}, 40)
    state.markDone(st, 12, 2)
    local back = assert(state.parse(state.serialize(st)))
    eq(back.url, "https://h/a?x=\"1\"\n"); eq(back.total_size, 5e9); eq(back.etag, '"e\\1"'); eq(back.page_count, 40)
    eq(back.settings.size, 1.5); eq(back.settings.grayscale, false); eq(back.settings.direction, "rtl")
    eq(back.done[12], 2); eq(state.isDone(back, 11), false)
end)
test("parse refuses code", function()
    eq(state.parse("os.remove('x') return {}"), nil)
    eq(state.parse("return {url = io.open('x'), total_size = 1, settings = {}, done = {}, failures = {}, page_count = 1}"), nil)
    eq(state.parse("return 5"), nil)
    eq(state.parse(nil), nil)
    eq(state.parse("\27Lua"), nil)
end)
test("resume rules", function()
    local st = state.new("https://h/a", 1000, '"e1"', {size=1, quality=85}, 3)
    eq(state.canResume(st, "https://h/a", 1000, '"e1"', {size=1, quality=85}), true)
    local ok, why = state.canResume(st, "https://h/a", 1001, '"e1"', {size=1, quality=85}); eq(ok, false); eq(why, "The comic changed on the server.")
    ok, why = state.canResume(st, "https://h/a", 1000, '"e2"', {size=1, quality=85}); eq(ok, false)
    ok, why = state.canResume(st, "https://h/a", 1000, '"e1"', {size=2, quality=85}); eq(why, "The settings are different.")
end)
test("a missing etag on both sides still resumes on size", function()
    local st = state.new("https://h/a", 1000, nil, {size=1}, 3)
    eq(state.canResume(st, "https://h/a", 1000, nil, {size=1}), true)
end)
test("page file names sort in reading order", function()
    eq(state.pageFileName(7), "0007.jpg"); eq(state.pageFileName(7, 1), "0007a.jpg"); eq(state.pageFileName(7, 2), "0007b.jpg")
end)
test("comic info escapes and omits", function()
    local x = state.comicInfoXml("Tom & Jerry <1>", {"A", "B"}, nil, nil)
    assert(x:find("<Title>Tom &amp; Jerry &lt;1&gt;</Title>", 1, true)); assert(x:find("<Writer>A, B</Writer>", 1, true)); assert(not x:find("<Series>", 1, true))
end)
test("comic info has series and number when given, quotes escaped", function()
    local x = state.comicInfoXml("Say \"hi\"", nil, "Saga", 3)
    assert(x:find("<Title>Say &quot;hi&quot;</Title>", 1, true)); assert(x:find("<Series>Saga</Series>", 1, true))
    assert(x:find("<Number>3</Number>", 1, true)); assert(not x:find("<Writer>", 1, true))
end)
test("url for log drops the query and login", function()
    eq(state.urlForLog("https://user:pw@h/opds/download/5/cbz/?token=abc"), "https://h/opds/download/5/cbz/")
    eq(state.urlForLog("http://h:8083/a#frag"), "http://h:8083/a")
end)

------------------------------------------------------------------------
-- Task 4: raw inflate (needs LuaJIT ffi and a system zlib)
------------------------------------------------------------------------
do
    local has_ffi = pcall(require, "ffi")
    local inflate = has_ffi and require("cf_inflate")
    local STREAM_TESTS = {
        "chunked inflate equals one-shot inflate, whatever the chunk boundaries",
        "chunked inflate of corrupt, cut-off, too-long and trailing input fails",
        "chunked inflate of a huge run of zeros stays in pieces of OUT_CHUNK",
        "raw inflate refuses a claimed size over MAX_RAW before allocating",
        "raw inflate at MAX_RAW still works",
    }
    if not has_ffi then
        skip("raw inflate round trip", "no ffi (plain Lua)")
        skip("raw inflate of repeated data and size checks", "no ffi (plain Lua)")
        for _, n in ipairs(STREAM_TESTS) do skip(n, "no ffi (plain Lua)") end
    elseif not inflate.available or not rawDeflate then
        skip("raw inflate round trip", "zlib will not load: " .. tostring(inflate.load_error))
        skip("raw inflate of repeated data and size checks", "zlib will not load")
        for _, n in ipairs(STREAM_TESTS) do skip(n, "zlib will not load") end
    else
        -- Feeds `raw` in chunks of `size` bytes; returns the output (or nil,
        -- err), the number of pieces and the largest piece.
        local function streamed(raw, usize, size)
            local inf = assert(inflate.stream(usize))
            local out, pieces, biggest = {}, 0, 0
            local function sink(p)
                pieces = pieces + 1
                biggest = math.max(biggest, #p)
                out[#out + 1] = p
                return true
            end
            local ok, err = true, nil
            for i = 1, #raw, size do
                ok, err = inf:feed(raw:sub(i, i + size - 1), sink)
                if not ok then break end
            end
            if ok then ok, err = inf:finish() end
            inf:close(); inf:close()   -- twice is harmless
            if not ok then return nil, err end
            return table.concat(out), pieces, biggest
        end

        test(STREAM_TESTS[1], function()
            local plain = noise(300000, 7) .. ("comic page "):rep(40000) .. noise(150000, 9)
            local raw = rawDeflate(plain)
            eq(assert(inflate.raw(raw, #plain)) == plain, true, "one-shot")
            for _, size in ipairs({ 3, 4093, 65536, #raw }) do
                local out, pieces, biggest = streamed(raw, #plain, size)
                assert(out, "chunks of " .. size .. ": " .. tostring(pieces))
                eq(#out, #plain, "length, chunks of " .. size)
                eq(out == plain, true, "bytes, chunks of " .. size)
                assert(biggest <= inflate.OUT_CHUNK, "piece of " .. biggest)
            end
            -- one byte at a time, on a smaller page
            local small = noise(20000, 3) .. ("ab"):rep(5000)
            local out = assert(streamed(rawDeflate(small), #small, 1))
            eq(out == small, true, "one byte at a time")
            -- an empty piece changes nothing
            local inf = assert(inflate.stream(#small))
            assert(inf:feed("", function() error("no output expected") end))
            inf:close()
            eq(inf:feed("x", function() return true end), nil, "feed after close")
        end)

        test(STREAM_TESTS[2], function()
            -- Text, so the stream is Huffman-coded throughout (a stored block
            -- of noise would take any bytes: raw deflate has no checksum).
            local lines = {}
            for i = 1, 20000 do lines[i] = ("panel %d, balloon %d\n"):format(i, i * 7 % 13) end
            local plain = table.concat(lines)
            local raw = rawDeflate(plain)
            -- corrupt: bytes overwritten mid-stream
            local mid = math.floor(#raw / 2)
            local bad = raw:sub(1, mid) .. ("\255"):rep(64) .. raw:sub(mid + 65)
            eq((inflate.raw(bad, #plain)), nil, "one-shot refuses it too")
            local out, err = streamed(bad, #plain, 5000)
            eq(out, nil, "corrupt"); assert(type(err) == "string" and err ~= "", tostring(err))
            -- cut off: every byte that came is fine, but the end never comes
            out, err = streamed(raw:sub(1, #raw - 100), #plain, 5000)
            eq(out, nil, "cut off"); assert(err:find("cut off", 1, true), err)
            -- more output than usize
            out, err = streamed(raw, #plain - 1, 5000)
            eq(out, nil, "too long"); assert(err:find("more than", 1, true), err)
            -- ends short of usize
            out, err = streamed(raw, #plain + 1, 5000)
            eq(out, nil, "too short"); assert(err:find("expected", 1, true), err)
            -- bytes after the end of the stream
            out, err = streamed(raw .. "junk", #plain, 5000)
            eq(out, nil, "trailing"); assert(err:find("after the end", 1, true), err)
            -- a sink that fails stops the feed with its error
            local inf = assert(inflate.stream(#plain))
            local ok, ferr = inf:feed(raw, function() return nil, "disk full" end)
            eq(ok, nil); eq(ferr, "disk full"); inf:close()
            -- garbage from the first byte
            out, err = streamed(("\255"):rep(100), 10, 7)
            eq(out, nil, "garbage")
        end)

        test(STREAM_TESTS[3], function()
            local usize = 20 * 1024 * 1024
            local raw = rawDeflate(("\0"):rep(usize))
            assert(#raw < 100000, "compressed to " .. #raw)
            local inf = assert(inflate.stream(usize))
            local total, biggest, pieces = 0, 0, 0
            assert(inf:feed(raw, function(p)
                total, pieces = total + #p, pieces + 1
                biggest = math.max(biggest, #p)
                return true
            end))
            assert(inf:finish()); inf:close()
            eq(total, usize); eq(biggest, inflate.OUT_CHUNK)
            assert(pieces >= usize / inflate.OUT_CHUNK, "pieces " .. pieces)
        end)

        test("raw inflate round trip", function()
            -- raw deflate of "Hello, Hello" (python zlib.compressobj(wbits=-15))
            local raw = "\243\72\205\201\201\215\81\240\0\81\0"
            eq(assert(inflate.raw(raw, 12)), "Hello, Hello")
            local out, err = inflate.raw("garbage", 12); eq(out, nil); assert(err)
        end)
        test("raw inflate of repeated data and size checks", function()
            -- raw deflate of ("abc"):rep(1000)
            local raw = "\237\194\65\17\0\0\12\2\160\172\106\255\14\171\177\7\28\233\162\170\170\254\126"
            eq(assert(inflate.raw(raw, 3000)), ("abc"):rep(1000))
            local out, err = inflate.raw(raw, 2999); eq(out, nil); assert(err)  -- output buffer too small
            out, err = inflate.raw(raw, 3001); eq(out, nil); assert(err)         -- stream ended short of usize
            out, err = inflate.raw(raw:sub(1, 10), 3000); eq(out, nil); assert(err) -- cut off
        end)
        test("raw inflate refuses a claimed size over MAX_RAW before allocating", function()
            eq(inflate.MAX_RAW, 16 * 1024 * 1024)
            local raw = "\243\72\205\201\201\215\81\240\0\81\0"
            -- a terabyte would fail (or worse) if it were allocated
            for _, usize in ipairs{ inflate.MAX_RAW + 1, 2 ^ 40, 2 ^ 53 } do
                local out, err = inflate.raw(raw, usize)
                eq(out, nil); assert(tostring(err):find("too large", 1, true), tostring(err))
            end
        end)
        test("raw inflate at MAX_RAW still works", function()
            local plain = ("\0"):rep(inflate.MAX_RAW)
            local out = assert(inflate.raw(assert(rawDeflate(plain)), inflate.MAX_RAW))
            eq(#out, inflate.MAX_RAW); eq(out == plain, true)
        end)
    end
end

------------------------------------------------------------------------
-- Task 7: range fetch, one attempt per call (socket.http and ltn12 stubbed)
------------------------------------------------------------------------
do
    local stub_queue, stub_requests = {}, {}
    package.loaded["socket.http"] = nil
    package.preload["socket.http"] = function()
        return {
            request = function(req)
                stub_requests[#stub_requests + 1] = req
                local r = table.remove(stub_queue, 1)
                assert(r, "unexpected request")
                if r[1] == nil then return nil, r[2] end
                if req.sink and r[3] ~= "" then req.sink(r[3]) end
                return 1, r[1], r[2] or {}, "status"
            end,
        }
    end
    package.loaded["ltn12"] = nil
    package.preload["ltn12"] = function()
        return { sink = { table = function(t)
            return function(chunk) if chunk then t[#t + 1] = chunk end return 1 end
        end } }
    end
    local fetch = require("cf_fetch")

    local function stubHttp(responses)
        stub_queue, stub_requests = responses, {}
    end
    local function lastRequest() return stub_requests[#stub_requests] end
    local function requestCount() return #stub_requests end
    local R206 = {206, {["content-range"] = "bytes 0-99/5000"}, ("x"):rep(100)}

    test("fetch never sleeps and has no blocking retry loop", function()
        eq(fetch.sleep, nil); eq(fetch.range, nil); eq(type(fetch.attempt), "function")
    end)
    test("a 206 returns the body and total", function()
        stubHttp{ {206, {["content-range"] = "bytes 0-99/5000", etag = '"e1"'}, ("x"):rep(100)} }
        local body, meta = assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        eq(#body, 100); eq(meta.total, 5000); eq(meta.etag, '"e1"')
        eq(lastRequest().headers["Range"], "bytes=0-99"); eq(lastRequest().headers["Accept-Encoding"], "identity")
    end)
    test("last-modified is returned and the login is passed to socket.http", function()
        stubHttp{ {206, {["content-range"] = "bytes 0-99/5000", ["last-modified"] = "Tue, 01 Jan 2030 00:00:00 GMT"}, ("x"):rep(100)} }
        local user, pass = string.rep("u", 3), string.rep("p", 3)
        local _, meta = assert(fetch.attempt("https://h/a", 0, 99, user, pass))
        eq(meta.last_modified, "Tue, 01 Jan 2030 00:00:00 GMT")
        eq(lastRequest().user, user); eq(lastRequest().password, pass)
        eq(lastRequest().headers["Authorization"], nil)
    end)
    test("a suffix range", function()
        stubHttp{ {206, {["content-range"] = "bytes 4000-4999/5000"}, ("x"):rep(1000)} }
        assert(fetch.attempt("https://h/a", nil, 1000, "u", "p")); eq(lastRequest().headers["Range"], "bytes=-1000")
    end)
    test("a 200 is norange, final", function()
        stubHttp{ {200, {}, "whole file"} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(b, nil); eq(err, "norange"); eq(retry, nil)
    end)
    test("a network failure is one request, classed as retryable", function()
        stubHttp{ {nil, "timeout"} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p")
        eq(b, nil); eq(err, "network: timeout"); eq(retry.kind, "network"); eq(requestCount(), 1)
    end)
    test("a redirect to another host is refused, final", function()
        stubHttp{ {302, {location = "https://evil.example/a"}, ""} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "redirect"); eq(retry, nil)
    end)
    test("a redirect on the same host is followed", function()
        stubHttp{ {302, {location = "/b"}, ""}, R206 }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); eq(lastRequest().url, "https://h/b")
    end)
    test("a redirect that changes the scheme is refused, final, and the login never goes in clear", function()
        stubHttp{ {302, {location = "http://h/b"}, ""}, R206 }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p")
        eq(b, nil); eq(err, "redirect"); eq(retry, nil); eq(requestCount(), 1)
        stubHttp{ {301, {location = "http://H/a"}, ""}, R206 }
        b, err = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "redirect"); eq(requestCount(), 1)
        stubHttp{ {302, {location = "https://h/b"}, ""}, R206 }
        b, err = fetch.attempt("http://h/a", 0, 99, "u", "p"); eq(err, "redirect"); eq(requestCount(), 1)
    end)
    test("an absolute redirect on the same scheme and host is followed", function()
        stubHttp{ {302, {location = "https://h/b"}, ""}, R206 }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); eq(lastRequest().url, "https://h/b")
        eq(requestCount(), 2); eq(lastRequest().user, "u")
        stubHttp{ {302, {location = "HTTPS://H/c"}, ""}, R206 }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); eq(lastRequest().url, "HTTPS://H/c")
    end)
    test("a short body is a retryable network error", function()
        stubHttp{ {206, {["content-range"] = "bytes 0-99/5000"}, ("x"):rep(40)} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p")
        eq(b, nil); eq(err, "network: short body"); eq(retry.kind, "network"); eq(requestCount(), 1)
    end)
    test("a 429 is rate limited, with Retry-After when given", function()
        stubHttp{ {429, {["retry-after"] = "7"}, ""} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p")
        eq(b, nil); eq(err, "network: rate limited"); eq(retry.kind, "ratelimit"); eq(retry.after, 7); eq(requestCount(), 1)
        stubHttp{ {429, {}, ""} }
        b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(retry.kind, "ratelimit"); eq(retry.after, nil)
        stubHttp{ {429, {["retry-after"] = "Wed, 21 Oct 2015 07:28:00 GMT"}, ""} }
        b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(retry.after, nil)
    end)
    test("a 401 is auth, final", function()
        stubHttp{ {401, {}, ""} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "auth"); eq(retry, nil); eq(requestCount(), 1)
    end)
    test("a 403 or an html body is blocked, final", function()
        stubHttp{ {403, {}, "<html>"} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "blocked"); eq(retry, nil); eq(requestCount(), 1)
        stubHttp{ {206, {["content-range"] = "bytes 0-99/5000"}, "<!DOCTYPE html>" .. ("x"):rep(85)} }
        b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "blocked"); eq(retry, nil)
    end)
    test("if-range is sent and a 200 means changed, final", function()
        stubHttp{ {200, {}, "whole file"} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p", '"e1"'); eq(err, "changed"); eq(retry, nil)
        eq(lastRequest().headers["If-Range"], '"e1"')
    end)
    test("a body longer than the range asked for is dropped: norange, changed or blocked", function()
        local huge = ("x"):rep(100 + fetch.BODY_SLACK + 1)
        stubHttp{ {200, {}, huge} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(b, nil); eq(err, "norange"); eq(retry, nil)
        stubHttp{ {206, {["content-range"] = "bytes 0-99/5000"}, huge} }
        b, err = fetch.attempt("https://h/a", 0, 99, "u", "p", '"e1"'); eq(err, "changed")
        stubHttp{ {200, {}, "<" .. huge} }
        b, err = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "blocked")
        -- a suffix range is bounded by its length too
        stubHttp{ {200, {}, ("x"):rep(1000 + fetch.BODY_SLACK + 1)} }
        b, err = fetch.attempt("https://h/a", nil, 1000, "u", "p"); eq(err, "norange")
        -- up to the slack is still read (an error page, say)
        stubHttp{ {503, {}, ("x"):rep(100 + fetch.BODY_SLACK)} }
        b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "network: http 503"); eq(retry.kind, "network")
    end)
    test("a 5xx is retryable, a 404 is final", function()
        stubHttp{ {503, {}, ""} }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "network: http 503"); eq(retry.kind, "network")
        stubHttp{ {404, {}, ""} }
        b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p"); eq(err, "network: http 404"); eq(retry, nil)
    end)
end

------------------------------------------------------------------------
-- One kept connection (2026-12-10): socket.http faked as LuaSocket 3.1
-- uses `create` (create(), settimeout(TIMEOUT), connect, send, receive,
-- close), with a scheme table whose sockets count what is done to them.
------------------------------------------------------------------------
do
    local fetch = require("cf_fetch")
    local http = package.loaded["socket.http"]
    local saved_request, saved_schemes = http.request, http.schemes
    local net
    local function reset()
        fetch._reset()
        net = { socks = {}, queue = {}, reqs = {}, now = 1000 }
        fetch.clock = function() return net.now end
    end
    local function fakeSock(scheme)
        local s = { scheme = scheme, connects = 0, closes = 0, sends = 0, timeouts = {} }
        function s:connect(host, port) self.connects = self.connects + 1; self.host, self.port = host, port; return 1 end
        function s:settimeout(t) self.timeouts[#self.timeouts + 1] = t; return 1 end
        function s:send(x) self.sends = self.sends + 1; net.on = self; return #x end
        function s:close() self.closes = self.closes + 1; return 1 end
        net.socks[#net.socks + 1] = s
        return s
    end
    local function install()
        http.schemes = {
            http = { port = 80, create = function() return function() return fakeSock("http") end end },
            https = { port = 443, create = function(t) net.params = t; return function() return fakeSock("https") end end },
        }
        http.TIMEOUT = 15
        -- What LuaSocket 3.1's trequest does with the socket, in order. A
        -- queue entry: { code, headers, body, status = , err = , partial = }.
        http.request = function(req)
            local scheme, host, port = req.url:match("^(%a+)://([^/:]+):?(%d*)")
            local c = req.create and req.create() or fakeSock("own")
            c:settimeout(http.TIMEOUT)
            c:connect(host, tonumber(port) or (scheme == "https" and 443 or 80))
            c:send("GET")
            net.reqs[#net.reqs + 1] = { req = req, on = net.on }
            local r = table.remove(net.queue, 1)
            assert(r, "unexpected request")
            if r.err then
                if r.partial then req.sink(r.partial) end
                c:close()
                return nil, r.err
            end
            if r[3] and r[3] ~= "" then
                local ok, serr = req.sink(r[3])
                if not ok then c:close(); return nil, serr end
            end
            c:close()
            return 1, r[1], r[2] or {}, r.status == nil and ("HTTP/1.1 " .. r[1] .. " X") or r.status or nil
        end
    end
    local function uninstall()
        fetch.close(); fetch._reset()
        http.request, http.schemes = saved_request, saved_schemes
    end
    local function ok206(a, b, total, extra)
        local n = b - a + 1
        local h = { ["content-range"] = "bytes " .. a .. "-" .. b .. "/" .. (total or 5000), ["content-length"] = tostring(n) }
        for k, v in pairs(extra or {}) do h[k] = v end
        return { 206, h, ("x"):rep(n) }
    end
    local function queue(list) for _, r in ipairs(list) do net.queue[#net.queue + 1] = r end end
    local function run(name, fn)
        test(name, function()
            reset(); install()
            local ok, err = pcall(fn)
            uninstall()
            if not ok then error(err, 0) end
        end)
    end

    run("keep-alive: a second request to the same host reuses the connection", function()
        queue{ ok206(0, 99), ok206(100, 199) }
        local c0 = fetch.connections()
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        local body = assert(fetch.attempt("https://h/a", 100, 199, "u", "p"))
        eq(#body, 100)
        eq(#net.socks, 1, "one socket made"); eq(net.socks[1].connects, 1, "one connect")
        eq(net.socks[1].sends, 2, "two requests on it"); eq(net.socks[1].closes, 0, "kept open")
        eq(fetch.connections() - c0, 1, "one connection counted")
        eq(#net.socks[1].timeouts, 2, "the block timeout reaches the socket on every request")
        eq(net.reqs[2].req.headers["Connection"], "keep-alive, TE")
        eq(net.reqs[2].req.headers["Range"], "bytes=100-199")
        eq(net.reqs[2].req.user, "u")
        eq(net.params.password, nil, "the login never goes into LuaSec's params")
        eq(fetch.reuseStatus("https://h/a"), true)
        fetch.close()
        eq(net.socks[1].closes, 1, "close() really closes")
    end)

    run("keep-alive: a stale kept connection is retried once, quietly, on a new one", function()
        for _, bad in ipairs{ { err = "closed" }, { err = "connection reset by peer" }, { 408, {}, "" },
                              { 200, {}, "garbage", status = false } } do
            reset()
            queue{ ok206(0, 99), bad, ok206(100, 199) }
            assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
            local q0 = fetch.quietRetries()
            local body, meta = fetch.attempt("https://h/a", 100, 199, "u", "p")
            eq(#body, 100, tostring(bad.err or bad[1])); eq(meta.total, 5000)
            eq(#net.socks, 2, "a new socket"); eq(net.socks[1].closes, 1, "the stale one closed")
            eq(net.socks[2].connects, 1); eq(net.reqs[3].on, net.socks[2])
            eq(fetch.quietRetries() - q0, 1)
            eq(#net.queue, 0)
        end
    end)

    run("keep-alive: a failure on a new connection is reported as before", function()
        queue{ { err = "closed" } }
        local b, err, retry = fetch.attempt("https://h/a", 0, 99, "u", "p")
        eq(b, nil); eq(err, "network: closed"); eq(retry.kind, "network"); eq(#net.reqs, 1)
        eq(net.socks[1].closes, 1, "closed")
        -- a timeout on a kept connection is a slow server: reported, not sent
        -- again (LuaSec's timeout is "wantread")
        for _, t in ipairs{ "timeout", "wantread" } do
            reset()
            queue{ ok206(0, 99), { err = t }, ok206(0, 99) }
            assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
            b, err, retry = fetch.attempt("https://h/a", 100, 199, "u", "p")
            eq(err, "network: " .. t); eq(retry.kind, "network"); eq(#net.reqs, 2)
            eq(net.socks[1].closes, 1, "dropped")
            assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); eq(net.reqs[3].on, net.socks[2], "cf_job's next attempt is new")
        end
        -- the stale retry itself failing is reported too, and only once retried
        reset()
        queue{ ok206(0, 99), { err = "closed" }, { err = "timeout" } }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        b, err, retry = fetch.attempt("https://h/a", 100, 199, "u", "p")
        eq(err, "network: timeout"); eq(retry.kind, "network"); eq(#net.reqs, 3)
        -- a failure after part of the body came is not stale: reported, dropped
        reset()
        queue{ ok206(0, 99), { err = "timeout", partial = "xx" }, ok206(0, 99) }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        b, err, retry = fetch.attempt("https://h/a", 100, 199, "u", "p")
        eq(err, "network: timeout"); eq(retry.kind, "network"); eq(#net.reqs, 2)
        eq(net.socks[1].closes, 1)
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); eq(#net.socks, 2, "next one is new")
    end)

    run("keep-alive: overflow, redirect, errors and Connection: close drop the connection", function()
        local huge = { 206, { ["content-range"] = "bytes 0-99/5000" }, ("x"):rep(100 + fetch.BODY_SLACK + 1) }
        local cases = {
            { "overflow", huge, "norange" },
            { "503", { 503, { ["content-length"] = "0" }, "" }, "network: http 503" },
            { "404", { 404, {}, "" }, "network: http 404" },
            { "401", { 401, {}, "" }, "auth" },
            { "429", { 429, {}, "" }, "network: rate limited" },
            { "200", { 200, {}, "whole" }, "norange" },
            { "short", { 206, { ["content-range"] = "bytes 0-99/5000", ["content-length"] = "40" }, ("x"):rep(40) }, "network: short body" },
            { "close", ok206(0, 99, nil, { connection = "close" }), true },
            { "chunked", ok206(0, 99, nil, { ["transfer-encoding"] = "chunked" }), true },
            { "no length", { 206, { ["content-range"] = "bytes 0-99/5000" }, ("x"):rep(100) }, true },
            { "HTTP/1.0", (function() local r = ok206(0, 99); r.status = "HTTP/1.0 206 X"; return r end)(), true },
        }
        for _, k in ipairs(cases) do
            reset()
            queue{ ok206(0, 99), k[2], ok206(0, 99) }
            assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
            local b, err = fetch.attempt("https://h/a", 0, 99, "u", "p")
            if k[3] == true then assert(b, k[1]) else eq(err, k[3], k[1]) end
            eq(net.socks[1].closes, 1, k[1] .. ": closed")
            assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
            eq(#net.socks, 2, k[1] .. ": the next request opens a new connection")
            eq(net.reqs[3].on, net.socks[2])
        end
        -- a redirect: the 302's connection is dropped, the target gets a new one
        reset()
        queue{ ok206(0, 99), { 302, { location = "/b", ["content-length"] = "0" }, "" }, ok206(0, 99), ok206(0, 99) }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        eq(net.reqs[3].req.url, "https://h/b"); eq(net.reqs[3].on, net.socks[2])
        eq(net.socks[1].closes, 1)
        assert(fetch.attempt("https://h/b", 0, 99, "u", "p")); eq(net.reqs[4].on, net.socks[2], "then kept")
    end)

    run("keep-alive: never across hosts, ports or schemes", function()
        queue{ ok206(0, 99), ok206(0, 99), ok206(0, 99), ok206(0, 99), ok206(0, 99), ok206(0, 99) }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        assert(fetch.attempt("https://H:443/b", 0, 99, "u", "p"))
        eq(#net.socks, 1, "same host and port, written differently")
        assert(fetch.attempt("https://other/a", 0, 99, "u", "p"))
        eq(#net.socks, 2); eq(net.socks[1].closes, 1)
        assert(fetch.attempt("https://other:8443/a", 0, 99, "u", "p"))
        eq(#net.socks, 3); eq(net.socks[2].closes, 1)
        assert(fetch.attempt("http://other:8443/a", 0, 99, "u", "p"))
        eq(#net.socks, 4); eq(net.socks[4].scheme, "http"); eq(net.socks[3].closes, 1)
        assert(fetch.attempt("http://user@other:8443/a", 0, 99, "u", "p"))
        eq(#net.socks, 4, "userinfo is not part of the connection")
    end)

    run("keep-alive: a connection idle more than IDLE_LIMIT is not reused", function()
        queue{ ok206(0, 99), ok206(0, 99), ok206(0, 99) }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        net.now = net.now + fetch.IDLE_LIMIT - 1
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        eq(#net.socks, 1, "within the limit: reused")
        net.now = net.now + fetch.IDLE_LIMIT + 1
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        eq(#net.socks, 2, "past it: new"); eq(net.socks[1].closes, 1)
    end)

    run("keep-alive: close() forgets the connection; a child never touches it", function()
        queue{ ok206(0, 99), ok206(0, 99), ok206(0, 99) }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        fetch.close(); fetch.close()
        eq(net.socks[1].closes, 1)
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        eq(#net.socks, 2)
        fetch.markChild()
        fetch.close()
        eq(net.socks[2].closes, 0, "a child never closes the parent's connection")
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        eq(net.reqs[3].req.create, nil, "a child's request makes its own socket")
        eq(net.socks[2].sends, 1, "and sends nothing on the parent's")
        local on, why = fetch.reuseStatus("https://h/a"); eq(on, false); eq(why, "in a child process")
    end)

    run("keep-alive: without schemes, with a proxy, or when create is ignored: one connection per request", function()
        http.schemes = nil
        queue{ ok206(0, 99), ok206(0, 99) }
        local c0 = fetch.connections()
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        eq(net.reqs[1].req.create, nil); eq(net.reqs[1].req.headers["Connection"], nil)
        eq(fetch.connections() - c0, 2, "a connection per request is counted")
        local on, why = fetch.reuseStatus("https://h/a"); eq(on, false); eq(why, "no socket.http.schemes")
        install(); http.PROXY = "http://proxy:3128"
        queue{ ok206(0, 99) }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); eq(net.reqs[3].req.create, nil)
        on, why = fetch.reuseStatus("https://h/a"); eq(on, false); eq(why, "a proxy is set")
        http.PROXY = nil
        -- a socket.http.request that never calls create: noticed, then off
        local inner = http.request
        http.request = function(req) req.create = nil; return inner(req) end
        queue{ ok206(0, 99), ok206(0, 99) }
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p"))
        on, why = fetch.reuseStatus("https://h/a"); eq(on, false); eq(why, "socket.http ignores create")
        assert(fetch.attempt("https://h/a", 0, 99, "u", "p")); eq(net.reqs[5].req.headers["Connection"], nil)
    end)
end

------------------------------------------------------------------------
-- Task 8: effective settings
------------------------------------------------------------------------
do
    local settings = require("cf_settings")
    test("effective settings fill defaults and follow the screen", function()
        local s = settings.effective(nil, false)
        eq(s.enabled, true); eq(s.size, 1); eq(s.grayscale, true); eq(s.quality, 85); eq(s.split, false); eq(s.direction, "ltr")
        eq(settings.effective({}, true).grayscale, false)
        eq(settings.effective({grayscale = true}, true).grayscale, true)
    end)
    test("effective settings clamp and repair", function()
        eq(settings.effective({quality = 200}, false).quality, 95)
        eq(settings.effective({quality = 10}, false).quality, 60)
        eq(settings.effective({size = "big", direction = 7, enabled = false}, false).size, 1)
        eq(settings.effective({direction = 7}, false).direction, "ltr")
        eq(settings.effective({enabled = false}, false).enabled, false)
    end)
    test("settings update validates and copies", function()
        local saved = { quality = 70, junk = "x" }
        local new = assert(settings.update(saved, "size", 1.5))
        eq(new.size, 1.5); eq(new.quality, 70); eq(new.junk, nil); eq(saved.size, nil, "saved untouched")
        eq(assert(settings.update(nil, "enabled", false)).enabled, false)
        eq(assert(settings.update({}, "direction", "rtl")).direction, "rtl")
        eq(assert(settings.update({}, "quality", 95)).quality, 95)
        for _, bad in ipairs{ {"size", 3}, {"size", "1"}, {"quality", 59}, {"quality", 96}, {"quality", 80.5},
                              {"direction", "up"}, {"split", "yes"}, {"enabled", 1}, {"grayscale", nil}, {"colour", true} } do
            local r, err = settings.update({}, bad[1], bad[2]); eq(r, nil, bad[1]); eq(err, "bad setting")
        end
    end)
    test("wants: on, and a .cbz name in any case", function()
        eq(settings.wants(nil, "Saga.cbz"), true)
        eq(settings.wants({}, "/b/Saga.CBZ"), true)
        eq(settings.wants({}, "Saga.cbr"), false)
        eq(settings.wants({}, "Saga.cbz.part"), false)
        eq(settings.wants({}, "cbz"), false)
        eq(settings.wants({}, nil), false)
        eq(settings.wants({ enabled = false }, "Saga.cbz"), false)
        eq(settings.wants({ enabled = "junk" }, "Saga.cbz"), true)
    end)
end

------------------------------------------------------------------------
-- Task 5: page codec, probe only (pure Lua, no ffi)
------------------------------------------------------------------------
do
    local codec = require("cf_codec")
    -- Fixtures generated with Pillow 10.4.0; verified there (format, size, mode).
    local FX = {
        jpeg_gray_4x6 = "\255\216\255\224\000\016\074\070\073\070\000\001\001\000\000\001\000\001\000\000\255\219\000\067\000\008\006\006\007\006\005\008\007\007\007\009\009\008\010\012\020\013\012\011\011\012\025\018\019\015\020\029\026\031\030\029\026\028\028\032\036\046\039\032\034\044\035\028\028\040\055\041\044\048\049\052\052\052\031\039\057\061\056\050\060\046\051\052\050\255\192\000\011\008\000\006\000\004\001\001\017\000\255\196\000\031\000\000\001\005\001\001\001\001\001\001\000\000\000\000\000\000\000\000\001\002\003\004\005\006\007\008\009\010\011\255\196\000\181\016\000\002\001\003\003\002\004\003\005\005\004\004\000\000\001\125\001\002\003\000\004\017\005\018\033\049\065\006\019\081\097\007\034\113\020\050\129\145\161\008\035\066\177\193\021\082\209\240\036\051\098\114\130\009\010\022\023\024\025\026\037\038\039\040\041\042\052\053\054\055\056\057\058\067\068\069\070\071\072\073\074\083\084\085\086\087\088\089\090\099\100\101\102\103\104\105\106\115\116\117\118\119\120\121\122\131\132\133\134\135\136\137\138\146\147\148\149\150\151\152\153\154\162\163\164\165\166\167\168\169\170\178\179\180\181\182\183\184\185\186\194\195\196\197\198\199\200\201\202\210\211\212\213\214\215\216\217\218\225\226\227\228\229\230\231\232\233\234\241\242\243\244\245\246\247\248\249\250\255\218\000\008\001\001\000\000\063\000\043\255\217",
        jpeg_rgb_9x5 = "\255\216\255\224\000\016\074\070\073\070\000\001\001\000\000\001\000\001\000\000\255\219\000\067\000\008\006\006\007\006\005\008\007\007\007\009\009\008\010\012\020\013\012\011\011\012\025\018\019\015\020\029\026\031\030\029\026\028\028\032\036\046\039\032\034\044\035\028\028\040\055\041\044\048\049\052\052\052\031\039\057\061\056\050\060\046\051\052\050\255\219\000\067\001\009\009\009\012\011\012\024\013\013\024\050\033\028\033\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\255\192\000\017\008\000\005\000\009\003\001\034\000\002\017\001\003\017\001\255\196\000\031\000\000\001\005\001\001\001\001\001\001\000\000\000\000\000\000\000\000\001\002\003\004\005\006\007\008\009\010\011\255\196\000\181\016\000\002\001\003\003\002\004\003\005\005\004\004\000\000\001\125\001\002\003\000\004\017\005\018\033\049\065\006\019\081\097\007\034\113\020\050\129\145\161\008\035\066\177\193\021\082\209\240\036\051\098\114\130\009\010\022\023\024\025\026\037\038\039\040\041\042\052\053\054\055\056\057\058\067\068\069\070\071\072\073\074\083\084\085\086\087\088\089\090\099\100\101\102\103\104\105\106\115\116\117\118\119\120\121\122\131\132\133\134\135\136\137\138\146\147\148\149\150\151\152\153\154\162\163\164\165\166\167\168\169\170\178\179\180\181\182\183\184\185\186\194\195\196\197\198\199\200\201\202\210\211\212\213\214\215\216\217\218\225\226\227\228\229\230\231\232\233\234\241\242\243\244\245\246\247\248\249\250\255\196\000\031\001\000\003\001\001\001\001\001\001\001\001\001\000\000\000\000\000\000\001\002\003\004\005\006\007\008\009\010\011\255\196\000\181\017\000\002\001\002\004\004\003\004\007\005\004\004\000\001\002\119\000\001\002\003\017\004\005\033\049\006\018\065\081\007\097\113\019\034\050\129\008\020\066\145\161\177\193\009\035\051\082\240\021\098\114\209\010\022\036\052\225\037\241\023\024\025\026\038\039\040\041\042\053\054\055\056\057\058\067\068\069\070\071\072\073\074\083\084\085\086\087\088\089\090\099\100\101\102\103\104\105\106\115\116\117\118\119\120\121\122\130\131\132\133\134\135\136\137\138\146\147\148\149\150\151\152\153\154\162\163\164\165\166\167\168\169\170\178\179\180\181\182\183\184\185\186\194\195\196\197\198\199\200\201\202\210\211\212\213\214\215\216\217\218\226\227\228\229\230\231\232\233\234\242\243\244\245\246\247\248\249\250\255\218\000\012\003\001\000\002\017\003\017\000\063\000\228\040\162\138\241\079\211\015\255\217",
        jpeg_progressive_16x12 = "\255\216\255\224\000\016\074\070\073\070\000\001\001\000\000\001\000\001\000\000\255\219\000\067\000\008\006\006\007\006\005\008\007\007\007\009\009\008\010\012\020\013\012\011\011\012\025\018\019\015\020\029\026\031\030\029\026\028\028\032\036\046\039\032\034\044\035\028\028\040\055\041\044\048\049\052\052\052\031\039\057\061\056\050\060\046\051\052\050\255\219\000\067\001\009\009\009\012\011\012\024\013\013\024\050\033\028\033\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\255\194\000\017\008\000\012\000\016\003\001\034\000\002\017\001\003\017\001\255\196\000\021\000\001\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\005\255\196\000\020\001\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\005\255\218\000\012\003\001\000\002\016\003\016\000\000\001\140\030\039\255\196\000\020\016\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\032\255\218\000\008\001\001\000\001\005\002\031\255\196\000\020\017\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\255\218\000\008\001\003\001\001\063\001\127\255\196\000\020\017\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\255\218\000\008\001\002\001\001\063\001\127\255\196\000\020\016\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\032\255\218\000\008\001\001\000\006\063\002\031\255\196\000\020\016\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\032\255\218\000\008\001\001\000\001\063\033\031\255\218\000\012\003\001\000\002\000\003\000\000\000\016\243\255\196\000\020\017\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\255\218\000\008\001\003\001\001\063\016\127\255\196\000\020\017\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\255\218\000\008\001\002\001\001\063\016\127\255\196\000\020\016\001\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\032\255\218\000\008\001\001\000\001\063\016\031\255\217",
        jpeg_exif_7x3 = "\255\216\255\224\000\016\074\070\073\070\000\001\001\000\000\001\000\001\000\000\255\225\000\094\069\120\105\102\000\000\077\077\000\042\000\000\000\008\000\002\001\014\000\002\000\000\000\041\000\000\000\038\001\016\000\002\000\000\000\006\000\000\000\080\000\000\000\000\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\120\000\000\109\111\100\101\108\000\255\219\000\067\000\008\006\006\007\006\005\008\007\007\007\009\009\008\010\012\020\013\012\011\011\012\025\018\019\015\020\029\026\031\030\029\026\028\028\032\036\046\039\032\034\044\035\028\028\040\055\041\044\048\049\052\052\052\031\039\057\061\056\050\060\046\051\052\050\255\219\000\067\001\009\009\009\012\011\012\024\013\013\024\050\033\028\033\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\050\255\192\000\017\008\000\003\000\007\003\001\034\000\002\017\001\003\017\001\255\196\000\031\000\000\001\005\001\001\001\001\001\001\000\000\000\000\000\000\000\000\001\002\003\004\005\006\007\008\009\010\011\255\196\000\181\016\000\002\001\003\003\002\004\003\005\005\004\004\000\000\001\125\001\002\003\000\004\017\005\018\033\049\065\006\019\081\097\007\034\113\020\050\129\145\161\008\035\066\177\193\021\082\209\240\036\051\098\114\130\009\010\022\023\024\025\026\037\038\039\040\041\042\052\053\054\055\056\057\058\067\068\069\070\071\072\073\074\083\084\085\086\087\088\089\090\099\100\101\102\103\104\105\106\115\116\117\118\119\120\121\122\131\132\133\134\135\136\137\138\146\147\148\149\150\151\152\153\154\162\163\164\165\166\167\168\169\170\178\179\180\181\182\183\184\185\186\194\195\196\197\198\199\200\201\202\210\211\212\213\214\215\216\217\218\225\226\227\228\229\230\231\232\233\234\241\242\243\244\245\246\247\248\249\250\255\196\000\031\001\000\003\001\001\001\001\001\001\001\001\001\000\000\000\000\000\000\001\002\003\004\005\006\007\008\009\010\011\255\196\000\181\017\000\002\001\002\004\004\003\004\007\005\004\004\000\001\002\119\000\001\002\003\017\004\005\033\049\006\018\065\081\007\097\113\019\034\050\129\008\020\066\145\161\177\193\009\035\051\082\240\021\098\114\209\010\022\036\052\225\037\241\023\024\025\026\038\039\040\041\042\053\054\055\056\057\058\067\068\069\070\071\072\073\074\083\084\085\086\087\088\089\090\099\100\101\102\103\104\105\106\115\116\117\118\119\120\121\122\130\131\132\133\134\135\136\137\138\146\147\148\149\150\151\152\153\154\162\163\164\165\166\167\168\169\170\178\179\180\181\182\183\184\185\186\194\195\196\197\198\199\200\201\202\210\211\212\213\214\215\216\217\218\226\227\228\229\230\231\232\233\234\242\243\244\245\246\247\248\249\250\255\218\000\012\003\001\000\002\017\003\017\000\063\000\240\026\040\162\152\143\255\217",
        png_rgb_5x7 = "\137\080\078\071\013\010\026\010\000\000\000\013\073\072\068\082\000\000\000\005\000\000\000\007\008\002\000\000\000\079\197\016\185\000\000\000\020\073\068\065\084\120\156\099\100\104\248\207\128\004\152\024\080\001\181\249\000\167\019\001\141\130\099\218\229\000\000\000\000\073\069\078\068\174\066\096\130",
        png_gray_6x4 = "\137\080\078\071\013\010\026\010\000\000\000\013\073\072\068\082\000\000\000\006\000\000\000\004\008\000\000\000\000\136\111\017\159\000\000\000\019\073\068\065\084\120\156\099\076\102\096\096\096\096\096\098\192\066\001\000\010\253\000\107\157\107\135\045\000\000\000\000\073\069\078\068\174\066\096\130",
        webp_lossy_8x8 = "\082\073\070\070\060\000\000\000\087\069\066\080\086\080\056\032\048\000\000\000\208\001\000\157\001\042\008\000\008\000\001\064\038\037\160\002\116\186\001\248\000\003\176\000\254\242\235\127\252\216\021\205\115\239\247\255\210\224\253\046\015\210\224\255\210\144\000\000",
        webp_lossless_10x3 = "\082\073\070\070\032\000\000\000\087\069\066\080\086\080\056\076\020\000\000\000\047\009\128\000\000\007\208\255\136\254\007\000\130\240\191\109\034\162\255\041",
        webp_alpha_6x9 = "\082\073\070\070\094\000\000\000\087\069\066\080\086\080\056\088\010\000\000\000\016\000\000\000\005\000\000\008\000\000\065\076\080\072\010\000\000\000\001\007\080\178\136\008\068\068\255\003\086\080\056\032\046\000\000\000\144\001\000\157\001\042\006\000\009\000\001\064\038\037\160\002\116\186\000\003\152\000\254\251\085\227\255\165\193\255\210\224\255\233\112\127\233\112\127\027\178\206\027\164\000\000",
    }

    -- Marker codes of a JPEG up to and including its frame header.
    local function markers(d)
        local out, i = {}, 3
        while i < #d do
            local m = d:byte(i + 1)
            out[#out + 1] = m
            if m == 0xC0 or m == 0xC2 or m == 0xDA then break end
            i = i + 2 + d:byte(i + 2) * 256 + d:byte(i + 3)
        end
        return out
    end

    local function probes(name, fmt, w, h, color)
        test("probe " .. name, function()
            local f, pw, ph, c = codec.probe(FX[name])
            eq(f, fmt, "format"); eq(pw, w, "width"); eq(ph, h, "height"); eq(c, color, "is_color")
        end)
    end
    probes("jpeg_gray_4x6", "jpeg", 4, 6, false)
    probes("jpeg_rgb_9x5", "jpeg", 9, 5, true)
    probes("jpeg_progressive_16x12", "jpeg", 16, 12, true)
    probes("jpeg_exif_7x3", "jpeg", 7, 3, true)
    probes("png_rgb_5x7", "png", 5, 7, true)
    probes("png_gray_6x4", "png", 6, 4, false)
    probes("webp_lossy_8x8", "webp", 8, 8, true)
    probes("webp_lossless_10x3", "webp", 10, 3, true)
    probes("webp_alpha_6x9", "webp", 6, 9, true)

    test("probe reports the channels a full decode holds", function()
        eq(select(5, codec.probe(FX.jpeg_gray_4x6)), 1); eq(select(5, codec.probe(FX.jpeg_rgb_9x5)), 3)
        eq(select(5, codec.probe(FX.png_rgb_5x7)), 3); eq(select(5, codec.probe(FX.png_gray_6x4)), 1)
        eq(select(5, codec.probe(FX.webp_lossy_8x8)), 4)
    end)

    -- A PNG that is only its signature and IHDR: enough for probe, nothing to decode.
    local function pngHeader(w, h, ctype)
        local function be(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
                                                math.floor(n / 256) % 256, n % 256) end
        return "\137PNG\r\n\026\n" .. be(13) .. "IHDR" .. be(w) .. be(h) .. string.char(8, ctype, 0, 0, 0)
            .. be(0) .. ("\0"):rep(64)
    end

    test("decode size is what MuPDF allocates, whatever the gray setting", function()
        eq(codec.decodeBytes("png", 6900, 4912, 3), 6900 * 4912 * 3)
        eq(codec.decodeBytes("png", 10, 10, 4), 400); eq(codec.decodeBytes("png", 10, 10, 1), 100)
        eq(codec.decodeBytes("jpeg", 10, 10, 1), 100); eq(codec.decodeBytes("jpeg", 10, 10, 3), 300)
        eq(codec.decodeBytes("jpeg", 10, 10, 4), 400); eq(codec.decodeBytes("webp", 10, 10, nil), 400)
        assert(codec.MAX_DECODE_BYTES <= 32 * 1024 * 1024, "budget " .. codec.MAX_DECODE_BYTES)
    end)

    test("codec: a 6900x4912 RGB PNG is refused from its header, gray on and off, never decoded", function()
        local saved = codec._deps
        codec._deps = { render = function() error("the renderer must not be called") end,
                        scale = function() error("the scaler must not be called") end }
        local png = pngHeader(6900, 4912, 2)
        eq((codec.probe(png)), "png")
        for _, gray in ipairs({ true, false }) do
            local ok, out, err = pcall(codec.convert, png, { quality = 85 }, 1236, 1648, gray)
            assert(ok, "raised: " .. tostring(out))
            eq(out, nil, "gray " .. tostring(gray))
            assert(type(err) == "string" and err:find("too large", 1, true), tostring(err))
        end
        -- gray+alpha and palette pages of the same size too
        for _, ctype in ipairs({ 0, 3, 4, 6 }) do
            local out, err = codec.convert(pngHeader(6900, 4912, ctype), { quality = 85 }, 1236, 1648, true)
            eq(out, nil, "colour type " .. ctype); assert(err:find("too large", 1, true), err)
        end
        codec._deps = saved
    end)

    test("the exif fixture really has an APP1 segment before the frame header", function()
        local m = markers(FX.jpeg_exif_7x3)
        eq(m[1], 0xE0, "JFIF first"); eq(m[2], 0xE1, "APP1 next"); assert(m[#m] == 0xC0, "baseline frame header")
    end)
    test("the progressive fixture is a progressive frame", function()
        local m = markers(FX.jpeg_progressive_16x12); eq(m[#m], 0xC2)
    end)
    test("probe of cut-off data is nil", function()
        for _, name in ipairs{ "jpeg_gray_4x6", "jpeg_exif_7x3", "png_rgb_5x7", "webp_lossy_8x8", "webp_lossless_10x3", "webp_alpha_6x9" } do
            local d = FX[name]
            eq(codec.probe(d:sub(1, 3)), nil, name .. " 3 bytes")
            eq(codec.probe(d:sub(1, 20)), nil, name .. " 20 bytes")
        end
        eq(codec.probe(FX.jpeg_exif_7x3:sub(1, 30)), nil, "exif jpeg cut inside the APP1 segment")
        eq(codec.probe(FX.png_rgb_5x7:sub(1, 24)), nil, "png cut inside IHDR")
    end)
    test("probe of non-image data is nil", function()
        eq(codec.probe(""), nil)
        eq(codec.probe("<html><body>blocked</body></html>"), nil)
        eq(codec.probe(("x"):rep(200)), nil)
        eq(codec.probe("PK" .. string.char(3, 4) .. string.char(0):rep(60)), nil)
        eq(codec.probe(nil), nil)
        eq(codec.probe("RIFF" .. string.char(0, 0, 0, 0) .. "WAVEfmt " .. string.char(0):rep(30)), nil)
    end)
end

------------------------------------------------------------------------
-- Task 5: page codec, convert (needs LuaJIT ffi and a system libturbojpeg;
-- the scale step uses the codec's plain-LuaJIT stand-in for MuPDF)
------------------------------------------------------------------------
do
    local codec = require("cf_codec")
    local CONVERT_TESTS = {
        "convert: 3000x4500 colour page, gray on, decoded at 1/2 to one 1098x1648 gray page",
        "convert: split 4000x3000 page, two pages in reading order (ltr and rtl)",
        "convert: 600x800 gray page within the box comes back identical",
        "convert: colour stays colour when gray is off",
        "convert: garbage and cut-off JPEGs give nil, err, and the next page still converts",
        "convert: quality 60 is smaller than quality 95",
        "convert: general path is used when the fast path is off, and frees its page",
        "convert: a CMYK JPEG falls to the general path",
        "convert: a failing scale step frees the page and returns nil, err",
        "convert: a normal-size PNG goes to the renderer",
    }
    local has_ffi = pcall(require, "ffi")
    local t, terr
    if has_ffi then t, terr = codec._turbo() end
    if not has_ffi then
        for _, n in ipairs(CONVERT_TESTS) do skip(n, "no ffi (plain Lua)") end
        test("convert without ffi returns nil, err", function()
            local out, err = codec.convert("\255\216\255\224" .. ("x"):rep(40), { quality = 85 }, 10, 10, true)
            eq(out, nil); assert(err)
            eq(codec.fast, false, "fast")
        end)
    elseif not t then
        for _, n in ipairs(CONVERT_TESTS) do skip(n, tostring(terr)) end
    else
        local ffi, lib, K = t.ffi, t.lib, codec._K
        local S = { quality = 85, split = false, direction = "ltr" }
        local function with(over)
            local s = {}
            for k, v in pairs(S) do s[k] = v end
            for k, v in pairs(over or {}) do s[k] = v end
            return s
        end

        -- A JPEG of w x h, nch 1 (gray), 3 (RGB) or 4 (CMYK); value(x, y, c) gives each sample.
        local function makeJpeg(w, h, nch, value, quality)
            local pitch = w * nch
            local buf = ffi.new("unsigned char[?]", pitch * h)
            for y = 0, h - 1 do
                local row = y * pitch
                for x = 0, w - 1 do
                    for c = 0, nch - 1 do buf[row + x * nch + c] = value(x, y, c) end
                end
            end
            local ch = t.init(K.TJINIT_COMPRESS)
            local pf = nch == 1 and K.TJPF_GRAY or nch == 3 and K.TJPF_RGB or 11 -- TJPF_CMYK
            lib.tj3Set(ch, K.TJPARAM_QUALITY, quality or 90)
            lib.tj3Set(ch, K.TJPARAM_SUBSAMP, nch == 1 and K.TJSAMP_GRAY or K.TJSAMP_420)
            local out, size = ffi.new("unsigned char *[1]"), ffi.new("size_t[1]")
            local rc = lib.tj3Compress8(ch, buf, w, pitch, h, pf, out, size)
            local s = rc == 0 and ffi.string(out[0], tonumber(size[0])) or nil
            lib.tj3Free(out[0]); lib.tj3Destroy(ch)
            return assert(s, "test encode failed")
        end

        -- Mean gray value of a JPEG, decoded at full size.
        local function meanGray(jpeg)
            local dh = t.init(K.TJINIT_DECOMPRESS)
            assert(lib.tj3DecompressHeader(dh, jpeg, #jpeg) == 0)
            local w, h = lib.tj3Get(dh, K.TJPARAM_JPEGWIDTH), lib.tj3Get(dh, K.TJPARAM_JPEGHEIGHT)
            local buf = ffi.new("unsigned char[?]", w * h)
            assert(lib.tj3Decompress8(dh, jpeg, #jpeg, buf, w, K.TJPF_GRAY) == 0)
            lib.tj3Destroy(dh)
            local sum = 0
            for i = 0, w * h - 1 do sum = sum + buf[i] end
            return sum / (w * h)
        end

        -- Records the size of each crop handed to the scale step.
        local crops
        local function recordingScale(ptr, w, h, pitch, nch, ow, oh)
            crops[#crops + 1] = { w = w, h = h, nch = nch, ow = ow, oh = oh }
            return codec._boxScale(ptr, w, h, pitch, nch, ow, oh)
        end
        local function reset() codec._deps = {}; crops = {} end

        local colour3000 -- built once, reused
        local function bigColour()
            colour3000 = colour3000 or makeJpeg(3000, 4500, 3, function(x, y, c)
                return (c == 0 and x * 255 / 3000) or (c == 1 and y * 255 / 4500) or ((x + y) % 64) * 4
            end, 85)
            return colour3000
        end

        test("convert: fast is on", function() eq(codec.fast, true, "fast"); eq(codec.fastError(), nil) end)

        test(CONVERT_TESTS[1], function()
            reset(); codec._deps.scale = recordingScale
            local src = bigColour()
            local outs, err = codec.convert(src, S, 1236, 1648, true)
            assert(outs, err); eq(#outs, 1)
            local f, w, h, c = codec.probe(outs[1])
            eq(f, "jpeg"); eq(w, 1098); eq(h, 1648); eq(c, false, "colour")
            eq(#crops, 1); eq(crops[1].w, 1500, "decoded width"); eq(crops[1].h, 2250, "decoded height")
            eq(crops[1].nch, 1, "decoded to gray"); eq(crops[1].ow, 1098); eq(crops[1].oh, 1648)
            reset()
        end)

        test(CONVERT_TESTS[2], function()
            reset(); codec._deps.scale = recordingScale
            -- Left half dark, right half light.
            local src = makeJpeg(4000, 3000, 1, function(x) return x < 2000 and 40 or 210 end, 85)
            for _, dir in ipairs({ "ltr", "rtl" }) do
                local outs, err = codec.convert(src, with{ split = true, direction = dir }, 1236, 1648, true)
                assert(outs, err); eq(#outs, 2, dir .. " pieces")
                for i = 1, 2 do
                    local f, w, h = codec.probe(outs[i])
                    eq(f, "jpeg"); assert(w <= 1236 and h <= 1648, dir .. " piece " .. i .. " is " .. w .. "x" .. h)
                    eq(w, 1098); eq(h, 1648)
                end
                local m1, m2 = meanGray(outs[1]), meanGray(outs[2])
                if dir == "ltr" then
                    assert(m1 < 80 and m2 > 170, "ltr: first " .. m1 .. ", second " .. m2)
                else
                    assert(m1 > 170 and m2 < 80, "rtl: first " .. m1 .. ", second " .. m2)
                end
            end
            -- Halves of 2000 px need 1098: no reduced decode, each crop is a half.
            eq(crops[1].w, 2000); eq(crops[1].h, 3000)
            reset()
        end)

        test(CONVERT_TESTS[3], function()
            reset()
            local src = makeJpeg(600, 800, 1, function(x, y) return (x * y) % 256 end, 80)
            local outs = assert(codec.convert(src, S, 1236, 1648, true))
            eq(#outs, 1); assert(rawequal(outs[1], src), "same string"); eq(#outs[1], #src)
            -- Gray off too: a gray page has nothing to lose.
            outs = assert(codec.convert(src, S, 1236, 1648, false))
            assert(outs[1] == src)
        end)

        test(CONVERT_TESTS[4], function()
            reset()
            local src = makeJpeg(1200, 1800, 3, function(x, y, c) return c == 0 and 200 or (c == 1 and 30 or (x % 256)) end)
            local outs = assert(codec.convert(src, S, 1236, 1648, false))
            local f, w, h, c = codec.probe(outs[1])
            eq(f, "jpeg"); eq(w, 1098); eq(h, 1648); eq(c, true, "colour")
            -- and gray when asked
            outs = assert(codec.convert(src, S, 1236, 1648, true))
            eq(select(4, codec.probe(outs[1])), false)
        end)

        test(CONVERT_TESTS[5], function()
            reset()
            local src = makeJpeg(2000, 3000, 3, function(x, y, c) return (x + y * c) % 256 end)
            local cut = src:sub(1, math.floor(#src / 2))
            assert(codec.probe(cut), "the cut-off page still probes")
            local ok, out, err = pcall(codec.convert, cut, S, 1236, 1648, true)
            assert(ok, "raised: " .. tostring(out)); eq(out, nil, "cut-off result"); assert(type(err) == "string" and err ~= "")
            -- The header kept, the scan replaced by noise.
            local sos = src:find("\255\218", 3, true)
            local noise = {}
            for i = 1, 5000 do noise[i] = string.char((i * 7919) % 255) end
            local junk = src:sub(1, sos + 13) .. table.concat(noise) .. "\255\217"
            ok, out, err = pcall(codec.convert, junk, S, 1236, 1648, true)
            assert(ok, "raised: " .. tostring(out)); eq(out, nil, "junk result"); assert(err)
            ok, out, err = pcall(codec.convert, "\255\216\255" .. ("\0"):rep(50), S, 1236, 1648, true)
            assert(ok); eq(out, nil); assert(err)
            ok, out, err = pcall(codec.convert, nil, S, 1236, 1648, true)
            assert(ok); eq(out, nil); assert(err)
            -- A good page right after still converts.
            local outs = assert(codec.convert(src, S, 1236, 1648, true))
            local _, w, h = codec.probe(outs[1]); eq(w, 1098); eq(h, 1648)
        end)

        test(CONVERT_TESTS[6], function()
            reset()
            local src = bigColour()
            local lo = assert(codec.convert(src, with{ quality = 60 }, 1236, 1648, true))[1]
            local hi = assert(codec.convert(src, with{ quality = 95 }, 1236, 1648, true))[1]
            assert(#lo < #hi, "q60 " .. #lo .. " bytes, q95 " .. #hi)
        end)

        -- A stand-in for KOReader's RenderImage: a flat gray or RGB page.
        local function fakeRender(w, h, calls)
            return function(_, gray)
                calls.render = (calls.render or 0) + 1
                local nch = gray and 1 or 3
                local buf = ffi.new("unsigned char[?]", w * h * nch)
                ffi.fill(buf, w * h * nch, 128)
                return { ptr = buf, w = w, h = h, pitch = w * nch, nch = nch,
                         pf = gray and K.TJPF_GRAY or K.TJPF_RGB, scale = 1,
                         release = function() calls.release = (calls.release or 0) + 1; buf = nil end }
            end
        end

        test(CONVERT_TESTS[7], function()
            reset()
            local calls = {}
            local src = makeJpeg(400, 600, 3, function() return 90 end)
            codec._deps.no_fast = true
            codec._deps.render = fakeRender(400, 600, calls)
            eq(codec.fast, false, "fast while turned off")
            local outs = assert(codec.convert(src, S, 100, 200, true))
            local _, w, h, c = codec.probe(outs[1])
            eq(w, 100); eq(h, 150); eq(c, false)
            eq(calls.render, 1); eq(calls.release, 1)
            reset()
            -- Without KOReader there is no general decoder: nil, err.
            codec._deps.no_fast = true
            local out, err = codec.convert(src, S, 100, 200, true)
            eq(out, nil); assert(err:find("no decoder", 1, true), err)
            reset()
        end)

        test(CONVERT_TESTS[8], function()
            reset()
            local src = makeJpeg(64, 96, 4, function(x, _, c) return c == 3 and 0 or x * 4 end)
            eq((codec.probe(src)), "jpeg")
            local out, err = codec.convert(src, S, 20, 30, true)
            eq(out, nil); assert(err:find("CMYK", 1, true), err)
            local calls = {}
            codec._deps.render = fakeRender(64, 96, calls)
            local outs = assert(codec.convert(src, S, 20, 30, true))
            local _, w, h = codec.probe(outs[1]); eq(w, 20); eq(h, 30)
            eq(calls.render, 1); eq(calls.release, 1)
            reset()
        end)

        test(CONVERT_TESTS[9], function()
            reset()
            local calls = {}
            codec._deps.no_fast = true
            codec._deps.render = fakeRender(400, 600, calls)
            codec._deps.scale = function() error("scaler broke") end
            local src = makeJpeg(400, 600, 1, function() return 10 end)
            local ok, out, err = pcall(codec.convert, src, S, 100, 200, true)
            assert(ok, tostring(out)); eq(out, nil); assert(err:find("scaler broke", 1, true), err)
            eq(calls.release, 1)
            reset()
            -- Fast path (decoded at 1/4 to 100x150, scaled to 90x135), same failure:
            -- nothing raised, and the next page works.
            codec._deps.scale = function() error("scaler broke") end
            ok, out, err = pcall(codec.convert, src, S, 90, 200, true)
            assert(ok); eq(out, nil); assert(err)
            reset()
            assert(codec.convert(src, S, 100, 200, true))
        end)

        test(CONVERT_TESTS[10], function()
            reset()
            local function be(n) return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
                                                    math.floor(n / 256) % 256, n % 256) end
            -- 1600 x 2400 RGB: 11 MB a copy, inside the budget
            local png = "\137PNG\r\n\026\n" .. be(13) .. "IHDR" .. be(1600) .. be(2400)
                .. string.char(8, 2, 0, 0, 0) .. be(0) .. ("\0"):rep(64)
            for _, gray in ipairs({ true, false }) do
                local calls = {}
                codec._deps.render = fakeRender(1600, 2400, calls)
                local outs, err = codec.convert(png, S, 1236, 1648, gray)
                assert(outs, err)
                eq(calls.render, 1, "rendered"); eq(calls.release, 1, "released")
                local f, w, h = codec.probe(outs[1]); eq(f, "jpeg"); eq(w, 1098); eq(h, 1648)
            end
            reset()
        end)
    end
end

------------------------------------------------------------------------
-- Big PNGs read row by row (cf_png), and the codec around it (2026-12-10)
------------------------------------------------------------------------

-- The header alone decides what cf_png refuses: pure Lua, so this runs
-- everywhere.
local pngmod = require("cf_png")

-- A PNG of just its signature and IHDR.
local function pngHead(w, h, depth, ctype, interlace)
    return "\137PNG\r\n\026\n" .. pngChunk("IHDR", be32(w) .. be32(h) .. string.char(depth, ctype, 0, 0, interlace or 0))
end

test("png: probe reads the header and refuses what the reader can't take", function()
    local info = assert(pngmod.probe(pngHead(6900, 4912, 8, 2)))
    eq(info.w, 6900); eq(info.h, 4912); eq(info.ctype, 2); eq(info.bpp, 3); eq(info.color, true)
    eq(assert(pngmod.probe(pngHead(10, 10, 8, 4))).color, false)
    eq(assert(pngmod.probe(pngHead(10, 10, 8, 3))).bpp, 1)
    for _, case in ipairs({
        { pngHead(10, 10, 16, 2), "16-bit" }, { pngHead(10, 10, 16, 0), "16-bit" },
        { pngHead(10, 10, 8, 2, 1), "interlaced" },
        { pngHead(10, 10, 4, 2), "4-bit PNG of colour type 2" }, { pngHead(10, 10, 2, 6), "2-bit" },
        { pngHead(10, 10, 16, 3), "16-bit" }, { pngHead(10, 10, 3, 0), "3-bit" },
        { pngHead(10, 10, 8, 5), "colour type 5" }, { pngHead(70000, 10, 8, 0), "70000x10" },
    }) do
        local got, err = pngmod.probe(case[1])
        eq(got, nil, case[2])
        assert(err:find("^unsupported") and err:find(case[2], 1, true), tostring(err))
    end
    -- low depths of gray and palette are read: one byte a pixel for the filters
    for _, d in ipairs({ 1, 2, 4 }) do
        for _, ct in ipairs({ 0, 3 }) do
            local i = assert(pngmod.probe(pngHead(3450, 4913, d, ct)))
            eq(i.depth, d); eq(i.bpp, 1); eq(i.rowlen, math.ceil(3450 * d / 8))
        end
    end
    eq((pngmod.probe(pngHead(0, 10, 8, 2))), nil, "empty")
    eq((pngmod.probe("\255\216\255" .. ("x"):rep(40))), nil, "a JPEG")
    eq((pngmod.probe(pngHead(10, 10, 8, 2):sub(1, 30))), nil, "cut off")
end)

do
    local has_ffi, ffi = pcall(require, "ffi")
    local inflate = has_ffi and require("cf_inflate")
    local PNG_TESTS = {
        "png: every colour type, filter and block size matches the reference",
        "png: IDAT cut into many chunks mid-row, read in pieces that cut chunk headers and CRCs",
        "png: a file path is read with C stdio, the same bytes as a reader object",
        "png: refused from the header with nothing read past it and nothing held",
        "png: broken files give nil, err and free everything; the next good file works",
        "png: tiny steps give the same bytes as one big step; close mid-way frees everything",
        "inflate: zlib-wrapped streams in pull mode, Adler-32 checked",
    }
    if not has_ffi then
        for _, n in ipairs(PNG_TESTS) do skip(n, "no ffi (plain Lua)") end
    elseif not inflate.available then
        for _, n in ipairs(PNG_TESTS) do skip(n, "zlib will not load") end
    else
        -- A reader object over a string, `piece` bytes a read at most (short
        -- reads), recording what was read. seek = false: none.
        local function source(s, piece, seek)
            local o = { pos = 0, reads = 0, biggest = 0 }
            function o:read(n)
                if self.pos >= #s then return nil end
                local r = s:sub(self.pos + 1, self.pos + math.min(n, piece or n))
                self.pos, self.reads = self.pos + #r, self.reads + 1
                self.biggest = math.max(self.biggest, #r)
                return r
            end
            if seek ~= false then function o:seek(_, n) self.pos = self.pos + n end end
            function o:close() self.closed = (self.closed or 0) + 1 end
            return o
        end

        -- Reads a whole PNG; returns the reduced bytes and the page, or nil, err.
        local function reduce(data, opts, rows, src)
            local r, err = pngmod.open(src or source(data), opts)
            if not r then return nil, err end
            while true do
                local res, serr = r:step(rows or 1e9)
                if res == nil then return nil, serr end
                if res then break end
            end
            local page = r:result()
            local out = ffi.string(page.ptr, page.pitch * page.h)
            r:close()
            return out, page
        end

        local function luma(r, g, b) return math.floor((77 * r + 150 * g + 29 * b + 128) / 256) end
        local ALPHAS = { 0, 255, 128, 37, 255, 200, 1 }
        local function sample(x, y, c) return (x * 37 + y * 91 + c * 53 + (x * y) % 11 * 13) % 256 end
        local PLTE, TRNS = {}, {}
        for i = 0, 12 do PLTE[#PLTE + 1] = string.char(sample(i, 3, 0), sample(i, 5, 1), sample(i, 7, 2)) end
        PLTE = table.concat(PLTE)
        TRNS = string.char(255, 0, 128, 7, 200, 255, 90)   -- fewer entries than the palette

        -- An image: its PNG options (px in the file's layout) and, for the
        -- reference, each pixel's samples after palette and alpha handling.
        -- depth: 8 by default; 1, 2 or 4 for gray and palette. no_trns: a
        -- palette without tRNS.
        local function image(ctype, w, h, depth, no_trns)
            depth = depth or 8
            local px
            local levels = 2 ^ depth
            if ctype == 0 then px = function(x, y) return { sample(x, y, 0) % levels } end
            elseif ctype == 2 then px = function(x, y) return { sample(x, y, 0), sample(x, y, 1), sample(x, y, 2) } end
            elseif ctype == 3 then px = function(x, y) return { (x * 3 + y * 5) % math.min(13, levels) } end
            elseif ctype == 4 then px = function(x, y) return { sample(x, y, 0), ALPHAS[(x + 2 * y) % 7 + 1] } end
            else px = function(x, y) return { sample(x, y, 0), sample(x, y, 1), sample(x, y, 2), ALPHAS[(x + 2 * y) % 7 + 1] } end
            end
            return { w = w, h = h, ctype = ctype, px = px, depth = depth,
                     plte = ctype == 3 and PLTE or nil, trns = ctype == 3 and not no_trns and TRNS or nil }
        end

        -- The reduction worked out directly from the pixels (see cf_png's
        -- header for the rule: exact block means of the composited values,
        -- rounded half up; gray is each pixel's luma).
        local function reference(img, k, gray)
            local ct = img.ctype
            local color = not (ct == 0 or ct == 4)
            local nch = (gray or not color) and 1 or 3
            local scale = (ct == 4 or ct == 6) and 255 or 1
            local function contrib(x, y)
                local p = img.px(x, y)
                if ct == 0 then return { p[1] * 255 / (2 ^ img.depth - 1) } end
                if ct == 4 then return { p[1] * p[2] + 255 * (255 - p[2]) } end
                if ct == 2 then
                    if nch == 1 then return { luma(p[1], p[2], p[3]) } end
                    return { p[1], p[2], p[3] }
                end
                if ct == 6 then
                    local a = p[4]
                    local wa = 255 * (255 - a)
                    if nch == 1 then return { luma(p[1], p[2], p[3]) * a + wa } end
                    return { p[1] * a + wa, p[2] * a + wa, p[3] * a + wa }
                end
                local i = p[1]
                local a = img.trns and img.trns:byte(i + 1) or 255
                local rgb = {}
                for c = 1, 3 do
                    rgb[c] = math.floor((PLTE:byte(i * 3 + c) * a + 255 * (255 - a) + 127) / 255)
                end
                if nch == 1 then return { luma(rgb[1], rgb[2], rgb[3]) } end
                return rgb
            end
            local rw, rh = math.ceil(img.w / k), math.ceil(img.h / k)
            local out = {}
            for by = 0, rh - 1 do
                for bx = 0, rw - 1 do
                    local sums, n = {}, 0
                    for c = 1, nch do sums[c] = 0 end
                    for y = by * k, math.min(img.h, (by + 1) * k) - 1 do
                        for x = bx * k, math.min(img.w, (bx + 1) * k) - 1 do
                            local v = contrib(x, y)
                            for c = 1, nch do sums[c] = sums[c] + v[c] end
                            n = n + 1
                        end
                    end
                    local d = n * scale
                    for c = 1, nch do out[#out + 1] = string.char(math.floor((sums[c] + math.floor(d / 2)) / d)) end
                end
            end
            return table.concat(out), rw, rh, nch
        end

        local function withPng(img, extra)
            local o = {}
            for k, v in pairs(img) do o[k] = v end
            for k, v in pairs(extra or {}) do o[k] = v end
            return (makePng(o))
        end

        local function withReadChunk(n, fn)
            local old = pngmod.READ_CHUNK
            pngmod.READ_CHUNK = n
            local ok, err = pcall(fn)
            pngmod.READ_CHUNK = old
            if not ok then error(err, 0) end
        end

        local MIX = function(y) return (y * 3 + 1) % 5 end

        test(PNG_TESTS[1], function()
            local n = 0
            for _, ct in ipairs({ 0, 2, 3, 4, 6 }) do
                local img = image(ct, 23, 17)
                for _, filter in ipairs({ 0, 1, 2, 3, 4, MIX }) do
                    local data = withPng(img, { filter = filter, idat_size = 50 })
                    for _, k in ipairs({ 1, 2, 3, 5 }) do
                        for _, gray in ipairs({ false, true }) do
                            local want, rw, rh, nch = reference(img, k, gray)
                            local got, page = reduce(data, { k = k, gray = gray })
                            local what = ("ctype %d filter %s k %d gray %s"):format(ct, tostring(filter), k, tostring(gray))
                            assert(got, what .. ": " .. tostring(page))
                            eq(page.w, rw, what .. " width"); eq(page.h, rh, what .. " height")
                            eq(page.nch, nch, what .. " channels"); eq(page.scale, k, what .. " scale")
                            eq(page.pitch, rw * nch, what .. " pitch")
                            if got ~= want then
                                for i = 1, #want do
                                    if got:byte(i) ~= want:byte(i) then
                                        error(what .. ": byte " .. i .. " is " .. tostring(got:byte(i)) .. ", want " .. want:byte(i))
                                    end
                                end
                                error(what .. ": length " .. #got .. ", want " .. #want)
                            end
                            n = n + 1
                        end
                    end
                end
            end
            eq(n, 240, "cases")
            eq(pngmod._live, 0, "everything freed")
        end)

        test("png: bit depths 1, 2 and 4, gray and palette, match the reference", function()
            local n = 0
            for _, depth in ipairs({ 1, 2, 4 }) do
                for _, kind in ipairs({ { 0 }, { 3 }, { 3, true } }) do
                    -- widths: not a multiple of 8, 4, 2 or any k; and a multiple of 8
                    for _, w in ipairs({ 23, 26, 32 }) do
                        local img = image(kind[1], w, 13, depth, kind[2])
                        for _, filter in ipairs({ 0, 1, 2, 3, 4, MIX }) do
                            local data = withPng(img, { filter = filter, idat_size = 9 })
                            for _, k in ipairs({ 1, 2, 3, 4, 5, 8 }) do
                                for _, gray in ipairs(kind[1] == 3 and { false, true } or { true }) do
                                    local want, rw, rh, nch = reference(img, k, gray)
                                    local got, page = reduce(data, { k = k, gray = gray })
                                    local what = ("%d-bit ctype %d%s w %d filter %s k %d gray %s"):format(depth, kind[1],
                                        kind[2] and " (no tRNS)" or "", w, tostring(filter), k, tostring(gray))
                                    assert(got, what .. ": " .. tostring(page))
                                    eq(page.w, rw, what); eq(page.h, rh, what); eq(page.nch, nch, what)
                                    if got ~= want then
                                        for i = 1, #want do
                                            if got:byte(i) ~= want:byte(i) then
                                                error(what .. ": byte " .. i .. " is " .. tostring(got:byte(i)) .. ", want " .. want:byte(i))
                                            end
                                        end
                                        error(what .. ": length " .. #got .. ", want " .. #want)
                                    end
                                    n = n + 1
                                end
                            end
                        end
                    end
                end
            end
            eq(n, 3 * 3 * 6 * 6 * 5, "cases")
            eq(pngmod._live, 0, "everything freed")
        end)

        test("png: a page in memory is read from the string itself, the same bytes as a file", function()
            local img = image(3, 37, 21, 4)
            local data = withPng(img, { filter = MIX, idat_size = 64, before = { pngChunk("tEXt", ("t"):rep(300)) } })
            for _, k in ipairs({ 2, 3 }) do
                local got, page = reduce(nil, { k = k, gray = true }, 5, { bytes = data })
                eq(got, (reference(img, k, true)), "k " .. k .. ": " .. tostring(page))
            end
            -- cut off in memory: an error, nothing held
            local out, err = reduce(nil, { k = 2 }, 5, { bytes = data:sub(1, #data - 40) })
            eq(out, nil); assert(err:find("cut off", 1, true), err)
            eq(pngmod._live, 0)
        end)

        test(PNG_TESTS[2], function()
            local img = image(6, 19, 13)
            local want = reference(img, 2, false)
            local text = pngChunk("tEXt", "Comment\0" .. ("made for a test "):rep(3))
            local big = pngChunk("zTXt", ("z"):rep(1000))
            local empty_idat = pngChunk("IDAT", "")
            for _, idat in ipairs({ 1, 7, 50 }) do
                local data = withPng(img, { filter = MIX, idat_size = idat, before = { text, big }, after = { empty_idat, text } })
                -- an empty IDAT among the others, too
                local split = data:find("IDAT", 60, true)
                local data2 = data:sub(1, split - 5) .. empty_idat .. data:sub(split - 4)
                for _, rc in ipairs({ 1, 3, 5, 8, 13, 33, 4096 }) do
                    withReadChunk(rc, function()
                        for _, d in ipairs({ data, data2 }) do
                            for _, seek in ipairs({ true, false }) do
                                for _, piece in ipairs({ false, 2 }) do
                                    local src = source(d, piece or nil, seek)
                                    local got, err = reduce(d, { k = 2 }, nil, src)
                                    local what = ("idat %d, read %d, seek %s, piece %s"):format(idat, rc, tostring(seek), tostring(piece))
                                    eq(got, want, what .. ": " .. tostring(err))
                                    assert(src.biggest <= rc, what .. ": a read of " .. src.biggest)
                                    eq(src.closed, 1, what .. ": source closed")
                                end
                            end
                        end
                    end)
                end
            end
            eq(pngmod._live, 0, "everything freed")
        end)

        test(PNG_TESTS[3], function()
            local img = image(2, 41, 29)
            local data = withPng(img, { filter = MIX, idat_size = 100, before = { pngChunk("tEXt", ("t"):rep(500)) } })
            local path = os.tmpname()
            local f = assert(io.open(path, "wb")); f:write(data); f:close()
            withReadChunk(64, function()
                for _, gray in ipairs({ false, true }) do
                    local got, page = reduce(nil, { k = 3, gray = gray }, 4, path)
                    eq(got, (reference(img, 3, gray)), "gray " .. tostring(gray) .. ": " .. tostring(page))
                end
            end)
            eq(pngmod._live, 0, "file closed and buffers freed")
            local r, err = pngmod.open(path .. ".missing", { k = 1 })
            eq(r, nil); assert(err:find("cannot open", 1, true), err)
            os.remove(path)
            eq(pngmod._live, 0)
        end)

        test(PNG_TESTS[4], function()
            for _, case in ipairs({
                { pngHead(3000, 3000, 16, 2), "16-bit" }, { pngHead(3000, 3000, 8, 6, 1), "interlaced" },
                { pngHead(3000, 3000, 4, 2), "4-bit" }, { pngHead(3000, 3000, 16, 0), "16-bit" },
            }) do
                -- followed by plenty of image data that must never be read
                local data = case[1] .. pngChunk("IDAT", ("\0"):rep(100000))
                withReadChunk(33, function()
                    local src = source(data)
                    local r, err = pngmod.open(src, { k = 1 })
                    eq(r, nil, case[2]); assert(err:find("^unsupported") and err:find(case[2], 1, true), err)
                    eq(src.reads, 1, case[2] .. ": one read of the header")
                    eq(src.closed, 1, case[2] .. ": source closed")
                end)
                eq(pngmod._live, 0, case[2] .. ": nothing held")
            end
            -- a reduced image over the budget, refused before any image data is read
            local data = pngHead(6900, 4912, 8, 2) .. pngChunk("IDAT", ("\0"):rep(1000))
            withReadChunk(33, function()
                local src = source(data)
                local r, err = pngmod.open(src, { k = 1, max_bytes = 24 * 1048576 })
                eq(r, nil); assert(err:find("too large", 1, true), err)
                eq(src.reads, 1)
                -- k = 4 fits, and nothing is read past the header yet
                src = source(data)
                r = assert(pngmod.open(src, { k = 4, max_bytes = 24 * 1048576 }))
                eq(r.rw, 1725); eq(r.rh, 1228); eq(r.nch, 3); eq(r.row_bytes, 20701)
                eq(src.reads, 1)
                r:close(); r:close()
            end)
            eq(pngmod._live, 0)
        end)

        test(PNG_TESTS[5], function()
            local img = image(2, 13, 11)
            local good = withPng(img, { filter = MIX, idat_size = 40 })
            local rowlen = 13 * 3 + 1
            local stored = function(raw) return zlibStored(raw) end
            local function flipped(raw)   -- a data byte changed: only Adler-32 can tell
                local z = zlibStored(raw)
                local i = math.floor(#z / 2)
                return z:sub(1, i - 1) .. string.char((z:byte(i) + 1) % 256) .. z:sub(i + 1)
            end
            local idat_at = good:find("IDAT", 1, true)
            local cases = {
                { "cut mid-IDAT", good:sub(1, math.floor(#good / 2)), "cut off" },
                { "cut after IHDR", good:sub(1, 33), "cut off" },
                { "cut in an IDAT's CRC", good:sub(1, idat_at + 4 + 40 + 2), "cut off" },
                { "IDAT bytes changed, CRC not",
                  good:sub(1, idat_at + 23) .. string.char((good:byte(idat_at + 24) + 1) % 256) .. good:sub(idat_at + 25), "CRC" },
                { "IHDR CRC wrong", good:sub(1, 29) .. "\0\0\0\0" .. good:sub(34), "IHDR" },
                { "zlib data damaged, CRCs right", withPng(img, { filter = MIX, z = flipped }), "inflate failed" },
                { "bad filter byte", withPng(img, { filter = function(y) return y == 5 and 5 or 1 end }), "filter type 5" },
                { "image data short a row", withPng(img, { z = function(raw) return stored(raw:sub(1, #raw - rowlen)) end }), "ended early" },
                { "image data a row long", withPng(img, { z = function(raw) return stored(raw .. raw:sub(1, rowlen)) end }), "longer" },
                { "junk after the zlib stream", withPng(img, { z = function(raw) return stored(raw) .. "JUNK" end }), "after the end" },
                { "image data after the end", withPng(img, { after = { pngChunk("IDAT", "xyz") } }), "after the end" },
                { "no IDAT at all", pngHead(13, 11, 8, 2) .. pngChunk("IEND", ""), "ended early" },
                { "palette missing", withPng(image(3, 13, 11), { plte = false, trns = false }), "palette missing" },
                { "another IHDR", pngHead(13, 11, 8, 2) .. pngChunk("IHDR", ("\0"):rep(13)) .. good:sub(34), "unexpected IHDR" },
                { "not a PNG", "\255\216\255" .. ("x"):rep(100), "not a PNG" },
            }
            for _, case in ipairs(cases) do
                for _, rc in ipairs({ 7, 4096 }) do
                    withReadChunk(rc, function()
                        local src = source(case[2])
                        local out, err = reduce(case[2], { k = 2 }, 3, src)
                        eq(out, nil, case[1])
                        assert(type(err) == "string" and err:find(case[3], 1, true), case[1] .. ": " .. tostring(err))
                        eq(pngmod._live, 0, case[1] .. ": nothing held")
                        eq(src.closed, 1, case[1] .. ": source closed")
                    end)
                end
            end
            -- and the next good file still reads
            eq(reduce(good, { k = 2 }), (reference(img, 2, false)))
            eq(pngmod._live, 0)
        end)

        test(PNG_TESTS[6], function()
            local img = image(4, 31, 23)
            local data = withPng(img, { filter = MIX, idat_size = 33 })
            local want = reduce(data, { k = 3, gray = true })
            eq(want, (reference(img, 3, true)))
            withReadChunk(16, function()
                for _, rows in ipairs({ 1, 2, 7 }) do
                    local r = assert(pngmod.open(source(data), { k = 3 }))
                    local steps = 0
                    while true do
                        local res = r:step(rows)
                        assert(res ~= nil, "failed")
                        steps = steps + 1
                        if res then break end
                    end
                    assert(steps >= math.floor(23 / rows), "rows " .. rows .. ": " .. steps .. " steps")
                    local page = r:result()
                    eq(ffi.string(page.ptr, page.pitch * page.h), want, "rows " .. rows)
                    eq(r:step(1), true, "done stays done")
                    r:close()
                end
                -- close half way
                local src = source(data)
                local r = assert(pngmod.open(src, { k = 3 }))
                eq(r:step(5), false); eq(r:step(5), false)
                assert(pngmod._live > 0)
                r:close()
                eq(pngmod._live, 0, "freed on close")
                eq(src.closed, 1)
                local res, err = r:step(5)
                eq(res, nil); eq(err, "closed")
                eq(r:result(), nil)
            end)
        end)

        test(PNG_TESTS[7], function()
            local plain = noise(50000, 4) .. ("page "):rep(20000)
            for _, z in ipairs({ zlibStored(plain, 9999), zlibDeflate and zlibDeflate(plain) or zlibStored(plain) }) do
                local inf = assert(inflate.stream(#plain, { zlib = true }))
                local out = ffi.new("unsigned char[?]", #plain + 1)
                local got, pos = 0, 1
                while not inf.ended do
                    if inf:hungry() then
                        local piece = z:sub(pos, pos + 999)
                        pos = pos + #piece
                        assert(#piece > 0, "ran out of input")
                        -- the string stays alive in `piece` until it is all taken
                        assert(inf:give(ffi.cast("const unsigned char *", piece), #piece))
                        eq((inf:give(ffi.cast("const unsigned char *", piece), 1)), nil, "give while full")
                        while not inf:hungry() and not inf.ended do
                            local n = assert(inf:pull(out + got, math.min(777, #plain + 1 - got)))
                            got = got + n
                        end
                    end
                end
                assert(inf:finish()); inf:close(); inf:close()
                eq(ffi.string(out, got) == plain, true, "bytes")
            end
            -- a wrong Adler-32: zlib refuses it at the end
            local z = zlibStored(plain)
            z = z:sub(1, -2) .. string.char((z:byte(-1) + 1) % 256)
            local inf = assert(inflate.stream(#plain, { zlib = true }))
            local out = ffi.new("unsigned char[?]", #plain)
            assert(inf:give(ffi.cast("const unsigned char *", z), #z))
            local n, err = 0, nil
            repeat
                local r, e = inf:pull(out, #plain)
                if not r then err = e; break end
                n = r
            until n == 0
            inf:close()
            assert(err and err:find("incorrect data check", 1, true), tostring(err))
            -- raw deflate is still the default
            local raw_inf = assert(inflate.stream(5))
            eq((raw_inf:feed(zlibStored("hello"), function() return true end)), nil, "a zlib header is not raw deflate")
            raw_inf:close()
        end)
    end
end

-- The codec's side: shrinkPng (cf_png + emit), encodeReduced, fast_only,
-- readFile. Needs LuaJIT ffi, zlib and libturbojpeg.
do
    local codec = require("cf_codec")
    local has_ffi = pcall(require, "ffi")
    local t, terr
    if has_ffi then t, terr = codec._turbo() end
    local SHRINK_TESTS = {
        "shrinkPng: a 2000x1500 spread end to end: one page, or two in reading order, none upscaled",
        "shrinkPng: the 6900x4912 spread's factor, and colour split refused for memory",
        "convert: fast_only never takes the general path",
        "readFile: a page read back whole, and refused over the cap",
        "speed: reduce a 6900x4912 RGB PNG (printed, not checked)",
    }
    local inflate_ok = has_ffi and require("cf_inflate").available
    if not has_ffi or not inflate_ok or not t then
        local why = not has_ffi and "no ffi (plain Lua)" or (not inflate_ok and "zlib will not load") or tostring(terr)
        for _, n in ipairs(SHRINK_TESTS) do skip(n, why) end
    else
        local ffi, lib, K = t.ffi, t.lib, codec._K
        local S = { quality = 85, split = false, direction = "ltr" }
        local function with(over)
            local o = {}
            for k, v in pairs(S) do o[k] = v end
            for k, v in pairs(over or {}) do o[k] = v end
            return o
        end

        -- Width, height, gray (by its subsampling) and mean gray of a JPEG.
        local function look(jpeg)
            local dh = t.init(K.TJINIT_DECOMPRESS)
            assert(lib.tj3DecompressHeader(dh, jpeg, #jpeg) == 0)
            local w, h = lib.tj3Get(dh, K.TJPARAM_JPEGWIDTH), lib.tj3Get(dh, K.TJPARAM_JPEGHEIGHT)
            local gray = lib.tj3Get(dh, K.TJPARAM_SUBSAMP) == K.TJSAMP_GRAY
            local buf = ffi.new("unsigned char[?]", w * h)
            assert(lib.tj3Decompress8(dh, jpeg, #jpeg, buf, w, K.TJPF_GRAY) == 0)
            lib.tj3Destroy(dh)
            local sum = 0
            for i = 0, w * h - 1 do sum = sum + buf[i] end
            return w, h, gray, sum / (w * h)
        end

        local function shrinkAll(src, settings, bw, bh, gray)
            local obj, err = codec.shrinkPng(src, settings, bw, bh, gray)
            if not obj then return nil, err end
            local steps = 0
            while true do
                local res, serr = obj:step(100)
                steps = steps + 1
                if res == nil then return nil, serr end
                if res then break end
            end
            local outs, ferr = obj:finish()
            obj:close()
            return outs, ferr, obj, steps
        end

        -- 2000 x 1500 RGB: a dark red left half and a light blue right half.
        local spread_path
        local function spread()
            if spread_path then return spread_path end
            local row = ("\60\20\20"):rep(1000) .. ("\200\220\250"):rep(1000)
            local rows = {}
            for y = 1, 1500 do rows[y] = row end
            local data = makePng{ w = 2000, h = 1500, ctype = 2, rows = rows, z = zlibDeflate, idat_size = 65536 }
            spread_path = os.tmpname()
            local f = assert(io.open(spread_path, "wb")); f:write(data); f:close()
            return spread_path
        end

        test(SHRINK_TESTS[1], function()
            local bw, bh = 600, 800
            -- split off: the whole spread on its side, 800 x 600, from 1/2
            local outs, err, obj, steps = shrinkAll(spread(), with{}, bw, bh, false)
            assert(outs, err); eq(#outs, 1); eq(obj.k, 2); eq(obj.rw, 1000); eq(obj.rh, 750)
            assert(steps >= 8, "stepped in slices: " .. steps)
            local w, h, gray = look(outs[1])
            eq(w, 800); eq(h, 600); eq(gray, false, "colour")
            -- split on: two 533 x 800 halves from the full size (k = 1), in reading order
            for _, dir in ipairs({ "ltr", "rtl" }) do
                outs, err, obj = shrinkAll(spread(), with{ split = true, direction = dir }, bw, bh, true)
                assert(outs, err); eq(#outs, 2, dir); eq(obj.k, 1); eq(obj.nch, 1)
                local w1, h1, g1, m1 = look(outs[1])
                local w2, h2, g2, m2 = look(outs[2])
                eq(w1, 533); eq(h1, 800); eq(w2, 533); eq(h2, 800); eq(g1, true, "gray"); eq(g2, true, "gray")
                local dark, light
                if dir == "ltr" then dark, light = m1, m2 else dark, light = m2, m1 end
                assert(dark < 60 and light > 190, dir .. ": means " .. m1 .. ", " .. m2)
            end
            -- every output is within the box (sideways for a wide one) and none is upscaled
            local sizing = require("cf_sizing")
            for _, split in ipairs({ false, true }) do
                local settings = with{ split = split }
                local o = sizing.outputs(2000, 1500, settings, bw, bh)
                outs = assert(shrinkAll(spread(), settings, bw, bh, true))
                for i, p in ipairs(o) do
                    local w2, h2 = look(outs[i])
                    eq(w2, p.out_w); eq(h2, p.out_h)
                    assert(w2 <= p.w and h2 <= p.h, "upscaled")
                end
            end
            eq(require("cf_png")._live, 0, "everything freed")
        end)

        test(SHRINK_TESTS[2], function()
            local path = os.tmpname()
            local f = assert(io.open(path, "wb")); f:write(pngHead(6900, 4912, 8, 2)); f:close()
            local cases = {
                { false, true, 4, 1725, 1228, 1 }, { false, false, 4, 1725, 1228, 3 },
                { true, true, 2, 3450, 2456, 1 },
            }
            for _, c in ipairs(cases) do
                local obj = assert(codec.shrinkPng(path, with{ split = c[1] }, 1236, 1648, c[2]))
                eq(obj.k, c[3]); eq(obj.rw, c[4]); eq(obj.rh, c[5]); eq(obj.nch, c[6])
                obj:close()
            end
            -- colour and split: 3450 x 2456 x 3 = 25.4 MB, over the 24 MB budget
            local obj, err = codec.shrinkPng(path, with{ split = true }, 1236, 1648, false)
            eq(obj, nil); assert(err:find("too large", 1, true), err)
            -- 16-bit: refused from the header
            f = assert(io.open(path, "wb")); f:write(pngHead(6900, 4912, 16, 2)); f:close()
            obj, err = codec.shrinkPng(path, with{}, 1236, 1648, true)
            eq(obj, nil); assert(err:find("^unsupported"), err)
            os.remove(path)
            eq(require("cf_png")._live, 0)
        end)

        test(SHRINK_TESTS[3], function()
            local rendered = 0
            codec._deps.render = function() rendered = rendered + 1; return nil, "no" end
            -- a PNG
            local png = makePng{ w = 4, h = 4, ctype = 0, px = function() return { 9 } end }
            local out, err = codec.convert(png, S, 2, 2, true, { fast_only = true })
            eq(out, nil); assert(err)
            -- a JPEG the fast path won't take (garbage after a good header) is not rendered
            local jpeg = "\255\216\255\192\0\17\8\0\100\0\100\3\1\34\0\2\17\1\3\17\1" .. ("x"):rep(50)
            out, err = codec.convert(jpeg, S, 10, 10, true, { fast_only = true })
            eq(out, nil); assert(err)
            -- with the fast path off
            codec._deps.no_fast = true
            out, err = codec.convert(jpeg, S, 10, 10, true, { fast_only = true })
            eq(out, nil); assert(err:find("off", 1, true), err)
            eq(rendered, 0, "never the general path")
            codec._deps = {}
        end)

        test(SHRINK_TESTS[4], function()
            local path = os.tmpname()
            local data = noise(3 * 1048576 + 123, 8)
            local f = assert(io.open(path, "wb")); f:write(data); f:close()
            eq(codec.readFile(path, 4 * 1048576) == data, true, "bytes")
            local out, err = codec.readFile(path, 3 * 1048576)
            eq(out, nil); assert(err:find("too large", 1, true), err)
            out, err = codec.readFile(path .. ".missing", 100)
            eq(out, nil); assert(err)
            os.remove(path)
        end)

        if jit then
            test(SHRINK_TESTS[5], function()
                -- 6900 x 4912 RGB, every filter type in turn, 25/64 of it noise,
                -- compressed with zlib at level 1: about the real page's 40 MB.
                local w, h = 6900, 4912
                local rowlen = w * 3 + 1
                local n = rowlen * h
                local raw = ffi.new("unsigned char[?]", n)
                local x = 12345
                for y = 0, h - 1 do
                    local o = y * rowlen
                    raw[o] = y % 5
                    for i = 1, rowlen - 1 do
                        x = (x * 69069 + 1) % 4294967296   -- exact in doubles
                        raw[o + i] = (i % 64 < 39) and 0 or math.floor(x / 16777216)
                    end
                end
                local z = zlibDeflate(ffi.string(raw, n), 1)
                raw = nil
                local path = os.tmpname()
                local f = assert(io.open(path, "wb"))
                f:write("\137PNG\r\n\026\n", pngChunk("IHDR", be32(w) .. be32(h) .. "\8\2\0\0\0"))
                for i = 1, #z, 1048576 do f:write(pngChunk("IDAT", z:sub(i, i + 1048575))) end
                f:write(pngChunk("IEND", ""))
                f:close()
                local size = #z
                z = nil
                collectgarbage()
                local clock = os.clock
                for _, gray in ipairs({ true, false }) do
                    local t0 = clock()
                    local obj = assert(codec.shrinkPng(path, S, 1236, 1648, gray))
                    local rows = math.floor(1048576 / obj.row_bytes)
                    local slices, worst = 0, 0
                    while true do
                        local s0 = clock()
                        local res, err = obj:step(rows)
                        worst = math.max(worst, clock() - s0)
                        slices = slices + 1
                        assert(res ~= nil, err)
                        if res then break end
                    end
                    local t1 = clock()
                    local outs = assert(obj:finish())
                    local t2 = clock()
                    print(("     6900x4912 RGB PNG (%.1f MB), gray %s: reduced at 1/%d to %dx%d in %.2f s"
                        .. " (%d slices of %d rows, the longest %.0f ms), encoded in %.2f s, %d KB")
                        :format(size / 1048576, tostring(gray), obj.k, obj.rw, obj.rh, t1 - t0, slices, rows,
                                worst * 1000, t2 - t1, math.ceil(#outs[1] / 1024)))
                end
                os.remove(path)
            end)
        else
            skip(SHRINK_TESTS[5], "only timed under LuaJIT")
        end

        if spread_path then os.remove(spread_path) end
    end
end

------------------------------------------------------------------------
-- Task 7: the job runner, driven with fakes (no network, no KOReader)
------------------------------------------------------------------------
do
    local job = require("cf_job")

    local function copyList(t)
        local out = {}
        for i, v in ipairs(t or {}) do out[i] = v end
        return out
    end

    -- An in-memory filesystem. Writing needs the parent folder to exist.
    local function makeFs(free)
        local fs = { files = {}, dirs = { ["/books"] = true }, free = free }
        function fs.exists(p) return fs.files[p] ~= nil or fs.dirs[p] ~= nil end
        fs.touched, fs.made = {}, {}   -- every path written or moved to; every folder made
        function fs.mkdir(p) fs.dirs[p] = true; fs.made[#fs.made + 1] = p; return true end
        function fs.list(p)
            local out, pre = {}, p .. "/"
            for k in pairs(fs.files) do
                if k:sub(1, #pre) == pre and not k:find("/", #pre + 1, true) then out[#out + 1] = k:sub(#pre + 1) end
            end
            table.sort(out)
            return out
        end
        function fs.read(p) return fs.files[p] end
        -- fs.biggest: the longest string ever written (the state file and the
        -- fake pack's output aside).
        fs.biggest = 0
        local function note(p, d)
            if not p:find(job.STATE_FILE, 1, true) and not p:find(job.PACK_FILE, 1, true) then fs.biggest = math.max(fs.biggest, #d) end
        end
        function fs.write(p, d)
            assert(type(d) == "string", "write of a non-string")
            if fs.fail_write and fs.fail_write(p) then error("disk exploded") end
            local dir = p:match("^(.*)/[^/]*$")
            if dir and not fs.dirs[dir] then return nil, "no such folder" end
            note(p, d)
            fs.files[p] = d
            fs.touched[p] = true
            return true
        end
        function fs.append(p, d)
            assert(type(d) == "string", "append of a non-string")
            if fs.fail_write and fs.fail_write(p) then error("disk exploded") end
            if not fs.files[p] then return nil, "no such file" end
            note(p, d)
            fs.appends = (fs.appends or 0) + 1
            fs.files[p] = fs.files[p] .. d
            fs.touched[p] = true
            return true
        end
        function fs.size(p) return fs.files[p] and #fs.files[p] end
        function fs.head(p, n) return fs.files[p] and fs.files[p]:sub(1, n) end
        function fs.rename(a, b)
            if fs.cross_device and a:match("^(.*)/") ~= b:match("^(.*)/") then return nil, "cross-device" end
            if not fs.files[a] then return nil, "missing " .. a end
            fs.files[b], fs.files[a] = fs.files[a], nil
            fs.touched[b] = true
            return true
        end
        -- The real fs.move's steps: rename, else copy to .part, rename, remove.
        -- fs.fail_copy makes the copy fail after the .part is written.
        function fs.move(a, b)
            local ok, err = fs.rename(a, b)
            if ok then return true end
            if not fs.files[a] then return nil, err end
            local part = b .. ".part"
            fs.files[part] = fs.files[a]; fs.touched[part] = true
            if fs.fail_copy then fs.files[part] = nil; return nil, "copy: disk full" end
            fs.files[b], fs.files[part] = fs.files[part], nil
            fs.touched[b] = true
            fs.files[a] = nil
            return true
        end
        function fs.remove(p) fs.files[p] = nil; return true end
        function fs.removeTree(p)
            for k in pairs(fs.files) do if k == p or k:sub(1, #p + 1) == p .. "/" then fs.files[k] = nil end end
            for k in pairs(fs.dirs) do if k == p or k:sub(1, #p + 1) == p .. "/" then fs.dirs[k] = nil end end
            return true
        end
        function fs.freeSpace() return fs.free end
        return fs
    end

    -- A server for one zip: serves ranges, honours If-Range, and can fail a
    -- chosen request (1-based). fail_at[n] is an error string (a final
    -- failure) or { err, retry } with retry as cf_fetch.attempt gives it.
    local NET = function(detail) return { "network: " .. (detail or "timeout"), { kind = "network" } } end
    local RATE = function(after) return { "network: rate limited", { kind = "ratelimit", after = after } } end
    local function makeServer(zip, etag)
        local s = { zip = zip, etag = etag or '"e1"', requests = {}, fail_at = {} }
        function s.fetch(url, first, last, user, pass, validator)
            local n = #s.requests + 1
            s.requests[n] = { url = url, first = first, last = last, user = user, pass = pass, validator = validator }
            if s.on_request then s.on_request(n) end
            local f = s.fail_at[n]
            if type(f) == "table" then return nil, f[1], f[2] end
            if f then return nil, f end
            if validator and validator ~= s.etag then return nil, "changed" end
            if s.norange then return nil, validator and "changed" or "norange" end
            local total = #s.zip
            local a, b
            if first == nil then a, b = math.max(0, total - last), total - 1 else a, b = first, math.min(last, total - 1) end
            local body = s.zip:sub(a + 1, b + 1)
            if first ~= nil then s.biggest = math.max(s.biggest or 0, #body) end   -- the tail aside
            return body, { total = total, etag = s.etag }
        end
        return s
    end

    local function fakeConvert(data) return { "fit:" .. data } end
    local function fakeProbe() return "jpeg", 10, 10, false end

    local USER, PASS = string.rep("u", 5), string.rep("q", 7)
    local DEST, WORK = "/books/Saga.cbz", "/books/Saga.comicfit"

    -- One environment: fs, server, a fake scheduler for deps.schedule (a
    -- virtual clock: each step runs the earliest task, ties in the order they
    -- were scheduled, and every delay asked for is recorded), and records of
    -- progress, on_done, pack calls and standby.
    local function makeEnv(opts)
        opts = opts or {}
        local env = { queue = {}, now = 0, seq = 0, delays = {}, unscheduled = 0,
                      done = {}, progress = {}, packs = {}, standby = 0, standby_calls = 0, logs = {}, online = true }
        env.fs = opts.fs or makeFs(opts.free)
        env.server = opts.server
        env.deps = {
            schedule = function(fn, delay)
                assert(type(fn) == "function", "schedule of a non-function")
                delay = delay or 0
                assert(delay >= 0, "negative delay")
                env.delays[#env.delays + 1] = delay
                env.seq = env.seq + 1
                env.queue[#env.queue + 1] = { fn = fn, at = env.now + delay, seq = env.seq }
            end,
            unschedule = (opts.unschedule ~= false) and function(fn)
                for i = #env.queue, 1, -1 do
                    if env.queue[i].fn == fn then table.remove(env.queue, i); env.unscheduled = env.unscheduled + 1 end
                end
            end or nil,
            fetch = function(...) return env.server.fetch(...) end,
            inflate = opts.inflate or function() return nil, "inflate not expected" end,
            inflater = opts.inflater or function() return nil, "inflater not expected" end,
            convert = (opts.convert == nil) and fakeConvert or opts.convert,
            probe = opts.probe or fakeProbe,
            -- Big PNGs and JPEGs read back from disk: off unless a test
            -- gives a stand-in (the real ones read real files).
            shrink = opts.shrink or false,
            readBig = opts.readBig or function(p) return env.fs.files[p] end,
            clock = function() return env.now end,
            fs = env.fs,
            pack = function(work, names, extras, out)
                env.packs[#env.packs + 1] = { work = work, names = copyList(names), extras = copyList(extras), out = out }
                local parts = {}
                for _, n in ipairs(names) do
                    local d = env.fs.files[work .. "/" .. n]
                    if not d then return nil, "missing " .. n end
                    parts[#parts + 1] = n .. "=" .. d
                end
                for _, n in ipairs(extras) do
                    local d = env.fs.files[work .. "/" .. n]
                    if not d then return nil, "missing " .. n end
                    parts[#parts + 1] = n .. "=" .. d
                end
                return env.fs.write(out, table.concat(parts, "\n"))
            end,
            online = function()
                if type(env.online) == "function" then return env.online() end
                return env.online
            end,
            standby = function(prevent)
                env.standby_calls = env.standby_calls + 1
                env.standby = env.standby + (prevent and 1 or -1)
                env.max_standby = math.max(env.max_standby or 0, env.standby)
            end,
            screen = function() return 1236, 1648, false end,
            log = function(m) env.logs[#env.logs + 1] = m end,
        }
        function env.start(over)
            local ctx = {
                url = "https://h/opds/download/5/cbz/", username = USER, password = PASS,
                dest_path = DEST, settings = {}, title = "Saga", authors = { "BKV" },
                on_progress = function(d, t) env.progress[#env.progress + 1] = { d, t } end,
                on_done = function(p, r, f, info) env.done[#env.done + 1] = { path = p, reason = r, failures = f, info = info } end,
                deps = env.deps,
            }
            for k, v in pairs(over or {}) do ctx[k] = v end
            env.handle = job.start(ctx)
            return env.handle
        end
        function env.step()
            local best
            for i, t in ipairs(env.queue) do
                if not best or t.at < env.queue[best].at or (t.at == env.queue[best].at and t.seq < env.queue[best].seq) then best = i end
            end
            if not best then return false end
            local t = table.remove(env.queue, best)
            env.now = t.at
            t.fn()
            return true
        end
        -- Every delay above zero asked of the scheduler: the retry waits.
        function env.waits()
            local out = {}
            for _, d in ipairs(env.delays) do if d > 0 then out[#out + 1] = d end end
            return out
        end
        -- Steps until the job is waiting to retry (or the queue is empty).
        function env.stepUntilWaiting()
            local n = 0
            while not env.handle:isWaiting() do
                if not env.step() then return false end
                n = n + 1; assert(n < 10000, "runaway job")
            end
            return true
        end
        function env.drain()
            local n = 0
            while env.step() do
                n = n + 1
                assert(n < 200000, "runaway job")
            end
            return n
        end
        function env.packedNames() return env.packs[#env.packs].names end
        function env.workFiles() return env.fs.list(WORK) end
        return env
    end

    local function page(name, n) return { name = name, data = name .. ":" .. ("x"):rep(n or 90) } end

    -- Runs fn with smaller batch/entry limits, restoring them after.
    local function withLimits(batch, entry, fn)
        local ob, oe = job.MAX_BATCH, job.MAX_ENTRY
        job.MAX_BATCH, job.MAX_ENTRY = batch or ob, entry or oe
        local ok, err = pcall(fn)
        job.MAX_BATCH, job.MAX_ENTRY = ob, oe
        if not ok then error(err, 0) end
    end

    local function noSecretsIn(env)
        for _, m in ipairs(env.logs) do
            assert(not m:find(USER, 1, true) and not m:find(PASS, 1, true), "login in a log line: " .. m)
        end
        for p, d in pairs(env.fs.files) do
            assert(not d:find(PASS, 1, true) and not d:find(USER, 1, true), "login in " .. p)
        end
    end

    -- Eight pages stored out of order; with a 300-byte batch limit they make
    -- four batches of two entries.
    local EIGHT = { page("08.jpg"), page("3.jpg"), page("1.jpg"), page("7.jpg"),
                    page("2.jpg"), page("6.jpg"), page("4.jpg"), page("5.jpg") }

    test("job: work folder name", function()
        eq(job.workDir("/b/Saga.cbz"), "/b/Saga.comicfit")
        eq(job.workDir("/b/x.CBZ"), "/b/x.comicfit")
        eq(job.workDir("/b/x.zip"), "/b/x.zip.comicfit")
        eq(job.STATE_FILE, "comicfit-state.lua")
    end)

    test("job: work folder name with a work root", function()
        local root = "/cache/comicfit"
        local w = job.workDir("/books/Saga.cbz", root)
        eq(w, job.workDir("/books/Saga.cbz", root), "same dest, same folder")
        assert(w:match("^/cache/comicfit/Saga%-%x%x%x%x%x%x%x%x%.comicfit$"), w)
        eq(job.workDir("/books/Saga.CBZ", root):match("^/cache/comicfit/Saga%-"), "/cache/comicfit/Saga-")
        assert(job.workDir("/books/Saga.cbz", root) ~= job.workDir("/other/Saga.cbz", root), "same name, different folders")
        eq(job.workDir("/books/Saga.cbz", root .. "/"), w, "trailing slash")
        -- a known value pins the hash (djb2 of the path, 32 bits), the same on every Lua
        eq(job.workDir("a", root), "/cache/comicfit/a-0002b606.comicfit")
        local s = job.workDir("/books/R959my: a/b*c?.cbz", root)
        assert(s:match("^/cache/comicfit/[A-Za-z0-9 ._%-]+%.comicfit$"), s)
        eq(s:match("^/cache/comicfit/(.-)%-%x+%.comicfit$"), "b_c_")
        local long = job.workDir("/books/" .. ("x"):rep(200) .. ".cbz", root)
        eq(long:match("^/cache/comicfit/(x+)%-"), ("x"):rep(80))
        -- no root: the old place, next to the destination
        eq(job.workDir("/b/Saga.cbz", nil), "/b/Saga.comicfit")
        eq(job.workDir("/b/x.CBZ", false), "/b/x.comicfit")
    end)

    test("job: free space rule", function()
        local fs = makeFs(2 * 1000 + job.RESERVE_BYTES)
        eq(job.freeSpaceOk("/books", 1000, fs), true)
        local ok, needed, free = job.freeSpaceOk("/books", 1001, fs)
        eq(ok, false); eq(needed, 2002 + job.RESERVE_BYTES); eq(free, 2000 + job.RESERVE_BYTES)
        eq(job.freeSpaceOk("/books", 1001, fs, 2), true)
        eq(job.freeSpaceOk("/books", 1e12, makeFs(nil)), true)   -- unknown free space passes
    end)

    test("job: free space rule, more copies", function()
        local fs = makeFs(3 * 1000 + job.RESERVE_BYTES)
        eq(job.freeSpaceOk("/books", 1000, fs, 0, 1), true)
        eq(job.freeSpaceOk("/books", 1600, fs, 0, 1), true)
        eq(job.freeSpaceOk("/books", 2800, fs, 0, 1), true)
        eq(job.freeSpaceOk("/books", 3001, fs, 0, 1), false)
    end)

    test("job: open reads the index and plans", function()
        local srv = makeServer(makeZip{ page("2.jpg"), page("10.jpg"), page("1.jpg") })
        local plan, meta, n = assert(job.open("https://h/a", USER, PASS, { fetch = srv.fetch }))
        eq(#plan.pages, 3); eq(plan.pages[3].name, "10.jpg"); eq(meta.etag, '"e1"'); eq(n, #srv.zip)
        eq(#srv.requests, 1); eq(srv.requests[1].first, nil); eq(srv.requests[1].last, 65536)
    end)

    test("job: a full run packs pages in natural order and calls on_done once", function()
        local z = makeZip{ page("10.jpg"), page("2.jpg"), {name = "notes.txt", data = "hello"}, page("1.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        env.fs.files[DEST] = "an older file"
        env.start()
        eq(#env.done, 0, "on_done before any step")
        eq(env.standby, 1, "standby prevented from start")
        env.drain()
        eq(#env.done, 1, "on_done calls")
        eq(env.done[1].path, DEST); eq(env.done[1].reason, nil); eq(env.done[1].failures, 0)
        eq(#env.packs, 1)
        local names = env.packedNames()
        eq(#names, 3); eq(names[1], "0001.jpg"); eq(names[2], "0002.jpg"); eq(names[3], "0003.jpg")
        eq(env.packs[1].extras[1], "ComicInfo.xml")
        local out = env.fs.files[DEST]
        assert(out ~= "an older file", "dest replaced")
        assert(out:find("0001.jpg=fit:1.jpg:", 1, true)); assert(out:find("0003.jpg=fit:10.jpg:", 1, true))
        assert(out:find("<Title>Saga</Title>", 1, true), "ComicInfo.xml written from ctx")
        assert(out:find("<Writer>BKV</Writer>", 1, true))
        eq(env.fs.exists(WORK), false, "work folder removed")
        eq(#env.fs.list(WORK), 0)
        eq(env.standby, 0, "standby allowed again"); eq(env.handle:isRunning(), false)
        -- every request after the first carries the validator; the login is passed through
        local r = env.server.requests
        eq(r[1].validator, nil); for i = 2, #r do eq(r[i].validator, '"e1"') end
        eq(r[1].user, USER); eq(r[1].pass, PASS)
        noSecretsIn(env)
        env.handle:cancel(); env.drain(); eq(#env.done, 1, "cancel after the end does nothing")
    end)

    -- The two timing lines finish() logs: where the job's time went.
    local function timingLines(env)
        local a, b
        for _, m in ipairs(env.logs) do
            if m:find("^comicfit: timing: total") then a = m
            elseif m:find("^comicfit: timing: write") then b = m end
        end
        return a, b
    end

    test("job: the timing lines count requests, bytes and small requests, with a clock that moves", function()
        local z = makeZip{ page("1.jpg", 300000), page("2.jpg", 300000), page("3.jpg", 10) }
        local env = makeEnv{ server = makeServer(z) }
        local requests, bytes, small = 0, 0, 0
        local fetch = env.deps.fetch
        env.deps.fetch = function(url, first, last, ...)
            local body, m, retry = fetch(url, first, last, ...)
            requests = requests + 1
            if (last - (first or 0) + 1) < 262144 then small = small + 1 end
            if body then bytes = bytes + #body end
            return body, m, retry
        end
        local t = 0
        env.deps.clock = function() t = t + 0.01; return t end   -- every look at the clock takes 10 ms
        env.start(); env.drain()
        eq(env.done[1].failures, 0)
        local a, b = timingLines(env)
        assert(a and b, "both timing lines logged")
        local n, mb, s = a:match("fetch [%d%.]+ s %((%d+) requests, ([%d%.]+) MB; (%d+) small")
        eq(tonumber(n), requests, "request count"); eq(tonumber(s), small, "small request count")
        eq(mb .. " MB", string.format("%.1f MB", bytes / 1048576), "bytes received")
        assert(a:find("inflate [%d%.]+ s; convert [%d%.]+ s; shrink [%d%.]+ s %(0 slices%)"), a)
        assert(b:find("%d+ saves"), b); assert(b:find("gc [%d%.]+ s %(%d+%)"), b)
        assert(b:find("pack [%d%.]+ s; move [%d%.]+ s; other [%d%.]+ s"), b)
        assert(not b:find("other %-"), "other is never negative")
        eq(tonumber(b:match("%((%d+) saves%)")) >= 4, true, "a save per page, and the first")
        noSecretsIn(env)
    end)

    test("job: other is clamped at zero and a failed job logs its timing too", function()
        local z = makeZip{ page("1.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        local first = true
        env.deps.clock = function()   -- runs backwards after the start
            if first then first = false; return 100 end
            return 0
        end
        env.start({ url = "https://h/opds/download/5/cbz/" })
        env.handle:cancel(); env.drain()
        local a, b = timingLines(env)
        assert(a and b, "timing logged on the stop path too")
        assert(b:find("other 0.0 s", 1, true), b)
    end)

    -- The kept connection (cf_fetch) goes with the job, however it ends.
    test("job: the fetch connection is closed when a job ends: done, cancelled, failed", function()
        local z = makeZip{ page("1.jpg"), page("2.jpg") }
        -- done
        local env = makeEnv{ server = makeServer(z) }
        local closes = 0
        env.deps.fetchClose = function() closes = closes + 1 end
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(closes, 1, "closed once on success")
        -- cancelled while running
        env = makeEnv{ server = makeServer(z) }
        closes = 0
        env.deps.fetchClose = function() closes = closes + 1 end
        env.start(); env.step(); env.step()
        eq(closes, 0, "kept while the job runs")
        env.handle:cancel(); env.drain()
        eq(env.done[1].reason, "cancelled"); eq(closes, 1, "closed on cancel")
        -- cancelled while waiting to retry, and a final failure
        env = makeEnv{ server = makeServer(z) }
        env.server.fail_at[1] = NET()
        closes = 0
        env.deps.fetchClose = function() closes = closes + 1 end
        env.start(); env.stepUntilWaiting()
        env.handle:suspend(); env.drain()
        eq(env.done[1].reason, "suspended"); eq(closes, 1, "closed on suspend")
        env = makeEnv{ server = makeServer(z) }
        env.server.fail_at[1] = "auth"
        closes = 0
        env.deps.fetchClose = function() error("a failing close changes nothing") end
        env.start(); env.drain()
        eq(env.done[1].reason, "auth", "a close that raises is ignored")
    end)

    test("job: the timing line counts connections, and the reuse state is logged once", function()
        local z = makeZip{ page("1.jpg"), page("2.jpg"), page("3.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        local conns = 7
        local fetch = env.deps.fetch
        env.deps.fetch = function(...)
            if #env.server.requests == 0 then conns = conns + 1 end   -- one, then kept
            return fetch(...)
        end
        env.deps.fetchConnections = function() return conns end
        env.deps.fetchReuse = function(url) assert(url:find("^https://h/")); return true end
        env.start(); env.drain()
        local a = timingLines(env)
        local n, c = a:match("%((%d+) requests, (%d+) connections, [%d%.]+ MB;")
        eq(tonumber(n), #env.server.requests, a); assert(tonumber(n) >= 2, a); eq(tonumber(c), 1, a)
        local function count(text)
            local k = 0
            for _, m in ipairs(env.logs) do if m:find(text, 1, true) then k = k + 1 end end
            return k
        end
        eq(count("requests share one kept connection"), 1)
        -- without the counter, the line is as before; off says why
        env = makeEnv{ server = makeServer(z) }
        env.deps.fetchReuse = function() return false, "a proxy is set" end
        env.start(); env.drain()
        a = timingLines(env)
        assert(a:find("%(%d+ requests, [%d%.]+ MB;"), a)
        eq(count("one connection per request (a proxy is set)"), 1)
        noSecretsIn(env)
    end)

    -- Work files outside the library: with a work root, nothing but the
    -- finished file (or its .part) is ever written under the destination's folder.
    local ROOT = "/cache/comicfit"
    local function underBooks(env)
        local bad = {}
        for p in pairs(env.fs.touched) do
            if p:sub(1, 7) == "/books/" and p ~= DEST and p ~= DEST .. ".part" then bad[#bad + 1] = p end
        end
        return bad
    end

    test("job: with a work root the work folder stays out of the library", function()
        local z = makeZip{ page("2.jpg"), page("1.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        env.deps.work_root = ROOT
        local work = job.workDir(DEST, ROOT)
        env.start()
        eq(env.handle.work_dir, work)
        env.drain()
        eq(env.done[1].path, DEST); eq(env.done[1].reason, nil)
        eq(#underBooks(env), 0, "files written under the library: " .. table.concat(underBooks(env), ", "))
        eq(env.fs.touched[DEST], true)
        assert(env.fs.files[DEST]:find("0001.jpg=fit:1.jpg:", 1, true))
        eq(env.packs[1].work, work); eq(env.packs[1].out, work .. "/" .. job.PACK_FILE)
        eq(env.fs.exists(work), false, "work folder removed")
        eq(env.fs.exists(WORK), false)
        eq(env.fs.made[1], ROOT, "work root made first"); eq(env.fs.made[2], work)
    end)

    test("job: a work root is checked for free space, and so is the destination", function()
        local z = makeZip{ page("2.jpg"), page("1.jpg") }
        local seen = {}
        local env = makeEnv{ server = makeServer(z) }
        env.deps.work_root = ROOT
        env.fs.freeSpace = function(dir) seen[#seen + 1] = dir; return 0 end
        env.start(); env.drain()
        eq(env.done[1].reason, "space")
        eq(seen[1], ROOT, "work root checked first")
        -- the work root has room but the destination does not
        seen = {}
        local env2 = makeEnv{ server = makeServer(z) }
        env2.deps.work_root = ROOT
        env2.fs.freeSpace = function(dir) seen[#seen + 1] = dir; return dir == ROOT and 1e12 or 0 end
        env2.start(); env2.drain()
        eq(env2.done[1].reason, "space"); eq(seen[1], ROOT); eq(seen[2], "/books")
        eq(#env2.fs.list(job.workDir(DEST, ROOT)), 0, "nothing written")
    end)

    test("job: when the rename fails the file is copied through a .part", function()
        local z = makeZip{ page("2.jpg"), page("1.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        env.deps.work_root = ROOT
        env.fs.cross_device = true
        env.fs.files[DEST] = "an older file"
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(env.done[1].reason, nil)
        assert(env.fs.files[DEST]:find("0001.jpg=fit:1.jpg:", 1, true))
        eq(env.fs.files[DEST .. ".part"], nil, "no .part left")
        eq(env.fs.exists(job.workDir(DEST, ROOT)), false)
        eq(#underBooks(env), 0)
        eq(env.fs.touched[DEST .. ".part"], true, "the copy went through .part")
    end)

    test("job: a failed copy reports the failure and leaves nothing in the library", function()
        local z = makeZip{ page("2.jpg"), page("1.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        env.deps.work_root = ROOT
        env.fs.cross_device, env.fs.fail_copy = true, true
        env.fs.files[DEST] = "an older file"
        env.start(); env.drain()
        eq(env.done[1].path, nil); assert(env.done[1].reason:find("pack: copy", 1, true), tostring(env.done[1].reason))
        eq(env.fs.files[DEST], "an older file", "the old file is untouched")
        eq(env.fs.files[DEST .. ".part"], nil)
        eq(#underBooks(env), 0)
        eq(env.handle:isRunning(), false)
    end)

    test("job: an old work folder next to the destination goes only if it has our state file", function()
        local z = makeZip{ page("2.jpg"), page("1.jpg") }
        -- with the state file: removed when a job starts
        local env = makeEnv{ server = makeServer(z) }
        env.deps.work_root = ROOT
        env.fs.dirs[WORK] = true
        env.fs.files[WORK .. "/" .. job.STATE_FILE] = "return {}"
        env.fs.files[WORK .. "/0001a.jpg"] = "page"
        env.start()
        eq(env.fs.exists(WORK), false, "old folder removed")
        eq(env.fs.files[WORK .. "/0001a.jpg"], nil)
        env.drain()
        eq(env.done[1].path, DEST)
        -- without it: left alone
        local env2 = makeEnv{ server = makeServer(z) }
        env2.deps.work_root = ROOT
        env2.fs.dirs[WORK] = true
        env2.fs.files[WORK .. "/mine.txt"] = "not ours"
        env2.start(); env2.drain()
        eq(env2.done[1].path, DEST)
        eq(env2.fs.files[WORK .. "/mine.txt"], "not ours"); eq(env2.fs.exists(WORK), true)
        -- with no work root the old folder is the work folder, so it is not "leftover"
        local env3 = makeEnv{ server = makeServer(z) }
        env3.start(); env3.drain()
        eq(env3.done[1].path, DEST)
    end)

    test("job: resume finds the same folder under the work root", function()
        local z = makeZip{ page("2.jpg"), page("1.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        env.deps.work_root = ROOT
        env.start()
        while #env.fs.list(job.workDir(DEST, ROOT)) < 3 do assert(env.step()) end
        env.handle:cancel(); env.drain()
        eq(env.done[1].reason, "cancelled")
        local work = job.workDir(DEST, ROOT)
        assert(env.fs.files[work .. "/" .. job.STATE_FILE], "state kept in the work root")
        env.done = {}
        env.start(); env.drain()
        eq(env.done[1].path, DEST)
        local resumed = false
        for _, m in ipairs(env.logs) do if m:find("resuming", 1, true) then resumed = true end end
        eq(resumed, true)
    end)

    test("fs.move: renames, else copies in chunks through a .part, else cleans up", function()
        local fs = job._defaultFs()
        local base = os.tmpname()
        local src, dst = base .. ".src", base .. ".dst"
        local function put(p, d) local f = assert(io.open(p, "wb")); f:write(d); f:close() end
        local function get(p) local f = io.open(p, "rb"); if not f then return nil end; local d = f:read("*a"); f:close(); return d end
        local big = ("0123456789"):rep(60000)   -- 600 kB: more than one chunk
        -- plain rename
        put(src, big)
        assert(fs.move(src, dst)); eq(get(src), nil); eq(get(dst), big)
        os.remove(dst)
        -- rename fails (cross-device): copy through .part
        put(src, big)
        local real, renames = fs.rename, {}
        fs.rename = function(a, b)
            renames[#renames + 1] = b
            if a == src then return nil, "cross-device" end
            return real(a, b)
        end
        eq(fs.move(src, dst), true); eq(get(src), nil); eq(get(dst), big); eq(get(dst .. ".part"), nil)
        os.remove(dst)
        -- the rename of the .part fails: no .part, source kept
        put(src, big)
        fs.rename = function(a, b) return nil, "nope" end
        local ok, err = fs.move(src, dst)
        eq(ok, nil); assert(err and err:find("nope", 1, true), tostring(err))
        eq(get(dst), nil); eq(get(dst .. ".part"), nil); eq(get(src), big)
        -- the destination folder is missing
        local ok2, err2 = fs.move(src, base .. "-no-such-dir/x/out.cbz")
        eq(ok2, nil); assert(err2)
        eq(get(src), big)
        os.remove(src); os.remove(base)
    end)

    test("job: progress is monotonic, counts the index first and ends at the total", function()
        withLimits(20000, nil, function()
            local big = {}
            for i = 1, 16 do big[i] = page(("%d.jpg"):format(i), 9000) end
            local z = makeZip(big)
            local env = makeEnv{ server = makeServer(z) }
            env.start(); env.drain()
            eq(env.done[1].path, DEST)
            eq(env.progress[1][1], 65536, "the index request")
            assert(#env.progress >= 5, "progress per request")
            local prev = -1
            for _, p in ipairs(env.progress) do
                assert(p[1] > prev, "progress went backwards"); prev = p[1]
                eq(p[2], #z, "total")
            end
            eq(env.progress[#env.progress][1], #z)
        end)
    end)

    test("job: a tiny zip's tail is the whole file, and progress stays at the total", function()
        local z = makeZip{ page("1.jpg"), page("2.jpg") }
        local env = makeEnv{ server = makeServer(z) }
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(env.progress[1][1], #z); eq(#env.progress, 1)
    end)

    test("job: cancel keeps the work folder and reports once", function()
        withLimits(300, nil, function()
            local env = makeEnv{ server = makeServer(makeZip(EIGHT)) }
            env.start()
            for _ = 1, 6 do env.step() end
            env.handle:cancel(); env.handle:cancel()
            env.drain()
            eq(#env.done, 1); eq(env.done[1].path, nil); eq(env.done[1].reason, "cancelled")
            assert(env.fs.files[WORK .. "/" .. job.STATE_FILE], "state file kept")
            assert(#env.workFiles() >= 2, "finished pages kept")
            eq(env.fs.files[DEST], nil)
            eq(env.standby, 0); eq(env.handle:isRunning(), false)
            noSecretsIn(env)
        end)
    end)

    test("job: suspend stops with suspended", function()
        withLimits(300, nil, function()
            local env = makeEnv{ server = makeServer(makeZip(EIGHT)) }
            env.start()
            for _ = 1, 4 do env.step() end
            env.handle:suspend(); env.drain()
            eq(#env.done, 1); eq(env.done[1].reason, "suspended"); eq(env.standby, 0)
            assert(env.fs.files[WORK .. "/" .. job.STATE_FILE])
        end)
    end)

    test("job: a network failure, then a second start resumes without refetching finished batches", function()
        withLimits(300, nil, function()
            local z = makeZip(EIGHT)
            local full = makeEnv{ server = makeServer(z) }
            full.start(); full.drain()
            local want = full.packedNames()
            eq(#want, 8); eq(#full.server.requests, 5, "tail + four batches")

            local srv1 = makeServer(z)
            srv1.fail_at[4] = "network: timeout"
            local env = makeEnv{ server = srv1 }
            env.start(); env.drain()
            eq(#env.done, 1); eq(env.done[1].reason, "network: timeout"); eq(env.standby, 0)
            eq(env.fs.files[DEST], nil)
            local done_firsts = { srv1.requests[2].first, srv1.requests[3].first }

            local env2 = makeEnv{ fs = env.fs, server = makeServer(z) }
            env2.start(); env2.drain()
            eq(#env2.done, 1); eq(env2.done[1].path, DEST)
            local r = env2.server.requests
            eq(#r, 3, "tail + the two unfinished batches")
            for i = 2, #r do
                assert(r[i].first ~= done_firsts[1] and r[i].first ~= done_firsts[2], "refetched a finished batch")
            end
            local got = env2.packedNames()
            eq(#got, #want)
            for i = 1, #want do eq(got[i], want[i]) end
            eq(env2.fs.files[DEST], full.fs.files[DEST], "same packed book")
            -- resumed progress starts beyond the finished batches
            assert(env2.progress[1][1] > done_firsts[2], "progress starts after finished batches")
        end)
    end)

    test("job: a finished page whose file went missing is done again", function()
        withLimits(300, nil, function()
            local z = makeZip(EIGHT)
            local srv1 = makeServer(z)
            srv1.fail_at[4] = "network: timeout"
            local env = makeEnv{ server = srv1 }
            env.start(); env.drain()
            local first_batch = srv1.requests[2].first
            local victim
            for _, n in ipairs(env.workFiles()) do if n:match("^%d+%.jpg$") then victim = n; break end end
            env.fs.files[WORK .. "/" .. victim] = nil
            local env2 = makeEnv{ fs = env.fs, server = makeServer(z) }
            env2.start(); env2.drain()
            eq(env2.done[1].path, DEST)
            eq(#env2.server.requests, 4, "tail + the batch with the lost page + two unfinished")
            eq(#env2.packedNames(), 8)
            local refetched = false
            for _, q in ipairs(env2.server.requests) do if q.first == first_batch or q.first == srv1.requests[3].first then refetched = true end end
            assert(refetched)
        end)
    end)

    test("job: a changed etag between runs starts fresh", function()
        withLimits(300, nil, function()
            local z = makeZip(EIGHT)
            local srv1 = makeServer(z)
            srv1.fail_at[4] = "network: timeout"
            local env = makeEnv{ server = srv1 }
            env.start(); env.drain()
            env.fs.files[WORK .. "/stray.txt"] = "left from before"
            local env2 = makeEnv{ fs = env.fs, server = makeServer(z, '"e2"') }
            env2.start()
            for _ = 1, 2 do env2.step() end   -- tail, then prepare
            eq(env2.fs.files[WORK .. "/stray.txt"], nil, "work folder wiped")
            env2.drain()
            eq(env2.done[1].path, DEST); eq(#env2.server.requests, 5, "every batch fetched again")
            eq(env2.server.requests[2].validator, '"e2"')
        end)
    end)

    test("job: different settings between runs start fresh", function()
        withLimits(300, nil, function()
            local z = makeZip(EIGHT)
            local srv1 = makeServer(z)
            srv1.fail_at[4] = "network: timeout"
            local env = makeEnv{ server = srv1 }
            env.start(); env.drain()
            local env2 = makeEnv{ fs = env.fs, server = makeServer(z) }
            env2.start{ settings = { quality = 70 } }; env2.drain()
            eq(env2.done[1].path, DEST); eq(#env2.server.requests, 5)
            -- saved settings that resolve to the same effective ones still resume
            local srv3 = makeServer(z)
            srv3.fail_at[4] = "network: timeout"
            local env3 = makeEnv{ server = srv3 }
            env3.start{ settings = { quality = 85 } }; env3.drain()
            local env4 = makeEnv{ fs = env3.fs, server = makeServer(z) }
            env4.start{ settings = { grayscale = true, quality = 85, size = 1 } }; env4.drain()
            eq(env4.done[1].path, DEST); eq(#env4.server.requests, 3)
        end)
    end)

    test("job: a server without ranges gives norange and nothing at dest", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.norange = true
        local env = makeEnv{ server = srv }
        env.start(); env.drain()
        eq(#env.done, 1); eq(env.done[1].path, nil); eq(env.done[1].reason, "norange")
        eq(env.fs.files[DEST], nil); eq(env.fs.exists(WORK), false); eq(env.standby, 0)
    end)

    test("job: the file changing mid-run stops with changed", function()
        withLimits(300, nil, function()
            local srv = makeServer(makeZip(EIGHT))
            srv.on_request = function(n) if n == 3 then srv.etag = '"e2"' end end
            local env = makeEnv{ server = srv }
            env.start(); env.drain()
            eq(#env.done, 1); eq(env.done[1].reason, "changed"); eq(env.fs.files[DEST], nil); eq(env.standby, 0)
            eq(#srv.requests, 3)
        end)
    end)

    test("job: a 206 with a different total stops with changed", function()
        withLimits(300, nil, function()
            local z = makeZip(EIGHT)
            local srv = makeServer(z)
            local inner = srv.fetch
            srv.fetch = function(...)
                local body, meta = inner(...)
                if body and #srv.requests == 2 then meta.total = meta.total + 1 end
                return body, meta
            end
            local env = makeEnv{ server = srv }
            env.start(); env.drain()
            eq(env.done[1].reason, "changed")
        end)
    end)

    test("job: offline before the first request, and mid-run", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        env.online = false
        env.start()
        env.step()
        eq(#env.done, 0, "on_done is deferred")
        env.step()
        eq(#env.done, 1); eq(env.done[1].reason, "offline"); eq(#env.server.requests, 0); eq(env.standby, 0)
        eq(env.queue[1], nil)

        withLimits(300, nil, function()
            local env2 = makeEnv{ server = makeServer(makeZip(EIGHT)) }
            local calls = 0
            env2.online = function() calls = calls + 1; return calls < 3 end
            env2.start(); env2.drain()
            eq(env2.done[1].reason, "offline"); eq(#env2.server.requests, 2)
            assert(env2.fs.files[WORK .. "/" .. job.STATE_FILE], "work folder kept")
        end)
    end)

    test("job: a page that won't convert is copied through and counted", function()
        local z = makeZip{ page("1.jpg"), page("2.png"), page("3.jpg") }
        local env = makeEnv{ server = makeServer(z), convert = function(data)
            if data:sub(1, 5) == "2.png" then return nil, "bad page" end
            return { "fit:" .. data }
        end }
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(env.done[1].failures, 1)
        local names = env.packedNames()
        eq(names[1], "0001.jpg"); eq(names[2], "0002.png"); eq(names[3], "0003.jpg")
        assert(env.fs.files[DEST]:find("0002.png=2.png:xxx", 1, true), "original bytes kept")
    end)

    test("job: a converter that throws, or a page that isn't an image, is copied through", function()
        local z = makeZip{ page("1.jpg"), page("2.jpg"), page("3.jpg") }
        local env = makeEnv{ server = makeServer(z),
            convert = function(data) if data:sub(1, 1) == "1" then error("decoder crashed") end return { "fit:" .. data } end,
            probe = function(data) if data:sub(1, 1) == "3" then return nil end return "jpeg", 1, 1, false end }
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(env.done[1].failures, 2)
        assert(env.fs.files[DEST]:find("0001.jpg=1.jpg:", 1, true)); assert(env.fs.files[DEST]:find("0002.jpg=fit:2.jpg", 1, true))
    end)

    test("job: with no converter every page is copied unchanged", function()
        local z = makeZip{ page("1.webp"), page("2.jpg") }
        local env = makeEnv{ server = makeServer(z), convert = false }
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(env.done[1].failures, 0)
        eq(env.packedNames()[1], "0001.webp"); eq(env.packedNames()[2], "0002.jpg")
        assert(env.fs.files[DEST]:find("0002.jpg=2.jpg:", 1, true))
    end)

    test("job: a split page gives two files in reading order", function()
        local z = makeZip{ page("1.jpg"), page("2.jpg"), page("3.jpg") }
        local env = makeEnv{ server = makeServer(z), convert = function(data)
            if data:sub(1, 1) == "2" then return { "right half", "left half" } end
            return { "fit:" .. data }
        end }
        env.start(); env.drain()
        local names = env.packedNames()
        eq(#names, 4); eq(names[2], "0002a.jpg"); eq(names[3], "0002b.jpg"); eq(names[4], "0003.jpg")
        local out = env.fs.files[DEST]
        assert(out:find("0002a.jpg=right half\n0002b.jpg=left half", 1, true))
    end)

    test("job: convert gets the effective settings and the screen box", function()
        local seen
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }), convert = function(data, s, bw, bh, gray)
            seen = { s = s, bw = bw, bh = bh, gray = gray }
            return { "x" }
        end }
        env.start{ settings = { size = 1.5, quality = 200 } }; env.drain()
        eq(seen.bw, 1854); eq(seen.bh, 2472); eq(seen.gray, true); eq(seen.s.quality, 95); eq(seen.s.direction, "ltr")
    end)

    test("job: an error thrown inside a step ends the job and allows standby", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg"), page("2.jpg") }) }
        env.fs.fail_write = function(p) return p:find("0002.jpg", 1, true) ~= nil end
        env.start(); env.drain()
        eq(#env.done, 1); eq(env.done[1].path, nil)
        assert(env.done[1].reason:find("^internal: .*disk exploded"), env.done[1].reason)
        eq(env.standby, 0); eq(env.fs.files[DEST], nil)
        assert(env.fs.files[WORK .. "/0001.jpg"], "earlier page kept")
    end)

    test("job: not enough free space refuses with space", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }), free = 1000 }
        env.start(); env.drain()
        eq(#env.done, 1); eq(env.done[1].reason, "space")
        assert(env.done[1].info.needed > env.done[1].info.free); eq(env.done[1].info.free, 1000)
        eq(env.fs.files[DEST], nil); eq(env.standby, 0); eq(#env.packs, 0)
    end)

    test("job: a deflated entry goes through inflate", function()
        local calls = {}
        local z = makeZip{ page("1.jpg"), {name = "2.jpg", data = "DEFLATED", method = 8, usize = 20} }
        local env = makeEnv{ server = makeServer(z), inflate = function(d, usize)
            calls[#calls + 1] = { d, usize }
            return ("I"):rep(usize)
        end }
        env.start(); env.drain()
        eq(env.done[1].path, DEST)
        eq(#calls, 1); eq(calls[1][1], "DEFLATED"); eq(calls[1][2], 20)
        assert(env.fs.files[DEST]:find("0002.jpg=fit:" .. ("I"):rep(20), 1, true))
    end)

    test("job: a deflated entry that won't inflate stops with unsupported", function()
        local z = makeZip{ {name = "1.jpg", data = "DEFLATED", method = 8, usize = 20} }
        local env = makeEnv{ server = makeServer(z) }
        env.start(); env.drain()
        eq(env.done[1].reason, "unsupported"); eq(env.standby, 0)
    end)

    test("job: the original ComicInfo.xml is kept", function()
        local z = makeZip{ page("1.jpg"), {name = "ComicInfo.xml", data = "<ComicInfo>original</ComicInfo>"} }
        local env = makeEnv{ server = makeServer(z) }
        env.start(); env.drain()
        eq(env.done[1].path, DEST)
        local out = env.fs.files[DEST]
        assert(out:find("ComicInfo.xml=<ComicInfo>original</ComicInfo>", 1, true))
        assert(not out:find("<Title>Saga", 1, true))
    end)

    test("job: an oversized page is copied through and counted", function()
        withLimits(nil, 50, function()
            local converted = 0
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg", 10), page("2.jpg", 200) }),
                convert = function(d) converted = converted + 1; return { "fit:" .. d } end }
            env.start(); env.drain()
            eq(env.done[1].path, DEST); eq(env.done[1].failures, 1); eq(converted, 1)
            assert(env.fs.files[DEST]:find("0002.jpg=2.jpg:xxx", 1, true))
        end)
    end)

    local function eqList(got, want, what)
        eq(#got, #want, (what or "list") .. " length")
        for i = 1, #want do eq(got[i], want[i], (what or "list") .. " [" .. i .. "]") end
    end

    --------------------------------------------------------------------
    -- Oversized pages are streamed to disk (2026-12-10)
    --------------------------------------------------------------------

    -- A stand-in for cf_inflate.stream that runs in plain Lua: the
    -- "compressed" bytes are the page's bytes plus one (mod 256). It hands
    -- out its output in pieces of up to 100 bytes and records what it saw.
    local function shift(data, by)
        return (data:gsub(".", function(c) return string.char((c:byte() + by) % 256) end))
    end
    local function fakeInflater(rec)
        rec.made, rec.closed, rec.biggest_in = 0, 0, 0
        return function(usize)
            rec.made = rec.made + 1
            local o = { total = 0 }
            function o:feed(data, sink)
                rec.biggest_in = math.max(rec.biggest_in, #data)
                if rec.fail_feed then return nil, "inflate failed: -3 (invalid block type)" end
                local out = shift(data, -1)
                for i = 1, #out, 100 do
                    local ok, err = sink(out:sub(i, i + 99))
                    if not ok then return nil, err end
                end
                self.total = self.total + #out
                return true
            end
            function o:finish()
                if self.total ~= usize then return nil, "inflated " .. self.total .. ", expected " .. usize end
                return true
            end
            function o:close() rec.closed = rec.closed + 1 end
            return o
        end
    end

    local BIG_STORED = noise(5000, 21)
    local BIG_DEFLATED = noise(4000, 22)
    -- Batches of 300 bytes, entries over 1000 streamed: pages 2 and 4 are.
    local function streamZip()
        return makeZip{ page("1.jpg", 50), { name = "2.png", data = BIG_STORED }, page("3.jpg", 50),
                        { name = "4.jpg", data = shift(BIG_DEFLATED, 1), method = 8, usize = #BIG_DEFLATED } }
    end
    local function stateOf(env)
        return state.parse(env.fs.files[WORK .. "/" .. job.STATE_FILE])
    end

    test("job: oversized stored and deflated pages stream to files byte for byte, never converted", function()
        withLimits(300, 1000, function()
            local rec, seen = {}, {}
            local z = streamZip()
            local env = makeEnv{ server = makeServer(z), inflater = fakeInflater(rec),
                convert = function(d) seen[#seen + 1] = #d; return { "fit:" .. d } end }
            env.start(); env.drain()
            eq(env.done[1].path, DEST); eq(env.done[1].reason, nil)
            eq(env.done[1].failures, 2, "both streamed pages count as copied unchanged")
            local names = env.packedNames()
            eq(names[2], "0002.png"); eq(names[4], "0004.jpg")
            local out = env.fs.files[DEST]
            assert(out:find("0002.png=" .. BIG_STORED .. "\n", 1, true), "stored page bytes")
            assert(out:find("0004.jpg=" .. BIG_DEFLATED .. "\n", 1, true), "deflated page bytes")
            assert(out:find("0001.jpg=fit:1.jpg:", 1, true) and out:find("0003.jpg=fit:3.jpg:", 1, true))
            -- convert only ever saw the two small pages
            eq(#seen, 2); for _, n in ipairs(seen) do assert(n < 1000, "convert got " .. n .. " bytes") end
            eq(rec.made, 1); eq(rec.closed, 1, "inflater closed")
            -- the largest string the job handled for them: one batch
            assert(env.server.biggest <= 300, "a request of " .. env.server.biggest .. " bytes")
            assert(env.fs.biggest <= 300, "a write of " .. env.fs.biggest .. " bytes")
            assert(rec.biggest_in <= 300, "inflater fed " .. rec.biggest_in .. " bytes")
            assert(env.fs.appends > 20, "written in pieces")
            -- every request is strictly inside the file, in order, none twice
            local prev = -1
            for i = 2, #env.server.requests do
                local q = env.server.requests[i]
                assert(q.first > prev, "requests in file order"); prev = q.last
                assert(q.last - q.first + 1 <= 300, "request of " .. (q.last - q.first + 1))
                eq(q.validator, '"e1"')
            end
            -- progress never goes back and ends at the total
            local p = -1
            for _, pr in ipairs(env.progress) do assert(pr[1] > p, "progress went backwards"); p = pr[1] end
            eq(p, #z)
            eq(env.fs.exists(WORK), false)
            local streamed = 0
            for _, m in ipairs(env.logs) do if m:find("streamed to disk", 1, true) then streamed = streamed + 1 end end
            eq(streamed, 2, "one log line per streamed page")
            noSecretsIn(env)
        end)
    end)

    test("job: a failed piece mid-stream is retried alone and the page comes out whole", function()
        withLimits(300, 1000, function()
            local rec = {}
            local srv = makeServer(streamZip())
            -- request 1 is the tail, 2 the first page's batch; 4 and 6 are
            -- inside page 2's stream
            srv.fail_at[4], srv.fail_at[6], srv.fail_at[7] = NET(), RATE(3), NET("short body")
            local env = makeEnv{ server = srv, inflater = fakeInflater(rec) }
            env.start(); env.drain()
            eq(env.done[1].path, DEST)
            eqList(env.waits(), { 2, 3, 2 }, "waits")
            eq(srv.requests[4].first, srv.requests[5].first, "the same piece again")
            eq(srv.requests[4].last, srv.requests[5].last)
            assert(env.fs.files[DEST]:find("0002.png=" .. BIG_STORED .. "\n", 1, true), "no piece twice, none lost")
            -- three failures in a row on one piece stop the job; the .tmp is not a page
            local srv2 = makeServer(streamZip())
            srv2.fail_at[5], srv2.fail_at[6], srv2.fail_at[7] = NET(), NET(), NET()
            local env2 = makeEnv{ server = srv2, inflater = fakeInflater({}) }
            env2.start(); env2.drain()
            eq(env2.done[1].reason, "network: timeout")
            eq(env2.fs.files[WORK .. "/0002.png"], nil); assert(env2.fs.files[WORK .. "/0002.png.tmp"])
            eq(stateOf(env2).done[2], nil, "not done")
        end)
    end)

    test("job: cancel mid-stream leaves only a .tmp, closes the inflater, and is never a finished page", function()
        withLimits(300, 1000, function()
            local rec = {}
            local env = makeEnv{ server = makeServer(streamZip()), inflater = fakeInflater(rec) }
            local tmp = WORK .. "/0004.jpg.tmp"
            env.start()
            while not (env.fs.files[tmp] and #env.fs.files[tmp] >= 600) do assert(env.step(), "never streamed") end
            env.handle:cancel(); env.drain()
            eq(env.done[1].reason, "cancelled")
            eq(rec.closed, 1, "inflater closed on cancel")
            assert(#env.fs.files[tmp] < #BIG_DEFLATED, "partial")
            eq(env.fs.files[WORK .. "/0004.jpg"], nil, "no finished-looking page")
            local st = stateOf(env)
            eq(st.done[4], nil); eq(st.files[4], nil)
            eq(st.done[2], 1, "the stored page before it finished")
            -- a second start finishes the book with the right bytes
            local env2 = makeEnv{ fs = env.fs, server = makeServer(streamZip()), inflater = fakeInflater({}) }
            env2.start(); env2.drain()
            eq(env2.done[1].path, DEST)
            assert(env2.fs.files[DEST]:find("0004.jpg=" .. BIG_DEFLATED .. "\n", 1, true))
        end)
    end)

    test("job: after a kill, a leftover .tmp is not taken for a page and is rewritten from the start", function()
        withLimits(300, 1000, function()
            local env = makeEnv{ server = makeServer(streamZip()), inflater = fakeInflater({}) }
            local tmp = WORK .. "/0002.png.tmp"
            env.start()
            while not (env.fs.files[tmp] and #env.fs.files[tmp] >= 900) do assert(env.step(), "never streamed") end
            -- killed: no cancel, no more steps. Junk is left in the .tmp too.
            env.fs.files[tmp] = "JUNK-FROM-BEFORE" .. env.fs.files[tmp]
            local env2 = makeEnv{ fs = env.fs, server = makeServer(streamZip()), inflater = fakeInflater({}) }
            env2.start(); env2.drain()
            eq(env2.done[1].path, DEST); eq(env2.done[1].failures, 2)
            local out = env2.fs.files[DEST]
            assert(out:find("0002.png=" .. BIG_STORED .. "\n", 1, true), "page 2 bytes")
            assert(not out:find("JUNK", 1, true), "old .tmp bytes in the book")
            local resumed = false
            for _, m in ipairs(env2.logs) do if m:find("resuming", 1, true) then resumed = true end end
            eq(resumed, true, "resumed, not started over")
            -- even a .tmp longer than the page is cut back
            local env3 = makeEnv{ server = makeServer(streamZip()), inflater = fakeInflater({}) }
            env3.start()
            while not env3.fs.files[tmp] do assert(env3.step()) end
            env3.fs.files[tmp] = ("Z"):rep(9000)
            local env4 = makeEnv{ fs = env3.fs, server = makeServer(streamZip()), inflater = fakeInflater({}) }
            env4.start(); env4.drain()
            assert(env4.fs.files[DEST]:find("0002.png=" .. BIG_STORED .. "\n", 1, true))
        end)
    end)

    test("job: an oversized deflated page that won't inflate stops with unsupported", function()
        withLimits(300, 1000, function()
            local rec = { }
            local inf = fakeInflater(rec)
            rec.fail_feed = true
            local env = makeEnv{ server = makeServer(streamZip()), inflater = inf }
            env.start(); env.drain()
            eq(env.done[1].reason, "unsupported"); eq(rec.closed, 1)
            eq(env.fs.files[WORK .. "/0004.jpg"], nil)
            -- and with no inflater at all (plain Lua, no zlib)
            local env2 = makeEnv{ server = makeServer(streamZip()) }
            env2.start(); env2.drain()
            eq(env2.done[1].reason, "unsupported")
        end)
    end)

    -- Crafted sizes (2026-12-10): a deflated entry is inflated in memory
    -- only up to MAX_INFLATE bytes; past that it is streamed to disk, and a
    -- streamed entry is checked against the free space first.
    local function withInflateLimit(n, fn)
        local o = job.MAX_INFLATE
        job.MAX_INFLATE = n
        local ok, err = pcall(fn)
        job.MAX_INFLATE = o
        if not ok then error(err, 0) end
    end
    local SMALL_DEFLATED = noise(600, 23)
    local function claimZip(usize)
        return makeZip{ page("1.jpg", 50),
                        { name = "2.jpg", data = shift(SMALL_DEFLATED, 1), method = 8, usize = usize or #SMALL_DEFLATED } }
    end

    test("job: a deflated page that inflates past MAX_INFLATE is streamed to disk, never inflated in memory", function()
        eq(job.MAX_INFLATE, 16 * 1024 * 1024)
        withLimits(300, 1000, function() withInflateLimit(500, function()
            local rec = {}
            local env = makeEnv{ server = makeServer(claimZip()), inflater = fakeInflater(rec) }
            env.start(); env.drain()
            eq(env.done[1].path, DEST); eq(env.done[1].reason, nil)
            eq(rec.made, 1); eq(rec.closed, 1)
            assert(env.fs.files[DEST]:find("0002.jpg=" .. SMALL_DEFLATED .. "\n", 1, true), "page bytes")
            assert(env.server.biggest <= 300, "a request of " .. env.server.biggest .. " bytes")
            local streamed = 0
            for _, m in ipairs(env.logs) do if m:find("streamed to disk", 1, true) then streamed = streamed + 1 end end
            eq(streamed, 1)
            noSecretsIn(env)
        end) end)
    end)

    test("job: a deflated page within MAX_INFLATE is inflated in memory as before", function()
        withLimits(nil, 1000, function()
            local calls = {}
            local env = makeEnv{ server = makeServer(claimZip()),
                inflate = function(d, usize) calls[#calls + 1] = usize; return shift(d, -1) end }
            env.start(); env.drain()
            eq(env.done[1].path, DEST); eqList(calls, { #SMALL_DEFLATED }, "in-memory inflates")
            assert(env.fs.files[DEST]:find("0002.jpg=fit:" .. SMALL_DEFLATED, 1, true))
        end)
    end)

    test("job: a streamed page whose claimed size won't fit the free space stops with space, before any of it is written", function()
        withLimits(300, 1000, function()
            local rec = {}
            local env = makeEnv{ server = makeServer(claimZip(4e9)), inflater = fakeInflater(rec), free = 200 * 1024 * 1024 }
            env.start(); env.drain()
            eq(env.done[1].reason, "space"); eq(env.done[1].path, nil)
            assert(env.done[1].info.needed >= 4e9, "needed " .. tostring(env.done[1].info.needed))
            eq(env.done[1].info.free, 200 * 1024 * 1024)
            eq(rec.made, 0, "no inflater"); eq(env.fs.files[WORK .. "/0002.jpg.tmp"], nil)
            eq(env.fs.files[DEST], nil); eq(env.standby, 0)
        end)
    end)

    test("job: streamed pages with room to spare come out the same as before", function()
        withLimits(300, 1000, function()
            local outs = {}
            for i, free in ipairs{ false, 1e9 } do
                local env = makeEnv{ server = makeServer(streamZip()), inflater = fakeInflater({}), free = free or nil }
                env.start(); env.drain()
                eq(env.done[1].path, DEST)
                outs[i] = env.fs.files[DEST]
            end
            eq(outs[1] == outs[2], true, "same packed file")
        end)
    end)

    test("job: an oversized ComicInfo.xml is never fetched; one is written instead", function()
        withLimits(300, 1000, function()
            local z = makeZip{ page("1.jpg", 50), { name = "ComicInfo.xml", data = ("<x/>"):rep(500) } }
            local env = makeEnv{ server = makeServer(z) }
            env.start(); env.drain()
            eq(env.done[1].path, DEST)
            eq(#env.server.requests, 2, "the tail and the page's batch")
            assert(env.fs.files[DEST]:find("<Title>Saga</Title>", 1, true))
            eq(env.progress[#env.progress][1], #z)
        end)
    end)

    if rawDeflate and select(2, pcall(require, "cf_inflate")).available then
        test("job: an oversized deflated page streams through the real chunked inflater", function()
            withLimits(4096, 20000, function()
                local plain = noise(60000, 5) .. ("panel "):rep(10000)
                local z = makeZip{ page("1.jpg", 50), { name = "2.png", data = rawDeflate(plain), method = 8, usize = #plain } }
                local env = makeEnv{ server = makeServer(z) }
                env.deps.inflater = nil
                env.deps.inflater = function(u) return require("cf_inflate").stream(u) end
                env.start(); env.drain()
                eq(env.done[1].path, DEST, tostring(env.done[1].reason) .. " " .. table.concat(env.logs, "; "))
                eq(env.done[1].failures, 1)
                assert(env.fs.files[DEST]:find("0002.png=" .. plain .. "\n", 1, true), "inflated bytes")
                assert(env.server.biggest <= 4096)
            end)
        end)
    else
        skip("job: an oversized deflated page streams through the real chunked inflater", "no ffi or zlib")
    end

    --------------------------------------------------------------------
    -- Streamed pages converted from disk (2026-12-10): big PNGs row by
    -- row, big JPEGs read back whole
    --------------------------------------------------------------------

    -- A "PNG" for the stand-in below: the signature, "<w>x<h>;", then bytes.
    local BIG_PNG = "\137PNG\r\n\026\n" .. "400x300;" .. noise(3000, 31)
    local BIG_JPG = "\255\216\255\224" .. noise(3000, 41)

    -- A stand-in for cf_codec.shrinkPng over the fake fs, recording what it
    -- is asked. rec.refuse: open refuses with that; rec.fail_at: step n
    -- fails; rec.fail_finish: the encoder fails; rec.throw: open raises.
    local function fakeShrink(env, rec)
        rec.opened, rec.closed, rec.steps = 0, 0, 0
        return function(path, settings, bw, bh, gray)
            if rec.throw then error("shrink exploded") end
            local data
            if type(path) == "table" then
                data, rec.src_bytes = path.bytes, true
            else
                data = env.fs.files[path]
            end
            if not data then return nil, "cannot open the page file" end
            if rec.refuse then return nil, rec.refuse end
            local w, h = data:match("^\137PNG\r\n\026\n(%d+)x(%d+);")
            w, h = tonumber(w), tonumber(h)
            rec.opened = rec.opened + 1
            rec.settings, rec.bw, rec.bh, rec.gray = settings, bw, bh, gray
            local o = { w = w, h = h, k = 2, rw = math.ceil(w / 2), rh = math.ceil(h / 2), nch = 1,
                        row_bytes = w * 3 + 1, y = 0 }
            function o:step(rows)
                rec.steps, rec.rows = rec.steps + 1, rows
                rec.step_at = rec.step_at or {}
                rec.step_at[#rec.step_at + 1] = env.seq
                if rec.fail_at and rec.steps >= rec.fail_at then return nil, "PNG image data is damaged" end
                self.y = math.min(self.h, self.y + rows)
                return self.y >= self.h
            end
            function o:finish()
                if rec.fail_finish then return nil, "tj3Compress8: boom" end
                if settings.split then return { "jpg:" .. #data .. ":L", "jpg:" .. #data .. ":R" } end
                return { "jpg:" .. #data .. ":W" }
            end
            function o:close()
                if not self.closed then self.closed = true; rec.closed = rec.closed + 1 end
            end
            return o
        end
    end

    local function bigPngZip(method)
        local e = { name = "2.png", data = BIG_PNG }
        if method == 8 then e = { name = "2.png", data = shift(BIG_PNG, 1), method = 8, usize = #BIG_PNG } end
        return makeZip{ page("1.jpg", 50), e, page("3.jpg", 50) }
    end

    -- Runs fn with a smaller slice of a big PNG's image data per step.
    local function withSlice(bytes, fn)
        local old = job.SHRINK_SLICE_BYTES
        job.SHRINK_SLICE_BYTES = bytes
        local ok, err = pcall(fn)
        job.SHRINK_SLICE_BYTES = old
        if not ok then error(err, 0) end
    end

    -- Records the work folder's files and state when pack is called.
    local function watchPack(env)
        local pack, seen = env.deps.pack, {}
        env.deps.pack = function(work, names, extras, out)
            seen.files = env.fs.list(work)
            seen.state = state.parse(env.fs.files[work .. "/" .. job.STATE_FILE])
            seen.data = {}
            for _, n in ipairs(names) do seen.data[n] = env.fs.files[work .. "/" .. n] end
            return pack(work, names, extras, out)
        end
        return seen
    end

    local function logged(env, text)
        local n = 0
        for _, m in ipairs(env.logs) do if m:find(text, 1, true) then n = n + 1 end end
        return n
    end

    local function monotonic(env, total)
        local p = -1
        for _, pr in ipairs(env.progress) do assert(pr[1] > p, "progress went backwards"); p = pr[1] end
        eq(p, total, "progress ends at the total")
    end

    test("job: an oversized PNG is shrunk row by row in slices, recorded as converted, the original removed", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                for _, method in ipairs({ 0, 8 }) do
                    -- split on: two parts, in reading order
                    local rec = {}
                    local z = bigPngZip(method)
                    local env = makeEnv{ server = makeServer(z), inflater = fakeInflater({}) }
                    env.deps.shrink = fakeShrink(env, rec)
                    local seen = watchPack(env)
                    env.start{ settings = { split = true } }
                    env.drain()
                    eq(env.done[1].path, DEST, tostring(env.done[1].reason))
                    eq(env.done[1].failures, 0, "converted, not a failure")
                    eq(rec.opened, 1); eq(rec.closed, 1, "reader closed")
                    eq(rec.steps, 8, "300 rows, 40 a slice"); eq(rec.rows, 40)
                    for i = 2, #rec.step_at do assert(rec.step_at[i] > rec.step_at[i - 1], "one slice a step") end
                    eq(rec.gray, true, "gray screen"); eq(rec.bw, 1236); eq(rec.bh, 1648); eq(rec.settings.split, true)
                    eqList(env.packedNames(), { "0001.jpg", "0002a.jpg", "0002b.jpg", "0003.jpg" }, "packed")
                    for _, n in ipairs(seen.files) do assert(n ~= "0002.png", "original still there at pack time") end
                    eqList(seen.state.files[2], { "0002a.jpg", "0002b.jpg" }, "state files")
                    eq(#seen.state.failures, 0)
                    local out = env.fs.files[DEST]
                    assert(out:find("0002a.jpg=jpg:" .. #BIG_PNG .. ":L\n", 1, true))
                    assert(out:find("0002b.jpg=jpg:" .. #BIG_PNG .. ":R\n", 1, true))
                    monotonic(env, #z)
                    eq(logged(env, "page 2: 400x300 PNG, shrinking row by row at 1/2 to 200x150"), 1, "start line")
                    eq(logged(env, "page 2: shrunk in "), 1, "end line")
                    assert(env.fs.biggest <= 300, "a write of " .. env.fs.biggest)
                    noSecretsIn(env)
                end
                -- split off: one page, under the plain page name
                local rec = {}
                local env = makeEnv{ server = makeServer(bigPngZip(0)) }
                env.deps.shrink = fakeShrink(env, rec)
                env.start(); env.drain()
                eqList(env.packedNames(), { "0001.jpg", "0002.jpg", "0003.jpg" })
                assert(env.fs.files[DEST]:find("0002.jpg=jpg:" .. #BIG_PNG .. ":W\n", 1, true))
                eq(env.done[1].failures, 0)
            end)
        end)
    end)

    test("job: a big PNG that is refused or fails anywhere keeps the streamed file, copied through and counted", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                local cases = {
                    { "unsupported", { refuse = "unsupported: 16-bit PNG" }, "copied unchanged: unsupported: 16-bit PNG", 0 },
                    { "fails mid-way", { fail_at = 3 }, "copied unchanged: PNG image data is damaged", 1 },
                    { "encoder fails", { fail_finish = true }, "copied unchanged: tj3Compress8: boom", 1 },
                    { "shrink raises", { throw = true }, "copied unchanged:", 0 },
                }
                for _, case in ipairs(cases) do
                    local rec = {}
                    for k, v in pairs(case[2]) do rec[k] = v end
                    local env = makeEnv{ server = makeServer(bigPngZip(0)) }
                    env.deps.shrink = fakeShrink(env, rec)
                    for k, v in pairs(case[2]) do rec[k] = v end
                    local seen = watchPack(env)
                    env.start{ settings = { split = true } }
                    env.drain()
                    eq(env.done[1].path, DEST, case[1])
                    eq(env.done[1].failures, 1, case[1] .. ": counted")
                    eq(rec.opened, case[4], case[1] .. ": opened"); eq(rec.closed, case[4], case[1] .. ": closed")
                    eqList(env.packedNames(), { "0001.jpg", "0002.png", "0003.jpg" }, case[1])
                    assert(env.fs.files[DEST]:find("0002.png=" .. BIG_PNG .. "\n", 1, true), case[1] .. ": bytes kept")
                    for _, n in ipairs(seen.files) do assert(not n:find("^0002[ab]?%.jpg"), case[1] .. ": left " .. n) end
                    eq(logged(env, case[3]), 1, case[1] .. ": log line")
                end
                -- no converter, or the reader off: copied as before, never opened
                for _, over in ipairs({ { convert = false }, {} }) do
                    local rec = {}
                    local env = makeEnv{ server = makeServer(bigPngZip(0)), convert = over.convert }
                    if over.convert == nil then env.deps.shrink = false else env.deps.shrink = fakeShrink(env, rec) end
                    env.start(); env.drain()
                    eq(env.done[1].path, DEST)
                    eq(rec.opened or 0, 0)
                    assert(env.fs.files[DEST]:find("0002.png=" .. BIG_PNG .. "\n", 1, true))
                end
            end)
        end)
    end)

    test("job: cancel, suspend or offline mid-conversion close the reader; a restart reuses the streamed file", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                local z = bigPngZip(8)
                local data_at = z:find(shift(BIG_PNG, 1), 1, true) - 1
                for _, how in ipairs({ "cancel", "suspend", "offline" }) do
                    local rec = {}
                    local env = makeEnv{ server = makeServer(z), inflater = fakeInflater({}) }
                    env.deps.shrink = fakeShrink(env, rec)
                    env.start{ settings = { split = true } }
                    while rec.steps < 3 do assert(env.step(), "never converted") end
                    env.handle[how](env.handle)
                    env.drain()
                    eq(env.done[1].reason, ({ cancel = "cancelled", suspend = "suspended", offline = "offline" })[how])
                    eq(rec.steps, 3, how .. ": no slice after the stop")
                    eq(rec.closed, 1, how .. ": reader closed")
                    local st = stateOf(env)
                    eq(st.done[2], nil, how .. ": page 2 not done"); eq(st.done[1], 1)
                    eq(env.fs.files[WORK .. "/0002.png"], BIG_PNG, how .. ": the streamed file is kept")
                    -- a restart converts it again without fetching it
                    local rec2 = {}
                    local env2 = makeEnv{ fs = env.fs, server = makeServer(z), inflater = fakeInflater({}) }
                    env2.deps.shrink = fakeShrink(env2, rec2)
                    env2.start{ settings = { split = true } }
                    env2.drain()
                    eq(env2.done[1].path, DEST, how)
                    eq(env2.done[1].failures, 0, how)
                    eq(rec2.steps, 8, how .. ": converted from the start")
                    for _, q in ipairs(env2.server.requests) do
                        assert(not (q.first and q.first <= data_at and data_at <= q.last), how .. ": page 2 fetched again")
                    end
                    eq(logged(env2, "used again"), 1, how)
                    eqList(env2.packedNames(), { "0001.jpg", "0002a.jpg", "0002b.jpg", "0003.jpg" }, how)
                    monotonic(env2, #z)
                end
            end)
        end)
    end)

    test("job: killed mid-conversion, a restart redoes the page cleanly", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                local z = bigPngZip(0)
                local rec = {}
                local env = makeEnv{ server = makeServer(z) }
                env.deps.shrink = fakeShrink(env, rec)
                env.start{ settings = { split = true } }
                while rec.steps < 2 do assert(env.step()) end
                -- killed: no more steps, no close. Leftovers of an earlier
                -- try at the outputs, too.
                for _, n in ipairs({ "0002a.jpg", "0002a.jpg.tmp", "0002.jpg", "0002b.jpg.tmp" }) do
                    env.fs.files[WORK .. "/" .. n] = "JUNK"
                end
                local rec2 = {}
                local env2 = makeEnv{ fs = env.fs, server = makeServer(z) }
                env2.deps.shrink = fakeShrink(env2, rec2)
                env2.start{ settings = { split = true } }
                env2.drain()
                eq(env2.done[1].path, DEST); eq(env2.done[1].failures, 0)
                eq(rec2.closed, rec2.opened)
                local out = env2.fs.files[DEST]
                assert(not out:find("JUNK", 1, true), "leftovers in the book")
                assert(out:find("0002a.jpg=jpg:" .. #BIG_PNG .. ":L\n", 1, true))
                -- a streamed file of the wrong size is not used: the page is fetched again
                local env3 = makeEnv{ server = makeServer(z) }
                local rec3 = {}
                env3.deps.shrink = fakeShrink(env3, rec3)
                env3.start{ settings = { split = true } }
                while rec3.steps < 1 do assert(env3.step()) end
                env3.fs.files[WORK .. "/0002.png"] = BIG_PNG:sub(1, 100)
                local env4 = makeEnv{ fs = env3.fs, server = makeServer(z) }
                local rec4 = {}
                env4.deps.shrink = fakeShrink(env4, rec4)
                env4.start{ settings = { split = true } }
                env4.drain()
                eq(env4.done[1].failures, 0)
                eq(logged(env4, "used again"), 0)
                assert(env4.fs.files[DEST]:find("0002a.jpg=jpg:" .. #BIG_PNG .. ":L\n", 1, true))
            end)
        end)
    end)

    test("job: an oversized JPEG goes through convert from disk, fast path only, else stays copied", function()
        withLimits(300, 1000, function()
            for _, name in ipairs({ "2.jpeg", "2.jpg" }) do
                local copy = name == "2.jpeg" and "0002.jpeg" or "0002.jpg"
                local z = makeZip{ page("1.jpg", 50), { name = name, data = BIG_JPG }, page("3.jpg", 50) }
                local calls, reads = {}, 0
                local env = makeEnv{ server = makeServer(z),
                    convert = function(d, _, _, _, _, opts)
                        calls[#calls + 1] = { n = #d, fast_only = opts and opts.fast_only }
                        return { "fit:" .. #d }
                    end }
                env.deps.readBig = function(p) reads = reads + 1; return env.fs.files[p] end
                local seen = watchPack(env)
                env.start(); env.drain()
                eq(env.done[1].path, DEST); eq(env.done[1].failures, 0, name)
                eq(reads, 1, "read back once")
                eq(#calls, 3)
                eq(calls[2].n, #BIG_JPG); eq(calls[2].fast_only, true, "fast path only")
                eq(calls[1].fast_only, nil, "small pages as before")
                eqList(env.packedNames(), { "0001.jpg", "0002.jpg", "0003.jpg" }, name)
                assert(env.fs.files[DEST]:find("0002.jpg=fit:" .. #BIG_JPG .. "\n", 1, true), name)
                for _, n in ipairs(seen.files) do assert(n ~= "0002.jpeg", name .. ": original left") end
                eq(logged(env, "page 2: big JPEG converted in"), 1)
                -- convert fails: the streamed file stays, counted
                local env2 = makeEnv{ server = makeServer(z),
                    convert = function(d, _, _, _, _, opts)
                        if opts and opts.fast_only then return nil, "CMYK JPEG" end
                        return { "fit:" .. #d }
                    end }
                env2.start(); env2.drain()
                eq(env2.done[1].failures, 1, name)
                eqList(env2.packedNames(), { "0001.jpg", copy, "0003.jpg" }, name)
                assert(env2.fs.files[DEST]:find(copy .. "=" .. BIG_JPG .. "\n", 1, true))
                eq(logged(env2, "copied unchanged: CMYK JPEG"), 1)
            end
            -- over the cap: never read back
            local old = job.MAX_BIG_JPEG
            job.MAX_BIG_JPEG = 1000
            local ok, err = pcall(function()
                local z = makeZip{ page("1.jpg", 50), { name = "2.jpg", data = BIG_JPG } }
                local reads = 0
                local env = makeEnv{ server = makeServer(z) }
                env.deps.readBig = function(p) reads = reads + 1; return env.fs.files[p] end
                env.start(); env.drain()
                eq(reads, 0); eq(env.done[1].failures, 1)
                assert(env.fs.files[DEST]:find("0002.jpg=" .. BIG_JPG .. "\n", 1, true))
            end)
            job.MAX_BIG_JPEG = old
            if not ok then error(err, 0) end
        end)
    end)

    -- A page of a normal batch that is a PNG (fakeShrink's format) and a
    -- convert that fails the test if a PNG ever reaches it: MuPDF never
    -- sees a PNG the row reader takes.
    local SMALL_PNG = "\137PNG\r\n\026\n" .. "400x300;" .. ("p"):rep(200)
    local function noPngConvert(calls, rec)
        return function(data, ...)
            if data:sub(1, 8) == "\137PNG\r\n\026\n" and not (rec and rec.refuse) then
                error("a PNG reached the general path")
            end
            calls[#calls + 1] = { name = data:match("^[^:]+"), steps = rec and rec.steps }
            return { "fit:" .. data }
        end
    end
    local function inBatchZip()
        return makeZip{ page("1.jpg", 50), { name = "2.png", data = SMALL_PNG }, page("3.jpg", 50) }
    end

    test("job: a PNG page of a normal batch is shrunk from memory in slices, never by MuPDF; the batch waits", function()
        withSlice(1201 * 40, function()
            local rec, calls = {}, {}
            local z = inBatchZip()
            local env = makeEnv{ server = makeServer(z) }
            env.deps.convert = noPngConvert(calls, rec)
            env.deps.shrink = fakeShrink(env, rec)
            env.start{ settings = { split = true } }
            env.drain()
            eq(env.done[1].path, DEST, tostring(env.done[1].reason))
            eq(env.done[1].failures, 0, "converted, not a failure")
            eq(rec.src_bytes, true, "read from the batch's string, not a file")
            eq(rec.opened, 1); eq(rec.closed, 1, "reader closed")
            eq(rec.steps, 8, "300 rows, 40 a slice")
            for i = 2, #rec.step_at do assert(rec.step_at[i] > rec.step_at[i - 1], "one slice a step") end
            -- the other pages, in order, and page 3 only after page 2 is done
            eq(#calls, 2); eq(calls[1].name, "1.jpg"); eq(calls[1].steps, 0)
            eq(calls[2].name, "3.jpg"); eq(calls[2].steps, 8, "page 3 waited for page 2")
            eqList(env.packedNames(), { "0001.jpg", "0002a.jpg", "0002b.jpg", "0003.jpg" })
            assert(env.fs.files[DEST]:find("0002a.jpg=jpg:" .. #SMALL_PNG .. ":L\n", 1, true))
            for _, n in ipairs(env.fs.list(WORK) or {}) do assert(not n:find("%.png$"), "a PNG left: " .. n) end
            -- no per-page lines for an ordinary page, one summary at the end
            eq(logged(env, "shrinking row by row"), 0); eq(logged(env, "page 2: shrunk"), 0)
            eq(logged(env, "1 page(s) shrunk row by row in "), 1, table.concat(env.logs, "; "))
            monotonic(env, #z)
            noSecretsIn(env)
        end)
    end)

    test("job: in-batch PNG refused by the reader goes the general way; one that fails is copied through and counted", function()
        withSlice(1201 * 40, function()
            -- refused from its header (16-bit, interlaced): MuPDF, as before
            local rec, calls = { refuse = "unsupported: 16-bit PNG" }, {}
            local env = makeEnv{ server = makeServer(inBatchZip()) }
            env.deps.convert = noPngConvert(calls, rec)
            env.deps.shrink = fakeShrink(env, rec)
            rec.refuse = "unsupported: 16-bit PNG"
            env.start(); env.drain()
            eq(env.done[1].failures, 0)
            eq(#calls, 3, "the PNG went to convert"); eq(calls[2].name, "\137PNG\r\n\026\n400x300;" .. ("p"):rep(200))
            eqList(env.packedNames(), { "0001.jpg", "0002.jpg", "0003.jpg" })
            eq(logged(env, "shrunk row by row"), 0, "no summary when nothing was shrunk")
            -- fails mid-way: the page's own bytes, counted, logged, closed
            for _, case in ipairs({ { fail_at = 3 }, { fail_finish = true } }) do
                local rec2, calls2 = {}, {}
                local env2 = makeEnv{ server = makeServer(inBatchZip()) }
                env2.deps.convert = noPngConvert(calls2, rec2)
                env2.deps.shrink = fakeShrink(env2, rec2)
                for k, v in pairs(case) do rec2[k] = v end
                env2.start(); env2.drain()
                eq(env2.done[1].path, DEST)
                eq(env2.done[1].failures, 1, "counted")
                eq(rec2.closed, 1, "reader closed")
                eqList(env2.packedNames(), { "0001.jpg", "0002.png", "0003.jpg" })
                assert(env2.fs.files[DEST]:find("0002.png=" .. SMALL_PNG .. "\n", 1, true), "bytes kept")
                eq(logged(env2, "page 2 copied unchanged: "), 1)
                eq(#calls2, 2, "page 3 still converted")
            end
        end)
    end)

    test("job: cancel, suspend or offline mid-way through an in-batch PNG; a restart redoes it and the rest in order", function()
        withSlice(1201 * 40, function()
            for _, how in ipairs({ "cancel", "suspend", "offline" }) do
                local rec, calls = {}, {}
                local z = inBatchZip()
                local env = makeEnv{ server = makeServer(z) }
                env.deps.convert = noPngConvert(calls, rec)
                env.deps.shrink = fakeShrink(env, rec)
                env.start{ settings = { split = true } }
                while rec.steps < 3 do assert(env.step(), "never shrunk") end
                env.handle[how](env.handle)
                env.drain()
                eq(env.done[1].reason, ({ cancel = "cancelled", suspend = "suspended", offline = "offline" })[how])
                eq(rec.steps, 3, how .. ": no slice after the stop")
                eq(rec.closed, 1, how .. ": reader closed")
                eq(#calls, 1, how .. ": page 3 not started")
                local st = stateOf(env)
                eq(st.done[1], 1); eq(st.done[2], nil, how .. ": page 2 not done")
                local rec2, calls2 = {}, {}
                local env2 = makeEnv{ fs = env.fs, server = makeServer(z) }
                env2.deps.convert = noPngConvert(calls2, rec2)
                env2.deps.shrink = fakeShrink(env2, rec2)
                env2.start{ settings = { split = true } }
                env2.drain()
                eq(env2.done[1].path, DEST, how)
                eq(env2.done[1].failures, 0, how)
                eq(rec2.steps, 8, how .. ": redone from the start")
                eq(#calls2, 1, how .. ": page 1 not redone"); eq(calls2[1].name, "3.jpg"); eq(calls2[1].steps, 8)
                eqList(env2.packedNames(), { "0001.jpg", "0002a.jpg", "0002b.jpg", "0003.jpg" }, how)
                eq(logged(env2, "1 page(s) shrunk row by row"), 1, how)
            end
        end)
    end)

    test("job: slices follow the clock toward SHRINK_SLICE_SECONDS, at most halved or doubled a step", function()
        withSlice(1201 * 40, function()
            local rec = {}
            local env = makeEnv{ server = makeServer(inBatchZip()) }
            env.deps.shrink = fakeShrink(env, rec)
            local rows_seen = {}
            local clock = 0
            env.deps.clock = function() return clock end
            local shrink = env.deps.shrink
            env.deps.shrink = function(...)
                local o, err = shrink(...)
                if not o then return nil, err end
                local step = o.step
                -- each row "takes" 1 ms: 40 rows 40 ms, so the next asks 75
                o.step = function(self, rows)
                    rows_seen[#rows_seen + 1] = rows
                    clock = clock + rows * 0.001
                    return step(self, rows)
                end
                return o
            end
            env.start(); env.drain()
            eq(env.done[1].failures, 0)
            eq(rows_seen[1], 40); eq(rows_seen[2], 75); eq(rows_seen[3], 75)
        end)
    end)

    do
        local name = "job: a real oversized PNG goes through cf_png and the codec in slices, strings stay small"
        local codec = require("cf_codec")
        local okf = pcall(require, "ffi")
        local t = okf and codec._turbo()
        if not (okf and t and require("cf_inflate").available) then
            skip(name, "needs LuaJIT ffi, zlib and libturbojpeg")
        else
            test(name, function()
                local pngmod = require("cf_png")
                -- 1500 x 1000 RGB, dark left half, light right half, stored
                -- (uncompressed): a 4.5 MB entry
                local row = ("\40\40\40"):rep(750) .. ("\220\220\220"):rep(750)
                local rows = {}
                for y = 1, 1000 do rows[y] = row end
                local png = makePng{ w = 1500, h = 1000, ctype = 2, rows = rows, idat_size = 100000 }
                assert(#png > 4000000)
                withLimits(256 * 1024, 1024 * 1024, function()
                    local z = makeZip{ page("1.jpg", 50), { name = "2.png", data = png } }
                    local env = makeEnv{ server = makeServer(z) }
                    env.deps.screen = function() return 300, 400, false end
                    local biggest_read, steps = 0, 0
                    env.deps.shrink = function(path, ...)
                        local data, pos = env.fs.files[path], 0
                        local src = {}
                        function src:read(n)
                            if pos >= #data then return nil end
                            local r = data:sub(pos + 1, pos + n)
                            pos = pos + #r
                            biggest_read = math.max(biggest_read, #r)
                            return r
                        end
                        local obj, err = codec.shrinkPng(src, ...)
                        if not obj then return nil, err end
                        local step = obj.step
                        obj.step = function(self, n) steps = steps + 1; return step(self, n) end
                        return obj
                    end
                    local seen = watchPack(env)
                    env.start{ settings = { split = true, direction = "rtl" } }
                    env.drain()
                    eq(env.done[1].path, DEST, tostring(env.done[1].reason) .. " " .. table.concat(env.logs, "; "))
                    eq(env.done[1].failures, 0)
                    eqList(env.packedNames(), { "0001.jpg", "0002a.jpg", "0002b.jpg" })
                    for _, n in ipairs({ "0002a.jpg", "0002b.jpg" }) do
                        local f, w, h, color = codec.probe(seen.data[n])
                        eq(f, "jpeg", n); eq(w, 300, n); eq(h, 400, n); eq(color, false, n)
                    end
                    -- k = 2 (750 x 1000 halves to 300 x 400): 1000 rows of
                    -- 4501 bytes, 232 a slice
                    eq(steps, 5, "slices")
                    eq(logged(env, "1500x1000 PNG, shrinking row by row at 1/2 to 750x500"), 1)
                    -- the largest strings: a request, a read of the page file, an output page
                    assert(env.server.biggest <= 256 * 1024, "request of " .. env.server.biggest)
                    assert(biggest_read <= pngmod.READ_CHUNK, "read of " .. biggest_read)
                    assert(env.fs.biggest <= 256 * 1024, "write of " .. env.fs.biggest)
                    eq(pngmod._live, 0, "everything freed")
                end)
            end)
        end
    end

    do
        local name = "job: a real 4-bit palette PNG in a normal batch goes through cf_png from memory, in slices"
        local codec = require("cf_codec")
        local okf = pcall(require, "ffi")
        local t = okf and codec._turbo()
        if not (okf and t and require("cf_inflate").available) then
            skip(name, "needs LuaJIT ffi, zlib and libturbojpeg")
        else
            test(name, function()
                local pngmod = require("cf_png")
                local plte = {}
                for i = 0, 15 do plte[#plte + 1] = string.char(i * 17, i * 17, i * 17) end
                local png = makePng{ w = 600, h = 800, ctype = 3, depth = 4, plte = table.concat(plte),
                                     px = function(x, y) return { (math.floor(x / 50) + math.floor(y / 100)) % 16 } end,
                                     filter = function(y) return (y * 3 + 1) % 5 end,
                                     z = function(raw) return zlibDeflate(raw, 6) end, idat_size = 8192 }
                local z = makeZip{ page("1.jpg", 50), { name = "2.png", data = png }, page("3.jpg", 50) }
                local env = makeEnv{ server = makeServer(z) }
                env.deps.screen = function() return 300, 400, false end
                local calls = {}
                env.deps.convert = noPngConvert(calls)
                local steps, sources = 0, {}
                env.deps.shrink = function(src, ...)
                    sources[#sources + 1] = src
                    local obj, err = codec.shrinkPng(src, ...)
                    if not obj then return nil, err end
                    local step = obj.step
                    obj.step = function(self, n) steps = steps + 1; return step(self, n) end
                    return obj
                end
                local seen = watchPack(env)
                withSlice(301 * 100, function()
                    env.start(); env.drain()
                end)
                eq(env.done[1].path, DEST, tostring(env.done[1].reason) .. " " .. table.concat(env.logs, "; "))
                eq(env.done[1].failures, 0)
                eq(#sources, 1); eq(type(sources[1]), "table"); eq(sources[1].bytes, png, "the entry's own string")
                eq(steps, 8, "800 rows, 100 a slice")
                eqList(env.packedNames(), { "0001.jpg", "0002.jpg", "0003.jpg" })
                local f, w, h, color = codec.probe(seen.data["0002.jpg"])
                eq(f, "jpeg"); eq(w, 300); eq(h, 400); eq(color, false)
                eq(#calls, 2, "only the JPEGs reached convert")
                eq(logged(env, "1 page(s) shrunk row by row in "), 1)
                eq(pngmod._live, 0, "everything freed")
            end)
        end
    end

    test("pack: a file over the limit is added from its path, smaller ones from memory", function()
        local saved_arch = package.loaded["ffi/archiver"]
        local calls = {}
        local function fakeArchiver(with_addPath)
            local Writer = {}
            Writer.__index = Writer
            function Writer:new() return setmetatable({}, Writer) end
            function Writer:open(p) calls[#calls + 1] = { "open", p }; return true end
            function Writer:setZipCompression(m) calls[#calls + 1] = { "store", m }; return true end
            function Writer:addFileFromMemory(n, d) calls[#calls + 1] = { "memory", n, #d }; return true end
            if with_addPath then
                function Writer:addPath(n, path, recursive) calls[#calls + 1] = { "path", n, path, recursive }; return true end
            end
            function Writer:close() calls[#calls + 1] = { "close" } end
            return { Writer = Writer }
        end
        local fs = job._defaultFs()
        local base = os.tmpname()
        local dir, stem = base:match("^(.*)/([^/]*)$")
        local big, small = stem .. "-big", stem .. "-small"
        local function put(n, d) local f = assert(io.open(dir .. "/" .. n, "wb")); f:write(d); f:close() end
        put(big, ("B"):rep(3000)); put(small, ("s"):rep(10))
        eq(fs.size(dir .. "/" .. big), 3000)
        local ok, err = pcall(function()
            withLimits(nil, 1000, function()
                package.loaded["ffi/archiver"] = fakeArchiver(true)
                assert(job._defaultPack(fs)(dir, { small, big }, {}, dir .. "/" .. stem .. "-out"))
                eq(calls[3][1], "memory"); eq(calls[3][2], small)
                eq(calls[4][1], "path"); eq(calls[4][2], big); eq(calls[4][3], dir .. "/" .. big); eq(calls[4][4], false)
                -- no addPath in this KOReader: read and added from memory
                calls = {}
                package.loaded["ffi/archiver"] = fakeArchiver(false)
                assert(job._defaultPack(fs)(dir, { small, big }, {}, dir .. "/" .. stem .. "-out"))
                eq(calls[4][1], "memory"); eq(calls[4][3], 3000)
            end)
        end)
        package.loaded["ffi/archiver"] = saved_arch
        os.remove(dir .. "/" .. big); os.remove(dir .. "/" .. small); os.remove(base)
        if not ok then error(err, 0) end
    end)

    --------------------------------------------------------------------
    -- Worker processes (2026-12-10): fakes for deps.spawn, reap, terminate
    --------------------------------------------------------------------

    -- mode per worker (opts.modes[n] overrides mode for the n-th spawn):
    --   "sync"   fn runs inside spawn; the first look reaps it
    --   number   fn runs at the n-th look, which reaps it (n scheduler ticks)
    --   "die"    fn never runs; the first look reaps it
    --   "hang"   never finishes until killed
    -- opts.refuse: spawn fails. opts.after(h): called once fn has run.
    -- w.running now, w.max_running, w.spawned, w.killed, w.list.
    local function fakeWorkers(env, mode, opts)
        opts = opts or {}
        local w = { running = 0, max_running = 0, spawned = 0, killed = 0, list = {} }
        local function run(h)
            h.fn(); h.ran = true
            if opts.after then opts.after(h) end
        end
        env.deps.spawn = function(fn)
            if opts.refuse then return nil, "fork failed: no memory" end
            w.spawned = w.spawned + 1
            local h = { fn = fn, looks = 0, n = w.spawned, mode = (opts.modes and opts.modes[w.spawned]) or mode }
            w.list[#w.list + 1] = h
            w.running = w.running + 1
            w.max_running = math.max(w.max_running, w.running)
            if h.mode == "sync" then run(h) end
            return h
        end
        env.deps.reap = function(h, wait)
            if h.reaped then return true end
            local done = false
            if h.killed or h.mode == "sync" or h.mode == "die" then
                done = true
            elseif type(h.mode) == "number" then
                h.looks = h.looks + 1
                if h.looks >= h.mode or wait then run(h); done = true end
            end
            if done then h.reaped = true; w.running = w.running - 1 end
            return done
        end
        env.deps.terminate = function(h)
            if not h.reaped and not h.killed then h.killed = true; w.killed = w.killed + 1 end
        end
        return w
    end

    local function strays(fs)
        local out = {}
        for p in pairs(fs.files) do
            if p:find("%.wtmp$") or p:find("/worker%-%d+%.result") then out[#out + 1] = p end
        end
        return out
    end

    -- Runs the same zip in-process and with workers: env, env_w, w.
    local function bothWays(z, setup, mode, opts, start)
        local env = makeEnv{ server = makeServer(z) }
        if setup then setup(env) end
        env.start(start); env.drain()
        local env_w = makeEnv{ server = makeServer(z) }
        if setup then setup(env_w) end
        local w = fakeWorkers(env_w, mode, opts)
        env_w.start(start); env_w.drain()
        return env, env_w, w
    end

    local function sameBook(a, b, what)
        eq(a.done[1].path, DEST, (what or "") .. " in-process: " .. tostring(a.done[1].reason))
        eq(b.done[1].path, DEST, (what or "") .. " workers: " .. tostring(b.done[1].reason))
        eqList(b.packedNames(), a.packedNames(), (what or "") .. " packed names")
        eq(b.fs.files[DEST], a.fs.files[DEST], (what or "") .. " the book, byte for byte")
        eq(b.done[1].failures, a.done[1].failures, (what or "") .. " failures")
    end

    -- A bit of everything: JPEGs, an in-batch PNG, an oversized PNG, a
    -- JPEG that won't convert, notes and the original ComicInfo.xml.
    local function mixedZip()
        return makeZip{ page("1.jpg", 50), { name = "2.png", data = SMALL_PNG }, page("3.jpg", 50),
                        { name = "ComicInfo.xml", data = "<ComicInfo><Title>Orig</Title></ComicInfo>" },
                        { name = "4.png", data = BIG_PNG }, page("5.jpg", 50), page("6.jpg", 120),
                        { name = "notes.txt", data = "hi" }, page("7.jpg", 50), page("8.jpg", 50) }
    end
    local function mixedSetup(env)
        local rec = {}
        env.rec = rec
        env.deps.shrink = fakeShrink(env, rec)
        env.deps.convert = function(data)
            if data:sub(1, 8) == "\137PNG\r\n\026\n" then error("a PNG reached the general path") end
            if data:find("^6%.jpg:") then return nil, "boom" end
            return { "fit:" .. data }
        end
    end

    test("job: workers: children run at normal priority (nice 0)", function()
        eq(job.WORKER_NICE, 0)
    end)

    test("job: workers: synchronous workers make the same book as the in-process path", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                for _, split in ipairs({ false, true }) do
                    local env, env_w, w = bothWays(mixedZip(), mixedSetup, "sync", nil, { settings = { split = split } })
                    sameBook(env, env_w, split and "split" or "whole")
                    eq(env_w.done[1].failures, 1, "page 6 copied through")
                    assert(w.spawned >= 4, "pages went to workers: " .. w.spawned)
                    eq(w.running, 0, "every worker reaped")
                    eq(env_w.rec.steps, 2, "two PNGs, each read flat out in one step")
                    eq(logged(env_w, "converting in up to " .. job.WORKERS .. " worker process(es)"), 1)
                    eq(logged(env_w, "2 page(s) shrunk row by row in "), 1, table.concat(env_w.logs, "; "))
                    eq(logged(env, "2 page(s) shrunk row by row in "), 1)
                    eq(logged(env_w, "page 6 copied unchanged: boom"), 1, "the worker's log line")
                    eq(logged(env_w, "page 4: 400x300 PNG, shrinking row by row"), 1)
                    eq(logged(env_w, "timing: workers " .. w.spawned .. " started, 0 failed, 0 batch(es) done here"), 1)
                    eq(logged(env, "timing: workers"), 0, "no worker line in-process")
                    eq(logged(env_w, "(cpu "), 1, "worker cpu in the third timing line")
                    eq(logged(env_w, "; parent cpu "), 1, "parent cpu in the third timing line")
                    assert(env_w.fs.files[DEST]:find("<Title>Orig</Title>", 1, true), "original ComicInfo kept")
                    eq(#strays(env_w.fs), 0, "no worker files left")
                    monotonic(env_w, #mixedZip())
                    noSecretsIn(env_w)
                end
            end)
        end)
    end)

    -- The parent's collections with workers: only when the heap has grown
    -- by PARENT_GC_GROW, and once before the pack; in-process, per page.
    test("job: workers: the parent collects only when its heap grows, and once before packing", function()
        withLimits(300, 1000, function()
            local function gcs(env)
                for _, m in ipairs(env.logs) do
                    local n = m:match("^comicfit: timing: write.- gc [%d%.]+ s %((%d+)%)")
                    if n then return tonumber(n) end
                end
            end
            local function runWith(grow, workers)
                local env = makeEnv{ server = makeServer(makeZip(EIGHT)) }
                local heap = 50000
                local fetch = env.deps.fetch
                env.deps.fetch = function(...) heap = heap + grow; return fetch(...) end
                env.deps.heapKB = function() return heap end
                local w = workers and fakeWorkers(env, "sync") or nil
                env.start(); env.drain()
                eq(env.done[1].path, DEST)
                return env, w
            end
            -- a heap that never grows: one collection, before the pack
            local env, w = runWith(0, true)
            assert(w.spawned >= 2, "batches went to workers")
            eq(gcs(env), 1, "only the one before packing")
            -- growing past the limit with every request: once per batch, plus the pack
            local grow = job.PARENT_GC_GROW / 1024 + 1
            env, w = runWith(grow, true)
            eq(gcs(env), w.spawned + 1, "a collection per finished batch")
            -- just under the limit for each request: every second batch
            env, w = runWith(math.floor(job.PARENT_GC_GROW / 1024 / 2) + 1, true)
            assert(gcs(env) < w.spawned + 1 and gcs(env) >= 2, "only some batches collect: " .. gcs(env))
            -- in-process: a collection per page, heap or no heap
            local a = gcs((runWith(0, false)))
            local b = gcs((runWith(grow, false)))
            eq(a, 8, "per page"); eq(b, 8, "per page")
        end)
    end)

    test("job: workers: deferred workers, at most WORKERS running and WORKERS + 1 bodies held", function()
        withLimits(300, 1000, function()
            for _, ticks in ipairs({ 1, 3, 12 }) do
                local env = makeEnv{ server = makeServer(makeZip(EIGHT)) }
                env.start(); env.drain()
                local env_w = makeEnv{ server = makeServer(makeZip(EIGHT)) }
                local w = fakeWorkers(env_w, ticks)
                env_w.start()
                local max_running, max_bodies, n = 0, 0, 0
                while env_w.step() do
                    n = n + 1; assert(n < 100000, "runaway job")
                    local r, b = env_w.handle._workerStats()
                    max_running, max_bodies = math.max(max_running, r), math.max(max_bodies, b)
                    assert(r <= job.WORKERS, "running " .. r)
                    assert(b <= job.WORKERS + 1, "bodies " .. b)
                end
                sameBook(env, env_w, ticks .. " ticks")
                if ticks > 3 then eq(w.max_running, job.WORKERS, ticks .. ": all at once"); eq(max_running, job.WORKERS)
                elseif ticks > 1 then assert(w.max_running >= 2 and max_running >= 2, ticks .. ": overlapping") end
                eq(w.spawned, 4, "one worker a batch"); eq(w.running, 0)
                -- slow workers: both busy and one more batch fetched, waiting for them
                if ticks > 3 then eq(max_bodies, job.WORKERS + 1, ticks .. ": fetched one ahead") end
                local wait = nil
                for _, m in ipairs(env_w.logs) do wait = wait or m:match("wait ([%d%.]+) s; parent cpu") end
                if ticks > 3 then assert(tonumber(wait) > 0, "waiting counted: " .. tostring(wait)) end
            end
        end)
    end)

    test("job: workers: one that dies, leaves half a result or hangs has its pages redone here, once", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                -- dies outright (the second worker: page 2's PNG, and 3)
                local env, env_w, w = bothWays(mixedZip(), mixedSetup, "sync", { modes = { [2] = "die" } })
                sameBook(env, env_w, "died")
                eq(logged(env_w, "left no result: doing them here"), 1, table.concat(env_w.logs, "; "))
                assert(logged(env_w, "1 failed, 1 batch(es) done here") == 1, "counted")
                eq(w.list[2].ran, nil)
                local spawned_ok = w.spawned
                -- the same with every worker dying: each batch is redone once, never handed out again
                local env2, env2_w, w2 = bothWays(mixedZip(), mixedSetup, "die")
                sameBook(env2, env2_w, "all died")
                eq(logged(env2_w, job.MAX_WORKER_FAILURES .. " workers failed: converting here from now on"), 1)
                eq(w2.spawned, job.MAX_WORKER_FAILURES, "workers off after that many")
                assert(spawned_ok > w2.spawned)
                -- half a result: one output missing, or of the wrong size
                for _, harm in ipairs({ "remove", "shorten" }) do
                    local e3 = makeEnv{ server = makeServer(mixedZip()) }
                    mixedSetup(e3); e3.start(); e3.drain()
                    local e3w = makeEnv{ server = makeServer(mixedZip()) }
                    mixedSetup(e3w)
                    local w3 = fakeWorkers(e3w, "sync", { after = function(h)
                        if h.n ~= 1 then return end
                        local p = WORK .. "/0001.jpg"
                        assert(e3w.fs.files[p], "the first worker wrote page 1")
                        if harm == "remove" then e3w.fs.files[p] = nil else e3w.fs.files[p] = e3w.fs.files[p]:sub(2) end
                    end })
                    e3w.start(); e3w.drain()
                    sameBook(e3, e3w, harm)
                    eq(logged(e3w, " left 1 page(s) unfinished: doing them here"), 1, table.concat(e3w.logs, "; "))
                    eq(w3.killed, 0)
                end
                -- hangs: killed after its time, then redone
                local e4, e4w, w4 = bothWays(mixedZip(), mixedSetup, "sync", { modes = { [3] = "hang" } })
                sameBook(e4, e4w, "hung")
                eq(w4.killed, 1, "killed"); eq(w4.list[3].reaped, true, "and reaped")
                eq(logged(e4w, "took too long: doing them here"), 1)
            end)
        end)
    end)

    test("job: workers: cancel, suspend or offline mid-job kill and reap every worker and leave no worker files", function()
        withLimits(300, 1000, function()
            for _, how in ipairs({ "cancel", "suspend", "offline" }) do
                local env = makeEnv{ server = makeServer(makeZip(EIGHT)) }
                local w = fakeWorkers(env, "hang")
                local spawn = env.deps.spawn
                env.deps.spawn = function(fn)
                    -- a child that has written half an output and a result in progress
                    env.fs.files[WORK .. "/000" .. (w.spawned + 1) .. ".jpg.wtmp"] = "HALF"
                    env.fs.files[WORK .. "/worker-" .. (w.spawned + 1) .. ".result.wtmp"] = "comicfit-worker 1\n"
                    return spawn(fn)
                end
                env.start()
                local n = 0
                while w.running < job.WORKERS do assert(env.step(), "never all workers"); n = n + 1 end
                -- run until the parent is only waiting on them
                while not env.handle:isWaiting() do assert(env.step()) end
                env.handle[how](env.handle)
                eq(env.handle:isRunning(), false, how .. ": stopped at once while waiting")
                env.drain()
                eq(env.done[1].reason, ({ cancel = "cancelled", suspend = "suspended", offline = "offline" })[how])
                eq(w.killed, job.WORKERS, how .. ": all killed"); eq(w.running, 0, how .. ": all reaped")
                for _, h in ipairs(w.list) do eq(h.reaped, true, how .. ": reaped") end
                eq(#strays(env.fs), 0, how .. ": " .. table.concat(strays(env.fs), ", "))
                assert(env.fs.files[WORK .. "/" .. job.STATE_FILE], "state kept for a resume")
                local st = stateOf(env)
                for i = 1, 8 do eq(st.done[i], nil, how .. ": page " .. i .. " not done") end
                eq(env.standby, 0)
            end
            -- a stop between steps (not waiting) does the same at the next step
            local env = makeEnv{ server = makeServer(makeZip(EIGHT)) }
            local w = fakeWorkers(env, "hang")
            env.start()
            while w.running < 1 do assert(env.step()) end
            env.handle:cancel(); env.drain()
            eq(env.done[1].reason, "cancelled"); eq(w.running, 0); eq(w.killed, w.spawned)
        end)
    end)

    test("job: workers: a restart after a kill ignores stray worker files and half-written outputs", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                local z = mixedZip()
                local env = makeEnv{ server = makeServer(z) }
                mixedSetup(env)
                local w = fakeWorkers(env, 4)
                env.start()
                local function isDone(i)
                    return env.fs.files[WORK .. "/" .. job.STATE_FILE] ~= nil and stateOf(env).done[i] ~= nil
                end
                while not isDone(1) do assert(env.step()) end
                while w.running < 1 do assert(env.step()) end
                assert(not isDone(5), "page 5 not done yet")
                -- KOReader killed here: no finish. A child had half-written page 5
                -- under its real name, another a .wtmp and a result claiming it.
                env.fs.files[WORK .. "/0005.jpg"] = "HALF"
                env.fs.files[WORK .. "/0005.jpg.wtmp"] = "HALF"
                env.fs.files[WORK .. "/worker-7.result"] = "comicfit-worker 1\npage 5 0 - 1 0005.jpg 4 0\nseconds 1\nend\n"
                local done_before = stateOf(env).done
                local ref = makeEnv{ server = makeServer(z) }
                mixedSetup(ref); ref.start(); ref.drain()
                local env2 = makeEnv{ fs = env.fs, server = makeServer(z) }
                mixedSetup(env2)
                local w2 = fakeWorkers(env2, 2)
                local seen = watchPack(env2)
                env2.start(); env2.drain()
                sameBook(ref, env2, "resumed")
                assert(not env2.fs.files[DEST]:find("HALF", 1, true), "half output in the book")
                for _, n in ipairs(seen.files) do
                    assert(not n:find("%.wtmp$") and not n:find("^worker%-"), "stray at pack time: " .. n)
                end
                assert(done_before[1], "page 1 was done"); eq(logged(env2, "resuming "), 1)
                assert(w2.spawned >= 1)
            end)
        end)
    end)

    test("job: workers: an oversized streamed page goes through a worker, and a dead one is redone from the file", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                -- the PNG: read flat out in the child, the original removed
                for _, mode in ipairs({ "sync", 2 }) do
                    local env, env_w, w = bothWays(bigPngZip(0), function(e)
                        e.rec = {}; e.deps.shrink = fakeShrink(e, e.rec)
                    end, mode, nil, { settings = { split = true } })
                    sameBook(env, env_w, "png")
                    eq(env_w.rec.steps, 1, "one step: the worker's"); eq(env.rec.steps, 8)
                    eq(w.spawned, 3, "page 1, the streamed page 2, page 3")
                    eq(logged(env_w, "page 2: 400x300 PNG, shrinking row by row at 1/2 to 200x150"), 1)
                    eq(logged(env_w, "page 2: shrunk in "), 1)
                    assert(env_w.fs.files[DEST]:find("0002a.jpg=jpg:" .. #BIG_PNG .. ":L\n", 1, true))
                end
                -- a JPEG streamed as 0002.jpg, converted to 0002.jpg: the output
                -- waits as .wtmp until the parent takes it; a dead worker
                -- leaves the streamed original whole for the redo here
                local z = makeZip{ page("1.jpg", 50), { name = "2.jpg", data = BIG_JPG }, page("3.jpg", 50) }
                local function jpegSetup(e)
                    e.deps.convert = function(d, _, _, _, _, opts)
                        return { "fit:" .. #d .. ":" .. tostring(opts and opts.fast_only) }
                    end
                end
                for _, modes in ipairs({ {}, { [2] = "die" } }) do
                    local env, env_w = bothWays(z, jpegSetup, "sync", { modes = modes })
                    sameBook(env, env_w, "jpeg")
                    assert(env_w.fs.files[DEST]:find("0002.jpg=fit:" .. #BIG_JPG .. ":true\n", 1, true))
                    if modes[2] then
                        eq(logged(env_w, "worker for page 2 left no result: doing them here"), 1)
                        eq(logged(env_w, "page 2: big JPEG converted in "), 1, "redone here")
                    end
                end
            end)
        end)
    end)

    test("job: workers: a deferred output is renamed by the parent only when it takes the page", function()
        withLimits(300, 1000, function()
            local z = makeZip{ page("1.jpg", 50), { name = "2.jpg", data = BIG_JPG }, page("3.jpg", 50) }
            local env = makeEnv{ server = makeServer(z) }
            env.deps.convert = function(d) return { "fit:" .. #d } end
            local after_child
            fakeWorkers(env, "sync", { after = function(h)
                if h.n == 2 then
                    after_child = { wtmp = env.fs.files[WORK .. "/0002.jpg.wtmp"], orig = env.fs.files[WORK .. "/0002.jpg"] }
                end
            end })
            env.start(); env.drain()
            eq(env.done[1].path, DEST)
            eq(after_child.wtmp, "fit:" .. #BIG_JPG, "the child left its output as .wtmp")
            eq(after_child.orig, BIG_JPG, "and the streamed original untouched")
            assert(env.fs.files[DEST]:find("0002.jpg=fit:" .. #BIG_JPG .. "\n", 1, true))
        end)
    end)

    test("job: workers: copy-through results are honoured, in a batch and for a streamed page", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                -- in a batch: convert fails for page 6 (mixedSetup)
                local env, env_w = bothWays(mixedZip(), mixedSetup, "sync")
                sameBook(env, env_w)
                assert(env_w.fs.files[DEST]:find("0006.jpg=6.jpg:" .. ("x"):rep(120) .. "\n", 1, true), "bytes kept")
                eq(env_w.done[1].failures, 1, "counted")
                -- a streamed PNG the reader refuses: "copy", kept as streamed, counted
                local env2, env2_w = bothWays(bigPngZip(0), function(e)
                    e.rec = { refuse = "unsupported: interlaced PNG" }; e.deps.shrink = fakeShrink(e, e.rec)
                end, "sync")
                sameBook(env2, env2_w, "refused")
                eq(env2_w.done[1].failures, 1)
                eqList(env2_w.packedNames(), { "0001.jpg", "0002.png", "0003.jpg" })
                eq(logged(env2_w, "page 2 copied unchanged: unsupported: interlaced PNG"), 1)
                -- a page that isn't an image: the worker's line, copied, counted
                local z3 = makeZip{ page("1.jpg", 50), page("2.jpg", 50) }
                local env3, env3_w = bothWays(z3, function(e)
                    e.deps.probe = function(d) if d:find("^2%.jpg") then return nil end; return "jpeg" end
                end, "sync")
                sameBook(env3, env3_w, "probe")
                eq(logged(env3_w, "page 2 is not an image it can read"), 1)
            end)
        end)
    end)

    test("job: workers: a batch whose bytes are bad stops the job as it would here", function()
        local function bad(e) e.deps.inflate = function() return nil, "bad deflate" end end
        local z = makeZip{ page("1.jpg"), { name = "2.jpg", data = "zzzz", method = 8, usize = 10 } }
        local env, env_w = bothWays(z, bad, "sync")
        eq(env.done[1].reason, "unsupported"); eq(env_w.done[1].reason, "unsupported")
        eq(logged(env_w, "inflate failed for page 2: bad deflate"), 1)
        eq(#strays(env_w.fs), 0)
    end)

    test("job: workers: no fork, no workers: spawn refused or missing runs everything here", function()
        withLimits(300, 1000, function()
            withSlice(1201 * 40, function()
                local env, env_w, w = bothWays(mixedZip(), mixedSetup, "sync", { refuse = true })
                sameBook(env, env_w, "refused")
                eq(w.spawned, 0)
                eq(logged(env_w, "could not start a worker (fork failed: no memory): converting here from now on"), 1)
                -- no converter: no workers at all
                local env2 = makeEnv{ server = makeServer(makeZip(EIGHT)), convert = false }
                local w2 = fakeWorkers(env2, "sync")
                env2.start(); env2.drain()
                eq(env2.done[1].path, DEST); eq(w2.spawned, 0)
                eq(logged(env2, "worker"), 0)
                -- WORKERS = 0 turns them off
                local old = job.WORKERS
                job.WORKERS = 0
                local ok, err = pcall(function()
                    local env3 = makeEnv{ server = makeServer(makeZip(EIGHT)) }
                    local w3 = fakeWorkers(env3, "sync")
                    env3.start(); env3.drain()
                    eq(env3.done[1].path, DEST); eq(w3.spawned, 0)
                end)
                job.WORKERS = old
                if not ok then error(err, 0) end
            end)
        end)
    end)

    test("job: workers: the result file parser takes only whole, well-formed results", function()
        local ok = "comicfit-worker 1\nlog page 2 copied unchanged: x y\npage 2 1 - 1 0002.png 10 0\n"
            .. "page 3 0 0.500 2 0003a.jpg 5 0 0003b.jpg 6 1\ncopy 4 too big\nerror 5 truncated\nseconds 1.25\nend\n"
        local r = assert(job.parseResult(ok))
        eq(r.logs[1], "page 2 copied unchanged: x y"); eq(r.pages[2].failed, true); eq(r.pages[2].secs, nil)
        eq(r.pages[3].secs, 0.5); eq(r.pages[3].names[2], "0003b.jpg"); eq(r.pages[3].sizes[2], 6)
        eq(r.pages[3].defer[1], false); eq(r.pages[3].defer[2], true)
        eq(r.copies[4], "too big"); eq(r.errors[5], "truncated"); eq(r.seconds, 1.25); eq(r.cpu, 0, "no cpu line: 0")
        eq(assert(job.parseResult((ok:gsub("seconds 1.25\n", "seconds 1.25\ncpu 0.75\n")))).cpu, 0.75, "cpu line")
        eq(job.parseResult(ok:gsub("end\n$", "")), nil, "no end line")
        eq(job.parseResult(""), nil); eq(job.parseResult(nil), nil)
        eq(job.parseResult("comicfit-worker 2\nend\n"), nil, "another version")
        eq(job.parseResult("comicfit-worker 1\npage 2 0 - 1 ../x.jpg 3 0\nend\n"), nil, "a path")
        eq(job.parseResult("comicfit-worker 1\npage 2 0 - 1 0003.jpg 3 0\nend\n"), nil, "another page's name")
        eq(job.parseResult("comicfit-worker 1\npage 2 0 - 2 0002a.jpg 3 0\nend\n"), nil, "a name short")
    end)

    test("job: workers: the child function writes outputs atomically and a result, never raising", function()
        local fs = makeFs()
        fs.dirs["/w"] = true
        local body = makeZip{ page("1.jpg", 20), page("2.jpg", 20) }
        local plan = assert(job.open("https://h/a", USER, PASS, { fetch = makeServer(body).fetch }))
        local tools = { fs = fs, inflate = function() end, convert = function(d) return { "fit:" .. d } end,
                        probe = fakeProbe, shrink = nil, readBig = fs.read, clock = function() return 0 end }
        eq(#plan.batches, 1)
        local task = { kind = "batch", work = "/w", result = "/w/worker-1.result", eff = { grayscale = true },
                       bw = 10, bh = 10, body = body, first = plan.batches[1].first, entries = plan.batches[1].entries }
        job.runWorker(task, tools)
        local r = assert(job.parseResult(fs.files["/w/worker-1.result"]))
        assert(fs.files["/w/worker-1.result"]:find("seconds [%d.]+\ncpu [%d.]+\nend\n"), "cpu line after seconds")
        eq(fs.files["/w/0001.jpg"], "fit:1.jpg:" .. ("x"):rep(20)); eq(r.pages[1].sizes[1], #fs.files["/w/0001.jpg"])
        eq(fs.files["/w/0002.jpg"], "fit:2.jpg:" .. ("x"):rep(20))
        eq(#strays(fs), 1, "only the result itself"); eq(fs.files["/w/worker-1.result.wtmp"], nil)
        -- a converter that throws, and a disk that fails: logged, left out, still a result
        fs.fail_write = function(p) return p:find("0002") end
        tools.convert = function(d) if d:find("^1") then error("kaboom") end; return { "fit:" .. d } end
        job.runWorker(task, tools)
        r = assert(job.parseResult(fs.files["/w/worker-1.result"]))
        eq(r.pages[1].failed, true, "page 1 copied through"); eq(r.pages[2], nil, "page 2 left out")
        assert(r.logs[#r.logs]:find("page 2: worker failed: ", 1, true), r.logs[#r.logs])
    end)

    test("job: a directory larger than the tail gets a second index request", function()
        local entries = {}
        for i = 1, 900 do entries[i] = { name = ("chapter-%04d/"):format(i) .. ("x"):rep(80) .. ".jpg", data = "A" .. i } end
        local z = makeZip(entries)
        local env = makeEnv{ server = makeServer(z) }
        env.start(); env.drain()
        eq(env.done[1].path, DEST)
        local r = env.server.requests
        eq(r[1].first, nil); eq(r[1].last, 65536)
        local info = zipindex.parseTail(z:sub(-65536), #z)
        eq(r[2].first, info.cd_offset); eq(r[2].last, info.cd_offset + info.cd_size - 1); eq(r[2].validator, '"e1"')
        eq(#env.packedNames(), 900)
        eq(env.progress[2][1], 65536 + info.cd_size, "both index requests count toward progress")
        eq(env.progress[#env.progress][1], #z)
    end)

    test("job: a zip with no pages stops with no pages", function()
        local env = makeEnv{ server = makeServer(makeZip{ {name = "readme.txt", data = "hi"} }) }
        env.start(); env.drain()
        eq(env.done[1].reason, "no pages"); eq(env.standby, 0); eq(env.fs.exists(WORK), false)
    end)

    test("job: the batch limit is 2 MB", function()
        eq(job.MAX_BATCH, 2 * 1024 * 1024)
    end)

    test("job: three network failures in a row stop, after waits of 2 s and 5 s", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.fail_at[2], srv.fail_at[3], srv.fail_at[4] = NET(), NET(), NET()
        local env = makeEnv{ server = srv }
        env.start(); env.drain()
        eq(#env.done, 1); eq(env.done[1].path, nil); eq(env.done[1].reason, "network: timeout")
        eq(#srv.requests, 4, "tail + three attempts at the batch")
        eqList(env.waits(), { 2, 5 }, "waits")
        eq(env.now, 7, "virtual time spent waiting"); eq(env.standby, 0)
        assert(env.fs.files[WORK .. "/" .. job.STATE_FILE], "work folder kept")
        noSecretsIn(env)
    end)

    test("job: two network failures then success carry on", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.fail_at[1], srv.fail_at[3] = NET("http 503"), NET("short body")
        local env = makeEnv{ server = srv }
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(#srv.requests, 4)
        eqList(env.waits(), { 2, 2 }, "each request gets its own three attempts")
        -- the same request is retried
        eq(srv.requests[1].last, srv.requests[2].last); eq(srv.requests[3].first, srv.requests[4].first)
    end)

    test("job: a 429 waits Retry-After or 30 s and does not count toward the three", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.fail_at[2], srv.fail_at[3], srv.fail_at[4], srv.fail_at[5] = RATE(7), RATE(nil), NET(), NET()
        local env = makeEnv{ server = srv }
        env.start(); env.drain()
        eq(env.done[1].path, DEST); eq(#srv.requests, 6)
        eqList(env.waits(), { 7, 30, 2, 5 }, "waits")
    end)

    test("job: a sixth 429 in a row stops", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        for n = 2, 7 do srv.fail_at[n] = RATE(nil) end
        local env = makeEnv{ server = srv }
        env.start(); env.drain()
        eq(env.done[1].reason, "network: rate limited"); eq(#srv.requests, 7)
        eqList(env.waits(), { 30, 30, 30, 30, 30 }, "waits")
    end)

    test("job: a Retry-After out of range is clamped", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.fail_at[2], srv.fail_at[3] = RATE(99999), RATE(-4)
        local env = makeEnv{ server = srv }
        env.start(); env.drain()
        eq(env.done[1].path, DEST)
        eqList(env.waits(), { job.MAX_RATE_LIMIT_WAIT, job.RATE_LIMIT_WAIT }, "waits")
    end)

    test("job: final failures are never retried", function()
        for _, err in ipairs{ "auth", "blocked", "redirect", "norange", "changed", "network: http 404" } do
            local srv = makeServer(makeZip{ page("1.jpg") })
            srv.fail_at[2] = err
            local env = makeEnv{ server = srv }
            env.start(); env.drain()
            eq(env.done[1].reason, err, err); eq(#srv.requests, 2, err .. " requests"); eq(#env.waits(), 0, err .. " waits")
        end
        -- a 401 on the very first request too
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.fail_at[1] = "auth"
        local env = makeEnv{ server = srv }
        env.start(); env.drain()
        eq(env.done[1].reason, "auth"); eq(#srv.requests, 1)
    end)

    for _, case in ipairs{ { "cancel", "cancelled" }, { "suspend", "suspended" }, { "offline", "offline" } } do
        local method, reason = case[1], case[2]
        test("job: " .. method .. " during a retry wait ends the job at once", function()
            local srv = makeServer(makeZip{ page("1.jpg") })
            srv.fail_at[2] = RATE(30)
            local env = makeEnv{ server = srv }
            env.start()
            assert(env.stepUntilWaiting(), "job never waited")
            local before = env.now
            env.handle[method](env.handle)
            eq(#env.done, 0, "on_done is deferred, not called from " .. method)
            eq(env.handle:isRunning(), false); eq(env.handle:isWaiting(), false)
            eq(env.standby, 0, "standby allowed at once")
            eq(env.unscheduled, 1, "the wait was unscheduled")
            env.drain()
            eq(#env.done, 1); eq(env.done[1].reason, reason); eq(env.now, before, "no time waited")
            eq(#srv.requests, 2, "no retry after " .. method)
            assert(env.fs.files[WORK .. "/" .. job.STATE_FILE], "work folder kept")
        end)
    end

    test("job: without unschedule a stale wait does nothing", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.fail_at[2] = NET()
        local env = makeEnv{ server = srv, unschedule = false }
        env.start()
        assert(env.stepUntilWaiting())
        env.handle:cancel(); env.drain()
        eq(#env.done, 1); eq(env.done[1].reason, "cancelled"); eq(#srv.requests, 2)
    end)

    test("job: offline when a wait ends stops before retrying", function()
        local srv = makeServer(makeZip{ page("1.jpg") })
        srv.fail_at[2] = NET()
        local env = makeEnv{ server = srv }
        env.start()
        assert(env.stepUntilWaiting())
        env.online = false
        env.drain()
        eq(env.done[1].reason, "offline"); eq(#srv.requests, 2); eq(env.standby, 0)
    end)

    test("job: cancel between steps still waits for the next step", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        env.start()
        env.handle:cancel()
        eq(env.handle:isRunning(), true, "ends at the next step")
        env.drain()
        eq(env.done[1].reason, "cancelled"); eq(#env.server.requests, 0)
    end)

    test("job: standby is prevented once and allowed once", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        env.start(); env.drain()
        eq(env.standby_calls, 2); eq(env.max_standby, 1); eq(env.standby, 0)
    end)

    --------------------------------------------------------------------
    -- Task 8: fit, the entry point other plugins call (cf_fit with cf_job)
    --------------------------------------------------------------------
    local fitmod = require("cf_fit")

    -- A fit environment on top of a job environment: defer goes through the
    -- same fake scheduler, so nothing runs until the test steps it.
    -- Each test starts with no running jobs, whatever an earlier one left.
    local function makeFitEnv(env, over)
        over = over or {}
        for k in pairs(fitmod.running) do fitmod.running[k] = nil end
        local fenv = {
            saved = function() return over.saved end,
            online = function() if over.online == nil then return true end return over.online end,
            defer = function(fn) env.deps.schedule(fn, 0) end,
            log = function(m) env.logs[#env.logs + 1] = m end,
            deps = env.deps,
        }
        return fenv
    end

    local function fitOpts(env, over)
        local o = {
            url = "https://h/opds/download/5/cbz/?x=" .. string.rep("t", 6), username = USER, password = PASS,
            dest_path = DEST, title = "Saga", authors = { "BKV" },
            on_progress = function(d, t) env.progress[#env.progress + 1] = { d, t } end,
            on_done = function(p, r, extra)
                env.done[#env.done + 1] = { path = p, reason = r, extra = extra }
            end,
        }
        for k, v in pairs(over or {}) do o[k] = v end
        return o
    end

    -- URLs are logged only through state.urlForLog: never the query.
    local function noUrlIn(env)
        for _, m in ipairs(env.logs) do
            assert(not m:find("?x=", 1, true) and not m:find(string.rep("t", 6), 1, true), "full url in a log line: " .. m)
        end
    end

    test("fit: a full run calls on_done(dest_path) once, later, and forgets the job", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("2.jpg"), page("1.jpg") }) }
        local h = fitmod.fit(fitOpts(env), makeFitEnv(env))
        assert(h and h.cancel, "a handle"); eq(#env.done, 0, "never from inside fit")
        eq(fitmod.running[DEST], h); eq(fitmod.count(), 1)
        env.drain()
        eq(#env.done, 1); eq(env.done[1].path, DEST); eq(env.done[1].reason, nil); eq(env.done[1].extra, nil, "only path and reason")
        eq(fitmod.running[DEST], nil); eq(fitmod.count(), 0)
        assert(env.fs.files[DEST], "book at dest_path")
        eq(env.progress[#env.progress][1], env.progress[#env.progress][2], "progress ends at the total")
        assert(env.logs[#env.logs]:find("fitted, 0 page", 1, true), env.logs[#env.logs])
        noSecretsIn(env); noUrlIn(env)
    end)

    test("fit: cancel gives on_done(nil, cancelled) once and keeps the work folder", function()
        withLimits(300, nil, function()
            local env = makeEnv{ server = makeServer(makeZip(EIGHT)) }
            local h = fitmod.fit(fitOpts(env), makeFitEnv(env))
            for _ = 1, 6 do env.step() end
            h:cancel(); h:cancel()
            env.drain()
            eq(#env.done, 1); eq(env.done[1].path, nil); eq(env.done[1].reason, "cancelled")
            assert(env.fs.files[WORK .. "/" .. job.STATE_FILE]); eq(env.fs.files[DEST], nil)
            eq(fitmod.count(), 0)
            assert(env.logs[#env.logs]:find("not fitted: cancelled", 1, true), env.logs[#env.logs])
            noSecretsIn(env); noUrlIn(env)
        end)
    end)

    test("fit: offline never starts a job and reports offline on the next tick", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        local h = fitmod.fit(fitOpts(env), makeFitEnv(env, { online = false }))
        assert(h and h.cancel); eq(#env.done, 0, "never from inside fit"); eq(h:isRunning(), true)
        h:cancel()
        env.drain()
        eq(#env.done, 1); eq(env.done[1].reason, "offline"); eq(#env.server.requests, 0); eq(env.standby_calls, 0)
        eq(h:isRunning(), false); eq(fitmod.count(), 0)
    end)

    test("fit: an online check that throws counts as offline", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        local fenv = makeFitEnv(env); fenv.online = function() error("no network manager") end
        fitmod.fit(fitOpts(env), fenv); env.drain()
        eq(env.done[1].reason, "offline")
    end)

    test("fit: with processing off it reports disabled and fetches nothing", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        fitmod.fit(fitOpts(env), makeFitEnv(env, { saved = { enabled = false } })); env.drain()
        eq(#env.done, 1); eq(env.done[1].reason, "disabled"); eq(#env.server.requests, 0)
    end)

    test("fit: missing url or dest_path is reported, not thrown", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        fitmod.fit(fitOpts(env, { url = false }), makeFitEnv(env))
        fitmod.fit(fitOpts(env, { dest_path = "" }), makeFitEnv(env))
        eq(#env.done, 0); env.drain()
        eq(#env.done, 2); assert(env.done[1].reason:find("^internal")); assert(env.done[2].reason:find("^internal"))
        eq(fitmod.count(), 0)
    end)

    test("fit: a second fit for a running dest_path returns the same handle and keeps the first callbacks", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg"), page("2.jpg") }) }
        local fenv = makeFitEnv(env)
        local h1 = fitmod.fit(fitOpts(env), fenv)
        env.step()
        local second = 0
        local h2 = fitmod.fit(fitOpts(env, { on_done = function() second = second + 1 end }), fenv)
        eq(h2, h1); eq(fitmod.count(), 1)
        env.drain()
        eq(#env.done, 1); eq(env.done[1].path, DEST); eq(second, 0, "the second caller's on_done is not called")
        eq(#env.server.requests, 2, "one job: tail + one batch")
        -- once it is over, a new fit starts a new job
        local env2 = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        local h3 = fitmod.fit(fitOpts(env2), makeFitEnv(env2))
        assert(h3 ~= h1); env2.drain(); eq(env2.done[1].path, DEST)
    end)

    test("fit: suspendAll stops every running job with suspended, even while it waits", function()
        local srvA = makeServer(makeZip{ page("1.jpg") })
        srvA.fail_at[2] = RATE(30)
        local env = makeEnv{ server = srvA }
        local fenv = makeFitEnv(env)
        local hA = fitmod.fit(fitOpts(env), fenv)
        local other = "/books/Other.cbz"
        local doneB = {}
        local hB = fitmod.fit(fitOpts(env, { dest_path = other, on_done = function(p, r) doneB[#doneB + 1] = r end }), fenv)
        eq(fitmod.count(), 2)
        env.step(); env.step()   -- A: tail (request 1); B: tail (request 2) gets a 429 and waits
        assert(hB:isWaiting(), "B is waiting"); assert(hA:isRunning() and not hA:isWaiting(), "A is mid-run")
        fitmod.suspendAll()
        env.drain()
        eq(env.done[1].reason, "suspended"); eq(doneB[1], "suspended"); eq(#doneB, 1)
        eq(fitmod.count(), 0); eq(env.standby, 0)
        eq(hB:isRunning(), false)
    end)

    test("fit: offlineAll stops running jobs with offline", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        fitmod.fit(fitOpts(env), makeFitEnv(env))
        env.step()
        fitmod.offlineAll(); env.drain()
        eq(env.done[1].reason, "offline"); eq(fitmod.count(), 0)
    end)

    test("fit: a failing on_done is logged, not thrown, and the space reason logs its numbers", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }), free = 1000 }
        fitmod.fit(fitOpts(env, { on_done = function() error("caller broke") end }), makeFitEnv(env))
        env.drain()
        local joined = table.concat(env.logs, "\n")
        assert(joined:find("not fitted: space", 1, true), joined)
        assert(joined:find("MB free", 1, true), joined)
        assert(joined:find("on_done failed", 1, true), joined)
        eq(fitmod.count(), 0)
        noSecretsIn(env); noUrlIn(env)
    end)

    test("fit: a job start that throws is reported later", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
        local fenv = makeFitEnv(env); fenv.start = function() error("boom") end
        local h = fitmod.fit(fitOpts(env), fenv)
        assert(h); eq(#env.done, 0); env.drain()
        assert(env.done[1].reason:find("^internal: .*boom"), env.done[1].reason); eq(fitmod.count(), 0)
    end)

    ------------------------------------------------------------------
    -- Every log line and failure reason is scrubbed (state.scrubLog)
    ------------------------------------------------------------------
    do
        local B64 = state.base64(USER .. ":" .. PASS)
        local LEAK = "https://" .. USER .. ":" .. PASS .. "@h/opds/download/5/cbz/?token=sekrit99 "
            .. "timeout\nAuthorization: Basic " .. B64 .. "\nuser " .. USER .. " pass " .. PASS
        local function noLeaks(text, what)
            for _, bad in ipairs({ USER, PASS, B64, "token=", "sekrit99", USER .. ":" .. PASS .. "@" }) do
                assert(not text:find(bad, 1, true), (what or "text") .. " has " .. bad .. ": " .. text)
            end
            assert(not text:find("@", 1, true), (what or "text") .. " has an @: " .. text)
        end
        local function allLeakFree(env, what)
            for _, m in ipairs(env.logs) do noLeaks(m, (what or "") .. " log line") end
            for _, d in ipairs(env.done) do
                if d.reason then noLeaks(d.reason, (what or "") .. " on_done reason") end
            end
            if env.handle and env.handle.reason then noLeaks(env.handle.reason, "handle.reason") end
        end

        test("job: a failing fetch's error string, with the URL and login, is scrubbed from the log and the reason", function()
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
            env.server.fail_at[1] = LEAK
            env.start(); env.drain()
            assert(env.done[1].reason and env.done[1].reason:find("<hidden>", 1, true), tostring(env.done[1].reason))
            assert(env.done[1].reason:find("https://h/opds/download/5/cbz/", 1, true), env.done[1].reason)
            allLeakFree(env, "final failure")
            assert(logged(env, "stopped: ") == 1)
        end)

        test("job: a retried network error is scrubbed in the retry log line", function()
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
            env.server.fail_at[1] = { LEAK, { kind = "network" } }
            env.start(); env.drain()
            eq(env.done[1].path, DEST)
            eq(logged(env, "request failed ("), 1)
            allLeakFree(env, "retry")
        end)

        test("job: the intended starting line keeps its URL after scrubbing", function()
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
            env.start(); env.drain()
            eq(logged(env, "starting https://h/opds/download/5/cbz/, "), 1)
        end)

        test("job: a worker's log line and error reason are scrubbed when the parent re-logs them", function()
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg"), page("2.jpg"), page("3.jpg") }) }
            local w = fakeWorkers(env, "sync", { after = function()
                for p in pairs(env.fs.files) do
                    if p:find("worker%-%d+%.result$") then
                        local one = LEAK:gsub("\n", " ")
                        env.fs.files[p] = "comicfit-worker 1\nlog child says " .. one .. "\n"
                            .. "error 1 " .. one .. "\nerror 2 " .. one .. "\nerror 3 " .. one .. "\nend\n"
                    end
                end
            end })
            env.start(); env.drain()
            assert(w.spawned >= 1, "a worker ran")
            assert(logged(env, "child says") >= 1, "the worker's log line was re-logged")
            assert(env.done[1].reason and env.done[1].reason:find("<hidden>", 1, true), tostring(env.done[1].reason))
            allLeakFree(env, "worker")
        end)

        test("job: a thrown error carrying the login ends with a scrubbed reason", function()
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }), convert = function() error(LEAK, 0) end }
            env.start(); env.drain()
            allLeakFree(env, "thrown")
        end)

        test("fit: the reason given to on_done and the fit's own log lines are scrubbed", function()
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
            local fenv = makeFitEnv(env); fenv.start = function() error(LEAK, 0) end
            fitmod.fit(fitOpts(env), fenv)
            env.drain()
            assert(env.done[1].reason, "a reason")
            noLeaks(env.done[1].reason, "fit reason")
            local env2 = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }) }
            env2.server.fail_at[1] = LEAK
            fitmod.fit(fitOpts(env2, { url = "https://h/opds/download/5/cbz/" }), makeFitEnv(env2))
            env2.drain()
            allLeakFree(env2, "fit job")
            assert(logged(env2, "not fitted: ") == 1)
        end)
    end

    ------------------------------------------------------------------
    -- contract: what other plugins rely on
    ------------------------------------------------------------------
    local settingsmod = require("cf_settings")

    test("contract: fit's options and handle", function()
        local env = makeEnv{ server = makeServer(makeZip{ page("2.jpg"), page("1.jpg") }) }
        local progress_seen = 0
        local h = fitmod.fit({
            url = "https://example.test/c.cbz", username = USER, password = PASS,
            dest_path = "/books/c.cbz", title = "T", authors = "A, B", series = "S", number = 3,
            on_progress = function() progress_seen = progress_seen + 1 end,
            on_done = function(p, r) env.done[#env.done + 1] = { path = p, reason = r } end,
        }, makeFitEnv(env))
        assert(type(h) == "table" and type(h.cancel) == "function" and type(h.isRunning) == "function")
        eq(h:isRunning(), true); eq(fitmod.running["/books/c.cbz"], h)
        env.drain()
        eq(#env.done, 1); eq(env.done[1].path, "/books/c.cbz"); eq(env.done[1].reason, nil)
        assert(env.fs.files["/books/c.cbz"], "book at dest_path")
        assert(#env.server.requests > 0, "fetched from the url")
        assert(progress_seen > 0, "on_progress called")
        eq(h:isRunning(), false)
    end)

    test("contract: reasons reach on_done verbatim", function()
        local function run(setup)
            local env = makeEnv{ server = makeServer(makeZip{ page("1.jpg") }), free = setup.free }
            local h = fitmod.fit(fitOpts(env), makeFitEnv(env, setup.over))
            if setup.after then setup.after(env, h) end
            env.drain()
            eq(#env.done, 1)
            return env.done[1].reason
        end
        eq(run{ after = function(_, h) h:cancel() end }, "cancelled")
        eq(run{ after = function(env) env.step(); fitmod.suspendAll() end }, "suspended")
        eq(run{ over = { online = false } }, "offline")
        eq(run{ free = 1000 }, "space")
        eq(run{ over = { saved = { enabled = false } } }, "disabled")
    end)

    test("contract: wants", function()
        eq(settingsmod.wants({}, "x.cbz"), true); eq(settingsmod.wants({}, "x.CBZ"), true)
        eq(settingsmod.wants({}, "x.epub"), false); eq(settingsmod.wants({ enabled = false }, "x.cbz"), false)
    end)

    test("contract: settings defaults", function()
        local d = sizing.DEFAULTS
        local e = settingsmod.effective({}, false)
        eq(e.enabled, true); eq(e.size, d.size); eq(e.quality, d.quality)
        eq(e.split, d.split); eq(e.direction, d.direction)
        eq(e.grayscale, true, "grayscale screen defaults to grayscale")
        eq(settingsmod.effective({}, true).grayscale, false, "colour screen defaults to colour")
        eq(d.size, 1); eq(d.quality, 85); eq(d.split, false); eq(d.direction, "ltr")
    end)

    ------------------------------------------------------------------
    -- Local files (cf_local): a comic already on the device
    ------------------------------------------------------------------
    do
        local loc = require("cf_local")

        -- A fake file system for the reader: files[path] = { data, mtime }.
        -- open/attributes are what loc.reader takes; f.reads counts reads,
        -- f.after_read(n) runs after the n-th read, f.short makes reads give
        -- that many bytes fewer.
        local function fakeFiles(files)
            local f = { files = files, reads = 0, opens = 0 }
            function f.attributes(p)
                local e = f.files[p]
                if not e then return nil, "no such file" end
                return { mode = "file", size = #e.data, modification = e.mtime }
            end
            function f.open(p, mode)
                assert(mode == "rb", "read only")
                local e = f.files[p]
                if not e then return nil, p .. ": No such file or directory" end
                f.opens = f.opens + 1
                local pos = 0
                local fh = {}
                function fh:seek(whence, off)
                    assert(whence == "set"); pos = off; return pos
                end
                function fh:read(n)
                    f.reads = f.reads + 1
                    local s = e.data:sub(pos + 1, pos + n - (f.short or 0))
                    pos = pos + #s
                    if f.after_read then f.after_read(f.reads) end
                    if s == "" then return nil end
                    return s
                end
                function fh:close() f.closed = (f.closed or 0) + 1; return true end
                return fh
            end
            return f
        end

        local DATA = "0123456789abcdefghij"   -- 20 bytes
        local function oneFile() return fakeFiles{ ["/b/c.cbz"] = { data = DATA, mtime = 1700000000 } } end

        test("local: reader gives a middle range, the first range and a tail", function()
            local f = oneFile()
            local fetch = loc.reader("/b/c.cbz", f.open, f.attributes)
            local body, meta = fetch("file:///b/c.cbz", 5, 9, nil, nil, nil)
            eq(body, "56789"); eq(meta.total, 20); eq(meta.etag, "20-1700000000"); eq(meta.last_modified, nil)
            eq(fetch("file:///b/c.cbz", 0, 3), "0123")
            eq(fetch("file:///b/c.cbz", nil, 4), "ghij", "the last 4 bytes")
            eq(fetch("file:///b/c.cbz", nil, 65536), DATA, "a tail longer than the file is the file")
            eq(fetch("file:///b/c.cbz", 19, 19, nil, nil, "20-1700000000"), "j", "a matching validator")
            eq(f.closed, f.opens, "every file closed")
        end)

        test("local: reader says changed when the size or time differs, or the file is gone", function()
            local f = oneFile()
            local fetch = loc.reader("/b/c.cbz", f.open, f.attributes)
            local _, meta = fetch("u", 0, 1)
            f.files["/b/c.cbz"].data = DATA .. "x"
            local b, err = fetch("u", 0, 1, nil, nil, meta.etag); eq(b, nil); eq(err, "changed")
            f.files["/b/c.cbz"] = { data = DATA, mtime = 1700000001 }
            b, err = fetch("u", 0, 1, nil, nil, meta.etag); eq(b, nil); eq(err, "changed")
            f.files["/b/c.cbz"] = nil
            b, err = fetch("u", 0, 1, nil, nil, meta.etag); eq(b, nil); eq(err, "changed")
            b, err = fetch("u", nil, 10); eq(b, nil); eq(err, "changed", "gone, even with no validator")
        end)

        test("local: reader refuses a range past the end, and a short read is a network error", function()
            local f = oneFile()
            local fetch = loc.reader("/b/c.cbz", f.open, f.attributes)
            local b, err = fetch("u", 20, 25); eq(b, nil); eq(err, "norange")
            b, err = fetch("u", 15, 20); eq(b, nil); eq(err, "norange")
            f.short = 1
            local retry
            b, err, retry = fetch("u", 0, 9)
            eq(b, nil); eq(err, "network: short body"); eq(type(retry) == "table" and retry.kind, "network")
        end)

        test("local: fittedPath keeps the folder and the extension's case", function()
            eq(loc.fittedPath("/a/b/Name.cbz"), "/a/b/Name (fitted).cbz")
            eq(loc.fittedPath("/a/b/Name.CBZ"), "/a/b/Name (fitted).CBZ")
            eq(loc.fittedPath("/a/b/Vol.1. The Start.cbz"), "/a/b/Vol.1. The Start (fitted).cbz")
            eq(loc.fittedPath("/mnt/my books/x y.cbz"), "/mnt/my books/x y (fitted).cbz")
            eq(loc.fittedPath("/a.d/b"), "/a.d/b (fitted)", "no extension")
        end)

        test("local: urlFor percent-encodes %, ?, # and space only", function()
            eq(loc.urlFor("/a/b/c.cbz"), "file:///a/b/c.cbz")
            eq(loc.urlFor("/my books/100% #1?.cbz"), "file:///my%20books/100%25%20%231%3F.cbz")
            eq(state.urlForLog(loc.urlFor("/my books/a?b.cbz")), "file:///my%20books/a%3Fb.cbz", "logged whole")
        end)

        test("local: outcome", function()
            eq(loc.outcome(1000, 999), "offer"); eq(loc.outcome(1000, 1000), "already_fits")
            eq(loc.outcome(1000, 1200), "already_fits")
        end)

        test("local: env leaves the base env alone, forces enabled and online, ignores offline", function()
            local f = oneFile()
            local inner = { cancels = 0, offlines = 0, suspends = 0, total = 7 }
            local base_deps = { fetch = function() error("network") end, online = function() return false end, x = 1 }
            local saved = { enabled = false, quality = 70 }
            local seen
            local base = {
                saved = function() return saved end, online = function() return false end,
                defer = function() end, log = function() end, deps = base_deps,
                start = function(ctx)
                    seen = ctx
                    local h = { total = 7 }
                    function h:cancel() inner.cancels = inner.cancels + 1 end
                    function h:offline() inner.offlines = inner.offlines + 1 end
                    function h:suspend() inner.suspends = inner.suspends + 1 end
                    function h:isRunning() return inner.cancels == 0 end
                    return h
                end,
            }
            local base_start, base_saved = base.start, base.saved
            local e = loc.env(base, "/b/c.cbz", f.open, f.attributes)
            assert(e ~= base and e.deps ~= base_deps, "copies")
            eq(base.start, base_start); eq(base.saved, base_saved); eq(base.deps, base_deps)
            eq(base_deps.online(), false); assert(not pcall(base_deps.fetch), "base fetch untouched")
            eq(saved.enabled, false, "the saved table is not changed")
            local s = e.saved(); eq(s.enabled, true); eq(s.quality, 70)
            eq(e.online(), true); eq(e.deps.online(), true); eq(e.deps.x, 1)
            eq(e.deps.fetchClose(), nil)
            eq((e.deps.fetch("u", 0, 1)), "01", "deps.fetch reads the file")
            local h = e.start({ url = "file:///b/c.cbz" })
            eq(seen.url, "file:///b/c.cbz")
            h:offline(); eq(inner.offlines, 0, "offline ignored")
            h:suspend(); eq(inner.suspends, 1, "suspend passes through")
            eq(h:isRunning(), true); eq(h.total, 7)
            h:cancel(); eq(inner.cancels, 1); eq(h:isRunning(), false)
        end)

        -- A local fit on a job environment: the file is a fake holding `zip`.
        local function localRun(env, zip, path, over)
            local f = fakeFiles{ [path] = { data = zip, mtime = 1700000000 } }
            local base = makeFitEnv(env, over)
            local cb = {
                on_progress = function(d, t) env.progress[#env.progress + 1] = { d, t } end,
                on_done = function(p, r) env.done[#env.done + 1] = { path = p, reason = r } end,
            }
            return loc.fit(path, base, cb, f.open, f.attributes), f
        end

        test("local: a whole local fit packs the same book as the same fit over the network", function()
            local zip = makeZip{ page("2.jpg"), page("1.jpg"), page("3.jpg") }
            local net = makeEnv{ server = makeServer(zip) }
            fitmod.fit({ url = "https://h.example/c.cbz", dest_path = "/books/Saga.cbz", title = "Saga" }, makeFitEnv(net))
            net.drain()
            local want = net.fs.files["/books/Saga.cbz"]
            assert(want, "network book")

            local env = makeEnv{ server = makeServer(zip), online = false }   -- offline: local must not care
            local h = localRun(env, zip, "/books/Saga.cbz", { saved = { enabled = false } })
            assert(h and h.cancel, "a handle")
            env.drain()
            eq(#env.done, 1); eq(env.done[1].reason, nil); eq(env.done[1].path, "/books/Saga (fitted).cbz")
            eq(env.fs.files["/books/Saga (fitted).cbz"], want, "same packed book")
            eq(#env.server.requests, 0, "no network call")
            eq(env.progress[#env.progress][1], #zip)
            for _, m in ipairs(env.logs) do
                assert(not m:find("https://", 1, true), "no network url logged: " .. m)
            end
        end)

        test("local: a file that changes size mid-fit ends with changed and is left alone", function()
            withLimits(300, nil, function()
                local zip = makeZip(EIGHT)
                local env = makeEnv{ server = makeServer(zip) }
                local _, f = localRun(env, zip, "/books/Saga.cbz")
                f.after_read = function(n)
                    if n == 1 then f.files["/books/Saga.cbz"].data = zip .. "more" end
                end
                env.drain()
                eq(#env.done, 1); eq(env.done[1].reason, "changed")
                eq(f.files["/books/Saga.cbz"].data, zip .. "more", "original untouched")
                eq(env.fs.files["/books/Saga (fitted).cbz"], nil, "no fitted book")
                eq(env.fs.touched["/books/Saga.cbz"], nil, "never written by the job")
            end)
        end)

        test("local: a wifi drop does not stop a local fit; suspend does", function()
            withLimits(300, nil, function()
                local zip = makeZip(EIGHT)
                local env = makeEnv{ server = makeServer(zip) }
                localRun(env, zip, "/books/Saga.cbz")
                env.step(); env.step()
                fitmod.offlineAll()
                env.drain()
                eq(#env.done, 1); eq(env.done[1].reason, nil, "offlineAll ignored")

                local env2 = makeEnv{ server = makeServer(zip) }
                localRun(env2, zip, "/books/Saga.cbz")
                env2.step(); env2.step()
                fitmod.suspendAll()
                env2.drain()
                eq(env2.done[1].reason, "suspended")
            end)
        end)

        test("local: fitting the same file again after a suspend resumes it", function()
            withLimits(300, nil, function()
                local zip = makeZip(EIGHT)
                local env = makeEnv{ server = makeServer(zip) }
                local _, f = localRun(env, zip, "/books/Saga.cbz")
                for _ = 1, 12 do env.step() end
                fitmod.suspendAll(); env.drain()
                eq(env.done[1].reason, "suspended")
                local reads_before = f.reads
                env.done = {}
                local f2 = fakeFiles{ ["/books/Saga.cbz"] = { data = zip, mtime = 1700000000 } }
                loc.fit("/books/Saga.cbz", makeFitEnv(env), {
                    on_done = function(p, r) env.done[#env.done + 1] = { path = p, reason = r } end,
                }, f2.open, f2.attributes)
                env.drain()
                eq(env.done[1].path, "/books/Saga (fitted).cbz")
                local resumed = false
                for _, m in ipairs(env.logs) do if m:find("resuming file://", 1, true) then resumed = true end end
                assert(resumed, "resumed, not started over")
                assert(reads_before > 0)
            end)
        end)
    end
end

------------------------------------------------------------------------
-- state.scrubLog, state.loginSecrets, state.base64
------------------------------------------------------------------------
do
    local scrub = state.scrubLog
    test("scrubLog: text without secrets or URLs is unchanged", function()
        eq(scrub("page 3: 1200x800 JPEG, shrunk in 1.5 s", { "hunter22" }), "page 3: 1200x800 JPEG, shrunk in 1.5 s")
        eq(scrub("authorization failed", nil), "authorization failed")
        eq(scrub("", {}), "")
    end)
    test("scrubLog: a URL with userinfo and a query is cut to scheme, host and path", function()
        eq(scrub("failed https://alice:s3cret@lib.example:8083/opds/x/?token=abc&y=1#frag now", nil),
            "failed https://lib.example:8083/opds/x/ now")
        eq(scrub("GET http://a@h/p?q=1", nil), "GET http://h/p")
    end)
    test("scrubLog: several URLs in one line, trailing punctuation kept", function()
        eq(scrub("from https://u:p@a.example/x?k=1, then (http://b.example/y?z=2).", nil),
            "from https://a.example/x, then (http://b.example/y).")
    end)
    test("scrubLog: an already log-safe URL comes out unchanged", function()
        local safe = state.urlForLog("https://u:p@h:81/opds/download/5/cbz/?t=1")
        eq(scrub("starting " .. safe .. ", 3 pages", nil), "starting " .. safe .. ", 3 pages")
        eq(scrub(scrub("a https://u:p@h/x?q=1 b", nil), nil), "a https://h/x b")
    end)
    test("scrubLog: a secret is hidden everywhere, even inside a longer word", function()
        eq(scrub("hunter22 and xhunter22y", { "hunter22" }), "<hidden> and x<hidden>y")
        eq(scrub("ab", { "a" }), "<hidden>b")   -- short secrets too: over-hiding is fine
    end)
    test("scrubLog: secrets with Lua pattern characters match as plain text", function()
        local pw = "p%a.s-s+(1)[x]^$"
        eq(scrub("pw=" .. pw .. " end", { pw }), "pw=<hidden> end")
        eq(scrub("pwXa.s-s", { "p%a.s-s" }), "pwXa.s-s")
        eq(scrub("100% sure", { "%" }), "100<hidden> sure")
    end)
    test("scrubLog: nil, empty and non-string secrets are ignored", function()
        eq(scrub("keep me", nil), "keep me")
        eq(scrub("keep me", { "", false, 7, {} }), "keep me")
        eq(scrub("keep me", state.loginSecrets(nil, nil)), "keep me")
        eq(#state.loginSecrets("", ""), 0)
        eq(#state.loginSecrets("u", nil), 1)
    end)
    test("scrubLog: the longer secret goes first", function()
        eq(scrub("abcdef abc", { "abc", "abcdef" }), "<hidden> <hidden>")
    end)
    test("scrubLog: the base64 of user:pass, in a header or alone", function()
        eq(state.base64("Aladdin:open sesame"), "QWxhZGRpbjpvcGVuIHNlc2FtZQ==")
        eq(state.base64("ab"), "YWI="); eq(state.base64("abc"), "YWJj"); eq(state.base64(""), "")
        local secrets = state.loginSecrets("Aladdin", "open sesame")
        eq(#secrets, 3)
        eq(scrub("sent QWxhZGRpbjpvcGVuIHNlc2FtZQ== ok", secrets), "sent <hidden> ok")
    end)
    test("scrubLog: an Authorization header or setting is cut to the end of its line", function()
        eq(scrub("hdr\nAuthorization: Basic Zm9vOmJhcg==\nnext", nil), "hdr\nAuthorization: <hidden>\nnext")
        eq(scrub("authorization = Bearer abc.def", nil), "authorization = <hidden>")
        eq(scrub("Proxy-AUTHORIZATION:x", nil), "Proxy-AUTHORIZATION: <hidden>")
    end)
    test("scrubLog: non-string text is made a string", function()
        eq(scrub(nil, nil), "nil"); eq(scrub(42, nil), "42")
    end)
end

------------------------------------------------------------------------
-- A fake scheduler for the queue and the OPDS hook: defer(fn, seconds)
-- records the task on a virtual clock; step() runs the earliest (ties in the
-- order they were deferred). Nothing runs until a test steps it.
------------------------------------------------------------------------
local function makeClock()
    local c = { now = 0, seq = 0, tasks = {}, delays = {} }
    function c.defer(fn, seconds)
        seconds = seconds or 0
        c.seq = c.seq + 1
        c.delays[#c.delays + 1] = seconds
        c.tasks[#c.tasks + 1] = { fn = fn, at = c.now + seconds, seq = c.seq }
    end
    function c.step()
        local best
        for i, t in ipairs(c.tasks) do
            if not best or t.at < c.tasks[best].at or (t.at == c.tasks[best].at and t.seq < c.tasks[best].seq) then best = i end
        end
        if not best then return false end
        local t = table.remove(c.tasks, best)
        c.now = t.at
        t.fn()
        return true
    end
    function c.drain()
        local n = 0
        while c.step() do n = n + 1; assert(n < 10000, "runaway scheduler") end
        return n
    end
    return c
end

------------------------------------------------------------------------
-- The queue (cf_queue): one fit at a time, in order
------------------------------------------------------------------------
do
    local queue = require("cf_queue")

    -- A queue on a fake clock, and items whose fits the test ends by hand:
    -- q.rec.started lists keys in start order, q.rec.done[key] = { path, reason }
    -- (and q.rec.dones counts every done call), q.items[key] the item's own
    -- record: report (to end it), cancelled (handle:cancel was called).
    local function makeQ(opts)
        opts = opts or {}
        local clock = makeClock()
        local t = { clock = clock, busy = false, logs = {}, items = {},
                    rec = { started = {}, done = {}, dones = 0, order = {} } }
        t.q = queue.new{
            defer = clock.defer,
            busy = function() return t.busy end,
            log = function(m) t.logs[#t.logs + 1] = m end,
        }
        function t.item(key, start)
            local it = t.items[key] or { cancelled = 0 }
            t.items[key] = it
            return {
                key = key,
                start = start or function(report)
                    t.rec.started[#t.rec.started + 1] = key
                    it.report = report
                    return { cancel = function() it.cancelled = it.cancelled + 1 end }
                end,
                done = function(path, reason)
                    t.rec.dones = t.rec.dones + 1
                    t.rec.done[key] = { path = path, reason = reason }
                    t.rec.order[#t.rec.order + 1] = key
                end,
            }
        end
        function t.add(key, start) return t.q:add(t.item(key, start)) end
        return t
    end

    local function keys(list) return table.concat(list, ",") end

    test("queue: one at a time, in the order added", function()
        local t = makeQ()
        eq(t.add("a"), 1); eq(t.add("b"), 2); eq(t.add("c"), 3)
        eq(#t.rec.started, 0, "nothing starts inside add")
        t.clock.drain()
        eq(keys(t.rec.started), "a"); eq(t.q:running(), "a"); eq(keys(t.q:waiting()), "b,c")
        t.items.a.report("/b/a.cbz", nil)
        eq(t.rec.done.a.path, "/b/a.cbz"); eq(t.q:running(), nil)
        t.clock.drain()
        eq(keys(t.rec.started), "a,b"); eq(t.q:running(), "b")
        t.items.b.report(nil, "network: timeout"); t.clock.drain()
        eq(t.rec.done.b.reason, "network: timeout")
        eq(keys(t.rec.started), "a,b,c", "a failure does not stop the queue")
        t.items.c.report("/b/c.cbz", nil); t.clock.drain()
        eq(keys(t.rec.order), "a,b,c"); eq(t.q:running(), nil); eq(#t.q:waiting(), 0)
    end)

    test("queue: positions count the running item as 1", function()
        local t = makeQ()
        t.add("a"); t.clock.drain()
        eq(t.add("b"), 2); eq(t.add("c"), 3)
    end)

    test("queue: waits while another plugin's fit is busy, looking every POLL seconds", function()
        local t = makeQ()
        t.busy = true
        t.add("a")
        t.clock.step(); eq(#t.rec.started, 0, "not while busy")
        eq(t.clock.delays[#t.clock.delays], queue.POLL)
        t.clock.step(); t.clock.step()
        eq(#t.rec.started, 0); eq(t.clock.now, 2 * queue.POLL)
        eq(#t.clock.tasks, 1, "one look scheduled at a time")
        t.add("b"); eq(#t.clock.tasks, 1, "adding does not schedule a second look")
        t.busy = false
        t.clock.drain()
        eq(keys(t.rec.started), "a"); eq(t.clock.now, 3 * queue.POLL)
    end)

    test("queue: the same key is not added twice, waiting or running", function()
        local t = makeQ()
        eq(t.add("a"), 1); eq(t.add("b"), 2)
        eq(t.add("b"), 2, "a waiting key keeps its place"); eq(#t.q:waiting(), 2)
        t.clock.drain()
        local ra = t.items.a
        eq(t.add("a"), 1, "the running key"); eq(keys(t.q:waiting()), "b")
        ra.report("/a", nil); t.clock.drain()
        t.items.b.report("/b", nil); t.clock.drain()
        eq(keys(t.rec.started), "a,b"); eq(t.rec.dones, 2)
    end)

    test("queue: cancelling a waiting item reports cancelled and never starts it", function()
        local t = makeQ()
        t.add("a"); t.add("b"); t.add("c"); t.clock.drain()
        t.q:cancel("b")
        eq(t.rec.done.b.reason, "cancelled"); eq(t.rec.done.b.path, nil)
        eq(keys(t.q:waiting()), "c")
        t.items.a.report("/a", nil); t.clock.drain()
        eq(keys(t.rec.started), "a,c")
        t.q:cancel("nope")   -- an unknown key does nothing
        eq(t.rec.dones, 2)
    end)

    test("queue: cancelling the running item goes through its handle", function()
        local t = makeQ()
        t.add("a"); t.add("b"); t.clock.drain()
        t.q:cancel("a")
        eq(t.items.a.cancelled, 1); eq(t.rec.done.a, nil, "the fit reports, not the queue")
        eq(t.q:running(), "a")
        t.items.a.report(nil, "cancelled"); t.clock.drain()
        eq(t.rec.done.a.reason, "cancelled"); eq(keys(t.rec.started), "a,b")
    end)

    test("queue: suspended or offline ends every waiting item with the same reason", function()
        for _, why in ipairs({ "suspended", "offline" }) do
            local t = makeQ()
            t.add("a"); t.add("b"); t.add("c"); t.clock.drain()
            t.items.a.report(nil, why); t.clock.drain()
            eq(t.rec.done.a.reason, why); eq(t.rec.done.b.reason, why); eq(t.rec.done.c.reason, why)
            eq(keys(t.rec.order), "a,b,c")
            eq(keys(t.rec.started), "a", why .. ": nothing else starts")
            eq(t.q:running(), nil); eq(#t.q:waiting(), 0)
            t.add("d"); t.clock.drain()
            eq(keys(t.rec.started), "a,d", "the queue works again afterwards")
        end
    end)

    test("queue: offline keeps waiting items that need no network; suspended drops them too", function()
        local function local_(t, key)
            local it = t.item(key); it.needs_network = false
            return t.q:add(it)
        end
        local t = makeQ()
        t.add("a"); local_(t, "l1"); t.add("b"); local_(t, "l2"); t.clock.drain()
        t.items.a.report(nil, "offline"); t.clock.drain()
        eq(t.rec.done.a.reason, "offline"); eq(t.rec.done.b.reason, "offline", "a network item is dropped")
        eq(t.rec.done.l1, nil, "a local item stays"); eq(t.rec.done.l2, nil)
        eq(keys(t.rec.started), "a,l1", "the queue goes on with the local item")
        eq(keys(t.q:waiting()), "l2")
        t.items.l1.report("/l1", nil); t.clock.drain()
        eq(keys(t.rec.started), "a,l1,l2")
        t.items.l2.report("/l2", nil); t.clock.drain()
        eq(t.rec.dones, 4)

        t = makeQ()
        t.add("a"); local_(t, "l1"); t.add("b"); t.clock.drain()
        t.items.a.report(nil, "suspended"); t.clock.drain()
        eq(t.rec.done.l1.reason, "suspended"); eq(t.rec.done.b.reason, "suspended")
        eq(keys(t.rec.started), "a"); eq(#t.q:waiting(), 0)

        -- needs_network = nil (not set) counts as needing the network.
        t = makeQ()
        t.add("a"); t.add("b"); t.clock.drain()
        t.items.a.report(nil, "offline"); t.clock.drain()
        eq(t.rec.done.b.reason, "offline")
    end)

    test("queue: a start that throws reports internal, scrubbed, and the next runs", function()
        local t = makeQ()
        local tok = string.rep("k", 9)
        t.add("a", function() error("boom at https://usr:pw@lib.example/x?token=" .. tok) end)
        t.add("b"); t.clock.drain()
        local r = t.rec.done.a.reason
        assert(r:sub(1, 9) == "internal:", r)
        assert(not r:find(tok, 1, true) and not r:find("usr:pw", 1, true), r)
        eq(keys(t.rec.started), "b"); eq(t.q:running(), "b")
    end)

    test("queue: a report made twice counts once", function()
        local t = makeQ()
        t.add("a"); t.add("b"); t.clock.drain()
        local report = t.items.a.report
        report("/a", nil); report(nil, "suspended"); t.clock.drain()
        eq(t.rec.done.a.path, "/a"); eq(t.rec.dones, 1)
        eq(keys(t.rec.started), "a,b"); eq(t.rec.done.b, nil, "b was not drained")
        report("/a", nil); t.clock.drain()
        eq(keys(t.rec.started), "a,b"); eq(t.q:running(), "b")
    end)

    test("queue: a done that throws does not stop the queue", function()
        local t = makeQ()
        local it = t.item("a"); it.done = function() error("caller broke") end
        t.q:add(it); t.add("b"); t.clock.drain()
        t.items.a.report("/a", nil); t.clock.drain()
        eq(keys(t.rec.started), "a,b")
        assert(#t.logs >= 1 and t.logs[1]:find("caller broke", 1, true), "logged")
    end)

    test("queue: shared gives one queue per Lua state", function()
        local a = queue.shared{ defer = function() end, busy = function() return false end }
        local b = queue.shared{}
        assert(a == b and type(a.add) == "function")
    end)
end

------------------------------------------------------------------------
-- The OPDS hook (cf_opds): KOReader's OPDS browser and OPDS Plus, faked
------------------------------------------------------------------------
do
    local opds = require("cf_opds")
    local queue = require("cf_queue")

    local USER, PASS = string.rep("v", 4), string.rep("w", 8)
    local URL = "https://lib.example/opds/download/7/cbz"

    -- One hooked table of either kind, a real queue on a fake clock, and a
    -- ctx whose fit is ended by hand: h.fits[i].opts.on_done(path, reason).
    -- h.calls lists every call that reached the original downloadFile, as
    -- { n = count, ... the arguments }.
    local function makeHook(kind)
        local clock = makeClock()
        local h = { kind = kind, clock = clock, calls = {}, fits = {}, notes = {}, logs = {}, steps = {},
                    open = true, enabled = true, browser = { settings = {} } }
        -- OPDS Plus sends the login only to the catalog's own origin.
        if kind == "plus" then h.browser.root_catalog_url = "https://lib.example/opds" end
        h.q = queue.new{ defer = clock.defer, busy = function() return false end,
                         log = function(m) h.logs[#h.logs + 1] = m end }
        h.T = {}
        h.T.downloadFile = function(...)
            h.calls[#h.calls + 1] = { n = select("#", ...), ... }
            return "orig", 2
        end
        h.original = h.T.downloadFile
        h.ctx = {
            enabled = function() return h.enabled end,
            wants = function(p) return p:lower():match("%.cbz$") ~= nil end,
            fit = function(opts)
                local f = { opts = opts, cancelled = 0 }
                h.fits[#h.fits + 1] = f
                return { cancel = function() f.cancelled = f.cancelled + 1 end, isRunning = function() return true end }
            end,
            queue = h.q,
            browserOpen = function(b) assert(b == h.browser, "the browser that asked"); return h.open end,
            notify = function(k, info) h.notes[#h.notes + 1] = { kind = k, info = info } end,
            log = function(m) h.logs[#h.logs + 1] = m end,
        }
        if kind == "plus" then
            h.ctx.plus = {
                saveMetadata = function(p, o) h.steps[#h.steps + 1] = { "saveMetadata", p, o } end,
                record = function(p, u, id) h.steps[#h.steps + 1] = { "record", p, u, id } end,
                refresh = function(b) h.steps[#h.steps + 1] = { "refresh", b } end,
            }
        end
        local ok, why
        if kind == "plus" then ok, why = opds.installPlus(h.T, h.ctx) else ok, why = opds.installBuiltin(h.T, h.ctx) end
        assert(ok, "installed: " .. tostring(why))
        -- A download as the browser makes it: built-in passes six arguments
        -- (self first), Plus seven.
        -- A catalog download passes the browser's own file_downloaded_callback;
        -- h.download makes cb that field first (the browser's field never
        -- changes during a call: KOReader sets it once in OPDSBrowser:new).
        function h.download(path, url, cb, options)
            h.browser.file_downloaded_callback = cb
            if kind == "plus" then
                return h.T.downloadFile(h.browser, path, url, USER, PASS, cb, options)
            end
            return h.T.downloadFile(h.browser, path, url, USER, PASS, cb)
        end
        function h.cb()
            local c = { got = {} }
            c.fn = function(p) c.got[#c.got + 1] = p end
            return c
        end
        function h.kinds()
            local out = {}
            for _, n in ipairs(h.notes) do out[#out + 1] = n.kind end
            return table.concat(out, ",")
        end
        -- Ends the i-th fit and runs what that schedules.
        function h.finish(i, path, reason)
            h.fits[i].opts.on_done(path, reason)
            h.clock.drain()
        end
        return h
    end

    local function sameArgs(call, want, what)
        eq(call.n, want.n, (what or "args") .. " count")
        for i = 1, want.n do eq(call[i], want[i], (what or "args") .. " #" .. i) end
    end

    local function wantArgs(h, path, url, cb, options)
        if h.kind == "plus" then
            return { n = 7, h.browser, path, url, USER, PASS, cb, options }
        end
        return { n = 6, h.browser, path, url, USER, PASS, cb }
    end

    local function both(name, fn)
        test("opds: " .. name .. " (built-in)", function() fn(makeHook("builtin")) end)
        test("opds: " .. name .. " (Plus)", function() fn(makeHook("plus")) end)
    end

    test("opds: decide", function()
        eq(opds.decide("cancelled"), "none")
        eq(opds.decide("suspended"), "paused"); eq(opds.decide("offline"), "paused")
        eq(opds.decide("space"), "space")
        eq(opds.decide("network: timeout"), "fallback"); eq(opds.decide("changed"), "fallback")
        eq(opds.decide("disabled"), "fallback"); eq(opds.decide(nil), "fallback")
    end)

    both("a non-comic passes through untouched", function(h)
        local c = h.cb()
        local opts = { record = true }
        local a, b = h.download("/dl/book.epub", URL, c.fn, opts)
        eq(a, "orig"); eq(b, 2, "every return value handed back")
        eq(#h.calls, 1); sameArgs(h.calls[1], wantArgs(h, "/dl/book.epub", URL, c.fn, opts))
        h.clock.drain()
        eq(#h.fits, 0); eq(h.q:running(), nil); eq(#h.q:waiting(), 0); eq(#h.notes, 0)
    end)

    both("a comic with no callback passes through (download list, sync: a child process)", function(h)
        local a = h.download("/dl/c.cbz", URL, nil, { record = false })
        eq(a, "orig"); eq(#h.calls, 1); eq(h.calls[1][6], nil)
        h.clock.drain()
        eq(#h.fits, 0); eq(h.q:running(), nil); eq(#h.q:waiting(), 0)
    end)

    both("a download-list callback (not the browser's own) passes through", function(h)
        local own, list = h.cb(), h.cb()
        h.browser.file_downloaded_callback = own.fn
        local opts = h.kind == "plus" and {} or nil
        local a, b
        if opts then
            a, b = h.T.downloadFile(h.browser, "/dl/c.cbz", URL, USER, PASS, list.fn, opts)
        else
            a, b = h.T.downloadFile(h.browser, "/dl/c.cbz", URL, USER, PASS, list.fn)
        end
        eq(a, "orig"); eq(b, 2)
        eq(#h.calls, 1); sameArgs(h.calls[1], wantArgs(h, "/dl/c.cbz", URL, list.fn, opts))
        h.clock.drain()
        eq(#h.fits, 0); eq(#h.notes, 0); eq(h.q:running(), nil); eq(#h.q:waiting(), 0)
    end)

    both("a browser without file_downloaded_callback passes through", function(h)
        local c = h.cb()
        h.browser.file_downloaded_callback = nil
        local a = h.T.downloadFile(h.browser, "/dl/c.cbz", URL, USER, PASS, c.fn, {})
        eq(a, "orig"); eq(#h.calls, 1); eq(h.calls[1][6], c.fn)
        local a2 = h.T.downloadFile(nil, "/dl/d.cbz", URL, USER, PASS, c.fn, {})
        eq(a2, "orig", "no browser at all"); eq(#h.calls, 2)
        h.clock.drain()
        eq(#h.fits, 0); eq(#h.notes, 0)
    end)

    both("canFit false or throwing passes through; it sees the path, the kind, the browser and options", function(h)
        local c = h.cb()
        local seen
        h.ctx.canFit = function(p, is_plus, b, o) seen = { p, is_plus, b, o }; return false end
        local opts = {}
        local a = h.download("/new/c.cbz", URL, c.fn, opts)
        eq(a, "orig"); eq(#h.calls, 1); sameArgs(h.calls[1], wantArgs(h, "/new/c.cbz", URL, c.fn, opts))
        eq(seen[1], "/new/c.cbz"); eq(seen[2], h.kind == "plus"); eq(seen[3], h.browser)
        if h.kind == "plus" then eq(seen[4], opts) end
        h.ctx.canFit = function() error("lfs gone") end
        h.download("/new/d.cbz", URL, c.fn, opts); eq(#h.calls, 2, "a throwing check passes through")
        h.clock.drain(); eq(#h.fits, 0); eq(#h.notes, 0)
        h.ctx.canFit = function() return true end
        h.download("/dl/e.cbz", URL, c.fn, opts); h.clock.drain()
        eq(#h.fits, 1, "true: fitted"); eq(#h.calls, 2)
    end)

    both("switched off, not wanted, or not http passes through", function(h)
        local c = h.cb()
        h.enabled = false
        h.download("/dl/c.cbz", URL, c.fn); eq(#h.calls, 1)
        h.enabled = true
        h.ctx.wants = function() return false end
        h.download("/dl/c.cbz", URL, c.fn); eq(#h.calls, 2)
        h.ctx.wants = function() error("broken settings") end
        h.download("/dl/c.cbz", URL, c.fn); eq(#h.calls, 3, "a throwing check passes through")
        h.ctx.wants = function() return true end
        h.download("/dl/c.cbz", "ftp://lib.example/c.cbz", c.fn); eq(#h.calls, 4)
        h.download("/dl/c.cbz", "file:///c.cbz", c.fn); eq(#h.calls, 5)
        h.clock.drain()
        eq(#h.fits, 0); eq(#c.got, 0)
    end)

    both("a single comic download is fitted and the callback called once", function(h)
        local c = h.cb()
        local n = select("#", h.download("/dl/Saga 01.cbz", URL, c.fn, {}))
        eq(n, 1, "one return value")
        eq(#h.calls, 0, "the original is not called")
        eq(h.kinds(), "queued"); eq(h.notes[1].info.path, "/dl/Saga 01.cbz"); eq(h.notes[1].info.position, 1)
        eq(#h.fits, 0, "the fit starts on a later tick")
        h.clock.drain()
        eq(#h.fits, 1)
        local o = h.fits[1].opts
        eq(o.url, URL); eq(o.username, USER); eq(o.password, PASS)
        eq(o.dest_path, "/dl/Saga 01.cbz"); eq(o.title, "Saga 01")
        o.on_progress(10, 100)
        eq(h.notes[2].kind, "progress"); eq(h.notes[2].info.bytes_done, 10); eq(h.notes[2].info.bytes_total, 100)
        eq(h.notes[2].info.path, "/dl/Saga 01.cbz")
        h.finish(1, "/dl/Saga 01.cbz", nil)
        eq(#c.got, 1); eq(c.got[1], "/dl/Saga 01.cbz"); eq(#h.calls, 0)
        eq(h.q:running(), nil)
    end)

    test("opds: the comic's download returns true at once", function()
        local h = makeHook("builtin")
        eq(h.download("/dl/c.cbz", URL, h.cb().fn), true)
    end)

    both("the browser closed before the end: no callback, a note instead", function(h)
        local c = h.cb()
        h.download("/dl/c.cbz", URL, c.fn, {}); h.clock.drain()
        h.open = false
        h.finish(1, "/dl/c.cbz", nil)
        eq(#c.got, 0, "callback not called")
        eq(h.notes[#h.notes].kind, "done_closed"); eq(h.notes[#h.notes].info.path, "/dl/c.cbz")
    end)

    both("a failed fit falls back to the original with the original arguments", function(h)
        local c = h.cb()
        local opts = { library_id = 3, partial = true }
        h.download("/dl/c.cbz", URL, c.fn, opts); h.clock.drain()
        h.finish(1, nil, "network: timeout")
        eq(#h.calls, 1, "original called once")
        sameArgs(h.calls[1], wantArgs(h, "/dl/c.cbz", URL, c.fn, opts))
        if h.kind == "plus" then assert(h.calls[1][7] == opts and opts.library_id == 3 and opts.partial == true, "options unchanged") end
        eq(h.notes[#h.notes].kind, "fallback"); eq(h.notes[#h.notes].info.reason, "network: timeout")
        eq(#h.steps, 0, "no after-steps of ours")
    end)

    both("a fallback after the browser closed never calls the stored callback", function(h)
        local c = h.cb()
        h.download("/dl/c.cbz", URL, c.fn, {}); h.clock.drain()
        h.open = false
        h.finish(1, nil, "changed")
        eq(#h.calls, 1)
        local cb = h.calls[1][6]
        assert(type(cb) == "function" and cb ~= c.fn, "a stand-in callback")
        cb("/dl/c.cbz")
        eq(#c.got, 0); eq(h.notes[#h.notes].kind, "done_closed")
    end)

    both("space, suspended, offline and cancelled never run the original", function(h)
        local want = { space = "space", suspended = "paused", offline = "paused", cancelled = "cancelled" }
        local i = 0
        for _, reason in ipairs({ "space", "suspended", "offline", "cancelled" }) do
            local c = h.cb()
            h.download("/dl/c" .. reason .. ".cbz", URL, c.fn, {}); h.clock.drain()
            i = i + 1
            h.finish(i, nil, reason)
            eq(#h.calls, 0, reason); eq(#c.got, 0, reason)
            eq(h.notes[#h.notes].kind, want[reason], reason)
            eq(h.notes[#h.notes].info.reason, reason)
        end
    end)

    test("opds: suspended drops the waiting downloads with a paused note each", function()
        local h = makeHook("builtin")
        h.download("/dl/a.cbz", URL, h.cb().fn); h.download("/dl/b.cbz", URL, h.cb().fn); h.clock.drain()
        h.finish(1, nil, "suspended")
        eq(#h.fits, 1, "b never started"); eq(#h.calls, 0)
        eq(h.kinds(), "queued,queued,paused,paused")
        eq(h.notes[4].info.path, "/dl/b.cbz")
    end)

    test("opds: two comics fit one after the other", function()
        local h = makeHook("plus")
        local c1, c2 = h.cb(), h.cb()
        h.download("/dl/a.cbz", URL .. "/a", c1.fn, {}); h.download("/dl/b.cbz", URL .. "/b", c2.fn, {})
        eq(h.notes[2].info.position, 2)
        h.clock.drain()
        eq(#h.fits, 1, "only the first runs"); eq(h.fits[1].opts.dest_path, "/dl/a.cbz")
        h.finish(1, "/dl/a.cbz", nil)
        eq(#h.fits, 2); eq(h.fits[2].opts.dest_path, "/dl/b.cbz"); eq(h.fits[2].opts.url, URL .. "/b")
        h.finish(2, "/dl/b.cbz", nil)
        eq(c1.got[1], "/dl/a.cbz"); eq(c2.got[1], "/dl/b.cbz")
    end)

    test("opds: a fit that throws on start falls back to the original", function()
        local h = makeHook("builtin")
        h.ctx.fit = function() error("no engine") end
        local c = h.cb()
        h.download("/dl/c.cbz", URL, c.fn); h.clock.drain()
        eq(#h.calls, 1); sameArgs(h.calls[1], wantArgs(h, "/dl/c.cbz", URL, c.fn))
        eq(h.notes[#h.notes].kind, "fallback")
    end)

    test("opds: install refuses a missing table or function and leaves it alone", function()
        local logs = {}
        local ctx = { queue = queue.new{ defer = function() end, busy = function() return false end },
                      log = function(m) logs[#logs + 1] = m end }
        for _, install in ipairs({ opds.installBuiltin, opds.installPlus }) do
            local ok, why = install(nil, ctx)
            eq(ok, false); assert(type(why) == "string" and why ~= "", "a reason")
            local empty = {}
            ok, why = install(empty, ctx)
            eq(ok, false); assert(type(why) == "string"); eq(next(empty), nil, "table untouched")
            local odd = { downloadFile = "not a function" }
            ok, why = install(odd, ctx)
            eq(ok, false); assert(type(why) == "string")
            eq(odd.downloadFile, "not a function"); eq(odd._comicfit_original, nil)
        end
        eq(#logs, 6, "one log line each")
    end)

    test("opds: installing twice wraps once, and uninstall puts the original back", function()
        for _, kind in ipairs({ "builtin", "plus" }) do
            local h = makeHook(kind)
            local wrapped = h.T.downloadFile
            assert(wrapped ~= h.original, "wrapped"); eq(h.T._comicfit_original, h.original)
            local ok = (kind == "plus" and opds.installPlus or opds.installBuiltin)(h.T, h.ctx)
            eq(ok, true); eq(h.T.downloadFile, wrapped, "not wrapped again")
            local c = h.cb()
            h.download("/dl/c.cbz", URL, c.fn, {}); h.clock.drain()
            eq(#h.fits, 1, "one fit, not two")
            opds.uninstall(h.T)
            eq(h.T.downloadFile, h.original); eq(h.T._comicfit_original, nil)
        end
    end)

    test("opds: Plus runs its after-download steps in order, then the callback", function()
        local h = makeHook("plus")
        local order = {}
        local c = { fn = function(p) order[#order + 1] = "callback:" .. p end }
        local opts = { description = "d", library_id = 9 }
        h.ctx.plus.saveMetadata = function(p, o) order[#order + 1] = "saveMetadata"; eq(p, "/dl/c.cbz"); eq(o, opts) end
        h.ctx.plus.record = function(p, u, id) order[#order + 1] = "record"; eq(p, "/dl/c.cbz"); eq(u, URL); eq(id, 9) end
        h.ctx.plus.refresh = function(b) order[#order + 1] = "refresh"; eq(b, h.browser) end
        h.download("/dl/c.cbz", URL, c.fn, opts); h.clock.drain()
        h.finish(1, "/dl/c.cbz", nil)
        eq(table.concat(order, ","), "saveMetadata,record,refresh,callback:/dl/c.cbz")
    end)

    test("opds: Plus skips record when asked, and metadata when off or absent", function()
        local h = makeHook("plus")
        local function names()
            local out = {}
            for _, s in ipairs(h.steps) do out[#out + 1] = s[1] end
            h.steps = {}
            return table.concat(out, ",")
        end
        local i = 0
        local function run(opts)
            h.download("/dl/c" .. i .. ".cbz", URL, h.cb().fn, opts); h.clock.drain()
            i = i + 1
            h.finish(i, "/dl/c" .. (i - 1) .. ".cbz", nil)
            return names()
        end
        eq(run{ metadata = { series = "S" }, record = false }, "saveMetadata", "refresh only with record, as Plus does")
        h.browser.settings.save_book_description = false
        eq(run{ description = "d" }, "record,refresh")
        h.browser.settings = nil
        eq(run{ description = "d" }, "saveMetadata,record,refresh", "no settings: save")
        eq(run{}, "record,refresh", "nothing to save")
        eq(run(nil), "record,refresh", "no options")
    end)

    test("opds: a Plus step that throws or is missing does not stop the callback", function()
        local h = makeHook("plus")
        h.ctx.plus.saveMetadata = function() error("disk") end
        h.ctx.plus.record = nil
        local c = h.cb()
        h.download("/dl/c.cbz", URL, c.fn, { description = "d" }); h.clock.drain()
        h.finish(1, "/dl/c.cbz", nil)
        eq(#c.got, 1)
        local refreshed = false
        for _, s in ipairs(h.steps) do if s[1] == "refresh" then refreshed = true end end
        assert(refreshed, "the next step still runs")
        h.ctx.plus = nil
        h.download("/dl/d.cbz", URL, c.fn, {}); h.clock.drain()
        h.finish(2, "/dl/d.cbz", nil)
        eq(#c.got, 2, "no plus table at all")
    end)

    test("opds: isUnder: strictly below base, on whole folder names, no . or .. or empty segment", function()
        local f = opds.isUnder
        eq(f("/a/books", "/a/books/S/1.cbz"), true, "under")
        eq(f("/a/books/", "/a/books/S/1.cbz"), true, "base with a trailing slash")
        eq(f("/a/books//", "/a/books/1.cbz"), true, "base with two trailing slashes")
        eq(f("/", "/a/1.cbz"), true, "the root")
        eq(f("/a/books", "/a/books"), false, "equal")
        eq(f("/a/books", "/a/books/"), false, "equal with a trailing slash")
        eq(f("/a/books", "/a/books2/1.cbz"), false, "a sibling with the same prefix")
        eq(f("/a/books", "/a/1.cbz"), false, "above")
        eq(f("/a/books", "/a/books/../x/1.cbz"), false, ".. segment")
        eq(f("/a/books", "/a/books/S/../../x.cbz"), false)
        eq(f("/a/books/..", "/a/books/../1.cbz"), false, ".. in the base")
        eq(f("/a/books", "/a/books/./1.cbz"), false, ". segment")
        eq(f("/a/books", "/a/books//1.cbz"), false, "empty segment")
        eq(f("/a/books", "/a/books/S/"), false, "trailing slash on the path")
        eq(f("/a/books", "/a/books/..cbz"), true, "a name that starts with .. is fine")
        eq(f("", "/a/1.cbz"), false); eq(f(nil, "/a/1.cbz"), false); eq(f("/a", nil), false)
        eq(f("a/books", "a/books/1.cbz"), false, "relative paths refused")
    end)

    test("opds: originKey is OPDS Plus's origin: scheme, host and port, default ports filled in", function()
        local k = opds.originKey
        eq(k("https://Lib.Example/opds?x=1"), "https://lib.example:443")
        eq(k("https://lib.example:443/a"), "https://lib.example:443")
        eq(k("HTTP://lib.example/a"), "http://lib.example:80")
        eq(k("http://lib.example:8080"), "http://lib.example:8080")
        eq(k("http://lib.example:8080/#f"), "http://lib.example:8080")
        eq(k("https://[::1]:8443/a"), "https://[::1]:8443")
        eq(k("https://[2001:DB8::1]/a"), "https://[2001:db8::1]:443")
        eq(k("ftp://lib.example/a"), nil); eq(k("lib.example/a"), nil)
        eq(k("https://lib.example:x/a"), nil); eq(k(false), nil); eq(k(nil), nil)
    end)

    -- Addresses whose host the gate and LuaSocket (socket.url.parse, which
    -- takes the login up to the first @) could read differently: no origin.
    local HOSTILE = {
        "https://lib.example\\@evil.example/x",
        "https://evil.example?@lib.example/",
        "https://lib.example#@evil.example/x",
        "https://u:p@lib.example/x",
        "https://a@b@lib.example/x",
        "https://evil.example@lib.example/x",
        "https://lib.example /x",
        "https://lib.example\t/x",
        "https://lib.example\n.evil.example/x",
        "https://lib.example\1/x",
        "https://lib.example%2f@evil.example/x",
        "https://lib.example:/x",
        "https://lib.example:443x/x",
        "https://lib.example:44 3/x",
        "https://lib.example?x=1",
        "https://lib.example#f",
        "https://[::1%25eth0]/x",
        "https://[::1]junk/x",
        "https://lib_example/x",
        "https:///x",
        "https://lib.example/x y",
    }

    test("opds: originKey refuses any address it could read differently from the fetcher", function()
        for _, u in ipairs(HOSTILE) do eq(opds.originKey(u), nil, u) end
    end)

    test("opds: plusSendsLogin mirrors where OPDS Plus sends the login", function()
        local f = opds.plusSendsLogin
        local root = { root_catalog_url = "https://lib.example/opds" }
        local u, p = USER, PASS
        -- The catalog's origin comes from the browser when options don't name one.
        eq(f(root, "https://lib.example/dl/1", u, p, nil), true, "same origin")
        eq(f(root, "https://LIB.example:443/dl/1", u, p, {}), true, "same origin, default port written out")
        eq(f(root, "https://cdn.example/dl/1", u, p, nil), false, "another host")
        eq(f(root, "http://lib.example/dl/1", u, p, nil), false, "another scheme")
        eq(f(root, "https://lib.example:8443/dl/1", u, p, nil), false, "another port")
        eq(f({ root_catalog_url = "http://lib.example:8080/" }, "http://lib.example:8080/dl", u, p), true)
        -- options.basic_auth_origin wins when set; false withholds the login.
        eq(f(root, "https://cdn.example/dl/1", u, p, { basic_auth_origin = "https://cdn.example/x" }), true)
        eq(f(root, "https://lib.example/dl/1", u, p, { basic_auth_origin = "https://cdn.example/" }), false)
        eq(f(root, "https://lib.example/dl/1", u, p, { basic_auth_origin = false }), false, "false: never")
        -- No origin at all (nil in options, none on the browser) means false: never.
        eq(f({}, "https://lib.example/dl/1", u, p, nil), false, "no root catalog")
        eq(f({}, "https://lib.example/dl/1", u, p, { basic_auth_origin = nil }), false)
        eq(f(nil, "https://lib.example/dl/1", u, p, nil), false, "no browser")
        eq(f({ root_catalog_url = "not a url" }, "https://lib.example/dl/1", u, p), false)
        -- Nothing to leak: no login at all.
        eq(f({}, "https://cdn.example/dl/1", nil, nil, nil), true, "no credentials")
        eq(f(root, "https://cdn.example/dl/1", "", "", nil), true, "empty credentials")
        eq(f(root, "https://cdn.example/dl/1", nil, "secret", nil), false, "a password alone is a login")
    end)

    test("opds: Plus passes through a download its own rule would not send the login to", function()
        local h = makeHook("plus")
        local c = h.cb()
        local cases = {
            { "https://cdn.example/c.cbz", nil },
            { "http://lib.example/c.cbz", nil },
            { "https://lib.example:8443/c.cbz", nil },
            { URL, { basic_auth_origin = false } },
        }
        for i, case in ipairs(cases) do
            local a, b = h.download("/dl/c" .. i .. ".cbz", case[1], c.fn, case[2])
            eq(a, "orig", case[1]); eq(b, 2)
            eq(#h.calls, i, "original called")
            sameArgs(h.calls[i], wantArgs(h, "/dl/c" .. i .. ".cbz", case[1], c.fn, case[2]))
        end
        h.browser.root_catalog_url = nil
        h.download("/dl/d.cbz", URL, c.fn, {})
        eq(#h.calls, #cases + 1, "no catalog origin: passed through")
        h.clock.drain()
        eq(#h.fits, 0, "nothing fitted"); eq(#h.notes, 0)
        -- Its own origin, or no login at all: fitted as before.
        h.browser.root_catalog_url = "https://lib.example/opds"
        h.download("/dl/e.cbz", URL, c.fn, {})
        h.T.downloadFile(h.browser, "/dl/f.cbz", "https://cdn.example/f.cbz", nil, nil, c.fn, {})
        h.clock.drain(); h.finish(1, "/dl/e.cbz", nil); h.clock.drain()
        eq(#h.fits, 2); eq(h.fits[2].opts.url, "https://cdn.example/f.cbz"); eq(h.fits[2].opts.username, nil)
        eq(#h.calls, #cases + 1)
    end)

    test("opds: Plus passes through every hostile address, and fits ordinary ones as before", function()
        local h = makeHook("plus")
        local c = h.cb()
        for i, u in ipairs(HOSTILE) do
            local a = h.download("/dl/h" .. i .. ".cbz", u, c.fn, {})
            eq(a, "orig", u); eq(#h.calls, i, u)
        end
        h.clock.drain()
        eq(#h.fits, 0, "nothing fitted"); eq(h.q:running(), nil); eq(#h.q:waiting(), 0)
        local n = #h.calls
        local ordinary = { "https://lib.example/c.cbz", "https://LIB.EXAMPLE/c.cbz",
                           "https://lib.example:443/c.cbz", "https://lib.example/c.cbz?x=1#f" }
        for i, u in ipairs(ordinary) do
            h.download("/dl/o" .. i .. ".cbz", u, c.fn, {})
            h.clock.drain(); h.finish(i, "/dl/o" .. i .. ".cbz", nil); h.clock.drain()
            eq(h.fits[i].opts.url, u)
        end
        h.browser.root_catalog_url = "https://lib.example:8443/opds"
        h.download("/dl/p.cbz", "https://Lib.Example:8443/c.cbz", c.fn, {})
        h.clock.drain(); h.finish(#ordinary + 1, "/dl/p.cbz", nil); h.clock.drain()
        h.browser.root_catalog_url = "https://[::1]:8443/opds"
        h.download("/dl/v6.cbz", "https://[::1]:8443/c.cbz", c.fn, {})
        h.clock.drain()
        eq(#h.fits, #ordinary + 2, "ordinary addresses fitted"); eq(#h.calls, n)
    end)

    test("opds: the built-in browser fits whatever the host (it sends the login anywhere itself)", function()
        local h = makeHook("builtin")
        h.download("/dl/c.cbz", "https://cdn.example/c.cbz", h.cb().fn)
        h.clock.drain()
        eq(#h.calls, 0); eq(#h.fits, 1); eq(h.fits[1].opts.username, USER)
    end)

    test("opds: a callback that throws is logged, scrubbed, and the queue goes on", function()
        local h = makeHook("builtin")
        local tok = string.rep("z", 9)
        h.download("/dl/a.cbz", URL, function() error("bad https://x:y@lib.example/p?t=" .. tok) end)
        h.download("/dl/b.cbz", URL, h.cb().fn)
        h.clock.drain(); h.finish(1, "/dl/a.cbz", nil)
        eq(#h.fits, 2)
        local found = false
        for _, m in ipairs(h.logs) do
            assert(not m:find(tok, 1, true) and not m:find("x:y@", 1, true), "scrubbed: " .. m)
            if m:find("bad https://lib.example/p", 1, true) then found = true end
        end
        assert(found, "logged")
    end)
    test("opds: wrap passes a non-matching download to the original with the same arguments", function()
        local h = makeHook("builtin")
        local real = assert(opds.wrap(h.original, h.ctx, false))
        local cb = h.cb().fn
        h.browser.file_downloaded_callback = cb
        local r1, r2 = real(h.browser, "/dl/a.epub", URL, USER, PASS, cb)
        eq(r1, "orig"); eq(r2, 2)
        eq(#h.calls, 1); eq(#h.fits, 0)
        sameArgs(h.calls[1], { n = 6, h.browser, "/dl/a.epub", URL, USER, PASS, cb })
    end)

    test("opds: wrap queues a matching download, like installBuiltin does", function()
        local h = makeHook("builtin")
        local real = assert(opds.wrap(h.original, h.ctx, false))
        local cb = h.cb()
        h.browser.file_downloaded_callback = cb.fn
        eq(real(h.browser, "/dl/a.cbz", URL, USER, PASS, cb.fn), true)
        h.clock.drain()
        eq(#h.calls, 0); eq(#h.fits, 1); eq(h.fits[1].opts.dest_path, "/dl/a.cbz")
        eq(h.kinds(), "queued")
        eq(opds.MARK, "_comicfit_original")
    end)

    test("opds: wrap refuses a ctx without a queue or fit, with a reason", function()
        local f = function() end
        local w, why = opds.wrap(f, {}, false)
        eq(w, nil); eq(why, "no queue or fit")
        w, why = opds.wrap(f, { queue = {}, fit = "no" }, true)
        eq(w, nil); eq(why, "no queue or fit")
        w, why = opds.wrap(f, nil, false)
        eq(w, nil); eq(why, "no queue or fit")
    end)
end

-- main.lua loads none of our modules at start; each loads on first use
do
    local function loadedOurs()
        local out = {}
        for k in pairs(package.loaded) do
            if type(k) == "string" and k:match("^cf_") then out[#out + 1] = k end
        end
        table.sort(out)
        return table.concat(out, ",")
    end

    test("main.lua: loads no cf_* module at load or in init, and each loads on first use", function()
        local STUBS = { "device", "ui/network/manager", "ui/uimanager", "ui/widget/container/widgetcontainer",
                        "logger", "gettext", "ffi/util", "opdsbrowser", "core.download_manager",
                        "services.local_library_index" }
        local saved_loaded, saved_preload = {}, {}
        for k, v in pairs(package.loaded) do
            if type(k) == "string" and k:match("^cf_") then saved_loaded[k] = v; package.loaded[k] = nil end
        end
        for _, k in ipairs(STUBS) do
            saved_loaded[k] = package.loaded[k]; package.loaded[k] = nil
            saved_preload[k] = package.preload[k]
        end
        local saved_path, saved_G = package.path, G_reader_settings
        local function restore()
            package.path = saved_path
            G_reader_settings = saved_G
            for k in pairs(package.loaded) do
                if type(k) == "string" and k:match("^cf_") then package.loaded[k] = nil end
            end
            for k, v in pairs(saved_loaded) do package.loaded[k] = v end
            for _, k in ipairs(STUBS) do package.preload[k] = saved_preload[k] end
        end

        local ok, err = pcall(function()
            local calls = { builtin = {}, plus = {} }
            local Browser = { downloadFile = function(...)
                calls.builtin[#calls.builtin + 1] = { n = select("#", ...), ... }
                return "b-orig"
            end }
            local DM = {
                checkDownloadFile = function() end, saveCatalogMetadata = function() end,
                downloadFile = function(...)
                    calls.plus[#calls.plus + 1] = { n = select("#", ...), ... }
                    return "p-orig"
                end,
            }
            local original_b, original_p = Browser.downloadFile, DM.downloadFile
            local function preload(name, value) package.preload[name] = function() return value end end
            local quiet = function() end
            preload("device", { hasColorScreen = function() return false end })
            preload("ui/network/manager", { isOnline = function() return true end })
            preload("ui/uimanager", { nextTick = quiet, scheduleIn = quiet, show = quiet, close = quiet,
                                      isWidgetShown = function() return false end })
            preload("ui/widget/container/widgetcontainer", { extend = function(self, o)
                o.extend = self.extend
                return setmetatable(o, { __index = self })
            end })
            preload("logger", { info = quiet, warn = quiet, err = quiet, dbg = quiet })
            preload("gettext", function(x) return x end)
            preload("ffi/util", { template = function(str) return str end })
            preload("opdsbrowser", Browser)
            preload("core.download_manager", DM)
            package.preload["services.local_library_index"] = function() error("not installed") end
            G_reader_settings = { readSetting = function() return nil end, saveSetting = quiet }

            -- The loader: the folder is on package.path only while main.lua runs.
            local dir = here .. "/.."
            package.path = dir .. "/?.lua;" .. saved_path
            local plugin = assert(loadfile(dir .. "/main.lua"))()
            package.path = saved_path
            plugin.path = dir
            eq(loadedOurs(), "", "after load")

            local registered, rows = 0, 0
            local inst = setmetatable({ ui = {
                menu = { registerToMainMenu = function() registered = registered + 1 end },
                addFileDialogButtons = function() rows = rows + 1 end,
            } }, { __index = plugin })
            inst:init()
            eq(registered, 1); eq(rows, 1)
            eq(loadedOurs(), "", "after init")
            assert(Browser.downloadFile ~= original_b, "built-in replaced")
            assert(DM.downloadFile ~= original_p, "Plus replaced")

            local cb, url = function() end, "https://x.example/a"
            eq(Browser.downloadFile(Browser, "/dl/a.epub", url, "u", "p", cb), "b-orig")
            eq(DM.downloadFile(Browser, "/dl/a.epub", url, "u", "p", cb, { k = 1 }), "p-orig")
            eq(#calls.builtin, 1); eq(#calls.plus, 1)
            local b, p = calls.builtin[1], calls.plus[1]
            eq(b.n, 6); eq(b[1], Browser); eq(b[2], "/dl/a.epub"); eq(b[3], url); eq(b[4], "u"); eq(b[5], "p"); eq(b[6], cb)
            eq(p.n, 7); eq(p[2], "/dl/a.epub"); eq(p[7].k, 1)
            eq(loadedOurs(), "", "after non-cbz downloads")

            inst:onSuspend(); inst:onNetworkDisconnected()
            eq(loadedOurs(), "", "after suspend and disconnect")

            eq(inst:wants("a.cbz"), true)
            assert(package.loaded["cf_settings"], "cf_settings loaded by wants")
            assert(not package.loaded["cf_opds"], "cf_opds not loaded yet")

            eq(Browser.downloadFile(Browser, "/dl/b.CBZ", url, "u", "p", cb), "b-orig")
            assert(package.loaded["cf_opds"], "cf_opds loaded by a .cbz download")
            eq(#calls.builtin, 2, "a callback that is not the browser's goes to the original")
        end)
        restore()
        if not ok then error(err, 0) end
    end)
end

-- END TESTS
print(("%d tests, %d failed, %d skipped"):format(count, failures, skipped))
os.exit(failures > 0 and 1 or 0)
