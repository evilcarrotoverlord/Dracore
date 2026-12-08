-- dlib/render.lua
--
-- Rendering library: the sub-pixel "teletext" canvas API (circles,
-- squares, battery icons - see the big comment block below) plus the
-- generic filled-button widgets and the onscreen touch keyboard that
-- both dlib/options.lua and dlib/main.lua draw with.
--
-- Loaded once from dracore.lua as:
--   local Render = dofile("dlib/render.lua")(App)
-- `App` is the shared application table (state, addButton, the
-- current text entry, etc. - see dracore.lua) - only the button
-- helpers and the keyboard actually need anything out of it; the
-- Canvas/shape-drawing API below is a pure library with no
-- dependency on App at all.
--------------------------------------------------------------------
return function(App)

local CONTENT_BG = App.CONTENT_BG
local addButton = App.addButton

--------------------------------------------------------------------
-- Sub-pixel circle renderer for CC: Tweaked
--
-- CC's font has real "teletext" mosaic glyphs at character codes
-- 128-159: each one packs a 2-wide x 3-tall grid of 6 sub-cells into
-- a single character, encoded as 128 + a 5-bit mask of the top-left,
-- top-right, mid-left, mid-right and bottom-left cells (the 6th,
-- bottom-right, can't be encoded directly - see teletextChar below).
-- That's what actually gives finer-than-character resolution in CC -
-- not a simple "half block" split. A Canvas below stores a pixel
-- buffer at 2x the column count and 3x the row count, and flattens
-- each 2x3 block down to the right teletext character + fg/bg pair.
--------------------------------------------------------------------

-- Turn a 6-cell boolean mask (tl, tr, ml, mr, bl, br) plus a fg/bg
-- colour pair into (character, textColor, backgroundColor). Codes
-- 128-159 can only represent the first 5 cells "on" directly (bottom
-- right is always "off" in those glyphs) - to get bottom-right "on"
-- as well, we invert the whole cell: swap fg/bg and use the
-- complement of the other 5 bits instead.
local function teletextChar(tl, tr, ml, mr, bl, br, fgColor, bgColor)
    local num = (tl and 1 or 0) + (tr and 2 or 0) + (ml and 4 or 0)
              + (mr and 8 or 0) + (bl and 16 or 0)
    if br then
        return string.char(128 + (31 - num)), bgColor, fgColor
    else
        return string.char(128 + num), fgColor, bgColor
    end
end

--------------------------------------------------------------------
-- Canvas: a 2x3-per-character pixel buffer
--------------------------------------------------------------------
local Canvas = {}
Canvas.__index = Canvas

-- cols/rows = number of character columns/rows on screen.
-- Pixel grid is cols*2 wide by rows*3 tall.
function Canvas.new(cols, rows)
    local self = setmetatable({}, Canvas)
    self.cols   = cols
    self.rows   = rows
    self.width  = cols * 2
    self.height = rows * 3
    self.bg     = colors.black
    self.pixels = {}
    for y = 1, self.height do
        self.pixels[y] = {}
    end
    self:clear(self.bg)
    return self
end

-- Fill every subpixel with one colour (also remembered as "the
-- background" so render() prefers it when approximating cells that
-- end up with more than 2 distinct colours in them)
function Canvas:clear(color)
    self.bg = color
    for y = 1, self.height do
        local row = self.pixels[y]
        for x = 1, self.width do
            row[x] = color
        end
    end
end

-- x: 1..width, y: 1..height, in subpixel units
function Canvas:setPixel(x, y, color)
    x = math.floor(x + 0.5)
    y = math.floor(y + 0.5)
    if x < 1 or x > self.width or y < 1 or y > self.height then return end
    self.pixels[y][x] = color
end

-- Colour that should win a fg/bg tie in render() whenever it's present
-- in a cell at all - see resolveCell below for why.
function Canvas:setPriority(color)
    self.priorityColor = color
end

function Canvas:getPixel(x, y)
    x = math.floor(x + 0.5)
    y = math.floor(y + 0.5)
    if x < 1 or x > self.width or y < 1 or y > self.height then return nil end
    return self.pixels[y][x]
end

-- Scans one CHARACTER row (1..self.rows, i.e. a group of 3 subpixel
-- rows) and returns the leftmost/rightmost character COLUMN that has
-- anything painted into it (any of its 6 subpixels differs from the
-- canvas's clear/background colour), or nil, nil if the row is
-- entirely untouched. Lets a caller find exactly where a shape drawn
-- onto this canvas actually ends up on a given row, before the canvas
-- is ever rendered to a real screen - e.g. so something drawn
-- underneath it (like a conduit wire) knows precisely which columns
-- will end up hidden once the shape is rendered on top in transparent
-- mode.
function Canvas:rowPixelBounds(charRow)
    if charRow < 1 or charRow > self.rows then return nil, nil end
    local topRow = self.pixels[charRow * 3 - 2]
    local midRow = self.pixels[charRow * 3 - 1]
    local botRow = self.pixels[charRow * 3]
    local bg = self.bg
    local left, right

    for col = 1, self.cols do
        local xl, xr = col * 2 - 1, col * 2
        if topRow[xl] ~= bg or topRow[xr] ~= bg or midRow[xl] ~= bg or midRow[xr] ~= bg
            or botRow[xl] ~= bg or botRow[xr] ~= bg then
            if not left then left = col end
            right = col
        end
    end

    return left, right
end


-- True if every one of a character cell's 6 subpixels has been painted
-- over (none are still at the canvas's background colour) - i.e.
-- there's no room left in that cell for anything else to blend into.
-- Used to tell a fully-solid boundary cell (nothing more to draw there,
-- the shape's own render will fill it entirely on its own) apart from
-- a partially-painted one (still has background to blend a wire into).
function Canvas:cellFullyPainted(charRow, col)
    if charRow < 1 or charRow > self.rows then return false end
    local topRow = self.pixels[charRow * 3 - 2]
    local midRow = self.pixels[charRow * 3 - 1]
    local botRow = self.pixels[charRow * 3]
    local bg = self.bg
    local xl, xr = col * 2 - 1, col * 2
    return topRow[xl] ~= bg and topRow[xr] ~= bg and midRow[xl] ~= bg and midRow[xr] ~= bg
        and botRow[xl] ~= bg and botRow[xr] ~= bg
end

-- A 2x3 cell can only show 2 colours at once (one fg, one bg). A thin
-- 1-subpixel outline, plus fill right up against its inner edge, means
-- some cells near the ring end up with 3 distinct colours in them
-- (a sliver of background, the ring, and fill) - more than the font
-- can represent. Resolve that by always keeping priorityColor (the
-- outline) if it's present at all, then giving the second slot to
-- whichever OTHER colour is most frequent in the cell - which near a
-- filled ring is almost always fill, not background, so what gets
-- rounded away is an invisible background sliver rather than a
-- visible black notch punched into the fill.
local function resolveCell(c1, c2, c3, c4, c5, c6, priorityColor)
    local counts, order = {}, {}
    for _, c in ipairs({ c1, c2, c3, c4, c5, c6 }) do
        if not counts[c] then order[#order + 1] = c end
        counts[c] = (counts[c] or 0) + 1
    end

    local fg
    if priorityColor and counts[priorityColor] then
        fg = priorityColor
    else
        local bestN = -1
        for _, c in ipairs(order) do
            if counts[c] > bestN then fg, bestN = c, counts[c] end
        end
    end

    local bg, bestN = fg, -1
    for _, c in ipairs(order) do
        if c ~= fg and counts[c] > bestN then bg, bestN = c, counts[c] end
    end

    return fg, bg
end

-- Resolves what a single character cell will render as - same
-- per-cell logic Canvas:render uses internally, exposed standalone so
-- a caller can ask "what will end up here?" for one cell without
-- flushing the whole canvas. Returns char, fgColor, bgColor, or
-- nothing at all if the cell is untouched (all 6 subpixels are still
-- the canvas's own background) - the same "leave target alone"
-- case Canvas:render's transparent mode skips.
function Canvas:resolvedCell(charRow, col)
    if charRow < 1 or charRow > self.rows or col < 1 or col > self.cols then return nil end
    local topRow = self.pixels[charRow * 3 - 2]
    local midRow = self.pixels[charRow * 3 - 1]
    local botRow = self.pixels[charRow * 3]
    local xl, xr = col * 2 - 1, col * 2
    local tl, tr = topRow[xl], topRow[xr]
    local ml, mr = midRow[xl], midRow[xr]
    local bl, br = botRow[xl], botRow[xr]

    if tl == self.bg and tr == self.bg and ml == self.bg and mr == self.bg
        and bl == self.bg and br == self.bg then
        return nil -- untouched
    end

    local fg, bg = resolveCell(tl, tr, ml, mr, bl, br, self.priorityColor)
    if fg == bg then
        return " ", fg, bg
    end
    local char, textColor, bgColor = teletextChar(
        tl == fg, tr == fg, ml == fg, mr == fg, bl == fg, br == fg, fg, bg)
    return char, textColor, bgColor
end

-- Patches a short run of already-rendered cells so something drawn
-- BEHIND this canvas (e.g. a conduit wire, drawn onto `target` before
-- Canvas:render ran) reads as connected to whatever this canvas just
-- painted on top of it, instead of showing a sliver of the canvas's
-- own background colour where a boundary cell only got PARTIALLY
-- painted (see Canvas:render's docs for why that happens - 6
-- differently-sourced subpixels can only ever fold down to 2 actual
-- colours, and the canvas has no idea what was drawn behind it to
-- prefer keeping).
--
-- Walks from column `fromCol` in direction `dir` (1 or -1), re-blitting
-- each cell using the SAME character/foreground this canvas already
-- rendered there (so its own outline/fill still reads exactly as
-- drawn) but swapping the background for `color` instead - stopping
-- as soon as it reaches a cell that's either untouched by this canvas
-- at all (a real gap - nothing to connect to here) or fully painted
-- with no background sliver left to fix (already solid, nothing
-- leaking through). `maxSteps` bounds how far this ever walks, so a
-- shape drawn unexpectedly thin can't have it patch its way into the
-- middle of a hollow interior.
function Canvas:stitchInto(target, rowOffset, row, col, dir, color, maxSteps)
    local charRow = row - rowOffset
    local toBlit = colors.toBlit
    local colorBlit = toBlit(color)

    for _ = 1, maxSteps do
        local char, fg, bg = self:resolvedCell(charRow, col)
        if not char then break end -- untouched here - a genuine gap, leave it alone
        if bg ~= self.bg then break end -- already solid/blended - nothing leaking through
        target.setCursorPos(col, row)
        target.blit(char, toBlit(fg), colorBlit)
        col = col + dir
    end
end

-- Flush the buffer to a term-like target (term, a window, a monitor...)
-- rowOffset lets you place the canvas starting at a given screen row.
--
-- transparent (optional): when true, any character cell whose 6
-- subpixels are ALL still the canvas's clear/background colour (i.e.
-- nothing was ever actually drawn into that cell) is skipped entirely
-- instead of being blitted as a solid background rectangle - so
-- whatever was already sitting on `target` underneath (e.g. conduit
-- wires drawn onto it before the canvas render) shows through in the
-- gaps around the shape. Cells the shape DID paint into still blit
-- normally, which is what makes the shape read as sitting in front of
-- (and hiding) anything drawn behind it - including on a cell it only
-- PARTIALLY painted, where the "background" portion becomes the
-- canvas's own background colour, not whatever was on target before
-- (there's no way to preserve that once six differently-sourced
-- subpixels get folded down to 2 blittable colours - see
-- Canvas:stitchInto in the caller for how conduit wires patch this
-- back up afterward). Default false preserves the old always-opaque
-- behaviour other callers (like the demo) rely on.
function Canvas:render(target, rowOffset, transparent)
    target    = target or term
    rowOffset = rowOffset or 0
    local toBlit = colors.toBlit

    for row = 1, self.rows do
        local topRow = self.pixels[row * 3 - 2]
        local midRow = self.pixels[row * 3 - 1]
        local botRow = self.pixels[row * 3]
        local text, fgs, bgs = {}, {}, {}

        for col = 1, self.cols do
            local xl, xr = col * 2 - 1, col * 2
            local tl, tr = topRow[xl], topRow[xr]
            local ml, mr = midRow[xl], midRow[xr]
            local bl, br = botRow[xl], botRow[xr]

            if transparent and tl == self.bg and tr == self.bg and ml == self.bg
                and mr == self.bg and bl == self.bg and br == self.bg then
                text[col] = false -- marker: cell untouched, leave target alone
            else
                local fg, bg = resolveCell(tl, tr, ml, mr, bl, br, self.priorityColor)

                local char, textColor, bgColor
                if fg == bg then
                    char, textColor, bgColor = " ", fg, bg
                else
                    char, textColor, bgColor = teletextChar(
                        tl == fg, tr == fg, ml == fg, mr == fg, bl == fg, br == fg,
                        fg, bg)
                end

                text[col] = char
                fgs[col]  = toBlit(textColor)
                bgs[col]  = toBlit(bgColor)
            end
        end

        if not transparent then
            target.setCursorPos(1, rowOffset + row)
            target.blit(table.concat(text), table.concat(fgs), table.concat(bgs))
        else
            -- Blit contiguous runs of painted cells only, so skipped
            -- (transparent) gaps in between are never touched at all.
            local col = 1
            while col <= self.cols do
                if text[col] == false then
                    col = col + 1
                else
                    local startCol = col
                    local t, f, b = {}, {}, {}
                    while col <= self.cols and text[col] ~= false do
                        t[#t + 1] = text[col]
                        f[#f + 1] = fgs[col]
                        b[#b + 1] = bgs[col]
                        col = col + 1
                    end
                    target.setCursorPos(startCol, rowOffset + row)
                    target.blit(table.concat(t), table.concat(f), table.concat(b))
                end
            end
        end
    end
end

-- Ring thickness, in subpixels. Kept at least 2 at all times (not just
-- near 100% fill): a 1px ring leaves a lot of boundary cells only
-- partially covered, which is what conduit wires touching the shape
-- rely on being rare (see drawConduitSlots in battery_manager.lua) - a
-- consistently thicker ring means most boundary cells are fully
-- painted, so a wire simply stops next to a solid ring cell instead of
-- needing to blend into a mixed one.
local function ringThicknessFor(percentage)
    if percentage <= 80 then
        return 2
    end
    return 2 + (percentage - 80) / 20 * 1.5 -- ramps 2 -> 3.5 as pct goes 80 -> 100
end

--------------------------------------------------------------------
-- The render function: draws a circle onto a Canvas
--
--   canvas     : Canvas to draw into
--   x, y       : centre position, in subpixel coordinates
--   radius     : radius, in subpixel units
--   color1     : outline colour (1px wide ring, thickening slightly as
--                percentage approaches 100 - see ringThicknessFor)
--   percentage : 0-100, how "full" the circle is, BY AREA
--   color2     : fill colour
--------------------------------------------------------------------
local function drawCircle(canvas, x, y, radius, color1, percentage, color2)
    percentage = math.max(0, math.min(100, percentage or 0))

    -- Fill should grow, by area, up to the ring's INNER edge - not all
    -- the way to the outer radius - otherwise the fill disk and the
    -- ring would claim the exact same pixels.
    local thickness = ringThicknessFor(percentage)
    local ringInner = math.max(radius - thickness, 0)
    local fillRadius = ringInner * math.sqrt(percentage / 100)
    local fillRadiusSq = fillRadius * fillRadius

    -- Make sure the outline never loses a fg/bg tie against the fill or
    -- background inside a shared character cell (see resolveCell).
    canvas:setPriority(color1)

    local minX = math.max(1, math.floor(x - radius - 1))
    local maxX = math.min(canvas.width, math.ceil(x + radius + 1))
    local minY = math.max(1, math.floor(y - radius - 1))
    local maxY = math.min(canvas.height, math.ceil(y + radius + 1))

    -- 1) Fill: plain disk test, up to fillRadius. percentage == 0 must
    -- mean *no* fill at all - without this guard, the single centre
    -- pixel (distance exactly 0) still passes a "<= 0" test and leaves
    -- a stray dot even at 0%.
    if percentage > 0 then
        for py = minY, maxY do
            local dy = py - y
            for px = minX, maxX do
                local dx = px - x
                if dx * dx + dy * dy <= fillRadiusSq then
                    canvas:setPixel(px, py, color2)
                end
            end
        end
    end

    -- 2) Outline: test every candidate pixel against the ring band
    -- directly (rather than only the handful of pixels an exact-boundary
    -- sweep would hit) so nothing gets skipped, then draw last so it
    -- always sits on top of the fill.
    for py = minY, maxY do
        local dy = py - y
        for px = minX, maxX do
            local dx = px - x
            local dist = math.sqrt(dx * dx + dy * dy)
            if dist <= radius and dist > radius - thickness then
                canvas:setPixel(px, py, color1)
            end
        end
    end
end

--------------------------------------------------------------------
-- Square: outline AND fill both use 2x2-subpixel blocks, for a
-- consistent "chunky pixel" look. Fill is NOT area-based like the
-- circle - it's stacked one row (line) of blocks at a time starting at
-- the bottom-left corner, filling left-to-right along each line before
-- moving up to the next one, until it reaches the top-right corner at
-- 100%.
--
--   size: half-width, so the square is size*2 across (kept the same
--         "radius-like" meaning as the circle's radius for a
--         consistent x, y, size, color1, percentage, color2 call shape)
--------------------------------------------------------------------
local BLOCK = 2 -- shared block size for both the border and the fill cubes

local function drawSquare(canvas, x, y, size, color1, percentage, color2)
    percentage = math.max(0, math.min(100, percentage or 0))
    canvas:setPriority(color1)

    local left, right = math.floor(x - size), math.ceil(x + size)
    local top, bottom = math.floor(y - size), math.ceil(y + size)

    -- Outline: a BLOCK-subpixel-thick border, not just a 1px line.
    for py = top, bottom do
        for px = left, right do
            local onEdge = (px - left < BLOCK) or (right - px < BLOCK)
                         or (py - top < BLOCK) or (bottom - py < BLOCK)
            if onEdge then
                canvas:setPixel(px, py, color1)
            end
        end
    end

    if percentage <= 0 then return end

    -- Fill: a grid of BLOCKxBLOCK cubes, one line (row of cubes) at a
    -- time, bottom row first, each line left-to-right. The grid is
    -- anchored at the BOTTOM-LEFT corner (where fill order starts) so
    -- the first cube is always a clean BLOCKxBLOCK square; if the
    -- interior isn't evenly divisible by BLOCK, the leftover space is
    -- absorbed by the far edge instead - the topmost row and rightmost
    -- column grow just enough (e.g. 2x2 -> 3x3) to reach iTop/iRight
    -- exactly, so the fill always reaches the border with no gap.
    local iLeft, iRight = left + BLOCK, right - BLOCK
    local iTop, iBottom = top + BLOCK, bottom - BLOCK
    local innerW, innerH = iRight - iLeft + 1, iBottom - iTop + 1

    local cols = math.max(1, math.floor(innerW / BLOCK))
    local colSpans = {}
    for c = 1, cols do
        local l = iLeft + (c - 1) * BLOCK
        local r = l + BLOCK - 1
        if c == cols then r = iRight end -- rightmost column absorbs any remainder
        colSpans[c] = { left = l, right = r }
    end

    local rows = math.max(1, math.floor(innerH / BLOCK))
    local rowSpans = {} -- index 1 = bottom-most row (fill starts here)
    for r = 1, rows do
        local b = iBottom - (r - 1) * BLOCK
        local t = b - BLOCK + 1
        if r == rows then t = iTop end -- topmost row absorbs any remainder
        rowSpans[r] = { top = t, bottom = b }
    end

    local totalCubes = cols * rows
    local litCubes = math.floor(totalCubes * percentage / 100 + 0.5)

    local count = 0
    for r = 1, rows do
        local rs = rowSpans[r]
        for c = 1, cols do
            count = count + 1
            if count > litCubes then return end
            local cs = colSpans[c]
            for py = rs.top, rs.bottom do
                for px = cs.left, cs.right do
                    canvas:setPixel(px, py, color2)
                end
            end
        end
    end
end

--------------------------------------------------------------------
-- Battery: a box with a small nub on top, opening into the box (not a
-- closed loop of its own). Border is drawn in the same BLOCK-thick
-- style as the square. Fill is a plain rectangle that grows straight
-- up from the bottom, inside the body only - no cubes, no area math,
-- just height.
--
--   size: HALF-WIDTH of the body. Every other dimension (body height,
--         nub width/height, border thickness) scales off this one
--         width value, so the whole icon grows/shrinks proportionally
--         from a single "size" input, same as the circle and square.
--------------------------------------------------------------------
local function drawBattery(canvas, x, y, size, color1, percentage, color2)
    percentage = math.max(0, math.min(100, percentage or 0))
    canvas:setPriority(color1)

    local bodyHeight = size * 3.2
    local left, right = math.floor(x - size), math.ceil(x + size)
    local bTop  = math.floor(y - bodyHeight / 2)
    local bBottom = math.ceil(y + bodyHeight / 2)
    local bLeft, bRight = left, right

    local nubHalfW = size * 0.35
    local nubHeight = size * 0.35
    local nLeft = math.floor(x - nubHalfW)
    local nRight = math.ceil(x + nubHalfW)
    local nTop = math.floor((y - bodyHeight / 2) - nubHeight)

    -- Body border, BLOCK-thick, skipping the band of the top edge the
    -- nub sits over so the nub reads as an opening into the body.
    for py = bTop, bBottom do
        for px = bLeft, bRight do
            local onEdge = (px - bLeft < BLOCK) or (bRight - px < BLOCK)
                         or (py - bTop < BLOCK) or (bBottom - py < BLOCK)
            if onEdge then
                local underNub = (py - bTop < BLOCK) and px >= nLeft and px <= nRight
                if not underNub then
                    canvas:setPixel(px, py, color1)
                end
            end
        end
    end

    -- Nub border, BLOCK-thick: left, right and top edges only - its
    -- bottom stays open into the body.
    for py = nTop, bTop + BLOCK - 1 do
        for px = nLeft, nRight do
            local onEdge = (px - nLeft < BLOCK) or (nRight - px < BLOCK) or (py - nTop < BLOCK)
            if onEdge then
                canvas:setPixel(px, py, color1)
            end
        end
    end

    if percentage <= 0 then return end

    -- Fill: a plain straight-up rectangle inset BLOCK subpixels from
    -- the body border, which now continues seamlessly up through the
    -- open neck and into the nub - so a near-full battery fills right
    -- into the nub instead of stopping flush with the body's top edge.
    -- Three stacked segments, bottom to top:
    --   1) the body interior, inset BLOCK from the body border
    --   2) the open neck band (the gap left in the body's top border
    --      under the nub), at the nub's INNER width
    --   3) the nub interior, inset BLOCK from the nub border
    --
    -- percentage is by AREA, not just height - the nub is much
    -- narrower than the body, so weighting purely by height would let
    -- it eat a share of the 0-100 range out of proportion to how much
    -- of the battery it actually is. Each segment's capacity is its
    -- width * height, and remaining "budget" is spent as area, so a
    -- given number of nub subpixel-rows only ever counts for as much
    -- percentage as that skinny slice of area is actually worth.
    local iLeft, iRight = bLeft + BLOCK, bRight - BLOCK
    local iTop, iBottom = bTop + BLOCK, bBottom - BLOCK
    local nInnerLeft, nInnerRight = nLeft + BLOCK, nRight - BLOCK
    local nInnerTop = nTop + BLOCK

    local segments = {
        { left = iLeft,      right = iRight,      top = iTop,      bottom = iBottom },
        { left = nInnerLeft, right = nInnerRight, top = bTop,      bottom = iTop - 1 },
        { left = nInnerLeft, right = nInnerRight, top = nInnerTop, bottom = bTop - 1 },
    }

    local totalArea = 0
    for _, seg in ipairs(segments) do
        local w = math.max(0, seg.right - seg.left + 1)
        local h = math.max(0, seg.bottom - seg.top + 1)
        totalArea = totalArea + w * h
    end

    local remaining = totalArea * percentage / 100
    for _, seg in ipairs(segments) do
        local w = seg.right - seg.left + 1
        local h = seg.bottom - seg.top + 1
        local area = w * h
        if remaining > 0 and area > 0 then
            local fillH = math.min(h, remaining / w)
            local fillTop = seg.bottom - fillH + 1
            for py = math.floor(fillTop), seg.bottom do
                for px = seg.left, seg.right do
                    canvas:setPixel(px, py, color2)
                end
            end
            remaining = remaining - fillH * w
        end
    end
end

--------------------------------------------------------------------
-- Filled "button" widgets: a solid color fill sized exactly to the
-- tap target, with the label centered inside it, so what you see is
-- exactly what you can touch.
--------------------------------------------------------------------

-- The general case: a button `height` rows tall.
local function drawTallButton(ctx, win, geom, x, y, width, height, label, fillColor, textColor, action)
	width = math.max(1, width)
	height = math.max(1, height)

	for ry = 0, height - 1 do
		win.setCursorPos(x, y + ry)
		win.setBackgroundColor(fillColor)
		win.write(string.rep(" ", width))
	end

	-- A label containing "\n" is split into multiple lines, stacked
	-- and vertically centered within the button's height (falls back
	-- to plain single-line behavior when there's no "\n") - used for
	-- button text that's a little too long for its column width at
	-- one line, like "Conduit Display".
	local lines = {}
	for line in (label or ""):gmatch("[^\n]+") do
		table.insert(lines, line)
	end
	if #lines == 0 then lines = { "" } end

	local firstRow = y + math.max(0, math.floor((height - #lines) / 2))
	win.setTextColor(textColor)
	for i, line in ipairs(lines) do
		local text = line
		if #text > width then text = text:sub(1, width) end
		local padLeft = math.floor((width - #text) / 2)
		local labelRow = firstRow + i - 1
		if labelRow >= y and labelRow <= y + height - 1 then
			win.setCursorPos(x + padLeft, labelRow)
			win.write(text)
		end
	end
	win.setBackgroundColor(CONTENT_BG) -- restore panel bg for whatever draws next

	if action then
		addButton(ctx, geom.ox + x - 1, geom.oy + y - 1, geom.ox + x + width - 2, geom.oy + y + height - 2, action)
	end

	return x + width
end

-- The common single-row case.
local function drawButton(ctx, win, geom, x, y, width, label, fillColor, textColor, action)
	return drawTallButton(ctx, win, geom, x, y, width, 1, label, fillColor, textColor, action)
end

-- Small single-character (or short-label) keys for the onscreen
-- keyboard - a thin wrapper around drawTallButton with a default fill.
local function keyButton(ctx, win, geom, x, y, w, h, label, action, fill)
	return drawTallButton(ctx, win, geom, x, y, w, h, label, fill or colors.lightGray, colors.white, action)
end

--------------------------------------------------------------------
-- Onscreen touch keyboard module
--------------------------------------------------------------------
local confirmTextEntry = App.confirmTextEntry

-- Onscreen touch keyboard: checkerboard 1-0/q-p/a-l/z-m+- key tiles
-- with a red UNDO / blue SPACE / green ACCEPT row underneath, writing
-- into the same App.textEntry.value physical-keyboard typing uses. Key
-- width scales to fill the window; height is 2 rows, shrinking to 1
-- on short screens.
local KEYBOARD_ROWS = {
	{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "0" },
	{ "q", "w", "e", "r", "t", "y", "u", "i", "o", "p" },
	{ "a", "s", "d", "f", "g", "h", "j", "k", "l" },
	{ "z", "x", "c", "v", "b", "n", "m", "-" },
}

local function drawOnscreenKeyboard(ctx, win, geom, startRow)
	local availW = geom.ow - 2
	local btnW = math.max(2, math.floor(availW / 10))
	local btnH = 2
	if startRow + (#KEYBOARD_ROWS * btnH) + 1 > geom.oh then
		btnH = 1 -- not enough vertical room: flatten to single-height keys
	end

	local row = startRow
	local maxRow = geom.oh
	for rIdx, keyRow in ipairs(KEYBOARD_ROWS) do
		if row > maxRow then break end
		local totalW = #keyRow * btnW
		local x0 = math.max(1, math.floor((geom.ow - totalW) / 2) + 1)
		for cIdx, k in ipairs(keyRow) do
			local x = x0 + (cIdx - 1) * btnW
			local isEven = (rIdx + cIdx) % 2 == 0
			local fill = isEven and colors.gray or colors.lightGray
			keyButton(ctx, win, geom, x, row, btnW - 1, btnH, k, function()
				App.textEntry.value = App.textEntry.value .. k
			end, fill)
		end
		row = row + btnH
	end

	if row <= maxRow then
		local controls = {
			{ label = "UNDO", w = 8, fill = colors.red, action = function()
				App.textEntry.value = App.textEntry.value:sub(1, -2)
			end },
			{ label = "SPACE", w = math.max(10, geom.ow - 22), fill = colors.blue, action = function()
				App.textEntry.value = App.textEntry.value .. " "
			end },
			{ label = "ACCEPT", w = 10, fill = colors.green, action = confirmTextEntry },
		}
		local totalW = 0
		for _, c in ipairs(controls) do totalW = totalW + c.w end
		local x = math.max(1, math.floor((geom.ow - totalW) / 2) + 1)
		for _, c in ipairs(controls) do
			drawTallButton(ctx, win, geom, x, row, c.w, 1, c.label, c.fill, colors.white, c.action)
			x = x + c.w
		end
		row = row + 1
	end

	return row
end


local Keyboard = {
	ROWS = KEYBOARD_ROWS,
	draw = drawOnscreenKeyboard,
}

--------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------
return {
	Canvas = Canvas,
	drawCircle = drawCircle,
	drawSquare = drawSquare,
	drawBattery = drawBattery,
	teletextChar = teletextChar,

	drawTallButton = drawTallButton,
	drawButton = drawButton,
	keyButton = keyButton,

	Keyboard = Keyboard,
}

end