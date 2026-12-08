-- dlib/options.lua
--
-- Everything to do with the floating Options window: the Settings
-- grid (Theme / Rendering / Conduits / Conduit Display), the Conduits
-- tab (list, detail, link-gate, and the creation wizard), text entry,
-- and the color-picker/border/button chrome those screens are built
-- from.
--
-- Loaded once from dracore.lua as:
--   local Options = dofile("dlib/options.lua")(App)
-- Exposes Options.drawOptionsScreen(ctx, monW, monH) - the only entry
-- point dracore.lua's redraw loop needs - and Options.hideOptionsWindow(ctx),
-- called when the popup closes so the base screen redraws clean underneath it.
--------------------------------------------------------------------
return function(App)

local state = App.state
local Render = App.Render
local energy = App.energy
local screens = App.screens
local addButton = App.addButton
local CONTENT_BG = App.CONTENT_BG

local cancelTextEntry = App.cancelTextEntry
local startTextEntry = App.startTextEntry
local closeOptions = App.closeOptions

local saveConduitsNow = App.saveConduitsNow
local saveSettingsNow = App.saveSettingsNow
local findConduitByMeter = App.findConduitByMeter
local findConduitByFlowGate = App.findConduitByFlowGate
local withoutClaimed = App.withoutClaimed

local formatEnergy = App.formatEnergy
local detectStyle = App.detectStyle
local setupBuffers = App.setupBuffers

local drawTallButton = Render.drawTallButton
local drawButton = Render.drawButton


-- A full-width list-row "button": fills the row edge-to-edge (inset
-- one column each side to match the panel margin) with fillColor,
-- then hands off to drawContent(x1, y) to lay out custom text (icon,
-- name, right-aligned value, etc.) on top of that fill.
local function drawListButton(ctx, win, geom, y, fillColor, drawContent, action)
	local x1, x2 = 2, geom.ow - 1
	win.setCursorPos(x1, y)
	win.setBackgroundColor(fillColor)
	win.write(string.rep(" ", math.max(0, x2 - x1 + 1)))
	if drawContent then drawContent(x1, y) end
	win.setBackgroundColor(CONTENT_BG)
	if action then
		addButton(ctx, geom.ox + x1 - 1, geom.oy + y - 1, geom.ox + x2 - 1, geom.oy + y - 1, action)
	end
end

-- A "[-] Label: value [+]" stepper row, used for the Text Scale and
-- Update Speed sub-pages.
local function drawStepper(ctx, win, geom, row, label, get, set, step, lo, hi, fmt)
	local valueText = fmt(get())
	local line = ("[-] %s: %s [+]"):format(label, valueText)
	local col = math.max(1, math.floor((geom.ow - #line) / 2) + 1)
	win.setCursorPos(col, row)
	win.setTextColor(colors.white)
	win.write(line)

	local minusX = col + 1
	local plusX = col + #line - 2

	addButton(ctx, geom.ox + minusX - 1, geom.oy + row - 1, geom.ox + minusX - 1, geom.oy + row - 1, function()
		set(math.max(lo, get() - step))
	end)
	addButton(ctx, geom.ox + plusX - 1, geom.oy + row - 1, geom.ox + plusX - 1, geom.oy + row - 1, function()
		set(math.min(hi, get() + step))
	end)
end

-- Scaling button grid with pagination. Packs `items` ({ label, fill,
-- textColor, action }) into as many ~13-wide columns as fit, grows
-- button height to fill spare space, and switches to 1-row-tall
-- buttons + "< Prev"/"Next >" corners if it doesn't all fit on one
-- page. `pageState` ({ page = N }) is owned by the caller so multiple
-- grids can each track their own page.
local GRID_MIN_WIDTH = 13
local GRID_MAX_HEIGHT = 3

local function drawButtonGrid(ctx, win, geom, items, startRow, endRow, pageState)
	if #items == 0 or endRow < startRow then return end

	local availW = geom.ow - 2 -- inset 1 column each side
	local availH = endRow - startRow + 1
	if availW < 1 then return end

	local cols = math.max(1, math.floor(availW / GRID_MIN_WIDTH))
	cols = math.min(cols, #items)
	local btnW = math.floor(availW / cols)

	local rowsNeeded = math.ceil(#items / cols)
	-- A blank row separates each pair of button rows so they don't
	-- touch, hence the "-1" gap rows below (none needed after the
	-- last row of buttons).
	local gapRows = math.max(0, rowsNeeded - 1)
	local usePagination = (rowsNeeded + gapRows) > availH

	local btnH, gridRows, perPage
	if usePagination then
		btnH = 1
		local rowsAvail = math.max(1, availH - 1) -- reserve the last row for page controls
		gridRows = math.max(1, math.floor((rowsAvail + 1) / 2)) -- each row after the first costs 2 (button + gap)
		perPage = cols * gridRows
	else
		local availForButtons = math.max(rowsNeeded, availH - gapRows)
		btnH = math.max(1, math.min(GRID_MAX_HEIGHT, math.floor(availForButtons / rowsNeeded)))
		gridRows = rowsNeeded
		perPage = #items
	end

	local totalPages = math.max(1, math.ceil(#items / perPage))
	pageState.page = math.min(math.max(pageState.page or 1, 1), totalPages)
	local pageStart = (pageState.page - 1) * perPage + 1
	local pageEnd = math.min(#items, pageStart + perPage - 1)

	local x0 = 2
	local row, col = startRow, 0
	for i = pageStart, pageEnd do
		local item = items[i]
		local x = x0 + col * btnW
		drawTallButton(ctx, win, geom, x, row, btnW - 1, btnH, item.label,
			item.fill or state.theme.window.buttonFill,
			item.textColor or state.theme.window.buttonText,
			item.action)

		col = col + 1
		if col >= cols then
			col = 0
			row = row + btnH + 1 -- +1: a blank row before the next button row
		end
	end

	if usePagination then
		local navRow = startRow + gridRows + (gridRows - 1) -- gridRows button rows + the gaps between them
		if pageState.page > 1 then
			drawButton(ctx, win, geom, x0, navRow, 9, "< Prev", state.theme.window.buttonFill, state.theme.window.buttonText, function()
				pageState.page = pageState.page - 1
			end)
		end
		if pageState.page < totalPages then
			local w = 9
			drawButton(ctx, win, geom, geom.ow - 1 - w, navRow, w, "Next >", state.theme.window.buttonFill, state.theme.window.buttonText, function()
				pageState.page = pageState.page + 1
			end)
		end
		local pageText = ("Page %d/%d"):format(pageState.page, totalPages)
		local pcol = math.max(1, math.floor((geom.ow - #pageText) / 2) + 1)
		win.setCursorPos(pcol, navRow)
		win.setTextColor(colors.lightGray)
		win.write(pageText)
	end
end

--------------------------------------------------------------------
local function ensureOptionsWindow(ctx, monW, monH)
	local geom = ctx.optionsGeom
	if ctx.optionsWin and geom and geom.monW == monW and geom.monH == monH then
		return ctx.optionsContent, geom
	end

	-- Tall enough to comfortably fit the settings grid / conduits list
	-- AND the full onscreen keyboard; smaller screens just clamp to
	-- what's actually available, and content truncates/paginates
	-- gracefully rather than erroring (the physical keyboard always
	-- still works as a fallback for typing, regardless of size).
	local ow = math.min(monW, math.max(30, math.floor(monW * 0.9)))
	local oh = math.min(monH - 1, math.max(22, math.floor(monH * 0.85))) -- stay clear of the top bar
	oh = math.max(oh, 3)
	local ox = math.floor((monW - ow) / 2) + 1
	local oy = math.max(2, math.floor((monH - oh) / 2) + 1)

	-- window.create wants an actual terminal object as its parent -
	-- a monitor peripheral is fine, but the bare `term` API table
	-- itself isn't a "recommended" parent (it's a redirect proxy);
	-- term.current() is the real terminal object it currently points
	-- at, which is what we want for the computer's own screen.
	local parent = ctx.buffer
	ctx.optionsWin = window.create(parent, ox, oy, ow, oh, false)

	local iw, ih = math.max(1, ow - 2), math.max(1, oh - 2)
	ctx.optionsContent = window.create(ctx.optionsWin, 2, 2, iw, ih, false)

	ctx.optionsGeom = {
		monW = monW, monH = monH,
		ox = ox + 1, oy = oy + 1, -- absolute screen position of the CONTENT area
		ow = iw, oh = ih, -- content dimensions (what every draw function uses)
		outerOw = ow, outerOh = oh, -- full bordered-window dimensions
	}
	return ctx.optionsContent, ctx.optionsGeom
end

-- Hides the popup (if it exists) without touching what's underneath;
-- the caller is expected to redraw the base screen afterwards.
local function hideOptionsWindow(ctx)
	if ctx.optionsContent then
		ctx.optionsContent.setVisible(false)
	end
	if ctx.optionsWin then
		ctx.optionsWin.setVisible(false)
	end
end

--------------------------------------------------------------------
--------------------------------------------------------------------
-- Conduit palette + wizard state transitions
--------------------------------------------------------------------
local COLOR_PALETTE = {
	colors.red, colors.orange, colors.yellow, colors.lime, colors.green,
	colors.cyan, colors.lightBlue, colors.blue, colors.purple, colors.magenta,
	colors.pink, colors.white, colors.lightGray, colors.gray, colors.brown,
	colors.black,
}

-- The 16 dye colors, laid out exactly as the original color picker
-- did: a 2-wide by 8-tall grid with a gray padding box behind it.
-- Used specifically for picking a conduit's color (wizard + change
-- color), which wants every color visible at once rather than a
-- flowing single-property palette.
local ALL_COLORS = {
	colors.white, colors.orange, colors.magenta, colors.lightBlue,
	colors.yellow, colors.lime, colors.pink, colors.gray,
	colors.lightGray, colors.cyan, colors.purple, colors.blue,
	colors.brown, colors.green, colors.red, colors.black,
}

-- Color grid anchored at content-local (x, y), with a one-cell padding
-- box behind it and a click region per swatch. Defaults to 2-wide x
-- 8-tall; pass gridW/gridH to lay the same 16 swatches out
-- differently. If `flankColor` is given, draws a rule in that color
-- from the panel's edges into the padding box, so it reads as one
-- "-------[ swatches ]-------" band.
local function drawColorGrid(ctx, win, geom, x, y, onPick, gridW, gridH, borderColor, flankColor, panelW)
	gridW, gridH = gridW or 2, gridH or 8
	local cellW = 3
	borderColor = borderColor or colors.gray

	local boxLeft, boxRight = x - 1, x + (gridW * cellW)
	local boxTop, boxBottom = y - 1, y + gridH

	win.setBackgroundColor(borderColor)
	for row = boxTop, boxBottom do
		win.setCursorPos(boxLeft, row)
		win.write(string.rep(" ", boxRight - boxLeft + 1))
	end

	if flankColor and panelW then
		local flankRow = boxTop + math.floor((boxBottom - boxTop) / 2)
		win.setBackgroundColor(flankColor)
		if boxLeft - 2 >= 2 then
			win.setCursorPos(2, flankRow)
			win.write(string.rep(" ", boxLeft - 2))
		end
		if boxRight + 2 <= panelW + 1 then
			win.setCursorPos(boxRight + 2, flankRow)
			win.write(string.rep(" ", panelW + 1 - (boxRight + 2) + 1))
		end
	end

	for i, col in ipairs(ALL_COLORS) do
		local row = math.floor((i - 1) / gridW)
		local colIdx = (i - 1) % gridW
		local px, py = x + (colIdx * cellW), y + row

		win.setBackgroundColor(col)
		win.setCursorPos(px, py)
		win.write(string.rep(" ", cellW))

		addButton(ctx, geom.ox + px - 1, geom.oy + py - 1, geom.ox + px + cellW - 2, geom.oy + py - 1, function()
			onPick(col)
		end)
	end

	win.setBackgroundColor(CONTENT_BG)
	return y + gridH
end

--------------------------------------------------------------------
-- Contrast safety: red-on-red or blue-on-blue (an indicator color
-- sitting on a same-colored button fill) is unreadable, so whenever
-- the button fill IS the color we'd draw an indicator in, swap to a
-- lighter cousin instead (red -> orange, blue -> lightBlue).
--------------------------------------------------------------------
local function adjustForButtonContrast(c)
	local bf = state.theme.window.buttonFill
	if c == colors.red and bf == colors.red then return colors.orange end
	if c == colors.blue and bf == colors.blue then return colors.lightBlue end
	return c
end

--------------------------------------------------------------------
-- A short subpixel "color bar": each character cell lights only its
-- middle sub-row in `fgColor`, leaving the top and bottom sub-rows
-- showing `bgColor` - i.e. a thin `fgColor` stripe running through a
-- `bgColor` field, all inside ordinary single-row buttons.
--------------------------------------------------------------------
local function drawColorBar(win, x, y, width, fgColor, bgColor)
	if width < 1 then return end
	local char, fg, bg = Render.teletextChar(false, false, true, true, false, false, fgColor, bgColor)
	win.blit(string.rep(char, width), string.rep(colors.toBlit(fg), width), string.rep(colors.toBlit(bg), width))
end

--------------------------------------------------------------------
-- Subpixel-thin window border: top edge 2 subpixels thick, the other
-- three edges 1 subpixel thick, drawn directly on the outer window's
-- perimeter cells (so it sits flush with the window's outer edge
-- instead of eating a full extra character of space).
--------------------------------------------------------------------
local function drawThinBorder(outer, ow, oh, borderColor)
	local toBlit = colors.toBlit
	local bg = colors.black

	local function put(x, y, tl, tr, ml, mr, bl, br)
		local ch, fg, bgc = Render.teletextChar(tl, tr, ml, mr, bl, br, borderColor, bg)
		outer.setCursorPos(x, y)
		outer.blit(ch, toBlit(fg), toBlit(bgc))
	end

	for x = 1, ow do
		if x == 1 then
			put(x, 1, true, true, true, true, true, false) -- top-left corner
		elseif x == ow then
			put(x, 1, true, true, true, true, false, true) -- top-right corner
		else
			put(x, 1, true, true, true, true, false, false) -- top edge, 2 subpixels thick
		end
	end

	if oh > 1 then
		for x = 1, ow do
			if x == 1 then
				put(x, oh, true, false, true, false, true, true) -- bottom-left corner
			elseif x == ow then
				put(x, oh, false, true, false, true, true, true) -- bottom-right corner
			else
				put(x, oh, false, false, false, false, true, true) -- bottom edge, 1 subpixel thick
			end
		end
	end

	for y = 2, oh - 1 do
		put(1, y, true, false, true, false, true, false)  -- left edge, 1 subpixel thick
		put(ow, y, false, true, false, true, false, true) -- right edge, 1 subpixel thick
	end
end

-- Shared paging state for whichever pick-list screen is currently
-- showing (meter step, gate step, or link-gate) - only one is ever
-- visible at a time, so one slot covers all of them. Declared up here
-- (rather than next to drawPickList itself) since startConduitWizard/
-- openConduits, both earlier in the file, need to reset it too.
local pickListPage = { page = 1 }

local function startConduitWizard()
	state.wizard = { step = "meter" }
	state.conduitView = "list"
	pickListPage.page = 1
end

local function cancelWizard()
	state.wizard = nil
end

local function finishWizard()
	local w = state.wizard
	table.insert(state.conduits, {
		name = w.name,
		color = w.color,
		meterName = w.meterName,
		flowGateName = w.flowGateName, -- nil if skipped
		direction = "in", -- default; togglable afterwards from the detail view
		slot = nil, -- placeholder for a future inventory slot assignment
	})
	saveConduitsNow()
	state.wizard = nil
	state.conduitView = "list"
end

-- Opens the Conduits section fresh from the settings grid, clearing
-- out any leftover wizard/detail/paging state from a previous visit.
local function openConduits()
	if App.textEntry then cancelTextEntry() end
	state.wizard = nil
	state.conduitView = "list"
	state.conduitDetailIndex = nil
	state.conduitListPage.page = 1
	pickListPage.page = 1
	state.settingsView = "conduits"
end

--------------------------------------------------------------------
-- Shared small-screen widgets, all working in window-local
-- coordinates but registering buttons in absolute screen coordinates
-- (absoluteX = geom.ox + localX - 1, and likewise for Y - that's
-- what monitor_touch/mouse_click reports).
--------------------------------------------------------------------
--------------------------------------------------------------------

-- An optional right-aligned secondary action on row 3 (e.g. "Skip").
-- The back button itself now lives once, in the title bar - see
-- optionsBackAction() - rather than being redrawn on every sub-view.
local function drawSecondaryAction(ctx, win, geom, rightLabel, onRight)
	local rightText = "[" .. rightLabel .. "]"
	local rightCol = geom.ow - #rightText - 1
	win.setCursorPos(rightCol, 3)
	win.setBackgroundColor(colors.black)
	win.setTextColor(colors.cyan)
	win.write(rightText)
	local rightEnd = rightCol + #rightText - 1
	addButton(ctx, geom.ox + rightCol - 1, geom.oy + 3 - 1, geom.ox + rightEnd - 1, geom.oy + 3 - 1, onRight)
	win.setBackgroundColor(CONTENT_BG)
end

-- A vertical list of tappable rows, rendered as filled buttons with a
-- blank spacer row between each so every entry reads as its own
-- button. Items past startRow/endRow aren't shown (no scrolling yet).
-- `annotate(name)`, if given, returns extra dimmed text after the name
-- (e.g. "in use").
local function drawPickList(ctx, win, geom, items, startRow, endRow, onPick, emptyText, annotate)
	if #items == 0 then
		local col = math.max(1, math.floor((geom.ow - #emptyText) / 2) + 1)
		win.setCursorPos(col, startRow)
		win.setTextColor(colors.lightGray)
		win.write(emptyText)
		return
	end

	local availH = endRow - startRow + 1
	-- Each row costs 2 (the button + its blank separator row below).
	local perPageFit = math.max(1, math.floor((availH + 1) / 2))
	local usePagination = #items > perPageFit

	local perPage = perPageFit
	if usePagination then
		local navAvailH = availH - 1 -- reserve the last row for page nav
		perPage = math.max(1, math.floor((navAvailH + 1) / 2))
	end

	local totalPages = math.max(1, math.ceil(#items / perPage))
	pickListPage.page = math.min(math.max(pickListPage.page or 1, 1), totalPages)
	local pageStart = (pickListPage.page - 1) * perPage + 1
	local pageEnd = math.min(#items, pageStart + perPage - 1)

	local row = startRow
	for i = pageStart, pageEnd do
		local name = items[i]
		local suffix = annotate and annotate(name)
		drawListButton(ctx, win, geom, row, state.theme.window.buttonFill, function(x1, y)
			win.setCursorPos(x1 + 1, y)
			win.setTextColor(state.theme.window.buttonText)
			local prefix = string.char(16) .. " " .. name -- CP437 16 = a right-pointing arrow
			win.write(prefix)
			if suffix then
				win.setTextColor(colors.lightGray)
				win.write(" " .. suffix)
			end
		end, function()
			onPick(name)
		end)

		row = row + 2 -- +1 blank separator row
	end

	if usePagination then
		local navRow = endRow
		if pickListPage.page > 1 then
			drawButton(ctx, win, geom, 2, navRow, 9, "< Prev", state.theme.window.buttonFill, state.theme.window.buttonText, function()
				pickListPage.page = pickListPage.page - 1
			end)
		end
		if pickListPage.page < totalPages then
			local w = 9
			drawButton(ctx, win, geom, geom.ow - 1 - w, navRow, w, "Next >", state.theme.window.buttonFill, state.theme.window.buttonText, function()
				pickListPage.page = pickListPage.page + 1
			end)
		end
		local pageText = ("Page %d/%d"):format(pickListPage.page, totalPages)
		local pcol = math.max(1, math.floor((geom.ow - #pageText) / 2) + 1)
		win.setCursorPos(pcol, navRow)
		win.setTextColor(colors.lightGray)
		win.write(pageText)
	end
end

-- Conduits tab - list view. Each row: IN/OUT bullet (blue/red), name
-- in its own color, a flow-gate status bar (red=stopped, blue=
-- limited, blends in = unlimited/unlinked), and the live rate. Row
-- background is gray, or light gray if the conduit's own color is
-- gray, so the name text doesn't vanish into it.
local function isCombinedDeviceName(name)
	local isMeter, isGate = false, false
	for _, n in ipairs(energy.getMeterNames()) do if n == name then isMeter = true break end end
	for _, n in ipairs(energy.getFlowGateNames()) do if n == name then isGate = true break end end
	return isMeter and isGate
end

local function gateIndicatorColor(c, rowBg)
	local gateName = c.flowGateName
	if not gateName and c.meterName and isCombinedDeviceName(c.meterName) then
		gateName = c.meterName
	end
	if not gateName then return rowBg end
	local status = energy.getFlowGateStatus(gateName)
	if not status or not status.enabled then
		return rowBg -- unlimited (or gone) -> blends into the row
	end
	if status.limit == 0 then
		return colors.red -- stopped
	end
	return colors.blue -- limited to a specific value
end

local function drawConduitRow(ctx, win, geom, row, i, c)
	c.direction = c.direction or "in"
	local rate = energy.getMeterRate(c.meterName)
	local rateText = rate and (formatEnergy(rate) .. "/t") or "offline"
	local rowBg = (c.color == colors.gray) and colors.lightGray or colors.gray

	drawListButton(ctx, win, geom, row, rowBg, function(x1, y)
		local isOut = c.direction == "out"
		local dirColor = isOut and colors.red or colors.blue
		local dirLabel = isOut and "OUT" or "IN "

		win.setCursorPos(x1 + 1, y)
		win.setTextColor(dirColor)
		win.write(string.char(7) .. dirLabel) -- CP437 7 = a filled bullet, right at the start

		local nameX = x1 + 1 + 4 + 1 -- bullet(1) + label(3) + a space before the name
		local gateColor = gateIndicatorColor(c, rowBg)
		local rateCol = (geom.ow - 1) - #rateText

		local name = c.name
		local nameWidth = math.max(1, rateCol - 2 - nameX)
		if #name > nameWidth then
			name = name:sub(1, math.max(1, nameWidth - 1)) .. "."
		end
		win.setCursorPos(nameX, y)
		win.setTextColor(c.color)
		win.write(name)

		-- The color bar picks up right after the name and runs all
		-- the way to the first digit of the rate; the gate indicator
		-- draws on top of its tail end.
		local barX = nameX + #name
		local barWidth = math.max(0, rateCol - barX)
		drawColorBar(win, barX, y, barWidth, c.color, rowBg)

		local rateColStart = rateCol - 2
		win.setCursorPos(rateColStart, y)
		win.setTextColor(gateColor)
		win.write(string.char(7) .. " ")

		win.setCursorPos(rateCol, y)
		win.setTextColor(dirColor)
		win.write(rateText)
	end, function()
		state.conduitDetailIndex = i
		state.conduitView = "detail"
	end)
end

-- A row of sortable column headers above the list - tapping one
-- sorts by that column, tapping the active one again reverses it.
local CONDUIT_SORT_COLUMNS = {
	{ key = "direction", label = "In/Out", x = 2, w = 9 },
	{ key = "name", label = "Name", x = 12, w = 12 },
	{ key = "rate", label = "Rate", x = nil, w = 9 }, -- x resolved at draw time (right-aligned)
}

local function sortConduits()
	local sort = state.conduitSort
	if not sort.key then return end
	table.sort(state.conduits, function(a, b)
		local av, bv
		if sort.key == "direction" then
			av, bv = (a.direction or "in"), (b.direction or "in")
		elseif sort.key == "rate" then
			av = energy.getMeterRate(a.meterName) or -math.huge
			bv = energy.getMeterRate(b.meterName) or -math.huge
		else
			av, bv = a.name:lower(), b.name:lower()
		end
		if av == bv then return false end
		if sort.asc then return av < bv else return av > bv end
	end)
end

local function drawConduitHeader(ctx, win, geom, row)
	for _, colDef in ipairs(CONDUIT_SORT_COLUMNS) do
		local x = colDef.x or (geom.ow - colDef.w)
		local active = state.conduitSort.key == colDef.key
		local arrow = active and (state.conduitSort.asc and " v" or " ^") or ""
		drawButton(ctx, win, geom, x, row, colDef.w, colDef.label .. arrow,
			active and colors.cyan or colors.black,
			active and colors.black or colors.lightGray,
			function()
				if state.conduitSort.key == colDef.key then
					state.conduitSort.asc = not state.conduitSort.asc
				else
					state.conduitSort.key = colDef.key
					state.conduitSort.asc = true
				end
				sortConduits()
			end)
	end
end

-- Rows are 2 lines tall (the row itself + a blank separator). If more
-- conduits are connected than fit in the available space, the list
-- pages dynamically - shared by the list itself and the nav row's
-- Prev/Next buttons below.
--
-- `state.conduitListPage.page` is shared across every screen, but
-- `availRows` (and so `totalPages`) is per-screen - a monitor with
-- less room fits fewer rows per page than a bigger one. This must
-- never WRITE a screen-specific clamp back into the shared page
-- number, or the smallest attached screen would silently drag every
-- other screen back to page 1 on its next redraw. Only Prev/Next
-- (drawConduitNavRow) change the real, shared page.
local function conduitPaging(availRows)
	local rowsPerItem = 2
	local perPage = math.max(1, math.floor((availRows + 1) / rowsPerItem))
	local totalPages = math.max(1, math.ceil(#state.conduits / perPage))
	local page = math.min(math.max(state.conduitListPage.page or 1, 1), totalPages)
	local pageStart = (page - 1) * perPage + 1
	local pageEnd = math.min(#state.conduits, pageStart + perPage - 1)
	return pageStart, pageEnd, totalPages, page
end

-- "+ New Conduit" sits centered under the list, flanked by Prev/Next
-- when there's more than one page. On an external monitor with
-- enough vertical headroom, all three render as taller, easier-to-
-- tap buttons instead of the normal single-row size.
local function drawConduitNavRow(ctx, win, geom, row, height, totalPages, page)
	local pageState = state.conduitListPage
	local newLabel = "+ New Conduit"
	local newW = #newLabel + 2
	local midX = math.max(1, math.floor((geom.ow - newW) / 2) + 1)

	drawTallButton(ctx, win, geom, midX, row, newW, height, newLabel, state.theme.window.buttonFill, state.theme.window.buttonText, startConduitWizard)

	if totalPages > 1 then
		local navW = 9
		if page > 1 then
			drawTallButton(ctx, win, geom, 2, row, navW, height, "< Prev", state.theme.window.buttonFill, state.theme.window.buttonText, function()
				pageState.page = page - 1
			end)
		end
		if page < totalPages then
			drawTallButton(ctx, win, geom, geom.ow - 1 - navW, row, navW, height, "Next >", state.theme.window.buttonFill, state.theme.window.buttonText, function()
				pageState.page = page + 1
			end)
		end
	end
end

local function drawConduitsListView(ctx, win, geom)
	drawConduitHeader(ctx, win, geom, 3)

	-- Reserve the bottom row(s) for New Conduit + pagination; taller
	-- when there's a real monitor with the vertical room to spare.
	local navHeight = (ctx.isMonitor and geom.oh >= 16) and 2 or 1
	local navRow = geom.oh - navHeight + 1
	local listStartRow, listEndRow = 5, navRow - 2

	if #state.conduits == 0 then
		local text = "No conduits yet"
		local col = math.max(1, math.floor((geom.ow - #text) / 2) + 1)
		win.setCursorPos(col, listStartRow)
		win.setTextColor(colors.lightGray)
		win.write(text)
		drawConduitNavRow(ctx, win, geom, navRow, navHeight, 1, 1)
		return
	end

	local availRows = listEndRow - listStartRow + 1
	local pageStart, pageEnd, totalPages, page = conduitPaging(availRows)

	local row = listStartRow
	for i = pageStart, pageEnd do
		drawConduitRow(ctx, win, geom, row, i, state.conduits[i])
		row = row + 2
	end

	drawConduitNavRow(ctx, win, geom, navRow, navHeight, totalPages, page)
end

--------------------------------------------------------------------
--------------------------------------------------------------------
-- Conduits tab - detail view (flow control lives here)
--------------------------------------------------------------------
local function drawConduitDetailView(ctx, win, geom)
	local idx = state.conduitDetailIndex
	local c = state.conduits[idx]
	if not c then
		state.conduitView = "list"
		return
	end
	c.direction = c.direction or "in"

	-- Name/meter/rate share one line, leaving enough headroom for the
	-- rest of the view to fit a standard 51x19 computer terminal, not
	-- just a monitor array.
	local row = 1
	local rate = energy.getMeterRate(c.meterName)
	local rateText = rate and (formatEnergy(rate) .. "/t") or "offline"
	win.setCursorPos(2, row)
	win.setTextColor(c.color)
	win.write(string.char(7) .. " " .. c.name)
	win.setTextColor(colors.lightGray)
	win.write("  " .. c.meterName .. "  ")
	win.setTextColor(colors.white)
	win.write(rateText)
	row = row + 2

	local fullW = geom.ow - 2

	-- Dir / Slot / Rename: three small, roughly-square buttons side by
	-- side (2 rows tall) instead of three long full-width bars.
	local isOut = c.direction == "out"
	local btnGap = 1
	local btnW = math.floor((fullW - 2 * btnGap) / 3)
	local bx = 2

	drawTallButton(ctx, win, geom, bx, row, btnW, 2, "Dir: " .. (isOut and "OUT" or "IN"),
		adjustForButtonContrast(isOut and colors.red or colors.blue), colors.white, function()
			c.direction = isOut and "in" or "out"
			saveConduitsNow()
		end)
	bx = bx + btnW + btnGap

	drawTallButton(ctx, win, geom, bx, row, btnW, 2, "Slot: " .. (c.slot and tostring(c.slot) or "-"),
		colors.gray, colors.white, function()
			startTextEntry("Slot Number", c.slot and tostring(c.slot) or "", true, function(value)
				c.slot = math.floor(value)
				saveConduitsNow()
			end)
		end)
	bx = bx + btnW + btnGap

	drawTallButton(ctx, win, geom, bx, row, fullW - (bx - 2), 2, "Rename", colors.cyan, colors.black, function()
		startTextEntry("Conduit Name", c.name, false, function(value)
			c.name = value
			saveConduitsNow()
		end)
	end)
	row = row + 3 -- 2-tall buttons + a blank line before the next section

	-- Color grid: 8-wide x 2-tall instead of 2-wide x 8-tall, so it
	-- doesn't eat most of the screen vertically - and now centered,
	-- bordered in the conduit's own color, with a rule in that same
	-- color running out to the panel edges on both sides.
	local gridBoxW = 8 * 3 + 2
	local gridX = 2 + math.floor((fullW - gridBoxW) / 2) + 1
	local labelText = "Color"
	win.setCursorPos(2 + math.floor((fullW - #labelText) / 2), row)
	win.setTextColor(colors.white)
	win.write(labelText)
	row = row + 2
	row = drawColorGrid(ctx, win, geom, gridX, row, function(swatch)
		c.color = swatch
		saveConduitsNow()
	end, 8, 2, c.color, c.color, fullW)
	row = row + 2

	-- A fluxite fluxmeter is a single block that acts as both meter and
	-- gate. Support that both as an explicit link (flowGateName == meterName)
	-- and as an implicit built-in (meter exists as a flow gate).
	local gateName = c.flowGateName
	local builtInGate = false
	if not gateName and c.meterName and energy.getFlowGateStatus(c.meterName) then
		gateName = c.meterName
		builtInGate = true
	end

	if gateName then
		local status = energy.getFlowGateStatus(gateName)
		local statusText
		if not status then
			statusText = "disconnected"
		elseif not status.enabled then
			statusText = "Unlimited"
		elseif status.limit == 0 then
			statusText = "Stopped"
		elseif status.limit then
			statusText = "Limit " .. formatEnergy(status.limit) .. "/t"
		else
			statusText = "Limited"
		end
		win.setCursorPos(2, row)
		win.setTextColor(colors.lightGray)
		win.write("Gate: " .. gateName .. "  ")
		win.setTextColor(colors.white)
		win.write("(" .. statusText .. ")")
		row = row + 2

		local halfW = math.floor((fullW - 1) / 2)
		drawButton(ctx, win, geom, 2, row, halfW, "Stop", colors.red, colors.white, function()
			energy.setFlowLimitByName(gateName, 0)
		end)
		drawButton(ctx, win, geom, 2 + halfW + 1, row, fullW - halfW - 1, "Unlimited", colors.lime, colors.black, function()
			energy.clearFlowLimitByName(gateName)
		end)
		row = row + 2

		drawButton(ctx, win, geom, 2, row, fullW, "Set Limit", colors.cyan, colors.black, function()
			startTextEntry("Limit (RF/t)", "", true, function(value)
				energy.setFlowLimitByName(gateName, value)
			end)
		end)
		row = row + 1

		if not builtInGate then
			drawButton(ctx, win, geom, 2, row, fullW, "Unlink Gate", colors.orange, colors.black, function()
				energy.clearFlowLimitByName(c.flowGateName)
				c.flowGateName = nil
				saveConduitsNow()
			end)
			row = row + 1
		end
	else
		drawButton(ctx, win, geom, 2, row, fullW, "Link Flow Gate", colors.cyan, colors.black, function()
			state.conduitView = "linkGate"
			pickListPage.page = 1
		end)
		row = row + 2
	end

	drawButton(ctx, win, geom, 2, row, fullW, "Delete Conduit", colors.red, colors.white, function()
		local linkedGate = c.flowGateName or (builtInGate and gateName) or nil
		if linkedGate then
			energy.clearFlowLimitByName(linkedGate)
		end
		table.remove(state.conduits, idx)
		saveConduitsNow()
		state.conduitView = "list"
		state.conduitDetailIndex = nil
	end)
end

-- Linking a flow gate onto an *existing* conduit (as opposed to
-- during the creation wizard). Unlike the wizard's gate step, this
-- does NOT hide gates already linked elsewhere - it's the one place
-- you're allowed to deliberately re-point a gate: picking one that's
-- already in use un-links it from its current conduit and moves it
-- to this one instead, rather than just being unavailable.
local function drawLinkGateStep(ctx, win, geom)
	local title = "Link a flow gate"
	local col = math.max(1, math.floor((geom.ow - #title) / 2) + 1)
	win.setCursorPos(col, 4)
	win.setTextColor(colors.yellow)
	win.write(title)

	local c = state.conduits[state.conduitDetailIndex]

	drawPickList(ctx, win, geom, energy.getFlowGateNames(), 6, geom.oh - 1, function(name)
		if c then
			local prevOwner = findConduitByFlowGate(name)
			if prevOwner and prevOwner ~= c then
				energy.clearFlowLimitByName(prevOwner.flowGateName)
				prevOwner.flowGateName = nil
			end
			c.flowGateName = name
			saveConduitsNow()
		end
		state.conduitView = "detail"
	end, "No flow gates found", function(name)
		local owner = findConduitByFlowGate(name)
		if owner and owner ~= c then
			return "(in use by " .. owner.name .. ")"
		end
		return nil
	end)
end

--------------------------------------------------------------------
--------------------------------------------------------------------
-- Conduit creation wizard: meter -> name (text entry) -> color -> gate (optional)
--------------------------------------------------------------------
local function drawWizardMeterStep(ctx, win, geom)
	local title = "Pick a meter"
	local col = math.max(1, math.floor((geom.ow - #title) / 2) + 1)
	win.setCursorPos(col, 4)
	win.setTextColor(colors.yellow)
	win.write(title)

	-- Every conduit needs its own meter, so one already claimed by
	-- another conduit isn't offered here at all (unlike re-linking a
	-- flow gate on an existing conduit, there's no "steal" option
	-- during creation - free up the meter from its current conduit
	-- first if that's what you actually want).
	local available = withoutClaimed(energy.getMeterNames(), findConduitByMeter)

	drawPickList(ctx, win, geom, available, 6, geom.oh - 1, function(name)
		state.wizard.meterName = name
		pickListPage.page = 1
		startTextEntry("Conduit Name", "", false, function(value)
			state.wizard.name = value
			state.wizard.step = "color"
		end, function()
			state.wizard = nil -- backing out of naming abandons the wizard
		end)
	end, "No unused energy meters found", function(name)
		return isCombinedDeviceName(name) and "meter+gate" or nil
	end)
end

local function drawWizardColorStep(ctx, win, geom)
	local title = "Pick a color"
	local col = math.max(1, math.floor((geom.ow - #title) / 2) + 1)
	win.setCursorPos(col, 4)
	win.setTextColor(colors.yellow)
	win.write(title)

	local gridX = math.max(2, geom.ow - (2 * 3) - 2) -- right side of the panel
	drawColorGrid(ctx, win, geom, gridX, 6, function(c)
		state.wizard.color = c
		local meterName = state.wizard and state.wizard.meterName or nil
		if meterName and isCombinedDeviceName(meterName) then
			-- Fluxite fluxmeter (and any similar device) is both meter and gate.
			state.wizard.flowGateName = meterName
			finishWizard()
		else
			state.wizard.step = "gate"
			pickListPage.page = 1
		end
	end)
end

local function drawWizardGateStep(ctx, win, geom)
	drawSecondaryAction(ctx, win, geom, "Skip", finishWizard)

	local title = "Link a flow gate? (optional)"
	local col = math.max(1, math.floor((geom.ow - #title) / 2) + 1)
	win.setCursorPos(col, 4)
	win.setTextColor(colors.yellow)
	win.write(title)

	local available = withoutClaimed(energy.getFlowGateNames(), findConduitByFlowGate)
	local meterName = state.wizard and state.wizard.meterName or nil
	local filtered = {}
	for _, name in ipairs(available) do
		-- A combined fluxmeter is already the same device as the meter;
		-- linking it as a separate gate step would be redundant.
		if not (meterName and name == meterName and isCombinedDeviceName(name)) then
			table.insert(filtered, name)
		end
	end

	drawPickList(ctx, win, geom, filtered, 6, geom.oh - 1, function(name)
		state.wizard.flowGateName = name
		finishWizard()
	end, "No unused flow gates found (Skip if meter is a combined fluxmeter)")
end


--------------------------------------------------------------------
-- Text entry rendering (naming a conduit, typing a numeric limit)
--------------------------------------------------------------------
local function drawTextEntry(ctx, win, geom)
	local row = 4
	local promptText = App.textEntry.prompt .. ":"
	win.setCursorPos(2, row)
	win.setTextColor(colors.yellow)
	win.write(promptText)

	local cancelLabel = "[X]"
	drawButton(ctx, win, geom, geom.ow - #cancelLabel, row, #cancelLabel, cancelLabel, colors.red, colors.white, cancelTextEntry)
	row = row + 2

	-- The input field is inset rather than stretched across the full
	-- window width - a fixed, centered box, wide enough to read
	-- comfortably without spanning the whole popup.
	local fieldWidth = math.max(10, math.min(geom.ow - 4, 40))
	local fieldX = math.max(2, math.floor((geom.ow - fieldWidth) / 2) + 1)
	local shown = "> " .. App.textEntry.value .. "_"
	if #shown > fieldWidth then
		shown = shown:sub(#shown - fieldWidth + 1) -- keep the tail visible while typing
	end
	win.setCursorPos(fieldX, row)
	win.setBackgroundColor(colors.black)
	win.write(string.rep(" ", fieldWidth))
	win.setCursorPos(fieldX, row)
	win.setTextColor(colors.white)
	win.write(shown)
	win.setBackgroundColor(CONTENT_BG)
	row = row + 1

	if App.textEntry.numeric then
		win.setCursorPos(2, row)
		win.setTextColor(colors.lightGray)
		win.write("(numbers only)")
	end
	row = row + 1

	-- The keyboard always lives in the lower half of the window,
	-- regardless of how little space the prompt/field used above it.
	local keyboardRow = math.max(row, math.floor(geom.oh / 2) + 1)
	Render.Keyboard.draw(ctx, win, geom, keyboardRow)
end

-- Theme menu: category tabs (Top Bar / Window / Storage) up top, then
-- property pills for the active category and a palette below that
-- sets whichever pill is selected - keeps every color option reachable
-- from one screen instead of a separate page per category.
local THEME_CATEGORIES = {
	{
		key = "topbar", label = "Top Bar",
		select = function() return state.themeSelect.topbar end,
		props = function() return {
			{ label = "Bar", get = function() return state.theme.topBar.bar end, set = function(c) state.theme.topBar.bar = c end },
			{ label = "Text", get = function() return state.theme.topBar.text end, set = function(c) state.theme.topBar.text = c end },
		} end,
	},
	{
		key = "window", label = "Window",
		select = function() return state.themeSelect.window end,
		props = function() return {
			{ label = "Frame", get = function() return state.theme.window.frame end, set = function(c) state.theme.window.frame = c end },
			{ label = "Buttons", get = function() return state.theme.window.buttonFill end, set = function(c) state.theme.window.buttonFill = c end },
			{ label = "Text", get = function() return state.theme.window.buttonText end, set = function(c) state.theme.window.buttonText = c end },
		} end,
	},
	{
		key = "storage", label = "Storage",
		select = function() return state.themeSelect.storage end,
		props = function() return {
			{
				label = "Outline",
				get = function() return state.theme.storage.outline or detectStyle().outline end,
				set = function(c) state.theme.storage.outline = c end,
				resettable = true,
				reset = function() state.theme.storage.outline = nil end,
			},
			{
				label = "Fill",
				get = function() return state.theme.storage.fill or detectStyle().fill end,
				set = function(c) state.theme.storage.fill = c end,
				resettable = true,
				reset = function() state.theme.storage.fill = nil end,
			},
			{
				label = "Shape",
				type = "choice",
				options = {
					{ value = nil, label = "Auto" },
					{ value = "circle", label = "Circle" },
					{ value = "square", label = "Box" },
					{ value = "battery", label = "Battery" },
				},
				get = function() return state.theme.storage.shape end,
				set = function(v) state.theme.storage.shape = v end,
			},
		} end,
	},
	{
		key = "main", label = "Main",
		select = function() return state.themeSelect.main end,
		props = function() return {
			{ label = "Background", get = function() return state.theme.main.bg end, set = function(c) state.theme.main.bg = c end },
		} end,
	},
}

local function drawThemeMenu(ctx, win, geom)
	state.themeCategory = state.themeCategory or "topbar"
	local row, x = 4, 2
	for _, cat in ipairs(THEME_CATEGORIES) do
		local active = state.themeCategory == cat.key
		local label = " " .. cat.label .. " "
		local w = #label
		if x + w > geom.ow then
			x = 2
			row = row + 2
		end
		drawButton(ctx, win, geom, x, row, w, cat.label,
			active and colors.cyan or colors.black,
			active and colors.black or colors.lightGray,
			function() state.themeCategory = cat.key end)
		x = x + w + 1
	end
	row = row + 2

	local activeCat
	for _, cat in ipairs(THEME_CATEGORIES) do
		if cat.key == state.themeCategory then activeCat = cat end
	end
	if not activeCat then return end

	local props = activeCat.props()
	local selectState = activeCat.select()
	selectState.index = math.min(math.max(selectState.index or 1, 1), #props)

	local x2 = 2
	for i, prop in ipairs(props) do
		local active = selectState.index == i
		local label = " " .. prop.label .. " "
		local w = #label
		if x2 + w > geom.ow then
			x2 = 2
			row = row + 2
		end
		drawButton(ctx, win, geom, x2, row, w, prop.label,
			active and colors.cyan or colors.black,
			active and colors.black or colors.lightGray,
			function() selectState.index = i end)
		x2 = x2 + w + 1
	end
	row = row + 2

	local prop = props[selectState.index]
	win.setCursorPos(2, row)
	win.setTextColor(colors.white)
	win.write(prop.label .. ": ")

	if prop.type == "choice" then
		local current = prop.get()
		local currentLabel = "Auto"
		for _, opt in ipairs(prop.options) do
			if opt.value == current then currentLabel = opt.label end
		end
		win.setTextColor(colors.cyan)
		win.write(currentLabel)
		row = row + 2

		local cx = 2
		for _, opt in ipairs(prop.options) do
			local active = current == opt.value
			local label = " " .. opt.label .. " "
			local optW = #label
			if cx + optW > geom.ow then
				cx = 2
				row = row + 2
			end
			drawButton(ctx, win, geom, cx, row, optW, opt.label,
				active and colors.cyan or colors.black,
				active and colors.black or colors.lightGray,
				function()
					prop.set(opt.value)
					saveSettingsNow()
				end)
			cx = cx + optW + 1
		end
		return
	end

	win.setBackgroundColor(prop.get())
	win.write("   ")
	win.setBackgroundColor(CONTENT_BG)
	row = row + 2

	local perRow = math.max(1, math.floor((geom.ow - 2) / 4))
	local colIdx = 0
	for _, c in ipairs(COLOR_PALETTE) do
		if row <= geom.oh then
			local px = 2 + colIdx * 4
			win.setCursorPos(px, row)
			win.setBackgroundColor(c)
			win.write("   ")
			win.setBackgroundColor(CONTENT_BG)
			addButton(ctx, geom.ox + px - 1, geom.oy + row - 1, geom.ox + px + 1 - 1, geom.oy + row - 1, function()
				prop.set(c)
				saveSettingsNow()
			end)
		end
		colIdx = colIdx + 1
		if colIdx >= perRow then
			colIdx = 0
			row = row + 2
		end
	end
	if colIdx > 0 then row = row + 2 end

	if prop.resettable and row <= geom.oh then
		drawButton(ctx, win, geom, 2, row, geom.ow - 2, "Reset to Auto", colors.orange, colors.black, function()
			prop.reset()
			saveSettingsNow()
		end)
	end
end

--------------------------------------------------------------------
-- Rendering menu (custom layout): Text Scale and Update Speed
-- steppers stacked on one screen.
--------------------------------------------------------------------
local function drawRenderingMenu(ctx, win, geom)
	local title = "Rendering"
	local col = math.max(1, math.floor((geom.ow - #title) / 2) + 1)
	win.setCursorPos(col, 4)
	win.setTextColor(colors.yellow)
	win.write(title)

	drawStepper(ctx, win, geom, 6, "Text Scale",
		function() return state.textScale end,
		function(v)
			state.textScale = v
			for _, s in ipairs(screens) do
				if s.isMonitor then s.target.setTextScale(v) end
			end
			setupBuffers() -- text scale changes the character grid size
			saveSettingsNow()
		end,
		0.5, 0.5, 5, function(v) return string.format("%.1f", v) end)

	drawStepper(ctx, win, geom, 8, "Update Speed",
		function() return state.refreshInterval end,
		function(v)
			state.refreshInterval = v
			saveSettingsNow()
		end,
		0.5, 0.5, 5, function(v) return string.format("%.1fs", v) end)
end

--------------------------------------------------------------------
-- Update menu - list GitHub tags/versions and run installer.lua
--------------------------------------------------------------------
local UPDATE_REPO = "evilcarrotoverlord/Dracore"

local function httpGet(url, headers)
	if not http or not http.get then return nil, "HTTP API is disabled" end
	local ok, resOrErr = pcall(function()
		return http.get({ url = url, headers = headers, redirect = true })
	end)
	local res = ok and resOrErr or nil
	if not res then
		-- fallback for CC variants that take (url, headers)
		local ok2, res2, err2 = pcall(http.get, url, headers)
		if ok2 and res2 then
			res = res2
		else
			return nil, (not ok and tostring(resOrErr)) or tostring(err2 or "request failed")
		end
	end
	if type(res) == "string" then
		return nil, res
	end
	if not res or not res.readAll then
		return nil, "no response"
	end
	return res, nil
end

local function fetchGitHubVersions()
	local url = "https://api.github.com/repos/" .. UPDATE_REPO .. "/tags?per_page=30"
	local res, err = httpGet(url, { ["User-Agent"] = "Dracore-Updater", ["Accept"] = "application/vnd.github+json" })
	if not res then return nil, err end
	local body = res.readAll()
	res.close()
	local okJson, data = pcall(textutils.unserialiseJSON, body)
	if not okJson or type(data) ~= "table" then
		return nil, "failed to parse GitHub response"
	end
	local out = {}
	for _, item in ipairs(data) do
		if type(item) == "table" and type(item.name) == "string" then
			table.insert(out, item.name)
		end
	end
	if #out == 0 then return nil, "no versions found" end
	return out, nil
end

local function installerUrlFor(version)
	-- Expected release asset URL, e.g. .../releases/download/0.44/installer.lua
	return string.format("https://github.com/%s/releases/download/%s/installer.lua", UPDATE_REPO, tostring(version))
end

local function runInstaller(version)
	-- Leave the UI and run the installer directly from the release asset URL (no local file).
	state.updateRunning = true
	if term and term.setBackgroundColor then
		term.setBackgroundColor(colors.black)
		term.setTextColor(colors.white)
		term.clear()
		term.setCursorPos(1, 1)
	end
	print("Dracore updater")
	print("Selected version: " .. tostring(version))

	local url = installerUrlFor(version)
	print("Running installer from GitHub...")
	print("URL: " .. url)

	local ran = false
	local installerErr = nil
	if shell and shell.run then
		local okRun, result = pcall(shell.run, "wget", "run", url, tostring(version))
		if okRun and result == true then
			ran = true
		elseif okRun then
			installerErr = "wget run failed"
		else
			installerErr = tostring(result)
		end
	end

	-- Fallback: fetch and execute in-memory (still no file written).
	if not ran then
		local res, err = httpGet(url, { ["User-Agent"] = "Dracore-Updater" })
		if res then
			local body = res.readAll()
			res.close()
			local fn, loadErr = load(body, "=installer", "t", _ENV)
			if not fn and loadstring then fn, loadErr = loadstring(body, "=installer") end
			if not fn then
				print("Failed to load installer: " .. tostring(loadErr))
				state.updateRunning = false
				return
			end
			local okRun, runErr = pcall(fn, tostring(version))
			if not okRun then
				print("Installer error: " .. tostring(runErr))
				state.updateRunning = false
				return
			end
			ran = true
		else
			print("Failed to fetch: " .. tostring(err))
		end
	end

	if not ran then
		print("Could not run installer for version " .. tostring(version))
		if installerErr then print(tostring(installerErr)) end
		state.updateRunning = false
		return
	end

	print("Install complete. Rebooting...")
	sleep(1)
	os.reboot()
end

local function openUpdateMenu()
	state.settingsView = "update"
	state.update.status = "loading"
	state.update.items = {}
	state.update.err = nil
	state.update.page = 1
	local items, err = fetchGitHubVersions()
	if items then
		state.update.status = "ready"
		state.update.items = items
	else
		state.update.status = "error"
		state.update.err = err or "unknown error"
	end
end

local function drawUpdateMenu(ctx, win, geom)
	local title = "Update"
	local col = math.max(1, math.floor((geom.ow - #title) / 2) + 1)
	win.setCursorPos(col, 4)
	win.setTextColor(colors.yellow)
	win.write(title)

	win.setCursorPos(2, 6)
	win.setTextColor(colors.lightGray)
	win.write("Current: v" .. tostring(App.VERSION or "?"))

	if state.update.status == "loading" then
		win.setCursorPos(2, 8)
		win.setTextColor(colors.white)
		win.write("Loading versions from GitHub...")
		return
	end

	if state.update.status == "error" then
		win.setCursorPos(2, 8)
		win.setTextColor(colors.red)
		win.write("Could not load versions")
		win.setCursorPos(2, 9)
		win.setTextColor(colors.lightGray)
		local err = tostring(state.update.err or "unknown error")
		win.write(err:sub(1, math.max(1, geom.ow - 2)))
		drawButton(ctx, win, geom, 2, 11, 12, "Retry", colors.cyan, colors.black, function()
			openUpdateMenu()
		end)
		return
	end

	win.setCursorPos(2, 7)
	win.setTextColor(colors.lightGray)
	win.write("Select a version to install:")

	-- Reuse pick-list pagination via its own page state.
	pickListPage.page = state.update.page or 1
	drawPickList(ctx, win, geom, state.update.items or {}, 9, geom.oh - 1, function(name)
		runInstaller(name)
	end, "No versions found")
	state.update.page = pickListPage.page or 1
end

--------------------------------------------------------------------
-- Settings grid - top-level chooser: Theme, Rendering, Conduits,
-- Conduit Display.
--------------------------------------------------------------------
--------------------------------------------------------------------
local SETTINGS_ITEMS = {
	{ label = "Theme", action = function() state.settingsView = "theme" end },
	{ label = "Rendering", action = function() state.settingsView = "rendering" end },
	{ label = "Conduits", action = openConduits },
	{
		label = "Conduit\nDisplay",
		-- Not a normal sub-page: this closes the popup and drops back
		-- to the main screen itself, in a mode where the conduit
		-- slots can be tapped and reassigned directly.
		action = function()
			state.editingConduitDisplay = true
			closeOptions()
		end,
	},
	{ label = "Update", action = function() openUpdateMenu() end },
}

local function drawSettingsGrid(ctx, win, geom)
	local items = {}
	for _, entry in ipairs(SETTINGS_ITEMS) do
		table.insert(items, { label = entry.label, action = entry.action })
	end
	drawButtonGrid(ctx, win, geom, items, 4, geom.oh - 1, state.settingsGridPage)
end

local function drawSettingsTab(ctx, win, geom)
	if state.settingsView == "theme" then
		drawThemeMenu(ctx, win, geom)
	elseif state.settingsView == "rendering" then
		drawRenderingMenu(ctx, win, geom)
	elseif state.settingsView == "update" then
		drawUpdateMenu(ctx, win, geom)
	else
		drawSettingsGrid(ctx, win, geom)
	end
end

-- Mirrors the back target for whichever sub-view is currently open,
-- so a single "[< Back]" lives once in the title bar instead of
-- being redrawn separately on every sub-view.
local function optionsBackAction()
	if App.textEntry then return nil end -- text entry has no back of its own

	if state.settingsView == "theme" or state.settingsView == "rendering" or state.settingsView == "update" then
		return "Back", function() state.settingsView = "grid" end
	end

	if state.settingsView ~= "conduits" then return nil end

	if state.wizard then
		if state.wizard.step == "meter" then
			return "Cancel", cancelWizard
		elseif state.wizard.step == "color" then
			return "Back", function() state.wizard.step = "meter" end
		elseif state.wizard.step == "gate" then
			return "Back", function() state.wizard.step = "color" end
		end
	elseif state.conduitView == "detail" then
		return "Back", function()
			state.conduitView = "list"
			state.conduitDetailIndex = nil
		end
	elseif state.conduitView == "linkGate" then
		return "Back", function() state.conduitView = "detail" end
	end
	-- Root of the conduits list: back goes up to the settings grid,
	-- since Conduits now lives there rather than as its own top-level
	-- tab.
	return "Back", function() state.settingsView = "grid" end
end

-- The name shown in the title bar: "Conduits" whenever any part of
-- that section is open (list/detail/wizard, including while typing a
-- name for one of them), "Options" everywhere else (the settings
-- grid, Theme, Rendering).
local function optionsWindowTitle()
	if state.settingsView == "conduits" then return "Conduits" end
	return "Options"
end

--------------------------------------------------------------------
-- Options window top-level dispatcher
--------------------------------------------------------------------
local BACK_PLACEHOLDER = "[< Back]" -- reserves consistent width so the title doesn't shift when back is unavailable

local function drawOptionsScreen(ctx, monW, monH)
	local win, geom = ensureOptionsWindow(ctx, monW, monH)
	local outer = ctx.optionsWin

	-- Draw the outer frame as a subpixel-thin border in the window
	-- theme's frame color (light gray by default): 2 subpixels thick
	-- across the top edge, 1 subpixel thick on the other three -
	-- all sitting right on the window's outer edge.
	outer.setVisible(false)
	outer.setBackgroundColor(colors.black)
	outer.clear()
	drawThinBorder(outer, geom.outerOw, geom.outerOh, state.theme.window.frame)

	-- Title row: "[< Back]", the window's name, and "[X]" are all
	-- typed directly onto the border's top edge (row 1 of the OUTER
	-- window, not the content pane below it) rather than getting a
	-- separate row of their own - the border's own thick line fills
	-- whatever space is left between them.
	local outerOx, outerOy = geom.ox - 1, geom.oy - 1
	local frame = state.theme.window.frame

	local backLabel, backAction = optionsBackAction()
	local backText = backLabel and ("[< " .. backLabel .. "]") or BACK_PLACEHOLDER
	outer.setCursorPos(2, 1)
	-- Background always matches the border's own color, whether usable
	-- or not, so it reads as part of the border either way; only the
	-- text color changes - readable when usable, and matching the
	-- background (so it visually disappears) when there's nowhere to
	-- go back to.
	outer.setBackgroundColor(frame)
	outer.setTextColor(backLabel and colors.white or frame)
	outer.write(backText)
	if backLabel then
		addButton(ctx, outerOx + 2 - 1, outerOy, outerOx + 2 + #backText - 2, outerOy, backAction)
	end

	local titleText = " " .. optionsWindowTitle() .. " "
	local titleX = 2 + #backText + 1
	outer.setCursorPos(titleX, 1)
	outer.setBackgroundColor(frame)
	outer.setTextColor(colors.white)
	outer.write(titleText)

	local closeLabel = "[X]"
	local closeX = geom.outerOw - #closeLabel - 1
	outer.setCursorPos(closeX, 1)
	outer.setBackgroundColor(colors.red)
	outer.setTextColor(colors.white)
	outer.write(closeLabel)
	addButton(ctx, outerOx + closeX - 1, outerOy, outerOx + closeX + #closeLabel - 2, outerOy, closeOptions)

	win.setVisible(false) -- draw the content off-screen too, then reveal in one shot (no flicker)
	win.setBackgroundColor(CONTENT_BG)
	win.setTextColor(colors.white)
	win.clear()

	if App.textEntry then
		drawTextEntry(ctx, win, geom)
	elseif state.settingsView == "conduits" then
		if state.wizard then
			if state.wizard.step == "meter" then
				drawWizardMeterStep(ctx, win, geom)
			elseif state.wizard.step == "color" then
				drawWizardColorStep(ctx, win, geom)
			elseif state.wizard.step == "gate" then
				drawWizardGateStep(ctx, win, geom)
			end
		elseif state.conduitView == "detail" then
			drawConduitDetailView(ctx, win, geom)
		elseif state.conduitView == "linkGate" then
			drawLinkGateStep(ctx, win, geom)
		else
			drawConduitsListView(ctx, win, geom)
		end
	else
		drawSettingsTab(ctx, win, geom)
	end

	-- Version number, bottom-right corner of the outer frame, sitting
	-- on the border's own bottom edge the same way the title sits on
	-- the top edge - bumped by +0.001 with every change made to this
	-- script (see App.VERSION in dracore.lua). Text is black. Shown
	-- only on the main Settings grid (Theme/Rendering/Conduits/Conduit
	-- Display), not on every sub-view, and only on App.primaryScreen
	-- (the first attached monitor, or the bare computer terminal if
	-- there isn't one) so it isn't repeated across every mirrored
	-- monitor. Doubles as a hidden button: tapping it starts demo mode
	-- (see App.startDemoMode in dracore.lua).
	if ctx == App.primaryScreen and state.settingsView == "grid" and not App.textEntry then
		local versionText = "v" .. App.VERSION .. " "
		local versionX = math.max(1, geom.outerOw - #versionText)
		outer.setCursorPos(versionX, geom.outerOh)
		outer.setBackgroundColor(frame)
		outer.setTextColor(colors.black)
		outer.write(versionText)
		addButton(ctx, outerOx + versionX - 1, outerOy + geom.outerOh - 1,
			outerOx + versionX + #versionText - 2, outerOy + geom.outerOh - 1, App.startDemoMode)
	end

	win.setVisible(true) -- flush content into the outer frame's buffer
	outer.setVisible(true) -- then flush the whole framed window onto the real screen
end

return {
	drawOptionsScreen = drawOptionsScreen,
	hideOptionsWindow = hideOptionsWindow,
}

end
