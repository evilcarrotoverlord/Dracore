-- Save as "dracore.lua", alongside a "dlib" folder containing
-- energy.lua, render.lua, options.lua and main.lua.
--
-- Draws a big battery-status widget, mirrored onto every attached
-- monitor and the computer's own terminal, all independently
-- touchable and sharing one state. Shape/colors follow the attached
-- storage type (draconic_rf_storage -> circle, inductionPort ->
-- square), overridable in Settings -> Storage Colors. The top bar's
-- [Options] button opens a floating window with Settings (theme/scale/
-- update speed) and Conduits (named energy-meter readouts, optionally
-- linked to a flow gate) tabs. Everything persists to "dracore.conf"
-- next to this script. Naming a conduit shows an onscreen keyboard for
-- touch input; the physical keyboard works too, at the same time.
--
-- File structure:
--   dracore.lua        - this file: config/state, screens, input,
--                         the main loop, and the App table that ties
--                         the four library modules below together.
--   dlib/energy.lua     - RF/FE peripheral handling (storage, meters,
--                         flow gates). Pure library, no UI code.
--   dlib/render.lua     - the sub-pixel "teletext" canvas API, generic
--                         button widgets, and the onscreen keyboard.
--   dlib/options.lua    - the floating Options window (Settings +
--                         Conduits tabs, wizard, text entry).
--   dlib/main.lua       - the main screen: top bar + storage widget.
--------------------------------------------------------------------

local VERSION = "0.046"

-- The shared application table: built up as this file loads, then
-- handed to each dlib module as `dofile("dlib/x.lua")(App)`. Fields
-- that are stable references (state, energy, functions) are safe for
-- a module to alias into a local once at load time; App.textEntry is
-- the one field that gets reassigned during normal use, so modules
-- read it as App.textEntry directly rather than aliasing it.
local App = {}
App.VERSION = VERSION

-- The options window's content pane background is always black; every
-- draw function that needs to restore the panel bg after drawing
-- something else uses this constant.
local CONTENT_BG = colors.black
App.CONTENT_BG = CONTENT_BG

-- Conduit display slot counts are always odd (a center slot plus an
-- equal number of rings above and below it) - selectable directly as
-- buttons (see dlib/main.lua's "Conduit Display" screen) rather than
-- stepped one at a time, so this is the exact set of valid choices.
local SLOT_COUNT_STEPS = { 5, 7, 9 }
local MAX_SLOTS_PER_SIDE = 9 -- 1 center + up to 4 rings above + up to 4 rings below
App.SLOT_COUNT_STEPS = SLOT_COUNT_STEPS
App.MAX_SLOTS_PER_SIDE = MAX_SLOTS_PER_SIDE

local function slotCountIndex(count)
	local best, bestDiff = 1, math.huge
	for i, v in ipairs(SLOT_COUNT_STEPS) do
		if v == count then return i end
		local diff = math.abs(v - count)
		if diff < bestDiff then best, bestDiff = i, diff end
	end
	return best -- snaps anything unexpected (e.g. an old, larger saved value) to the nearest valid step
end

--------------------------------------------------------------------
-- Formatting helpers
--------------------------------------------------------------------
local function formatEnergy(n)
	if n >= 10^18 then return string.format("%.1f ERF", n / 10^18) end
	if n >= 10^15 then return string.format("%.1f PRF", n / 10^15) end
	if n >= 10^12 then return string.format("%.1f TRF", n / 10^12) end
	if n >= 10^9  then return string.format("%.1f GRF", n / 10^9) end
	if n >= 10^6  then return string.format("%.1f MRF", n / 10^6) end
	if n >= 10^3  then return string.format("%.1f kRF", n / 10^3) end
	return n .. " RF"
end

-- Compact variant used for the top-bar readout and the IN/net/OUT
-- line: no space before the unit, and "Mrf"-style casing (prefix
-- letter as usual, "rf" lowercase) instead of formatEnergy's "MRF".
local function compactEnergy(n)
	local sign = n < 0 and "-" or ""
	n = math.abs(n)
	if n >= 10^18 then return sign .. string.format("%.1fErf", n / 10^18) end
	if n >= 10^15 then return sign .. string.format("%.1fPrf", n / 10^15) end
	if n >= 10^12 then return sign .. string.format("%.1fTrf", n / 10^12) end
	if n >= 10^9  then return sign .. string.format("%.1fGrf", n / 10^9) end
	if n >= 10^6  then return sign .. string.format("%.1fMrf", n / 10^6) end
	if n >= 10^3  then return sign .. string.format("%.1fkrf", n / 10^3) end
	return sign .. n .. "rf"
end

local function formatTime(seconds)
	if seconds <= 0 or seconds == math.huge then return "Infinite" end
	local units = {
		{label = "years", sec = 31536000},
		{label = "months", sec = 2592000},
		{label = "days", sec = 86400},
		{label = "hours", sec = 3600},
		{label = "minutes", sec = 60}
	}
	local parts = {}
	for _, u in ipairs(units) do
		if seconds >= u.sec then
			local val = math.floor(seconds / u.sec)
			table.insert(parts, val .. " " .. u.label)
			seconds = seconds % u.sec
		end
		if #parts == 2 then break end
	end
	return #parts > 0 and table.concat(parts, " ") or "< 1 minute"
end

App.formatEnergy = formatEnergy
App.compactEnergy = compactEnergy
App.formatTime = formatTime

--------------------------------------------------------------------
-- Per-shape defaults, keyed by the peripheral type that selects them.
-- These are the fallback ("auto") colors - overridable per-install
-- from Settings -> Storage Colors.
--------------------------------------------------------------------
local SHAPE_STYLES = {
	draconic_rf_storage = {
		shape = "circle",
		outline = colors.red,
		fill = colors.orange,
	},
	inductionPort = {
		shape = "square",
		outline = colors.white,
		fill = colors.lime, -- "light green" in CC's palette
	},
	["fluxite:battery"] = {
		shape = "battery",
		outline = colors.lightGray,
		fill = colors.lime,
	},
}

-- Look at what's currently connected and pick which style to draw
-- the aggregate widget in. Draconic cores take priority if multiple
-- kinds are present; falls back to the circle style if none is found.
local function detectStyle()
	local sawInduction = false
	local sawFluxiteBattery = false
	for _, name in ipairs(peripheral.getNames()) do
		local pType = peripheral.getType(name)
		if pType == "draconic_rf_storage" then
			return SHAPE_STYLES.draconic_rf_storage
		elseif pType == "inductionPort" then
			sawInduction = true
		elseif pType == "fluxite:battery" then
			sawFluxiteBattery = true
		end
	end
	if sawInduction then return SHAPE_STYLES.inductionPort end
	if sawFluxiteBattery then return SHAPE_STYLES["fluxite:battery"] end
	return SHAPE_STYLES.draconic_rf_storage
end

App.SHAPE_STYLES = SHAPE_STYLES
App.detectStyle = detectStyle

-- Config persistence: everything lives in one combined "dracore.conf"
-- file, { conduits = {...}, settings = {...} }. Older separate
-- "conduits.cfg"/"settings.cfg" files get migrated in automatically.
local CONFIG_FILE = "dracore.conf"
local OLD_CONDUITS_FILE = "conduits.cfg"
local OLD_SETTINGS_FILE = "settings.cfg"

local function readSerialisedFile(path)
	if not fs.exists(path) then return nil end
	local f = fs.open(path, "r")
	local data = f.readAll()
	f.close()
	local ok, result = pcall(textutils.unserialise, data)
	if ok and type(result) == "table" then return result end
	return nil
end

local function loadConfig()
	local combined = readSerialisedFile(CONFIG_FILE)
	if combined then return combined end

	-- No combined file yet - pull in whatever the old separate files
	-- have, so upgrading doesn't lose anything.
	return {
		conduits = readSerialisedFile(OLD_CONDUITS_FILE) or {},
		settings = readSerialisedFile(OLD_SETTINGS_FILE) or {},
	}
end

local function saveConfig(config)
	local f = fs.open(CONFIG_FILE, "w")
	f.write(textutils.serialise(config))
	f.close()
end

local configData = loadConfig()

-- Saved config is user-editable/schema-evolving, so a stale or
-- hand-edited file can hand back nil or the wrong type for something a
-- draw call expects to be a plain number or color. Every value pulled
-- from saved config goes through one of these first.
local function sanitizeColor(value, default)
	if type(value) == "number" then return value end
	return default
end

local function sanitizeChoice(value, allowed, default)
	for _, v in ipairs(allowed) do
		if value == v then return value end
	end
	return default
end

local function sanitizeNumber(value, default, min, max)
	local n = tonumber(value)
	if not n then n = default end
	if min then n = math.max(min, n) end
	if max then n = math.min(max, n) end
	return n
end

-- A conduit is { name, color, meterName, flowGateName, direction,
-- slot }. flowGateName is nil until the user links one.
local function sanitizeConduit(c)
	return {
		name = type(c.name) == "string" and c.name or "Conduit",
		color = sanitizeColor(c.color, colors.white),
		meterName = type(c.meterName) == "string" and c.meterName or nil,
		flowGateName = type(c.flowGateName) == "string" and c.flowGateName or nil,
		direction = (c.direction == "out") and "out" or "in",
		slot = tonumber(c.slot),
	}
end

local function loadConduits()
	local list = {}
	for _, c in ipairs(configData.conduits or {}) do
		table.insert(list, sanitizeConduit(c))
	end
	return list
end

local function saveConduits(conduits)
	configData.conduits = conduits
	saveConfig(configData)
end

-- UI state, shared across every screen (opening the options window,
-- typing a name, etc. on one screen shows up on all of them). Options
-- pane background is always black (CONTENT_BG); the main widget
-- screen gets its own themeable background via theme.main.bg.
local DEFAULT_THEME = {
	topBar = { bar = colors.gray, text = colors.cyan },
	window = { frame = colors.lightGray, buttonFill = colors.green, buttonText = colors.black },
	storage = { outline = nil, fill = nil, shape = nil }, -- nil = "auto" (use SHAPE_STYLES for the detected type)
	main = { bg = colors.black },
}

local savedSettings = configData.settings or {}

local state = {
	showOptions = false,
	textScale = sanitizeNumber(savedSettings.textScale, 0.5, 0.5, 5),
	refreshInterval = sanitizeNumber(savedSettings.refreshInterval, 1, 0.5, 5), -- seconds between redraws
	theme = (function()
		local saved = savedSettings.theme or {}
		return {
			topBar = {
				bar = sanitizeColor(saved.topBar and saved.topBar.bar, DEFAULT_THEME.topBar.bar),
				text = sanitizeColor(saved.topBar and saved.topBar.text, DEFAULT_THEME.topBar.text),
			},
			window = {
				frame = sanitizeColor(saved.window and saved.window.frame, DEFAULT_THEME.window.frame),
				buttonFill = sanitizeColor(saved.window and saved.window.buttonFill, DEFAULT_THEME.window.buttonFill),
				buttonText = sanitizeColor(saved.window and saved.window.buttonText, DEFAULT_THEME.window.buttonText),
			},
			storage = {
				-- nil is a valid, meaningful value here ("auto") - only
				-- sanitize when something was actually saved for it.
				outline = saved.storage and sanitizeColor(saved.storage.outline, nil),
				fill = saved.storage and sanitizeColor(saved.storage.fill, nil),
				shape = saved.storage and sanitizeChoice(saved.storage.shape, { "circle", "square", "battery" }, nil),
			},
			main = {
				bg = sanitizeColor(saved.main and saved.main.bg, DEFAULT_THEME.main.bg),
			},
		}
	end)(),

	settingsView = "grid", -- "grid" | "theme" | "rendering" | "conduits" | "topbar" | "window" | "storage" | "textscale" | "updatespeed" | "update"
	settingsGridPage = { page = 1 },
	update = { status = "idle", items = {}, err = nil, page = 1 }, -- GitHub version picker state
	themeSelect = { topbar = { index = 1 }, window = { index = 1 }, storage = { index = 1 }, main = { index = 1 } },

	conduits = loadConduits(),
	conduitView = "list", -- "list" | "detail" | "linkGate"
	conduitDetailIndex = nil,
	conduitListPage = { page = 1 },
	conduitSort = { key = nil, asc = true }, -- key: nil (insertion order) | "direction" | "name" | "rate"
	wizard = nil, -- { step = "meter" | "color" | "gate", meterName, name, color, flowGateName }

	-- Which conduits show as little readouts flanking the main
	-- widget: up to 4 "i" (input) slots on the left, 4 "o" (output)
	-- slots on the right, each holding a conduit name or nil.
	editingConduitDisplay = false,
	editingSlot = nil, -- { side = "i" | "o", index = 1..4 }
	conduitDisplay = (function()
		local saved = savedSettings.conduitDisplay or {}
		return {
			activeCount = SLOT_COUNT_STEPS[slotCountIndex(sanitizeNumber(saved.activeCount, 5, 0, MAX_SLOTS_PER_SIDE))],
			spacing = sanitizeNumber(saved.spacing, 1, 1, 4),
			i = type(saved.i) == "table" and saved.i or {},
			o = type(saved.o) == "table" and saved.o or {},
		}
	end)(),

	-- Demo mode: every slot filled with a dummy conduit (see
	-- App.startDemoMode below) so the widget's rendering - and
	-- especially the conduit wire connections - can be previewed and
	-- tuned across the full range of fill percentages without needing
	-- real peripherals. Purely a runtime preview: nothing here is ever
	-- part of the saved config (see saveSettingsNow below, which only
	-- ever writes the specific fields it lists), and turning it on
	-- doesn't touch the real conduits/conduitDisplay at all.
	demoMode = false,
	demoPercentage = 50,
	demoConduits = nil, -- { i = {...}, o = {...} }, built fresh each time demo mode starts

	-- Set while the updater is running an installer. Suppresses normal
	-- UI redraws so installer output isn't painted over, then reboots.
	updateRunning = false,
}

local function saveConduitsNow()
	saveConduits(state.conduits)
end

local function saveSettingsNow()
	configData.settings = {
		textScale = state.textScale,
		refreshInterval = state.refreshInterval,
		theme = state.theme,
		conduitDisplay = state.conduitDisplay,
	}
	saveConfig(configData)
end

local function getConduitByName(name)
	if not name then return nil end
	for _, c in ipairs(state.conduits) do
		if c.name == name then return c end
	end
	return nil
end

-- Which conduit (if any) currently has this energy meter / flow gate
-- attached. Used both to hide already-claimed peripherals from the
-- creation wizard's pick lists, and to let re-linking a flow gate on
-- an existing conduit "steal" it from whichever conduit had it.
local function findConduitByMeter(name)
	for _, c in ipairs(state.conduits) do
		if c.meterName == name then return c end
	end
	return nil
end

local function findConduitByFlowGate(name)
	for _, c in ipairs(state.conduits) do
		if c.flowGateName == name then return c end
	end
	return nil
end

-- `names` filtered down to ones not already claimed by any conduit,
-- per `ownerOf` (findConduitByMeter or findConduitByFlowGate).
local function withoutClaimed(names, ownerOf, exceptConduit)
	local out = {}
	for _, name in ipairs(names) do
		local owner = ownerOf(name)
		if not owner or owner == exceptConduit then
			table.insert(out, name)
		end
	end
	return out
end

-- Removes a conduit from wherever it currently sits in the display
-- (any ring, either side) - used before assigning it to a new slot so
-- picking an already-placed conduit *moves* it there instead of
-- appearing in both slots at once.
local function clearConduitFromDisplay(name)
	for _, side in ipairs({ "i", "o" }) do
		for idx, assigned in pairs(state.conduitDisplay[side]) do
			if assigned == name then
				state.conduitDisplay[side][idx] = nil
			end
		end
	end
end
App.state = state
App.saveConduitsNow = saveConduitsNow
App.saveSettingsNow = saveSettingsNow
App.getConduitByName = getConduitByName
App.findConduitByMeter = findConduitByMeter
App.findConduitByFlowGate = findConduitByFlowGate
App.withoutClaimed = withoutClaimed
App.clearConduitFromDisplay = clearConduitFromDisplay

-- Screens: the interface mirrors onto every attached monitor and the
-- computer's own terminal. Each entry is a self-contained render
-- target with its own touch-target list and options window, all
-- reading/writing the one shared `state` table. Exposed as App.screens
-- - wrapScreens() below refills this SAME table in place (rather than
-- rebinding the local to a new one) so that reference stays valid for
-- any dlib module that captured it once at load time.
local screens = {}
App.screens = screens

local function wrapScreens()
	local list = {
		{ target = term, name = "term", isMonitor = false, buttons = {} },
	}
	for _, name in ipairs(peripheral.getNames()) do
		if peripheral.getType(name) == "monitor" then
			table.insert(list, {
				target = peripheral.wrap(name),
				name = name,
				isMonitor = true,
				buttons = {},
			})
		end
	end
	for i = #screens, 1, -1 do screens[i] = nil end
	for i, s in ipairs(list) do screens[i] = s end

	-- The first attached monitor if there is one, otherwise the bare
	-- computer terminal - whichever the version watermark (and
	-- anything else that should only appear once) draws on. Term is
	-- always screens[1], but on a real setup it's rarely what anyone
	-- is actually looking at, so the watermark needs to prefer a
	-- monitor when one's available.
	App.primaryScreen = screens[1]
	for _, s in ipairs(screens) do
		if s.isMonitor then
			App.primaryScreen = s
			break
		end
	end
end

-- Every draw call writes into ctx.buffer (an offscreen window the size
-- of the real screen), never straight to ctx.target: buffering makes
-- each redraw one fast blit instead of many slow individual monitor
-- writes, so there's nothing visible mid-draw and a slow redraw can't
-- push the next auto-refresh late.
--
-- Must be (re)called after anything that changes a screen's
-- dimensions: initial setup, a monitor (dis)connecting, or text scale
-- changing.
local function setupBuffers()
	for _, s in ipairs(screens) do
		local w, h = s.target.getSize()
		-- window.create wants a real terminal object as its parent, not
		-- the bare `term` API table (a redirect proxy) - term.current()
		-- is the actual terminal for the computer's own screen.
		local parent = s.isMonitor and s.target or term.current()
		s.buffer = window.create(parent, 1, 1, w, h, false)
		-- The options popup is parented to the buffer, so drop any
		-- existing one here and let ensureOptionsWindow rebuild fresh.
		s.optionsWin, s.optionsContent, s.optionsGeom = nil, nil, nil
	end
end
App.setupBuffers = setupBuffers

-- Touch targets for the current frame only, per screen; rebuilt every
-- redraw so stale buttons can't be hit after the frame changes.
local function addButton(ctx, x1, y1, x2, y2, action)
	if not action then return end
	table.insert(ctx.buttons, { x1 = x1, y1 = y1, x2 = x2, y2 = y2, action = action })
end
App.addButton = addButton

local function handleTouch(ctx, x, y)
	for _, b in ipairs(ctx.buttons) do
		if x >= b.x1 and x <= b.x2 and y >= b.y1 and y <= b.y2 then
			b.action()
			return
		end
	end
end

-- On-screen text entry: prompt + typed-so-far, fed by either the
-- onscreen keyboard or the physical one (both write into the same
-- App.textEntry.value). Only one entry is active at a time, shown
-- identically on every screen. Lives on the App table (rather than as
-- a plain local) since dlib/options.lua and dlib/render.lua both need
-- to see it change as the user types.
App.textEntry = nil -- { prompt, value, numeric, onConfirm, onCancel }

local function startTextEntry(prompt, initial, numeric, onConfirm, onCancel)
	App.textEntry = {
		prompt = prompt,
		value = initial or "",
		numeric = numeric,
		onConfirm = onConfirm,
		onCancel = onCancel,
	}
end
App.startTextEntry = startTextEntry

local function cancelTextEntry()
	if not App.textEntry then return end
	local cb = App.textEntry.onCancel
	App.textEntry = nil
	if cb then cb() end
end
App.cancelTextEntry = cancelTextEntry

local function confirmTextEntry()
	if not App.textEntry then return end
	local raw = App.textEntry.value

	if App.textEntry.numeric then
		local n = tonumber(raw)
		if not n then return end -- invalid number: stay put so they can fix it
		local cb = App.textEntry.onConfirm
		App.textEntry = nil
		if cb then cb(n) end
	else
		if raw == "" then return end -- require a non-empty name
		local cb = App.textEntry.onConfirm
		App.textEntry = nil
		if cb then cb(raw) end
	end
end
App.confirmTextEntry = confirmTextEntry

-- Closes the options window, cleanly abandoning any in-progress typing.
local function closeOptions()
	if App.textEntry then cancelTextEntry() end
	state.showOptions = false
end
App.closeOptions = closeOptions

-- A dummy conduit per slot, 1..MAX_SLOTS_PER_SIDE, named for its own
-- slot number and given a random colour - see state.demoMode above.
-- References App.energy at call time (rather than a captured local)
-- since it's only ever invoked long after the library modules below
-- have finished loading.
local DEMO_COLORS = {
	colors.white, colors.orange, colors.magenta, colors.lightBlue, colors.yellow,
	colors.lime, colors.pink, colors.gray, colors.lightGray, colors.cyan,
	colors.purple, colors.blue, colors.brown, colors.green, colors.red,
}

local function startDemoMode()
	local demo = { i = {}, o = {} }
	for k = 1, MAX_SLOTS_PER_SIDE do
		demo.i[k] = { name = "Conduit " .. k, color = DEMO_COLORS[math.random(#DEMO_COLORS)], meterName = nil }
		demo.o[k] = { name = "Conduit " .. k, color = DEMO_COLORS[math.random(#DEMO_COLORS)], meterName = nil }
	end
	state.demoConduits = demo
	state.demoPercentage = App.energy.getStorageInfo().percentage
	state.demoMode = true
	state.showOptions = false
end
App.startDemoMode = startDemoMode

--------------------------------------------------------------------
-- Load the library modules. Order matters: Render needs App.addButton
-- /App.textEntry/App.CONTENT_BG/App.confirmTextEntry (all set above),
-- and Options/Main both need App.Render and App.energy, so those go
-- last.
--------------------------------------------------------------------
local Render = dofile("dlib/render.lua")(App)
App.Render = Render

local energy = dofile("dlib/energy.lua")
App.energy = energy

local Options = dofile("dlib/options.lua")(App)
local Main = dofile("dlib/main.lua")(App)

--------------------------------------------------------------------
-- Main redraw + event loop
--------------------------------------------------------------------
local function redrawScreen(ctx)
	ctx.buttons = {}
	local w, h = ctx.target.getSize()

	-- Everything below is drawn into ctx.buffer, which stays hidden
	-- until the very end - so nothing is visible on the real screen
	-- mid-draw, and the whole frame appears in one shot.
	ctx.buffer.setVisible(false)

	-- If we're closing this frame, hide the popup first so the base
	-- redraw below repaints a clean screen underneath it.
	if not state.showOptions then
		Options.hideOptionsWindow(ctx)
	end

	Main.drawTopBar(ctx, w)

	-- The widget screen is fully covered by the popup anyway, so
	-- there's no point spending time drawing it while the popup is
	-- open.
	if not state.showOptions then
		Main.drawWidgetScreen(ctx, w, h)
	end

	-- Draw the popup last so it's always the topmost thing on screen.
	if state.showOptions then
		Options.drawOptionsScreen(ctx, w, h)
	end

	ctx.buffer.setVisible(true) -- flush the whole frame onto the real screen at once
end

local function redraw()
	for _, ctx in ipairs(screens) do
		redrawScreen(ctx)
	end
end

local function main()
	wrapScreens()
	for _, s in ipairs(screens) do
		if s.isMonitor then s.target.setTextScale(state.textScale) end
	end
	setupBuffers()
	energy.init()

	-- Input and redraw run as two separate coroutines (parallel.
	-- waitForAny) instead of one "pull event, maybe redraw" loop, so a
	-- slow redraw across several monitors can't leave input queued
	-- behind it. inputLoop only pulls/reacts to events and flips
	-- `dirty`; renderLoop is the only thing that calls redraw(), on its
	-- own short tick.
	local dirty = true
	local lastPoll = os.clock()

	local function pollIfDue()
		local now = os.clock()
		if now - lastPoll >= state.refreshInterval then
			energy.update()
			lastPoll = now
			return true
		end
		return false
	end

	local function inputLoop()
		while true do
			local event, a, b, c = os.pullEvent()
			local handledInput = false

			if event == "monitor_touch" then
				for _, s in ipairs(screens) do
					if s.isMonitor and s.name == a then
						handleTouch(s, b, c)
						dirty = true
						handledInput = true
						break
					end
				end

			elseif event == "mouse_click" and a == 1 then
				-- A left-click on the computer's own terminal (only
				-- available in-game when its GUI is open) - the
				-- internal screen's equivalent of monitor_touch.
				for _, s in ipairs(screens) do
					if not s.isMonitor then
						handleTouch(s, b, c)
						dirty = true
						handledInput = true
						break
					end
				end

			elseif event == "peripheral" or event == "peripheral_detach" then
				energy.init()
				lastPoll = os.clock() -- energy.init() already polls once
				wrapScreens()
				for _, s in ipairs(screens) do
					if s.isMonitor then s.target.setTextScale(state.textScale) end
				end
				setupBuffers()
				dirty = true

			elseif event == "char" and App.textEntry then
				App.textEntry.value = App.textEntry.value .. a
				dirty = true
				handledInput = true

			elseif event == "key" and App.textEntry then
				if a == keys.backspace then
					App.textEntry.value = App.textEntry.value:sub(1, -2)
					dirty = true
					handledInput = true
				elseif a == keys.enter or a == keys.numPadEnter then
					confirmTextEntry()
					dirty = true
					handledInput = true
				elseif a == keys.escape then
					cancelTextEntry()
					dirty = true
					handledInput = true
				end

			-- Demo mode's fill-percentage preview: left/right for a
			-- coarse 1% step, up/down for a fine 0.01% step, so both
			-- the everyday range and the fiddly near-empty/near-full
			-- edge cases (thin rings, wire-to-shape connections) are
			-- easy to dial in and check.
			elseif event == "key" and state.demoMode then
				if a == keys.left then
					state.demoPercentage = math.max(0, state.demoPercentage - 1)
					dirty = true
					handledInput = true
				elseif a == keys.right then
					state.demoPercentage = math.min(100, state.demoPercentage + 1)
					dirty = true
					handledInput = true
				elseif a == keys.down then
					state.demoPercentage = math.max(0, state.demoPercentage - 0.01)
					dirty = true
					handledInput = true
				elseif a == keys.up then
					state.demoPercentage = math.min(100, state.demoPercentage + 0.01)
					dirty = true
					handledInput = true
				end
			end

			-- Redraw immediately on user input so menu clicks feel instant,
			-- instead of waiting for renderLoop's sleep tick.
			if handledInput and dirty and not state.updateRunning then
				redraw()
				dirty = false
			end
		end
	end

	local function renderLoop()
		while true do
			if state.updateRunning then
				-- Installer/update is running (possibly in inputLoop action).
				-- Don't redraw over installer output.
				sleep(0.2)
			else
				if pollIfDue() then dirty = true end
				if dirty then
					redraw()
					dirty = false
				end
				sleep(0.05) -- short tick: keeps redraws snappy without busy-looping
			end
		end
	end

	redraw()
	parallel.waitForAny(inputLoop, renderLoop)
end

local ok, err = pcall(main)

term.setBackgroundColor(colors.black)
term.setTextColor(colors.white)
term.clear()
term.setCursorPos(1, 1)

if not ok then
	error(err, 0)
end