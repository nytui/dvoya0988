-- KK-1024 Headless DMX Receiver (No UI) - HP 1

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
local MAX_CHANNELS = 512
local MAX_PATCH_COUNT = 64
local SEND_THROTTLE = 0.035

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

local SHAPE_TYPES = { "Circle", "Figure8", "Wave", "Sweep", "Scissor", "TiltSine" }
local CHASE_MODES = { "Chase", "Conv", "Counter", "Blink", "Flow", "Alt" }

local COLOR_WHEEL_RGB = {
	{ dmx = 0,   rgb = { 255, 255, 255 } }, -- Putih
	{ dmx = 35,  rgb = { 255, 0,   0   } }, -- Merah
	{ dmx = 67,  rgb = { 255, 80,  180 } }, -- Pink
	{ dmx = 100, rgb = { 0,   255, 0   } }, -- Hijau
	{ dmx = 132, rgb = { 0,   110, 255 } }, -- Biru
	{ dmx = 163, rgb = { 255, 220, 0   } }, -- Kuning
	{ dmx = 195, rgb = { 0,   240, 255 } }, -- Cyan
	{ dmx = 226, rgb = { 170, 0,   255 } }, -- Ungu
}

local state = {
	universe = 1,
	patchedByUniv = { [1] = {}, [2] = {} } :: { [number]: { any } },
	selectedIndices = {} :: { [number]: boolean },
	univBuffers = { [1] = buffer.create(MAX_CHANNELS), [2] = buffer.create(MAX_CHANNELS) },
	lastSendTime = {} :: { [string]: number },
	lastSentVal = {} :: { [string]: number },
	txQueueOrder = {} :: { string },
	txQueueData = {} :: { [string]: { ch: number, val: number } },
	txCursor = 1,
	chaseRunning = false,
	chaseModeIdx = 1,
	chaseStepDelay = 0.12,
	chaseReverse = false,
	shapeActive = false,
	shapeTypeIdx = 1,
	shapeSize = 50,
	shapeSpread = 180,
	shapeSpeed = 1.0,
	shapeOffset = 0,
	shapeReverse = false,
	prismMode = "NONE",
	prismRotateActive = false,
	rainbowTask = nil :: thread?,
	remote = nil :: any,
	lastPatchSig = "",
	activeRgb = { 255, 255, 255 },
}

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

local function sendChannelValue(univ: number, channel: number, rawVal: number, bypassThrottle: boolean?)
	local ch = math.floor(tonumber(channel) or 0)
	local num = tonumber(rawVal)
	if ch < 1 or ch > MAX_CHANNELS or not num then return end
	local val = math.clamp(math.floor(num + 0.5), 0, 255)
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

RunService.Heartbeat:Connect(function()
	local sent = 0
	while state.txCursor <= #state.txQueueOrder and sent < 32 do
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
end)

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

local function getTargets()
	local list = state.patchedByUniv[state.universe] or {}
	local out = {}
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
		table.sort(out, function(a, b) return (a.Index or 0) < (b.Index or 0) end)
	end
	return out
end

local function buildPatchItem(entry: any)
	local beamId = math.clamp(math.floor(tonumber(entry.beamId) or 1), 1, MAX_PATCH_COUNT)
	local univ = (tonumber(entry.universe) == 2) and 2 or 1
	local addr = math.clamp(math.floor(tonumber(entry.address) or 1), 1, MAX_CHANNELS)
	local devType = resolveFixtureType(entry.fixture, entry.channels)
	local prof = getProfile(devType)
	local span = tonumber(entry.channels) or prof.Span or 8

	return univ, beamId, {
		Index = beamId,
		Type = devType,
		Address = addr,
		EndAddress = math.min(MAX_CHANNELS, addr + span - 1),
		Profile = prof,
	}
end

local function applySinglePatch(entry: any, switchUniverse: boolean?)
	if type(entry) ~= "table" then return end
	local univ, beamId, item = buildPatchItem(entry)
	if switchUniverse ~= false then state.universe = univ end
	state.patchedByUniv[univ][beamId] = item
end

local function replacePatchList(list: any)
	state.patchedByUniv = { [1] = {}, [2] = {} }
	state.selectedIndices = {}
	if type(list) ~= "table" then return end

	local firstUniv = nil
	for _, entry in ipairs(list) do
		if type(entry) == "table" then
			local univ, beamId, item = buildPatchItem(entry)
			if not firstUniv then firstUniv = univ end
			state.patchedByUniv[univ][beamId] = item
		end
	end
	if firstUniv then state.universe = firstUniv end
end

local function computePatchSig(list: any): string
	if type(list) ~= "table" or #list == 0 then return "EMPTY" end
	local parts = {}
	for _, p in ipairs(list) do
		if type(p) == "table" then
			table.insert(parts, table.concat({
				tostring(p.beamId or 0),
				tostring(p.fixture or ""),
				tostring(p.universe or 1),
				tostring(p.address or 1),
				tostring(p.channels or 0),
			}, ":"))
		end
	end
	return table.concat(parts, "|")
end

local function applyAutoPatch(cfg: any)
	if type(cfg) ~= "table" then return end
	if type(cfg.patches) == "table" then
		replacePatchList(cfg.patches)
		state.lastPatchSig = computePatchSig(cfg.patches)
		return
	end

	local univ = (tonumber(cfg.universe) == 2) and 2 or 1
	local chNum = tonumber(cfg.channels) or 16
	local count = math.clamp(math.floor(tonumber(cfg.count) or 12), 1, MAX_PATCH_COUNT)
	local startAddr = math.clamp(math.floor(tonumber(cfg.startAddress) or 1), 1, MAX_CHANNELS)
	local devType = resolveFixtureType(cfg.fixture, chNum)
	local prof = getProfile(devType)
	local span = prof.Span or chNum

	local rebuilt = {}
	for i = 1, count do
		local st = math.min(MAX_CHANNELS, startAddr + (i - 1) * span)
		rebuilt[i] = {
			Index = i,
			Type = devType,
			Address = st,
			EndAddress = math.min(MAX_CHANNELS, st + span - 1),
			Profile = prof,
		}
	end
	state.universe = univ
	state.patchedByUniv[univ] = rebuilt
	state.selectedIndices = {}
end

local function getReqFn()
	return (syn and syn.request) or http_request or request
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

local function applyFixtureDim(item: any, dimVal: number, rgbOverride: { number }?)
	local prof = item.Profile
	if type(prof.Dimmer) == "number" then
		sendChannelValue(state.universe, item.Address + prof.Dimmer, dimVal, false)
	end
	if prof.Group == "MovingHead" and type(prof.Shutter) == "number" then
		sendChannelValue(state.universe, item.Address + prof.Shutter, dimVal > 0 and 255 or 0, false)
	end
	if prof.Group == "BarWash" or prof.Group == "Parled" or prof.Group == "Blinder" then
		local rgb = rgbOverride or state.activeRgb
		local scale = (dimVal > 0) and (dimVal / 255) or 0
		if type(prof.Red) == "number" then sendChannelValue(state.universe, item.Address + prof.Red, rgb[1] * scale, false) end
		if type(prof.Green) == "number" then sendChannelValue(state.universe, item.Address + prof.Green, rgb[2] * scale, false) end
		if type(prof.Blue) == "number" then sendChannelValue(state.universe, item.Address + prof.Blue, rgb[3] * scale, false) end
		if type(prof.White) == "number" then sendChannelValue(state.universe, item.Address + prof.White, dimVal, false) end
	end
end

local function stopChase()
	state.chaseRunning = false
end

local function startChase()
	if state.chaseRunning then return end
	state.chaseRunning = true
	task.spawn(function()
		local step = 0
		while state.chaseRunning do
			local targets = getTargets()
			local n = #targets
			if n > 0 then
				local mode = state.chaseModeIdx
				local half = math.max(1, math.ceil(n / 2))
				local midL = math.floor((n - 1) / 2)
				local midR = math.ceil((n - 1) / 2)

				for i, item in ipairs(targets) do
					local idx0 = i - 1
					local level = 0
					if mode == 4 then -- Blink
						level = (step % 2 == 0) and 255 or 0
					elseif mode == 6 then -- Alt
						level = ((idx0 % 2) == (step % 2)) and 255 or 0
					elseif mode == 2 then -- Conv
						local p = state.chaseReverse and (half - 1 - (step % half)) or (step % half)
						level = (i == (p + 1) or i == (n - p)) and 255 or 0
					elseif mode == 3 then -- Counter
						local p = state.chaseReverse and (half - 1 - (step % half)) or (step % half)
						local lIdx = math.max(1, midL + 1 - p)
						local rIdx = math.min(n, midR + 1 + p)
						level = (i == lIdx or i == rIdx) and 255 or 0
					elseif mode == 5 then -- Flow
						local head = state.chaseReverse and ((n - 1 - (step % n)) % n) or (step % n)
						local d = state.chaseReverse and ((idx0 - head) % n) or ((head - idx0) % n)
						level = (d == 0) and 255 or ((d == 1 or d == 2) and 120 or 0)
					else -- Chase
						local head = state.chaseReverse and ((n - 1 - (step % n)) % n) or (step % n)
						level = (idx0 == head) and 255 or 0
					end
					applyFixtureDim(item, level)
				end
				step += 1
			end
			task.wait(math.max(0.02, state.chaseStepDelay))
		end
	end)
end

local function setAllDimmer(val: number)
	for _, item in ipairs(getTargets()) do
		applyFixtureDim(item, val)
	end
end

local function applyColorWheel(dmxVal: number)
	local best = COLOR_WHEEL_RGB[1]
	local bestDiff = 999
	for _, c in ipairs(COLOR_WHEEL_RGB) do
		local diff = math.abs(c.dmx - dmxVal)
		if diff < bestDiff then bestDiff = diff; best = c end
	end
	state.activeRgb = best.rgb

	for _, item in ipairs(getTargets()) do
		local prof = item.Profile
		if prof.Group == "MovingHead" and type(prof.Color) == "number" then
			sendChannelValue(state.universe, item.Address + prof.Color, dmxVal, true)
		elseif prof.Group == "BarWash" or prof.Group == "Parled" or prof.Group == "Blinder" then
			if type(prof.Red) == "number" then sendChannelValue(state.universe, item.Address + prof.Red, best.rgb[1], true) end
			if type(prof.Green) == "number" then sendChannelValue(state.universe, item.Address + prof.Green, best.rgb[2], true) end
			if type(prof.Blue) == "number" then sendChannelValue(state.universe, item.Address + prof.Blue, best.rgb[3], true) end
		end
	end
end

local function toggleRainbow()
	if state.rainbowTask then
		task.cancel(state.rainbowTask)
		state.rainbowTask = nil
		return
	end
	state.rainbowTask = task.spawn(function()
		local s = 0
		while true do
			local targets = getTargets()
			for i, item in ipairs(targets) do
				local c = COLOR_WHEEL_RGB[((s + i - 1) % #COLOR_WHEEL_RGB) + 1]
				local prof = item.Profile
				if prof.Group == "MovingHead" and type(prof.Color) == "number" then
					sendChannelValue(state.universe, item.Address + prof.Color, c.dmx, false)
				elseif prof.Group == "BarWash" or prof.Group == "Parled" or prof.Group == "Blinder" then
					if type(prof.Red) == "number" then sendChannelValue(state.universe, item.Address + prof.Red, c.rgb[1], false) end
					if type(prof.Green) == "number" then sendChannelValue(state.universe, item.Address + prof.Green, c.rgb[2], false) end
					if type(prof.Blue) == "number" then sendChannelValue(state.universe, item.Address + prof.Blue, c.rgb[3], false) end
				end
			end
			s += 1
			task.wait(0.6)
		end
	end)
end

local shapeThread: thread? = nil
local function startShapeLoop()
	if shapeThread then return end
	shapeThread = task.spawn(function()
		local t = 0
		while state.shapeActive do
			local targets = getTargets()
			local n = math.max(1, #targets)
			local amp = (state.shapeSize / 100) * 90
			local spreadRad = math.rad(state.shapeSpread)
			local phaseOff = (state.shapeOffset / 255) * math.pi * 2
			local sType = SHAPE_TYPES[state.shapeTypeIdx] or "Circle"

			for i, item in ipairs(targets) do
				local prof = item.Profile
				if prof.Group == "MovingHead" and type(prof.Pan) == "number" and type(prof.Tilt) == "number" then
					local ratio = (n > 1) and ((i - 1) / (n - 1)) or 0
					local dir = state.shapeReverse and -1 or 1
					local ph = t * state.shapeSpeed * dir + ratio * spreadRad + phaseOff
					local panVal, tiltVal = 128, 128
					if sType == "Figure8" then
						panVal = 128 + math.sin(ph) * amp
						tiltVal = 128 + math.sin(ph * 2) * (amp * 0.6)
					elseif sType == "Wave" then
						panVal = 128 + (ratio - 0.5) * amp * 1.4
						tiltVal = 128 + math.sin(ph) * amp
					elseif sType == "Sweep" then
						panVal = 128 + math.sin(ph) * amp
						tiltVal = 128
					elseif sType == "Scissor" then
						local side = (i % 2 == 0) and -1 or 1
						panVal = 128 + math.sin(ph) * amp * side
						tiltVal = 128
					elseif sType == "TiltSine" then
						panVal = 128
						tiltVal = 128 + math.sin(ph) * amp
					else
						panVal = 128 + math.cos(ph) * amp
						tiltVal = 128 + math.sin(ph) * amp
					end
					sendChannelValue(state.universe, item.Address + prof.Pan, panVal, false)
					sendChannelValue(state.universe, item.Address + prof.Tilt, tiltVal, false)
				end
			end
			t += 0.08
			task.wait(0.04)
		end
		shapeThread = nil
	end)
end

local function applySlotParams(slot: any)
	if type(slot) ~= "table" or type(slot.params) ~= "table" then return end
	for pKey, pVal in pairs(slot.params) do
		local numVal = math.clamp(tonumber(pVal) or 0, 0, 255)
		if pKey == "Color" then
			applyColorWheel(numVal)
		else
			for _, item in ipairs(getTargets()) do
				if type(item.Profile[pKey]) == "number" then
					sendChannelValue(state.universe, item.Address + item.Profile[pKey], numVal, false)
				end
			end
		end
	end
end

local function handleWebCommand(data: any)
	local action = tostring(data.action or "NONE")
	local value = data.value
	local meta = (type(data.meta) == "table") and data.meta or {}

	if action == "DMX_PATCH" then
		applySinglePatch((next(meta) ~= nil) and meta or value, true)
	elseif action == "DMX_AUTO_PATCH" then
		applyAutoPatch((type(value) == "table") and value or meta)
	elseif action == "BLACKOUT" or action == "CHASE_OFF" then
		stopChase()
		state.shapeActive = false
		if state.rainbowTask then task.cancel(state.rainbowTask); state.rainbowTask = nil end
		setAllDimmer(0)
	elseif action == "ALL_DIM_255" or action == "MINI_BRUTE" then
		setAllDimmer(255)
	elseif action == "CHASE_MODE" then
		state.chaseModeIdx = math.clamp(math.floor(tonumber(value) or 1), 1, #CHASE_MODES)
		startChase()
	elseif action == "CHASE_DIR" then
		state.chaseReverse = not state.chaseReverse
	elseif action == "CHASE_SPEED" then
		state.chaseStepDelay = math.clamp(state.chaseStepDelay - (tonumber(value) or 0), 0.02, 1.0)
	elseif action == "RAINBOW_TOGGLE" then
		toggleRainbow()
	elseif action == "SHAPE_TOGGLE" then
		state.shapeActive = not state.shapeActive
		if state.shapeActive then startShapeLoop() end
	elseif action == "SHAPE_TYPE" then
		local sName = tostring(value or "")
		for i, name in ipairs(SHAPE_TYPES) do
			if string.lower(name) == string.lower(sName) then state.shapeTypeIdx = i; break end
		end
	elseif action == "SHAPE_SIZE" then
		state.shapeSize = math.clamp(tonumber(value) or 50, 0, 100)
	elseif action == "SHAPE_SPR" then
		state.shapeSpread = math.clamp(tonumber(value) or 180, 0, 360)
	elseif action == "SHAPE_SPD" then
		state.shapeSpeed = math.clamp(tonumber(value) or 1.0, 0.1, 3.0)
	elseif action == "SHAPE_OFFS" then
		state.shapeOffset = math.clamp(tonumber(value) or 0, 0, 255)
	elseif action == "SHAPE_DIR" then
		state.shapeReverse = not state.shapeReverse
	elseif action == "CUE" or action == "SBY" or action == "CS_SLOT" then
		applySlotParams(meta.slot)
		if action == "CS_SLOT" then
			state.chaseModeIdx = math.clamp(math.floor(tonumber(value) or 1), 1, #CHASE_MODES)
			startChase()
		end
	elseif action == "SET_PARAM" and type(value) == "table" then
		local pKey = tostring(value.param or "Dimmer")
		local numVal = math.clamp(tonumber(value.value) or 0, 0, 255)
		if pKey == "Color" then
			applyColorWheel(numVal)
		else
			for _, item in ipairs(getTargets()) do
				if type(item.Profile[pKey]) == "number" then
					sendChannelValue(state.universe, item.Address + item.Profile[pKey], numVal, false)
				end
			end
		end
	elseif action == "BEAM_COLOR" then
		applyColorWheel(math.clamp(math.floor(tonumber(value) or 0), 0, 255))
	elseif action == "PRISM_TOGGLE" then
		state.prismMode = (state.prismMode == "PRISM") and "NONE" or "PRISM"
		local fVal = (state.prismMode == "PRISM") and 100 or 0
		local pVal = (state.prismMode == "PRISM") and 100 or 0
		for _, item in ipairs(getTargets()) do
			if item.Profile.Group == "MovingHead" then
				if type(item.Profile.Focus) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Focus, fVal, true) end
				if type(item.Profile.Prism) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Prism, pVal, true) end
			end
		end
	elseif action == "LIN_TOGGLE" then
		state.prismMode = (state.prismMode == "LINEAR") and "NONE" or "LINEAR"
		local fVal = (state.prismMode == "LINEAR") and 125 or 0
		local pVal = (state.prismMode == "LINEAR") and 29 or 0
		for _, item in ipairs(getTargets()) do
			if item.Profile.Group == "MovingHead" then
				if type(item.Profile.Focus) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Focus, fVal, true) end
				if type(item.Profile.Prism) == "number" then sendChannelValue(state.universe, item.Address + item.Profile.Prism, pVal, true) end
			end
		end
	elseif action == "ROTATE_TOGGLE" then
		state.prismRotateActive = not state.prismRotateActive
		local rVal = state.prismRotateActive and 189 or 0
		for _, item in ipairs(getTargets()) do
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
			replacePatchList(list)
			state.lastPatchSig = computePatchSig(list)
		end
	end
end)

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
