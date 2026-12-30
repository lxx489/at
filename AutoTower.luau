--[[
  AutoTower.luau v2 -- 记录/回放"在哪些位置放过什么塔"（Roblox 执行器脚本）

  适配：WaveDefense / 塔防类 —— 数字键 1..4 选塔，左键点地面建造，建完自动取消选中。

  原理：用 VirtualInputManager 注入真实按键 + 鼠标点击，不伪造 RemoteEvent；
        金币、占格、路径等仍由服务端校验。

  === 两种用法 ===

  A) 记录模式（第一次用先记一遍）
     JobMgr.Record()                 -- 开始记录
     ... 手动玩，正常放塔 ...
     JobMgr.StopRecord()             -- 结束记录，自动打印/存下"塔位清单"
     JobMgr.Preview()                -- 可选：在控制台看清单

  B) 回放模式（自动在记录过的位置放同样的塔）
     JobMgr.Replay(true)             -- 用记录下来的清单自动放，true = 立刻开始
     JobMgr.Stop()                   -- 停止

  === 执行器里最短用法（不用先记录，直接写死坐标） ===
     JobMgr.Run({
         { tower = 1, pos = { -85, 0, 11 } },
         { tower = 2, pos = { -65, 0, 21 } },
     }, true)

  === 存盘（执行器支持 writefile 时会自动做） ===
     JobMgr.Save() / JobMgr.Load() / JobMgr.Clear()
     记录文件：AT_jobs_v1.json（可在 AT_SAVE_KEY 改）

  === 坐标怎么算（WaveDefense 地图） ===
     世界坐标 = ((col-12)*10, 0, (row-12)*10)，col/row 是 1..23 的格子号。

  === 注意 ===
     * 记录模式监听 workspace 里新出现的塔模型（名字/属性里带塔种），并扫描现有塔。
     * 依赖 VirtualInputManager（本地身份 >= 3）。手机版执行器禁用它时，日志会提示。
     * 面板右上角有 —（缩小成小按钮）和 ×（停止并隐藏，JobMgr.ShowPanel() 可再显示）。
    * 自动点击会抢鼠标/键盘，运行期间别同时手动操作。
     * 自动化工具，多数 Roblox 游戏条款禁止第三方注入；请只在本地/私服/自己的项目测试。
]]

pcall(function()
	if getgenv and getgenv().AutoTowerInstance then
		pcall(function()
			getgenv().AutoTowerInstance.Stop()
			getgenv().AutoTowerInstance.Destroy()
		end)
		getgenv().AutoTowerInstance = nil
	end
end)

-- ============================================================
-- 用户配置区
-- ============================================================
local USER_JOBS = JOBS or {
	-- 示例（按你的地图改坐标）：
	-- { tower = 1, pos = { -85, 0, 11 } },
	-- { tower = 2, pos = { -65, 0, 21 } },
}
local USER_AUTO_START = AUTO_START == true

-- ============================================================
-- 内部常量
-- ============================================================
local VERSION = "2.0"
local KEYCODES = { [1] = Enum.KeyCode.One, [2] = Enum.KeyCode.Two, [3] = Enum.KeyCode.Three, [4] = Enum.KeyCode.Four }
local CELL = 10
local SAVE_KEY = AT_SAVE_KEY or "AT_jobs_v1.json"

local TOWER_ALIASES = {
	["1"] = 1, ["2"] = 2, ["3"] = 3, ["4"] = 4,
	Gatling = 1, gatling = 1, ["加特林"] = 1,
	Cannon = 2, cannon = 2, ["榴弹炮"] = 2,
	Frost = 3, frost = 3, ["冰霜塔"] = 3, ["冰霜"] = 3,
	Tesla = 4, tesla = 4, ["电磁塔"] = 4, ["电磁"] = 4,
}

local TOWER_HINTS = {
	{ word = "Gatling", id = 1 }, { word = "gatling", id = 1 }, { word = "加特林", id = 1 },
	{ word = "Cannon", id = 2 }, { word = "cannon", id = 2 }, { word = "榴弹炮", id = 2 },
	{ word = "Frost", id = 3 }, { word = "frost", id = 3 }, { word = "冰霜", id = 3 },
	{ word = "Tesla", id = 4 }, { word = "tesla", id = 4 }, { word = "电磁", id = 4 },
}

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")

local LocalPlayer = Players.LocalPlayer
local vim = VirtualInputManager
local ui = UserInputService

local LOG_MAX = 8          -- 面板日志区保留最近几条
local LOG_LINES = {}       -- 最近的日志（也供 JobMgr.GetLog() 读取）
local GUI_REF = nil        -- 由 buildPanel 填充：{ gui, setMinimized, refreshLog }

local CONFIG = {
	Enabled = false,
	Loop = (AUTO_LOOP ~= false),
	Interval = AUTO_INTERVAL or 0.55,
	WaitAfterKey = AUTO_KEY_WAIT or 0.12,
	WaitAfterClick = AUTO_CLICK_WAIT or 0.18,
	MaxAttempts = AUTO_MAX_FAIL or 3,
	UseRKey = AUTO_R_KEY == true,
	RKeyInterval = 5,
	UseButton = (AUTO_USE_BUTTON ~= false),
	Verbose = true,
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
	local parts = {}
	for i = 1, select("#", ...) do
		parts[i] = tostring(select(i, ...))
	end
	local msg = table.concat(parts, " ")
	if CONFIG.Verbose then
		print("[AutoTower]", msg)
	end
	-- 存到最近日志（面板日志区用）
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

local function snapCell(p)
	return Vector3.new(
		math.floor(p.X / CELL + 0.5) * CELL,
		p.Y,
		math.floor(p.Z / CELL + 0.5) * CELL
	)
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

-- ============================ 输入注入 ============================
local function fireSignal(inst, signalName)
	local sigOk, sig = pcall(function() return inst[signalName] end)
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

-- 某屏幕坐标是不是落在某个"选塔按钮"上（用于判断手动操作是不是在选塔）
local function isTowerButtonAt(x, y)
	local guis = {
		(LocalPlayer and LocalPlayer:FindFirstChild("PlayerGui")) or nil,
		game:GetService("StarterGui"),
	}
	for _, gui in ipairs(guis) do
		if gui and gui.GetGuiObjectsAtPosition then
			local ok, objs = pcall(function() return gui:GetGuiObjectsAtPosition(x, y) end)
			if ok and objs then
				for _, obj in ipairs(objs) do
					local isBtn = false
					pcall(function() isBtn = obj:IsA("GuiButton") end)
					if isBtn then
						local text = tostring(obj.Name)
						pcall(function() text = text .. " " .. tostring(obj.Text) end)
						for alias in pairs(TOWER_ALIASES) do
							if string.find(text, alias, 1, true) then
								return true
							end
						end
					end
				end
			end
		end
	end
	return false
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

-- 屏幕坐标 → 世界坐标（射线到地面/塔），用来判断"我刚点的这儿是什么模型"
local function raycastAt(x, y)
	local cam = workspace.CurrentCamera
	if not cam then
		return nil
	end
	local unitRay = cam:ScreenPointToRay(x, y)
	if not unitRay then
		return nil
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = {}
	local ok, hit = pcall(function()
		return workspace:Raycast(unitRay.Origin, unitRay.Direction * 500, params)
	end)
	if ok then
		return hit
	end
	return nil
end

-- 找出点击点附近、可能是"塔"的模型（不含带 Humanoid 的敌人）
local function nearTowerModelsAt(sp)
	local hit = raycastAt(sp.X, sp.Y)
	if not hit then
		return nil
	end
	local hitPart = hit.Instance
	local baseModel = hitPart:IsA("Model") and hitPart or hitPart:FindFirstAncestorOfClass("Model")
	local pos = hit.Position
	local candidates = {}
	if baseModel then
		table.insert(candidates, baseModel)
	end
	-- 也把点击点附近（略上方）的模型收进来：塔通常就是这个模型
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = {}
	local up = workspace:Raycast(pos + Vector3.new(0, 30, 0), Vector3.new(0, -30, 0), params)
	if up and up.Instance then
		local m2 = up.Instance:IsA("Model") and up.Instance or up.Instance:FindFirstAncestorOfClass("Model")
		if m2 and m2 ~= baseModel then
			table.insert(candidates, m2)
		end
	end
	return candidates
end

-- ============================ 记录 / 回放 ============================
local RECORDED = {}
local recording = false
local recordConns = {}
local placedSeen = {}
local lastTowerKey = nil -- 最近一次"选塔"用的塔种（按键/按钮），兜底识别用
local recordSnap = nil    -- 记录开始时的 workspace 模型快照

-- 调试记录最后一次失败的原因，面板日志里能看到
local lastRecordDebug = ""

local function addRecorded(tower, pos)
	if not tower or not pos then
		return false
	end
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

-- 某个 Model 底下所有的 BasePart（用来找一个合理的落点）
local function allBaseParts(m)
	local out = {}
	for _, d in ipairs(m:GetDescendants()) do
		if d:IsA("BasePart") then
			table.insert(out, d)
		end
	end
	return out
end

-- 找锚点：优先 PrimaryPart，否则取第一个 BasePart
local function anchorPartOf(m)
	if not m then
		return nil
	end
	local p = m.PrimaryPart
	if p then
		return p
	end
	local parts = allBaseParts(m)
	return parts[1]
end

-- 这个模型过一小会儿会不会自己动（移动的小怪/敌人）
local function isMoving(m, anchor)
	if not anchor then
		return false
	end
	local p0 = anchor.Position
	task.wait(0.8)
	if not m.Parent then
		return true
	end
	local anchor2 = anchorPartOf(m)
	if not anchor2 then
		return true
	end
	return (anchor2.Position - p0).Magnitude > 1.5
end

-- 启发式：这个 Model 看起来像不像一座塔。
-- 游戏里的塔模型未必叫 Gatling/Cannon，所以按"靠近地面 + 形状"来判断。
local function looksLikeTower(m)
	if not m or placedSeen[m] then
		return false
	end
	local parts = allBaseParts(m)
	if #parts == 0 then
		return false
	end
	local minY, maxY = math.huge, -math.huge
	local sumX, sumZ, n = 0, 0, 0
	for _, p in ipairs(parts) do
		local q = p.Position
		if q.Y < minY then minY = q.Y end
		if q.Y > maxY then maxY = q.Y end
		sumX = sumX + q.X
		sumZ = sumZ + q.Z
		n = n + 1
	end
	local cx, cz = sumX / n, sumZ / n
	-- 太高的东西不是塔（树、灯柱、建筑）
	if (maxY - minY) > 30 then
		return false
	end
	-- 必须是落在地面上的：从中心往下打一条射线，能打到地面就说明这是个"立在地上"的东西
	local ground = groundPoint(Vector3.new(cx, minY, cz))
	if not ground then
		return false
	end
	if math.abs(ground.Y - minY) > 6 then
		return false
	end
	-- Humanoid = 敌人/NPC，不是塔
	if m:FindFirstChildWhichIsA("Humanoid") then
		return false
	end
	return true
end

local function registerTowerModel(m, tid)
	if not m or placedSeen[m] then
		return
	end
	local base = anchorPartOf(m)
	if not base then
		return
	end
	placedSeen[m] = true
	local finalTid = tid or towerFromModel(m) or 1
	if addRecorded(finalTid, base.Position) then
		log(string.format("记录到 tower=%d @ (%0.1f, %0.1f, %0.1f) [%s]",
			finalTid, base.Position.X, base.Position.Y, base.Position.Z, tostring(m.Name)))
		if not tid then
			log(string.format("  ↑ 没认出塔种，默认记成 %d 号（模型名不在识别表里）", finalTid))
		end
	end
end

-- ============================================================
-- 手动抓取（"只记玩家自己放的塔"）
-- ============================================================
local manualActivateAt = 0
-- 手动窗口：按选塔键/点选塔按钮后这么久内出现的新模型才算"我放的塔"
-- （真正比较时把阈值按 os.clock 差值写成 200，见 isMyJustPlacedTower）
local MANUAL_WINDOW = 200

-- 最近一次"点场景"的位置与时间：放塔后点地面，用来判断"刚点的这里有没有塔"
local lastClickAt = nil
local lastClickTime = 0

local function markManualActivate()
	manualActivateAt = os.clock()
end

-- 这个模型能不能算"我放的塔"：
--   1. 必须是你刚按过选塔键/点过选塔按钮之后（窗口内）才加入的
--   2. 不能是别人的塔：找不到塔主信息的一律不算
--   3. 不能是怪：带 Humanoid 的、会动的都不算
local function belongsToMe(m, owner)
	if owner ~= nil then
		if owner == LocalPlayer or owner == LocalPlayer.UserId then
			return true
		end
		local myUserId = tostring(LocalPlayer.UserId)
		if tostring(owner) == myUserId then
			return true
		end
		return false -- 明确是别人的
	end
	-- 没找到塔主信息：仍是"刚操作窗口 + 落地 + 不会动"的模型 → 当作是自己放的
	-- （很多游戏不会给塔模型写 Owner 属性）
	return true
end

local function ownerInfoOf(m)
	if not m then
		return nil
	end
	for _, attr in ipairs({ "OwnerId", "OwnerUserId", "Owner", "PlayerId", "UserId", "Creator" }) do
		local ok, v = pcall(function() return m:GetAttribute(attr) end)
		if ok and v ~= nil then
			return v
		end
	end
	return nil
end

-- 判断某个 Model 是不是"我自己刚放的塔"（手动窗口 + 归属 + 稳定）
local function windowSecNow()
	-- os.clock 在真实执行器里是秒；某些 mock 会更大。统一换算成秒。
	return MANUAL_WINDOW
end

local function isMyJustPlacedTower(m, ctxTowerKey)
	local windowSec = windowSecNow()
	if not m or placedSeen[m] then
		return false, "seen"
	end
	-- 怪先排除
	if m:FindFirstChildWhichIsA("Humanoid") then
		return false, "humanoid"
	end
	local owner = ownerInfoOf(m)
	if owner ~= nil and not belongsToMe(m, owner) then
		return false, "别人放的(owner=" .. tostring(owner) .. ")"
	end
	-- 不管有没有 owner，都要求"手动操作窗口内"（只有你刚按过选塔键/点过选塔按钮后才算）
	local dt = os.clock() - manualActivateAt
	if manualActivateAt > 0 and dt <= 200 then
		return true, "ok"
	end
	return false, "不在手动窗口"
end

local function tryRecordModel(m, ctxTowerKey)
	local ok, why = isMyJustPlacedTower(m, ctxTowerKey)
	if not ok then
		return false, why
	end
	local base = anchorPartOf(m)
	if not base then
		return false, "no part"
	end
	if not looksLikeTower(m) then
		return false, "looksLikeTower=false"
	end
	if isMoving(m, base) then
		return false, "会动(怪)"
	end
	registerTowerModel(m, ctxTowerKey or lastTowerKey or 1)
	return true, "recorded"
end

-- 按数字键（或点选塔按钮）时，除了选塔本身，还要让脚本知道你在放塔
local function bindRecordInputs()
	-- 键盘：1..4 选塔
	local kc
	kc = ui.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.Keyboard then
			local k = input.KeyCode
			if k == Enum.KeyCode.One or k == Enum.KeyCode.Two
				or k == Enum.KeyCode.Three or k == Enum.KeyCode.Four then
				lastTowerKey = (k == Enum.KeyCode.One and 1)
					or (k == Enum.KeyCode.Two and 2)
					or (k == Enum.KeyCode.Three and 3)
					or 4
				markManualActivate()
			end
		end
	end)
	table.insert(recordConns, kc)

	-- 触摸/鼠标点击：点在"选塔按钮"上 → 进入手动窗口；
	-- 点在场景上 → 记下"点击位置"，等塔出现后拿它来对位置
	local tc
	tc = ui.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1
			or input.UserInputType == Enum.UserInputType.Touch then
			local sp = ui:GetMouseLocation()
			if sp then
				if isTowerButtonAt(sp.X, sp.Y) then
					markManualActivate()
				else
					-- 记下点击位置（可以是塔位）；如果 soon 有模型出现在这附近就认它是塔
					lastClickAt = sp
					lastClickTime = os.clock()
					-- 也尝试立刻从点击点识别已有的塔模型（有些游戏是复用场景模型）
					local okc, cands = pcall(function()
						return nearTowerModelsAt(sp)
					end)
					if okc and cands then
						for _, m in ipairs(cands) do
							if not placedSeen[m] and not m:FindFirstChildWhichIsA("Humanoid") then
								-- 只认"看起来像塔"或名字带塔种的
								if towerFromModel(m) ~= nil or looksLikeTower(m) then
									registerTowerModel(m, lastTowerKey or towerFromModel(m) or 1)
								end
							end
						end
					end
				end
			end
		end
	end)
	table.insert(recordConns, tc)
end

local function startRecord()
	if recording then
		return
	end
	recording = true
	manualActivateAt = 0
	bindRecordInputs()

	-- 新出现的模型 → 只在你刚操作过的窗口内尝试记录；窗口外直接跳过（不打印，避免刷屏）
	local conn = workspace.DescendantAdded:Connect(function(inst)
		if not recording then
			return
		end
		local m = inst:IsA("Model") and inst or inst:FindFirstAncestorOfClass("Model")
		if not m or placedSeen[m] then
			return
		end
		-- 窗口外的新模型根本不看（敌人/场景物不会进这里）
		if manualActivateAt == 0 or os.clock() - manualActivateAt > windowSecNow() then
			return
		end
		task.wait(0.15)
		if not m.Parent then
			return
		end
		local ok, why = tryRecordModel(m, lastTowerKey)
		if ok then
			-- 记录成功由 registerTowerModel 打日志
		elseif why ~= "seen" then
			log(string.format("候选 %s 忽略：%s", tostring(m.Name), tostring(why)))
		end
	end)
	table.insert(recordConns, conn)

	log("开始记录：放塔时按数字键/选塔按钮，放完调 JobMgr.StopRecord()")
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
			-- 只保存位置（x, z）；y 不用存，回放时脚本会自己找地面；塔种不存，回放统一按 x 门
			local data = {}
			for i, r in ipairs(RECORDED) do
				data[i] = { x = r.pos.X, z = r.pos.Z }
			end
			local json = game:GetService("HttpService"):JSONEncode(data)
			local f = writefile or writefileAsync
			f(SAVE_KEY, json)
			log("已保存 " .. #RECORDED .. " 个位置到 " .. SAVE_KEY)
		end)
	end
end

-- ============================ 放一座塔 ============================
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

	local original = ui:GetMouseLocation() or Vector2.new(0, 0)
	mouseMove(sp.X, sp.Y)
	if isGuiHit(sp) then
		mouseMove(original.X, original.Y)
		return false, "目标点被界面遮挡（把镜头移开或关掉面板）"
	end

	local okKey = false
	local errKey = nil
	if CONFIG.UseButton then
		local okBtn, btnErr = tapTowerButton(towerKey, KEYCODES[towerKey])
		if okBtn then
			okKey = true
			lastTowerKey = towerKey
		elseif btnErr then
			errKey = btnErr
		end
	end
	if not okKey then
		okKey, errKey = sendKey(KEYCODES[towerKey])
		if okKey then
			lastTowerKey = towerKey
		end
	end
	if not okKey then
		mouseMove(original.X, original.Y)
		return false, "选塔失败（执行器可能禁用了 VirtualInputManager，且没有可用的选塔按钮）：" .. tostring(errKey)
	end
	sleep(CONFIG.WaitAfterKey)

	local sp2 = screenFromWorld(target) or sp
	if isGuiHit(sp2) then
		mouseMove(original.X, original.Y)
		return false, "目标点被界面遮挡（把镜头移开或关掉面板）"
	end
	mouseClick(sp2.X, sp2.Y)
	sleep(CONFIG.WaitAfterClick)

	-- 如果是"记录 + 放塔"同时进行：把这次放置的位置也记下来（从点击点反查模型）
	if recording then
		lastClickAt = sp2
		lastClickTime = os.clock()
		local cands = nearTowerModelsAt(sp2)
		if cands then
			for _, m in ipairs(cands) do
				if not placedSeen[m] and not m:FindFirstChildWhichIsA("Humanoid") then
					if towerFromModel(m) ~= nil or looksLikeTower(m) then
						registerTowerModel(m, towerKey)
					end
				end
			end
		end
	end

	mouseMove(original.X, original.Y)
	return true, "ok"
end

-- ============================ 调度 ============================
local running = false
local runToken = 0
local lastRKey = 0

local function normalizeJobs(list)
	local out = {}
	for _, j in ipairs(list or {}) do
		if typeof(j) == "table" and normTower(j.tower) then
			local p = j.pos
			if typeof(p) == "table" and #p >= 3 then
				table.insert(out, { tower = normTower(j.tower), pos = { p[1], p[2], p[3] }, skip = j.skip or false })
			elseif typeof(p) == "Vector3" then
				table.insert(out, { tower = normTower(j.tower), pos = { p.X, p.Y, p.Z }, skip = j.skip or false })
			end
		end
	end
	return out
end

local function jobsFromRecorded()
	local out = {}
	for _, r in ipairs(RECORDED) do
		table.insert(out, { tower = r.tower, pos = { r.pos.X, r.pos.Y, r.pos.Z } })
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
		local p = j.pos
		if typeof(j) == "table" and normTower(j.tower) and typeof(p) == "table" and #p >= 3 then
			table.insert(CONFIG.Jobs, { tower = normTower(j.tower), pos = { p[1], p[2], p[3] }, skip = j.skip or false })
		end
	end
	return API
end

-- 面板显示/隐藏（右上角关闭按钮或手动调用）
function API.GetLog()
	local out = {}
	for i, line in ipairs(LOG_LINES) do
		out[i] = line
	end
	return out
end

-- 记录排查：把 workspace 里"像塔"的 Model 打一遍（名字/零件数/位置）
function API.Scan()
	log("=== Scan: 像塔的 Model ===")
	local n = 0
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("Model") then
			local name = tostring(d.Name)
			local hit = string.find(name, "Tower") or string.find(name, "tower")
				or string.find(name, "Gatling") or string.find(name, "Cannon")
				or string.find(name, "Frost") or string.find(name, "Tesla")
			if not hit then
				local ok, attrs = pcall(function() return d:GetAttributes() end)
				if ok and typeof(attrs) == "table" then
					for k in pairs(attrs) do
						if string.find(tostring(k), "Tower") or string.find(tostring(k), "tower") then
							hit = true
							break
						end
					end
				end
			end
			if hit then
				n = n + 1
				if n <= 20 then
					local base = anchorPartOf(d)
					local parts = allBaseParts(d)
					log(string.format("  [%s] parts=%d pos=%s parent=%s",
						name, #parts, tostring(base and base.Position), tostring(d.Parent and d.Parent.Name)))
				end
			end
		end
	end
	log("Scan 命中 = " .. n)
	return API
end

-- 记录排查：看看"最近 30 秒内新出现的模型"（哪怕名字不像塔）
local function snapshotModels()
	local ids = {}
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("Model") then
			ids[d] = true
		end
	end
	return ids
end

local function modelsAddedSince(snap)
	local out = {}
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("Model") and not snap[d] then
			table.insert(out, d)
		end
	end
	return out
end

function API.RecentModels()
	log("=== Scan: 最近出现的模型 ===")
	if not recordSnap then
		recordSnap = snapshotModels()
		log("建立快照，稍后再调用 JobMgr.RecentModels() 看新模型")
		return API
	end
	local newOnes = modelsAddedSince(recordSnap)
	recordSnap = snapshotModels()
	for i = 1, math.min(#newOnes, 20) do
		local m = newOnes[i]
		local base = anchorPartOf(m)
		log(string.format("  new[%d] %s parts=%d pos=%s parent=%s looksLikeTower=%s tid=%s",
			i, tostring(m.Name), #allBaseParts(m), tostring(base and base.Position),
			tostring(m.Parent and m.Parent.Name), tostring(looksLikeTower(m)),
			tostring(towerFromModel(m))))
	end
	log("新模型数 = " .. #newOnes)
	return API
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
	if GUI_REF and GUI_REF.gui then
		GUI_REF.gui.Enabled = true
	end
	return API
end

function API.HidePanel()
	if GUI_REF and GUI_REF.gui then
		GUI_REF.gui.Enabled = false
	end
	return API
end

-- ---------- 记录 / 回放相关 API ----------
-- 扫描新出现的模型：先用名字/属性，再兜底（要有按钮选塔上下文 + 落在地面 + 不会动）
local function scanNewModels()
	if not recordSnap then
		return
	end
	local newModels = modelsAddedSince(recordSnap)
	recordSnap = snapshotModels()
	if #newModels == 0 then
		return
	end
	local inWindow = manualActivateAt > 0 and (os.clock() - manualActivateAt) <= windowSecNow()
	-- 窗口外：刷怪/场景物直接丢弃，不打日志
	if not inWindow then
		return
	end
	for _, m in ipairs(newModels) do
		if placedSeen[m] then
			continue
		end
		if not m.Parent then
			continue
		end
		local ok, why = tryRecordModel(m, lastTowerKey)
		if not ok and why ~= "seen" and why ~= "humanoid" then
			-- 只打有意义的失败（不是怪的一律跳过）
			log(string.format("候选 %s 忽略：%s", tostring(m.Name), tostring(why)))
		end
	end
end

function API.Record()
	RECORDED = {}
	placedSeen = {}
	manualActivateAt = 0
	recordSnap = snapshotModels() -- 记录开始时的模型快照
	startRecord()
	-- 兜底轮询：每 0.3 秒扫一遍"新冒出来、还在地上、不会动"的模型
	task.spawn(function()
		while recording do
			task.wait(0.3)
			scanNewModels()
		end
	end)
	log("提示：如果自动记录不到，放好塔后执行 JobMgr.RecordHere() 直接扫描记录")
	return API
end

function API.StopRecord()
	stopRecord()
	return API
end

-- 扫描 workspace 里的"像塔的 Model"细节（调试用，不依赖任何事件）
function API.ScanAll()
	local n = 0
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("Model") then
			local base = anchorPartOf(d)
			if base then
				local parts = allBaseParts(d)
				local tid = towerFromModel(d)
				local looks = false
				if not tid then
					local ok, res = pcall(looksLikeTower, d)
					looks = ok and res or false
				end
				if tid or looks then
					n = n + 1
					if n <= 25 then
						log(string.format("候选[%d] %s parts=%d pos=%s tid=%s looks=%s parent=%s",
							n, tostring(d.Name), #parts, tostring(base.Position),
							tostring(tid), tostring(looks),
							tostring(d.Parent and d.Parent.Name)))
					end
				end
			end
		end
	end
	log("ScanAll 命中 = " .. n)
	return API
end

-- 确定性记录：把"当前工作区里像塔的模型"直接记下来（放完塔后手动调用）
function API.RecordHere()
	local added = 0
	for _, t in ipairs(scanTowerModels()) do
		placedSeen[t.model] = true
		if addRecorded(t.tower, t.pos) then
			added = added + 1
			log(string.format("记录到 tower=%d @ (%0.1f, %0.1f, %0.1f) [%s]",
				t.tower, t.pos.X, t.pos.Y, t.pos.Z, tostring(t.model.Name)))
		end
	end
	-- 再看"看似是塔但不带塔种信息"的模型
	for _, d in ipairs(workspace:GetDescendants()) do
		if d:IsA("Model") and not placedSeen[d] and anchorPartOf(d) then
			local ok, isTower = pcall(looksLikeTower, d)
			if ok and isTower then
				local base = anchorPartOf(d)
				placedSeen[d] = true
				if addRecorded(towerFromModel(d) or lastTowerKey or 1, base.Position) then
					added = added + 1
					log(string.format("记录到（兜底）tower=1 @ (%0.1f, %0.1f, %0.1f) [%s]",
						base.Position.X, base.Position.Y, base.Position.Z, tostring(d.Name)))
				end
			end
		end
	end
	log(string.format("RecordHere 完成，本次新增 %d 个，累计 %d 个", added, #RECORDED))
	return API
end

-- 记录某个世界坐标（手动提供位置，或来自点击地面）
function API.RecordAt(x, z, tower)
	if typeof(x) ~= "number" or typeof(z) ~= "number" then
		log("RecordAt 需要数字坐标：JobMgr.RecordAt(x, z [, tower])")
		return API
	end
	local pos
	local hit = nil
	pcall(function()
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Include
		local map = workspace:FindFirstChild("Map")
		params.FilterDescendantsInstances = map and { map } or workspace:GetChildren()
		hit = workspace:Raycast(Vector3.new(x, 50, z), Vector3.new(0, -100, 0), params)
	end)
	pos = hit and hit.Position or Vector3.new(x, 0, z)
	if addRecorded(tower or lastTowerKey or 1, pos) then
		log(string.format("记录到（手动坐标）@ (%0.1f, %0.1f, %0.1f)", pos.X, pos.Y, pos.Z))
	else
		log("该位置已记录，跳过")
	end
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
		log("还没有记录：先放好塔，再执行 JobMgr.RecordHere() 扫描记录，然后 JobMgr.Replay(true)")
		return API
	end
	API.SetJobs(jobs)
	if autoStart ~= false then
		API.Start()
	end
	log(string.format("回放 %d 个记录塔位", #jobs))
	return API
end

function API.Clear()
	RECORDED = {}
	log("记录已清空")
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
			data[i] = { x = r.pos.X, z = r.pos.Z } -- 只存位置
		end
		local json = game:GetService("HttpService"):JSONEncode(data)
		local f = writefile or writefileAsync
		f(SAVE_KEY, json)
		log(string.format("已保存 %d 个位置到 %s", #RECORDED, SAVE_KEY))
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
			-- 新格式 { x, z }；老格式 { t, p = {x,y,z} }
			if typeof(j) == "table" then
				if typeof(j.x) == "number" and typeof(j.z) == "number" then
					addRecorded(1, Vector3.new(j.x, 0, j.z))
				elseif typeof(j.p) == "table" and #j.p >= 3 then
					addRecorded(normTower(j.t) or 1, Vector3.new(j.p[1], j.p[2], j.p[3]))
				end
			end
		end
		API.SetJobs(jobsFromRecorded())
		log(string.format("已读取 %d 个位置", #RECORDED))
	else
		log("读取失败或文件不存在：" .. tostring(SAVE_KEY))
	end
	return API
end

function API.Preview()
	print(string.format("[AutoTower] 已记录 %d 个塔位：", #RECORDED))
	for i, r in ipairs(RECORDED) do
		print(string.format("  #%d tower=%d pos={%g, %g, %g}", i, r.tower, r.pos.X, r.pos.Y, r.pos.Z))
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
	frame.Size = UDim2.new(0, 280, 0, 270)
	frame.Position = UDim2.new(1, -300, 0, 8)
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

	-- 日志区（放在面板下方，跟着缩小/关闭一起走）
	local logBox = Instance.new("TextBox")
	logBox.Name = "Log"
	logBox.Size = UDim2.new(0, 262, 0, 96)
	logBox.Position = UDim2.new(0, 10, 1, -100)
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
		-- 从上往下排，旧的在上面；保留最近 LOG_MAX 条
		local lines = {}
		for i = 1, #LOG_LINES do
			lines[i] = tostring(LOG_LINES[i])
		end
		logBox.Text = table.concat(lines, "\n")
	end

	-- 右上角：缩小（收起成小按钮）/ 关闭（停止并隐藏面板）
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

	-- 缩成小圆钮（点一下再展开）
	local restoreBtn = Instance.new("TextButton")
	restoreBtn.Name = "Restore"
	restoreBtn.Size = UDim2.new(0, 64, 0, 28)
	restoreBtn.Position = UDim2.new(1, -84, 0, 6)
	restoreBtn.BackgroundColor3 = Color3.fromRGB(40, 60, 100)
	restoreBtn.BackgroundTransparency = 0.1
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
		-- 关闭 = 停止自动放塔/记录 + 隐藏面板（不销毁，随时可再显示）
		API.Stop()
		API.StopRecord()
		gui.Enabled = false
		log("面板已关闭（执行 JobMgr.ShowPanel() 可重新显示）")
	end)

	-- 记下这个 gui，供 JobMgr.ShowPanel / HidePanel 使用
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

	makeButton("停止", 40, 146, Color3.fromRGB(150, 50, 50), function()
		API.Stop()
		API.StopRecord()
		title.Text = "AutoTower v" .. VERSION .. " · 已停止"
	end)

	local recBtn = makeButton("开始记录", 86, 12, Color3.fromRGB(60, 60, 160), function()
		if not recording then
			API.Record()
			recBtn.Text = "停止记录"
			title.Text = "AutoTower v" .. VERSION .. " · 记录中"
		else
			API.StopRecord()
			recBtn.Text = "开始记录"
			title.Text = "AutoTower v" .. VERSION .. " · 已记录 " .. #RECORDED .. " 个"
		end
	end)

	makeButton("回放记录", 86, 146, Color3.fromRGB(120, 90, 40), function()
		API.Replay(true)
	end)

	local info = Instance.new("TextLabel")
	info.Size = UDim2.new(1, -24, 0, 20)
	info.Position = UDim2.new(0, 12, 0, 182)
	info.BackgroundTransparency = 1
	info.Text = string.format("队列 %d 个 · 记录 %d 个", #(CONFIG.Jobs or {}), #RECORDED)
	info.TextColor3 = Color3.fromRGB(180, 180, 190)
	info.Font = Enum.Font.Gotham
	info.TextSize = 12
	info.TextXAlignment = Enum.TextXAlignment.Left
	info.Parent = frame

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

-- 不再一打开就自动读盘：上次保存的旧记录会让人误以为"没放塔却读了 12 个位置"。
-- 要读旧记录时手动执行 JobMgr.Load()。
-- （想自动读盘就设 AUTO_LOAD_RECORD = true）
if AUTO_LOAD_RECORD then
	pcall(function()
		if readfile then
			API.Load()
		end
	end)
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

log("v" .. VERSION .. " 就绪。记录: JobMgr.Record() -> 手动放塔 -> JobMgr.StopRecord() -> JobMgr.Replay(true)")
