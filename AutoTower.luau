--[[
	AutoTower.luau  --  指定位置自动放塔（Roblox 客户端 / 注入器脚本）

	适配：WaveDefense（README 的建造方式）
	        - 数字键 1..4 选塔（再按一次取消）
	        - 左键点击地面格子建造，建完自动取消选中
	        - R 准备阶段提前开战
	原理：用 VirtualInputManager 注入真实按下/移动/点击，与真人操作等价，
	      不伪造 RemoteEvent；金币、占格、路径等仍由服务端校验。

	用法（任选其一）
	  A) 执行器粘贴运行：弹出面板（默认不自动开始），点“开始”。
	  B) 粘贴后用控制台：JobMgr.Run({ {tower=1,pos={x,y,z}}, ... }, true)
	  C) 执行器支持 loadstring 时：loadstring(game:HttpGet(".../AutoTower.luau"))(JOBS)
	  任务格式：{ tower = 1|2|3|4 或 "Gatling"|"Cannon"|"Frost"|"Tesla",
	             pos = {x, y, z} 地面世界坐标, skip = 可选 }

	配置：见 CONFIG 表。想改默认行为就改它。
	tower 键位：1 加特林，2 榴弹炮，3 冰霜塔，4 电磁塔（WaveDefense/Config.luau）。
]]

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")

local LocalPlayer = Players.LocalPlayer
local vim = VirtualInputManager
local ui = UserInputService

local VERSION = "1.0"

-- ============================ 配置 ============================
local CONFIG = {
	Enabled = false,          -- 是否自动运行（面板“开始”会置 true）
	AutoStart = false,        -- 加载后是否立即执行 CONFIG.Jobs
	Loop = true,              -- 放完队列后循环重试
	Interval = 0.55,          -- 每次尝试间隔（秒）
	WaitAfterKey = 0.12,      -- 按选塔键后等待进入建造模式的时间
	WaitAfterClick = 0.18,    -- 点击后等待结算的时间
	MaxAttempts = 3,          -- 同一位置失败后的重试次数，用尽则本轮跳过
	UseRKey = false,          -- 是否按 R 提前开战（默认关）
	RKeyInterval = 5,         -- 两次按 R 的最小间隔（秒）
	Verbose = true,           -- 是否 print 日志
	Jobs = {},                -- 任务列表（见文件底部示例）
}

-- 塔种别名
local TOWER_ALIASES = {
	["1"] = 1, ["2"] = 2, ["3"] = 3, ["4"] = 4,
	Gatling = 1, gatling = 1, ["加特林"] = 1,
	Cannon = 2, cannon = 2, ["榴弹炮"] = 2,
	Frost = 3, frost = 3, ["冰霜塔"] = 3, ["冰霜"] = 3,
	Tesla = 4, tesla = 4, ["电磁塔"] = 4, ["电磁"] = 4,
}

local function normTower(tower)
	if typeof(tower) == "number" then
		local n = math.floor(tower)
		if n >= 1 and n <= 4 then
			return n
		end
		return nil
	end
	if typeof(tower) == "string" then
		return TOWER_ALIASES[tower]
	end
	return nil
end

-- ============================ 记录 / 回放 ============================
local CELL = 10
local SAVE_KEY = AT_SAVE_KEY or "AT_jobs_v1.json"
local log -- 前向声明：记录函数里会用到
local LOG_MAX = 6
local LOG_LINES = {}
local GUI_REF = nil

local RECORDED = {}
local recording = false
local recordConns = {}
local placedSeen = {}

local TOWER_HINTS = {
	{ word = "Gatling", id = 1 }, { word = "gatling", id = 1 },
	{ word = "Cannon", id = 2 }, { word = "cannon", id = 2 },
	{ word = "Frost", id = 3 }, { word = "frost", id = 3 },
	{ word = "Tesla", id = 4 }, { word = "tesla", id = 4 },
}

local function snapCell(p)
	return Vector3.new(math.floor(p.X / CELL + 0.5) * CELL, p.Y, math.floor(p.Z / CELL + 0.5) * CELL)
end

local function towerFromModel(m)
	if not m then
		return nil
	end
	for _, attr in ipairs({ "TowerId", "TowerType", "Tower", "Type" }) do
		local ok, v = pcall(function() return m:GetAttribute(attr) end)
		if ok and v then
			local id = normTower(v)
			if id then
				return id
			end
		end
	end
	local name = tostring(m.Name or "")
	for _, h in ipairs(TOWER_HINTS) do
		if string.find(name, h.word, 1, true) then
			return h.id
		end
	end
	return nil
end

local function addRecorded(tower, pos)
	local cell = snapCell(pos)
	for _, rec in ipairs(RECORDED) do
		if (rec.pos - cell).Magnitude < CELL * 0.5 then
			if rec.tower == tower then
				return false
			end
			rec.tower = tower
			return true
		end
	end
	table.insert(RECORDED, { tower = tower, pos = cell })
	return true
end

local function scanTowerModels()
	local found = {}
	for _, m in ipairs(workspace:GetDescendants()) do
		if m:IsA("Model") then
			local tid = towerFromModel(m)
			if tid then
				local base = m.PrimaryPart or m:FindFirstChildWhichIsA("BasePart")
				if base then
					table.insert(found, { tower = tid, pos = base.Position, model = m })
				end
			end
		end
	end
	return found
end

local function startRecord()
	if recording then
		return
	end
	recording = true
	local conn = workspace.DescendantAdded:Connect(function(inst)
		if not recording then
			return
		end
		local m = inst:IsA("Model") and inst or inst:FindFirstAncestorOfClass("Model")
		if not m or placedSeen[m] then
			return
		end
		task.wait(0.1)
		if not m.Parent then
			return
		end
		local tid = towerFromModel(m)
		if not tid then
			return
		end
		local base = m.PrimaryPart or m:FindFirstChildWhichIsA("BasePart")
		if base and addRecorded(tid, base.Position) then
			placedSeen[m] = true
			log(string.format("记录到 tower=%d @ (%0.1f, %0.1f, %0.1f)", tid, base.Position.X, base.Position.Y, base.Position.Z))
		end
	end)
	table.insert(recordConns, conn)
	for _, t in ipairs(scanTowerModels()) do
		placedSeen[t.model] = true
		addRecorded(t.tower, t.pos)
	end
	log("开始记录，手动放塔吧。记完调 JobMgr.StopRecord()")
end

local function stopRecord()
	if not recording then
		return
	end
	recording = false
	for _, c in ipairs(recordConns) do
		pcall(function() c:Disconnect() end)
	end
	recordConns = {}
	log(string.format("记录结束，共 %d 个塔位", #RECORDED))
	for i, r in ipairs(RECORDED) do
		print(string.format("  #%d tower=%d pos={%g, %g, %g}", i, r.tower, r.pos.X, r.pos.Y, r.pos.Z))
	end
	if (writefile or writefileAsync) and #RECORDED > 0 then
		pcall(function()
			local data = {}
			for i, r in ipairs(RECORDED) do
				data[i] = { t = r.tower, p = { r.pos.X, r.pos.Y, r.pos.Z } }
			end
			local json = game:GetService("HttpService"):JSONEncode(data)
			local writer = writefile or writefileAsync
			writer(SAVE_KEY, json)
			log("已保存到 " .. SAVE_KEY)
		end)
	end
end

local function jobsFromRecorded()
	local out = {}
	for _, r in ipairs(RECORDED) do
		table.insert(out, { tower = r.tower, pos = { r.pos.X, r.pos.Y, r.pos.Z } })
	end
	return out
end

-- ============================ 工具 ============================
log = function(...)
	local parts = {}
	for i = 1, select("#", ...) do
		parts[i] = tostring(select(i, ...))
	end
	local msg = table.concat(parts, " ")
	if CONFIG.Verbose then
		print("[AutoTower]", msg)
	end
	table.insert(LOG_LINES, msg)
	while #LOG_LINES > LOG_MAX do
		table.remove(LOG_LINES, 1)
	end
	if GUI_REF and GUI_REF.refreshLog then
		GUI_REF.refreshLog()
	end
end

local function sleep(sec)
	local t0 = os.clock()
	while os.clock() - t0 < sec do
		task.wait()
	end
end

local function screenFromWorld(pos)
	local cam = workspace.CurrentCamera
	if not cam then
		return nil
	end
	local pt, onScreen = cam:WorldToViewportPoint(pos)
	if not onScreen or pt.Z <= 0 then
		return nil
	end
	return Vector2.new(pt.X, pt.Y)
end

local function isGuiHit(sp)
	local gui = (LocalPlayer and LocalPlayer:FindFirstChild("PlayerGui"))
		or game:GetService("StarterGui")
	local objs = gui and gui:GetGuiObjectsAtPosition(sp.X, sp.Y)
	return objs ~= nil and #objs > 0
end

-- 从给定点向下找地面（优先 Map 文件夹，找不到则用整个 workspace）
local function groundPoint(pos)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	local map = workspace:FindFirstChild("Map")
	params.FilterDescendantsInstances = map and { map } or workspace:GetChildren()
	local hit = workspace:Raycast(pos + Vector3.new(0, 25, 0), Vector3.new(0, -70, 0), params)
	if hit then
		return hit.Position
	end
	return nil
end

-- ============================ 输入注入 ============================
local function sendKey(code)
	vim:SendKeyEvent(true, code, false, game)
	sleep(0.03)
	vim:SendKeyEvent(false, code, false, game)
end

local function mouseMove(x, y)
	vim:SendMouseMoveEvent(x, y, game)
	sleep(0.03)
end

local function mouseClick(x, y)
	vim:SendMouseMoveEvent(x, y, game)
	sleep(0.04)
	-- mouseButton = 0 为左键；layerCollector 传 game
	vim:SendMouseButtonEvent(x, y, 0, true, game, 1)
	sleep(0.05)
	vim:SendMouseButtonEvent(x, y, 0, false, game, 0)
end

-- ============================ 核心：放一座塔 ============================
local function placeOnce(job)
	local towerKey = normTower(job.tower)
	if not towerKey then
		return false, "未知塔种: " .. tostring(job.tower)
	end
	local posTable = job.pos
	if typeof(posTable) ~= "table" or #posTable < 3 then
		return false, "pos 需要 {x, y, z}"
	end
	local raw = Vector3.new(posTable[1], posTable[2], posTable[3])

	local ground = groundPoint(raw)
	local target = ground or raw

	local sp = screenFromWorld(target)
	if not sp then
		return false, string.format("位置不在视野内 (%0.1f, %0.1f, %0.1f)", target.X, target.Y, target.Z)
	end

	-- 记录原光标，避免目标点被 UI 挡住
	local original = ui:GetMouseLocation()
	if not original then
		original = Vector2.new(0, 0)
	end
	mouseMove(sp.X, sp.Y)
	if isGuiHit(sp) then
		mouseMove(original.X, original.Y)
		return false, "目标点被界面遮挡（把镜头移开或关掉面板）"
	end

	-- 1) 按数字键选塔（再按一次会取消，所以每次只按一次，让建造吃一次选中）
	sendKey(Enum.KeyCode[tostring(towerKey)])
	sleep(CONFIG.WaitAfterKey)

	-- 2) 左键点击地面
	local sp2 = screenFromWorld(target) or sp
	mouseClick(sp2.X, sp2.Y)
	sleep(CONFIG.WaitAfterClick)

	-- 3) 光标归位
	mouseMove(original.X, original.Y)
	return true, "ok"
end

-- ============================ 调度循环 ============================
local running = false
local runToken = 0
local lastRKey = 0

local function runQueue()
	if running then
		return runToken
	end
	runToken = runToken + 1
	local myToken = runToken
	running = true

	local jobs = CONFIG.Jobs or {}
	local idx = 1
	local failures = {}

	while running and runToken == myToken do
		if CONFIG.Enabled ~= false and #jobs > 0 then
			local job = jobs[idx]
			if job and not job.skip then
				local ok, err = placeOnce(job)
				if ok then
					failures[idx] = 0
					if CONFIG.Loop then
						idx = (idx % #jobs) + 1
					else
						idx = idx + 1
					end
				else
					failures[idx] = (failures[idx] or 0) + 1
					log(string.format("位置 #%d 失败：%s", idx, err))
					if failures[idx] >= (CONFIG.MaxAttempts or 3) then
						job.skip = true
						log(string.format("位置 #%d 已跳过", idx))
						idx = idx + 1
					end
				end
			else
				idx = (idx % math.max(#jobs, 1)) + 1
			end

			if CONFIG.UseRKey and (os.clock() - lastRKey) >= (CONFIG.RKeyInterval or 5) then
				lastRKey = os.clock()
				sendKey(Enum.KeyCode.R)
			end
		end
		sleep(CONFIG.Interval or 0.55)
	end

	running = false
	log("队列已停止")
	return myToken
end

-- ============================ 面板 ============================
local API -- 前向声明，面板按钮里要用
local panelGui -- 前向声明：右上角关闭按钮用它隐藏面板

local function buildPanel()
	local parent = (gethui and gethui()) or game:GetService("CoreGui")
	local old = parent:FindFirstChild("AutoTowerGUI")
	if old then
		old:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "AutoTowerGUI"
	gui.ResetOnSpawn = false
	gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	gui.Parent = parent
	panelGui = gui

	local frame = Instance.new("Frame")
	frame.Name = "Main"
	frame.Size = UDim2.new(0, 280, 0, 250)
	frame.Position = UDim2.new(1, -280, 0, 20)
	frame.BackgroundColor3 = Color3.fromRGB(20, 22, 30)
	frame.BackgroundTransparency = 0.1
	frame.BorderSizePixel = 0
	frame.Parent = gui

	local title = Instance.new("TextLabel")
	title.Size = UDim2.new(1, -76, 0, 26)
	title.Position = UDim2.new(0, 8, 0, 2)
	title.BackgroundTransparency = 1
	title.Text = "AutoTower v" .. VERSION
	title.TextColor3 = Color3.fromRGB(90, 200, 255)
	title.Font = Enum.Font.GothamBold
	title.TextSize = 16
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.Parent = frame

	local logBox = Instance.new("TextBox")
	logBox.Name = "Log"
	logBox.Size = UDim2.new(0, 262, 0, 78)
	logBox.Position = UDim2.new(0, 10, 1, -158)
	logBox.BackgroundColor3 = Color3.fromRGB(10, 12, 18)
	logBox.BackgroundTransparency = 0.15
	logBox.BorderSizePixel = 0
	logBox.Text = ""
	logBox.PlaceholderText = "(日志会出现在这里)"
	logBox.TextColor3 = Color3.fromRGB(190, 200, 215)
	logBox.Font = Enum.Font.Code
	logBox.TextSize = 11
	logBox.TextXAlignment = Enum.TextXAlignment.Left
	logBox.TextYAlignment = Enum.TextYAlignment.Top
	logBox.TextWrapped = true
	logBox.ClearTextOnFocus = false
	logBox.TextEditable = false
	logBox.Selectable = true
	logBox.Parent = frame

	local function renderLog()
		logBox.Text = table.concat(LOG_LINES, "\n")
	end

	local miniBtn = Instance.new("TextButton")
	miniBtn.Name = "Minimize"
	miniBtn.Size = UDim2.new(0, 26, 0, 24)
	miniBtn.Position = UDim2.new(1, -58, 0, 2)
	miniBtn.BackgroundColor3 = Color3.fromRGB(50, 60, 90)
	miniBtn.BorderSizePixel = 0
	miniBtn.Text = "—"
	miniBtn.TextColor3 = Color3.new(1, 1, 1)
	miniBtn.Font = Enum.Font.GothamBold
	miniBtn.TextSize = 16
	miniBtn.Parent = frame

	local closeBtn = Instance.new("TextButton")
	closeBtn.Name = "Close"
	closeBtn.Size = UDim2.new(0, 26, 0, 24)
	closeBtn.Position = UDim2.new(1, -28, 0, 2)
	closeBtn.BackgroundColor3 = Color3.fromRGB(150, 50, 50)
	closeBtn.BorderSizePixel = 0
	closeBtn.Text = "×"
	closeBtn.TextColor3 = Color3.new(1, 1, 1)
	closeBtn.Font = Enum.Font.GothamBold
	closeBtn.TextSize = 18
	closeBtn.Parent = frame

	local restoreBtn = Instance.new("TextButton")
	restoreBtn.Name = "Restore"
	restoreBtn.Size = UDim2.new(0, 64, 0, 28)
	restoreBtn.Position = UDim2.new(1, -84, 0, 20)
	restoreBtn.BackgroundColor3 = Color3.fromRGB(40, 60, 100)
	restoreBtn.BorderSizePixel = 0
	restoreBtn.Text = "AutoTower"
	restoreBtn.TextColor3 = Color3.fromRGB(190, 220, 255)
	restoreBtn.Font = Enum.Font.GothamBold
	restoreBtn.TextSize = 10
	restoreBtn.Visible = false
	restoreBtn.Parent = gui

	local minimized = false
	local function setMinimized(v)
		minimized = v
		frame.Visible = not v
		restoreBtn.Visible = v
	end
	miniBtn.MouseButton1Click:Connect(function()
		setMinimized(not minimized)
	end)
	restoreBtn.MouseButton1Click:Connect(function()
		setMinimized(false)
	end)
	closeBtn.MouseButton1Click:Connect(function()
		API.Stop()
		API.StopRecord()
		gui.Enabled = false
		log("面板已关闭（执行 JobMgr.ShowPanel() 可重新显示）")
	end)

	GUI_REF = { gui = gui, setMinimized = setMinimized, refreshLog = renderLog }
	renderLog()

	local function makeButton(text, y, x, color, onClick)
		local b = Instance.new("TextButton")
		b.Size = UDim2.new(0, 124, 0, 34)
		b.Position = UDim2.new(0, x, 0, y)
		b.BackgroundColor3 = color
		b.BorderSizePixel = 0
		b.Text = text
		b.TextColor3 = Color3.new(1, 1, 1)
		b.Font = Enum.Font.GothamBold
		b.TextSize = 14
		b.MouseButton1Click:Connect(onClick)
		b.Parent = frame
		return b
	end

	makeButton("开始回放", 40, 12, Color3.fromRGB(40, 140, 90), function()
		API.Replay(true)
		title.Text = "AutoTower v" .. VERSION .. " · 回放中"
	end)

	makeButton("停止", 40, 132, Color3.fromRGB(150, 50, 50), function()
		API.Stop()
		API.StopRecord()
		title.Text = "AutoTower v" .. VERSION .. " · 已停止"
	end)

	makeButton("开始记录", 86, 12, Color3.fromRGB(60, 60, 160), function()
		if not recording then
			API.Record()
			title.Text = "AutoTower v" .. VERSION .. " · 记录中"
		else
			API.StopRecord()
			title.Text = "AutoTower v" .. VERSION .. " · 已记录 " .. #RECORDED .. " 个"
		end
	end)

	makeButton("回放记录", 86, 132, Color3.fromRGB(120, 90, 40), function()
		API.Replay(true)
	end)

	local info = Instance.new("TextLabel")
	info.Size = UDim2.new(1, -24, 0, 20)
	info.Position = UDim2.new(0, 12, 1, -78)
	info.BackgroundTransparency = 1
	info.Text = string.format("队列 %d 个", #(CONFIG.Jobs or {}))
	info.TextColor3 = Color3.fromRGB(180, 180, 190)
	info.Font = Enum.Font.Gotham
	info.TextSize = 12
	info.TextXAlignment = Enum.TextXAlignment.Left
	info.Parent = frame

	return gui
end

-- ============================ 对外接口 ============================
local function normalizeJobs(list)
	local out = {}
	for _, j in ipairs(list or {}) do
		if typeof(j) == "table" and normTower(j.tower) then
			table.insert(out, {
				tower = normTower(j.tower),
				pos = j.pos,
				skip = j.skip or false,
			})
		end
	end
	return out
end

API = {}

function API.SetConfig(overrides)
	for k, v in pairs(overrides or {}) do
		CONFIG[k] = v
	end
	return API
end

-- 设置任务并（可选）开始；默认不等 JobMgr.Run(..., true) 就自动开始
function API.Run(jobs, autoStart)
	if jobs then
		CONFIG.Jobs = normalizeJobs(jobs)
	end
	CONFIG.Enabled = (autoStart ~= false)
	if CONFIG.Enabled and not running then
		task.spawn(runQueue)
	end
	log("任务数 =", #(CONFIG.Jobs or {}))
	return API
end

function API.Start()
	CONFIG.Enabled = true
	if not running then
		task.spawn(runQueue)
	end
	return API
end

function API.Stop()
	CONFIG.Enabled = false
	if running then
		runToken = runToken + 1
		running = false
	end
	return API
end

function API.IsRunning()
	return running
end

function API.Record()
	RECORDED = {}
	placedSeen = {}
	startRecord()
	return API
end

function API.StopRecord()
	stopRecord()
	return API
end

function API.GetRecorded()
	local out = {}
	for i, r in ipairs(RECORDED) do
		out[i] = { tower = r.tower, pos = { r.pos.X, r.pos.Y, r.pos.Z } }
	end
	return out
end

function API.Replay(autoStart)
	local jobs = jobsFromRecorded()
	if #jobs == 0 then
		log("还没有记录，先 JobMgr.Record() 手动放几座塔")
		return API
	end
	API.SetJobs(jobs)
	API.Start()
	log(string.format("回放 %d 个记录塔位", #jobs))
	return API
end

function API.GetLog()
	local out = {}
	for i, line in ipairs(LOG_LINES) do
		out[i] = line
	end
	return out
end

function API.ClearLog()
	for i = #LOG_LINES, 1, -1 do
		LOG_LINES[i] = nil
	end
	if GUI_REF and GUI_REF.refreshLog then
		GUI_REF.refreshLog()
	end
	return API
end

function API.ShowPanel()
	if panelGui then
		panelGui.Enabled = true
	end
	return API
end

function API.HidePanel()
	if panelGui then
		panelGui.Enabled = false
	end
	return API
end

function API.Clear()
	RECORDED = {}
	return API
end

function API.Save()
	if not (writefile or writefileAsync) then
		log("当前执行器不支持 writefile，无法存盘")
		return API
	end
	pcall(function()
		local data = {}
		for i, r in ipairs(RECORDED) do
			data[i] = { t = r.tower, p = { r.pos.X, r.pos.Y, r.pos.Z } }
		end
		local json = game:GetService("HttpService"):JSONEncode(data)
		local writer = writefile or writefileAsync
		writer(SAVE_KEY, json)
		log(string.format("已保存 %d 个塔位到 %s", #RECORDED, SAVE_KEY))
	end)
	return API
end

function API.Load()
	if not readfile then
		log("当前执行器不支持 readfile，无法读盘")
		return API
	end
	local ok, data = pcall(function()
		return game:GetService("HttpService"):JSONDecode(readfile(SAVE_KEY))
	end)
	if ok and typeof(data) == "table" then
		RECORDED = {}
		for _, j in ipairs(data) do
			local p = j.p
			if typeof(p) == "table" and #p >= 3 and normTower(j.t) then
				addRecorded(normTower(j.t), Vector3.new(p[1], p[2], p[3]))
			end
		end
		API.SetJobs(jobsFromRecorded())
		log(string.format("已读取 %d 个塔位", #RECORDED))
	else
		log("读取失败或文件不存在：" .. tostring(SAVE_KEY))
	end
	return API
end

function API.AddJobs(list)
	for _, j in ipairs(list or {}) do
		if typeof(j) == "table" and normTower(j.tower) then
			table.insert(CONFIG.Jobs, { tower = normTower(j.tower), pos = j.pos, skip = j.skip or false })
		end
	end
	return API
end

API.Version = VERSION

-- 兼容旧式访问：全局 JobMgr
local globalEnv = (getgenv and getgenv()) or _G
globalEnv.JobMgr = API
globalEnv.AutoTower = API
globalEnv.JOBS_SET = API.SetJobs

pcall(function()
	if readfile then
		API.Load()
	end
end)

-- 直接执行：建面板；若 AutoStart 则直接跑默认队列。
-- gethui / CoreGui 不可用（比如普通 Studio / 运行器无权限）时别崩，降级为忽略面板。
local function safeBuildPanel()
	local ok, err = pcall(buildPanel)
	if not ok then
		log("面板创建失败（无 gethui/CoreGui 权限，或非执行器环境）：" .. tostring(err))
	end
end

safeBuildPanel()
if CONFIG.AutoStart and #(CONFIG.Jobs or {}) > 0 then
	API.Run(CONFIG.Jobs, true)
end
log("v" .. VERSION .. " 就绪。点面板“开始”，或 JobMgr.Run({...}) 开始。")
