-- dlib/energy.lua -- handles everything related to RF/FE energy peripherals:
-- storage cores, energy meters, and flow gates. Pure library, no UI code.

local energy = {}

--------------------------------------------------------------------
-- Module state
--------------------------------------------------------------------
local stores = {}
local meters = {}
local flowGates = {}

local history = {
	stored = 0,
	maxStored = 0,
	lastTime = os.clock(),
	rate = 0,
}

-- Per-meter rates, polled once per energy.update() call rather than
-- live on every single getMeterRate() call. This is what actually
-- ties "how often the displayed rate changes" to the Rendering
-- menu's Update Speed setting: energy.update() only runs on that
-- timer (see dracore.lua's main loop), so a rate can only
-- change right after a poll, and the main loop redraws immediately
-- after every poll - one poll, one screen update, at exactly the
-- configured interval, instead of a fresh peripheral call (and
-- therefore a possibly-different number) sneaking in on every touch
-- event too.
local meterRates = {}

-- Cached aggregate throughput (RF/t), updated by energy.update().
-- Kept cached for the same reason as meterRates: avoids live peripheral
-- polling during redraws, which makes UI/input feel laggy.
local throughput = { input = 0, output = 0, net = 0 }

--------------------------------------------------------------------
-- Peripheral wrapping
--
-- Every store exposes a single poll() that returns
-- { stored, max, input, output } in one shot (instead of four+
-- separate getters), so a tick only costs one peripheral round trip
-- per store. poll() returns nil if the peripheral errors (e.g. it
-- was detached but the "peripheral_detach" event hasn't been
-- processed yet), so callers can just skip that store for a tick
-- instead of crashing the whole script.
--------------------------------------------------------------------
local function wrapDraconicStorage(name)
	return {
		poll = function()
			local ok, stored, max, input, output = pcall(function()
				return
					peripheral.call(name, "getEnergyStored") or 0,
					peripheral.call(name, "getMaxEnergyStored") or 0,
					peripheral.call(name, "getInputPerTick") or 0,
					peripheral.call(name, "getOutputPerTick") or 0
			end)
			if not ok then return nil end
			return { stored = stored, max = max, input = input, output = output }
		end,
	}
end

local function wrapInductionPort(name)
	return {
		poll = function()
			local ok, storedNow, needed = pcall(function()
				return
					peripheral.call(name, "getEnergy") or 0,
					peripheral.call(name, "getEnergyNeeded") or 0
			end)
			if not ok then return nil end
			return { stored = storedNow, max = storedNow + needed, input = 0, output = 0 }
		end,
	}
end

local function wrapFluxiteBattery(name)
	return {
		poll = function()
			local ok, data = pcall(peripheral.call, name, "getNetwork")
			if not ok or type(data) ~= "table" then return nil end
			local stored = tonumber(data.stored) or 0
			local max = tonumber(data.capacity) or 0
			return { stored = stored, max = max, input = 0, output = 0 }
		end,
	}
end

-- Fluxite fluxmeter (fluxite:fluxmeter) is a combined meter + flow gate.
-- Adapt its API to the same method surface the rest of this module expects,
-- so it can be registered as both a meter and a flow gate under one name.
local function wrapFluxmeter(name)
	local p = peripheral.wrap(name)
	if not p then return nil end

	local function readLimit()
		local data = p.getLimit()
		if type(data) == "table" then return data end
		return {}
	end

	local function readThroughput()
		local data = p.getThroughput()
		if type(data) == "table" then
			local n = tonumber(data.throughput)
			if n == nil then n = tonumber(data.value) end
			return n or 0
		end
		return tonumber(data) or 0
	end

	return {
		getEnergyRate = function()
			return readThroughput()
		end,
		getOverrideEnabled = function()
			return readLimit().enabled == true
		end,
		getFlowOverride = function()
			return readLimit().limit
		end,
		getFlow = function()
			return readThroughput()
		end,
		setOverrideEnabled = function(enabled)
			if type(p.setLimitEnabled) == "function" then
				return p.setLimitEnabled(enabled)
			end
			local cur = readLimit().enabled == true
			if cur ~= enabled and type(p.toggleLimit) == "function" then
				return p.toggleLimit()
			end
		end,
		setFlowOverride = function(limit)
			return p.setLimit(limit)
		end,
	}
end

--- Scans and wraps all available energy peripherals.
function energy.init()
	stores = {}
	meters = {}
	flowGates = {}
	meterRates = {}

	for _, name in ipairs(peripheral.getNames()) do
		local pType = peripheral.getType(name)

		if pType == "draconic_rf_storage" then
			table.insert(stores, wrapDraconicStorage(name))
		elseif pType == "inductionPort" then
			table.insert(stores, wrapInductionPort(name))
		elseif pType == "fluxite:battery" then
			table.insert(stores, wrapFluxiteBattery(name))
		elseif pType == "energymeter" then
			table.insert(meters, { name = name, peripheral = peripheral.wrap(name) })
		elseif pType == "flow_gate" then
			table.insert(flowGates, { name = name, peripheral = peripheral.wrap(name) })
		elseif pType == "fluxite:fluxmeter" then
			local flux = wrapFluxmeter(name)
			if flux then
				-- One physical block acts as both a meter and a flow gate.
				table.insert(meters, { name = name, peripheral = flux })
				table.insert(flowGates, { name = name, peripheral = flux })
			end
		end
	end

	energy.update()
end

--- Non-blocking tick routine: snapshots every store and polls every
-- meter once. This is the ONLY place either gets read from their
-- peripherals - see the `meterRates` comment above.
function energy.update()
	local totalStored, totalMax = 0, 0
	local totalIn, totalOut = 0, 0

	for _, store in ipairs(stores) do
		local snapshot = store.poll()
		if snapshot then
			totalStored = totalStored + snapshot.stored
			totalMax = totalMax + snapshot.max
			totalIn = totalIn + (snapshot.input or 0)
			totalOut = totalOut + (snapshot.output or 0)
		end
	end

	for _, m in ipairs(meters) do
		local ok, rate = pcall(m.peripheral.getEnergyRate)
		meterRates[m.name] = ok and (rate or 0) or nil
	end

	local now = os.clock()
	local dt = now - history.lastTime
	if dt > 0 then
		history.rate = (totalStored - history.stored) / (dt * 20) -- FE / tick
		history.lastTime = now
	end
	history.stored = totalStored
	history.maxStored = totalMax
	throughput.input = totalIn
	throughput.output = totalOut
	throughput.net = totalIn - totalOut
end

--- Get aggregate storage metrics.
-- @return table { stored, max, percentage }
function energy.getStorageInfo()
	return {
		stored = history.stored,
		max = history.maxStored,
		percentage = history.maxStored > 0 and (history.stored / history.maxStored) * 100 or 0,
	}
end

--- Get storage throughput (RF/t).
-- @return table { input, output, net }
function energy.getStorageThroughput()
	return throughput
end

--------------------------------------------------------------------
-- Flow gate control
--------------------------------------------------------------------

-- Shared by setFlowLimit() and setFlowLimitByName(): enables the
-- override (if needed) and applies the limit, tolerating a gate that
-- errors out (e.g. just got detached).
local function applyFlowOverride(gate, limit)
	local p = gate.peripheral
	return pcall(function()
		if not p.getOverrideEnabled() then
			p.setOverrideEnabled(true)
		end
		p.setFlowOverride(limit)
	end)
end

--- Adjust target flow gate limit.
-- @param limit number Target flow limit
-- @param index number|nil Index of the flow gate, or all if nil
function energy.setFlowLimit(limit, index)
	if index then
		if flowGates[index] then applyFlowOverride(flowGates[index], limit) end
	else
		for _, gate in ipairs(flowGates) do
			applyFlowOverride(gate, limit)
		end
	end
end

--------------------------------------------------------------------
-- Named lookups, for UI code (e.g. a conduit manager) that lets the
-- user pick a specific meter/flow gate by peripheral name rather
-- than working with the flat lists above.
--------------------------------------------------------------------

local function findGate(name)
	for _, g in ipairs(flowGates) do
		if g.name == name then return g end
	end
	return nil
end

local function findMeter(name)
	for _, m in ipairs(meters) do
		if m.name == name then return m end
	end
	return nil
end

--- List the peripheral names of every connected energy meter.
-- @return table Array of names
function energy.getMeterNames()
	local names = {}
	for _, m in ipairs(meters) do
		table.insert(names, m.name)
	end
	return names
end

--- List the peripheral names of every connected flow gate.
-- @return table Array of names
function energy.getFlowGateNames()
	local names = {}
	for _, g in ipairs(flowGates) do
		table.insert(names, g.name)
	end
	return names
end

--- Read a single named meter's current rate, as of the last
-- energy.update() poll (see the `meterRates` comment near the top).
-- @param name string Peripheral name, as returned by getMeterNames()
-- @return number|nil Rate in FE/RF per tick, or nil if that meter is gone
function energy.getMeterRate(name)
	if not findMeter(name) then return nil end
	return meterRates[name]
end

--- Read a named flow gate's current override state.
-- @param name string Peripheral name, as returned by getFlowGateNames()
-- @return table|nil { enabled, limit, flow }, or nil if that gate is gone.
--   Any field may itself be nil if the peripheral doesn't support it.
function energy.getFlowGateStatus(name)
	local g = findGate(name)
	if not g then return nil end
	local p = g.peripheral
	local okE, enabled = pcall(p.getOverrideEnabled)
	local okL, limit = pcall(p.getFlowOverride)
	local okF, flow = pcall(p.getFlow)
	return {
		enabled = okE and enabled or false,
		limit = okL and limit or nil,
		flow = okF and flow or nil,
	}
end

--- Set a named flow gate to a specific limit (0 stops flow entirely).
-- @param name string Peripheral name
-- @param limit number Target flow limit
-- @return boolean Whether a matching gate was found and set
function energy.setFlowLimitByName(name, limit)
	local g = findGate(name)
	if not g then return false end
	return applyFlowOverride(g, limit)
end

--- Remove any override on a named flow gate, letting it flow freely.
-- @param name string Peripheral name
-- @return boolean Whether a matching gate was found and cleared
function energy.clearFlowLimitByName(name)
	local g = findGate(name)
	if not g then return false end
	local ok = pcall(g.peripheral.setOverrideEnabled, false)
	return ok
end

-- The background loop that used to live here (runLoop) was superseded
-- by the coroutine-based inputLoop/renderLoop pair in dracore.lua,
-- which owns os.pullEvent(), redraw timing and peripheral re-init.

return energy