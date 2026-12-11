-- Page sizing for Comic Fit. Pure Lua 5.1: no ffi, no KOReader.
-- Works out the target size of each output page, splits, decode scale (the
-- JPEG denominator, and the box factor for big PNGs read row by row), the
-- "copy unchanged" rule, and the size estimate.

local M = {}

local floor, max, min = math.floor, math.max, math.min

-- grayscale = nil means "follow the screen".
M.DEFAULTS = { size = 1, grayscale = nil, quality = 85, split = false, direction = "ltr" }

-- The screen in portrait (shorter side first), times `size`, rounded down.
function M.box(screen_w, screen_h, size)
    local short, long = min(screen_w, screen_h), max(screen_w, screen_h)
    return floor(short * size + 1e-6), floor(long * size + 1e-6)
end

-- Largest size that fits (bw x bh) and keeps the shape of (w x h); never
-- larger than the source. A wide piece is fitted to the box turned sideways.
-- Integer cross-multiplication keeps the rounding exact.
local function fit(w, h, bw, bh)
    if w > h then
        bw, bh = bh, bw
    end
    if w <= bw and h <= bh then
        return w, h
    end
    local out_w, out_h
    if bw * h <= bh * w then
        out_w = bw
        out_h = floor(h * bw / w)
    else
        out_h = bh
        out_w = floor(w * bh / h)
    end
    return max(out_w, 1), max(out_h, 1)
end

-- One output for the page, or two for a split of a wide page, in reading
-- order. x, y, w, h is the source crop (0-based); out_w, out_h its target.
function M.outputs(w, h, settings, bw, bh)
    local pieces
    if settings.split and w > h then
        local half = floor(w / 2)
        local left = { x = 0, y = 0, w = half, h = h }
        local right = { x = half, y = 0, w = w - half, h = h }
        if settings.direction == "rtl" then
            pieces = { right, left }
        else
            pieces = { left, right }
        end
    else
        pieces = { { x = 0, y = 0, w = w, h = h } }
    end
    for _, p in ipairs(pieces) do
        p.out_w, p.out_h = fit(p.w, p.h, bw, bh)
    end
    return pieces
end

-- The largest of 1, 2, 4, 8 for which the reduced source is still at least
-- the output size on both axes.
function M.jpegDenom(src_w, src_h, out_w, out_h)
    for _, d in ipairs({ 8, 4, 2 }) do
        if math.ceil(src_w / d) >= out_w and math.ceil(src_h / d) >= out_h then
            return d
        end
    end
    return 1
end

-- The largest whole k for which the source cut into k x k blocks (the last
-- ones partial, so ceil(size / k)) is still at least every output's size on
-- both axes: cf_png averages each block to one pixel while it reads. As
-- jpegDenom, but any k >= 1. cf_codec's emit rounds each crop outward, so a
-- crop of a reduced page is never smaller than ceil(crop / k), split halves
-- included: no output is ever scaled up. (Added 2026-12-10.)
function M.boxFactor(outputs)
    local function ok(k)
        for _, p in ipairs(outputs) do
            if math.ceil(p.w / k) < p.out_w or math.ceil(p.h / k) < p.out_h then return false end
        end
        return true
    end
    -- Past the largest side every block is the whole crop: stop there.
    local limit = 1
    for _, p in ipairs(outputs) do limit = max(limit, p.w, p.h) end
    local k = 1
    while k < limit and ok(k + 1) do k = k + 1 end
    return k
end

-- True when the page's own bytes can be kept: a JPEG, one output of the same
-- size, and no colour page when grayscale is on. PNG and WebP are always
-- re-encoded.
function M.canCopy(format, is_color, outputs, w, h, grayscale)
    if format ~= "jpeg" or #outputs ~= 1 then
        return false
    end
    if is_color and grayscale then
        return false
    end
    return outputs[1].out_w == w and outputs[1].out_h == h
        and outputs[1].w == w and outputs[1].h == h
end

-- Rough size of the result. Bytes per pixel is 0.10 at quality 85 gray,
-- scaled by quality / 85 and by 1.6 for colour. Task 10 replaces these with
-- measured figures.
function M.estimateBytes(page_count, bw, bh, quality, grayscale)
    local bpp = 0.10 * (quality / 85) * (grayscale and 1 or 1.6)
    return floor(page_count * bw * bh * bpp)
end

return M
