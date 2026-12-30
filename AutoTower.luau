--[[
  AutoTower.luau -- 指定位置自动放塔（Roblox 执行器脚本）

  适配：Skibidi Toilet Defense / WaveDefense 这类塔防：
    数字键 1..4 选塔，左键点地面建造，建完自动取消选中。
    本脚本用 VirtualInputManager 注入真实按键 + 鼠标点击，不伪造 RemoteEvent。

  === 最简单的用法：在执行器里粘贴本文件，然后改下面这两段 ===

    JOBS = {
        { tower = 1, pos = { -85, 0, 11 } },   -- 加特林
        { tower = 2, pos = { -65, 0, 21 } },   -- 榴弹炮
    }
    AUTO_START = true

  === 或者执行后再调 ===

    JobMgr.Run({ { tower = 1, pos = { -85, 0, 11 } } }, true)   -- 立即开始
    JobMgr.Stop()                                               -- 停止

  任务：{ tower = 1|2|3|4 或 "Gatling"/"Cannon"/"Frost"/"Tesla",
           pos = { x, y, z } }        -- 地面世界坐标
  可选：{ skip = true } 跳过；{ delay = 0.8 } 放完这条后多等一会

  === 可选高级配置（在 JOBS 之前设置） ===
    AUTO_LOOP = true        -- 放完队列后循环重试（补建被拆/失败的）
    AUTO_START = false      -- 是否加载后立刻开始
    AUTO_INTERVAL = 0.55    -- 每次放置间隔（秒）
    AUTO_KEY_WAIT = 0.12    -- 按数字键后等待进入建造模式
    AUTO_CLICK_WAIT = 0.18  -- 点击后等待结算
    AUTO_MAX_FAIL = 3       -- 同一位置失败几次后本轮跳过
    AUTO_R_KEY = false      -- 准备阶段是否按 R 提前开战
    AUTO_USE_BUTTON = true  -- 优先点屏幕上的选塔按钮（手机端），找不到再退回键盘
    AUTO_PANEL = true       -- 是否显示小面板

  === 塔种 ===
    WaveDefense/Config.luau: 1 加特林 Gatling / 2 榴弹炮 Cannon /
                              3 冰霜塔 Frost / 4 电磁塔 Tesla

  === 坐标怎么算（WaveDefense 地图） ===
    世界坐标 = ((col-12)*10, 0, (row-12)*10)，col/row 是 1..23 的格子号。
    可建格 = 地图内、非路径（Config.WAYPOINTS 连线）、非出生平台(10,12)、未占用的格子。

  === 执行器兼容性（忍者注入器 / 其它） ===
    * 脚本只用了各执行器通用的接口：game / task / typeof / getgenv / gethui /
      VirtualInputManager / UserInputService / RaycastParams（都可以缺省或降级）。
    * 忍者注入器（Ninja）这类基于 HTTP 注入的执行器通常走 loadstring / HttpGet /
      粘贴执行，并把标准 Roblox API 暴露成和本地身份 >= 3 一致。
    * 脚本里的 VirtualInputManager 调用包了 pcall：执行器禁用 VIM 时只会打日志
      "按键注入失败（执行器可能禁用了 VirtualInputManager）"，不会崩。
    * 如果粘贴后没反应，先确认执行器支持粘贴/run 本地文件；不行就用
      readfile -> loadstring -> JobMgr.Run 的写法（见 README）。

  === 注意 ===
    * 依赖 VirtualInputManager（执行器 / 本地身份 >= 3）。部分执行器（尤其手机版）禁用它，
      会报 "attempt to call a nil value (method 'SendKeyEvent')" 之类的错。
    * 运行期间脚本会自动移动鼠标并点击，别同时手动操作。
    * 位置被 UI 挡住或不在视野内会提示失败：关掉遮挡面板/把镜头对准地图即可。
    * 金币不足、格子被占、路径上都会失败 —— 这些是服务端拒绝，属正常。
    * 这是自动化工具，多数 Roblox 游戏的服务条款禁止第三方注入；请只在本地、
      私服或你自己的项目里使用。
]]

--[[
  用户配置区：在这里改（默认值）
  也可以在执行本文件之前给全局 JOBS / AUTO_START 赋值，下面的 `local x = X or 默认`
  会优先用你设的值。
]]
-- 示例（按你的地图改坐标）：
-- { tower = 1, pos = { -85, 0, 11 } },   -- 加特林
-- { tower = 1, pos = { -75, 0, 11 } },   -- 加特林
-- { tower = 2, pos = { -65, 0, 21 } },   -- 榴弹炮

local USER_JOBS = JOBS or {
	-- 在这里填你的任务；留空则用面板/JobMgr.Run 时传入的列表
}
local USER_AUTO_START = AUTO_START == true

-- ============================================================
-- 内部常量
-- ============================================================
local VERSION = "1.0"
local TOWER_ALIASES = {
	["1"] = 1, ["2"] = 2, ["3"] = 3, ["4"] = 4,
	Gatling = 1, gatling = 1, ["加特林"] = 1,
	Cannon = 2, cannon = 2, ["榴弹炮"] = 2,
	Frost = 3, frost = 3, ["冰霜塔"] = 3, ["冰霜"] = 3,
	Tesla = 4, tesla = 4, ["电磁塔"] = 4, ["电磁"] = 4,
}

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")

local LocalPlayer = Players.LocalPlayer
local vim = VirtualInputManager
local ui = UserInputService

local CONFIG = {
	Enabled = false,
	Loop = (AUTO_LOOP ~= false),
	Interval = AUTO_INTERVAL or 0.55,
	WaitAfterKey = AUTO_KEY_WAIT or 0.12,
	WaitAfterClick = AUTO_CLICK_WAIT or 0.18,
	MaxAttempts = AUTO_MAX_FAIL or 3,
	UseRKey = AUTO_R_KEY == true,
	RKeyInterval = 5,
	Verbose = true,
	UseButton = (AUTO_USE_BUTTON ~= false),   -- 优先点屏幕上的选塔按钮（手机端）；找不到再退回键盘事件
	Jobs = {},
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

local function log(...)
	if CONFIG.Verbose then
		print("[AutoTower]", ...)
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

-- 触发一个拿得到名字的信号（比如 GuiButton.Activated）。
-- 有的执行器允许直接 :Fire()，有的提供 getconnections 遍历再 Fire。
-- 都不可用时返回 false，让调用方退回鼠标/键盘方案。
local function fireSignal(inst, signalName)
	local sigOk, sig = pcall(function()
		return inst[signalName]
	end)
	if not sigOk or not sig then
		return false
	end
	if type(sig.Fire) == "function" then
		return (pcall(sig.Fire, sig))
	end
	local getConnections = rawget(getfenv and getfenv() or {}, "getconnections") or getconnections
	if type(getConnections) == "function" then
		local ok, conns = pcall(getConnections, sig)
		if ok and type(conns) == "table" then
			local fired = false
			for _, c in ipairs(conns) do
				local fn = c.Fire or (c.Function and function() return c.Function() end)
				if type(fn) == "function" then
					pcall(fn)
					fired = true
				end
			end
			return fired
		end
	end
	return false
end

-- 裸 pcall：防止执行器的 Send*Event 未实现时直接报错中断，
-- 并把失败原因记下来方便排查。
local function vimCall(methodName, ...)
	local fn = vim and vim[methodName]
	if fn == nil then
		return false, "VirtualInputManager 没有 " .. methodName
	end
	local ok, err = pcall(fn, vim, ...)
	if not ok then
		return false, tostring(err)
	end
	return true, nil
end

-- 手机端没有键盘，选塔键改用屏幕上的 UI 按钮：
-- 找到显示该键位/塔名的按钮，报 Activated（按钮在触摸屏上点击时引擎会触发这个信号）。
-- 找不到按钮则返回 nil（调用方再退回到键盘事件）。
local function findTowerButton(towerKey, code)
	local names = {}
	for alias, k in pairs(TOWER_ALIASES) do
		if k == towerKey then
			table.insert(names, alias)
		end
	end
	table.insert(names, tostring(towerKey))
	table.insert(names, tostring(code):gsub("KeyCode%.", ""))

	local guis = {
		(LocalPlayer and LocalPlayer:FindFirstChild("PlayerGui")) or nil,
		game:GetService("StarterGui"),
	}
	for _, gui in ipairs(guis) do
		if gui and gui.GetDescendants then
			for _, obj in ipairs(gui:GetDescendants()) do
				if obj:IsA("GuiButton") then
					local text = tostring(obj.Name) .. " " .. tostring((pcall(function() return obj.Text end) and obj.Text) or "")
					for _, n in ipairs(names) do
						if n ~= "" and string.find(text, n, 1, true) then
							return obj
						end
					end
				end
			end
		end
	end
	return nil
end

local function tapTowerButton(towerKey, code)
	local btn = findTowerButton(towerKey, code)
	if not btn then
		return false, nil
	end
	if not fireSignal(btn, "Activated") then
		return false, "按钮不支持 Activated"
	end
	return true, btn
end

local function sendKey(code)
	local ok, err = vimCall("SendKeyEvent", true, code, false, game)
	if not ok then
		return false, err
	end
	sleep(0.03)
	vimCall("SendKeyEvent", false, code, false, game)
	return true, nil
end

local function mouseMove(x, y)
	vimCall("SendMouseMoveEvent", x, y, game)
	sleep(0.03)
end

local function mouseClick(x, y)
	vimCall("SendMouseMoveEvent", x, y, game)
	sleep(0.04)
	vimCall("SendMouseButtonEvent", x, y, 0, true, game, 1)
	sleep(0.05)
	vimCall("SendMouseButtonEvent", x, y, 0, false, game, 0)
end

-- 放一座塔；返回 ok, err
-- 说明：本脚本能保证的是"输入已按预期注入"；塔是否真的建出来由服务端决定
-- （金币不足 / 格子被占 / 路径上 都会被拒绝），以画面为准。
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

	local target = groundPoint(raw) or raw

	local sp = screenFromWorld(target)
	if not sp then
		return false, string.format("位置不在视野内 (%0.1f, %0.1f, %0.1f)", target.X, target.Y, target.Z)
	end

	local original = ui:GetMouseLocation()
	if not original then
		original = Vector2.new(0, 0)
	end
	mouseMove(sp.X, sp.Y)
	if isGuiHit(sp) then
		mouseMove(original.X, original.Y)
		return false, "目标点被界面遮挡（把镜头移开或关掉面板）"
	end

	-- 1) 选塔：手机端没有键盘 -> 优先点屏幕上的选塔按钮；PC 端或找不到按钮 -> 键盘事件
	local okKey = false
	local errKey = nil
	local viaButton = false
	if CONFIG.UseButton then
		local okBtn, btnErr = tapTowerButton(towerKey, Enum.KeyCode[tostring(towerKey)])
		viaButton = okBtn
		if okBtn then
			okKey = true
		elseif btnErr then
			errKey = btnErr
		end
	end
	if not okKey then
		okKey, errKey = sendKey(Enum.KeyCode[tostring(towerKey)])
	end
	if not okKey then
		mouseMove(original.X, original.Y)
		return false, "选塔失败（执行器可能禁用了 VirtualInputManager，且没有可用的选塔按钮）：" .. tostring(errKey)
	end
	log(tostring(viaButton and "点了选塔按钮" or "按了选塔键"), towerKey)
	sleep(CONFIG.WaitAfterKey)

	-- 2) 左键点地面
	local sp2 = screenFromWorld(target) or sp
	local sp2Gui = isGuiHit(sp2)
	if sp2Gui then
		mouseMove(original.X, original.Y)
		return false, "目标点被界面遮挡（把镜头移开或关掉面板）"
	end
	mouseClick(sp2.X, sp2.Y)
	sleep(CONFIG.WaitAfterClick)

	-- 3) 光标归位
	mouseMove(original.X, original.Y)
	return true, "ok"
end

-- ============================================================
-- 调度
-- ============================================================
local running = false
local runToken = 0
local lastRKey = 0

local function normalizeJobs(list)
	local out = {}
	for _, j in ipairs(list or {}) do
		if typeof(j) == "table" and normTower(j.tower) then
			table.insert(out, {
				tower = normTower(j.tower),
				pos = j.pos,
				skip = j.skip or false,
				delay = j.delay,
			})
		end
	end
	return out
end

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
					idx = CONFIG.Loop and ((idx % #jobs) + 1) or (idx + 1)
					if idx > #jobs and not CONFIG.Loop then
						running = false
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

local API = { Jobs = CONFIG.Jobs }

function API.SetJobs(list)
	CONFIG.Jobs = normalizeJobs(list)
	API.Jobs = CONFIG.Jobs
	return API
end

function API.SetConfig(overrides)
	for k, v in pairs(overrides or {}) do
		CONFIG[k] = v
	end
	return API
end

function API.Run(jobs, autoStart)
	if jobs then
		API.SetJobs(jobs)
	end
	API.Start()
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

function API.AddJobs(list)
	for _, j in ipairs(list or {}) do
		table.insert(CONFIG.Jobs, {
			tower = normTower(j.tower),
			pos = j.pos,
			skip = j.skip or false,
			delay = j.delay,
		})
	end
	return API
end

API.Version = VERSION

-- ============================================================
-- 面板
-- ============================================================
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

	local frame = Instance.new("Frame")
	frame.Name = "Main"
	frame.Size = UDim2.new(0, 260, 0, 150)
	frame.Position = UDim2.new(1, -280, 0, 20)
	frame.BackgroundColor3 = Color3.fromRGB(20, 22, 30)
	frame.BackgroundTransparency = 0.1
	frame.BorderSizePixel = 0
	frame.Parent = gui

	local title = Instance.new("TextLabel")
	title.Size = UDim2.new(1, 0, 0, 30)
	title.BackgroundTransparency = 1
	title.Text = "AutoTower v" .. VERSION
	title.TextColor3 = Color3.fromRGB(90, 200, 255)
	title.Font = Enum.Font.GothamBold
	title.TextSize = 16
	title.Parent = frame

	local function makeButton(text, y, x, color, onClick)
		local b = Instance.new("TextButton")
		b.Size = UDim2.new(0, 110, 0, 34)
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

	makeButton("开始", 40, 12, Color3.fromRGB(40, 140, 90), function()
		API.Start()
		title.Text = "AutoTower v" .. VERSION .. " · 运行中"
	end)

	makeButton("停止", 40, 132, Color3.fromRGB(150, 50, 50), function()
		API.Stop()
		title.Text = "AutoTower v" .. VERSION .. " · 已停止"
	end)

	local loopBtn
	loopBtn = makeButton("循环: " .. (CONFIG.Loop and "开" or "关"), 86, 12, Color3.fromRGB(60, 60, 90), function()
		CONFIG.Loop = not CONFIG.Loop
		loopBtn.Text = "循环: " .. (CONFIG.Loop and "开" or "关")
	end)

	local refreshBtn = makeButton("刷新队列", 86, 132, Color3.fromRGB(60, 60, 90), function() end)

	local info = Instance.new("TextLabel")
	info.Size = UDim2.new(1, -24, 0, 20)
	info.Position = UDim2.new(0, 12, 1, -30)
	info.BackgroundTransparency = 1
	info.Text = string.format("队列 %d 个", #(CONFIG.Jobs or {}))
	info.TextColor3 = Color3.fromRGB(180, 180, 190)
	info.Font = Enum.Font.Gotham
	info.TextSize = 12
	info.TextXAlignment = Enum.TextXAlignment.Left
	info.Parent = frame

	refreshBtn.MouseButton1Click:Connect(function()
		info.Text = string.format("队列 %d 个", #(CONFIG.Jobs or {}))
	end)

	return gui
end

-- ============================================================
-- 启动
-- ============================================================
local globalEnv = (getgenv and getgenv()) or _G
globalEnv.JobMgr = API
globalEnv.AutoTower = API

if USER_JOBS and #USER_JOBS > 0 then
	API.SetJobs(USER_JOBS)
end

local function safeBuildPanel()
	local ok, err = pcall(buildPanel)
	if not ok then
		log("面板创建失败（无 gethui/CoreGui 权限或非执行器环境）：" .. tostring(err))
	end
end

if AUTO_PANEL ~= false then
	safeBuildPanel()
end

if USER_AUTO_START and #(CONFIG.Jobs or {}) > 0 then
	API.Start()
end

log("v" .. VERSION .. " 就绪。JobMgr.Run({...}, true) 开始 / JobMgr.Stop() 停止。")
