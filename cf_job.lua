-- The Comic Fit job runner: from the zip's index to a packed CBZ at
-- ctx.dest_path, in slices on KOReader's main loop.
--
-- Each step does one thing (one range request, one entry converted, or the
-- pack) and then schedules the next, so the interface stays live. Only one
-- batch of the original is held in memory at a time. Nothing ever sleeps: a
-- retry wait is the same request scheduled again `delay` seconds later, and
-- cancel, suspend and offline end a job at once while it waits.
--
-- Oversized entries (changed 2026-12-10, after a device run died on a 40 MB
-- PNG page): an entry over MAX_ENTRY compressed bytes is never held in
-- memory. It is fetched in pieces of at most MAX_BATCH bytes, one range
-- request per step, each with the same retry policy as a batch. The first
-- piece also carries the local header, which says where the data starts.
-- Each piece goes straight to <page>.tmp in the work folder (inflated on the
-- way through a chunked inflater when the entry is deflated), and the file is
-- renamed to its page name when the last piece is in. A retried piece is
-- appended only once it arrives whole, and the first piece always rewrites
-- the .tmp from empty, so a .tmp left by a cancelled or killed run is never
-- taken for a page: only the state file's done list says a page is
-- finished, and it is written last. An oversized ComicInfo.xml is not
-- fetched at all; one is written instead.
--
-- Then the streamed page is converted where that is safe (changed
-- 2026-12-10), sniffed from its first bytes (fs.head):
--   - a PNG is read back row by row by deps.shrink (cf_codec.shrinkPng, on
--     cf_png), one slice a step (runShrink: SHRINK_SLICE_BYTES of image data
--     at first, then as many rows as fill about SHRINK_SLICE_SECONDS),
--     reduced by whole blocks as it goes, then encoded in one more step;
--   - a JPEG up to MAX_BIG_JPEG is read back whole (deps.readBig) and given
--     to convert with fast_only: libjpeg-turbo decodes it at a reduced size,
--     and it never goes to MuPDF;
--   - anything else, or any failure or refusal, keeps the streamed file:
--     the page is copied through unchanged and counted, as before.
-- Converted outputs get processPage's names and the streamed original is
-- removed once the page is recorded. Cancel, suspend and offline stop the
-- job between slices and close the reader. A page is marked done only after
-- all this; until then a restart finds the streamed file (its page name,
-- exactly the entry's size, so whole: it is renamed only once complete)
-- and converts it again without fetching it, and any outputs or .tmp files
-- a killed run left are rewritten or never packed.
--
-- PNG pages of a normal batch (changed 2026-12-10, after a device run copied
-- 197 of 208 ordinary 4-bit palette pages through: MuPDF would have needed
-- 65 MB for each): every PNG page goes through the same runShrink, reading
-- the entry's string in place, instead of convert (M.ROUTING says why). The
-- batch waits, its other entries after it, and its bytes stay held until
-- the page is done. A PNG the reader refuses from its header goes to
-- convert as before; one that fails part-way is copied through and counted.
-- Cancel, suspend and offline stop between slices; a restart fetches the
-- batch again and redoes the page. Ordinary pages log nothing unless they
-- fail; the job's last line says how many pages were shrunk this way and
-- in how many seconds in all. Oversized pages keep their own lines.
--
-- Worker processes (changed 2026-12-10, after a device run spent 101 s
-- fetching and 163 s shrinking one after the other on a 2-core Kindle):
-- when deps.spawn is there (KOReader's ffi/util runInSubProcess, a fork) and
-- there is a converter, page work moves to child processes and the parent
-- keeps fetching. The steps:
--   - The dispatcher (stepBatch -> dispatch) polls the workers, then runs
--     a batch that must be redone here, then hands a fetched batch to a free
--     worker, then fetches the next batch, else waits WORKER_POLL seconds.
--   - A fetched batch: its ComicInfo.xml is written by the parent at once;
--     its pages become the task of one worker (M.runWorker, a plain function
--     of the task and the codec functions, run in the child). The child
--     inherits the batch's bytes copy-on-write, converts every page flat out
--     (no slices), writes each output as <name>.wtmp and renames it, then
--     writes worker-<n>.result (same way) and exits. An oversized page goes
--     the same way once streamed to its file: the child shrinks the PNG or
--     converts the JPEG from the file. An output that would take the
--     streamed file's own name stays <name>.wtmp, and the parent renames it
--     when it takes the page, so the streamed original is never lost to a
--     child that dies.
--   - The result file (parseResult): "comicfit-worker 1", then lines
--     "log <text>", "page <index> <failed 0|1> <shrink s|-> <n> (<name>
--     <bytes> <deferred 0|1>) x n", "copy <index> <reason>" (an oversized
--     page kept as streamed), "error <index> <reason>" (the batch's bytes
--     are bad: the job stops, as it would here), "seconds <s>" (wall clock),
--     "cpu <s>" (the child's own CPU time, os.clock; older files lack it), "end".
--   - A page is done only once the parent has read its line and found every
--     file there at the size the child wrote; then it is recorded, logged
--     and saved exactly as it is here. Pages a worker didn't finish (it
--     died, was killed, ran past WORKER_TIMEOUT + WORKER_TIMEOUT_PER_MB, or
--     left no result or a bad one) are redone once by the in-process path
--     below, which is unchanged and also runs everything when forking is
--     not available. A failed spawn, or MAX_WORKER_FAILURES failed workers,
--     turns workers off for the rest of the job.
--   - At most WORKERS children run at once. The parent fetches a batch only
--     while no fetched batch is waiting for a worker and none is waiting to
--     be redone here, so it holds at most WORKERS + 1 batch bodies: those of
--     the running workers (kept for a redo) and one more.
--   - Cancel, suspend, offline and every other end of the job (finish) kill
--     and reap every child, then remove the work folder's *.wtmp and
--     worker-*.result files. A start or resume removes them too. Only the
--     state file says a page is done, and only the parent writes it, so
--     anything a killed child left is rewritten or never packed.
--
-- The parent's garbage with workers (changed 2026-12-10, after a device run
-- spent 20 s in 159 full collections, 0.127 s each, one per batch, though
-- the parent no longer converts pages): the parent collects only when its
-- heap (collectgarbage("count")) has grown by more than PARENT_GC_GROW since
-- its last collection, looked at once per batch a worker finishes, and once
-- more before packing. The in-process path, including a batch redone here,
-- still collects after every page.
--
-- Connections (changed 2026-12-10): cf_fetch keeps one connection open
-- between requests (see there). The job closes it whenever it ends, for
-- any reason, through deps.fetchClose; a forked worker never uses it.
--
-- Worst-case memory with workers, on top of KOReader: the parent holds
-- WORKERS + 1 batch bodies (2 MB each, MAX_ENTRY = 8 MB for a batch of one
-- big entry: 32 MB at worst with WORKERS = 3) and, while it redoes a batch,
-- what the in-process path holds (above). Each child shares the parent's
-- memory copy-on-write and pays only for what it writes: its pages and
-- decodes (the codec's 24 MB budget, about 48 MB at the peak) and its
-- garbage. A child stops its garbage collector (a collection would touch,
-- and so copy, the parent's whole Lua heap) unless its own garbage passes
-- WORKER_GC_BYTES (12 MB), then collects once. So about 3 x (48 + 12) MB more at
-- the very worst, typically a few MB per child for ordinary pages.
--
-- Retry policy (plan, Global Constraints), applied per request:
--   - a network error, a 5xx or a short body: up to MAX_ATTEMPTS attempts in
--     all, waiting RETRY_WAITS[1] then RETRY_WAITS[2] seconds between them;
--   - a 429: wait Retry-After seconds (RATE_LIMIT_WAIT if absent), up to
--     MAX_RATE_LIMITED times; these never count toward the attempts;
--   - anything else (401, 403/"blocked", redirect, norange, changed): final.
--
-- Every outside dependency comes through a `deps` table (ctx.deps), with real
-- defaults resolved only when they are used, so this file loads in plain Lua
-- with no KOReader and the tests can drive it with fakes:
--
--   schedule(fn, delay)               run fn after `delay` seconds, 0 or nil
--                                     meaning soon (UIManager:scheduleIn)
--   unschedule(fn)                    drop a scheduled fn (UIManager:unschedule);
--                                     optional
--   fetch(url, first, last, username, password, validator)
--     -> body, meta | nil, err, retry (cf_fetch.attempt: one attempt, see there)
--   fetchClose()                      close the kept connection (cf_fetch.close)
--   fetchConnections() -> n | nil     connections opened so far, for the timing
--                                     line (cf_fetch.connections; only with the
--                                     real fetch)
--   fetchReuse(url) -> on, why        whether requests share a connection, for
--                                     one log line (cf_fetch.reuseStatus; only
--                                     with the real fetch)
--   heapKB() -> KB                    the parent's heap (collectgarbage("count"))
--   inflate(data, usize) -> string | nil, err      (cf_inflate.raw)
--   inflater(usize) -> obj | nil, err (cf_inflate.stream: obj:feed(data, sink),
--                                     obj:finish(), obj:close(); for
--                                     oversized deflated entries)
--   convert(data, settings, bw, bh, grayscale[, opts]) -> { jpeg, ... } | nil, err
--                                     (cf_codec.convert; opts.fast_only for a
--                                     big JPEG read back from disk; false or
--                                     missing: every page is copied through
--                                     unchanged)
--   probe(data) -> format | nil       (cf_codec.probe)
--   shrink(src, settings, bw, bh, grayscale) -> obj | nil, err
--                                     (src: a path, or { bytes = page })
--                                     (cf_codec.shrinkPng: obj:step(rows) ->
--                                     true | false | nil, err, obj:finish() ->
--                                     { jpeg, ... } | nil, err, obj:close(),
--                                     obj.w, .h, .k, .rw, .rh, .row_bytes;
--                                     false: every PNG goes the old way)
--   readBig(path) -> string | nil, err (cf_codec.readFile, capped at
--                                     MAX_BIG_JPEG)
--   cpuClock() -> seconds             (os.clock: CPU time, for the timing line
--                                     and the workers' "cpu" lines)
--   clock() -> seconds                (socket.gettime: the log, and the
--                                     size of a PNG slice)
--   fs: exists, mkdir (makes missing parents too), list, read, write,
--       append (adds to the end of a file), size(path) -> bytes | nil,
--       head(path, n) -> the first n bytes | nil,
--       rename, move(from, to) (rename, else a chunked copy through
--       to .. ".part"), remove, removeTree, freeSpace(dir) -> bytes | nil
--       (lfs, io and os; ffi/util df)
--   work_root                         the folder that holds work folders, outside
--                                     the library so the device's library view
--                                     never lists the page images:
--                                     DataStorage dir .. "/cache/comicfit" by
--                                     default; false or no KOReader: the old
--                                     place, next to the destination file
--   pack(work_dir, names_in_order, extra_names, out_path) -> true | nil, err
--                                     (ffi/archiver Writer, "store"; a file
--                                     over MAX_ENTRY is added from its path
--                                     with Writer:addPath, which libarchive
--                                     reads in blocks, so it never becomes a
--                                     Lua string; smaller ones are read and
--                                     added from memory)
--   online() -> boolean               (NetworkMgr:isOnline; true if unknown)
--   standby(prevent)                  (UIManager:preventStandby / allowStandby)
--   screen() -> w, h, is_color        (Device.screen, Device:hasColorScreen)
--   log(msg)                          (logger.info)
--   spawn(fn) -> handle | nil, err    run fn in a child process (ffi/util
--                                     runInSubProcess; false or no ffi/util:
--                                     no workers, everything in-process)
--   reap(handle[, wait]) -> done      (ffi/util isSubProcessDone: true once
--                                     the child has exited and is collected)
--   terminate(handle)                 kill the child (SIGKILL); reap after
--
-- Never logs or stores the username or password; URLs are logged through
-- state.urlForLog only.

local zipindex = require("cf_zipindex")
local planner = require("cf_planner")
local sizing = require("cf_sizing")
local state = require("cf_state")
local settings_mod = require("cf_settings")

-- Siblings that need LuaSocket or ffi. KOReader puts the plugin folder on
-- package.path only while main.lua loads, so they are required now, not
-- lazily; pcall keeps this file loadable without them.
local function optional(name)
    local ok, m = pcall(require, name)
    if ok and type(m) == "table" then return m end
    return nil
end
local fetch_mod = optional("cf_fetch")
local inflate_mod = optional("cf_inflate")
local codec_mod = optional("cf_codec")

local M = {}

M.TAIL_BYTES = 65536
-- The most bytes one range request asks for. A request blocks KOReader's
-- interface for its whole duration (LuaSocket on the main loop), so this is
-- kept small: 2 MB is a first guess, pending a measurement on the Kindle.
M.MAX_BATCH = 2 * 1024 * 1024
-- The largest entry (compressed bytes) ever held in memory; larger ones are
-- streamed to disk and copied through unchanged (see the header). 8 MB,
-- changed 2026-12-10 from 64 MB: on the Kindle (about 137 MB free) an entry
-- held whole costs about twice its size while it is fetched, then its data
-- and the decode (cf_codec.MAX_DECODE_BYTES, 24 MB a copy) on top. 8 MB
-- keeps that near 60 MB at worst. A page that large is well past anything
-- the codec would decode anyway: a normal 1.5 MB page has five times the
-- room, and an 8 MB JPEG or PNG is a 30+ megapixel image.
M.MAX_ENTRY = 8 * 1024 * 1024
-- The largest inflated size (the directory's usize) a deflated entry may
-- have to be inflated in memory (added 2026-12-10); a larger one is streamed
-- to disk like an entry over MAX_ENTRY, and a streamed entry is first
-- checked against the free space (stepStream). usize is the file's own
-- claim, so without this a crafted entry could ask for any allocation.
-- 16 MB = 2 x MAX_ENTRY: page data barely deflates (JPEG and PNG are
-- compressed already), so a real page held in memory inflates to about
-- its compressed size, well under this; and at the worst it costs the
-- inflate buffer and its string copy (2 x 16 MB) for a moment, then 16 MB
-- next to the decode's 24 MB: the peak stays near MAX_BIG_JPEG's 64 MB.
-- cf_inflate.MAX_RAW is the same value, the last line of defence.
M.MAX_INFLATE = 16 * 1024 * 1024
-- The first slice of a PNG's row-by-row reduction: this much inflated image
-- data. 1 MB is 50 rows of a 6900-pixel RGB page, which took about 100 ms
-- on the Kindle (10.3 s for the page's 100 slices, 2026-12-10).
M.SHRINK_SLICE_BYTES = 1024 * 1024
-- After that each slice's rows follow the clock, aimed at this long a step:
-- short enough that a tap is answered at once, long enough that the step
-- overhead stays small next to the work (and well under the 0.4 s a 2 MB
-- request holds the interface).
M.SHRINK_SLICE_SECONDS = 0.075
-- Routing (changed 2026-12-10): every PNG page cf_png can read, at any
-- size, goes through the row reader, in memory for a page of a normal
-- batch and from disk for an oversized one. It holds only the reduced page
-- and two rows, where MuPDF holds the whole page at full size (4 bytes a
-- pixel: 65 MB for a 3450 x 4913 palette page, refused by the 24 MB budget),
-- and it does the same inflate and unfiltering, so it is no slower. MuPDF
-- still takes the PNGs the reader refuses (16-bit, interlaced) when they
-- fit the budget, and every other format.
local PNG_SIG = "\137PNG\r\n\026\n"
-- The largest oversized JPEG read back whole and converted. Reading costs
-- about twice its size for a moment (cf_codec.readFile), then the string,
-- libjpeg-turbo's reduced decode (at most 24 MB) and the output: 32 MB keeps
-- the peak near 64 MB, as MAX_ENTRY's batch-and-decode worst case, with
-- the Kindle's 137 MB free. A JPEG that large is 60+ megapixels.
M.MAX_BIG_JPEG = 32 * 1024 * 1024
M.RESERVE_BYTES = 50 * 1024 * 1024
M.STATE_FILE = "comicfit-state.lua"
M.COMIC_INFO = "ComicInfo.xml"
M.PACK_FILE = "packed.cbz.tmp"
M.MAX_ATTEMPTS = 3
M.RETRY_WAITS = { 2, 5 }      -- seconds before the 2nd and 3rd attempts
M.MAX_RATE_LIMITED = 5
M.RATE_LIMIT_WAIT = 30        -- seconds, when a 429 has no usable Retry-After
M.MAX_RATE_LIMIT_WAIT = 300   -- a longer Retry-After is cut to this
-- Worker processes (see the header). Three: the Paperwhite 5 has two cores,
-- and one more than the cores keeps a core from idling while the parent is
-- blocked in a fetch or asleep in its poll.
M.WORKERS = 3
M.WORKER_NICE = 0             -- KOReader's default for subprocesses is batch scheduling at nice 5, which left a core idle on the Kindle
M.WORKER_POLL = 0.05          -- seconds between looks when there is only waiting to do
-- A worker that runs longer than this is killed and its pages redone here.
-- Generous: an ordinary page took 0.8 s on the device, the 40 MB spread 10 s.
M.WORKER_TIMEOUT = 120        -- seconds, plus...
M.WORKER_TIMEOUT_PER_MB = 30  -- ...this much per MB of the task's page bytes
M.MAX_WORKER_FAILURES = 3     -- then the rest of the job runs in-process
M.WORKER_GC_BYTES = 12 * 1024 * 1024   -- a child collects once its garbage passes this
M.PARENT_GC_GROW = 12 * 1024 * 1024    -- with workers, the parent collects once its heap grows this much
local WTMP = ".wtmp"          -- a worker's file until it is whole

------------------------------------------------------------------------
-- Default dependencies (KOReader)
------------------------------------------------------------------------

local function defaultFs()
    local lfs = optional("libs/libkoreader-lfs") or optional("lfs")
    local fs = {}

    function fs.exists(p)
        if lfs then return lfs.attributes(p, "mode") ~= nil end
        local f = io.open(p, "rb")
        if f then f:close(); return true end
        return false
    end

    -- Like mkdir -p: missing parent folders are made too.
    function fs.mkdir(p)
        if not lfs then return nil, "no lfs" end
        if lfs.attributes(p, "mode") == "directory" then return true end
        local parent = p:match("^(.+)/[^/]+$")
        if parent and lfs.attributes(parent, "mode") == nil then
            local pok, perr = fs.mkdir(parent)
            if not pok then return nil, perr end
        end
        local ok, err = lfs.mkdir(p)
        if ok then return true end
        return nil, err
    end

    function fs.list(p)
        local out = {}
        if not lfs or lfs.attributes(p, "mode") ~= "directory" then return out end
        for name in lfs.dir(p) do
            if name ~= "." and name ~= ".." then out[#out + 1] = name end
        end
        return out
    end

    function fs.read(p)
        local f = io.open(p, "rb")
        if not f then return nil end
        local data = f:read("*a")
        f:close()
        return data
    end

    function fs.write(p, data)
        local f, err = io.open(p, "wb")
        if not f then return nil, err end
        local ok, werr = f:write(data)
        if not ok then f:close(); os.remove(p); return nil, werr end
        local cok, cerr = f:close()
        if not cok then os.remove(p); return nil, cerr end
        return true
    end

    -- Adds to the end of an existing file. Opened and closed each call, so
    -- no handle is ever left open between steps.
    function fs.append(p, data)
        local f, err = io.open(p, "ab")
        if not f then return nil, err end
        local ok, werr = f:write(data)
        if not ok then f:close(); return nil, werr end
        local cok, cerr = f:close()
        if not cok then return nil, cerr end
        return true
    end

    function fs.head(p, n)
        local f = io.open(p, "rb")
        if not f then return nil end
        local data = f:read(n)
        f:close()
        return data
    end

    function fs.size(p)
        if lfs then return lfs.attributes(p, "size") end
        local f = io.open(p, "rb")
        if not f then return nil end
        local n = f:seek("end")
        f:close()
        return n
    end

    -- Replaces an existing target (os.rename already does on Linux).
    function fs.rename(a, b)
        local ok, err = os.rename(a, b)
        if ok then return true end
        if fs.exists(b) then
            os.remove(b)
            ok, err = os.rename(a, b)
            if ok then return true end
        end
        return nil, err
    end

    function fs.remove(p)
        return os.remove(p)
    end

    -- Moves a file, even across filesystems: a rename if that works, else a
    -- chunked copy to `to .. ".part"` (never the whole file in one string),
    -- renamed into place, and the source removed. Any failure removes the
    -- .part and leaves the source where it was.
    function fs.move(from, to)
        local ok, err = fs.rename(from, to)
        if ok then return true end
        local part = to .. ".part"
        local function fail(what)
            os.remove(part)
            return nil, what
        end
        local src, serr = io.open(from, "rb")
        if not src then return nil, tostring(err) .. "; " .. tostring(serr) end
        local dst, derr = io.open(part, "wb")
        if not dst then src:close(); return nil, "copy: " .. tostring(derr) end
        while true do
            local chunk = src:read(262144)
            if not chunk then break end
            local wok, werr = dst:write(chunk)
            if not wok then
                src:close(); dst:close()
                return fail("copy: " .. tostring(werr))
            end
        end
        src:close()
        local cok, cerr = dst:close()
        if not cok then return fail("copy: " .. tostring(cerr)) end
        local rok, rerr = fs.rename(part, to)
        if not rok then return fail("copy: " .. tostring(rerr)) end
        fs.remove(from)
        return true
    end

    function fs.removeTree(p)
        if not lfs then return nil, "no lfs" end
        local mode = lfs.attributes(p, "mode")
        if mode == nil then return true end
        if mode ~= "directory" then return os.remove(p) end
        for _, name in ipairs(fs.list(p)) do fs.removeTree(p .. "/" .. name) end
        return lfs.rmdir(p)
    end

    -- Free bytes, or nil when it can't be told.
    function fs.freeSpace(dir)
        local ok, util = pcall(require, "ffi/util")
        if ok and type(util) == "table" and util.df then
            local ok2, _, free = pcall(util.df, dir)
            if ok2 and tonumber(free) then return tonumber(free) end
        end
        local ok3, u = pcall(require, "util")
        if ok3 and type(u) == "table" and u.diskUsage then
            local ok4, usage = pcall(u.diskUsage, dir)
            if ok4 and type(usage) == "table" and tonumber(usage.available) then
                return tonumber(usage.available)
            end
        end
        return nil
    end

    return fs
end

M._defaultFs = defaultFs   -- for the tests

local function defaultPack(fs)
    return function(work_dir, names, extras, out_path)
        local ok, Archiver = pcall(require, "ffi/archiver")
        if not ok or type(Archiver) ~= "table" or not Archiver.Writer then
            return nil, "no archiver"
        end
        local w = Archiver.Writer:new()
        if not w:open(out_path, "zip") then return nil, "open: " .. tostring(w.err) end
        local function fail(what)
            pcall(w.close, w)
            fs.remove(out_path)
            return nil, what
        end
        if not w:setZipCompression("store") then return fail("store: " .. tostring(w.err)) end
        local all = {}
        for _, n in ipairs(names) do all[#all + 1] = n end
        for _, n in ipairs(extras or {}) do all[#all + 1] = n end
        for _, n in ipairs(all) do
            local path = work_dir .. "/" .. n
            local size = fs.size and fs.size(path)
            if size and size > M.MAX_ENTRY and w.addPath then
                -- libarchive reads the file from disk in blocks.
                local ok2, res = pcall(w.addPath, w, n, path, false)
                if not ok2 or not res then
                    return fail("add " .. n .. ": " .. tostring(ok2 and w.err or res))
                end
            else
                local data = fs.read(path)
                if not data then return fail("missing " .. n) end
                if not w:addFileFromMemory(n, data) then return fail("add " .. n .. ": " .. tostring(w.err)) end
                data = nil
                -- A big page read whole (no addPath): give its memory back now.
                if size and size > M.MAX_ENTRY then collectgarbage() end
            end
        end
        w:close()
        return true
    end
end

M._defaultPack = defaultPack   -- for the tests

local function uiManager()
    local ok, UIManager = pcall(require, "ui/uimanager")
    if ok and type(UIManager) == "table" then return UIManager end
    return nil
end

-- KOReader's cache folder for work files, or nil when it can't be told.
local function defaultWorkRoot()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok and type(DataStorage) == "table" and DataStorage.getDataDir then
        local ok2, dir = pcall(DataStorage.getDataDir, DataStorage)
        if ok2 and type(dir) == "string" and dir ~= "" then
            return (dir:gsub("/+$", "")) .. "/cache/comicfit"
        end
    end
    return nil
end

-- spawn, reap, terminate over KOReader's ffi/util, or nothing when it isn't
-- there (plain Lua, the tests): then every page is converted in-process.
--   spawn: runInSubProcess(fn) forks; the child sets its own process group,
--     (KOReader then makes it SCHED_BATCH at nice 5, which we undo first
--     thing: SCHED_OTHER and WORKER_NICE, because the Kindle's kernel left a
--     core idle for niced load), runs fn inside xpcall and leaves with
--     _exit(0).
--   reap: isSubProcessDone(pid[, wait]), waitpid with WNOHANG (or blocking):
--     true once the child is collected, or when there is no such child.
--   terminate: SIGKILL to the pid itself, and only while it is not yet
--     collected, so a pid the system reused is never hit. Not
--     terminateSubProcess alone: it kills the process group, which a child
--     that has not reached setpgid yet is not in (opds_plus does the same).
-- In the child: back to normal scheduling and WORKER_NICE. Each call is in
-- its own pcall; nothing here throws. Declares what KOReader's posix_h lacks.
local function normalScheduling()
    local ffi = require("ffi")
    pcall(function()
        if not pcall(ffi.sizeof, "struct sched_param") then
            ffi.cdef("struct sched_param { int sched_priority; };")
        end
        if not pcall(function() return ffi.C.sched_setscheduler end) then
            ffi.cdef("int sched_setscheduler(int, int, const struct sched_param *);")
        end
        ffi.C.sched_setscheduler(0, 0, ffi.new("struct sched_param"))   -- SCHED_OTHER, priority 0
    end)
    pcall(function()
        if not pcall(function() return ffi.C.setpriority end) then
            ffi.cdef("int setpriority(int, unsigned int, int);")
        end
        ffi.C.setpriority(0, 0, M.WORKER_NICE)   -- PRIO_PROCESS, this process
    end)
end

local function defaultWorkers()
    local ok, util = pcall(require, "ffi/util")
    if not ok or type(util) ~= "table" or not util.runInSubProcess or not util.isSubProcessDone then
        return nil
    end
    local function spawn(fn)
        local pid, err = util.runInSubProcess(function()
            pcall(normalScheduling)
            M._in_child = true   -- runWorker may stop the collector: this process ends with it
            -- The parent's kept connection is never used or closed here.
            if fetch_mod and fetch_mod.markChild then pcall(fetch_mod.markChild) end
            fn()
        end)
        if not pid then return nil, err end
        return pid
    end
    local function reap(pid, wait)
        return util.isSubProcessDone(pid, wait and true or nil) and true or false
    end
    local function terminate(pid)
        if util.isSubProcessDone(pid) then return end
        local okk = pcall(function() require("ffi").C.kill(pid, 9) end)
        if not okk and util.terminateSubProcess then util.terminateSubProcess(pid) end
    end
    return spawn, reap, terminate
end

local function resolveDeps(d)
    d = d or {}
    local r = {}
    r.fs = d.fs or defaultFs()
    if d.work_root ~= nil then
        r.work_root = d.work_root or nil
    else
        r.work_root = defaultWorkRoot()
    end
    r.schedule = d.schedule or function(fn, delay)
        local UIManager = uiManager()
        if not UIManager then error("no UIManager to schedule on") end
        UIManager:scheduleIn(delay or 0, fn)
    end
    if d.schedule then
        r.unschedule = d.unschedule
    else
        r.unschedule = d.unschedule or function(fn)
            local UIManager = uiManager()
            if UIManager then UIManager:unschedule(fn) end
        end
    end
    r.fetch = d.fetch or function(...)
        if not fetch_mod then error("fetch module unavailable") end
        return fetch_mod.attempt(...)
    end
    r.fetchClose = d.fetchClose or function()
        if fetch_mod and fetch_mod.close then fetch_mod.close() end
    end
    if d.fetch == nil then
        r.fetchConnections = d.fetchConnections or (fetch_mod and fetch_mod.connections) or nil
        r.fetchReuse = d.fetchReuse or (fetch_mod and fetch_mod.reuseStatus) or nil
    else
        r.fetchConnections, r.fetchReuse = d.fetchConnections, d.fetchReuse
    end
    r.heapKB = d.heapKB or function() return collectgarbage("count") end
    r.inflate = d.inflate or function(data, usize)
        if not inflate_mod then return nil, "inflate module unavailable" end
        return inflate_mod.raw(data, usize)
    end
    r.inflater = d.inflater or function(usize)
        if not inflate_mod or not inflate_mod.stream then return nil, "inflate module unavailable" end
        return inflate_mod.stream(usize)
    end
    if d.convert ~= nil then
        r.convert = d.convert or nil
    else
        r.convert = codec_mod and codec_mod.convert or nil
    end
    r.probe = d.probe or (codec_mod and codec_mod.probe) or function() return "unknown" end
    if d.shrink ~= nil then
        r.shrink = d.shrink or nil
    else
        r.shrink = codec_mod and codec_mod.shrinkPng or nil
    end
    r.readBig = d.readBig or function(path)
        if codec_mod and codec_mod.readFile then return codec_mod.readFile(path, M.MAX_BIG_JPEG) end
        return r.fs.read(path)
    end
    r.clock = d.clock or function()
        local ok, socket = pcall(require, "socket")
        if ok and type(socket) == "table" and socket.gettime then return socket.gettime() end
        return os.time()
    end
    r.cpuClock = d.cpuClock or os.clock
    r.pack = d.pack or defaultPack(r.fs)
    r.online = d.online or function()
        local ok, NetworkMgr = pcall(require, "ui/network/manager")
        if not ok or type(NetworkMgr) ~= "table" or not NetworkMgr.isOnline then return true end
        return NetworkMgr:isOnline() and true or false
    end
    r.standby = d.standby or function(prevent)
        local UIManager = uiManager()
        if not UIManager then return end
        if prevent then UIManager:preventStandby() else UIManager:allowStandby() end
    end
    r.screen = d.screen or function()
        local ok, Device = pcall(require, "device")
        if ok and type(Device) == "table" and Device.screen then
            return Device.screen:getWidth(), Device.screen:getHeight(), Device:hasColorScreen() and true or false
        end
        error("no device screen")
    end
    r.log = d.log or function(msg)
        local ok, logger = pcall(require, "logger")
        if ok and type(logger) == "table" and logger.info then logger.info(msg) end
    end
    if d.spawn ~= nil then
        r.spawn, r.reap, r.terminate = d.spawn or nil, d.reap, d.terminate
    else
        r.spawn, r.reap, r.terminate = defaultWorkers()
    end
    if not (r.spawn and r.reap and r.terminate) then r.spawn, r.reap, r.terminate = nil, nil, nil end
    return r
end

------------------------------------------------------------------------
-- Small helpers
------------------------------------------------------------------------

-- 8 hex digits of djb2 over `s`, kept within 32 bits with plain arithmetic
-- (no bit library), so lua5.1 and luajit agree.
local function hash8(s)
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    local out = {}
    for i = 8, 1, -1 do
        local d = h % 16
        out[i] = ("0123456789abcdef"):sub(d + 1, d + 1)
        h = (h - d) / 16
    end
    return table.concat(out)
end

-- With a work_root: <work_root>/<name>-<hash>.comicfit, where <name> is the
-- file's name without .cbz (any case), cut down to [A-Za-z0-9 ._-] and 80
-- characters, and <hash> is of the whole dest_path, so the same destination
-- always gets the same folder (resume) and two with the same file name do not
-- share one. Without: next to the destination, dest_path without .cbz plus
-- .comicfit.
function M.workDir(dest_path, work_root)
    if not work_root then
        local base = dest_path:gsub("%.[cC][bB][zZ]$", "")
        return base .. ".comicfit"
    end
    local name = dest_path:match("[^/]*$"):gsub("%.[cC][bB][zZ]$", "")
    name = name:gsub("[^A-Za-z0-9 ._-]", "_"):sub(1, 80)
    return (work_root:gsub("/+$", "")) .. "/" .. name .. "-" .. hash8(dest_path) .. ".comicfit"
end

local function dirOf(path)
    return path:match("^(.*)/[^/]*$") or "."
end

-- true | false, needed, free. Needs `copies` (default 2) x estimate + 50 MB,
-- less `credit` (bytes already in a work folder being resumed). Unknown free
-- space passes.
function M.freeSpaceOk(dir, estimate, fs, credit, copies)
    fs = fs or defaultFs()
    local needed = (copies or 2) * estimate + M.RESERVE_BYTES - (credit or 0)
    local free = fs.freeSpace(dir)
    if free == nil then return true, needed, nil end
    if free >= needed then return true, needed, free end
    return false, needed, free
end

-- The two-letter part names: 0001a.jpg, 0001b.jpg, then c, d... if a
-- converter ever returns more than two pieces.
local function partName(index, part)
    if part <= 2 then return state.pageFileName(index, part) end
    return string.format("%04d%s.jpg", index, string.char(96 + part))
end

-- A converted page's output names: NNNN.jpg, or NNNNa.jpg, NNNNb.jpg...
local function outputNames(index, count)
    local names = {}
    for k = 1, count do names[k] = count == 1 and state.pageFileName(index) or partName(index, k) end
    return names
end

-- The name a page copied through keeps: its number and its own extension.
local function copyName(e)
    local ext = (e.name:match("%.(%w+)$") or "jpg"):lower()
    return (state.pageFileName(e.index):gsub("%.jpg$", "." .. ext))
end

local function validOutputs(ok, res, err)
    if not ok then return nil, tostring(res) end
    if type(res) ~= "table" or #res == 0 then return nil, tostring(err or "no output") end
    for _, d in ipairs(res) do
        if type(d) ~= "string" or d == "" then return nil, "empty output" end
    end
    return res
end

local function sizesKB(outs)
    local t = {}
    for i, d in ipairs(outs) do t[i] = string.format("%d KB", math.ceil(#d / 1024)) end
    return table.concat(t, ", ")
end

-- The entry's bytes (inflated) out of a batch body that starts at file
-- offset `first`: data | nil, err[, what to log].
local function extractEntry(body, first, e, inflate)
    local ds, err = zipindex.dataStart(body, e.offset - first + 1)
    if not ds then return nil, err end
    if ds + e.csize - 1 > #body then return nil, "truncated" end
    local raw = body:sub(ds, ds + e.csize - 1)
    if e.method == 8 then
        local out, ierr = inflate(raw, e.usize)
        if not out then
            return nil, "unsupported", "inflate failed for page " .. tostring(e.index) .. ": " .. tostring(ierr)
        end
        return out
    end
    return raw
end

-- The general path for a page's bytes (no converter: copied, not a
-- failure): outs | nil, failed, what to log.
local function generalOutputs(index, data, convert, probe, eff, bw, bh)
    if not convert then return nil, false end
    if not probe(data) then return nil, true, "page " .. index .. " is not an image it can read" end
    local ok, res, cerr = pcall(convert, data, eff, bw, bh, eff.grayscale)
    if ok and type(res) == "table" and #res > 0 then
        for _, s in ipairs(res) do
            if type(s) ~= "string" or s == "" then ok, res, cerr = true, nil, "empty output" end
        end
    end
    if ok and type(res) == "table" and #res > 0 then return res end
    return nil, true, "page " .. index .. " copied unchanged: " .. tostring(ok and cerr or res)
end

local function oneLine(s)
    return (tostring(s):gsub("[\r\n]+", " "))
end

------------------------------------------------------------------------
-- The worker (runs in a child process; see the header)
------------------------------------------------------------------------

-- A whole PNG through tools.shrink, flat out: outs, err, opened, seconds.
local function shrinkFully(src, tools, eff, bw, bh, index, verbose, say)
    local okc, obj, err = pcall(tools.shrink, src, eff, bw, bh, eff.grayscale)
    if not okc then obj, err = nil, obj end
    if not obj then return nil, err, false end
    local t0 = tools.clock()
    if verbose then
        say(string.format("page %d: %dx%d PNG, shrinking row by row at 1/%d to %dx%d",
            index, obj.w, obj.h, obj.k, obj.rw, obj.rh))
    end
    while true do
        local okp, res, serr = pcall(obj.step, obj, 1e9)
        if not okp then res, serr = nil, res end
        if res == nil then
            pcall(obj.close, obj)
            return nil, serr or "PNG reader failed", true
        end
        if res then break end
    end
    local outs, eerr = validOutputs(pcall(obj.finish, obj))
    pcall(obj.close, obj)
    local secs = tools.clock() - t0
    if outs and verbose then
        say(string.format("page %d: shrunk in %.1f s to %s", index, secs, sizesKB(outs)))
    end
    return outs, eerr, true, secs
end

-- The child's whole job: a plain function of the task and the codec
-- functions, touching nothing else of the parent's (no UIManager, no open
-- files or handles: the codec makes its own per page).
--   task = { kind = "batch" | "file", work, result, eff, bw, bh,
--            batch: body, first, entries (the pages to do, in order)
--            file: path, entry, name (the streamed file's), format
--                  ("png" | "jpeg"), max_big_jpeg }
--   tools = { fs, inflate, convert, probe, shrink, readBig, clock, cpuClock }
-- Writes the outputs and then the result file (see the header); never
-- raises. Decisions and names are the in-process path's, so the pages come
-- out the same byte for byte.
function M.runWorker(task, tools)
    -- Only in a real child (the default spawn says so): called in-process
    -- (the tests' fakes), the caller's collector is left alone.
    local stop_gc = M._in_child == true
    if stop_gc then pcall(collectgarbage, "stop") end
    local base = collectgarbage("count")
    local fs, clock = tools.fs, tools.clock
    local t0 = clock()
    local cpuClock = tools.cpuClock or os.clock
    local cpu0 = cpuClock()
    local eff, bw, bh = task.eff, task.bw, task.bh
    local lines = { "comicfit-worker 1" }
    local function say(msg) lines[#lines + 1] = "log " .. oneLine(msg) end

    local function put(name, data, defer)
        local tmp = task.work .. "/" .. name .. WTMP
        local ok, err = fs.write(tmp, data)
        if not ok then error("write " .. name .. ": " .. tostring(err), 0) end
        if not defer then
            ok, err = fs.rename(tmp, task.work .. "/" .. name)
            if not ok then fs.remove(tmp); error("rename " .. name .. ": " .. tostring(err), 0) end
        end
        return #data
    end
    -- Writes every output first, then says so.
    local function pageDone(index, names, datas, failed, secs, keep_name)
        local t = { "page", index, failed and 1 or 0, secs and string.format("%.3f", secs) or "-", #names }
        for k, n in ipairs(names) do
            local defer = n == keep_name
            t[#t + 1] = n
            t[#t + 1] = put(n, datas[k], defer)
            t[#t + 1] = defer and 1 or 0
        end
        lines[#lines + 1] = table.concat(t, " ")
    end
    local function converted(index, outs, secs, keep_name)
        pageDone(index, outputNames(index, #outs), outs, false, secs, keep_name)
    end
    local function valve()
        if stop_gc and collectgarbage("count") - base > M.WORKER_GC_BYTES / 1024 then
            collectgarbage()
            pcall(collectgarbage, "stop")
            base = collectgarbage("count")
        end
    end

    local function batch()
        for _, e in ipairs(task.entries) do
            local data, err, why = extractEntry(task.body, task.first, e, tools.inflate)
            if not data then
                if why then say(why) end
                lines[#lines + 1] = "error " .. e.index .. " " .. oneLine(err)
                return
            end
            local ok, perr = pcall(function()
                if tools.convert and tools.shrink and data:sub(1, 8) == PNG_SIG then
                    local outs, serr, opened, secs = shrinkFully({ bytes = data }, tools, eff, bw, bh, e.index, false, say)
                    if outs then return converted(e.index, outs, secs) end
                    if opened then
                        say("page " .. e.index .. " copied unchanged: " .. tostring(serr))
                        return pageDone(e.index, { copyName(e) }, { data }, true)
                    end
                    -- refused from its header: the general path decides
                end
                local outs, failed, msg = generalOutputs(e.index, data, tools.convert, tools.probe, eff, bw, bh)
                if msg then say(msg) end
                if outs then return converted(e.index, outs) end
                pageDone(e.index, { copyName(e) }, { data }, failed)
            end)
            if not ok then say("page " .. e.index .. ": worker failed: " .. oneLine(perr)) end
            data = nil
            valve()
        end
    end

    local function file()
        local e, path = task.entry, task.path
        local function keep(why) lines[#lines + 1] = "copy " .. e.index .. " " .. oneLine(why) end
        if task.format == "png" then
            local outs, serr, _, secs = shrinkFully(path, tools, eff, bw, bh, e.index, true, say)
            if not outs then return keep(serr) end
            return converted(e.index, outs, secs, task.name)
        end
        local size = fs.size and fs.size(path)
        if not size or size > task.max_big_jpeg then
            return keep(string.format("JPEG over %d MB", task.max_big_jpeg / 1048576))
        end
        local c0 = clock()
        local data, rerr = tools.readBig(path)
        if type(data) ~= "string" or #data ~= size then return keep(rerr or "read back failed") end
        local outs, cerr = validOutputs(pcall(tools.convert, data, eff, bw, bh, eff.grayscale, { fast_only = true }))
        data = nil
        if not outs then return keep(cerr) end
        say(string.format("page %d: big JPEG converted in %.1f s to %s", e.index, clock() - c0, sizesKB(outs)))
        converted(e.index, outs, nil, task.name)
    end

    local ok, err = pcall(task.kind == "batch" and batch or file)
    if not ok then say("worker failed: " .. oneLine(err)) end
    lines[#lines + 1] = string.format("seconds %.3f", clock() - t0)
    lines[#lines + 1] = string.format("cpu %.3f", cpuClock() - cpu0)
    lines[#lines + 1] = "end"
    pcall(function()
        if fs.write(task.result .. WTMP, table.concat(lines, "\n") .. "\n") then
            fs.rename(task.result .. WTMP, task.result)
        end
    end)
end

-- A worker's result file, or nil when it is not whole. Names are checked
-- to be a page file of that page's own number, so nothing outside the work
-- folder is ever touched.
function M.parseResult(text)
    if type(text) ~= "string" or text:sub(1, 18) ~= "comicfit-worker 1\n" then return nil end
    local r = { logs = {}, pages = {}, copies = {}, errors = {}, seconds = 0, cpu = 0 }
    local ended = false
    for line in text:gmatch("[^\n]+") do
        local kind, rest = line:match("^(%S+) ?(.*)$")
        if kind == "log" then
            r.logs[#r.logs + 1] = rest
        elseif kind == "page" then
            local f = {}
            for w in rest:gmatch("%S+") do f[#f + 1] = w end
            local index, n = tonumber(f[1]), tonumber(f[4])
            if not index or not n or n < 1 or #f ~= 4 + 3 * n then return nil end
            local p = { failed = f[2] == "1", secs = tonumber(f[3]), names = {}, sizes = {}, defer = {} }
            for k = 1, n do
                local name, size = f[2 + 3 * k], tonumber(f[3 + 3 * k])
                if not name:match("^%d+%l?%.%w+$") or tonumber(name:match("^%d+")) ~= index or not size then
                    return nil
                end
                p.names[k], p.sizes[k], p.defer[k] = name, size, f[4 + 3 * k] == "1"
            end
            r.pages[index] = p
        elseif kind == "copy" or kind == "error" then
            local index, why = rest:match("^(%d+) ?(.*)$")
            if not index then return nil end
            r[kind == "copy" and "copies" or "errors"][tonumber(index)] = why
        elseif kind == "seconds" then
            r.seconds = tonumber(rest) or 0
        elseif kind == "cpu" then
            r.cpu = tonumber(rest) or 0
        elseif kind == "end" then
            ended = true
        end
    end
    if not ended then return nil end
    return r
end

-- Synchronous open, for a caller that wants the plan before starting:
-- tail request, directory request if needed, plan.
-- Returns plan, meta, index_bytes | nil, err. Blocks for up to two requests,
-- one attempt each and no retries. job.start (and so fit) never uses it.
function M.open(url, username, password, deps)
    deps = resolveDeps(deps)
    local body, meta = deps.fetch(url, nil, M.TAIL_BYTES, username, password, nil)
    if not body then return nil, meta end
    local index_bytes = #body
    local info, err = zipindex.parseTail(body, meta.total)
    if not info then return nil, err end
    local cd = info.cd_bytes
    if not cd then
        local m2
        cd, m2 = deps.fetch(url, info.cd_offset, info.cd_offset + info.cd_size - 1, username, password,
            meta.etag or meta.last_modified)
        if not cd then return nil, m2 end
        index_bytes = index_bytes + #cd
    end
    local entries, perr = zipindex.parseDirectory(cd, info.count)
    if not entries then return nil, perr end
    local plan, plerr = planner.plan(entries, info.cd_offset, M.MAX_BATCH, M.MAX_ENTRY, M.MAX_INFLATE)
    if not plan then return nil, plerr end
    return plan, meta, index_bytes
end

------------------------------------------------------------------------
-- The job
------------------------------------------------------------------------

-- ctx = { url, username, password, dest_path, settings (saved or effective),
--         title, authors, series, number,
--         on_progress(bytes_done, bytes_total), on_done(path | nil, reason, failures, info),
--         deps }
-- Returns a handle: handle:cancel(), handle:suspend(), handle:offline(),
-- handle:isRunning(), handle:isWaiting(), handle.dest_path, handle.work_dir,
-- handle.total (once known). cancel, suspend and offline end the job with
-- that reason at the next step, or at once while it waits to retry; on_done
-- is still deferred to a later step.
function M.start(ctx)
    local deps = resolveDeps(ctx.deps)
    local fs = deps.fs
    local work_root = deps.work_root
    local handle = { dest_path = ctx.dest_path, work_dir = M.workDir(ctx.dest_path, work_root) }
    local work = handle.work_dir
    local state_path = work .. "/" .. M.STATE_FILE

    local finished, standby_held = false, false
    local stop_reason = nil  -- "cancelled", "suspended" or "offline", once asked
    local waiting = nil      -- the scheduled retry while the job waits, else nil
    local st, plan, meta, validator, total, eff, bw, bh
    local fetched = 0       -- bytes of the original fetched (or covered) so far
    local sent = -1         -- last progress value reported
    local batch_i = 1
    local cur = nil         -- { batch, body, i }: the one batch held in memory
    local stream = nil      -- the oversized entry being streamed to disk, see stepStream
    local shrinking = nil   -- the PNG being read row by row, see runShrink
    local shrunk = { pages = 0, seconds = 0 }   -- pages it finished, for the last log line
    local convert = deps.convert
    -- Workers (see the header): on once stepPrepare knows there is work.
    local use_workers, workers_off = false, false
    local running = {}       -- tasks in children: { kind, h, deadline, result, b, body, pages | s, fmt }
    local pending = nil      -- a fetched task waiting for a free worker
    local redo = {}          -- tasks a worker didn't finish, to run in-process
    local worker_n = 0
    local tools              -- what a child gets: the codec functions and fs

    -- Where the time goes, logged by finish(): seconds (and counts) per kind
    -- of work. Whatever isn't in one of them is "other". With workers, the
    -- parent's waiting (wait) and the children's own seconds (worker, in
    -- parallel, so not part of the total) are logged on a third line.
    local T = { start = deps.clock(), fetch = 0, requests = 0, bytes = 0, small = 0, small_secs = 0,
                inflate = 0, convert = 0, shrink = 0, slices = 0, write = 0, state = 0, saves = 0,
                gc = 0, gcs = 0, pack = 0, move = 0,
                workers = 0, worker_fail = 0, inproc = 0, worker_secs = 0, worker_cpu = 0, wait = 0,
                cpu0 = deps.cpuClock() }

    local gc_base = deps.heapKB()   -- the heap after the last collection
    local function collect()
        local t0 = deps.clock()
        collectgarbage()
        T.gc, T.gcs = T.gc + (deps.clock() - t0), T.gcs + 1
        gc_base = deps.heapKB()
    end
    -- With workers: a collection only once the heap has grown enough.
    local function collectIfGrown()
        if deps.heapKB() - gc_base > M.PARENT_GC_GROW / 1024 then collect() end
    end
    local conn0 = deps.fetchConnections and deps.fetchConnections() or nil

    -- The job's login, as it could show up in text (state.loginSecrets).
    local hidden = state.loginSecrets(ctx.username, ctx.password)

    -- The one place a job's log line leaves: scrubbed of the login, of any
    -- query string and of any URL's own login (state.scrubLog). Worker log
    -- lines come back through here too.
    local function log(msg)
        pcall(deps.log, "comicfit: " .. state.scrubLog(msg, hidden))
    end

    local function logTiming()
        local total = deps.clock() - T.start
        local sum = T.fetch + T.inflate + T.convert + T.shrink + T.write + T.state + T.gc + T.pack + T.move + T.wait
        local other = math.max(0, total - sum)
        local conns = ""
        if conn0 then
            local ok, n = pcall(deps.fetchConnections)
            if ok and tonumber(n) then conns = string.format(", %d connections", n - conn0) end
        end
        log(string.format("timing: total %.1f s; fetch %.1f s (%d requests%s, %.1f MB; %d small in %.1f s); "
            .. "inflate %.1f s; convert %.1f s; shrink %.1f s (%d slices)",
            total, T.fetch, T.requests, conns, T.bytes / 1048576, T.small, T.small_secs,
            T.inflate, T.convert, T.shrink, T.slices))
        log(string.format("timing: write %.1f s; state %.1f s (%d saves); gc %.1f s (%d); "
            .. "pack %.1f s; move %.1f s; other %.1f s",
            T.write, T.state, T.saves, T.gc, T.gcs, T.pack, T.move, other))
        if use_workers then
            log(string.format("timing: workers %d started, %d failed, %d batch(es) done here; "
                .. "worker %.1f s (cpu %.1f s); wait %.1f s; parent cpu %.1f s",
                T.workers, T.worker_fail, T.inproc, T.worker_secs, T.worker_cpu, T.wait,
                deps.cpuClock() - T.cpu0))
        end
    end

    -- Every child killed and collected (no zombies), and what they left
    -- half-written removed. Their pages are not done, so a restart redoes them.
    local function cleanWorkerFiles()
        for _, n in ipairs(fs.list(work)) do
            if n:sub(-#WTMP) == WTMP or n:match("^worker%-%d+%.result$") then fs.remove(work .. "/" .. n) end
        end
    end

    local function stopWorkers()
        local had = #running > 0
        for _, t in ipairs(running) do
            pcall(deps.terminate, t.h)
            pcall(deps.reap, t.h, true)
        end
        running, pending, redo = {}, nil, {}
        if had or T.workers > 0 then pcall(cleanWorkerFiles) end
    end

    local function failureCount()
        return st and #st.failures or 0
    end

    local function finish(path, reason, info)
        if finished then return end
        finished = true
        cur = nil
        -- The reason can hold an error string from the network library or a
        -- worker: scrubbed here once, for the log, handle.reason and on_done.
        if type(reason) == "string" then reason = state.scrubLog(reason, hidden) end
        stopWorkers()
        -- The kept connection goes with the job, whatever ended it.
        pcall(deps.fetchClose)
        if stream then
            local inf = stream.inflater
            stream = nil
            if inf then pcall(inf.close, inf) end
        end
        if shrinking then
            local shr = shrinking
            shrinking = nil
            pcall(shr.close, shr)
        end
        if shrunk.pages > 0 then
            log(string.format("%d page(s) shrunk row by row in %.1f s", shrunk.pages, shrunk.seconds))
        end
        if waiting then
            local w = waiting
            waiting = nil
            if deps.unschedule then pcall(deps.unschedule, w) end
        end
        if standby_held then
            standby_held = false
            pcall(deps.standby, false)
        end
        local failures = failureCount()
        handle.path, handle.reason = path, reason
        log(path and ("done, " .. failures .. " page(s) copied unchanged")
            or ("stopped: " .. tostring(reason)))
        logTiming()
        local function deliver()
            if ctx.on_done then
                local ok, err = pcall(ctx.on_done, path, reason, failures, info)
                if not ok then log("on_done failed: " .. tostring(err)) end
            end
        end
        local ok = pcall(deps.schedule, deliver, 0)
        if not ok then deliver() end
    end

    local function progress(n)
        if total and n > total then n = total end
        if n <= sent then return end
        sent = n
        if ctx.on_progress then pcall(ctx.on_progress, n, total) end
    end

    local function run(fn)
        if finished then return end
        if stop_reason then return finish(nil, stop_reason) end
        local ok, err = pcall(fn)
        if not ok then
            if finished then
                log("error after finishing: " .. tostring(err))
            else
                finish(nil, "internal: " .. tostring(err))
            end
        end
    end

    local function nextStep(fn)
        if finished then return end
        deps.schedule(function() run(fn) end, 0)
    end

    -- Runs fn as a step `seconds` from now. Until then the job is waiting,
    -- and stop() ends it at once.
    local function waitThen(seconds, fn)
        if finished then return end
        local w
        w = function()
            if waiting ~= w then return end
            waiting = nil
            run(fn)
        end
        waiting = w
        deps.schedule(w, seconds)
    end

    -- Fetches first..last with the retry policy above. On success calls
    -- cont(body, meta) in the same step as the attempt that worked; on a final
    -- failure ends the job. The first attempt is made in the calling step.
    local function fetchRange(first, last, cont)
        local failures, limited = 0, 0
        local function attempt()
            if not deps.online() then return finish(nil, "offline") end
            local f0 = deps.clock()
            local body, m, retry = deps.fetch(ctx.url, first, last, ctx.username, ctx.password, validator)
            local took = deps.clock() - f0
            T.fetch, T.requests = T.fetch + took, T.requests + 1
            if (last - (first or 0) + 1) < 262144 then T.small, T.small_secs = T.small + 1, T.small_secs + took end
            if body then
                T.bytes = T.bytes + #body
                return cont(body, m)
            end
            local kind = type(retry) == "table" and retry.kind or nil
            if kind == "ratelimit" then
                limited = limited + 1
                if limited > M.MAX_RATE_LIMITED then return finish(nil, m) end
                local after = tonumber(retry.after)
                if not after or after ~= after or after < 0 then after = M.RATE_LIMIT_WAIT end
                if after > M.MAX_RATE_LIMIT_WAIT then after = M.MAX_RATE_LIMIT_WAIT end
                log("rate limited, retrying in " .. after .. " s")
                return waitThen(after, attempt)
            elseif kind == "network" then
                failures = failures + 1
                if failures >= M.MAX_ATTEMPTS then return finish(nil, m) end
                local after = M.RETRY_WAITS[failures] or M.RETRY_WAITS[#M.RETRY_WAITS]
                log("request failed (" .. tostring(m) .. "), retrying in " .. after .. " s")
                return waitThen(after, attempt)
            end
            return finish(nil, m)
        end
        attempt()
    end

    -- A 206 that doesn't match the file we started with.
    local function changed(m)
        if m.total ~= total then return true end
        if meta.etag then return m.etag ~= nil and m.etag ~= meta.etag end
        if meta.last_modified then
            return m.last_modified ~= nil and m.last_modified ~= meta.last_modified
        end
        return false
    end

    local function putFile(name, data)
        local path = work .. "/" .. name
        local tmp = path .. ".tmp"
        local ok, err = fs.write(tmp, data)
        if not ok then error("write " .. name .. ": " .. tostring(err), 0) end
        ok, err = fs.rename(tmp, path)
        if not ok then error("rename " .. name .. ": " .. tostring(err), 0) end
    end

    local function mustWrite(name, data)
        local t0 = deps.clock()
        local ok, err = pcall(putFile, name, data)
        T.write = T.write + (deps.clock() - t0)
        if not ok then error(err, 0) end
    end

    local function saveState()
        local t0 = deps.clock()
        local ok, err = pcall(function() putFile(M.STATE_FILE, state.serialize(st)) end)
        T.state, T.saves = T.state + (deps.clock() - t0), T.saves + 1
        if not ok then error(err, 0) end
    end

    local function removeFailure(index)
        for k = #st.failures, 1, -1 do
            if st.failures[k] == index then table.remove(st.failures, k) end
        end
    end

    local function entryDone(e)
        if e.index then return state.isDone(st, e.index) end
        return st.extra ~= nil
    end

    local function batchDone(b)
        for _, e in ipairs(b.entries) do
            if not entryDone(e) then return false end
        end
        return true
    end

    -- The entry's bytes (inflated) out of the batch body that starts at
    -- file offset `first`.
    local function entryData(body, first, e)
        local i0 = deps.clock()
        local data, err, why = extractEntry(body, first, e, deps.inflate)
        if e.method == 8 then T.inflate = T.inflate + (deps.clock() - i0) end
        if why then log(why) end
        return data, err
    end

    -- Records a page whose files are all in place: done, and saved.
    local function recordPage(e, names, failed)
        removeFailure(e.index)
        if failed then state.addFailure(st, e.index) end
        st.files[e.index] = names
        state.markDone(st, e.index, #names)
        saveState()
    end

    -- Writes a converted page's outputs: NNNN.jpg, or NNNNa.jpg, NNNNb.jpg...
    local function writeOutputs(index, outs)
        local names = outputNames(index, #outs)
        for k, s in ipairs(outs) do mustWrite(names[k], s) end
        return names
    end

    local function processPage(e, data)
        local c0 = deps.clock()
        local outs, failed, msg = generalOutputs(e.index, data, convert, deps.probe, eff, bw, bh)
        if convert then T.convert = T.convert + (deps.clock() - c0) end
        if msg then log(msg) end
        local names
        if outs then
            names = writeOutputs(e.index, outs)
        else
            names = {}
            names[1] = copyName(e)
            mustWrite(names[1], data)
        end
        data, outs = nil, nil
        recordPage(e, names, failed)
        -- Page strings are large and short-lived, and the device has little
        -- memory: collect now instead of when the collector gets round to it.
        collect()
    end

    -- Reads a PNG row by row through deps.shrink, a slice a step, then
    -- encodes it in one more step, and calls done(outs), or done(nil, err,
    -- opened): opened is false when the reader refused the page from its
    -- header. src is a path, or { bytes = string } for a page in memory.
    -- Each slice is aimed at SHRINK_SLICE_SECONDS: it starts at
    -- SHRINK_SLICE_BYTES of image data and the row count follows the time
    -- the last slice took (at most halved or doubled a step; unchanged when
    -- the clock didn't move, as in the tests).
    local function runShrink(src, index, verbose, done)
        local o0 = deps.clock()
        local okc, obj, err = pcall(deps.shrink, src, eff, bw, bh, eff.grayscale)
        T.shrink = T.shrink + (deps.clock() - o0)
        if not okc then obj, err = nil, obj end
        if not obj then return done(nil, err, false) end
        shrinking = obj
        local t0 = deps.clock()
        if verbose then
            log(string.format("page %d: %dx%d PNG, shrinking row by row at 1/%d to %dx%d",
                index, obj.w, obj.h, obj.k, obj.rw, obj.rh))
        end
        local rows = math.max(1, math.floor(M.SHRINK_SLICE_BYTES / math.max(1, obj.row_bytes or 1)))
        local slice, encode
        slice = function()
            local s0 = deps.clock()
            local okp, res, serr = pcall(obj.step, obj, rows)
            local took = deps.clock() - s0
            T.shrink, T.slices = T.shrink + took, T.slices + 1
            if not okp then res, serr = nil, res end
            if res == nil then
                shrinking = nil
                pcall(obj.close, obj)
                return done(nil, serr or "PNG reader failed", true)
            end
            if took > 0 then
                local want = math.floor(rows * M.SHRINK_SLICE_SECONDS / took)
                rows = math.max(math.max(1, math.floor(rows / 2)), math.min(rows * 2, want))
            end
            if res then return nextStep(encode) end
            nextStep(slice)
        end
        encode = function()
            local e0 = deps.clock()
            local outs, eerr = validOutputs(pcall(obj.finish, obj))
            T.shrink = T.shrink + (deps.clock() - e0)
            shrinking = nil
            pcall(obj.close, obj)
            if outs then
                local secs = deps.clock() - t0
                shrunk.pages, shrunk.seconds = shrunk.pages + 1, shrunk.seconds + secs
                if verbose then
                    log(string.format("page %d: shrunk in %.1f s to %s", index, secs, sizesKB(outs)))
                end
            end
            done(outs, eerr, true)
        end
        nextStep(slice)
    end

    local function processExtra(e, data)
        mustWrite(M.COMIC_INFO, data)
        st.extra = true
        saveState()
    end

    local stepTail, stepDirectory, stepPrepare, stepBatch, stepEntry, stepPack, dispatch
    local stepStream, streamPiece, endStream, afterStreamed

    local afterTail, afterDirectory, afterBatch

    stepTail = function()
        fetchRange(nil, M.TAIL_BYTES, afterTail)
    end

    afterTail = function(body, m)
        meta, total = m, m.total
        handle.total = total
        validator = m.etag or m.last_modified
        fetched = #body
        progress(fetched)
        local info, err = zipindex.parseTail(body, total)
        body = nil
        if not info then return finish(nil, err) end
        if info.cd_bytes then
            local cd = info.cd_bytes
            info.cd_bytes = nil
            return nextStep(function() stepPrepare(info, cd) end)
        end
        nextStep(function() stepDirectory(info) end)
    end

    stepDirectory = function(info)
        fetchRange(info.cd_offset, info.cd_offset + info.cd_size - 1, function(body, m)
            afterDirectory(info, body, m)
        end)
    end

    afterDirectory = function(info, body, m)
        if changed(m) then return finish(nil, "changed") end
        fetched = fetched + #body
        progress(fetched)
        nextStep(function() stepPrepare(info, body) end)
    end

    stepPrepare = function(info, cd)
        local entries, err = zipindex.parseDirectory(cd, info.count)
        cd = nil
        if not entries then return finish(nil, err) end
        local p, perr = planner.plan(entries, info.cd_offset, M.MAX_BATCH, M.MAX_ENTRY, M.MAX_INFLATE)
        if not p then return finish(nil, perr) end
        plan = p
        handle.page_count = #plan.pages

        local sw, sh, is_color = deps.screen()
        eff = settings_mod.effective(ctx.settings, is_color)
        bw, bh = sizing.box(sw, sh, eff.size)

        -- Resume when the work folder's state matches; otherwise start over.
        local old
        if fs.exists(state_path) then old = state.parse(fs.read(state_path)) end
        local resumed = false
        if old and old.page_count == #plan.pages then
            local ok, why = state.canResume(old, ctx.url, total, validator, eff)
            if ok then resumed = true else log("starting over: " .. why) end
        elseif old then
            log("starting over: the page count changed")
        end
        if resumed then
            st = old
            if type(st.files) ~= "table" then st.files = {} end
            -- A page counts as done only while all its files are there.
            local done_now = {}
            for idx in pairs(st.done) do done_now[#done_now + 1] = idx end
            for _, idx in ipairs(done_now) do
                local names, good = st.files[idx], true
                if type(names) ~= "table" or #names == 0 then
                    good = false
                else
                    for _, n in ipairs(names) do
                        if type(n) ~= "string" or not fs.exists(work .. "/" .. n) then good = false end
                    end
                end
                if not good then
                    st.done[idx], st.files[idx] = nil, nil
                    removeFailure(idx)
                end
            end
            if st.extra == true and not fs.exists(work .. "/" .. M.COMIC_INFO) then st.extra = nil end
        else
            if fs.exists(work) then fs.removeTree(work) end
            st = state.new(ctx.url, total, validator, eff, #plan.pages)
            st.files = {}
        end

        local done_count = 0
        for _ in pairs(st.done) do done_count = done_count + 1 end
        local estimate = sizing.estimateBytes(#plan.pages, bw, bh, eff.quality, eff.grayscale)
        local credit = math.floor(estimate * done_count / #plan.pages)
        -- The pages and the packed file live in the work folder's filesystem;
        -- the finished file needs room at the destination too. With no work
        -- root they are the same folder, and 2 x estimate covers both.
        local ok, needed, free
        if work_root then
            local rok, rerr = fs.mkdir(work_root)
            if not rok then error("mkdir: " .. tostring(rerr), 0) end
            ok, needed, free = M.freeSpaceOk(work_root, estimate, fs, credit)
            if ok then ok, needed, free = M.freeSpaceOk(dirOf(ctx.dest_path), estimate, fs, 0, 1) end
        else
            ok, needed, free = M.freeSpaceOk(dirOf(ctx.dest_path), estimate, fs, credit)
        end
        if not ok then return finish(nil, "space", { needed = needed, free = free }) end

        local mok, merr = fs.mkdir(work)
        if not mok then error("mkdir: " .. tostring(merr), 0) end
        -- Whatever a killed worker of an earlier run left half-written.
        cleanWorkerFiles()
        saveState()
        log((resumed and "resuming " or "starting ") .. state.urlForLog(ctx.url) .. ", "
            .. done_count .. " of " .. #plan.pages .. " pages done"
            .. (convert and "" or ", no converter: pages copied unchanged"))
        if convert and deps.spawn and M.WORKERS >= 1 then
            use_workers = true
            tools = { fs = fs, inflate = deps.inflate, convert = convert, probe = deps.probe,
                      shrink = deps.shrink, readBig = deps.readBig, clock = deps.clock,
                      cpuClock = deps.cpuClock }
            log("converting in up to " .. M.WORKERS .. " worker process(es)")
        end

        for _, b in ipairs(plan.batches) do
            if batchDone(b) then fetched = fetched + (b.last - b.first + 1) end
        end
        progress(fetched)
        batch_i = 1
        nextStep(stepBatch)
    end

    stepBatch = function()
        if use_workers then return dispatch() end
        while plan.batches[batch_i] and batchDone(plan.batches[batch_i]) do batch_i = batch_i + 1 end
        local b = plan.batches[batch_i]
        if not b then return nextStep(stepPack) end
        -- The planner gives an oversized entry a batch of its own.
        if b.entries[1].passthrough then return stepStream(b) end
        fetchRange(b.first, b.last, function(body, m) afterBatch(b, body, m) end)
    end

    -- An oversized entry, b's only one: see the header. stream = { b, e,
    -- name, tmp, opened, written, inflater, data_first, data_last }.
    -- With workers, s.counted says its bytes are in `fetched` already and
    -- s.after replaces the move to the next batch.
    stepStream = function(b)
        local e = b.entries[1]
        local s
        local function nextBatch()
            if not (s and s.counted) then
                fetched = fetched + (b.last - b.first + 1)
                progress(fetched)
            end
            if s and s.after then return s.after() end
            batch_i = batch_i + 1
            nextStep(stepBatch)
        end
        if not e.index then
            -- An absurdly large ComicInfo.xml: one is written instead.
            st.extra = "skipped"
            saveState()
            return nextBatch()
        end
        local name = copyName(e)
        stream = { b = b, e = e, name = name, tmp = work .. "/" .. name .. ".tmp",
                   opened = false, written = 0, next_batch = nextBatch }
        s = stream
        -- An earlier run streamed this page whole (the file gets its name
        -- only once complete) and was stopped before the page was done,
        -- most likely while converting it: use it again.
        local path = work .. "/" .. name
        if fs.exists(path) and fs.size and fs.size(path) == e.usize then
            log("page " .. e.index .. " was streamed to disk by an earlier run: used again")
            return afterStreamed(stream)
        end
        -- What the page will take on disk is the file's own claim (usize
        -- caps what the inflater writes): it must fit, with the usual
        -- reserve, before any of it is written (added 2026-12-10).
        local sok, needed, free = M.freeSpaceOk(work, e.method == 8 and e.usize or e.csize, fs, 0, 1)
        if not sok then
            return finish(nil, "space", { needed = needed, free = free })
        end
        if e.method == 8 then
            local inf, ierr = deps.inflater(e.usize)
            if not inf then
                log("inflate failed for page " .. e.index .. ": " .. tostring(ierr))
                return finish(nil, "unsupported")
            end
            stream.inflater = inf
        end
        if e.csize > M.MAX_ENTRY then
            log(string.format("page %d is %.1f MB, over the %d MB limit: streamed to disk",
                e.index, e.csize / 1048576, M.MAX_ENTRY / 1048576))
        else
            log(string.format("page %d inflates to %.1f MB, over the %d MB limit: streamed to disk",
                e.index, e.usize / 1048576, M.MAX_INFLATE / 1048576))
        end
        local last = math.min(b.first + M.MAX_BATCH - 1, b.last)
        fetchRange(b.first, last, function(body, m) streamPiece(b.first, last, body, m) end)
    end

    -- Writes one piece of output to the .tmp: the first replaces whatever
    -- an earlier run left there.
    local function streamPut(piece)
        local s = stream
        local ok, err
        local w0 = deps.clock()
        if s.opened then
            ok, err = fs.append(s.tmp, piece)
        else
            ok, err = fs.write(s.tmp, piece)
        end
        T.write = T.write + (deps.clock() - w0)
        if not ok then
            s.write_err = "write " .. s.name .. ": " .. tostring(err)
            return nil, s.write_err
        end
        s.opened = true
        s.written = s.written + #piece
        return true
    end

    -- The bytes first..last of the file have arrived.
    streamPiece = function(first, last, body, m)
        if changed(m) then return finish(nil, "changed") end
        local s = stream
        local data
        if not s.data_first then
            -- The first piece starts with the local header.
            local ds, err = zipindex.dataStart(body, 1)
            if not ds then return finish(nil, err) end
            s.data_first = first + ds - 1
            s.data_last = s.data_first + s.e.csize - 1
            if s.data_last > s.b.last then return finish(nil, "truncated") end
            data = body:sub(ds, math.min(#body, ds + s.e.csize - 1))
        else
            data = body
        end
        body = nil
        progress(fetched + (last - s.b.first + 1))
        if s.inflater then
            -- the writes it makes count as write, the rest as inflate
            local i0, w0 = deps.clock(), T.write
            local ok, err = s.inflater:feed(data, streamPut)
            T.inflate = T.inflate + (deps.clock() - i0) - (T.write - w0)
            if not ok then
                if s.write_err then error(s.write_err, 0) end
                log("inflate failed for page " .. s.e.index .. ": " .. tostring(err))
                return finish(nil, "unsupported")
            end
        elseif #data > 0 then
            local ok = streamPut(data)
            if not ok then error(s.write_err, 0) end
        end
        data = nil
        local nxt = math.min(last, s.data_last) + 1
        if nxt > s.data_last then return nextStep(endStream) end
        local nlast = math.min(nxt + M.MAX_BATCH - 1, s.data_last)
        nextStep(function()
            fetchRange(nxt, nlast, function(b2, m2) streamPiece(nxt, nlast, b2, m2) end)
        end)
    end

    endStream = function()
        local s = stream
        if s.inflater then
            local i0, w0 = deps.clock(), T.write
            local ok, err = s.inflater:finish()
            T.inflate = T.inflate + (deps.clock() - i0) - (T.write - w0)
            s.inflater:close()
            s.inflater = nil
            if not ok then
                log("inflate failed for page " .. s.e.index .. ": " .. tostring(err))
                return finish(nil, "unsupported")
            end
        elseif s.written ~= s.e.csize then
            return finish(nil, "truncated")
        end
        if not s.opened and not streamPut("") then error(s.write_err, 0) end
        local r0 = deps.clock()
        local ok, err = fs.rename(s.tmp, work .. "/" .. s.name)
        T.write = T.write + (deps.clock() - r0)
        if not ok then error("rename " .. s.name .. ": " .. tostring(err), 0) end
        afterStreamed(s)
    end

    -- The page ends as the streamed file, copied through unchanged.
    local function keepStreamed(s, why)
        if why then log("page " .. s.e.index .. " copied unchanged: " .. tostring(why)) end
        stream = nil
        recordPage(s.e, { s.name }, true)
        if s.from_worker then collectIfGrown() else collect() end
        s.next_batch()
    end

    -- The page converted: outputs written under processPage's names, the
    -- page recorded, then the streamed original removed (unless an output
    -- took its name).
    local function recordConverted(s, names)
        local keep_original = false
        for _, n in ipairs(names) do
            if n == s.name then keep_original = true end
        end
        stream = nil
        recordPage(s.e, names, false)
        if not keep_original then fs.remove(work .. "/" .. s.name) end
        if s.from_worker then collectIfGrown() else collect() end
        s.next_batch()
    end

    local function keepConverted(s, outs)
        recordConverted(s, writeOutputs(s.e.index, outs))
    end

    -- A big PNG, reduced row by row in slices (see the header).
    local function shrinkPng(s, path)
        runShrink(path, s.e.index, true, function(outs, err)
            if outs then return keepConverted(s, outs) end
            keepStreamed(s, err)
        end)
    end

    -- A big JPEG, read back whole and decoded at a reduced size.
    local function convertBigJpeg(s, path)
        local size = fs.size and fs.size(path)
        if not size or size > M.MAX_BIG_JPEG then
            return keepStreamed(s, string.format("JPEG over %d MB", M.MAX_BIG_JPEG / 1048576))
        end
        local t0 = deps.clock()
        local data, rerr = deps.readBig(path)
        if type(data) ~= "string" or #data ~= size then return keepStreamed(s, rerr or "read back failed") end
        local outs, cerr = validOutputs(pcall(convert, data, eff, bw, bh, eff.grayscale, { fast_only = true }))
        T.convert = T.convert + (deps.clock() - t0)   -- the read back counts too
        data = nil
        if not outs then return keepStreamed(s, cerr) end
        log(string.format("page %d: big JPEG converted in %.1f s to %s", s.e.index, deps.clock() - t0, sizesKB(outs)))
        keepConverted(s, outs)
    end

    -- The page is whole at work/<name>: convert it if that is safe, else
    -- keep it as it is. With workers (and `here` not set) the conversion is
    -- handed to a worker: the stream's bytes count as fetched now, and the
    -- dispatcher takes over.
    afterStreamed = function(s, here)
        local path = work .. "/" .. s.name
        if not convert then return keepStreamed(s, "no converter") end
        local head = fs.head and fs.head(path, 64)
        local fmt
        if type(head) == "string" and head:sub(1, 8) == PNG_SIG and deps.shrink then
            fmt = "png"
        elseif type(head) == "string" and head:sub(1, 3) == "\255\216\255" then
            fmt = "jpeg"
        end
        if fmt and use_workers and not here then
            fetched = fetched + (s.b.last - s.b.first + 1)
            progress(fetched)
            s.counted = true
            batch_i = batch_i + 1
            stream = nil
            pending = { kind = "file", s = s, fmt = fmt }
            return nextStep(stepBatch)
        end
        if fmt == "png" then
            return nextStep(function() shrinkPng(s, path) end)
        elseif fmt == "jpeg" then
            return nextStep(function() convertBigJpeg(s, path) end)
        end
        keepStreamed(s, "not a PNG or JPEG it can convert from disk")
    end

    afterBatch = function(b, body, m)
        if changed(m) then return finish(nil, "changed") end
        fetched = fetched + (b.last - b.first + 1)
        progress(fetched)
        if use_workers then
            -- The extras are written here and now; the pages wait for a worker.
            batch_i = batch_i + 1
            local pages = {}
            for _, e in ipairs(b.entries) do
                if not entryDone(e) then
                    if e.index then
                        pages[#pages + 1] = e
                    else
                        local data, err = entryData(body, b.first, e)
                        if not data then return finish(nil, err) end
                        processExtra(e, data)
                    end
                end
            end
            if #pages > 0 then pending = { kind = "batch", b = b, body = body, pages = pages } end
            return nextStep(stepBatch)
        end
        cur = { batch = b, body = body, i = 1 }
        nextStep(stepEntry)
    end

    -- The entry at cur.i is finished: on to the next, or the next batch
    -- (or, for a batch redone after a worker, back to the dispatcher).
    local function afterEntry()
        local b = cur.batch
        cur.i = cur.i + 1
        if cur.i > #b.entries then
            local after = cur.after
            cur = nil   -- drop the batch's bytes
            if after then return after() end
            batch_i = batch_i + 1
            return nextStep(stepBatch)
        end
        nextStep(stepEntry)
    end

    -- A PNG page from the batch, read row by row from memory (see M.ROUTING).
    -- The batch waits; data stays referenced until the reader is done.
    local function shrinkEntry(e, data)
        runShrink({ bytes = data }, e.index, false, function(outs, err, opened)
            if outs then
                recordPage(e, writeOutputs(e.index, outs), false)
            elseif not opened then
                -- refused from its header: the general path decides, as before
                processPage(e, data)
            else
                log("page " .. e.index .. " copied unchanged: " .. tostring(err))
                local name = copyName(e)
                mustWrite(name, data)
                recordPage(e, { name }, true)
            end
            data = nil
            collect()
            afterEntry()
        end)
    end

    stepEntry = function()
        local b = cur.batch
        local e = b.entries[cur.i]
        while e and entryDone(e) do
            cur.i = cur.i + 1
            e = b.entries[cur.i]
        end
        if e then
            local data, err = entryData(cur.body, b.first, e)
            if not data then return finish(nil, err) end
            -- The batch's last entry: its bytes are out, so let the batch go
            -- before the page is decoded.
            if cur.i >= #b.entries then cur.body = nil end
            if e.index and convert and deps.shrink and data:sub(1, 8) == PNG_SIG then
                return shrinkEntry(e, data)
            end
            if e.index then processPage(e, data) else processExtra(e, data) end
            data = nil
            return afterEntry()
        end
        cur.i = #b.entries   -- nothing left: afterEntry moves on
        afterEntry()
    end

    ------------------------------------------------------------------------
    -- Workers (see the header)
    ------------------------------------------------------------------------

    local function pagesOf(t)
        if t.kind == "file" then return "page " .. t.s.e.index end
        local a, z = t.pages[1].index, t.pages[#t.pages].index
        return a == z and ("page " .. a) or ("pages " .. a .. "-" .. z)
    end

    -- Hands t to a new child. false when it can't be started: workers are
    -- then off for the rest of the job.
    local function spawnTask(t)
        worker_n = worker_n + 1
        t.result = work .. "/worker-" .. worker_n .. ".result"
        local task = { kind = t.kind, work = work, result = t.result, eff = eff, bw = bw, bh = bh }
        local bytes
        if t.kind == "batch" then
            task.body, task.first, task.entries = t.body, t.b.first, t.pages
            bytes = 0
            for _, e in ipairs(t.pages) do bytes = bytes + e.csize end
        else
            task.path, task.entry, task.name = work .. "/" .. t.s.name, t.s.e, t.s.name
            task.format, task.max_big_jpeg = t.fmt, M.MAX_BIG_JPEG
            bytes = t.s.e.usize
        end
        local child_tools = tools
        local ok, h, err = pcall(deps.spawn, function() M.runWorker(task, child_tools) end)
        if not ok or not h then
            workers_off = true
            log("could not start a worker (" .. oneLine(ok and err or h) .. "): converting here from now on")
            return false
        end
        t.h = h
        t.deadline = deps.clock() + M.WORKER_TIMEOUT + M.WORKER_TIMEOUT_PER_MB * bytes / 1048576
        running[#running + 1] = t
        T.workers = T.workers + 1
        return true
    end

    -- A page's files as the worker said it wrote them, each there at its
    -- size; deferred ones renamed into place. The names, or nil.
    local function claimFiles(p)
        for k, n in ipairs(p.names) do
            local path = work .. "/" .. n .. (p.defer[k] and WTMP or "")
            local size = fs.size and fs.size(path)
            if size == nil or size ~= p.sizes[k] or (size == 0 and not p.failed) then return nil end
        end
        for k, n in ipairs(p.names) do
            if p.defer[k] then
                local ok = fs.rename(work .. "/" .. n .. WTMP, work .. "/" .. n)
                if not ok then return nil end
            end
        end
        return p.names
    end

    local function workerFailed(t, why)
        T.worker_fail = T.worker_fail + 1
        log("worker for " .. pagesOf(t) .. " " .. why .. ": doing them here")
        redo[#redo + 1] = t
        if T.worker_fail >= M.MAX_WORKER_FAILURES and not workers_off then
            workers_off = true
            log(T.worker_fail .. " workers failed: converting here from now on")
        end
    end

    -- A finished (or killed: ignore) worker's pages, recorded as the
    -- in-process path records them; what it didn't finish goes to redo.
    local function applyResult(t, ignore)
        local res = (not ignore) and M.parseResult(fs.read(t.result)) or nil
        fs.remove(t.result)
        if res then
            T.worker_secs = T.worker_secs + res.seconds
            T.worker_cpu = T.worker_cpu + res.cpu
            for _, m in ipairs(res.logs) do log(m) end
        end
        local function took(p)
            if p.secs then shrunk.pages, shrunk.seconds = shrunk.pages + 1, shrunk.seconds + p.secs end
        end
        if t.kind == "file" then
            local s, idx = t.s, t.s.e.index
            local p = res and res.pages[idx]
            local names = p and claimFiles(p)
            if names or (res and res.copies[idx]) then
                s.after = function() end   -- the dispatcher goes on by itself
                s.from_worker = true
                if names then
                    took(p)
                    return recordConverted(s, names)
                end
                return keepStreamed(s, res.copies[idx])
            end
            return workerFailed(t, ignore and "took too long" or "left no result")
        end
        local left = 0
        for _, e in ipairs(t.pages) do
            if res and res.errors[e.index] then return finish(nil, res.errors[e.index]) end
            local p = res and res.pages[e.index]
            local names = p and claimFiles(p)
            if names then
                took(p)
                recordPage(e, names, p.failed)
            else
                left = left + 1
            end
        end
        if left > 0 then
            return workerFailed(t, ignore and "took too long" or
                (res and ("left " .. left .. " page(s) unfinished") or "left no result"))
        end
        t.body = nil
        -- The parent converts nothing here: collect only once the heap has
        -- grown by PARENT_GC_GROW (see the header).
        collectIfGrown()
    end

    -- Reaps the children that are done and applies their results; kills
    -- the ones past their time.
    local function pollWorkers()
        local i = 1
        while i <= #running do
            local t = running[i]
            local okr, done = pcall(deps.reap, t.h)
            if okr and done then
                table.remove(running, i)
                applyResult(t)
                if finished then return end
            elseif not okr or deps.clock() > t.deadline then
                table.remove(running, i)
                pcall(deps.terminate, t.h)
                pcall(deps.reap, t.h, true)
                applyResult(t, true)
                if finished then return end
            else
                i = i + 1
            end
        end
    end

    -- A task done by the in-process path after all; back to the dispatcher after.
    local function runHere(t)
        T.inproc = T.inproc + 1
        if t.kind == "batch" then
            cur = { batch = t.b, body = t.body, i = 1, after = function() nextStep(stepBatch) end }
            t.body = nil
            return nextStep(stepEntry)
        end
        local s = t.s
        if not (fs.size and fs.size(work .. "/" .. s.name) == s.e.usize) then
            return finish(nil, "page " .. s.e.index .. " streamed to disk went missing")
        end
        s.after = function() nextStep(stepBatch) end
        stream = s
        afterStreamed(s, true)
    end

    -- One step of the job with workers: see the header.
    dispatch = function()
        pollWorkers()
        if finished then return end
        if #redo > 0 then return runHere(table.remove(redo, 1)) end
        if pending and (workers_off or #running < M.WORKERS) then
            local t = pending
            pending = nil
            if workers_off or not spawnTask(t) then return runHere(t) end
            return nextStep(stepBatch)
        end
        while plan.batches[batch_i] and batchDone(plan.batches[batch_i]) do batch_i = batch_i + 1 end
        local b = plan.batches[batch_i]
        if b and not pending then
            if b.entries[1].passthrough then return stepStream(b) end
            return fetchRange(b.first, b.last, function(body, m) afterBatch(b, body, m) end)
        end
        if #running > 0 then
            local w0 = deps.clock()
            return waitThen(M.WORKER_POLL, function()
                T.wait = T.wait + (deps.clock() - w0)
                dispatch()
            end)
        end
        if not b and not pending then return nextStep(stepPack) end
        error("worker dispatch has nothing to do", 0)
    end

    -- For the tests: workers running, and batch bodies the job holds.
    function handle._workerStats()
        local bodies = (cur and cur.body) and 1 or 0
        for _, t in ipairs(running) do if t.body then bodies = bodies + 1 end end
        for _, t in ipairs(redo) do if t.body then bodies = bodies + 1 end end
        if pending and pending.body then bodies = bodies + 1 end
        return #running, bodies
    end

    stepPack = function()
        local names = {}
        for _, p in ipairs(plan.pages) do
            for _, n in ipairs(st.files[p.index]) do names[#names + 1] = n end
        end
        if st.extra ~= true then
            mustWrite(M.COMIC_INFO, state.comicInfoXml(ctx.title, ctx.authors, ctx.series, ctx.number))
        end
        local out = work .. "/" .. M.PACK_FILE
        if fs.exists(out) then fs.remove(out) end
        -- With workers the parent has collected only now and then: once
        -- more before the pack reads the pages.
        if use_workers then collect() end
        local p0 = deps.clock()
        local ok, err = deps.pack(work, names, { M.COMIC_INFO }, out)
        T.pack = T.pack + (deps.clock() - p0)
        if not ok then
            if fs.exists(out) then fs.remove(out) end
            return finish(nil, "pack: " .. tostring(err))
        end
        local m0 = deps.clock()
        local rok, rerr = fs.move(out, ctx.dest_path)
        T.move = T.move + (deps.clock() - m0)
        if not rok then return finish(nil, "pack: " .. tostring(rerr)) end
        fs.removeTree(work)
        progress(total)
        finish(ctx.dest_path, nil)
    end

    -- Ends the job with `reason`: at the next step, or now if it is waiting.
    local function stop(reason)
        if finished then return end
        stop_reason = stop_reason or reason
        if waiting then finish(nil, stop_reason) end
    end

    function handle:cancel() stop("cancelled") end
    function handle:suspend() stop("suspended") end
    function handle:offline() stop("offline") end

    function handle:isRunning()
        return not finished
    end

    function handle:isWaiting()
        return waiting ~= nil
    end

    -- Work folders used to sit next to the destination, where the library
    -- view listed every page. Remove one of those left by an old version, but
    -- only if it has our state file.
    if work_root then
        local old = M.workDir(ctx.dest_path)
        if fs.exists(old .. "/" .. M.STATE_FILE) then pcall(fs.removeTree, old) end
    end

    if deps.fetchReuse then
        local okr, on, why = pcall(deps.fetchReuse, ctx.url)
        if okr then
            log(on and "requests share one kept connection"
                or ("one connection per request (" .. tostring(why) .. ")"))
        end
    end

    standby_held = true
    pcall(deps.standby, true)
    local ok, err = pcall(nextStep, stepTail)
    if not ok then finish(nil, "internal: " .. tostring(err)) end
    return handle
end

return M
