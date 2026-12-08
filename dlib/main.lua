-- dlib/main.lua
--
-- The main widget screen: the top bar (capacity readout + Options
-- button), the big battery/circle/square storage shape with its
-- wired-in conduit slot readouts, and the IN/net/OUT + ETA stat
-- lines underneath it. Also owns the full-screen conduit slot picker
-- overlay.
--
-- Loaded once from dracore.lua as:
--   local Main = dofile("dlib/main.lua")(App)
-- Exposes Main.drawTopBar(ctx, w) and Main.drawWidgetScreen(ctx, w, h).
--------------------------------------------------------------------
return function(App)

local state = App.state
local energy = App.energy
local Render = App.Render
local addButton = App.addButton
local closeOptions = App.closeOptions

local saveSettingsNow = App.saveSettingsNow
local getConduitByName = App.getConduitByName
local clearConduitFromDisplay = App.clearConduitFromDisplay

local compactEnergy = App.compactEnergy
local formatTime = App.formatTime
local detectStyle = App.detectStyle
local SLOT_COUNT_STEPS = App.SLOT_COUNT_STEPS
local MAX_SLOTS_PER_SIDE = App.MAX_SLOTS_PER_SIDE

--------------------------------------------------------------------
-- Top bar: a 2-sub-row-thick divider line with two "pill" buttons on
-- top - capacity readout on the left, "[Options]" on the right. Uses
-- CC's teletext mosaic glyphs (see interface.lua's teletextChar) to
-- get a line that's 2/3 of a cell tall instead of a full character.
--------------------------------------------------------------------
local TOP_LINE_CHAR_THICK = string.char(128 + 1 + 2 + 4 + 8) -- top+middle sub-rows lit

local function drawTopBar(ctx, w)
	local target = ctx.buffer
	local theme = state.theme.topBar
	target.setBackgroundColor(colors.black)
	target.setTextColor(theme.bar)
	target.setCursorPos(1, 1)
	target.write(string.rep(TOP_LINE_CHAR_THICK, w))

	-- "[Options]" pill, top-right, ending 1 column short of the edge
	-- so the last column still shows the bare line. While editing the
	-- conduit display it becomes "[Done]", and in demo mode it becomes
	-- "[Exit Demo]" - either way exiting that mode rather than opening
	-- the real options popup.
	local optionsLabel = state.demoMode and "[Exit Demo]" or state.editingConduitDisplay and "[Done]" or "[Options]"
	local labelX = (w - 1) - #optionsLabel + 1

	-- Capacity readout, top-left: "[stored/max] [percentage%]" - in
	-- demo mode the percentage shown is the demo fill level being
	-- previewed, not a real reading (see state.demoPercentage).
	local info = energy.getStorageInfo()
	local shownPercentage = state.demoMode and state.demoPercentage or info.percentage
	local capacityText = string.format(" [%s/%s] [%.2f%%]",
		compactEnergy(info.stored), compactEnergy(info.max), shownPercentage)
	local maxCapacityWidth = math.max(0, labelX - 1 - 2) -- leave a gap column before the pill
	if #capacityText > maxCapacityWidth then
		capacityText = capacityText:sub(1, maxCapacityWidth)
	end

	target.setCursorPos(2, 1)
	target.setBackgroundColor(theme.bar)
	target.setTextColor(theme.text)
	target.write(capacityText)

	-- Options pill highlights when the popup is already open on this
	-- (or any) screen, so it's obvious it'll toggle closed.
	target.setCursorPos(labelX, 1)
	target.setBackgroundColor(state.showOptions and theme.text or theme.bar)
	target.setTextColor(state.showOptions and colors.black or theme.text)
	target.write(optionsLabel)

	addButton(ctx, labelX, 1, labelX + #optionsLabel - 1, 1, function()
		if state.demoMode then
			state.demoMode = false
		elseif state.editingConduitDisplay then
			state.editingConduitDisplay = false
			state.editingSlot = nil
		elseif state.showOptions then
			closeOptions()
		else
			state.showOptions = true
		end
	end)
end

-- Conduit display slots: up to 9 "i" readouts on the widget's left,
-- 9 "o" on the right - a center slot plus up to 4 rings above/below,
-- each pushed out `SLOT_HEIGHT + spacing` rows further than the last.
-- Slots with no conduit assigned are skipped outside edit mode.
local SLOT_HEIGHT = 3 -- block row + bend-wire row + name row, per off-center slot

-- Selectable spacing values (see the "Conduit Display" screen) -
-- extra rows of gap between rings, added on top of SLOT_HEIGHT.
local SPACING_STEPS = { 1, 2, 3, 4 }

local function fittedIncrement(spacing, ringsPerSide, canvasRows)
	local increment = SLOT_HEIGHT + spacing
	if ringsPerSide <= 0 then return increment end
	local available = math.floor(canvasRows / 2) - 1 -- leave a little margin at the edge
	while increment > SLOT_HEIGHT and ringsPerSide * increment > available do
		increment = increment - 1
	end
	return increment
end

-- Ring N sits N rows of distance away from the ring before it (see
-- fittedIncrement above); `sign` is -1 for slots above center, +1 for
-- slots below, 0 for the center slot itself.
local function slotRingSign(k)
	if k <= 1 then return 0, 0 end
	local ring = math.floor(k / 2)
	local sign = (k % 2 == 0) and -1 or 1
	return ring, sign
end

local function rowInBounds(row, top, rows)
	return row >= top and row <= top + rows - 1
end

-- Fills columns [colA, colB] (in either order) of one row with a solid
-- bar of `color`. The one primitive both the block swatches and the
-- connector wires below are built from.
local function drawHBar(target, colA, colB, row, color)
	local left = math.min(colA, colB)
	local width = math.abs(colB - colA) + 1
	target.setCursorPos(left, row)
	target.setBackgroundColor(color)
	target.write(string.rep(" ", width))
end

-- Writes `text` (truncated/padded to `width`) starting at column `x`,
-- with its own background - used for text that sits on a swatch (rate
-- on the block) as well as plain labels (a conduit's name).
local function writeLabel(target, x, row, width, text, bg, fg)
	if #text > width then text = text:sub(1, width) end
	target.setCursorPos(x, row)
	target.setBackgroundColor(bg)
	target.setTextColor(fg)
	target.write(text .. string.rep(" ", width - #text))
end

-- Extra flat columns a ring's wire runs before it bends - the further
-- a ring is from center, the longer it holds its row before angling
-- in, so outer wires cut in later/steeper and inner ones ease in
-- sooner.
local CONNECTOR_STEP = 2

-- Ring N's block, right up against the screen edge, is 2N+1 columns
-- wide (1, 3, 5, 7...) - center is just a single column, and each
-- ring out from it gets a little wider, so the "outer part" stays
-- small instead of being a fixed wide block regardless of ring.
local function outerWidth(ring)
	return 2 * ring + 1
end

-- Writes `text` inside [colA, colB] (either order): filled with `bg`,
-- then `fg` text overlaid, truncated to fit. `dir` anchors the text to
-- the block-facing edge (dir=1 -> left, dir=-1 -> right), so any
-- padding always falls on the core-facing side.
local function writeInset(target, colA, colB, row, text, bg, fg, dir)
	local left = math.min(colA, colB)
	local width = math.abs(colB - colA) + 1
	if #text > width then text = text:sub(1, width) end
	local padded
	if dir == -1 then
		padded = string.rep(" ", width - #text) .. text
	else
		padded = text .. string.rep(" ", width - #text)
	end
	target.setCursorPos(left, row)
	target.setBackgroundColor(bg)
	target.setTextColor(fg)
	target.write(padded)
end

--------------------------------------------------------------------
-- Shape geometry: where a wire's row meets the storage shape's own
-- outline, computed directly from the shape's math (center, radius,
-- which kind of shape it is) rather than scanning rendered pixels.
-- Every row gets a real, exact answer this way - even one further
-- from center than the shape actually reaches, since its vertical
-- offset is BOUNDED to the shape's own half-height before anything
-- else is computed, so an out-of-range row resolves to the column
-- right under/over the shape's tip instead of nothing at all.
--------------------------------------------------------------------

-- The shape's vertical half-extent, in the same subpixel units as
-- size/cx/cy: circle and square are both drawn as a size-radius
-- shape (half-extent = size), but the battery's body is size*3.2
-- tall rather than size*2 (see drawBattery), so its half-extent is
-- 1.6x size instead.
local function shapeHalfExtent(shape, size)
	return (shape == "battery") and (size * 1.6) or size
end

-- The shape's horizontal half-width (subpixel-x, from its own
-- center) on the row whose vertical center sits `dySub` subpixels
-- from cy. dySub is bounded to the shape's own half-extent first
-- (see shapeHalfExtent) - a row further out than that still gets a
-- real answer (the shape's half-width at its very tip) instead of
-- taking sqrt() of a negative number.
local function shapeHalfWidthAt(shape, size, dySub)
	local halfExtent = shapeHalfExtent(shape, size)
	local boundedDy = math.max(-halfExtent, math.min(halfExtent, dySub))
	if shape == "circle" then
		return math.sqrt(math.max(0, size * size - boundedDy * boundedDy))
	end
	-- square/battery: flat sides, no curve to taper - bounding dySub
	-- above is what keeps an outer ring converging toward the
	-- top/bottom corner instead of running forever.
	return size
end

-- One character row's vertical subpixel center - the midpoint of
-- that row's 3 subpixel rows, in the same coordinate space as cy.
local function rowCenterSubY(canvasRowOffset, row)
	local canvasRow = row - canvasRowOffset
	return (canvasRow - 1) * 3 + 2
end

-- Rounds a subpixel-x coordinate to the character column it falls
-- inside (each column spans 2 subpixel columns: col*2-1, col*2).
local function subXToColumn(subX)
	return math.floor(subX / 2 + 0.5)
end

-- The column where the shape's edge sits on this row - where a wire
-- reaching toward the shape stops, and where its label/rate text has
-- to stop one column short of.
local function edgeAt(shapeGeom, canvasRowOffset, row, side)
	local dySub = rowCenterSubY(canvasRowOffset, row) - shapeGeom.cy
	local halfWidth = shapeHalfWidthAt(shapeGeom.shape, shapeGeom.size, dySub)
	local subX = (side == "i") and (shapeGeom.cx - halfWidth) or (shapeGeom.cx + halfWidth)
	return subXToColumn(subX)
end

-- Draws a wire from `fromX` in direction `dir` (1 or -1), for up to
-- `desiredLen` columns, but never past this row's own edge (see
-- edgeAt) - each row is clipped against ITS OWN edge only, never
-- another row's, since two different rows of the same shape can have
-- different true widths. Returns the column actually reached and
-- whether that was because it hit the row's edge (as opposed to just
-- running out of desired length) - the caller uses that to decide
-- whether this segment needs stitching in once the shape has rendered
-- on top of it (see the stitches list built up in drawConduitSlots,
-- and Canvas:stitchInto).
local function drawWireSegment(target, shapeGeom, canvasRowOffset, row, side, fromX, dir, desiredLen, color)
	local edge = edgeAt(shapeGeom, canvasRowOffset, row, side)
	local desiredEndX = fromX + dir * (desiredLen - 1)
	local endX = (dir == 1) and math.min(desiredEndX, edge) or math.max(desiredEndX, edge)
	drawHBar(target, fromX, endX, row, color)
	return endX, endX == edge
end

-- An off-center conduit's wire. When the block's own row genuinely sits on
-- the shape (blockInReach), the wire runs flat up to that row's real edge
-- and is stitched in place - identical to the centre conduit. When the block
-- sits BEYOND the shape's vertical reach, though, edgeAt would otherwise
-- report a clamp-induced "edge" column on a row that has no shape pixels on
-- it - which is what let outer rings run a wire out to empty space and
-- visually "touch but never go in to" the visualizer. So in that case we
-- skip the long flat run, draw only a short stub out of the block, jog in
-- toward the shape's centre to `bendRow` (the caller has clamped it into
-- reach, so it genuinely has shape on it), and connect there.
--
-- Returns the connection segment's [left, right] columns (kept just outside
-- the shape, for the caller to write a name/rate into) and its direction,
-- or nil if there's no room to reach the shape at all on that side.
local function drawConnector(target, shapeGeom, canvasRowOffset, blockX, side, blockRow, bendRow, ring, blockInReach, color, stitches)
	local dir = (side == "i") and 1 or -1

	-- Block on a row the shape occupies: flat run to that row's own edge.
	if blockInReach then
		local blockEndX, touched = drawWireSegment(target, shapeGeom, canvasRowOffset, blockRow, side,
			blockX, dir, CONNECTOR_STEP * ring, color)
		if touched then
			table.insert(stitches, { row = blockRow, col = blockEndX, dir = dir, color = color })
			return nil, nil, nil
		end
	end

	-- Block beyond the shape's reach (or too close to read a clean edge):
	-- a short stub on the block row, then a jog to the reach-clamped bend row.
	local stubX = blockX + dir * (CONNECTOR_STEP - 1)
	drawHBar(target, blockX, stubX, blockRow, color)

	if bendRow ~= blockRow then
		local step = (bendRow > blockRow) and 1 or -1
		for r = blockRow + step, bendRow, step do
			drawHBar(target, stubX, stubX, r, color)
		end
	end

	local bendEdge = edgeAt(shapeGeom, canvasRowOffset, bendRow, side)
	if (dir == 1 and bendEdge < stubX) or (dir == -1 and bendEdge > stubX) then
		return nil, nil, nil
	end
	drawHBar(target, stubX, bendEdge, bendRow, color)
	table.insert(stitches, { row = bendRow, col = bendEdge, dir = dir, color = color })

	local textEndX = bendEdge - dir
	if (dir == 1 and textEndX < stubX) or (dir == -1 and textEndX > stubX) then
		return nil, nil, nil
	end

	return math.min(stubX, textEndX), math.max(stubX, textEndX), dir
end

-- Center conduit's connector: no bend, just one row, so name+rate get
-- typed directly into the wire (short flat run, then label, then wire
-- the rest of the way to the core). The wire is drawn all the way to
-- `lineCoreX` (the shape's own edge on this row - runs under the
-- shape, patched into it afterward via `stitches`); the label stops
-- at `textLimitX`, which stays outside the shape.
local function drawCenterConnector(target, blockX, lineCoreX, textLimitX, row, color, label, stitches)
	local dir = (lineCoreX >= blockX) and 1 or -1
	local totalWidth = math.abs(lineCoreX - blockX) + 1
	local leadIn = math.min(CONNECTOR_STEP, totalWidth)
	local leadEndX = blockX + dir * (leadIn - 1)

	drawHBar(target, blockX, leadEndX, row, color)

	local remaining = totalWidth - leadIn
	if remaining > 0 then
		local labelStartX = leadEndX + dir
		local textRoom
		if dir == 1 then
			textRoom = math.max(0, textLimitX - labelStartX + 1)
		else
			textRoom = math.max(0, labelStartX - textLimitX + 1)
		end
		local consumed = math.min(#label, remaining, textRoom)
		if consumed > 0 then
			writeInset(target, labelStartX, labelStartX + dir * (consumed - 1), row,
				label, color, state.theme.main.bg)
		end

		local afterLabelX = labelStartX + dir * consumed
		if remaining - consumed > 0 then
			drawHBar(target, afterLabelX, lineCoreX, row, color)
		end
	end

	table.insert(stitches, { row = row, col = lineCoreX, dir = dir, color = color })
end

-- How many cells a stitch is ever allowed to walk into the shape
-- looking for one that needs patching - see Canvas:stitchInto. Near a
-- circle's own pole (top/bottom), its curve goes nearly flat for a
-- character row, so a single row can cross a much wider band of
-- partially-painted cells than it does anywhere closer to the
-- equator - measured up to ~10 columns wide in practice across a
-- broad sweep of sizes and fill percentages, so this stays well clear
-- of that with room to spare. Safe to go generous here: stitchInto
-- stops the moment it reaches a cell the shape didn't paint at all,
-- so this can't walk into a shape's genuinely empty interior by
-- accident.
local STITCH_MAX_STEPS = 15

-- Ring N's row distance from center: ring 1 gets the full `increment`
-- (it sits right where the shape is still at its widest, so it needs
-- the room), but ring 2 onward each get 1 row less than a straight
-- N*increment would give - the shape has already started tapering by
-- then, so the extra row was just unused gap.
local function ringRowDistance(ring, increment)
	-- ring 1 sits right where the shape is still near its widest, so
	-- it keeps the full step; ring 2 is 1 row closer than a straight
	-- N*increment would give; ring 3 and 4 are further along the
	-- taper still, so they get 1 more on top of that.
	local reduction = 0
	if ring == 2 then
		reduction = 1
	elseif ring >= 3 then
		reduction = 2
	end
	return ring * increment - reduction
end

-- `shapeGeom` is { shape, cx, cy, size } - the exact same values the
-- shape itself was drawn with (see drawWidgetScreen) - everything
-- above computes wire targets directly from these, in the same
-- subpixel coordinate space, rather than reading back rendered pixels.
--
-- Returns a list of { row, col, dir, color } stitch requests: every
-- wire segment that ran all the way to its row's real edge, for the
-- caller to patch in with Canvas:stitchInto once the shape itself has
-- rendered on top of these wires (see drawWidgetScreen) - the canvas
-- render can leave a boundary cell showing its own background colour
-- instead of the wire that was drawn there first, and stitching is
-- what fixes that back up.
local function drawConduitSlots(ctx, target, w, canvasTopRow, canvasRows, editMode, shapeGeom)
	local stitches = {}
	-- Demo mode fills every slot it shows, regardless of the real
	-- saved slot count - see state.demoMode. The internal computer
	-- terminal is much narrower than a multi-block external monitor,
	-- so ring 4 (7-9 slots) ends up crowded under the shape there;
	-- capped to 5 on it, full 9 on an external monitor.
	local count = state.demoMode and (ctx.isMonitor and MAX_SLOTS_PER_SIDE or 5) or state.conduitDisplay.activeCount
	if count <= 0 and not editMode then return stitches end

	-- Centre the rings on the shape's REAL vertical centre (the sub-pixel
	-- row `shapeGeom.cy` sits nearest), not on a "middle of the canvas" row.
	-- The two drift apart by up to ~a row for odd-length canvases, and that
	-- half-row is enough to nudge every wire's connection point off the
	-- shape by a column or two (see the "conduits that touch but don't go
	-- in" symptom).
	local centerRow = canvasTopRow + math.floor((shapeGeom.cy - 1) / 3)
	local ringsPerSide = math.floor(count / 2) -- count is always odd: 1 center + 2*rings
	local increment = fittedIncrement(state.conduitDisplay.spacing, ringsPerSide, canvasRows)
	local canvasRowOffset = canvasTopRow - 1 -- target row -> canvas character row

	-- How far (in character rows from `centerRow`) the shape's outline
	-- actually reaches. edgeAt CLAMPS a too-far row's offset to the shape's
	-- half-extent, so without clamping each ring's connection row into this
	-- reach too, an outermost ring's wire would run out to a "edge" column
	-- on a row that has NO shape pixels on it - and float disconnected.
	local halfExt = shapeHalfExtent(shapeGeom.shape, shapeGeom.size)
	local reach = 0
	for rk = 1, math.floor(canvasRows / 2) do
		local aboveDy = math.abs(rowCenterSubY(canvasRowOffset, centerRow - rk) - shapeGeom.cy)
		local belowDy = math.abs(rowCenterSubY(canvasRowOffset, centerRow + rk) - shapeGeom.cy)
		if aboveDy <= halfExt or belowDy <= halfExt then
			reach = rk
		else
			break
		end
	end
	reach = math.max(reach, 1) -- a tiny/empty shape still gets a single connect row

	for _, side in ipairs({ "i", "o" }) do
		for k = 1, count do
			local ring, sign = slotRingSign(k)
			local blockRow = centerRow + sign * ringRowDistance(ring, increment)
			local bendRow, rateRow
			local blockInReach = true -- the centre slot is always on the shape
			if ring > 0 then
				-- Whether the block's own row sits on the shape at all.
				blockInReach = math.abs(blockRow - centerRow) <= reach
				-- Connection (bend) row: one row closer to centre than the
				-- block, pulled in if its natural spot is beyond the reach.
				local naturalBend = blockRow - sign
				local bendDist = math.abs(naturalBend - centerRow)
				bendRow = (bendDist > reach) and (centerRow + sign * reach) or naturalBend
				-- Rate row: one more toward centre, also kept inside reach.
				local naturalRate = bendRow - sign
				local rateDist = math.abs(naturalRate - centerRow)
				rateRow = (rateDist > reach) and (centerRow + sign * reach) or naturalRate
			end

			if rowInBounds(blockRow, canvasTopRow, canvasRows) then
				-- Blocks sit flush against the screen edge; their
				-- core-facing column doubles as the wire's first column
				-- (a deliberate 1-column overlap, no seam). Each ring's
				-- block is its own width, recomputed per slot.
				local blockWidth = outerWidth(ring)
				local x = (side == "i") and 1 or (w - blockWidth + 1)
				local blockEdgeX = (side == "i") and (x + blockWidth - 1) or x

				local c = state.demoMode and state.demoConduits[side][k]
					or getConduitByName(state.conduitDisplay[side][k])
				local bendOK = ring > 0 and rowInBounds(bendRow, canvasTopRow, canvasRows)
				local rateOK = ring > 0 and rowInBounds(rateRow, canvasTopRow, canvasRows)

				if c then
					local rate = energy.getMeterRate(c.meterName)
					local rateText = rate and (compactEnergy(rate) .. "/t") or "off"

					-- Just a solid swatch, no text - the name lives in
					-- the wire, the rate on the row under that.
					drawHBar(target, x, x + blockWidth - 1, blockRow, c.color)

					if ring == 0 then
						local lineCoreX = edgeAt(shapeGeom, canvasRowOffset, blockRow, side)
						local dir = (side == "i") and 1 or -1
						if (dir == 1 and lineCoreX >= blockEdgeX) or (dir == -1 and lineCoreX <= blockEdgeX) then
							local textLimitX = lineCoreX - dir
							-- Center's name and rate share the one line
							-- it has, since there's no separate rate row.
							drawCenterConnector(target, blockEdgeX, lineCoreX, textLimitX, blockRow, c.color,
								c.name .. " " .. rateText, stitches)
						end
					elseif bendOK then
						local bendLeft, bendRight, dir = drawConnector(target, shapeGeom,
							canvasRowOffset, blockEdgeX, side, blockRow, bendRow, ring, blockInReach, c.color, stitches)

						if bendLeft then
							-- Rate row sits one row closer to center
							-- than the bend row, so it can have a
							-- narrower edge - clamp the shared text
							-- span to whichever row is tighter, so
							-- neither overlaps the shape.
							local left, right = bendLeft, bendRight
							if rateOK then
								local rateEdge = edgeAt(shapeGeom, canvasRowOffset, rateRow, side)
								local rateLimit = rateEdge - dir
								if dir == 1 then
									right = math.min(right, rateLimit)
								else
									left = math.max(left, rateLimit)
								end
							end
							if left <= right then
								writeInset(target, left, right, bendRow, c.name,
									c.color, state.theme.main.bg, dir)
								if rateOK then
									writeInset(target, left, right, rateRow, rateText,
										state.theme.main.bg, c.color, dir)
								end
							end
						end
					end
				elseif editMode then
					writeLabel(target, x, blockRow, blockWidth, (blockWidth >= 4) and ("+" .. side:upper() .. k) or "+",
						colors.gray, colors.lightGray)
				end

				if editMode then
					local top, bottom = blockRow, blockRow
					if bendOK then top, bottom = math.min(top, bendRow), math.max(bottom, bendRow) end
					if rateOK then top, bottom = math.min(top, rateRow), math.max(bottom, rateRow) end
					-- Center swatch can be 1 column wide - too small to
					-- tap reliably - so the tap target is padded without
					-- changing what's actually drawn.
					local hitW = math.max(blockWidth, 6)
					local hitX = (side == "i") and x or (x + blockWidth - hitW)
					addButton(ctx, hitX, top, hitX + hitW - 1, bottom, function()
						state.editingSlot = { side = side, index = k }
					end)
				end
			end
		end
	end

	return stitches
end

-- A centered "Label: [5] [7] [9]" row of small tappable buttons - one
-- per valid value, with whichever matches `current` highlighted -
-- used for the slot-count and spacing controls on the "Conduit
-- Display" screen so every valid choice is visible and one tap away,
-- rather than stepped through one at a time.
local function drawOptionButtonRow(ctx, target, w, row, label, values, current, onSelect)
	local labelText = label .. ": "
	local buttonTexts = {}
	local totalWidth = #labelText
	for i, v in ipairs(values) do
		local text = " " .. tostring(v) .. " "
		buttonTexts[i] = text
		totalWidth = totalWidth + #text + 1 -- +1 gap before the next button
	end
	totalWidth = totalWidth - 1 -- no trailing gap after the last button

	local col = math.max(1, math.floor((w - totalWidth) / 2) + 1)

	target.setCursorPos(1, row)
	target.setBackgroundColor(state.theme.main.bg)
	target.clearLine()
	target.setCursorPos(col, row)
	target.setTextColor(colors.white)
	target.write(labelText)

	local x = col + #labelText
	for i, v in ipairs(values) do
		local text = buttonTexts[i]
		local selected = (v == current)
		target.setCursorPos(x, row)
		target.setBackgroundColor(selected and state.theme.window.buttonFill or colors.gray)
		target.setTextColor(selected and state.theme.window.buttonText or colors.lightGray)
		target.write(text)
		addButton(ctx, x, row, x + #text - 1, row, function() onSelect(v) end)
		x = x + #text + 1
	end
end

-- Full-screen overlay for assigning a conduit to whatever slot was
-- just tapped, filtered to conduits whose direction matches the
-- slot's side (i -> IN conduits, o -> OUT conduits).
local function drawSlotPicker(ctx, w, h)
	local target = ctx.buffer
	local slot = state.editingSlot
	local wantDir = (slot.side == "i") and "in" or "out"
	local btnBg = state.theme.topBar.bar
	local btnText = state.theme.topBar.text

	target.setBackgroundColor(state.theme.main.bg)
	for row = 2, h do
		target.setCursorPos(1, row)
		target.clearLine()
	end

	local title = string.format("Pick a conduit for %s%d", slot.side:upper(), slot.index)
	local col = math.max(1, math.floor((w - #title) / 2) + 1)
	target.setCursorPos(col, 2)
	target.setTextColor(colors.yellow)
	target.write(title)

	local row = 4
	local clearLabel = " Clear / Empty "
	local clearCol = math.max(1, math.floor((w - #clearLabel) / 2) + 1)
	target.setCursorPos(clearCol, row)
	target.setBackgroundColor(btnBg)
	target.setTextColor(btnText)
	target.write(clearLabel)
	addButton(ctx, clearCol, row, clearCol + #clearLabel - 1, row, function()
		state.conduitDisplay[slot.side][slot.index] = nil
		saveSettingsNow()
		state.editingSlot = nil
	end)
	target.setBackgroundColor(state.theme.main.bg)
	row = row + 2

	for _, c in ipairs(state.conduits) do
		if (c.direction or "in") == wantDir then
			if row > h - 3 then break end -- keep it simple; no pagination in the picker

			-- Two lines - name on top, meter underneath - so a full
			-- name doesn't get truncated to fit a single row.
			local maxLabel = math.max(1, w - 6)
			local nameLine = c.name
			if #nameLine > maxLabel then nameLine = nameLine:sub(1, maxLabel) end
			local meterLine = c.meterName
			if #meterLine > maxLabel then meterLine = meterLine:sub(1, maxLabel) end

			local rowW = math.min(w - 2, math.max(#nameLine + 4, #meterLine + 4, 12))
			local rowCol = math.max(1, math.floor((w - rowW) / 2) + 1)

			target.setBackgroundColor(btnBg)
			target.setCursorPos(rowCol, row)
			target.write(string.rep(" ", rowW))
			target.setCursorPos(rowCol, row + 1)
			target.write(string.rep(" ", rowW))

			target.setCursorPos(rowCol + 1, row)
			target.setTextColor(c.color)
			target.write(string.char(7))
			target.setTextColor(btnText)
			target.write(" " .. nameLine)

			target.setCursorPos(rowCol + 2, row + 1)
			target.setTextColor(colors.lightGray)
			target.write(meterLine)
			target.setBackgroundColor(state.theme.main.bg)

			addButton(ctx, rowCol, row, rowCol + rowW - 1, row + 1, function()
				-- If this conduit is already sitting in a different
				-- slot, this moves it here instead of duplicating it.
				clearConduitFromDisplay(c.name)
				state.conduitDisplay[slot.side][slot.index] = c.name
				saveSettingsNow()
				state.editingSlot = nil
			end)
			row = row + 3 -- 2-tall button + 1 blank separator row
		end
	end

	local cancelLabel = "[Cancel]"
	local cancelCol = math.max(1, math.floor((w - #cancelLabel) / 2) + 1)
	target.setCursorPos(cancelCol, h)
	target.setBackgroundColor(btnBg)
	target.setTextColor(btnText)
	target.write(cancelLabel)
	addButton(ctx, cancelCol, h, cancelCol + #cancelLabel - 1, h, function()
		state.editingSlot = nil
	end)
end

--------------------------------------------------------------------
--------------------------------------------------------------------
-- Battery widget + stats screen
--------------------------------------------------------------------
local STAT_ROWS = 2 -- IN/net/OUT line, ETA line (capacity now lives in the top bar)

local function drawWidgetScreen(ctx, w, h)
	local target = ctx.buffer

	if state.editingSlot then
		drawSlotPicker(ctx, w, h)
		return
	end

	local style = detectStyle()
	local outline = state.theme.storage.outline or style.outline
	local fill = state.theme.storage.fill or style.fill
	local shape = state.theme.storage.shape or style.shape
	local info = energy.getStorageInfo()
	local throughput = energy.getStorageThroughput()

	-- Demo mode previews the shape at an arbitrary fill level instead
	-- of a real reading (see state.demoPercentage) - only the shape's
	-- own rendering is affected; stored/max keep showing the real
	-- numbers underneath everywhere else on this screen.
	if state.demoMode then
		info = { stored = info.stored, max = info.max, percentage = state.demoPercentage }
	end

	local canvasRows = math.max(1, h - 1 - STAT_ROWS) -- minus top bar + stat rows
	local canvas = Render.Canvas.new(w, canvasRows)
	canvas:clear(state.theme.main.bg)

	-- Widget is sized to 80% of the drawing area's pixel height. size
	-- is a half-extent for circle/square, so target diameter (0.8 *
	-- canvas.height) means size = that / 2. The battery icon is
	-- proportioned differently (body is size*3.2 tall, not size*2 -
	-- see drawBattery), so it solves for the same target height using
	-- its own ratio.
	local targetDiameter = canvas.height * 0.8
	local size = (shape == "battery") and (targetDiameter / 3.2) or (targetDiameter / 2)
	size = math.min(size, canvas.width * 0.45) -- never overflow sideways

	local cx, cy = canvas.width / 2, canvas.height / 2

	-- The shape's own geometry, in the exact same subpixel coordinate
	-- space it's about to be drawn with - drawConduitSlots below
	-- computes every wire's target column directly from these numbers
	-- (see shapeHalfWidthAt), rather than reading them back off the
	-- canvas after the fact.
	local shapeGeom = { shape = shape, cx = cx, cy = cy, size = size }

	-- Draw the shape into the canvas buffer now - still only pixels in
	-- memory, nothing hits the real screen yet.
	if shape == "circle" then
		Render.drawCircle(canvas, cx, cy, size, outline, info.percentage, fill)
	elseif shape == "battery" then
		Render.drawBattery(canvas, cx, cy, size, outline, info.percentage, fill)
	else
		Render.drawSquare(canvas, cx, cy, size, outline, info.percentage, fill)
	end

	-- Wipe the widget area down to the theme background first: with
	-- the shape's canvas now rendered in transparent mode (see below),
	-- it no longer paints over every cell in this band itself, so
	-- leftover pixels from a previous frame would otherwise linger in
	-- whatever gaps the wires and shape don't cover.
	target.setBackgroundColor(state.theme.main.bg)
	for row = 2, 1 + canvasRows do
		target.setCursorPos(1, row)
		target.clearLine()
	end

	-- Wires first, computed straight from the shape's own geometry
	-- (see shapeGeom above) to decide exactly how far each one runs
	-- and where its text has to stop...
	local stitches = drawConduitSlots(ctx, target, w, 2, canvasRows, state.editingConduitDisplay, shapeGeom)

	-- ...then the shape on top, in transparent mode so only the pixels
	-- it actually painted (outline/fill) overwrite the target - anywhere
	-- a wire runs under the shape's painted area, it's now hidden by
	-- it, while the untouched background around the shape leaves the
	-- wires (and their labels, which never entered that area) showing
	-- through.
	canvas:render(target, 1, true) -- offset by 1 row for the top bar; transparent so it doesn't blank the wires

	-- ...and finally, patch each wire's own boundary cell back in: the
	-- shape's render above can leave a cell it only PARTIALLY painted
	-- showing its own background colour instead of the wire that was
	-- there a moment ago (see Canvas:render's docs on why - 6
	-- differently-sourced subpixels only ever fold down to 2 actual
	-- colours). Every wire segment that ran all the way to its row's
	-- real edge is in `stitches`; this re-blits that boundary cell
	-- using whatever the shape rendered there, but with the wire's own
	-- colour standing in for the background - so the wire reads as
	-- running right up against the shape's outline instead of stopping
	-- a hair short of it.
	for _, s in ipairs(stitches) do
		canvas:stitchInto(target, 1, s.row, s.col, s.dir, s.color, STITCH_MAX_STEPS)
	end

	if state.editingConduitDisplay then
		-- The slot-count/spacing controls take over the space where the
		-- IN/OUT/net and ETA stats normally sit.
		local baseRow = 1 + canvasRows
		local cd = state.conduitDisplay
		drawOptionButtonRow(ctx, target, w, baseRow + 1, "Slots", SLOT_COUNT_STEPS, cd.activeCount,
			function(v)
				cd.activeCount = v
				saveSettingsNow()
			end)
		drawOptionButtonRow(ctx, target, w, baseRow + 2, "Spacing", SPACING_STEPS, cd.spacing,
			function(v)
				cd.spacing = v
				saveSettingsNow()
			end)
		return
	end

	-- Stats, centered, below the widget.
	local function centered(row, text, fg)
		local col = math.max(1, math.floor((w - #text) / 2) + 1)
		target.setCursorPos(col, row)
		target.setBackgroundColor(state.theme.main.bg)
		target.setTextColor(fg or colors.white)
		target.clearLine()
		target.write(text)
	end

	-- Same as centered(), but each segment can have its own color -
	-- used for the IN/net/OUT line, where the net figure is colored
	-- but the "IN:"/"OUT:" labels and their values stay white.
	local function centeredSegments(row, segments)
		local total = 0
		for _, seg in ipairs(segments) do total = total + #seg.text end
		target.setBackgroundColor(state.theme.main.bg)
		target.setCursorPos(1, row)
		target.clearLine()
		local col = math.max(1, math.floor((w - total) / 2) + 1)
		for _, seg in ipairs(segments) do
			target.setCursorPos(col, row)
			target.setTextColor(seg.fg or colors.white)
			target.write(seg.text)
			col = col + #seg.text
		end
	end

	local baseRow = 1 + canvasRows
	local net = throughput.net
	local netColor = net > 0 and colors.lime or (net < 0 and colors.red or colors.lightGray)
	local sign = net > 0 and "+" or (net < 0 and "-" or "")
	centeredSegments(baseRow + 1, {
		{ text = "IN: " },
		{ text = compactEnergy(throughput.input) .. "/t    " },
		{ text = sign .. compactEnergy(math.abs(net)) .. "/t    ", fg = netColor },
		{ text = "OUT: " },
		{ text = compactEnergy(throughput.output) .. "/t" },
	})

	local etaLabel, etaSeconds
	if net > 0 then
		etaLabel = "Full in"
		etaSeconds = (info.max - info.stored) / (net * 20)
	elseif net < 0 then
		etaLabel = "Empty in"
		etaSeconds = info.stored / (-net * 20)
	else
		etaLabel = "Stable"
		etaSeconds = math.huge
	end
	local etaText = etaSeconds == math.huge and etaLabel or (etaLabel .. ": " .. formatTime(etaSeconds))
	centered(baseRow + 2, etaText, colors.lightGray)

	-- Flanking the ETA line: two bars breaking IN/OUT down by conduit
	-- color, each conduit's share sized proportionally to its current
	-- rate. Widest share first, ties broken by color so the order is
	-- stable frame to frame.
	local inColors, outColors = {}, {}
	local totalIn, totalOut = 0, 0
	for _, c in ipairs(state.conduits) do
		local rate = energy.getMeterRate(c.meterName) or 0
		if rate > 0 then
			if c.direction == "out" then
				outColors[c.color] = (outColors[c.color] or 0) + rate
				totalOut = totalOut + rate
			else
				inColors[c.color] = (inColors[c.color] or 0) + rate
				totalIn = totalIn + rate
			end
		end
	end

	local BAR_CHAR = string.char(140)
	local function drawProportionalBar(x, width, amounts, total, dir)
		if width <= 0 or total <= 0 then return end

		local sorted = {}
		for color, amt in pairs(amounts) do
			table.insert(sorted, { color = color, amt = amt })
		end
		table.sort(sorted, function(a, b)
			if a.amt == b.amt then return a.color < b.color end
			return a.amt > b.amt
		end)

		-- Largest-remainder rounding: each share's width is its exact
		-- fraction of whatever's left, rounded to the nearest column, so
		-- small shares still round up to at least 1 column when there's
		-- room, instead of every share flooring down and losing a
		-- column or two off the total width.
		local remainingWidth, remainingTotal = width, total
		local cx = (dir == "left") and (x + width - 1) or x
		for _, item in ipairs(sorted) do
			if remainingTotal <= 0 or remainingWidth <= 0 then break end
			local cellWidth = math.min(remainingWidth, math.floor(item.amt / remainingTotal * remainingWidth + 0.5))
			if cellWidth > 0 then
				local startX = (dir == "left") and (cx - cellWidth + 1) or cx
				target.setCursorPos(startX, baseRow + 2)
				target.setBackgroundColor(state.theme.main.bg)
				target.setTextColor(item.color)
				target.write(string.rep(BAR_CHAR, cellWidth))
				cx = cx + ((dir == "left") and -cellWidth or cellWidth)
				remainingWidth = remainingWidth - cellWidth
			end
			remainingTotal = remainingTotal - item.amt
		end
	end

	local etaCol = math.max(1, math.floor((w - #etaText) / 2) + 1)
	local rightBarX = etaCol + #etaText + 1
	drawProportionalBar(2, etaCol - 3, inColors, totalIn, "right")
	drawProportionalBar(rightBarX, w - rightBarX, outColors, totalOut, "left")
end


return {
	drawTopBar = drawTopBar,
	drawWidgetScreen = drawWidgetScreen,
}

end