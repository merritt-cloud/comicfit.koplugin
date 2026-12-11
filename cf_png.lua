-- A streaming PNG reader for Comic Fit that shrinks while it reads
-- (added 2026-12-10). For pages too big to decode whole: a 6900 x 4912 RGB
-- PNG is 102 MB decoded, and the Kindle has about 137 MB free. This one
-- reads the file in READ_CHUNK pieces, inflates the image data a row at a
-- time, and averages each k x k block of pixels into one as the rows go by,
-- so only the reduced image is ever held. Since a later change the same
-- day it reads every PNG page cf_job converts, in memory too (see cf_job's
-- M.ROUTING), and takes bit depths 1, 2 and 4.
--
--   probe(head) -> info | nil, err
--       pure Lua, from the first 33 bytes of the file: { w, h, depth, ctype,
--       interlace, bpp (bytes a pixel for the filters, at least 1), rowlen
--       (bytes a scanline), color }. Refuses with "unsupported: ..." what
--       open can't read: 16-bit images, depths 1, 2 and 4 of colour types
--       other than gray and palette, interlaced images, unknown colour types,
--       sides over MAX_SIDE.
--   open(src, opts) -> reader | nil, err
--       src: a file path (read with C stdio into one malloc'd buffer, so no
--       Lua strings are made); { bytes = string }, a page already in memory,
--       read in place through a pointer at the string's bytes (no copies;
--       the reader keeps the string referenced until it is done); or an object with :read(n) -> string | nil
--       (and optionally :seek("cur", n) and :close()), which the tests and
--       fakes use. The reader owns src from here and closes it.
--       opts.k (a whole number >= 1) or opts.factor(info) -> k: the block
--       size; opts.gray: reduce to one gray channel (a gray source always
--       is); opts.max_bytes: refuse when the reduced image would be larger.
--       Reads only the signature and IHDR before refusing.
--   reader:step(max_rows) -> true (done) | false (more to do) | nil, err
--       reads and reduces up to max_rows rows of the source. Each call does
--       bounded work, so cf_job runs it in slices on the main loop. Once done
--       every buffer but the reduced image is freed; on an error everything
--       is, and every later call gives the same error.
--   reader:result() -> page   once done: { ptr, w, h, pitch, nch, scale = k },
--       as cf_codec's emit takes it. Valid until close().
--   reader:close()   frees everything; safe at any time, and twice.
--   reader.w, .h (source), .k, .rw, .rh, .nch (reduced), .row_bytes (one
--       scanline of inflated data, filter byte included).
--
-- What it reads: not interlaced; bit depth 8 of colour types 0 (gray), 2
-- (RGB), 3 (palette, with PLTE and tRNS), 4 (gray + alpha) and 6 (RGBA);
-- bit depths 1, 2 and 4 of gray and palette (pixels packed first one in the
-- high bits, each scanline padded to a byte, filters on bytes; a low-depth
-- gray v is v x 255 / (2^d - 1)).
-- Alpha is composited on white (a comic's paper). A tRNS colour key on a
-- gray or RGB image is ignored. Every critical chunk's CRC is checked;
-- ancillary chunks are skipped unread (seeked past). zlib checks the image
-- data's Adler-32. Data that ends early, runs long, has a bad filter byte or
-- is followed by more image data is an error.
--
-- The reduction: the reduced image is ceil(w / k) x ceil(h / k); each pixel
-- is the mean of its block (the last row and column of blocks may be
-- partial), rounded half up: floor((sum + floor(n / 2)) / n). Gray from
-- colour is each source pixel's (77 R + 150 G + 29 B + 128) >> 8, then the
-- mean. With alpha, each sample counts as (v * a + 255 * (255 - a)) / 255,
-- summed exactly (x 255) and divided once. A palette entry is composited and
-- rounded the same way once, when the palette is read.
--
-- Speed (2026-12-10): the hot loops are counted loops over ffi arrays with
-- no data-dependent branches, so LuaJIT compiles each to one trace: Paeth
-- picks its predictor with sign masks, a pixel's block comes from a table of
-- offsets made once (blk), palette and low-depth gray go through a lookup
-- table made once (composited, and gray when the output is), and when a
-- byte's packed pixels always share a block (k a multiple of the pixels a
-- byte) one table read gives the byte's whole sum. Sums are int32 (k up to
-- 181, the cap; past any page) and divided by one multiply each.
--
-- Memory, besides the reduced image (rw x rh x 1 or 3 bytes): the read
-- buffer (READ_CHUNK; none for a page in memory), two scanlines, one row of
-- block sums (4 bytes a sample), the block offsets (4 bytes a pixel) and
-- zlib's 40 KB. For 6900 x 4912 RGB: 256 KB + 2 x 20.7 KB + 28 KB + 28 KB +
-- 83 KB + 40 KB. For a 3450 x 4913 4-bit palette page in memory at k = 2:
-- the 4.2 MB reduced image and about 70 KB more.
--
-- Requires cleanly in plain Lua 5.1: ffi is loaded on the first open.

local inflate = require("cf_inflate")

local M = {}

M.READ_CHUNK = 256 * 1024
M.MAX_SIDE = 65535
-- Buffers, files and inflaters held right now, across every reader (tests).
M._live = 0

local byte, sub = string.byte, string.sub
local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max

local SIG = "\137PNG\r\n\026\n"
-- Samples a pixel, by colour type.
local SPP = { [0] = 1, [2] = 3, [3] = 1, [4] = 2, [6] = 4 }

local function u32(s, i)
    local a, b, c, d = byte(s, i, i + 3)
    if not d then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

------------------------------------------------------------------------
-- probe
------------------------------------------------------------------------

function M.probe(head)
    if type(head) ~= "string" or #head < 33 or sub(head, 1, 8) ~= SIG then return nil, "not a PNG" end
    if u32(head, 9) ~= 13 or sub(head, 13, 16) ~= "IHDR" then return nil, "not a PNG (no IHDR)" end
    local w, h = u32(head, 17), u32(head, 21)
    local depth, ctype, comp, filt, inter = byte(head, 25, 29)
    if w == 0 or h == 0 then return nil, "bad PNG header (empty image)" end
    if comp ~= 0 or filt ~= 0 then return nil, "unsupported: PNG compression or filter method" end
    if not SPP[ctype] then return nil, "unsupported: PNG colour type " .. ctype end
    if inter ~= 0 then return nil, "unsupported: interlaced PNG" end
    local low = depth == 1 or depth == 2 or depth == 4
    if not (depth == 8 or (low and (ctype == 0 or ctype == 3))) then
        return nil, "unsupported: " .. depth .. "-bit PNG" .. (low and " of colour type " .. ctype or "")
    end
    if w > M.MAX_SIDE or h > M.MAX_SIDE then return nil, "unsupported: PNG of " .. w .. "x" .. h end
    local spp = SPP[ctype]
    return { w = w, h = h, depth = depth, ctype = ctype, interlace = inter,
             bpp = depth == 8 and spp or 1,                  -- bytes a pixel, for the filters
             rowlen = ceil(w * spp * depth / 8),             -- bytes a scanline
             color = not (ctype == 0 or ctype == 4) }
end

------------------------------------------------------------------------
-- ffi, on first use
------------------------------------------------------------------------

local ffi, C, band, bor, bxor, bnot, rshift, arshift
local function loadFfi()
    if ffi then return true end
    local ok, f = pcall(require, "ffi")
    if not ok then return nil, "no ffi" end
    -- KOReader may have declared these already (with FILE *); redeclaring
    -- raises, harmlessly, and void * takes either.
    pcall(f.cdef, "void *malloc(size_t size);")
    pcall(f.cdef, "void *calloc(size_t n, size_t size);")
    pcall(f.cdef, "void free(void *ptr);")
    pcall(f.cdef, "void *fopen(const char *path, const char *mode);")
    pcall(f.cdef, "size_t fread(void *ptr, size_t size, size_t n, void *fp);")
    pcall(f.cdef, "int fseek(void *fp, long offset, int whence);")
    pcall(f.cdef, "int fclose(void *fp);")
    local bit = require("bit")
    ffi, C = f, f.C
    band, bor, bxor, bnot, rshift, arshift = bit.band, bit.bor, bit.bxor, bit.bnot, bit.rshift, bit.arshift
    return true
end

------------------------------------------------------------------------
-- The hot loops. Plain counted loops over ffi arrays: no tables, no
-- strings, no closures, and no data-dependent branches (a branch that goes
-- both ways splits a LuaJIT trace). One branch on the filter type per row.
------------------------------------------------------------------------

-- Undoes the row's filter in place. c: this row's bytes (after the filter
-- byte), p: the previous row's, already unfiltered (zeros for the first).
-- bpp: bytes per pixel, at least 1 (sub-byte depths filter on bytes).
local function unfilter(ft, c, p, n, bpp)
    if ft == 0 then
        return true
    elseif ft == 1 and bpp == 1 then
        local a = c[0]
        for i = 1, n - 1 do
            a = band(c[i] + a, 255)
            c[i] = a
        end
    elseif ft == 1 then
        for i = bpp, n - 1 do c[i] = band(c[i] + c[i - bpp], 255) end
    elseif ft == 2 then
        for i = 0, n - 1 do c[i] = band(c[i] + p[i], 255) end
    elseif ft == 3 then
        for i = 0, bpp - 1 do c[i] = band(c[i] + rshift(p[i], 1), 255) end
        for i = bpp, n - 1 do c[i] = band(c[i] + rshift(c[i - bpp] + p[i], 1), 255) end
    elseif ft == 4 and bpp == 1 then
        -- One byte a pixel (palette, gray, packed): the left and upper-left
        -- neighbours stay in registers.
        local a, d = band(c[0] + p[0], 255), p[0]
        c[0] = a
        for i = 1, n - 1 do
            local b = p[i]
            local pa, pb = b - d, a - d
            local pc = pa + pb
            local sa, sb, sc = arshift(pa, 31), arshift(pb, 31), arshift(pc, 31)
            pa = bxor(pa, sa) - sa
            pb = bxor(pb, sb) - sb
            pc = bxor(pc, sc) - sc
            local not_a = bor(arshift(pb - pa, 31), arshift(pc - pa, 31))
            local is_c = arshift(pc - pb, 31)
            local bc = bor(band(b, bnot(is_c)), band(d, is_c))
            a = band(c[i] + bor(band(a, bnot(not_a)), band(bc, not_a)), 255)
            c[i] = a
            d = b
        end
    elseif ft == 4 then
        for i = 0, bpp - 1 do c[i] = band(c[i] + p[i], 255) end
        -- Paeth without branches: masks from sign bits pick a, b or c
        -- (ties as the spec: a, then b).
        for i = bpp, n - 1 do
            local a, b, d = c[i - bpp], p[i], p[i - bpp]
            local pa, pb = b - d, a - d
            local pc = pa + pb
            local sa, sb, sc = arshift(pa, 31), arshift(pb, 31), arshift(pc, 31)
            pa = bxor(pa, sa) - sa
            pb = bxor(pb, sb) - sb
            pc = bxor(pc, sc) - sc
            local not_a = bor(arshift(pb - pa, 31), arshift(pc - pa, 31))   -- 0: a
            local is_c = arshift(pc - pb, 31)                               -- 0: b, -1: c
            local bc = bor(band(b, bnot(is_c)), band(d, is_c))
            c[i] = band(c[i] + bor(band(a, bnot(not_a)), band(bc, not_a)), 255)
        end
    else
        return false
    end
    return true
end

-- Adds one unfiltered row into acc, the sums of its row of blocks. blk[x]
-- is the offset in acc of pixel x's block (its first channel); bi[i] the
-- same for each byte of an RGB row.

-- 8-bit gray, 1 byte a pixel.
local function accG8(c, w, acc, blk)
    for x = 0, w - 1 do
        local o = blk[x]
        acc[o] = acc[o] + c[x]
    end
end

-- One value a pixel through a table: palette or low-depth gray indices.
local function accLut(c, w, acc, blk, lut)
    for x = 0, w - 1 do
        local o = blk[x]
        acc[o] = acc[o] + lut[c[x]]
    end
end

-- Packed pixels, each byte's pixels in one block: one table read a byte.
local function accPacked(c, n, acc, bb, t)
    for i = 0, n - 1 do
        local o = bb[i]
        acc[o] = acc[o] + t[c[i]]
    end
end

-- A palette to RGB: lut holds 3 bytes an entry.
local function accLutRGB(c, w, acc, blk, lut)
    for x = 0, w - 1 do
        local o, i = blk[x], c[x] * 3
        acc[o] = acc[o] + lut[i]
        acc[o + 1] = acc[o + 1] + lut[i + 1]
        acc[o + 2] = acc[o + 2] + lut[i + 2]
    end
end

-- RGB to RGB, byte by byte.
local function accBytes(c, n, acc, bi)
    for i = 0, n - 1 do
        local o = bi[i]
        acc[o] = acc[o] + c[i]
    end
end

local function accGA(c, w, acc, blk)
    for x = 0, w - 1 do
        local o, a = blk[x], c[x * 2 + 1]
        acc[o] = acc[o] + c[x * 2] * a + 65025 - 255 * a
    end
end

local function accRGBgray(c, w, acc, blk)
    for x = 0, w - 1 do
        local o, i = blk[x], x * 3
        acc[o] = acc[o] + rshift(77 * c[i] + 150 * c[i + 1] + 29 * c[i + 2] + 128, 8)
    end
end

local function accRGBA(c, w, acc, blk)
    for x = 0, w - 1 do
        local o, i = blk[x], x * 4
        local a = c[i + 3]
        local wa = 65025 - 255 * a
        acc[o] = acc[o] + c[i] * a + wa
        acc[o + 1] = acc[o + 1] + c[i + 1] * a + wa
        acc[o + 2] = acc[o + 2] + c[i + 2] * a + wa
    end
end

local function accRGBAgray(c, w, acc, blk)
    for x = 0, w - 1 do
        local o, i = blk[x], x * 4
        local a = c[i + 3]
        acc[o] = acc[o] + rshift(77 * c[i] + 150 * c[i + 1] + 29 * c[i + 2] + 128, 8) * a + 65025 - 255 * a
    end
end

-- Low-depth pixels from..to-1 (d = 1, 2 or 4 bits, first pixel in the
-- high bits) out to one byte each.
local function unpack(c, from, to, d, mask, idx)
    for x = from, to - 1 do
        local b = x * d
        idx[x] = band(rshift(c[rshift(b, 3)], 8 - d - band(b, 7)), mask)
    end
end

-- Writes one row of blocks (bh source rows tall); the caller clears the
-- sums. full: samples in whole-width blocks; d_full, d_last: each block's
-- divisor. floor((s + floor(d / 2)) / d) by a multiply: s / d is a multiple
-- of 1 / d (d <= 181 x 181 x 255, so at least 1.2e-7 apart) and the
-- product's error is under 1e-13, so adding 1e-9 makes floor exact.
local function flush(acc, out, n, full, d_full, d_last)
    local hf, hl = floor(d_full / 2), floor(d_last / 2)
    local inv_f, inv_l = 1 / d_full, 1 / d_last
    for i = 0, full - 1 do out[i] = floor((acc[i] + hf) * inv_f + 1e-9) end
    for i = full, n - 1 do out[i] = floor((acc[i] + hl) * inv_l + 1e-9) end
end

------------------------------------------------------------------------
-- The reader
------------------------------------------------------------------------

local Reader = {}
Reader.__index = Reader

local function fail(msg) error(msg, 0) end

-- malloc (or calloc when zero) n bytes as `ctype`; freed by release or close.
function Reader:alloc(n, ctype, zero)
    local raw = zero and C.calloc(n, 1) or C.malloc(n)
    if raw == nil then fail("out of memory reading a big PNG (" .. ceil(n / 1048576) .. " MB)") end
    raw = ffi.gc(raw, C.free)
    self.held[#self.held + 1] = raw
    M._live = M._live + 1
    return ffi.cast(ctype, raw)
end

-- Frees everything held, but keep (a pointer from alloc) if given.
function Reader:release(keep)
    local kept = {}
    for _, raw in ipairs(self.held) do
        if keep ~= nil and ffi.cast("void *", keep) == raw then
            kept[#kept + 1] = raw
        else
            ffi.gc(raw, nil)
            C.free(raw)
            M._live = M._live - 1
        end
    end
    self.held = kept
    if self.inflater then
        self.inflater:close()
        self.inflater = nil
        M._live = M._live - 1
    end
    if self.fp then
        local fp = self.fp
        self.fp = nil
        ffi.gc(fp, nil)
        C.fclose(fp)
        M._live = M._live - 1
    end
    if self.obj then
        local obj = self.obj
        self.obj = nil
        if obj.close then pcall(obj.close, obj) end
    end
    self.buf, self.scratch, self.acc, self.row_a, self.row_b, self.lut = nil, nil, nil, nil, nil, nil
    self.blk, self.bi, self.bb, self.t, self.idx, self.mem = nil, nil, nil, nil, nil, nil
end

-- Reads the next piece of the file into buf; false at the end of the file.
function Reader:refill()
    if self.mem then return false end   -- all of it is there from the start
    local n = 0
    if self.fp then
        n = tonumber(C.fread(self.buf, 1, M.READ_CHUNK, self.fp))
    elseif self.obj then
        local s = self.obj:read(M.READ_CHUNK)
        if s and #s > 0 then
            if #s > M.READ_CHUNK then fail("the page source read more than it was asked") end
            n = #s
            ffi.copy(self.buf, s, n)
        end
    end
    self.bpos, self.blen = 0, n
    return n > 0
end

-- n bytes (n <= 1024) into scratch, across read pieces. Returns false when
-- the file ends first.
function Reader:readSmall(n)
    local got = 0
    while got < n do
        if self.bpos >= self.blen and not self:refill() then return false end
        local take = min(n - got, self.blen - self.bpos)
        ffi.copy(self.scratch + got, self.buf + self.bpos, take)
        self.bpos = self.bpos + take
        got = got + take
    end
    return true
end

function Reader:skip(n)
    local inbuf = min(n, self.blen - self.bpos)
    self.bpos = self.bpos + inbuf
    n = n - inbuf
    if n <= 0 then return end
    if self.mem then
        fail("PNG cut off")
    elseif self.fp then
        if C.fseek(self.fp, n, 1) ~= 0 then fail("PNG cut off") end
    elseif self.obj and self.obj.seek then
        self.obj:seek("cur", n)
    else
        while n > 0 do
            if not self:refill() then fail("PNG cut off") end
            local take = min(n, self.blen)
            self.bpos = take
            n = n - take
        end
    end
end

local function scratchU32(sc, i)
    return ((sc[i] * 256 + sc[i + 1]) * 256 + sc[i + 2]) * 256 + sc[i + 3]
end

-- The next chunk's header: length, type; nil at the end of the file.
function Reader:chunkHeader()
    if not self:readSmall(8) then return nil end
    local len = scratchU32(self.scratch, 0)
    if len > 0x7FFFFFFF then fail("bad PNG chunk length") end
    local ctype = ffi.string(self.scratch + 4, 4)
    self.crc = inflate.crc32(0, self.scratch + 4, 4)
    return len, ctype
end

-- Reads the 4-byte CRC that ends a chunk and checks it against self.crc.
function Reader:checkCrc(name)
    if not self:readSmall(4) then fail("PNG cut off") end
    if scratchU32(self.scratch, 0) ~= self.crc then fail("PNG " .. name .. " chunk is damaged (CRC)") end
end

-- A small chunk read whole into scratch, its CRC checked.
function Reader:smallChunk(len, name, cap)
    if len > cap then fail("bad PNG " .. name .. " chunk") end
    if len > 0 then
        if not self:readSmall(len) then fail("PNG cut off") end
        self.crc = inflate.crc32(self.crc, self.scratch, len)
    end
    local data = ffi.string(self.scratch, len)
    self:checkCrc(name)
    return data
end

-- The lookup tables, once the image data starts: lut maps a palette index
-- (composited on white) or a low-depth gray sample to its value(s); t maps
-- a whole byte of packed pixels to the sum of their values, when every
-- byte's pixels fall in one block.
function Reader:buildLut()
    local n = 2 ^ self.depth
    local lut = self:alloc((self.nch == 1 and 256 or 768) * 4, "int32_t *", true)
    if self.ctype == 3 then
        if not self.plte then fail("PNG palette missing") end
        local plte, trns = self.plte, self.trns or ""
        for i = 0, #plte / 3 - 1 do
            local a = byte(trns, i + 1) or 255
            local rgb = {}
            for c = 1, 3 do
                local v = byte(plte, i * 3 + c)
                rgb[c] = floor((v * a + 255 * (255 - a) + 127) / 255)
            end
            if self.nch == 1 then
                lut[i] = rshift(77 * rgb[1] + 150 * rgb[2] + 29 * rgb[3] + 128, 8)
            else
                lut[i * 3], lut[i * 3 + 1], lut[i * 3 + 2] = rgb[1], rgb[2], rgb[3]
            end
        end
    else
        -- low-depth gray: 0..2^d-1 spread over 0..255 (x 255, 85 or 17)
        for i = 0, n - 1 do lut[i] = i * 255 / (n - 1) end
    end
    self.lut = lut
    if self.packed then
        local d, ppb = self.depth, self.ppb
        local t = self:alloc(256 * 4, "int32_t *")
        for b = 0, 255 do
            local sum = 0
            for j = 0, ppb - 1 do sum = sum + lut[band(rshift(b, 8 - d - j * d), n - 1)] end
            t[b] = sum
        end
        self.t = t
    end
end

-- Finds more image data and gives it to the inflater. Called only when the
-- inflater has taken everything it was given.
function Reader:feed()
    while self.idat_left == 0 do
        if self.in_idat then
            self:checkCrc("IDAT")
            self.in_idat = false
        end
        local len, ctype = self:chunkHeader()
        if not len then fail("PNG cut off: image data ended early") end
        if ctype == "IDAT" then
            if self.idat_over then fail("PNG image data is split by another chunk") end
            if not self.seen_idat then
                self.seen_idat = true
                if self.ctype == 3 then self:buildLut() end
            end
            self.in_idat, self.idat_left = true, len
            if len == 0 then self:checkCrc("IDAT"); self.in_idat = false end
        elseif self.seen_idat then
            -- The image data is over, but the image isn't.
            fail("PNG image data ended early")
        elseif ctype == "PLTE" then
            self.plte = self:smallChunk(len, "PLTE", 768)
            if #self.plte % 3 ~= 0 then fail("bad PNG PLTE chunk") end
        elseif ctype == "tRNS" then
            local t = self:smallChunk(len, "tRNS", 256)
            if self.ctype == 3 then self.trns = t end
        elseif ctype == "IEND" then
            fail("PNG image data ended early (no IDAT)")
        elseif ctype == "IHDR" or byte(ctype, 1) < 97 then
            fail("PNG has an unexpected " .. ctype .. " chunk before its image data")
        else
            self:skip(len + 4)   -- ancillary: data and CRC, unread
        end
    end
    if self.bpos >= self.blen and not self:refill() then fail("PNG cut off") end
    local n = min(self.idat_left, self.blen - self.bpos)
    local p = self.buf + self.bpos
    self.crc = inflate.crc32(self.crc, p, n)
    local ok, err = self.inflater:give(p, n)
    if not ok then fail(err) end
    self.bpos = self.bpos + n
    self.idat_left = self.idat_left - n
end

-- One complete scanline is in row_a: unfilter it, add it to the block sums,
-- and write a row of blocks when one is complete.
function Reader:row()
    local c = self.row_a + 1
    if not unfilter(self.row_a[0], c, self.row_b + 1, self.rowlen, self.bpp) then
        fail("bad PNG filter type " .. self.row_a[0] .. " on row " .. self.y)
    end
    local mode, w, acc, blk = self.mode, self.w, self.acc, self.blk
    if mode == "packed" then
        accPacked(c, self.nfull, acc, self.bb, self.t)
        local from = self.nfull * self.ppb
        if from < w then
            -- the pixels of the last, partial byte
            unpack(c, from, w, self.depth, 2 ^ self.depth - 1, self.idx)
            accLut(self.idx + from, w - from, acc, blk + from, self.lut)
        end
    elseif mode == "unpack" then
        unpack(c, 0, w, self.depth, 2 ^ self.depth - 1, self.idx)
        if self.nch == 1 then accLut(self.idx, w, acc, blk, self.lut) else accLutRGB(self.idx, w, acc, blk, self.lut) end
    elseif mode == "lut" then
        accLut(c, w, acc, blk, self.lut)
    elseif mode == "lutrgb" then
        accLutRGB(c, w, acc, blk, self.lut)
    elseif mode == "bytes" then
        accBytes(c, self.rowlen, acc, self.bi)
    else
        mode(c, w, acc, blk)
    end
    self.row_a, self.row_b = self.row_b, self.row_a
    local y = self.y
    self.y = y + 1
    local bh = y % self.k + 1
    if bh == self.k or self.y == self.h then
        local ry = floor(y / self.k)
        local nch, scale = self.nch, self.scale
        flush(acc, self.out + ry * self.pitch, self.pitch, (self.rw - 1) * nch,
              self.k * bh * scale, self.last_w * bh * scale)
        ffi.fill(acc, self.acc_bytes)
    end
end

-- After the last row: the zlib stream must end here, with no data after it.
function Reader:finishStream()
    local inf = self.inflater
    while not inf.ended do
        if inf:hungry() then self:feed() end
        local got, err = inf:pull(self.scratch, 1)
        if got and got > 0 or (not got and err:find("more than", 1, true)) then
            fail("PNG image data is longer than the image")
        end
        if not got then fail(err) end
        -- Room to write and input left, yet nothing done: stuck.
        if not inf.ended and not inf:hungry() then fail("PNG image data is damaged") end
    end
    local ok, err = inf:finish()
    if not ok then fail(err) end
    if not inf:hungry() or self.idat_left > 0 then fail("PNG has data after the end of its image data") end
    if self.in_idat then self:checkCrc("IDAT"); self.in_idat = false end
    -- Any further image data is an error; anything else (IEND) ends it.
    while true do
        local len, ctype = self:chunkHeader()
        if not len or ctype ~= "IDAT" then break end
        if len > 0 then fail("PNG has data after the end of its image data") end
        self:checkCrc("IDAT")
    end
    self.done = true
    self:release(self.out)   -- only the reduced image is kept
end

function Reader:stepInner(max_rows)
    local rows = 0
    local inf, need = self.inflater, self.rowlen + 1
    while rows < max_rows and self.y < self.h do
        if self.fill < need then
            if inf:hungry() then self:feed() end
            local got, err = inf:pull(self.row_a + self.fill, need - self.fill)
            if not got then fail(err) end
            if got == 0 then
                if inf.ended then fail("PNG image data ended early") end
                if not inf:hungry() then fail("PNG image data is damaged (inflate made no progress)") end
            end
            self.fill = self.fill + got
        else
            self:row()
            self.fill = 0
            rows = rows + 1
        end
    end
    if self.y >= self.h then
        self:finishStream()
        return true
    end
    return false
end

function Reader:step(max_rows)
    if self.err then return nil, self.err end
    if self.done then return true end
    max_rows = max(1, floor(tonumber(max_rows) or 1))
    local ok, res = pcall(self.stepInner, self, max_rows)
    if not ok then
        self.err = tostring(res)
        self:close()
        return nil, self.err
    end
    return res
end

function Reader:result()
    if not self.done or self.out == nil then return nil, self.err or "not done" end
    return { ptr = self.out, w = self.rw, h = self.rh, pitch = self.pitch, nch = self.nch, scale = self.k }
end

function Reader:close()
    self:release(nil)
    self.out = nil
    if not self.done and not self.err then self.err = "closed" end
end

local function openInner(r, src, opts)
    if type(src) == "string" then
        local fp = C.fopen(src, "rb")
        if fp == nil then fail("cannot open the page file") end
        r.fp = ffi.gc(fp, C.fclose)
        M._live = M._live + 1
    elseif type(src) == "table" and type(src.bytes) == "string" then
        -- In memory: read straight from the string's bytes, no copy. The
        -- reader holds the string until it is done.
        r.mem = src.bytes
    elseif type(src) == "table" and type(src.read) == "function" then
        r.obj = src
    else
        fail("bad source")
    end
    r.scratch = r:alloc(1024, "uint8_t *")
    if r.mem then
        r.buf = ffi.cast("const uint8_t *", r.mem)
        r.bpos, r.blen = 0, #r.mem
    else
        r.buf = r:alloc(M.READ_CHUNK, "uint8_t *")
        r.bpos, r.blen = 0, 0
    end
    if not r:readSmall(33) then fail("not a PNG (cut off)") end
    local head = ffi.string(r.scratch, 33)
    local info, perr = M.probe(head)
    if not info then fail(perr) end
    if inflate.crc32(0, r.scratch + 12, 17) ~= u32(head, 30) then fail("PNG IHDR chunk is damaged (CRC)") end
    r.info = info
    r.w, r.h, r.ctype, r.bpp = info.w, info.h, info.ctype, info.bpp

    local k = opts.k
    if type(opts.factor) == "function" then k = opts.factor(info) end
    k = tonumber(k)
    if not k or k < 1 or k ~= floor(k) then fail("bad reduction factor") end
    -- int32 block sums (and flush's exact rounding) hold up to k = 181; a
    -- reduction that large is far past any page, so cap it rather than fail.
    if k > 181 then k = 181 end
    r.k = k
    r.nch = (opts.gray or not info.color) and 1 or 3
    r.scale = (r.ctype == 4 or r.ctype == 6) and 255 or 1
    r.rw, r.rh = ceil(r.w / k), ceil(r.h / k)
    r.last_w = r.w - (r.rw - 1) * k
    r.pitch = r.rw * r.nch
    local bytes = r.pitch * r.rh
    if opts.max_bytes and bytes > opts.max_bytes then
        fail(string.format("page too large to decode (%dx%d, %d MB)", r.rw, r.rh, ceil(bytes / 1048576)))
    end
    r.depth = info.depth
    r.rowlen = info.rowlen
    r.row_bytes = r.rowlen + 1

    r.out = r:alloc(bytes, "uint8_t *")
    -- Block sums: int32, which k x k samples of up to 255 x 255 fit while
    -- k <= 181.
    -- Past that, doubles, whose division the 1e-9 in flush can't cover, so
    -- k is capped there too (a 181:1 reduction is far past any page).
    r.acc_bytes = r.pitch * 4
    r.acc = r:alloc(r.acc_bytes, "int32_t *", true)
    local nch, w = r.nch, r.w
    r.blk = r:alloc(w * 4, "int32_t *")
    for x = 0, w - 1 do r.blk[x] = floor(x / k) * nch end
    local ct = r.ctype
    if r.depth < 8 then
        r.ppb = 8 / r.depth
        r.idx = r:alloc(w, "uint8_t *")
        if nch == 1 and k % r.ppb == 0 then
            r.mode, r.packed = "packed", true
            r.nfull = floor(w / r.ppb)
            r.bb = r:alloc(math.max(1, r.nfull) * 4, "int32_t *")
            for i = 0, r.nfull - 1 do r.bb[i] = floor(i * r.ppb / k) end
        else
            r.mode = "unpack"
        end
        if ct == 0 then r:buildLut() end   -- a palette waits for PLTE
    elseif ct == 3 then
        r.mode = nch == 1 and "lut" or "lutrgb"
    elseif ct == 0 then
        r.mode = accG8
    elseif ct == 4 then
        r.mode = accGA
    elseif ct == 2 and nch == 3 then
        r.mode = "bytes"
        r.bi = r:alloc(r.rowlen * 4, "int32_t *")
        for i = 0, r.rowlen - 1 do r.bi[i] = floor(floor(i / 3) / k) * 3 + i % 3 end
    elseif ct == 2 then
        r.mode = accRGBgray
    else
        r.mode = nch == 1 and accRGBAgray or accRGBA
    end
    r.row_a = r:alloc(r.rowlen + 1, "uint8_t *")
    r.row_b = r:alloc(r.rowlen + 1, "uint8_t *", true)   -- the row above the first: zeros
    local inf, ierr = inflate.stream(r.h * (r.rowlen + 1), { zlib = true })
    if not inf then fail(ierr) end
    r.inflater = inf
    M._live = M._live + 1
    r.y, r.fill, r.idat_left = 0, 0, 0
end

function M.open(src, opts)
    opts = type(opts) == "table" and opts or {}
    local ok, err = loadFfi()
    if not ok then return nil, err end
    if not inflate.available then return nil, "zlib unavailable" end
    local r = setmetatable({ held = {} }, Reader)
    local okp, perr = pcall(openInner, r, src, opts)
    if not okp then
        r:close()
        return nil, tostring(perr)
    end
    return r
end

return M
