-- Inflate for Comic Fit, through the zlib KOReader already loads.
-- ffi/zlib.lua only handles zlib-wrapped data; zip entries are raw deflate,
-- so this calls inflateInit2 with a negative window directly.
--
-- Two ways in:
--
--   raw(data, usize) -> string | nil, err
--       one call, the whole entry in and out (pages up to cf_job.MAX_ENTRY;
--       at most MAX_RAW bytes out).
--   stream(usize[, opts]) -> inflater | nil, err
--       chunked, for data too large to hold. opts.zlib = true reads a
--       zlib-wrapped stream (a PNG's IDAT data) instead of raw deflate, and
--       zlib checks its Adler-32 at the end (added 2026-12-10). Push mode,
--       for cf_job's oversized entries:
--         inflater:feed(data, sink) -> true | nil, err
--             inflates `data` (the next piece of the stream, any length, cut
--             anywhere) and calls sink(piece) for each piece of output, at
--             most OUT_CHUNK bytes each. sink returns true, or nil, err to
--             stop (feed then returns nil, err).
--       Pull mode, for cf_png (no Lua strings, the caller bounds the work):
--         inflater:give(ptr, len)   the next piece of input, by pointer; it
--             must stay valid until hungry() is true again. Only when hungry.
--         inflater:pull(dst, n) -> produced | nil, err
--             inflates into dst, at most n bytes; 0 when it needs input or the
--             stream has ended (inflater.ended).
--         inflater:hungry()   true when all input given has been taken.
--       Either mode:
--         inflater:finish() -> true | nil, err
--             the stream must have ended, with exactly usize bytes out.
--         inflater:close()   frees zlib's state; safe to call twice. Also
--             done by the garbage collector if the caller forgets.
--       Memory: zlib's state (about 40 KB with its 32 KB window), plus one
--       OUT_CHUNK output buffer in push mode, whatever the data's size.
--   crc32(crc, ptr, len) -> number   zlib's CRC-32 (PNG chunk checks).
--
-- Under plain Lua (no ffi) or with no zlib to load, the module still loads:
-- `available` is false and `raw` and `stream` return nil, err.

local M = { available = false }

M.OUT_CHUNK = 256 * 1024
-- The most bytes raw() will inflate (added 2026-12-10). usize comes from the
-- zip's own directory, so a crafted file can claim any size; raw() refuses
-- one over this before it allocates anything. 16 MB is cf_job.MAX_INFLATE,
-- which routes larger deflated entries to the streamed path first, so this
-- only ever stops a caller that skipped that. Page data barely deflates
-- (JPEG and PNG are compressed already), so a page in memory, at most
-- cf_job.MAX_ENTRY = 8 MB compressed, inflates to about the same.
M.MAX_RAW = 16 * 1024 * 1024

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    M.load_error = "no ffi"
    function M.raw()
        return nil, "no ffi"
    end
    function M.stream()
        return nil, "no ffi"
    end
    return M
end

-- A struct or function may already be declared by KOReader's own zlib
-- bindings; redeclaring raises, which is harmless here.
local function cdef(decl)
    pcall(ffi.cdef, decl)
end

cdef([[
typedef struct z_stream_s {
    const unsigned char *next_in;
    unsigned int avail_in;
    unsigned long total_in;
    unsigned char *next_out;
    unsigned int avail_out;
    unsigned long total_out;
    const char *msg;
    void *state;
    void *zalloc;
    void *zfree;
    void *opaque;
    int data_type;
    unsigned long adler;
    unsigned long reserved;
} z_stream;
]])
cdef("const char *zlibVersion(void);")
cdef("int inflateInit2_(z_stream *strm, int windowBits, const char *version, int stream_size);")
cdef("int inflate(z_stream *strm, int flush);")
cdef("int inflateEnd(z_stream *strm);")
cdef("unsigned long crc32(unsigned long crc, const unsigned char *buf, unsigned int len);")

local function loadZlib()
    -- KOReader's loader knows where it keeps libz on each device.
    pcall(require, "ffi/loadlib")
    if ffi.loadlib then
        local ok, lib = pcall(ffi.loadlib, "z", 1)
        if ok and lib then return lib end
    end
    local last
    for _, name in ipairs({ "z", "libz.so.1", "libz.so", "libz.dylib", "zlib1" }) do
        local ok, lib = pcall(ffi.load, name)
        if ok then return lib end
        last = lib
    end
    return nil, tostring(last)
end

local zlib, load_err = loadZlib()
if not zlib then
    M.load_error = load_err
    function M.raw()
        return nil, "zlib unavailable"
    end
    function M.stream()
        return nil, "zlib unavailable"
    end
    return M
end

M.available = true

local Z_NO_FLUSH = 0
local Z_FINISH = 4
local Z_OK = 0
local Z_STREAM_END = 1
local Z_BUF_ERROR = -5

-- data: raw deflate bytes; usize: the exact size they inflate to.
-- Returns the inflated string, or nil, err.
function M.raw(data, usize)
    if type(data) ~= "string" or type(usize) ~= "number" or usize < 0 then
        return nil, "bad arguments"
    end
    if usize > M.MAX_RAW then
        return nil, "too large to inflate in memory: " .. usize .. " bytes"
    end
    local strm = ffi.new("z_stream")
    local rc = zlib.inflateInit2_(strm, -15, zlib.zlibVersion(), ffi.sizeof(strm))
    if rc ~= 0 then
        return nil, "inflateInit2 failed: " .. rc
    end
    -- A zero-length output buffer makes zlib report a buffer error even for an
    -- empty stream, so always offer at least one byte.
    local out = ffi.new("unsigned char[?]", math.max(usize, 1))
    strm.next_in = data
    strm.avail_in = #data
    strm.next_out = out
    strm.avail_out = math.max(usize, 1)
    rc = zlib.inflate(strm, Z_FINISH)
    local produced = tonumber(strm.total_out)
    local msg = strm.msg ~= nil and ffi.string(strm.msg) or nil
    zlib.inflateEnd(strm)
    if rc ~= Z_STREAM_END then
        return nil, "inflate failed: " .. rc .. (msg and (" (" .. msg .. ")") or "")
    end
    if produced ~= usize then
        return nil, "inflated " .. produced .. " bytes, expected " .. usize
    end
    return ffi.string(out, produced)
end

------------------------------------------------------------------------
-- Chunked
------------------------------------------------------------------------

local Inflater = {}
Inflater.__index = Inflater

local function endStream(strm)
    zlib.inflateEnd(strm)
end

function M.stream(usize, opts)
    if type(usize) ~= "number" or usize < 0 then return nil, "bad arguments" end
    local wrapped = type(opts) == "table" and opts.zlib and true or false
    local strm = ffi.new("z_stream")
    local rc = zlib.inflateInit2_(strm, wrapped and 15 or -15, zlib.zlibVersion(), ffi.sizeof(strm))
    if rc ~= 0 then
        return nil, "inflateInit2 failed: " .. rc
    end
    -- The collector ends the stream if the owner drops it without close().
    strm = ffi.gc(strm, endStream)
    return setmetatable({
        strm = strm,
        usize = usize,
        total = 0,
        ended = false,
    }, Inflater)
end

function M.crc32(crc, ptr, len)
    return tonumber(zlib.crc32(crc, ptr, len))
end

function Inflater:feed(data, sink)
    if not self.strm then return nil, "inflater closed" end
    if type(data) ~= "string" then return nil, "bad arguments" end
    if self.err then return nil, self.err end
    if #data == 0 then return true end
    if self.ended then
        self.err = "data after the end of the stream"
        return nil, self.err
    end
    -- The push mode's output buffer, made on first use.
    if not self.out then self.out = ffi.new("unsigned char[?]", M.OUT_CHUNK) end
    local strm, out, n = self.strm, self.out, M.OUT_CHUNK
    -- next_in points into `data`, which stays alive for this whole call.
    strm.next_in = data
    strm.avail_in = #data
    while true do
        strm.next_out = out
        strm.avail_out = n
        local in_before = strm.avail_in
        local rc = zlib.inflate(strm, Z_NO_FLUSH)
        local produced = n - strm.avail_out
        if rc ~= Z_OK and rc ~= Z_STREAM_END and rc ~= Z_BUF_ERROR then
            local msg = strm.msg ~= nil and ffi.string(strm.msg) or nil
            self.err = "inflate failed: " .. rc .. (msg and (" (" .. msg .. ")") or "")
            break
        end
        if produced > 0 then
            self.total = self.total + produced
            if self.total > self.usize then
                self.err = "inflated more than " .. self.usize .. " bytes"
                break
            end
            local ok, serr = sink(ffi.string(out, produced))
            if not ok then
                self.err = tostring(serr or "sink failed")
                break
            end
        end
        if rc == Z_STREAM_END then
            self.ended = true
            if strm.avail_in > 0 then self.err = "data after the end of the stream" end
            break
        end
        -- All input taken and room left over: zlib has nothing more to give
        -- until the next piece. (A full buffer may hide more output.)
        if strm.avail_in == 0 and strm.avail_out > 0 then break end
        if produced == 0 then
            -- Nothing out: done if all input is taken; stuck (and never to
            -- loop forever) if none was; otherwise go on.
            if strm.avail_in == 0 then break end
            if strm.avail_in == in_before then
                self.err = "inflate made no progress"
                break
            end
        end
    end
    strm.next_in = nil
    strm.avail_in = 0
    if self.err then return nil, self.err end
    return true
end

function Inflater:hungry()
    return self.strm == nil or self.strm.avail_in == 0
end

function Inflater:give(ptr, len)
    if not self.strm then return nil, "inflater closed" end
    if self.strm.avail_in ~= 0 then return nil, "input given before the last was taken" end
    self.strm.next_in = ptr
    self.strm.avail_in = len
    return true
end

function Inflater:pull(dst, n)
    if not self.strm then return nil, "inflater closed" end
    if self.err then return nil, self.err end
    if self.ended or n <= 0 then return 0 end
    local strm = self.strm
    strm.next_out = dst
    strm.avail_out = n
    local rc = zlib.inflate(strm, Z_NO_FLUSH)
    local produced = n - strm.avail_out
    strm.next_out = nil
    strm.avail_out = 0
    if rc == Z_STREAM_END then
        self.ended = true
    elseif rc ~= Z_OK and rc ~= Z_BUF_ERROR then
        local msg = strm.msg ~= nil and ffi.string(strm.msg) or nil
        self.err = "inflate failed: " .. rc .. (msg and (" (" .. msg .. ")") or "")
        return nil, self.err
    end
    self.total = self.total + produced
    if self.total > self.usize then
        self.err = "inflated more than " .. self.usize .. " bytes"
        return nil, self.err
    end
    if strm.avail_in == 0 then strm.next_in = nil end
    return produced
end

function Inflater:finish()
    if self.err then return nil, self.err end
    if not self.ended then return nil, "inflate failed: the stream was cut off" end
    if self.total ~= self.usize then
        return nil, "inflated " .. self.total .. " bytes, expected " .. self.usize
    end
    return true
end

function Inflater:close()
    local strm = self.strm
    if not strm then return end
    self.strm, self.out = nil, nil
    ffi.gc(strm, nil)
    zlib.inflateEnd(strm)
end

return M
