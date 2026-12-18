-- KK-1024 Headless Bridge (From 380x400 Engine - No UI)

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")

local player = Players.LocalPlayer or Players.PlayerAdded:Wait()

local SERVER_BASE = "http://127.0.0.1:3000"
local POLL_URL = SERVER_BASE .. "/poll"
local PATCH_URL = SERVER_BASE .. "/patch"
local STATUS_URL = SERVER_BASE .. "/client-status"

local POLL_INTERVAL = 0.2
local HEARTBEAT_INTERVAL = 3

local MAX_CHANNELS = 512
local MIN_VALUE = 0
local MAX_VALUE = 255
local SEND_THROTTLE = 0.035
local MAX_PACKETS_PER_FRAME = 32
local MAX_PATCH_COUNT = 64
local SPREAD_MAX_DEG = 360
local DEFAULT_BASE_PAN_RATIO = 170 / 255
local DEFAULT_BASE_TILT_RATIO = 128 / 255
local BRAKE_DURATION = 0.14
local CUE_TRANSITION_DURATION = 1.5

local PRISM_STD_FOCUS, PRISM_STD_PRISM, PRISM_STD_ROT = 100, 100, 189
local PRISM_LIN_FOCUS, PRISM_LIN_PRISM, PRISM_LIN_ROT = 125, 29, 189

local WallwasherProfile = {
	Group = "BarWash", Span = 8, Dimmer = 0, Shutter = 1,
	Red = 2, Green = 3, Blue = 4, Effect = 5, Effect2 = 6, Speed = 7,
}

local DEVICE_PROFILES: { [string]: { [string]: any } } = {
	["ClaraS14"] = {
		Group = "MovingHead", Span = 16, Pan = 0, Tilt = 1, PanFine = 2, TiltFine = 3,
		Shutter = 6, Dimmer = 7, Color = 8, Gobo = 9, Prism = 11, Focus = 12, PrismRot = 14,
	},
	["Wallwasher_24X3W"] = WallwasherProfile,
	["StrobeBar_192_Segment"] = WallwasherProfile,
	["STROBE_1000W"] = { Group = "Strobe1000W", Span = 8, Dimmer = 0, Effect = 5, Speed = 6, Color = 7 },
	["Parled"] = { Group = "Parled", Span = 6, Dimmer = 0, Red = 1, Green = 2, Blue = 3, White = 4, Shutter = 5 },
	["Blinder"] = { Group = "Blinder", Span = 6, Dimmer = 0, Red = 1, Green = 2, Blue = 3, White = 4, Shutter = 5 },
}

local CHASE_MODES = { "Chase", "Conv", "Counter", "Blink", "Flow", "Alt" }
local SHAPE_TYPES = { "Circle", "Figure8", "Wave", "Sweep", "Scissor", "TiltSine" }
local BEAM_COLORS = { 0, 35, 67, 100, 132, 163, 195, 226 }

local state = {
	universe = 1,
	patchedByUniv = { [1] = {}, [2] = {} } :: { [number]: { any } },
	selectedIndices = {} :: { [number]: boolean },
	paramRatios = {
		Dimmer = 0, Shutter = 0, Red = 0, Green = 0, Blue = 0, White = 0,
		Effect = 0, Effect2 = 0, Speed = 0,
		Pan = DEFAULT_BASE_PAN_RATIO, PanFine = 0,
		Tilt = DEFAULT_BASE_TILT_RATIO, TiltFine = 0,
		Color = 0, Gobo = 0, Prism = 0, PrismRot = 0, Focus = 0,
	},
	prismMode = "NONE",
	prismRotateActive = false,
	dimmerHome = {} :: { [string]: number },
	univBuffers = { [1] = buffer.create(MAX_CHANNELS), [2] = buffer.create(MAX_CHANNELS) },
	lastSendTime = {} :: { [string]: number },
	lastSentVal = {} :: { [string]: number },
	txQueueOrder = {} :: { string },
	txQueueData = {} :: { [string]: { ch: number, val: number } },
	txCursor = 1,
	chaseRunning = false,
	chaseSession = 0,
	chaseModeIdx = 1,
	chaseStepDelay = 0.12,
	chasePeakDimmer = 255,
	chasePulseMode = false,
	chaseReverse = false,
	chaseTurn = false,
	dimmerBrakeToken = 0,
	shapeTypeIdx = 1,
	shapeSize = 40,
	shapeSpeed = 1.0,
	shapeSpread = 360,
	shapeReverse = false,
	shapeSlotsByUniv = { [1] = {}, [2] = {} } :: { [number]: { [number]: any } },
	shapeAccum = 0,
	shapeFrame = 0,
	cueTransition = { active = false, univ = 1, elapsed = 0, duration = CUE_TRANSITION_DURATION, startVals = {}, targetVals = {}, skipChannels = {}, pendingSnap = nil },
	cueSlotsByUniv = { [1] = {}, [2] = {} },
	chaseSlotsByUniv = { [1] = {}, [2] = {} },
	standbySlotsByUniv = { [1] = {}, [2] = {} },
	activeCueSlot = nil :: number?,
	activeChaseSlot = nil :: number?,
	activeStandbySlot = nil :: number?,
	remote = nil :: any,
	lastPatchSig = "",
	rainbowTask = nil :: thread?,
	seqTask = nil :: thread?,
	seqSel = 1,
}

local fn = {} :: { [string]: (...any) -> any }

local function ensureUniverse(univ: number)
	if not state.patchedByUniv[univ] then state.patchedByUniv[univ] = {} end
	if not state.univBuffers[univ] then state.univBuffers[univ] = buffer.create(MAX_CHANNELS) end
	if not state.shapeSlotsByUniv[univ] then state.shapeSlotsByUniv[univ] = {} end
	if not state.cueSlotsByUniv[univ] then state.cueSlotsByUniv[univ] = {} end
	if not state.chaseSlotsByUniv[univ] then state.chaseSlotsByUniv[univ] = {} end
	if not state.standbySlotsByUniv[univ] then state.standbySlotsByUniv[univ] = {} end
end

local function isDmxRemote(obj: Instance): boolean
	return obj:IsA("RemoteEvent") or obj:IsA("UnreliableRemoteEvent")
end

local function getOwnCar(): Instance?
	local vehicles = Workspace:FindFirstChild("Vehicles")
	if not vehicles then return nil end
	local lp = string.lower(player.Name)
	for _, c in ipairs(vehicles:GetChildren()) do
		if c.Name == player.Name .. "'s Car" or string.find(string.lower(c.Name), lp, 1, true) then
			return c
		end
	end
	return nil
end

local function findUdpDmxRemote()
	local car = getOwnCar()
	if car then
		local r = car:FindFirstChild("UDP_DMXDATA", true)
		if r and isDmxRemote(r) then return r end
	end
	local rRs = ReplicatedStorage:FindFirstChild("UDP_DMXDATA", true)
	if rRs and isDmxRemote(rRs) then return rRs end
	local rWs = Workspace:FindFirstChild("UDP_DMXDATA", true)
	if rWs and isDmxRemote(rWs) then return rWs end
	return nil
end

state.remote = findUdpDmxRemote()
task.spawn(function()
	while not state.remote do
		state.remote = findUdpDmxRemote()
		task.wait(1)
	end
end)

local function fireDmxPacket(channel: number, val: number)
	if not state.remote then state.remote = findUdpDmxRemote() end
	if state.remote then
		local buf = buffer.create(3)
		buffer.writeu16(buf, 0, channel)
		buffer.writeu8(buf, 2, val)
		pcall(function() state.remote:FireServer(buf) end)
	end
end

local function enqueueDmxPacket(key: string, ch: number, val: number)
	if not state.txQueueData[key] then table.insert(state.txQueueOrder, key) end
	state.txQueueData[key] = { ch = ch, val = val }
end

fn.flushDmxQueue = function(maxCount: number)
	local sent = 0
	while state.txCursor <= #state.txQueueOrder and sent < maxCount do
		local key = state.txQueueOrder[state.txCursor]
		state.txCursor += 1
		local pkt = state.txQueueData[key]
		if pkt then
			state.txQueueData[key] = nil
			state.lastSendTime[key] = os.clock()
			state.lastSentVal[key] = pkt.val
			fireDmxPacket(pkt.ch, pkt.val)
			sent += 1
		end
	end
	if state.txCursor > #state.txQueueOrder then
		table.clear(state.txQueueOrder)
		state.txCursor = 1
	end
end

fn.flushAllDmxQueue = function()
	while #state.txQueueOrder >= state.txCursor do
		fn.flushDmxQueue(24)
		if #state.txQueueOrder >= state.txCursor then RunService.Heartbeat:Wait() end
	end
end

fn.sendChannelValue = function(univ: number, channel: number, rawVal: number, bypassThrottle: boolean?)
	local ch = math.floor(tonumber(channel) or 0)
	local num = tonumber(rawVal)
	if ch < 1 or ch > MAX_CHANNELS or not num then return end
	local val = math.clamp(math.floor(num + 0.5), MIN_VALUE, MAX_VALUE)
	ensureUniverse(univ)
	buffer.writeu8(state.univBuffers[univ], ch - 1, val)

	local key = tostring(univ) .. ":" .. tostring(ch)
	local now = os.clock()
	if bypassThrottle then enqueueDmxPacket(key, ch, val); return end
	if state.lastSentVal[key] == val then return end
	if (now - (state.lastSendTime[key] or 0)) < SEND_THROTTLE then enqueueDmxPacket(key, ch, val); return end
	state.lastSendTime[key] = now
	state.lastSentVal[key] = val
	state.txQueueData[key] = nil
	fireDmxPacket(ch, val)
end

local function getProfile(devType: string)
	return DEVICE_PROFILES[devType] or { Group = "Generic", Span = 8, Dimmer = 0 }
end

local function resolveFixtureType(rawFixture: any, channels: any): string
	local fStr = tostring(rawFixture or "")
	if DEVICE_PROFILES[fStr] then return fStr end
	local lower = string.lower(fStr)
	if string.find(lower, "clara", 1, true) or string.find(lower, "beam", 1, true) then return "ClaraS14"
	elseif string.find(lower, "wallwasher", 1, true) then return "Wallwasher_24X3W"
	elseif string.find(lower, "strobe", 1, true) then return "STROBE_1000W"
	elseif string.find(lower, "blinder", 1, true) then return "Blinder"
	elseif string.find(lower, "par", 1, true) then return "Parled" end
	local chNum = tonumber(channels) or 16
	if chNum == 6 then return "Parled" end
	if chNum == 8 then return "Wallwasher_24X3W" end
	return "ClaraS14"
end

local function getDimmerChannel(item: any): number?
	local off = item.Profile and item.Profile.Dimmer
	if type(off) == "number" then
		local ch = item.Address + off
		if ch >= 1 and ch <= MAX_CHANNELS then return ch end
	end
	return nil
end

fn.getTargetFixtures = function(): ({ any }, boolean)
	local list = state.patchedByUniv[state.universe] or {}
	local out, hasSel = {}, false
	for idx, active in pairs(state.selectedIndices) do
		if active and list[idx] then hasSel = true; table.insert(out, list[idx]) end
	end
	if not hasSel then
		for _, item in ipairs(list) do table.insert(out, item) end
	end
	return out, hasSel
end

local function computePatchSig(list: any): string
	if type(list) ~= "table" or #list == 0 then return "EMPTY" end
	local parts = {}
	for _, p in ipairs(list) do
		if type(p) == "table" then
			table.insert(parts, table.concat({
				tostring(p.beamId or p.Index or 0),
				tostring(p.fixture or p.Type or ""),
				tostring(p.universe or 1),
				tostring(p.address or p.Address or 1),
				tostring(p.channels or 0),
			}, ":"))
		end
	end
	return table.concat(parts, "|")
end

local function replacePatchList(list: any)
	state.patchedByUniv = { [1] = {}, [2] = {} }
	state.selectedIndices = {}
	ensureUniverse(1); ensureUniverse(2)
	if type(list) ~= "table" then return end
	local firstUniv = nil
	for i, entry in ipairs(list) do
		if type(entry) == "table" then
			local idx = math.clamp(math.floor(tonumber(entry.beamId or entry.Index) or i), 1, MAX_PATCH_COUNT)
			local univ = (tonumber(entry.universe) == 2) and 2 or 1
			local addr = math.clamp(math.floor(tonumber(entry.address or entry.Address) or 1), 1, MAX_CHANNELS)
			local devType = resolveFixtureType(entry.fixture or entry.Type, entry.channels)
			local prof = getProfile(devType)
			local span = tonumber(entry.channels) or prof.Span or 8
			if not firstUniv then firstUniv = univ end
			state.patchedByUniv[univ][idx] = {
				Index = idx, Type = devType, Address = addr,
				EndAddress = math.min(MAX_CHANNELS, addr + span - 1), Profile = prof,
			}
		end
	end
	if firstUniv then state.universe = firstUniv end
end

-- Chase Engine (dengan getStepDimmerMapPerDevice dari script 380x400)
local chaseJobs: { [number]: any } = {}
local nextChaseJobId = 0
local fixtureChaseOwner: { [number]: number } = {}

local function hasActiveChaseJobs(): boolean
	for _, j in pairs(chaseJobs) do if j and j.running then return true end end
	return false
end

local function mapReverse(n: number, idx: number, rev: boolean?): number
	return (rev and n > 0) and (n - idx + 1) or idx
end

local function getStepDimmerMap(n: number, step: number, mode: string, peak: number, reverse: boolean?)
	local dimMap: { [number]: number } = {}
	if n <= 0 then return dimMap end
	if mode == "Blink" then
		for i = 1, n do dimMap[i] = peak end
		return dimMap
	elseif mode == "Conv" then
		local pairsCount = math.ceil(n / 2)
		local p = ((step - 1) % pairsCount) + 1
		dimMap[p], dimMap[n - p + 1] = peak, peak
		return dimMap
	elseif mode == "Counter" then
		local pairsCount = math.ceil(n / 2)
		if pairsCount == 1 then dimMap[1] = peak; return dimMap end
		local period = (pairsCount * 2) - 2
		local pos = (step - 1) % period
		local p = (pos < pairsCount) and (pos + 1) or ((period - pos) + 1)
		dimMap[p], dimMap[n - p + 1] = peak, peak
		return dimMap
	elseif mode == "Flow" then
		local rawHead = ((step - 1) % n) + 1
		local head = mapReverse(n, rawHead, reverse)
		dimMap[head] = peak
		if n >= 2 then dimMap[mapReverse(n, ((rawHead - 2) % n) + 1, reverse)] = peak end
		if n >= 3 then dimMap[mapReverse(n, ((rawHead - 3) % n) + 1, reverse)] = peak end
		return dimMap
	elseif mode == "Alt" then
		local oddTurn = (step % 2 == 1)
		if reverse then oddTurn = not oddTurn end
		for i = 1, n do if ((i % 2 == 1) == oddTurn) then dimMap[i] = peak end end
		return dimMap
	end
	dimMap[mapReverse(n, ((step - 1) % n) + 1, reverse)] = peak
	return dimMap
end

local function getStepDimmerMapPerDevice(targets: { any }, step: number, mode: string, peak: number, reverse: boolean?, turn: boolean?)
	local groups, order = {}, {}
	for i, entry in ipairs(targets) do
		local grp = (entry.item and entry.item.Profile and entry.item.Profile.Group) or "?"
		if not groups[grp] then groups[grp] = {}; table.insert(order, grp) end
		table.insert(groups[grp], i)
	end
	local out = {}
	if #order == 0 then return out end
	if turn then
		local active = ((step - 1) % #order) + 1
		local inner = math.floor((step - 1) / #order) + 1
		local idxs = groups[order[active]]
		local sub = getStepDimmerMap(#idxs, inner, mode, peak, reverse)
		for k, gi in ipairs(idxs) do if sub[k] then out[gi] = sub[k] end end
		return out
	end
	for _, grp in ipairs(order) do
		local idxs = groups[grp]
		local sub = getStepDimmerMap(#idxs, step, mode, peak, reverse)
		for k, gi in ipairs(idxs) do if sub[k] then out[gi] = sub[k] end end
	end
	return out
end

local function stopChase(zeroTargets: boolean?)
	state.chaseSession += 1
	state.chaseRunning = false
	for jobId, job in pairs(chaseJobs) do
		if job then
			job.running = false
			if job.thread then pcall(task.cancel, job.thread) end
			if zeroTargets then
				for _, entry in ipairs(job.targets or {}) do
					fn.sendChannelValue(job.univ, entry.ch, 0, true)
				end
			end
		end
		chaseJobs[jobId] = nil
	end
	table.clear(fixtureChaseOwner)
	if zeroTargets then fn.flushAllDmxQueue() end
end

local function startChase(forcePulse: boolean?)
	stopChase(false)
	if forcePulse ~= nil then state.chasePulseMode = forcePulse end
	local univ = state.universe
	local targets = fn.getTargetFixtures()
	local dimmerTargets = {}
	for _, item in ipairs(targets) do
		local dimCh = getDimmerChannel(item)
		if dimCh then table.insert(dimmerTargets, { item = item, ch = dimCh }) end
	end
	if #dimmerTargets == 0 then return end

	nextChaseJobId += 1
	local jobId = nextChaseJobId
	local job = {
		id = jobId, univ = univ, running = true,
		modeIdx = state.chaseModeIdx, stepDelay = state.chaseStepDelay,
		peakDimmer = state.chasePeakDimmer, pulseMode = state.chasePulseMode,
		reverse = state.chaseReverse, turn = state.chaseTurn,
		targets = dimmerTargets, thread = nil,
	}
	chaseJobs[jobId] = job
	state.chaseRunning = true

	job.thread = task.spawn(function()
		local step = 1
		while job.running and chaseJobs[job.id] == job do
			local mode = CHASE_MODES[job.modeIdx] or "Chase"
			local dimMap = getStepDimmerMapPerDevice(job.targets, step, mode, job.peakDimmer, job.reverse, job.turn)
			for i, entry in ipairs(job.targets) do
				if not job.running then return end
				local val = dimMap[i] or 0
				if entry.item.Profile.Group == "MovingHead" and type(entry.item.Profile.Shutter) == "number" and val > 0 then
					fn.sendChannelValue(job.univ, entry.item.Address + entry.item.Profile.Shutter, 255, false)
				end
				fn.sendChannelValue(job.univ, entry.ch, val, false)
			end
			if job.pulseMode or mode == "Blink" then
				task.wait(math.max(0.015, math.min(0.04, job.stepDelay * 0.3)))
				for _, entry in ipairs(job.targets) do
					if not job.running then return end
					fn.sendChannelValue(job.univ, entry.ch, 0, false)
				end
			end
			step += 1
			task.wait(math.max(0.02, job.stepDelay))
		end
	end)
end

-- Shape Loop
local shapeThread: thread? = nil
local function setShapeActive(active: boolean)
	state.shapeSlotsByUniv[state.universe] = state.shapeSlotsByUniv[state.universe] or {}
	if not active then
		for _, item in ipairs(state.patchedByUniv[state.universe] or {}) do
			state.shapeSlotsByUniv[state.universe][item.Index] = nil
			if type(item.Profile.Pan) == "number" then fn.sendChannelValue(state.universe, item.Address + item.Profile.Pan, math.floor(DEFAULT_BASE_PAN_RATIO * 255), true) end
			if type(item.Profile.Tilt) == "number" then fn.sendChannelValue(state.universe, item.Address + item.Profile.Tilt, math.floor(DEFAULT_BASE_TILT_RATIO * 255), true) end
		end
		fn.flushAllDmxQueue()
		return
	end
	local sName = SHAPE_TYPES[state.shapeTypeIdx] or "Circle"
	for _, item in ipairs(fn.getTargetFixtures()) do
		state.shapeSlotsByUniv[state.universe][item.Index] = {
			running = true, shapeName = sName, phase = 0,
			basePan = state.paramRatios.Pan or DEFAULT_BASE_PAN_RATIO,
			baseTilt = state.paramRatios.Tilt or DEFAULT_BASE_TILT_RATIO,
		}
	end
	if shapeThread then return end
	shapeThread = task.spawn(function()
		while true do
			local hasAny = false
			local slots = state.shapeSlotsByUniv[state.universe] or {}
			local list = state.patchedByUniv[state.universe] or {}
			local n = math.max(1, #list)
			for i, item in ipairs(list) do
				local sl = slots[item.Index]
				if sl and sl.running then
					hasAny = true
					local dir = state.shapeReverse and -1 or 1
					sl.phase = (sl.phase + 0.05 * state.shapeSpeed * math.pi * 2 * dir) % (math.pi * 2)
					local spreadRad = math.rad(state.shapeSpread) * ((i - 1) / n) * dir
					local th = sl.phase + spreadRad
					local amp = (state.shapeSize * 0.5) / MAX_VALUE
					local dPan, dTilt = math.cos(th) * amp, math.sin(th) * amp
					if sl.shapeName == "Figure8" then dPan, dTilt = math.sin(th) * amp, math.sin(th * 2) * amp * 0.75
					elseif sl.shapeName == "Wave" then dPan, dTilt = math.sin(th) * amp, math.cos(th * 0.5) * amp * 0.35
					elseif sl.shapeName == "Scissor" then dPan, dTilt = math.sin(th) * amp * ((i % 2 == 0) and -1 or 1), 0
					elseif sl.shapeName == "TiltSine" then dPan, dTilt = 0, math.sin(th) * amp end
					if type(item.Profile.Pan) == "number" then fn.sendChannelValue(state.universe, item.Address + item.Profile.Pan, (sl.basePan + dPan) * 255, false) end
					if type(item.Profile.Tilt) == "number" then fn.sendChannelValue(state.universe, item.Address + item.Profile.Tilt, (sl.baseTilt + dTilt) * 255, false) end
				end
			end
			if not hasAny then break end
			task.wait(0.04)
		end
		shapeThread = nil
	end)
end

local function holdBeam(on: boolean)
	stopChase(false)
	state.paramRatios.Dimmer = on and 1 or 0
	for _, item in ipairs(state.patchedByUniv[state.universe] or {}) do
		if item.Profile.Group == "MovingHead" and type(item.Profile.Shutter) == "number" then
			fn.sendChannelValue(state.universe, item.Address + item.Profile.Shutter, on and 255 or 0, true)
		end
		if type(item.Profile.Dimmer) == "number" then
			fn.sendChannelValue(state.universe, item.Address + item.Profile.Dimmer, on and 255 or 0, true)
		end
	end
	fn.flushAllDmxQueue()
end

local function handleWebCommand(data: any)
	local action = tostring(data.action or "NONE")
	local value = data.value
	local meta = (type(data.meta) == "table") and data.meta or {}

	if action == "BLACKOUT" or action == "CHASE_OFF" then
		stopChase(true); setShapeActive(false)
		if state.rainbowTask then task.cancel(state.rainbowTask); state.rainbowTask = nil end
		holdBeam(false)
	elseif action == "ALL_DIM_255" or action == "HOLD_ON" then
		holdBeam(true)
	elseif action == "HOLD_OFF" then
		holdBeam(false)
	elseif action == "MINI_BRUTE" then
		for _, item in ipairs(fn.getTargetFixtures()) do
			if item.Profile.Group == "MovingHead" and type(item.Profile.Shutter) == "number" then
				fn.sendChannelValue(state.universe, item.Address + item.Profile.Shutter, 255, true)
			end
			if type(item.Profile.Dimmer) == "number" then
				fn.sendChannelValue(state.universe, item.Address + item.Profile.Dimmer, 255, true)
			end
		end
		fn.flushAllDmxQueue()
	elseif action == "CLEAR_PATCH" then
		stopChase(true); setShapeActive(false)
		state.patchedByUniv[state.universe] = {}; state.selectedIndices = {}
		buffer.fill(state.univBuffers[state.universe], 0, 0, MAX_CHANNELS)
	elseif action == "CHASE_MODE" then
		state.chaseModeIdx = math.clamp(math.floor(tonumber(value) or 1), 1, #CHASE_MODES)
		state.chasePulseMode = (CHASE_MODES[state.chaseModeIdx] == "Blink")
		startChase(state.chasePulseMode)
	elseif action == "CHASE_DIR" then
		state.chaseReverse = not state.chaseReverse
		if hasActiveChaseJobs() then startChase(state.chasePulseMode) end
	elseif action == "CHASE_SPEED" then
		state.chaseStepDelay = math.clamp(state.chaseStepDelay - (tonumber(value) or 0.02), 0.02, 1.0)
		for _, j in pairs(chaseJobs) do if j then j.stepDelay = state.chaseStepDelay end end
	elseif action == "CHASE_TURN" then
		state.chaseTurn = not state.chaseTurn
		if hasActiveChaseJobs() then startChase(state.chasePulseMode) end
	elseif action == "RAINBOW_TOGGLE" then
		if state.rainbowTask then
			task.cancel(state.rainbowTask); state.rainbowTask = nil
			return
		end
		state.rainbowTask = task.spawn(function()
			local step = 0
			while true do
				local beams = {}
				for _, item in ipairs(fn.getTargetFixtures()) do
					if item.Profile.Group == "MovingHead" and type(item.Profile.Color) == "number" then table.insert(beams, item) end
				end
				for k, item in ipairs(beams) do
					fn.sendChannelValue(state.universe, item.Address + item.Profile.Color, BEAM_COLORS[((step + k - 1) % #BEAM_COLORS) + 1], true)
				end
				fn.flushAllDmxQueue()
				step += 1; task.wait(0.6)
			end
		end)
	elseif action == "BEAM_COLOR" then
		local cVal = math.clamp(math.floor(tonumber(value) or 0), 0, 255)
		for _, item in ipairs(fn.getTargetFixtures()) do
			if item.Profile.Group == "MovingHead" and type(item.Profile.Color) == "number" then
				fn.sendChannelValue(state.universe, item.Address + item.Profile.Color, cVal, true)
			end
		end
		fn.flushAllDmxQueue()
	elseif action == "PRISM_TOGGLE" or action == "LIN_TOGGLE" then
		local nextMode = (action == "PRISM_TOGGLE") and "PRISM" or "LINEAR"
		local targetMode = (state.prismMode == nextMode) and "NONE" or nextMode
		local fVal, pVal, rVal = 0, 0, 0
		if targetMode == "PRISM" then fVal, pVal, rVal = PRISM_STD_FOCUS, PRISM_STD_PRISM, state.prismRotateActive and PRISM_STD_ROT or 0
		elseif targetMode == "LINEAR" then fVal, pVal, rVal = PRISM_LIN_FOCUS, PRISM_LIN_PRISM, state.prismRotateActive and PRISM_LIN_ROT or 0 end
		for _, item in ipairs(fn.getTargetFixtures()) do
			if item.Profile.Group == "MovingHead" then
				if type(item.Profile.Focus) == "number" then fn.sendChannelValue(state.universe, item.Address + item.Profile.Focus, fVal, true) end
				if type(item.Profile.Prism) == "number" then fn.sendChannelValue(state.universe, item.Address + item.Profile.Prism, pVal, true) end
				if type(item.Profile.PrismRot) == "number" then fn.sendChannelValue(state.universe, item.Address + item.Profile.PrismRot, rVal, true) end
			end
		end
		state.prismMode = targetMode
		fn.flushAllDmxQueue()
	elseif action == "ROTATE_TOGGLE" then
		state.prismRotateActive = not state.prismRotateActive
		local rVal = state.prismRotateActive and PRISM_STD_ROT or 0
		for _, item in ipairs(fn.getTargetFixtures()) do
			if item.Profile.Group == "MovingHead" and type(item.Profile.PrismRot) == "number" then
				fn.sendChannelValue(state.universe, item.Address + item.Profile.PrismRot, rVal, true)
			end
		end
		fn.flushAllDmxQueue()
	elseif action == "SHAPE_TOGGLE" then
		local anyRun = false
		for _, sl in pairs(state.shapeSlotsByUniv[state.universe] or {}) do if sl and sl.running then anyRun = true; break end end
		setShapeActive(not anyRun)
	elseif action == "SHAPE_TYPE" then
		for i, name in ipairs(SHAPE_TYPES) do if string.lower(name) == string.lower(tostring(value or "")) then state.shapeTypeIdx = i; break end end
	elseif action == "SHAPE_SIZE" then
		state.shapeSize = math.clamp(tonumber(value) or 40, 5, 255)
	elseif action == "SHAPE_SPR" then
		state.shapeSpread = math.clamp(tonumber(value) or 360, 0, SPREAD_MAX_DEG)
	elseif action == "SHAPE_SPD" then
		state.shapeSpeed = math.clamp(tonumber(value) or 1.0, 0.25, 4.0)
	elseif action == "SHAPE_DIR" then
		state.shapeReverse = not state.shapeReverse
	elseif action == "SET_PARAM" and type(value) == "table" then
		local pKey = tostring(value.param or "Dimmer")
		local ratio = math.clamp(tonumber(value.value) or 0, 0, 255) / 255
		state.paramRatios[pKey] = ratio
		local cVal = math.floor(ratio * 255 + 0.5)
		for _, item in ipairs(fn.getTargetFixtures()) do
			if type(item.Profile[pKey]) == "number" then
				fn.sendChannelValue(state.universe, item.Address + item.Profile[pKey], cVal, false)
			end
		end
	elseif action == "CUE" or action == "SBY" or action == "CS_SLOT" then
		local slotData = meta.slot
		if type(slotData) == "table" and type(slotData.channelValues) == "table" then
			stopChase(false)
			for ch, val in pairs(slotData.channelValues) do
				local cNum = tonumber(ch)
				if cNum then fn.sendChannelValue(state.universe, cNum, val, true) end
			end
			fn.flushAllDmxQueue()
		end
	end
end

RunService.Heartbeat:Connect(function()
	fn.flushDmxQueue(MAX_PACKETS_PER_FRAME)
end)

local function getReqFn()
	return (syn and syn.request) or http_request or request
end

local function httpRequest(method, url, bodyTable)
	local reqFn = getReqFn()
	local encoded = bodyTable and HttpService:JSONEncode(bodyTable) or nil
	if reqFn then
		local ok, res = pcall(reqFn, {
			Url = url, Method = method,
			Headers = { ["Content-Type"] = "application/json" },
			Body = encoded,
		})
		if ok and type(res) == "table" then return true, res.Body or "", res.StatusCode or 0 end
		return false, tostring(res), 0
	end
	if method == "GET" then
		local okGet, body = pcall(function() return HttpService:GetAsync(url) end)
		if okGet and type(body) == "string" then return true, body, 200 end
	end
	return false, "No HTTP req fn", 0
end

-- Initial patch fetch
task.spawn(function()
	local ok, rawBody = httpRequest("GET", PATCH_URL)
	if ok and rawBody ~= "" then
		local decOk, list = pcall(function() return HttpService:JSONDecode(rawBody) end)
		if decOk and type(list) == "table" then
			replacePatchList(list)
			state.lastPatchSig = computePatchSig(list)
		end
	end
end)

-- Poll loop
local lastId = 0
task.spawn(function()
	while true do
		local ok, rawBody = httpRequest("GET", POLL_URL)
		if ok and rawBody ~= "" then
			local decOk, data = pcall(function() return HttpService:JSONDecode(rawBody) end)
			if decOk and type(data) == "table" then
				if type(data.patch) == "table" then
					local sig = computePatchSig(data.patch)
					if sig ~= state.lastPatchSig then
						state.lastPatchSig = sig
						replacePatchList(data.patch)
					end
				end
				local cmdId = tonumber(data.id) or 0
				local act = tostring(data.action or "NONE")
				if cmdId > lastId and act ~= "NONE" then
					lastId = cmdId
					pcall(handleWebCommand, data)
				end
			end
		end
		task.wait(POLL_INTERVAL)
	end
end)

-- Heartbeat
task.spawn(function()
	while true do
		local lp = Players.LocalPlayer
		if lp then
			local cId = tostring(game.JobId ~= "" and game.JobId or "local") .. "_" .. tostring(lp.UserId)
			httpRequest("POST", STATUS_URL, {
				clientId = cId,
				playerName = lp.Name,
				displayName = lp.DisplayName,
			})
		end
		task.wait(HEARTBEAT_INTERVAL)
	end
end)
