--!strict
-- Test Script: Random Beam Mover + ON/OFF Brake Tester (UDP_DMXDATA)

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")

local player = Players.LocalPlayer or Players.PlayerAdded:Wait()
local parentGui = (gethui and gethui()) or player:WaitForChild("PlayerGui")

--// Konfigurasi Tes
local DEFAULT_PAN = 170
local DEFAULT_TILT = 128
local PAN_SWING = 55       -- seberapa jauh random Pan dari 170 (0..127)
local TILT_SWING = 45      -- seberapa jauh random Tilt dari 128 (0..127)
local PICK_INTERVAL = 0.28 -- jeda ganti target random (detik)
local BRAKE_DURATION = 0.45 -- durasi rem pakem (detik)

-- Channel default ClaraS14 (16-ch: Pan=1, Tilt=2, PanFine=3, TiltFine=4, Shutter=7, Dimmer=8)
-- Ubah sesuai address fixture yang lagi lu tes
local TEST_PAN_CH = 1
local TEST_TILT_CH = 2
local TEST_PAN_FINE_CH: number? = 3
local TEST_TILT_FINE_CH: number? = 4
local TEST_DIMMER_CH: number? = 8
local TEST_SHUTTER_CH: number? = 7

local function isDmxRemote(obj: Instance): boolean
	return obj:IsA("RemoteEvent") or obj:IsA("UnreliableRemoteEvent")
end

local function findUdpDmxRemote(): any
	local vehicles = Workspace:FindFirstChild("Vehicles")
	if vehicles then
		local lp = string.lower(player.Name)
		for _, c in ipairs(vehicles:GetChildren()) do
			if c.Name == player.Name .. "'s Car" or string.find(string.lower(c.Name), lp, 1, true) then
				local r = c:FindFirstChild("UDP_DMXDATA", true)
				if r and isDmxRemote(r) then
					return r
				end
			end
		end
	end

	local rRs = ReplicatedStorage:FindFirstChild("UDP_DMXDATA", true)
	if rRs and isDmxRemote(rRs) then
		return rRs
	end

	local rWs = Workspace:FindFirstChild("UDP_DMXDATA", true)
	if rWs and isDmxRemote(rWs) then
		return rWs
	end

	return nil
end

local udpRemote = findUdpDmxRemote()
local lastSent: { [number]: number } = {}

local function sendDmx(channel: number?, rawVal: number, force: boolean?)
	if not channel or channel < 1 or channel > 512 then return end
	local val = math.clamp(math.floor(rawVal + 0.5), 0, 255)
	if not force and lastSent[channel] == val then return end
	lastSent[channel] = val

	if not udpRemote then
		udpRemote = findUdpDmxRemote()
	end
	if udpRemote then
		local buf = buffer.create(3)
		buffer.writeu16(buf, 0, channel)
		buffer.writeu8(buf, 2, val)
		pcall(function()
			udpRemote:FireServer(buf)
		end)
	end
end

local function send16Bit(coarseCh: number?, fineCh: number?, value255: number, force: boolean?)
	local clamped = math.clamp(value255, 0, 255)
	local coarse = math.clamp(math.floor(clamped), 0, 255)
	local fine = math.clamp(math.floor((clamped - coarse) * 255 + 0.5), 0, 255)
	sendDmx(coarseCh, coarse, force)
	sendDmx(fineCh, fine, force)
end

--// State
local running = false
local braking = false
local brakeElapsed = 0
local pickAccum = 0

local curPan = DEFAULT_PAN
local curTilt = DEFAULT_TILT
local goalPan = DEFAULT_PAN
local goalTilt = DEFAULT_TILT

local function pickRandomTarget()
	goalPan = math.clamp(DEFAULT_PAN + math.random(-PAN_SWING, PAN_SWING), 0, 255)
	goalTilt = math.clamp(DEFAULT_TILT + math.random(-TILT_SWING, TILT_SWING), 0, 255)
end

--// UI Sederhana
local existing = parentGui:FindFirstChild("BeamBrakeTesterGui")
if existing then existing:Destroy() end

local sg = Instance.new("ScreenGui")
sg.Name = "BeamBrakeTesterGui"
sg.ResetOnSpawn = false
sg.Parent = parentGui

local frame = Instance.new("Frame")
frame.Size = UDim2.fromOffset(230, 112)
frame.Position = UDim2.new(0.5, -115, 0.2, 0)
frame.BackgroundColor3 = Color3.fromRGB(20, 24, 34)
frame.Active = true
frame.Draggable = true
frame.Parent = sg
Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 8)

local statusLbl = Instance.new("TextLabel")
statusLbl.Size = UDim2.new(1, -16, 0, 26)
statusLbl.Position = UDim2.fromOffset(8, 8)
statusLbl.BackgroundTransparency = 1
statusLbl.Text = "STATUS: OFF (Netral 170/128)"
statusLbl.TextColor3 = Color3.fromRGB(180, 215, 255)
statusLbl.Font = Enum.Font.GothamBold
statusLbl.TextSize = 11
statusLbl.TextXAlignment = Enum.TextXAlignment.Left
statusLbl.Parent = frame

local toggleBtn = Instance.new("TextButton")
toggleBtn.Size = UDim2.new(1, -16, 0, 38)
toggleBtn.Position = UDim2.fromOffset(8, 40)
toggleBtn.BackgroundColor3 = Color3.fromRGB(42, 130, 88)
toggleBtn.Text = "ON (MULAI RANDOM)"
toggleBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
toggleBtn.Font = Enum.Font.GothamBold
toggleBtn.TextSize = 12
toggleBtn.Parent = frame
Instance.new("UICorner", toggleBtn).CornerRadius = UDim.new(0, 6)

local infoLbl = Instance.new("TextLabel")
infoLbl.Size = UDim2.new(1, -16, 0, 22)
infoLbl.Position = UDim2.fromOffset(8, 82)
infoLbl.BackgroundTransparency = 1
infoLbl.Text = string.format("Pan:%d Tilt:%d | Brake:%.2fs", TEST_PAN_CH, TEST_TILT_CH, BRAKE_DURATION)
infoLbl.TextColor3 = Color3.fromRGB(145, 160, 185)
infoLbl.Font = Enum.Font.GothamMedium
infoLbl.TextSize = 10
infoLbl.TextXAlignment = Enum.TextXAlignment.Left
infoLbl.Parent = frame

local function updateBtnVisual()
	if braking then
		toggleBtn.Text = "REM PAKEM..."
		toggleBtn.BackgroundColor3 = Color3.fromRGB(190, 115, 35)
		statusLbl.Text = "STATUS: NGEREM KE 170 / 128"
	elseif running then
		toggleBtn.Text = "OFF (REM SEKARANG)"
		toggleBtn.BackgroundColor3 = Color3.fromRGB(180, 52, 52)
		statusLbl.Text = "STATUS: RANDOM ON"
	else
		toggleBtn.Text = "ON (MULAI RANDOM)"
		toggleBtn.BackgroundColor3 = Color3.fromRGB(42, 130, 88)
		statusLbl.Text = "STATUS: OFF (Netral 170/128)"
	end
end

local function turnOnRandom()
	running = true
	braking = false
	brakeElapsed = 0
	pickAccum = PICK_INTERVAL -- langsung ambil target pertama
	pickRandomTarget()

	-- Nyalakan Shutter & Dimmer biar beam kelihatan pas diuji
	sendDmx(TEST_SHUTTER_CH, 255, true)
	sendDmx(TEST_DIMMER_CH, 255, true)
	updateBtnVisual()
end

local function startBrakeOff()
	if not running and not braking then return end
	running = false
	braking = true
	brakeElapsed = 0
	updateBtnVisual()
end

toggleBtn.MouseButton1Click:Connect(function()
	if running or braking then
		startBrakeOff()
	else
		turnOnRandom()
	end
end)

RunService.Heartbeat:Connect(function(dt: number)
	if running then
		pickAccum += dt
		if pickAccum >= PICK_INTERVAL then
			pickAccum = 0
			pickRandomTarget()
		end

		local alpha = math.clamp(dt * 9, 0, 1)
		curPan += (goalPan - curPan) * alpha
		curTilt += (goalTilt - curTilt) * alpha

		send16Bit(TEST_PAN_CH, TEST_PAN_FINE_CH, curPan, false)
		send16Bit(TEST_TILT_CH, TEST_TILT_FINE_CH, curTilt, false)

	elseif braking then
		brakeElapsed += dt
		local t = math.clamp(brakeElapsed / math.max(0.05, BRAKE_DURATION), 0, 1)
		-- Kurva rem pakem: cepat menggigit lalu mengunci bersih ke (170, 128)
		local pakem = (1 - t) ^ 3

		local outPan = DEFAULT_PAN + ((curPan - DEFAULT_PAN) * pakem)
		local outTilt = DEFAULT_TILT + ((curTilt - DEFAULT_TILT) * pakem)

		if t >= 1 then
			braking = false
			curPan = DEFAULT_PAN
			curTilt = DEFAULT_TILT
			send16Bit(TEST_PAN_CH, TEST_PAN_FINE_CH, DEFAULT_PAN, true)
			send16Bit(TEST_TILT_CH, TEST_TILT_FINE_CH, DEFAULT_TILT, true)
			updateBtnVisual()
		else
			send16Bit(TEST_PAN_CH, TEST_PAN_FINE_CH, outPan, false)
			send16Bit(TEST_TILT_CH, TEST_TILT_FINE_CH, outTilt, false)
		end
	end
end)
