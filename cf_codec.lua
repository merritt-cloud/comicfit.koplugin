-- Page codec for Comic Fit.
--
--   probe(data)   format, size, colour and decoded channels from the headers
--                 alone. Pure Lua: no ffi and no KOReader, so it runs in
--                 plain Lua 5.1.
--   decodeBytes(fmt, w, h, channels)
--                 what the general path's decoder allocates for one copy of
--                 the page (see Memory).
--   convert(data, settings, bw, bh, grayscale[, opts]) -> { jpeg, ... } | nil, err
--                 one JPEG string per output page, in reading order.
--                 opts.fast_only: never the general path (an oversized JPEG
--                 read back from disk; see cf_job).
--   fast          true when the libjpeg-turbo path can be used.
--   shrinkPng(src, settings, bw, bh, grayscale) -> shrinker | nil, err
--                 a PNG too big to decode whole (added 2026-12-10), read row
--                 by row by cf_png and reduced by whole k x k blocks as it is
--                 read. src is the page file's path (or a reader object, see
--                 cf_png.open). shrinker:step(rows) -> true | false | nil, err
--                 as cf_png's; shrinker:finish() -> { jpeg, ... } | nil, err
--                 runs emit on the reduced image; shrinker:close() frees it
--                 all. shrinker.w, .h, .k, .rw, .rh, .nch, .row_bytes.
--   encodeReduced(page, src_w, src_h, settings, bw, bh) -> { jpeg, ... } | nil, err
--                 emit on an already reduced page { ptr, w, h, pitch, nch,
--                 scale } of a src_w x src_h source: crops map through scale
--                 as the fast path's do.
--   readFile(path, max_bytes) -> string | nil, err
--                 a page file read back whole into one string through one
--                 malloc'd buffer: about twice its size at the peak and
--                 nothing left over, where io's read would leave LuaJIT's
--                 temporary buffer that large.
--
-- Nothing ffi- or KOReader-related is required at the top of this file: the
-- tests and cf_job require it in plain Lua, and every such require happens
-- lazily, inside a pcall, the first time a page is converted.
--
-- Two ways to decode, one way to finish:
--
--   fast path     JPEG in. libjpeg-turbo decodes at 1/2, 1/4 or 1/8 when the
--                 output is small enough (sizing.jpegDenom), straight to gray
--                 when gray is wanted, into one malloc'd buffer.
--   general path  PNG, WebP, and JPEG the fast path can't do (CMYK, 12-bit,
--                 lossless, or no libjpeg-turbo at all). KOReader's
--                 RenderImage decodes at full size into a BlitBuffer, which is
--                 converted to 8-bit gray or RGB24 when it isn't already.
--   emit          crops each output out of the decoded page (no copy: a
--                 pointer and the page's pitch), scales it, and encodes it to
--                 memory with tj3Compress8.
--
-- Scaling is a seam (M._deps.scale). On the device it is MuPDF, through
-- RenderImage:scaleBlitBuffer on a BlitBuffer that only points at the crop.
-- Where KOReader isn't there (the tests) a small area-average scaler in plain
-- LuaJIT stands in. M._deps.render replaces the general path's decoder the
-- same way, and M._deps.no_fast turns the fast path off; both are for tests.
--
-- Memory: at most one decoded page plus one scaled output are held at once;
-- every tj handle, malloc'd buffer and BlitBuffer is freed on every path,
-- errors included. A page is refused (nil, err; the job copies it through
-- unchanged) when one decoded copy would pass MAX_DECODE_BYTES, decided from
-- the headers before anything large is allocated:
--
--   fast path     the one buffer it decodes into: (w / d) x (h / d) x 1 or 3.
--   general path  MuPDF decodes at full size in the source's own channels,
--                 whatever gray setting is asked for (RGB 3, RGBA 4, gray 1,
--                 gray+alpha 2), and RenderImage's mupdf.renderImage then
--                 copies that pixmap into a BlitBuffer while the pixmap is
--                 still held (2 x), before any conversion to gray. So the
--                 check is w x h x channels, never x 1 for gray; the peak is
--                 about twice that.
--
--   shrinkPng     only the reduced image: ceil(w / k) x ceil(h / k) x 1 or 3,
--                 checked against the same budget from the header (cf_png),
--                 plus about 350 KB of read buffer, scanlines and zlib.
--                 Then emit's one scaled output on top, as for any page.
--
-- 24 MB (changed 2026-12-10, was 64 MB): the Kindle Paperwhite 5 has about
-- 137 MB free with KOReader running, and the source page string and the
-- batch it came in are held too. 24 MB is one RGB copy of 8 megapixels
-- (2400 x 3500, larger than any normal comic page), a peak near 48 MB plus
-- the source. A 6900 x 4912 RGB PNG (102 MB a copy, 204 MB at the peak) is
-- refused; malloc on the device either failed or let the kernel kill
-- KOReader.
local sizing = require("cf_sizing")
-- Loads in plain Lua (ffi only on first open); required here because the
-- plugin folder is on package.path only while main.lua loads.
local png_ok, png = pcall(require, "cf_png")
if not png_ok then png = nil end

local M = {}

M.MAX_DECODE_BYTES = 24 * 1024 * 1024

-- Test seams; see the header.
M._deps = {}

local byte, sub = string.byte, string.sub
local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max

local function u16be(s, i) local a, b = byte(s, i, i + 1); return a and b and (a * 256 + b) or nil end
local function u32be(s, i)
    local a, b, c, d = byte(s, i, i + 3)
    return d and (((a * 256 + b) * 256 + c) * 256 + d) or nil
end

------------------------------------------------------------------------
-- probe
------------------------------------------------------------------------

-- JPEG: walk the marker segments to the first SOF. Components: 1 is gray,
-- anything else (YCbCr, CMYK) counts as colour.
local SOF = {}
for _, m in ipairs{ 0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF } do SOF[m] = true end

local function probeJpeg(data)
    local i, n = 3, #data
    while i < n do
        if byte(data, i) ~= 0xFF then return nil end
        local m = byte(data, i + 1)
        while m == 0xFF do i = i + 1; m = byte(data, i + 1) end   -- fill bytes
        if not m then return nil end
        i = i + 2
        if m == 0xD8 or m == 0x01 or (m >= 0xD0 and m <= 0xD7) then
            -- markers with no length
        elseif m == 0xD9 or m == 0xDA then
            return nil   -- end of image or start of scan before any SOF
        else
            local len = u16be(data, i)
            if not len or len < 2 then return nil end
            if SOF[m] then
                local h, w, comps = u16be(data, i + 3), u16be(data, i + 5), byte(data, i + 7)
                if not (h and w and comps) or w == 0 or h == 0 then return nil end
                return "jpeg", w, h, comps ~= 1, comps
            end
            i = i + len
        end
    end
    return nil
end

-- PNG: IHDR is the first chunk. Colour types 0 and 4 are gray; palette (3),
-- RGB (2) and RGBA (6) count as colour. Decoded channels: gray 1, gray+alpha
-- 2, RGB 3, RGBA 4, and 4 for a palette (it may carry transparency, which
-- only a later chunk says).
local PNG_CHANNELS = { [0] = 1, [2] = 3, [3] = 4, [4] = 2, [6] = 4 }
local function probePng(data)
    if sub(data, 13, 16) ~= "IHDR" then return nil end
    local w, h, ctype = u32be(data, 17), u32be(data, 21), byte(data, 26)
    if not (w and h and ctype) or w == 0 or h == 0 then return nil end
    return "png", w, h, not (ctype == 0 or ctype == 4), PNG_CHANNELS[ctype] or 4
end

-- WebP: lossy (VP8), lossless (VP8L) or extended (VP8X). The header does not
-- say whether the pixels are colour, so WebP always reports colour, and 4
-- decoded channels (it may have alpha).
local function probeWebp(data)
    local kind = sub(data, 13, 16)
    local w, h
    if kind == "VP8 " then
        if sub(data, 24, 26) ~= "\157\001\042" then return nil end
        local a, b, c, d = byte(data, 27, 30)
        if not d then return nil end
        w = (a + b * 256) % 16384
        h = (c + d * 256) % 16384
    elseif kind == "VP8L" then
        local sig, a, b, c, d = byte(data, 21, 25)
        if sig ~= 0x2F or not d then return nil end
        w = (a + (b % 64) * 256) + 1
        h = (math.floor(b / 64) + c * 4 + (d % 16) * 1024) + 1
    elseif kind == "VP8X" then
        local a, b, c, e, f, g = byte(data, 25, 30)
        if not g then return nil end
        w = a + b * 256 + c * 65536 + 1
        h = e + f * 256 + g * 65536 + 1
    else
        return nil
    end
    if w == 0 or h == 0 then return nil end
    return "webp", w, h, true, 4
end

-- probe(data) -> format ("jpeg" | "png" | "webp"), width, height, is_color,
-- channels (what a full decode holds per pixel, at most 4)
-- or nil when the data is not a recognisable image or is cut off before its
-- size. Reads headers only; no decode.
function M.probe(data)
    if type(data) ~= "string" or #data < 12 then return nil end
    if sub(data, 1, 3) == "\255\216\255" then
        return probeJpeg(data)
    elseif sub(data, 1, 8) == "\137PNG\r\n\026\n" then
        return probePng(data)
    elseif sub(data, 1, 4) == "RIFF" and sub(data, 9, 12) == "WEBP" then
        return probeWebp(data)
    end
    return nil
end

-- Bytes of one full-size decoded copy in the general path (see Memory).
-- A JPEG decodes to gray (1 component) or RGB; CMYK (4) is kept as 4.
function M.decodeBytes(fmt, w, h, channels)
    local n = tonumber(channels) or 4
    if fmt == "jpeg" then n = (n == 1) and 1 or (n == 4 and 4 or 3) end
    n = max(1, min(4, n))
    return w * h * n
end

-- nil, err when the general path must not decode this page.
local function tooLarge(fmt, w, h, channels)
    local bytes = M.decodeBytes(fmt, w, h, channels)
    if bytes > M.MAX_DECODE_BYTES then
        return string.format("page too large to decode (%dx%d, %d MB)", w, h, ceil(bytes / 1048576))
    end
    return nil
end

------------------------------------------------------------------------
-- libjpeg-turbo, loaded on first use
------------------------------------------------------------------------

-- The tj3 constants are part of libjpeg-turbo's ABI (turbojpeg.h, 3.x), so
-- they are kept here rather than read from whichever header declared them.
local K = {
    TJINIT_COMPRESS = 0, TJINIT_DECOMPRESS = 1,
    TJSAMP_420 = 2, TJSAMP_GRAY = 3,
    TJPF_RGB = 0, TJPF_BGR = 1, TJPF_GRAY = 6,
    TJPARAM_QUALITY = 3, TJPARAM_SUBSAMP = 4, TJPARAM_JPEGWIDTH = 5, TJPARAM_JPEGHEIGHT = 6,
    TJPARAM_PRECISION = 7, TJPARAM_COLORSPACE = 8,
    TJCS_CMYK = 3, TJCS_YCCK = 4,
}
M._K = K

-- Declarations for when KOReader's ffi/turbojpeg_h isn't there (the tests).
-- One pcall each: a declaration that already exists raises, harmlessly.
local FALLBACK_CDEFS = {
    "typedef void *tjhandle;",
    "tjhandle tj3Init(int initType);",
    "tjhandle tj3InitVersion(int initType, int version);",
    "int tj3Set(tjhandle handle, int param, int value);",
    "int tj3Get(tjhandle handle, int param);",
    "char *tj3GetErrorStr(tjhandle handle);",
    "int tj3Compress8(tjhandle handle, const unsigned char *srcBuf, int width, int pitch, int height,"
        .. " int pixelFormat, unsigned char **jpegBuf, size_t *jpegSize);",
    "int tj3DecompressHeader(tjhandle handle, const unsigned char *jpegBuf, size_t jpegSize);",
    "int tj3Decompress8(tjhandle handle, const unsigned char *jpegBuf, size_t jpegSize,"
        .. " unsigned char *dstBuf, int pitch, int pixelFormat);",
    "void tj3Destroy(tjhandle handle);",
    "void tj3Free(void *buffer);",
}

local turbo         -- { ffi, lib, init, C } once loaded
local turbo_error   -- why it would not load, once tried

local function loadTurbo()
    if turbo then return turbo end
    if turbo_error then return nil, turbo_error end
    local ok, res = pcall(function()
        local ok_ffi, ffi = pcall(require, "ffi")
        if not ok_ffi then error("no ffi", 0) end
        -- KOReader's declarations first; ours only when they aren't there.
        if not pcall(require, "ffi/turbojpeg_h") then
            for _, decl in ipairs(FALLBACK_CDEFS) do pcall(ffi.cdef, decl) end
        end
        -- Not declared by KOReader's headers: the libjpeg-turbo scaling factor.
        pcall(ffi.cdef, "typedef struct { int num; int denom; } tjscalingfactor;")
        pcall(ffi.cdef, "int tj3SetScalingFactor(tjhandle handle, tjscalingfactor scalingFactor);")
        pcall(ffi.cdef, "void *malloc(size_t size);")
        pcall(ffi.cdef, "void free(void *ptr);")

        local lib
        -- KOReader's loader knows each device's library names (as ffi/jpeg.lua).
        pcall(require, "ffi/loadlib")
        if ffi.loadlib then
            local okl, l = pcall(ffi.loadlib, "turbojpeg", "0.5.0", "turbojpeg", "0.4.0", "turbojpeg", "0.3.0", "turbojpeg")
            if okl and l then lib = l end
        end
        if not lib then
            local last
            for _, name in ipairs({ "turbojpeg", "libturbojpeg.so.0", "libturbojpeg.so", "libturbojpeg.dylib" }) do
                local okl, l = pcall(ffi.load, name)
                if okl then lib = l; break end
                last = l
            end
            if not lib then error("libturbojpeg will not load: " .. tostring(last), 0) end
        end

        local function has(name) return (pcall(function() return lib[name] end)) end
        for _, name in ipairs({ "tj3DecompressHeader", "tj3Get", "tj3Set", "tj3Decompress8",
                                "tj3Compress8", "tj3Free", "tj3Destroy", "tj3GetErrorStr",
                                "tj3SetScalingFactor" }) do
            if not has(name) then error("libturbojpeg lacks " .. name, 0) end
        end
        local init
        if has("tj3Init") then
            init = lib.tj3Init
        elseif has("tj3InitVersion") then
            -- libjpeg-turbo >= 3.2 makes tj3Init a macro (as ffi/jpeg.lua handles it).
            local okv, v = pcall(function() return lib.TURBOJPEG_VERSION_NUMBER end)
            local version = okv and tonumber(v) or 3002000
            init = function(t) return lib.tj3InitVersion(t, version) end
        else
            error("libturbojpeg lacks tj3Init", 0)
        end
        return { ffi = ffi, lib = lib, init = init, C = ffi.C }
    end)
    if ok then
        turbo = res
        return turbo
    end
    turbo_error = tostring(res)
    return nil, turbo_error
end

-- For tests: the loaded library table ({ ffi, lib, init, C }) or nil, err.
M._turbo = function() return loadTurbo() end

-- `fast` is worked out on first read, so requiring this module loads nothing.
setmetatable(M, { __index = function(_, k)
    if k == "fast" then
        return (loadTurbo()) ~= nil and not M._deps.no_fast
    end
end })

-- Why the fast path is off, or nil.
function M.fastError()
    local _, err = loadTurbo()
    return err
end

local function tjError(t, handle, what)
    local msg = handle ~= nil and t.lib.tj3GetErrorStr(handle)
    return what .. ": " .. ((msg ~= nil and msg) and t.ffi.string(msg) or "unknown error")
end

------------------------------------------------------------------------
-- The scale seam
------------------------------------------------------------------------

-- scale(ptr, w, h, pitch, nch, out_w, out_h)
--   -> out_ptr, out_pitch, out_w, out_h, release (a function, or nil)
-- ptr points at the crop's first pixel inside a larger page; pitch is the
-- page's. Never called for a crop already at the output size.

-- Area average, plain LuaJIT. Downscaling only, which is all emit asks for.
-- The stand-in where KOReader's MuPDF scaler isn't there.
function M._boxScale(ptr, w, h, pitch, nch, ow, oh)
    local t = assert(loadTurbo())
    local ffi, C = t.ffi, t.C
    local opitch = ow * nch
    local out = ffi.cast("unsigned char *", C.malloc(opitch * oh))
    if out == nil then error("out of memory scaling a page", 0) end
    local src = ffi.cast("const unsigned char *", ptr)
    local x0s, x1s = {}, {}
    for ox = 0, ow - 1 do
        local a = floor(ox * w / ow)
        x0s[ox] = a
        x1s[ox] = max(a + 1, floor((ox + 1) * w / ow))
    end
    for oy = 0, oh - 1 do
        local y0 = floor(oy * h / oh)
        local y1 = max(y0 + 1, floor((oy + 1) * h / oh))
        local orow = oy * opitch
        for ox = 0, ow - 1 do
            local x0, x1 = x0s[ox], x1s[ox]
            local n = (x1 - x0) * (y1 - y0)
            for c = 0, nch - 1 do
                local sum = 0
                for y = y0, y1 - 1 do
                    local row = y * pitch + c
                    for x = x0, x1 - 1 do sum = sum + src[row + x * nch] end
                end
                out[orow + ox * nch + c] = floor(sum / n + 0.5)
            end
        end
    end
    return out, opitch, ow, oh, function() C.free(out) end
end

-- MuPDF through RenderImage, on a BlitBuffer that only points into the
-- page (BB.new with a data pointer never owns or frees it).
local function blitScale(ptr, w, h, pitch, nch, ow, oh)
    local BB = require("ffi/blitbuffer")
    local RenderImage = require("ui/renderimage")
    local bbtype = nch == 1 and BB.TYPE_BB8 or BB.TYPE_BBRGB24
    local view = BB.new(w, h, bbtype, ptr, pitch)
    local scaled = RenderImage:scaleBlitBuffer(view, ow, oh, false)
    if scaled == view then return ptr, pitch, w, h, nil end
    local function release() scaled:free() end
    if scaled:getType() ~= bbtype then
        release()
        error("scaled page came back as buffer type " .. tostring(scaled:getType()), 0)
    end
    return scaled.data, scaled.stride, scaled:getWidth(), scaled:getHeight(), release
end

local default_scale
local function scaler()
    if M._deps.scale then return M._deps.scale end
    if default_scale == nil then
        local ok = pcall(require, "ui/renderimage") and pcall(require, "ffi/blitbuffer")
        default_scale = ok and blitScale or M._boxScale
    end
    return default_scale
end

------------------------------------------------------------------------
-- emit: crop, scale, encode
------------------------------------------------------------------------

-- A decoded page: ptr (unsigned char *), w, h, pitch (bytes), nch (1 or 3),
-- pf (tj pixel format), scale (decoded size = source size / scale).
-- Returns the list of JPEG strings, or raises.
local function emit(t, page, outs, quality)
    local ffi, lib = t.ffi, t.lib
    local scale = scaler()
    local ch = t.init(K.TJINIT_COMPRESS)
    if ch == nil then error("tj3Init(compress) failed", 0) end
    local results = {}
    local ok, err = pcall(function()
        lib.tj3Set(ch, K.TJPARAM_QUALITY, quality)
        lib.tj3Set(ch, K.TJPARAM_SUBSAMP, page.nch == 1 and K.TJSAMP_GRAY or K.TJSAMP_420)
        local d = page.scale
        for i, p in ipairs(outs) do
            -- The source crop in decoded pixels. Rounding outward keeps it
            -- at least ceil(size / d), which jpegDenom checked against the
            -- output, so nothing is ever scaled up.
            local x0, y0 = floor(p.x / d), floor(p.y / d)
            local x1 = min(page.w, ceil((p.x + p.w) / d))
            local y1 = min(page.h, ceil((p.y + p.h) / d))
            local cw, chh = max(1, x1 - x0), max(1, y1 - y0)
            local ow, oh = min(p.out_w, cw), min(p.out_h, chh)
            local cptr = ffi.cast("unsigned char *", page.ptr) + y0 * page.pitch + x0 * page.nch
            local sptr, spitch, sw, sh, release = cptr, page.pitch, cw, chh, nil
            if cw ~= ow or chh ~= oh then
                sptr, spitch, sw, sh, release = scale(cptr, cw, chh, page.pitch, page.nch, ow, oh)
            end
            local out = ffi.new("unsigned char *[1]")
            local size = ffi.new("size_t[1]")
            local rc = lib.tj3Compress8(ch, ffi.cast("const unsigned char *", sptr), sw, spitch, sh,
                                        page.pf, out, size)
            local s, cerr
            if rc ~= 0 then
                cerr = tjError(t, ch, "tj3Compress8")
            else
                s = ffi.string(out[0], tonumber(size[0]))
            end
            lib.tj3Free(out[0])   -- NULL-safe
            if release then release() end
            if not s then error(cerr, 0) end
            results[i] = s
        end
    end)
    lib.tj3Destroy(ch)
    if not ok then error(err, 0) end
    return results
end

------------------------------------------------------------------------
-- The fast path: libjpeg-turbo decode, scaled, to gray or RGB
------------------------------------------------------------------------

-- Returns page (see emit) or nil, err. The caller frees page.ptr with
-- page.release().
local function fastDecode(t, data, w, h, outs, gray)
    local ffi, lib, C = t.ffi, t.lib, t.C
    local dh = t.init(K.TJINIT_DECOMPRESS)
    if dh == nil then return nil, "tj3Init(decompress) failed" end
    local buf
    local ok, res = pcall(function()
        local src = ffi.cast("const unsigned char *", data)
        if lib.tj3DecompressHeader(dh, src, #data) < 0 then error(tjError(t, dh, "tj3DecompressHeader"), 0) end
        local jw, jh = lib.tj3Get(dh, K.TJPARAM_JPEGWIDTH), lib.tj3Get(dh, K.TJPARAM_JPEGHEIGHT)
        if jw ~= w or jh ~= h then error(string.format("header says %dx%d, frame %dx%d", jw, jh, w, h), 0) end
        local cs = lib.tj3Get(dh, K.TJPARAM_COLORSPACE)
        if cs == K.TJCS_CMYK or cs == K.TJCS_YCCK then error("CMYK JPEG", 0) end
        local prec = lib.tj3Get(dh, K.TJPARAM_PRECISION)
        if prec ~= 8 and prec > 0 then error(prec .. "-bit JPEG", 0) end

        -- The smallest reduction that every output allows.
        local d = 8
        for _, p in ipairs(outs) do d = min(d, sizing.jpegDenom(p.w, p.h, p.out_w, p.out_h)) end
        if d > 1 then
            local sf = ffi.new("tjscalingfactor")
            sf.num, sf.denom = 1, d
            if lib.tj3SetScalingFactor(dh, sf) < 0 then error(tjError(t, dh, "tj3SetScalingFactor 1/" .. d), 0) end
        end
        local sw, sh = ceil(w / d), ceil(h / d)   -- TJSCALED
        local nch = gray and 1 or 3
        local pitch = sw * nch
        if pitch * sh > M.MAX_DECODE_BYTES then
            error(string.format("page too large to decode (%dx%d)", sw, sh), 0)
        end
        buf = C.malloc(pitch * sh)
        if buf == nil then error("out of memory decoding a page", 0) end
        local pf = gray and K.TJPF_GRAY or K.TJPF_RGB
        if lib.tj3Decompress8(dh, src, #data, ffi.cast("unsigned char *", buf), pitch, pf) < 0 then
            error(tjError(t, dh, "tj3Decompress8"), 0)
        end
        return { ptr = buf, w = sw, h = sh, pitch = pitch, nch = nch, pf = pf, scale = d }
    end)
    lib.tj3Destroy(dh)
    if not ok then
        if buf ~= nil then C.free(buf) end
        return nil, res
    end
    local freed = false
    res.release = function()
        if not freed then freed = true; C.free(buf) end
    end
    return res
end

------------------------------------------------------------------------
-- The general path: KOReader's RenderImage
------------------------------------------------------------------------

-- render(data, gray) -> page (see emit, with release) | nil, err
local function koreaderRender(data, gray)
    local okr, RenderImage = pcall(require, "ui/renderimage")
    local okb, BB = pcall(require, "ffi/blitbuffer")
    if not (okr and okb) then return nil, "no decoder (KOReader's RenderImage is not there)" end
    local img = RenderImage:renderImageData(data, #data, false)
    if not img then return nil, "RenderImage could not decode the page" end
    local target = gray and BB.TYPE_BB8 or BB.TYPE_BBRGB24
    local ok, err = pcall(function()
        if img:getType() ~= target then
            local conv = BB.new(img:getWidth(), img:getHeight(), target)
            local okc, cerr = pcall(conv.blitFrom, conv, img, 0, 0, 0, 0, img:getWidth(), img:getHeight())
            img:free()
            img = conv
            if not okc then error(cerr, 0) end
        end
    end)
    if not ok then
        img:free()
        return nil, tostring(err)
    end
    local pf = K.TJPF_GRAY
    if not gray then
        -- On devices where MuPDF hands out BGR (Kobo), say so to the encoder.
        local okm, Mupdf = pcall(require, "ffi/mupdf")
        pf = (okm and Mupdf.bgr) and K.TJPF_BGR or K.TJPF_RGB
    end
    return { ptr = img.data, w = img:getWidth(), h = img:getHeight(), pitch = img.stride,
             nch = gray and 1 or 3, pf = pf, scale = 1, release = function() img:free() end }
end

------------------------------------------------------------------------
-- convert
------------------------------------------------------------------------

local function qualityOf(settings)
    local quality = tonumber(settings.quality) or sizing.DEFAULTS.quality
    return max(1, min(100, floor(quality)))
end

local function convertPixels(t, data, fmt, w, h, is_color, channels, outs, quality, grayscale, fast_only)
    -- A gray source stays gray: decoding it to RGB would only triple the work.
    local gray = grayscale or not is_color
    local page, err
    if fmt == "jpeg" and not M._deps.no_fast then
        page, err = fastDecode(t, data, w, h, outs, gray)
    end
    if not page and fast_only then
        return nil, err or "the fast path can't take this page"
    end
    if not page then
        -- MuPDF decodes in the source's channels, gray wanted or not.
        local big = tooLarge(fmt, w, h, channels)
        if big then return nil, err or big end
        local render = M._deps.render or koreaderRender
        local gerr
        page, gerr = render(data, gray)
        if not page then return nil, err or gerr end
    end
    local ok, res = pcall(emit, t, page, outs, quality)
    page.release()
    if not ok then return nil, tostring(res) end
    return res
end

-- convert(data, settings, bw, bh, grayscale) -> { jpeg_string, ... } | nil, err
--   settings: cf_settings.effective's table (split, direction, quality).
--   bw, bh: the portrait box from sizing.box.
--   grayscale: output gray pages.
-- One string per output, in sizing.outputs' order (a split wide page gives
-- two, in reading order). { data } itself when sizing.canCopy says the page
-- can be kept. nil, err for anything it can't decode; never raises for bad
-- image data.
function M.convert(data, settings, bw, bh, grayscale, opts)
    if type(data) ~= "string" then return nil, "no data" end
    local fast_only = type(opts) == "table" and opts.fast_only and true or false
    local fmt, w, h, is_color, channels = M.probe(data)
    if not fmt then return nil, "not an image it can read" end
    settings = type(settings) == "table" and settings or {}
    if type(bw) ~= "number" or type(bh) ~= "number" or bw < 1 or bh < 1 then return nil, "bad box" end
    local outs = sizing.outputs(w, h, settings, bw, bh)
    if sizing.canCopy(fmt, is_color, outs, w, h, grayscale) then return { data } end
    -- Only a JPEG can take the fast path; anything else is refused here,
    -- from its header, before the encoder is even loaded.
    if fmt ~= "jpeg" then
        if fast_only then return nil, "only a JPEG can take the fast path" end
        local big = tooLarge(fmt, w, h, channels)
        if big then return nil, big end
    end
    if fast_only and M._deps.no_fast then return nil, "the fast path is off" end

    local t, terr = loadTurbo()
    if not t then return nil, "no encoder: " .. tostring(terr) end
    local quality = qualityOf(settings)
    local ok, res, err = pcall(convertPixels, t, data, fmt, w, h, is_color, channels, outs, quality,
                               grayscale and true or false, fast_only)
    if not ok then return nil, tostring(res) end
    return res, err
end

------------------------------------------------------------------------
-- Big PNGs, reduced while they are read (cf_png)
------------------------------------------------------------------------

function M.encodeReduced(page, src_w, src_h, settings, bw, bh)
    if type(page) ~= "table" or page.ptr == nil then return nil, "no page" end
    settings = type(settings) == "table" and settings or {}
    if type(bw) ~= "number" or type(bh) ~= "number" or bw < 1 or bh < 1 then return nil, "bad box" end
    local k = page.scale
    if page.w ~= ceil(src_w / k) or page.h ~= ceil(src_h / k) or (page.nch ~= 1 and page.nch ~= 3) then
        return nil, "reduced page does not match its source"
    end
    local t, terr = loadTurbo()
    if not t then return nil, "no encoder: " .. tostring(terr) end
    local outs = sizing.outputs(src_w, src_h, settings, bw, bh)
    local view = { ptr = page.ptr, w = page.w, h = page.h, pitch = page.pitch, nch = page.nch,
                   pf = page.nch == 1 and K.TJPF_GRAY or K.TJPF_RGB, scale = k }
    local ok, res = pcall(emit, t, view, outs, qualityOf(settings))
    if not ok then return nil, tostring(res) end
    return res
end

local Shrinker = {}
Shrinker.__index = Shrinker

function Shrinker:step(rows)
    return self.reader:step(rows)
end

function Shrinker:finish()
    local page, err = self.reader:result()
    if not page then self:close(); return nil, err end
    local outs, eerr = M.encodeReduced(page, self.w, self.h, self.settings, self.bw, self.bh)
    self:close()
    return outs, eerr
end

function Shrinker:close()
    self.reader:close()
end

function M.shrinkPng(src, settings, bw, bh, grayscale)
    if not png then return nil, "no PNG reader" end
    settings = type(settings) == "table" and settings or {}
    if type(bw) ~= "number" or type(bh) ~= "number" or bw < 1 or bh < 1 then return nil, "bad box" end
    -- No encoder, no point reading the page.
    local t, terr = loadTurbo()
    if not t then return nil, "no encoder: " .. tostring(terr) end
    local reader, err = png.open(src, {
        gray = grayscale and true or false,
        max_bytes = M.MAX_DECODE_BYTES,
        factor = function(info)
            return sizing.boxFactor(sizing.outputs(info.w, info.h, settings, bw, bh))
        end,
    })
    if not reader then return nil, err end
    return setmetatable({ reader = reader, settings = settings, bw = bw, bh = bh,
                          w = reader.w, h = reader.h, k = reader.k, rw = reader.rw, rh = reader.rh,
                          nch = reader.nch, row_bytes = reader.row_bytes }, Shrinker)
end

function M.readFile(path, max_bytes)
    local f, oerr = io.open(path, "rb")
    if not f then return nil, tostring(oerr) end
    local size = f:seek("end")
    f:seek("set", 0)
    if not size or (max_bytes and size > max_bytes) then
        f:close()
        return nil, "file too large to read back"
    end
    local okf, ffi = pcall(require, "ffi")
    if not okf then
        local data = f:read(size)
        f:close()
        return data
    end
    pcall(ffi.cdef, "void *malloc(size_t size);")
    pcall(ffi.cdef, "void free(void *ptr);")
    local raw = ffi.C.malloc(math.max(size, 1))
    if raw == nil then f:close(); return nil, "out of memory reading a page back" end
    local buf = ffi.cast("unsigned char *", raw)
    local off = 0
    while off < size do
        local piece = f:read(math.min(1048576, size - off))
        if not piece or #piece == 0 then break end
        ffi.copy(buf + off, piece, #piece)
        off = off + #piece
    end
    f:close()
    local data = off == size and ffi.string(buf, size) or nil
    ffi.C.free(raw)
    if not data then return nil, "page file cut off" end
    return data
end

return M
