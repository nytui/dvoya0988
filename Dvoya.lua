-- KK-1024 Headless DMX Receiver (No UI) - HP 1 (SYNCED MAX 32 + HOME 170/128)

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
local DEBUG_DMX = true

local MAX_CHANNELS = 512
local MIN_VALUE = 0
local MAX_VALUE = 255
local SEND_THROTTLE = 0.035
local MAX_PACKETS_PER_FRAME = 32
local MAX_PATCH_COUNT = 32

local DEFAULT_PAN = 170
local DEFAULT_TILT = 128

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
	["Wallwasher_24X3W"] = WallwasherProfile,
	["StrobeBar_192_Segment"] = WallwasherProfile,
	["STROBE_1000W"] = { Group = "Strobe1000W", Span = 8, Dimmer = 0, Effect = 5, Speed = 6, Color = 7 },
	["Parled"] = { Group = "Parled", Span = 6, Dimmer = 0, Red = 1, Green = 2, Blue = 3, White = 4, Shutter = 5 },
	["Blinder"] = { Group = "Blinder", Span = 6, Dimmer = 0, Red = 1, Green = 2, Blue = 3, White = 4, Shutter = 5 },
}

local CHASE_MODES = { "Chase", "Conv", "Counter", "Blink", "Flow", "Alt" }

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
	prismMode = "NONE",
	prismRotateActive = false,
	rainbowTask = nil,
	remote = nil,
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

RunService.Heartbeat:Connect(function()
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
end)

local function getProfile(devType)
	return DEVICE_PROFILES[devType] or { Group = "Generic", Span = 8, Dimmer = 0 }
end

local function resolveFixtureType(rawFixture, channels)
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
		if type(prof[pKey]) == "number" then
			sendChannelValue(state.universe, item.Address + prof[pKey], coarseVal, true)
		end
		if pKey == "Pan" and type(prof.PanFine) == "number" then
			sendChannelValue(state.universe, item.Address + prof.PanFine, fineVal, true)
		elseif pKey == "Tilt" and type(prof.TiltFine) == "number" then
			sendChannelValue(state.universe, item.Address + prof.TiltFine, fineVal, true)
		end
	end
end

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
		setAllDimmer(MIN_VALUE, targetIds)
	elseif action == "ALL_DIM_255" or action == "MINI_BRUTE" then
		setAllDimmer(MAX_VALUE, targetIds)
	elseif action == "CHASE_MODE" then
		state.chaseModeIdx = math.clamp(math.floor(tonumber(value) or 1), 1, #CHASE_MODES)
		startChase(targetIds)
	elseif action == "CHASE_DIR" then
		state.chaseReverse = not state.chaseReverse
	elseif action == "CHASE_SPEED" then
		state.chaseStepDelay = math.clamp(state.chaseStepDelay - (tonumber(value) or 0), 0.02, 1.0)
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
task.spawn(function()
	while true do
		local ok, rawBody = httpRequest("GET", POLL_URL)
		if ok and rawBody ~= "" then
			local decOk, data = pcall(function() return HttpService:JSONDecode(rawBody) end)
			if decOk and type(data) == "table" then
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
