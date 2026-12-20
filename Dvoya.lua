-- KK-1024 Headless DMX Receiver (No UI) - HP 1 (SYNCED MAX 64 + HOME 170/128 + SuHAPE ENGINE)

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")

local player = Players.LocalPlayer or Players.PlayerAdded:Wait()

local SERVER_BASE = "http://192.168.0.79:3000"
local POLL_URL = SERVER_BASE .. "/poll"
local PATCH_URL = SERVER_BASE .. "/patch"
local STATUS_URL = SERVER_BASE .. "/client-status"

local POLL_INTERVAL = 0.2
local HEARTBEAT_INTERVAL = 3
local DEBUG_DMX = false

local MAX_CHANNELS = 512
local MIN_VALUE = 0
local MAX_VALUE = 255
local SEND_THROTTLE = 0.035
local MAX_PACKETS_PER_FRAME = 64
local MAX_PATCH_COUNT = 64

local DEFAULT_PAN = 170
local DEFAULT_TILT = 128
local SPREAD_MAX_DEG = 360
local BRAKE_DURATION = 0.14

local PRISM_STD_FOCUS = 100
local PRISM_STD_PRISM = 100
local PRISM_STD_ROT = 189

local PRISM_LIN_FOCUS = 125
local PRISM_LIN_PRISM = 29

local WallwasherProfile = {
	Group = "BarWash", Span = 8, Dimmer = 0, Shutter = 1,
	Red = 2, Green = 3, Blue = 4, Effect = 5, Effect2 = 6, Speed = 7,
}

local DEVICE_PROFILES = {
	["ClaraS14"] = {
		Group = "MovingHead", Span = 16, Pan = 0, Tilt = 1, PanFine = 2, TiltFine = 3,
		Shutter = 6, Dimmer = 7, Color = 8, Gobo = 9, Prism = 11, Focus = 12, PrismRot = 14,
	},
	["BlinderRing2x"] = {
		Group = "BlinderRing2x", Span = 10, Dimmer = 0, Shutter = 1, Eye1 = 2, Eye2 = 3, Effect = 4,
	},
	["Wallwasher_24X3W"] = WallwasherProfile,
	["StrobeBar_192_Segment"] = WallwasherProfile,
	["STROBE_1000W"] = { Group = "Strobe1000W", Span = 8, Dimmer = 0, Effect = 5, Speed = 6, Color = 7 },
	["Parled"] = { Group = "Parled", Span = 6, Dimmer = 0, Red = 1, Green = 2, Blue = 3, White = 4, Shutter = 5 },
	["Blinder"] = { Group = "Blinder", Span = 6, Dimmer = 0, Red = 1, Green = 2, Blue = 3, White = 4, Shutter = 5 },
}

local CHASE_MODES = { "Chase", "Conv", "Counter", "Blink", "Flow", "Alt" }
local SHAPE_TYPES = { "Circle", "Figure8", "Wave", "Sweep", "Scissor", "TiltSine" }
local SHAPE_DIR_MODES = { "FORWARD", "REVERSE", "CENTER_IN", "CENTER_OUT" }
local AXIS_SHAPES = { Sweep = true, Wave = true, TiltSine = true, Scissor = true }

local state = {
	universe = 1,
	patchedByUniv = { [1] = {}, [2] = {} },
	selectedIndices = {},
	univBuffers = { [1] = buffer.create(MAX_CHANNELS), [2] = buffer.create(MAX_CHANNELS) },
	lastSendTime = {},
	lastSentVal = {},
	txQueueOrder = {},
	txQueueData = {},
	txCursor = 1,
	chaseRunning = false,
	chaseModeIdx = 1,
	chaseStepDelay = 0.12,
	chaseReverse = false,
	shapeRunning = false,
	shapeTypeIdx = 1,
	shapeSize = 40,
	shapeSpeed = 1.0,
	shapeSpread = 360,
	shapeReverse = false,
	shapeDirMode = "FORWARD",
	shapeSlotsByUniv = { [1] = {}, [2] = {} },
	shapeAccum = 0,
	shapePhase = 0,
	prismMode = "NONE",
	prismRotateActive = false,
	rainbowTask = nil,
	remote = nil,
	bruteActive = false,
	bruteSnapshot = nil,
}

local function isDmxRemote(obj)
	return obj:IsA("RemoteEvent") or obj:IsA("UnreliableRemoteEvent")
end

local function getOwnCar()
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
	local vehicles = Workspace:FindFirstChild("Vehicles")
	if vehicles then
		vehicles.ChildAdded:Connect(function()
			task.wait(0.15)
			local r = findUdpDmxRemote()
			if r then state.remote = r end
		end)
	end
end)

local function fireDmxPacket(channel, val)
	if not state.remote then state.remote = findUdpDmxRemote() end
	if state.remote then
		if DEBUG_DMX then
			print("[DMX_TX]", state.remote:GetFullName(), "ch=" .. tostring(channel), "val=" .. tostring(val))
		end
		local buf = buffer.create(3)
		buffer.writeu16(buf, 0, channel)
		buffer.writeu8(buf, 2, val)
		pcall(function() state.remote:FireServer(buf) end)
	elseif DEBUG_DMX then
		warn("[DMX_TX] remote nil ch=" .. tostring(channel) .. " val=" .. tostring(val))
	end
end

local function sendChannelValue(univ, channel, rawVal, bypassThrottle)
	local ch = math.floor(tonumber(channel) or 0)
	local num = tonumber(rawVal)
	if ch < 1 or ch > MAX_CHANNELS or not num then return end
	local val = math.clamp(math.floor(num + 0.5), MIN_VALUE, MAX_VALUE)
	local uBuf = state.univBuffers[univ] or state.univBuffers[1]
	buffer.writeu8(uBuf, ch - 1, val)

	local key = tostring(univ) .. ":" .. tostring(ch)
	local now = os.clock()
	if bypassThrottle or (now - (state.lastSendTime[key] or 0)) >= SEND_THROTTLE then
		state.lastSendTime[key] = now
		state.lastSentVal[key] = val
		state.txQueueData[key] = nil
		fireDmxPacket(ch, val)
	else
		if not state.txQueueData[key] then table.insert(state.txQueueOrder, key) end
		state.txQueueData[key] = { ch = ch, val = val }
	end
end

local function getCurrentAxisRatio(univ, item, coarseKey, fineKey, fallbackVal)
	local prof = item.Profile
	local uBuf = state.univBuffers[univ] or state.univBuffers[1]
	local fallbackRatio = math.clamp((fallbackVal or 0) / MAX_VALUE, 0, 1)
	if not prof or not uBuf then return fallbackRatio end

	local cOff = prof[coarseKey]
	if type(cOff) ~= "number" then return fallbackRatio end
	local cCh = item.Address + cOff
	if cCh < 1 or cCh > MAX_CHANNELS then return fallbackRatio end

	local coarse = buffer.readu8(uBuf, cCh - 1)
	local fine = 0
	local fOff = prof[fineKey]
	if type(fOff) == "number" then
		local fCh = item.Address + fOff
		if fCh >= 1 and fCh <= MAX_CHANNELS then
			fine = buffer.readu8(uBuf, fCh - 1)
		end
	end
	return math.clamp((coarse + (fine / MAX_VALUE)) / MAX_VALUE, 0, 1)
end

local function getAllPatchedSorted(univ)
	local out = {}
	for _, item in pairs(state.patchedByUniv[univ] or {}) do
		if type(item) == "table" then table.insert(out, item) end
	end
	table.sort(out, function(a, b) return a.Index < b.Index end)
	return out
end

local function evalShape(shapeName, theta, sizeVal)
	local amp = (sizeVal * 0.5) / MAX_VALUE
	if shapeName == "Circle" then return math.cos(theta) * amp, math.sin(theta) * amp end
	if shapeName == "Figure8" then return math.sin(theta) * amp, math.sin(theta * 2) * (amp * 0.75) end
	if shapeName == "Wave" then return math.sin(theta) * amp, math.cos(theta * 0.5) * (amp * 0.35) end
	if shapeName == "Scissor" then return math.sin(theta) * amp, 0 end
	if shapeName == "TiltSine" then return 0, math.sin(theta) * amp end
	return math.sin(theta) * amp, 0
end

local function write16(univ, item, cKey, fKey, ratio, bypass, skipFine)
	local prof = item.Profile
	if not prof then return end
	local scaled = math.clamp(ratio, 0, 1) * MAX_VALUE
	local coarse = math.clamp(math.floor(scaled), MIN_VALUE, MAX_VALUE)
	if type(prof[cKey]) == "number" then
		sendChannelValue(univ, item.Address + prof[cKey], coarse, bypass)
	end
	if not skipFine and type(prof[fKey]) == "number" then
		local frac = math.clamp(scaled - coarse, 0, 0.9999)
		local fine = math.clamp(math.floor(frac * MAX_VALUE + 0.5), MIN_VALUE, MAX_VALUE)
		sendChannelValue(univ, item.Address + prof[fKey], fine, bypass)
	end
end

local function normalizeShapeDirMode(val)
	local s = string.upper(tostring(val or "FORWARD"))
	if s == "FWD" or s == "FORWARD" then return "FORWARD" end
	if s == "REV" or s == "REVERSE" then return "REVERSE" end
	if s == "CENTER_IN" or s == "CENTER IN" or s == "CENTERIN" or s == "IN" then return "CENTER_IN" end
	if s == "CENTER_OUT" or s == "CENTER OUT" or s == "CENTEROUT" or s == "OUT" then return "CENTER_OUT" end
	return "FORWARD"
end

local function getGroupPos(univ, item, slot)
	local slots = state.shapeSlotsByUniv[univ] or {}
	local activeOrder = {}
	for _, fItem in ipairs(getAllPatchedSorted(univ)) do
		local fSlot = slots[fItem.Index]
		if fSlot and fSlot.running and fSlot.shapeName == slot.shapeName then
			table.insert(activeOrder, fItem.Index)
		end
	end
	local posIdx = 0
	for i, fIdx in ipairs(activeOrder) do
		if fIdx == item.Index then
			posIdx = i - 1
			break
		end
	end
	return posIdx, #activeOrder
end

local function getSplitMetrics(univ, item, slot)
	local posIdx, count = getGroupPos(univ, item, slot)
	if count <= 1 then
		return 1, 0
	end
	local h = (count - 1) * 0.5
	local side = (posIdx < h) and 1 or -1
	local dist = math.abs(posIdx - h) / math.max(0.5, h)
	return side, dist
end

local function getSpreadOffsetRad(univ, item, slot)
	local spreadDeg = math.clamp(tonumber(slot.spread) or 0, 0, SPREAD_MAX_DEG)
	if spreadDeg <= 0 then return 0 end

	local posIdx, count = getGroupPos(univ, item, slot)
	if count <= 1 then return 0 end

	local mode = normalizeShapeDirMode(slot.dirMode or state.shapeDirMode)
	if mode == "CENTER_IN" or mode == "CENTER_OUT" then
		local _, dist = getSplitMetrics(univ, item, slot)
		return math.rad(spreadDeg) * dist
	end

	return math.rad(spreadDeg) * (posIdx / count)
end

local function writeShapeSlotFrame(univ, item, slot, scale, bypass, skipFine)
	local prof = item.Profile
	if not prof or prof.Group ~= "MovingHead" then return end
	local hasPan = type(prof.Pan) == "number" or type(prof.PanFine) == "number"
	local hasTilt = type(prof.Tilt) == "number" or type(prof.TiltFine) == "number"
	if not (hasPan or hasTilt) then return end

	local mode = normalizeShapeDirMode(slot.dirMode or state.shapeDirMode)
	local sizeScaled = (slot.size or 40) * math.clamp(scale or 1, 0, 1)
	local phi = slot.phase
	local off = getSpreadOffsetRad(univ, item, slot)

	local dPan, dTilt
	if mode == "CENTER_IN" or mode == "CENTER_OUT" then
		local side = getSplitMetrics(univ, item, slot)
		local sigma = (mode == "CENTER_IN") and side or -side
		if AXIS_SHAPES[slot.shapeName] then
			dPan, dTilt = evalShape(slot.shapeName, phi + off, sizeScaled)
			dPan = dPan * sigma
		else
			local mirrorShift = (side < 0) and math.pi or 0
			local theta = (sigma * phi) + off + mirrorShift
			dPan, dTilt = evalShape(slot.shapeName, theta, sizeScaled)
		end
	else
		dPan, dTilt = evalShape(slot.shapeName, phi + off, sizeScaled)
	end

	if slot.shapeName == "Scissor" and (item.Index % 2 == 0) then dPan = -dPan end

	if hasPan then write16(univ, item, "Pan", "PanFine", slot.basePan + dPan, bypass, skipFine) end
	if hasTilt then write16(univ, item, "Tilt", "TiltFine", slot.baseTilt + dTilt, bypass, skipFine) end
end

local function getProfile(devType)
	return DEVICE_PROFILES[devType] or { Group = "Generic", Span = 8, Dimmer = 0 }
end

local function resolveFixtureType(rawFixture, channels)
	local fStr = tostring(rawFixture or "")
	if DEVICE_PROFILES[fStr] then return fStr end
	local lower = string.lower(fStr)
	if string.find(lower, "clara", 1, true) or string.find(lower, "beam", 1, true) then return "ClaraS14"
	elseif string.find(lower, "ring", 1, true) or string.find(lower, "blinder", 1, true) then return "BlinderRing2x"
	elseif string.find(lower, "wallwasher", 1, true) then return "Wallwasher_24X3W"
	elseif string.find(lower, "strobe", 1, true) then return "STROBE_1000W"
	elseif string.find(lower, "par", 1, true) then return "Parled" end

	local chNum = tonumber(channels) or 16
	if chNum == 10 then return "BlinderRing2x" end
	if chNum == 6 then return "Parled" end
	if chNum == 8 then return "Wallwasher_24X3W" end
	return "ClaraS14"
end

local function getTargets(targetIds)
	local list = state.patchedByUniv[state.universe] or {}
	local out = {}

	if type(targetIds) == "table" and #targetIds > 0 then
		local wanted = {}
		for _, id in ipairs(targetIds) do
			local num = tonumber(id)
			if num then wanted[math.floor(num)] = true end
		end
		for idx, item in pairs(list) do
			if type(item) == "table" and wanted[idx] then
				table.insert(out, item)
			end
		end
		table.sort(out, function(a, b) return a.Index < b.Index end)
		if #out > 0 then return out end
	end

	local hasSel = false
	for idx, active in pairs(state.selectedIndices) do
		if active and list[idx] then
			hasSel = true
			table.insert(out, list[idx])
		end
	end
	if not hasSel then
		for _, item in pairs(list) do
			if type(item) == "table" then table.insert(out, item) end
		end
		table.sort(out, function(a, b) return a.Index < b.Index end)
	end
	return out
end

local function applySinglePatch(entry, selectAdded)
	if type(entry) ~= "table" then return end
	local beamId = math.clamp(math.floor(tonumber(entry.beamId) or 1), 1, MAX_PATCH_COUNT)
	local univ = (tonumber(entry.universe) == 2) and 2 or 1
	local addr = math.clamp(math.floor(tonumber(entry.address) or 1), 1, MAX_CHANNELS)
	local devType = resolveFixtureType(entry.fixture, entry.channels)
	local prof = getProfile(devType)
	local span = prof.Span or tonumber(entry.channels) or 8

	state.universe = univ
	state.patchedByUniv[univ][beamId] = {
		Index = beamId,
		Universe = univ,
		Type = devType,
		Address = addr,
		EndAddress = math.min(MAX_CHANNELS, addr + span - 1),
		Profile = prof,
	}
	if selectAdded then
		state.selectedIndices = { [beamId] = true }
	end
end

local function applyDefaultPanTilt(targetIds)
	local targets = {}
	if type(targetIds) == "table" and #targetIds > 0 then
		targets = getTargets(targetIds)
	else
		for _, univ in ipairs({ 1, 2 }) do
			for _, item in pairs(state.patchedByUniv[univ] or {}) do
				if type(item) == "table" then
					table.insert(targets, item)
				end
			end
		end
		table.sort(targets, function(a, b) return a.Index < b.Index end)
	end

	for _, item in ipairs(targets) do
		local prof = item.Profile
		if prof and prof.Group == "MovingHead" then
			local univ = item.Universe or state.universe
			if type(prof.Pan) == "number" then
				sendChannelValue(univ, item.Address + prof.Pan, DEFAULT_PAN, true)
			end
			if type(prof.PanFine) == "number" then
				sendChannelValue(univ, item.Address + prof.PanFine, 0, true)
			end
			if type(prof.Tilt) == "number" then
				sendChannelValue(univ, item.Address + prof.Tilt, DEFAULT_TILT, true)
			end
			if type(prof.TiltFine) == "number" then
				sendChannelValue(univ, item.Address + prof.TiltFine, 0, true)
			end
		end
	end
end

local function startShapeEngine(targetIds)
	local univ = state.universe
	state.shapeSlotsByUniv[univ] = state.shapeSlotsByUniv[univ] or {}
	local slots = state.shapeSlotsByUniv[univ]
	local targets = (type(targetIds) == "table" and #targetIds > 0) and getTargets(targetIds) or getAllPatchedSorted(univ)
	local sName = SHAPE_TYPES[state.shapeTypeIdx] or "Circle"

	state.shapePhase = 0

	for _, item in ipairs(targets) do
		if item.Profile and item.Profile.Group == "MovingHead" then
			local itemUniv = item.Universe or univ
			local prev = slots[item.Index]
			local curPan = getCurrentAxisRatio(itemUniv, item, "Pan", "PanFine", DEFAULT_PAN)
			local curTilt = getCurrentAxisRatio(itemUniv, item, "Tilt", "TiltFine", DEFAULT_TILT)
			slots[item.Index] = {
				running = true,
				stopping = false,
				stopElapsed = 0,
				stopDuration = BRAKE_DURATION,
				shapeName = sName,
				reverse = state.shapeReverse,
				dirMode = state.shapeDirMode,
				size = state.shapeSize,
				speed = state.shapeSpeed,
				spread = state.shapeSpread,
				phase = 0,
				basePan = (prev and prev.running and prev.basePan) or curPan,
				baseTilt = (prev and prev.running and prev.baseTilt) or curTilt,
			}
		end
	end
	state.shapeRunning = true
end

local function stopShapeEngine(targetIds, immediate)
	local univ = state.universe
	local slots = state.shapeSlotsByUniv[univ] or {}
	local targets = (type(targetIds) == "table" and #targetIds > 0) and getTargets(targetIds) or getAllPatchedSorted(univ)

	table.clear(state.txQueueOrder)
	table.clear(state.txQueueData)
	state.txCursor = 1

	for _, item in ipairs(targets) do
		local s = slots[item.Index]
		if s and s.running then
			if immediate ~= false then
				s.running, s.stopping = false, false
				write16(univ, item, "Pan", "PanFine", s.basePan or (DEFAULT_PAN / MAX_VALUE), true, false)
				write16(univ, item, "Tilt", "TiltFine", s.baseTilt or (DEFAULT_TILT / MAX_VALUE), true, false)
			else
				s.stopping, s.stopElapsed, s.stopDuration = true, 0, math.min(BRAKE_DURATION, 0.05)
			end
		end
	end
	state.shapeRunning = false
end

local function syncActiveShapeSlots(targetIds, resetPhase)
	local univ = state.universe
	local slots = state.shapeSlotsByUniv[univ] or {}
	local targets = (type(targetIds) == "table" and #targetIds > 0) and getTargets(targetIds) or getAllPatchedSorted(univ)
	local sName = SHAPE_TYPES[state.shapeTypeIdx] or "Circle"
	if resetPhase then
		state.shapePhase = 0
	end
	for _, item in ipairs(targets) do
		local s = slots[item.Index]
		if s and s.running then
			s.shapeName = sName
			s.size = state.shapeSize
			s.speed = state.shapeSpeed
			s.spread = state.shapeSpread
			s.reverse = state.shapeReverse
			s.dirMode = state.shapeDirMode
			if resetPhase then
				s.phase = 0
			end
		end
	end
end

local function applyAutoPatch(cfg)
	if type(cfg) ~= "table" then return end

	if type(cfg.patches) == "table" then
		state.patchedByUniv[1] = {}
		state.patchedByUniv[2] = {}
		state.selectedIndices = {}
		for _, entry in ipairs(cfg.patches) do
			applySinglePatch(entry, false)
		end
		if tonumber(cfg.universe) == 2 then
			state.universe = 2
		elseif tonumber(cfg.universe) == 1 then
			state.universe = 1
		end
		if #cfg.patches > 0 then
			applyDefaultPanTilt()
		end
		return
	end

	local count = math.clamp(math.floor(tonumber(cfg.count) or 0), 0, MAX_PATCH_COUNT)
	local univ = (tonumber(cfg.universe) == 2) and 2 or 1
	state.universe = univ
	state.patchedByUniv[univ] = {}
	state.selectedIndices = {}

	if count == 0 then return end

	local chNum = tonumber(cfg.channels) or 16
	local devType = resolveFixtureType(cfg.fixture, chNum)
	local prof = getProfile(devType)
	local span = prof.Span or chNum
	local startAddr = math.clamp(math.floor(tonumber(cfg.startAddress) or 1), 1, MAX_CHANNELS)

	for i = 1, count do
		local st = math.min(MAX_CHANNELS, startAddr + (i - 1) * span)
		state.patchedByUniv[univ][i] = {
			Index = i,
			Universe = univ,
			Type = devType,
			Address = st,
			EndAddress = math.min(MAX_CHANNELS, st + span - 1),
			Profile = prof,
		}
	end
	applyDefaultPanTilt()
end

local function applyParamAttribute(paramName, rawValue, targetIds)
	local pKey = tostring(paramName or "Dimmer")
	local num = tonumber(rawValue)
	if not num then return end

	local ratio = math.clamp(num / MAX_VALUE, 0, 1)
	local scaled = ratio * MAX_VALUE
	local coarseVal = math.clamp(math.floor(scaled), MIN_VALUE, MAX_VALUE)
	local fineVal = math.clamp(math.floor((scaled - coarseVal) * MAX_VALUE + 0.5), MIN_VALUE, MAX_VALUE)

	for _, item in ipairs(getTargets(targetIds)) do
		local prof = item.Profile
		local univ = item.Universe or state.universe
		local slots = state.shapeSlotsByUniv[univ]
		local sl = slots and slots[item.Index]
		if sl and sl.running and (pKey == "Pan" or pKey == "Tilt") then
			if pKey == "Pan" then sl.basePan = ratio else sl.baseTilt = ratio end
		else
			if type(prof[pKey]) == "number" then
				sendChannelValue(univ, item.Address + prof[pKey], coarseVal, true)
			end
			if pKey == "Pan" and type(prof.PanFine) == "number" then
				sendChannelValue(univ, item.Address + prof.PanFine, fineVal, true)
			elseif pKey == "Tilt" and type(prof.TiltFine) == "number" then
				sendChannelValue(univ, item.Address + prof.TiltFine, fineVal, true)
			end
		end
	end
end

local function setBruteMode(enable, targetIds)
	local univ = state.universe
	local uBuf = state.univBuffers[univ] or state.univBuffers[1]

	if enable then
		if state.bruteActive then return end
		state.bruteActive = true

		local snap = {}
		for ch = 1, MAX_CHANNELS do
			snap[ch] = buffer.readu8(uBuf, ch - 1)
		end
		state.bruteSnapshot = snap

		local wanted = nil
		if type(targetIds) == "table" and #targetIds > 0 then
			wanted = {}
			for _, id in ipairs(targetIds) do
				local n = tonumber(id)
				if n then wanted[math.floor(n)] = true end
			end
		end

		for _, item in ipairs(getAllPatchedSorted(univ)) do
			local prof = item.Profile or {}
			local isBlinderRing = (prof.Group == "BlinderRing2x")
			local inScope = (wanted == nil) or wanted[item.Index]

			if isBlinderRing and inScope then
				if type(prof.Dimmer) == "number" then sendChannelValue(univ, item.Address + prof.Dimmer, MAX_VALUE, true) end
				if type(prof.Shutter) == "number" then sendChannelValue(univ, item.Address + prof.Shutter, MIN_VALUE, true) end
				if type(prof.Eye1) == "number" then sendChannelValue(univ, item.Address + prof.Eye1, MAX_VALUE, true) end
				if type(prof.Eye2) == "number" then sendChannelValue(univ, item.Address + prof.Eye2, MAX_VALUE, true) end
				if type(prof.Effect) == "number" then sendChannelValue(univ, item.Address + prof.Effect, MAX_VALUE, true) end
			else
				if type(prof.Dimmer) == "number" then
					sendChannelValue(univ, item.Address + prof.Dimmer, MIN_VALUE, true)
				end
			end
		end
	else
		if not state.bruteActive then return end
		state.bruteActive = false

		for _, item in ipairs(getAllPatchedSorted(univ)) do
			local prof = item.Profile or {}
			if prof.Group == "BlinderRing2x" then
				if type(prof.Dimmer) == "number" then sendChannelValue(univ, item.Address + prof.Dimmer, MIN_VALUE, true) end
				if type(prof.Shutter) == "number" then sendChannelValue(univ, item.Address + prof.Shutter, MIN_VALUE, true) end
				if type(prof.Eye1) == "number" then sendChannelValue(univ, item.Address + prof.Eye1, MIN_VALUE, true) end
				if type(prof.Eye2) == "number" then sendChannelValue(univ, item.Address + prof.Eye2, MIN_VALUE, true) end
				if type(prof.Effect) == "number" then sendChannelValue(univ, item.Address + prof.Effect, MIN_VALUE, true) end
			end
		end

		local snap = state.bruteSnapshot
		state.bruteSnapshot = nil
		if snap then
			for _, item in ipairs(getAllPatchedSorted(univ)) do
				local prof = item.Profile or {}
				if prof.Group ~= "BlinderRing2x" then
					local skipPanTilt = (prof.Group == "MovingHead") and state.shapeRunning
					local panCh = (prof.Pan and (item.Address + prof.Pan)) or -1
					local panFineCh = (prof.PanFine and (item.Address + prof.PanFine)) or -1
					local tiltCh = (prof.Tilt and (item.Address + prof.Tilt)) or -1
					local tiltFineCh = (prof.TiltFine and (item.Address + prof.TiltFine)) or -1

					local span = prof.Span or 1
					for off = 0, span - 1 do
						local ch = item.Address + off
						local isAxis = skipPanTilt and (ch == panCh or ch == panFineCh or ch == tiltCh or ch == tiltFineCh)
						if not isAxis and ch >= 1 and ch <= MAX_CHANNELS and snap[ch] ~= nil then
							sendChannelValue(univ, ch, snap[ch], true)
						end
					end
				end
			end
		end
	end
end

RunService.Heartbeat:Connect(function(dt)
	local sent = 0
	while state.txCursor <= #state.txQueueOrder and sent < MAX_PACKETS_PER_FRAME do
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

	state.shapeAccum += dt
	if state.shapeAccum < 0.033 then return end
	local stepDt = state.shapeAccum
	state.shapeAccum = 0

	local globalMode = normalizeShapeDirMode(state.shapeDirMode)
	local globalDir = (globalMode == "REVERSE" or state.shapeReverse) and -1 or 1
	state.shapePhase = (state.shapePhase + stepDt * (state.shapeSpeed or 1.0) * math.pi * 2 * globalDir) % (math.pi * 2)

	for univ, slots in pairs(state.shapeSlotsByUniv) do
		local list = getAllPatchedSorted(univ)
		for _, item in ipairs(list) do
			local slot = slots[item.Index]
			if slot and slot.running then
				if slot.stopping then
					slot.stopElapsed += stepDt
					local t = math.clamp(slot.stopElapsed / math.max(0.05, slot.stopDuration), 0, 1)
					if t >= 1 then
						slot.running, slot.stopping = false, false
						write16(univ, item, "Pan", "PanFine", slot.basePan or (DEFAULT_PAN / MAX_VALUE), true, false)
						write16(univ, item, "Tilt", "TiltFine", slot.baseTilt or (DEFAULT_TILT / MAX_VALUE), true, false)
					else
						slot.phase = state.shapePhase
						writeShapeSlotFrame(univ, item, slot, (1 - t) ^ 3, true, false)
					end
				else
					slot.phase = state.shapePhase
					writeShapeSlotFrame(univ, item, slot, 1, true, false)
				end
			end
		end
	end
end)

local function getReqFn()
	return (syn and syn.request)
		or (http and http.request)
		or http_request
		or request
end

local function httpRequest(method, url, bodyTable)
	local reqFn = getReqFn()
	local encoded = bodyTable and HttpService:JSONEncode(bodyTable) or nil
	if reqFn then
		local ok, res = pcall(reqFn, {
			Url = url,
			Method = method,
			Headers = { ["Content-Type"] = "application/json" },
			Body = encoded,
		})
		if ok and type(res) == "table" then
			return true, res.Body or "", res.StatusCode or 0
		end
		return false, tostring(res), 0
	end
	if method == "GET" then
		local okGet, body = pcall(function() return HttpService:GetAsync(url) end)
		if okGet and type(body) == "string" then return true, body, 200 end
		return false, tostring(body), 0
	end
	return false, "No HTTP req fn", 0
end

local function stopChase()
	state.chaseRunning = false
end

local function startChase(targetIds)
	if state.chaseRunning then return end
	state.chaseRunning = true
	task.spawn(function()
		local step = 1
		while state.chaseRunning do
			local targets = getTargets(targetIds)
			local n = #targets
			if n > 0 then
				local activeIdx = ((step - 1) % n) + 1
				if state.chaseReverse then activeIdx = n - activeIdx + 1 end
				for i, item in ipairs(targets) do
					if type(item.Profile.Dimmer) == "number" then
						sendChannelValue(state.universe, item.Address + item.Profile.Dimmer, (i == activeIdx) and MAX_VALUE or MIN_VALUE, false)
					end
				end
				step += 1
			end
			task.wait(math.max(0.02, state.chaseStepDelay))
		end
	end)
end

local function setAllDimmer(val, targetIds)
	for _, item in ipairs(getTargets(targetIds)) do
		if type(item.Profile.Dimmer) == "number" then
			sendChannelValue(state.universe, item.Address + item.Profile.Dimmer, val, true)
		end
	end
end

local function toggleRainbow(targetIds)
	if state.rainbowTask then
		task.cancel(state.rainbowTask)
		state.rainbowTask = nil
		return
	end
	local colors = { 0, 35, 67, 100, 132, 163, 195, 226 }
	state.rainbowTask = task.spawn(function()
		local s = 0
		while true do
			local idx = 0
			for _, item in ipairs(getTargets(targetIds)) do
				if item.Profile.Group == "MovingHead" and type(item.Profile.Color) == "number" then
					idx += 1
					sendChannelValue(state.universe, item.Address + item.Profile.Color, colors[((s + idx - 1) % #colors) + 1], true)
				end
			end
			s += 1
			task.wait(0.6)
		end
	end)
end

local function resolveShapeTypeIdx(val)
	if type(val) == "number" then
		return math.clamp(math.floor(val), 1, #SHAPE_TYPES)
	end
	local s = tostring(val or "")
	for i, name in ipairs(SHAPE_TYPES) do
		if string.lower(name) == string.lower(s) then return i end
	end
	return state.shapeTypeIdx
end

local function handleWebCommand(data)
	local action = tostring(data.action or "NONE")
	local value = data.value
	local meta = (type(data.meta) == "table") and data.meta or {}
	local targetIds = meta.targetIds

	if action == "DMX_PATCH" then
		applySinglePatch((next(meta) ~= nil) and meta or value, true)
	elseif action == "DMX_AUTO_PATCH" then
		applyAutoPatch((type(value) == "table") and value or meta)
	elseif action == "BLACKOUT" or action == "CHASE_OFF" then
		stopChase()
		stopShapeEngine(targetIds, true)
		setAllDimmer(MIN_VALUE, targetIds)
	elseif action == "ALL_DIM_255" then
		setAllDimmer(MAX_VALUE, targetIds)
	elseif action == "MINI_BRUTE_ON" or action == "MINI_BRUTE" then
		setBruteMode(true, targetIds)
	elseif action == "MINI_BRUTE_OFF" then
		setBruteMode(false, targetIds)
	elseif action == "CHASE_MODE" then
		state.chaseModeIdx = math.clamp(math.floor(tonumber(value) or 1), 1, #CHASE_MODES)
		startChase(targetIds)
	elseif action == "CHASE_DIR" then
		state.chaseReverse = not state.chaseReverse
	elseif action == "CHASE_SPEED" then
		state.chaseStepDelay = math.clamp(state.chaseStepDelay - (tonumber(value) or 0), 0.02, 1.0)
	elseif action == "SHAPE_TOGGLE" then
		if state.shapeRunning then
			stopShapeEngine(targetIds, true)
		else
			startShapeEngine(targetIds)
		end
	elseif action == "SHAPE_TYPE" then
		state.shapeTypeIdx = resolveShapeTypeIdx(value)
		syncActiveShapeSlots(targetIds, false)
	elseif action == "SHAPE_SIZE" then
		state.shapeSize = math.clamp(tonumber(value) or 40, 5, 255)
		syncActiveShapeSlots(targetIds, false)
	elseif action == "SHAPE_SPR" then
		state.shapeSpread = math.clamp(tonumber(value) or 360, 0, SPREAD_MAX_DEG)
		syncActiveShapeSlots(targetIds, false)
	elseif action == "SHAPE_SPD" then
		state.shapeSpeed = math.clamp(tonumber(value) or 1.0, 0.25, 4.0)
		syncActiveShapeSlots(targetIds, false)
	elseif action == "SHAPE_DIR_MODE" then
		state.shapeDirMode = normalizeShapeDirMode(value)
		state.shapeReverse = (state.shapeDirMode == "REVERSE")
		syncActiveShapeSlots(targetIds, true)
	elseif action == "SHAPE_DIR" then
		local curIdx = 1
		for i, m in ipairs(SHAPE_DIR_MODES) do
			if m == state.shapeDirMode then curIdx = i; break end
		end
		local nextIdx = (curIdx % #SHAPE_DIR_MODES) + 1
		state.shapeDirMode = SHAPE_DIR_MODES[nextIdx]
		state.shapeReverse = (state.shapeDirMode == "REVERSE")
		syncActiveShapeSlots(targetIds, true)
	elseif action == "RAINBOW_TOGGLE" then
		toggleRainbow(targetIds)
	elseif action == "SET_PARAM" and type(value) == "table" then
		applyParamAttribute(value.param, value.value, targetIds)
	elseif action == "BEAM_COLOR" then
		local cVal = math.clamp(math.floor(tonumber(value) or MIN_VALUE), MIN_VALUE, MAX_VALUE)
		for _, item in ipairs(getTargets(targetIds)) do
			if item.Profile.Group == "MovingHead" and type(item.Profile.Color) == "number" then
				sendChannelValue(state.universe, item.Address + item.Profile.Color, cVal, true)
			end
		end
	elseif action == "PRISM_TOGGLE" then
		state.prismMode = (state.prismMode == "PRISM") and "NONE" or "PRISM"
		local active = (state.prismMode == "PRISM")
		local fVal = active and PRISM_STD_FOCUS or MIN_VALUE
		local pVal = active and PRISM_STD_PRISM or MIN_VALUE
		for _, item in ipairs(getTargets(targetIds)) do
			if item.Profile.Group == "MovingHead" then
				if type(item.Profile.Focus) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Focus, fVal, true) end
				if type(item.Profile.Prism) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Prism, pVal, true) end
			end
		end
	elseif action == "LIN_TOGGLE" then
		state.prismMode = (state.prismMode == "LINEAR") and "NONE" or "LINEAR"
		local active = (state.prismMode == "LINEAR")
		local fVal = active and PRISM_LIN_FOCUS or MIN_VALUE
		local pVal = active and PRISM_LIN_PRISM or MIN_VALUE
		for _, item in ipairs(getTargets(targetIds)) do
			if item.Profile.Group == "MovingHead" then
				if type(item.Profile.Focus) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Focus, fVal, true) end
				if type(item.Profile.Prism) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Prism, pVal, true) end
			end
		end
	elseif action == "ROTATE_TOGGLE" then
		state.prismRotateActive = not state.prismRotateActive
		local rVal = state.prismRotateActive and PRISM_STD_ROT or MIN_VALUE
		for _, item in ipairs(getTargets(targetIds)) do
			if item.Profile.Group == "MovingHead" and type(item.Profile.PrismRot) == "number" then
				sendChannelValue(state.universe, item.Address + item.Profile.PrismRot, rVal, true)
			end
		end
	end
end

task.spawn(function()
	local ok, rawBody = httpRequest("GET", PATCH_URL)
	if ok and rawBody ~= "" then
		local decOk, list = pcall(function() return HttpService:JSONDecode(rawBody) end)
		if decOk and type(list) == "table" then
			for _, item in ipairs(list) do applySinglePatch(item, false) end
		end
	end
	local waited = 0
	while not state.remote and waited < 8 do
		state.remote = findUdpDmxRemote()
		task.wait(0.25)
		waited += 0.25
	end
	applyDefaultPanTilt()
end)

local lastId = 0
local pollInitialized = false
task.spawn(function()
	while true do
		local ok, rawBody = httpRequest("GET", POLL_URL)
		if ok and rawBody ~= "" then
			local decOk, data = pcall(function() return HttpService:JSONDecode(rawBody) end)
			if decOk and type(data) == "table" then
				local cmdId = tonumber(data.id) or 0
				local act = tostring(data.action or "NONE")
				if not pollInitialized then
					pollInitialized = true
					lastId = cmdId
				elseif cmdId > lastId and act ~= "NONE" then
					lastId = cmdId
					pcall(handleWebCommand, data)
				end
			end
		end
		task.wait(POLL_INTERVAL)
	end
end)

task.spawn(function()
	while true do
		local lp = Players.LocalPlayer
		if lp then
			local cId = tostring(game.JobId ~= "" and game.JobId or "local") .. "_" .. tostring(lp.UserId)
			local ok, body, code = httpRequest("POST", STATUS_URL, {
				clientId = cId,
				playerName = lp.Name,
				displayName = lp.DisplayName,
			})
			if not ok or (code ~= 200 and code ~= 204) then
				warn("[KK-HB] gagal:", ok, code, body)
			end
		end
		task.wait(HEARTBEAT_INTERVAL)
	end
end)
