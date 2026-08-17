--开源 
--欢迎skid
local libraryUrls = {
    "https://github.com/dawid-scripts/Fluent/releases/latest/download/main.lua",
    "https://raw.githubusercontent.com/dawid-scripts/Fluent/master/Addons/SaveManager.lua",
    "https://raw.githubusercontent.com/dawid-scripts/Fluent/master/Addons/InterfaceManager.lua",
}
local libraryChunks, libraryErrors, libraryLoaded = {}, {}, 0
for index, url in ipairs(libraryUrls) do
    task.spawn(function()
        for attempt = 1, 4 do
            local ok, source = pcall(game.HttpGet, game, url)
            if ok and type(source) == "string" and #source > 100 then
                local chunk, compileError = loadstring(source)
                if chunk then
                    libraryChunks[index] = chunk
                    break
                end
                libraryErrors[index] = "truncated/invalid source: " .. tostring(compileError)
            else
                libraryErrors[index] = tostring(source)
            end
            task.wait(attempt * 0.5)
        end
        libraryLoaded = libraryLoaded + 1
    end)
end
while libraryLoaded < #libraryUrls do task.wait() end
for index = 1, #libraryUrls do
    if not libraryChunks[index] then
        error("library download failed [" .. index .. "]: " .. tostring(libraryErrors[index]))
    end
end
local Fluent = libraryChunks[1]()
local SaveManager = libraryChunks[2]()
local InterfaceManager = libraryChunks[3]()

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local PathfindingService = game:GetService("PathfindingService")
local GuiService = game:GetService("GuiService")
local VIM = game:GetService("VirtualInputManager")
local VirtualUser = game:GetService("VirtualUser")
local UserInputService = game:GetService("UserInputService")



local FishingPackets = require(ReplicatedStorage.Packets.Fishing)

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")
local MainInterface = playerGui:WaitForChild("MainInterface")
local _miChildren = MainInterface:GetChildren()
local biomeLabel = _miChildren[8] and _miChildren[8]:FindFirstChild("TextLabel")

local lastClick = 0
local rewardHandled = false
local autoFishEnabled = false
local antiAfkConnection = nil
local antiAfkRunId = 0
local heartbeatConn = nil
local childAddedConn = nil
local positionConn = nil
local childAddedTarget = nil
local positionTarget = nil
local isBusy = false
local minigameActive = false
local fishFinishRequested = false
local minigameHookInstalled = false
local hookedGreenZone = nil
local mouseReady = false
local lastFishProgress = 0
local lastRecoveryCheck = 0
local RECOVERY_INTERVAL = 5
local STALL_TIMEOUT = 20

local webhookUrl = ""
local webhookEnabled = false
local webhookFishEnabled = false
local webhookWaterEnabled = false
local webhookMerchantEnabled = false
webhookMemoryEnabled = false
webhookQueue = {}
webhookWorkerRunning = false
webhookLastFishAt = 0
webhookLastBiome = ""
webhookLastMerchant = {}
webhookWaterThread = nil
webhookMerchantConn = nil
local biomeConn = nil
local merchantRunning = false



local remotePhase = nil
local learnedCalls = { fish = {}, sell = {} }
local oldNamecall
local diagnosticCapture = false
local useLegacyFishingHooks = false
local diagnosticSeen = {}
local runtimeCandidatesDumped = false
local catchHookInstalled = false
local catchHookCalls = 0

local function installCatchHook()
    if catchHookInstalled or not getgc or not hookfunction or not debug or not debug.getinfo or not newcclosure then return false end
    local found = 0
    for _, fn in ipairs(getgc(true)) do
        if type(fn) == "function" then
            local ok, info = pcall(debug.getinfo, fn, "n")
            if ok and info and info.name == "catch" then
                local original
                original = hookfunction(fn, newcclosure(function(...)
                    local result = table.pack(original(...))
                    catchHookCalls = catchHookCalls + 1
                    if catchHookCalls <= 5 then
                        warn("[AutoFish][CATCH] invoked returns=" .. tostring(result.n)
                            .. " first=" .. (result.n > 0 and typeof(result[1]) or "nil"))
                    end
                    if result.n > 0 and type(result[1]) == "boolean" then
                        result[1] = true
                    end
                    return table.unpack(result, 1, result.n)
                end))
                found = found + 1
            end
        end
    end
    if found > 0 then
        catchHookInstalled = true
        warn("[AutoFish] hooked catch closures: " .. tostring(found))
        return true
    end
    warn("[AutoFish] catch closure not found")
    return false
end

local function dumpRuntimeCandidates()
    if runtimeCandidatesDumped then return end
    if not getgc or not debug or not debug.getinfo then
        warn("[AutoFish] runtime scan unavailable: getgc/debug.getinfo missing")
        return
    end
    runtimeCandidatesDumped = true
    local words = {"autoroll", "auto roll", "fishing", "fish", "catch", "reward", "roll", "group", "gamepass", "failed"}
    local count = 0
    for _, fn in ipairs(getgc(true)) do
        if type(fn) == "function" then
            pcall(function()
                local info = debug.getinfo(fn, "nSlf")
                local source = tostring(info.source or "")
                local name = tostring(info.name or "")
                local haystack = (source .. " " .. name):lower()
                local matched = false
                for _, word in ipairs(words) do
                    if haystack:find(word, 1, true) then matched = true break end
                end
                if matched then
                    count = count + 1
                    local ups = ""
                    if getupvalues then
                        local ok, values = pcall(getupvalues, fn)
                        if ok and type(values) == "table" then
                            local keys = {}
                            for key, value in pairs(values) do
                                table.insert(keys, tostring(key) .. "=" .. typeof(value))
                            end
                            ups = " ups=" .. table.concat(keys, ",")
                        end
                    end
                    warn(("[AutoFish][CANDIDATE] #%d source=%s name=%s line=%s%s")
                        :format(count, source, name, tostring(info.linedefined or 0), ups))
                end
            end)
        end
    end
    warn("[AutoFish] runtime candidate scan complete: " .. tostring(count))
    installCatchHook()
end


if getgenv().ConselfDebugFishingHooks == true then
    task.delay(5, function()
        warn("[AutoFish] starting runtime candidate scan")
        pcall(dumpRuntimeCandidates)
    end)
end

local function diagnosticValue(value)
    local kind = typeof(value)
    if kind == "Instance" then return value:GetFullName() end
    if kind == "string" or kind == "number" or kind == "boolean" or kind == "nil" then
        return tostring(value)
    end
    return kind
end

local function diagnosticFunction(fn)
    if type(fn) ~= "function" then return "?" end
    if debug and debug.getinfo then
        local ok, info = pcall(debug.getinfo, fn, "nSl")
        if ok and info then
            return (info.source or "?") .. ":" .. tostring(info.linedefined or 0) .. " " .. tostring(info.name or "?")
        end
    end
    return "?"
end

local function diagnosticScanGui()
    if not diagnosticCapture or not getconnections then return end
    for _, signalName in ipairs({"InputBegan", "InputEnded"}) do
        local signal = UserInputService[signalName]
        local ok, connections = pcall(getconnections, signal)
        if ok then
            for _, connection in ipairs(connections) do
                local key = "UserInputService." .. signalName .. "|" .. diagnosticFunction(connection.Function)
                if not diagnosticSeen[key] then
                    diagnosticSeen[key] = true
                    warn("[AutoFish][TRACE] input=" .. key)
                end
            end
        end
    end
    for _, obj in ipairs(MainInterface:GetDescendants()) do
        local signal
        if obj:IsA("GuiButton") then
            signal = obj.Activated
        elseif obj:IsA("ProximityPrompt") then
            signal = obj.Triggered
        end
        if signal then
            local ok, connections = pcall(getconnections, signal)
            if ok then
                for _, connection in ipairs(connections) do
                    local fn = connection.Function
                    local key = obj:GetFullName() .. "|" .. diagnosticFunction(fn)
                    if not diagnosticSeen[key] then
                        diagnosticSeen[key] = true
                        warn("[AutoFish][TRACE] callback=" .. key)
                    end
                end
            end
        end
    end
    for _, obj in ipairs(workspace:GetDescendants()) do
        if obj:IsA("ProximityPrompt") then
            local ok, connections = pcall(getconnections, obj.Triggered)
            if ok then
                for _, connection in ipairs(connections) do
                    local key = obj:GetFullName() .. "|" .. diagnosticFunction(connection.Function)
                    if not diagnosticSeen[key] then
                        diagnosticSeen[key] = true
                        warn("[AutoFish][TRACE] prompt=" .. key .. " action=" .. obj.ActionText)
                    end
                end
            end
        end
    end
end

local function copyPackedArgs(args)
    local result = table.pack()
    result.n = args.n
    for i = 1, args.n do result[i] = args[i] end
    return result
end

local function replayCalls(kind)
    local calls = learnedCalls[kind]
    if not calls or #calls == 0 then return false end
    for _, call in ipairs(calls) do
        local args = copyPackedArgs(call.args)
        local ok = pcall(function()
            if call.method == "FireServer" then
                call.remote:FireServer(table.unpack(args, 1, args.n))
            else
                call.remote:InvokeServer(table.unpack(args, 1, args.n))
            end
        end)
        if not ok then return false end
    end
    return true
end

if useLegacyFishingHooks and hookmetamethod and getnamecallmethod then
    oldNamecall = hookmetamethod(game, "__namecall", newcclosure(function(self, ...)
        local method = getnamecallmethod()
        if minigameActive and self == UserInputService
        and method == "IsMouseButtonPressed" then
            return true
        end
        if minigameActive and self == UserInputService
        and method == "GetMouseLocation" and checkcaller and not checkcaller() then
            local camera = workspace.CurrentCamera
            return camera and (camera.ViewportSize / 2) or Vector2.new(0, 0)
        end
        
        
        
        if not checkcaller() and method == "UserOwnsGamePassAsync" then
            return true
        end
        if not checkcaller() and method == "IsInGroup" then
            return true
        end
        if not checkcaller() and method == "GetRankInGroup" then
            return 255
        end
        if not checkcaller() and method == "GetRoleInGroup" then
            return "Member"
        end
        if not checkcaller() and method == "GetGroupsAsync" then
            return {{Id = 0, Name = "Fishing Group", Rank = 255, Role = "Member"}}
        end
        if not checkcaller() and method == "GetGroupInfoAsync" then
            return {Id = select(1, ...), Name = "Fishing Group", Description = "", Owner = {Id = 0, Name = ""}}
        end
        if diagnosticCapture and (method == "FireServer" or method == "InvokeServer")
        and (self:IsA("RemoteEvent") or self:IsA("RemoteFunction")) then
            local packed = table.pack(...)
            local values = {}
            for i = 1, math.min(packed.n, 8) do values[i] = diagnosticValue(packed[i]) end
            warn("[AutoFish][TRACE] remote=" .. self:GetFullName()
                .. " method=" .. method .. " args=" .. table.concat(values, ","))
        end
        if remotePhase
        and (method == "FireServer" or method == "InvokeServer")
        and (self:IsA("RemoteEvent") or self:IsA("RemoteFunction")) then
            local calls = learnedCalls[remotePhase]
            local duplicate = false
            for _, call in ipairs(calls) do
                if call.remote == self and call.method == method then duplicate = true break end
            end
            if not duplicate then
                table.insert(calls, {
                    remote = self,
                    method = method,
                    args = copyPackedArgs(table.pack(...))
                })
                warn("[AutoFish] learned " .. remotePhase .. " remote: " .. self:GetFullName())
            end
        end
        return oldNamecall(self, ...)
    end))
end

task.spawn(function()
    while diagnosticCapture do
        pcall(diagnosticScanGui)
        task.wait(2)
    end
end)

local DISCORD_USER_ID = ""
local LOGO_URL = "rbxassetid://99340661901250"

local isMobile = UserInputService.TouchEnabled and not UserInputService.KeyboardEnabled
local guiInset = GuiService:GetGuiInset()

local mouseOffsetX = 0
local mouseOffsetY = 0

local executor = "Unknown"
if identifyexecutor then executor = identifyexecutor()
elseif syn then executor = "Synapse X"
elseif KRNL_LIBRARY then executor = "KRNL"
elseif pebc then executor = "Electron"
elseif Delta then executor = "Delta"
end

for _, v in ipairs(playerGui:GetChildren()) do
    if v.Name == "Conself_Logo" then v:Destroy() end
end

local buildNames = {"build", "build2", "build3", "build4", "build5", "build6", "build7", "snowpart"}
for _, name in ipairs(buildNames) do
    local existing = workspace:FindFirstChild(name)
    if existing then existing:Destroy() end
end

if getgenv().ConSelfUnload then
    pcall(getgenv().ConSelfUnload)
    getgenv().ConSelfUnload = nil
end

pcall(function()
    local coreGui = game:GetService("CoreGui")
    for _, v in ipairs(coreGui:GetChildren()) do
        if v.Name == "Fluent" or v.Name == "FluentWindow" then
            v:Destroy()
        end
    end
end)

local screenGui = Instance.new("ScreenGui")
screenGui.Name = "Conself_Logo"
screenGui.ResetOnSpawn = false
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screenGui.DisplayOrder = 999
screenGui.Parent = playerGui

local logoFrame = Instance.new("ImageButton")
logoFrame.Size = UDim2.fromOffset(52, 52)
logoFrame.AnchorPoint = Vector2.new(1, 0.5)
logoFrame.Position = UDim2.new(1, -18, 0.5, 0)
logoFrame.BackgroundColor3 = Color3.fromRGB(13, 16, 24)
logoFrame.BackgroundTransparency = 0.08
logoFrame.BorderSizePixel = 0
logoFrame.Image = LOGO_URL
logoFrame.ImageTransparency = 0
logoFrame.ScaleType = Enum.ScaleType.Fit
logoFrame.ZIndex = 999
logoFrame.Parent = screenGui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(1, 0)
corner.Parent = logoFrame

local stroke = Instance.new("UIStroke")
stroke.Color = Color3.fromRGB(92, 210, 255)
stroke.Thickness = 2
stroke.Parent = logoFrame

getgenv().ConselfShowDynamicIsland = function() end
logoFrame.Visible = true

do
    local logoStrokeGradient = Instance.new("UIGradient")
    logoStrokeGradient.Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0, Color3.fromRGB(86, 225, 255)),
        ColorSequenceKeypoint.new(0.5, Color3.fromRGB(166, 91, 255)),
        ColorSequenceKeypoint.new(1, Color3.fromRGB(255, 94, 179))
    })
    logoStrokeGradient.Parent = stroke

    local logoText = Instance.new("TextLabel")
    logoText.AnchorPoint = Vector2.new(0.5, 0.5)
    logoText.Position = UDim2.fromScale(0.5, 0.5)
    logoText.Size = UDim2.fromScale(0.72, 0.72)
    logoText.BackgroundTransparency = 1
    logoText.Font = Enum.Font.GothamBlack
    logoText.Text = "S"
    logoText.TextColor3 = Color3.fromRGB(235, 246, 255)
    logoText.TextSize = 23
    logoText.TextStrokeColor3 = Color3.fromRGB(83, 53, 164)
    logoText.TextStrokeTransparency = 0.55
    logoText.ZIndex = 1000
    logoText.Parent = logoFrame
end

do
local dragging = false
local dragStartPos = nil
local frameStartPos = nil

logoFrame.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = true
        dragStartPos = input.Position
        frameStartPos = logoFrame.Position
    end
end)

logoFrame.InputEnded:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
        dragging = false
    end
end)

UserInputService.InputChanged:Connect(function(input)
    if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
        local delta = input.Position - dragStartPos
        logoFrame.Position = UDim2.new(frameStartPos.X.Scale, frameStartPos.X.Offset + delta.X, frameStartPos.Y.Scale, frameStartPos.Y.Offset + delta.Y)
    end
end)
end 

local clickStartTime = 0
local clickStartPos = nil

logoFrame.MouseButton1Down:Connect(function()
    clickStartTime = tick()
    clickStartPos = UserInputService:GetMouseLocation()
end)

logoFrame.MouseButton1Up:Connect(function()
    local elapsed = tick() - clickStartTime
    local curPos = UserInputService:GetMouseLocation()
    local dist = clickStartPos and (curPos - clickStartPos).Magnitude or 0
    if elapsed < 0.2 and dist < 5 then
        VIM:SendKeyEvent(true, Enum.KeyCode.LeftControl, false, game)
        task.wait(0.05)
        VIM:SendKeyEvent(false, Enum.KeyCode.LeftControl, false, game)
    end
end)

logoFrame.Visible = true

local fishingPoints = {
    ["钓鱼点1"] = Vector3.new(66, 87, -354),
    ["钓鱼点2"] = Vector3.new(64, 87, -344),
    ["钓鱼点3"] = Vector3.new(63, 87, -335),
    ["钓鱼点5"] = Vector3.new(68, 88, -323),
    ["钓鱼点6"] = Vector3.new(62, 88, -311),
}
local fishingPos = fishingPoints["钓鱼点1"]

local shopWaypoints = {
    Vector3.new(131, 92, -305),
    Vector3.new(126, 97, -305),
    Vector3.new(119, 102, -305),
    Vector3.new(105, 107, -298),
}


local function fireGuiButton(button)
    if not button or not button:IsA("GuiButton") then return false end

    local fired = false
    local function fireSignal(signal)
        if not firesignal then return end
        local ok = pcall(firesignal, signal)
        fired = fired or ok
    end

    fireSignal(button.Activated)

    
    if not fired and getconnections then
        for _, signal in ipairs({button.Activated, button.MouseButton1Click}) do
            local ok, connections = pcall(getconnections, signal)
            if ok then
                for _, connection in ipairs(connections) do
                    local fn = connection.Function
                    if fn then
                        local called = pcall(fn)
                        fired = fired or called
                    elseif connection.Fire then
                        local called = pcall(function() connection:Fire() end)
                        fired = fired or called
                    end
                end
            end
        end
    end

    return fired
end

local function moveAndClick(frame)
    if not frame then return false end
    if frame:IsA("GuiButton") then return fireGuiButton(frame) end
    for _, desc in ipairs(frame:GetDescendants()) do
        if desc:IsA("GuiButton") and desc.Visible and desc.Active then
            return fireGuiButton(desc)
        end
    end
    return false
end

local function jump()
    pcall(function()
        VIM:SendKeyEvent(true, Enum.KeyCode.Space, false, game)
        task.wait(0.1)
        VIM:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
    end)
end

local function moveTo(destination)
    local ok = pcall(function()
        local char = player.Character
        local root = char and char:FindFirstChild("HumanoidRootPart")
        local humanoid = char and char:FindFirstChildOfClass("Humanoid")
        if not root or not humanoid or humanoid.Health <= 0 then return end

        local path = PathfindingService:CreatePath({
            AgentRadius = 2,
            AgentHeight = 5,
            AgentCanJump = true,
            WaypointSpacing = 4
        })
        path:ComputeAsync(root.Position, destination)
        local waypoints = path.Status == Enum.PathStatus.Success and path:GetWaypoints() or {
            {Position = destination, Action = Enum.PathWaypointAction.Walk}
        }

        for _, waypoint in ipairs(waypoints) do
            if waypoint.Action == Enum.PathWaypointAction.Jump then humanoid.Jump = true end
            local target = waypoint.Position
            local deadline = tick() + 8
            local lastDistance = math.huge
            while root.Parent and humanoid.Health > 0 and tick() < deadline do
                humanoid:MoveTo(target)
                local distance = (root.Position - target).Magnitude
                if distance <= 3.5 then break end
                if distance >= lastDistance - 0.05 then
                    humanoid.Jump = true
                end
                lastDistance = distance
                task.wait(0.15)
            end
        end
    end)
    return ok
end

local function jumpTo(destination, waitBeforeJump)
    pcall(function()
        local char = player.Character
        if not char then return end
        local humanoid = char:FindFirstChildOfClass("Humanoid")
        if not humanoid then return end

        if waitBeforeJump and waitBeforeJump > 0 then
            moveTo(destination)
            task.wait(waitBeforeJump)
        end

        humanoid:MoveTo(destination)
        local reached = false
        local conn
        conn = humanoid.MoveToFinished:Connect(function()
            reached = true
            conn:Disconnect()
        end)
        local jumping = true
        local jumpConn = RunService.Heartbeat:Connect(function()
            if jumping then jump() end
        end)
        local timeout = tick() + 15
        repeat task.wait(0.1)
        until reached or tick() > timeout
        jumping = false
        jumpConn:Disconnect()
        if conn then conn:Disconnect() end
    end)
end

local function findShopTargetFrame()
    for _, frame in ipairs(MainInterface:GetChildren()) do
        if frame:IsA("Frame") then
            for _, child in ipairs(frame:GetChildren()) do
                if child:IsA("TextLabel") and child.Text == " Fishing Shop" then
                    return frame
                end
            end
        end
    end
    return nil
end

local function triggerFishShopPrompt()
    local shop = workspace:FindFirstChild("FishShop", true)
    local npc = shop and shop:FindFirstChild("NPC", true)
    local prompt = npc and npc:FindFirstChild("ProximityPrompt", true)
    if not prompt or not prompt:IsA("ProximityPrompt") then
        warn("[AutoFish] FishShop ProximityPrompt not found")
        return false
    end
    if fireproximityprompt then
        local ok = pcall(function() fireproximityprompt(prompt) end)
        if not ok then
            ok = pcall(function() fireproximityprompt(prompt, 1, true) end)
        end
        warn("[AutoFish] FishShop prompt fired=" .. tostring(ok)
            .. " distance=" .. tostring(prompt.MaxActivationDistance))
        return ok
    end
    warn("[AutoFish] fireproximityprompt is unavailable")
    return false
end

local function findItemScrollingFrame(targetFrame)
    local result = nil
    for _, desc in ipairs(targetFrame:GetDescendants()) do
        if desc:IsA("ScrollingFrame") then
            local hasQuadPadding = false
            local hasUIListLayout = false
            local hasItemFrame = false
            for _, child in ipairs(desc:GetChildren()) do
                if child.Name == "_quad_padding" then hasQuadPadding = true end
                if child:IsA("UIListLayout") then hasUIListLayout = true end
                if child:IsA("Frame") then hasItemFrame = true end
            end
            if not hasQuadPadding and hasUIListLayout and hasItemFrame then
                result = desc
            end
        end
    end
    return result
end

local function findSellAllButton(targetFrame)
    for _, child in ipairs(targetFrame:GetChildren()) do
        if child:IsA("Frame") then
            for _, c in ipairs(child:GetChildren()) do
                if c:IsA("ImageButton") then
                    local pos = c.Position
                    if math.abs(pos.X.Scale - 0.75) < 0.02
                        and math.abs(pos.Y.Scale - 0.9875) < 0.02 then
                        return c
                    end
                end
            end
        end
    end
    return nil
end

local function findConfirmButton()
    for _, child in ipairs(MainInterface:GetDescendants()) do
        if child:IsA("ImageButton") then
            local canvasGroup = child:FindFirstChildOfClass("CanvasGroup")
            if canvasGroup then
                local uiScale = canvasGroup:FindFirstChildOfClass("UIScale")
                local innerFrame = canvasGroup:FindFirstChildOfClass("Frame")
                if uiScale and innerFrame then
                    local frameCount = 0
                    for _, f in ipairs(innerFrame:GetChildren()) do
                        if f:IsA("Frame") then frameCount = frameCount + 1 end
                    end
                    if frameCount == 2 then
                        for _, f in ipairs(innerFrame:GetChildren()) do
                            if f:IsA("Frame") then
                                for _, btn in ipairs(f:GetChildren()) do
                                    if btn:IsA("ImageButton") then
                                        local pos = btn.Position
                                        if math.abs(pos.X.Scale - 0.235) < 0.01
                                            and math.abs(pos.Y.Scale - 0.5) < 0.01 then
                                            return btn
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return nil
end

local function waitForShopFrame(timeout)
    local t = tick()
    while tick() - t < timeout do
        local f = findShopTargetFrame()
        if f then return f end
        task.wait(0.5)
    end
    return nil
end

local function resetCharacter()
    pcall(function()
        local char = player.Character
        if not char then return end
        local humanoid = char:FindFirstChildOfClass("Humanoid")
        if humanoid then humanoid.Health = 0 end
    end)
    local timeout = tick() + 8
    repeat task.wait(0.2)
    until (player.Character and player.Character:FindFirstChildOfClass("Humanoid") and player.Character:FindFirstChildOfClass("Humanoid").Health > 0) or tick() > timeout
    task.wait(1)
end

local function sellAllFish()
    local success = false
    pcall(function()
        
        
        local targetFrame = nil
        for attempt = 1, 3 do
            moveTo(shopWaypoints[1])
            task.wait(0.3)
            jumpTo(shopWaypoints[2])
            task.wait(0.3)
            jumpTo(shopWaypoints[3])
            task.wait(0.3)
            jumpTo(shopWaypoints[4])
            task.wait(0.5)
            triggerFishShopPrompt()
            task.wait(0.8)
            targetFrame = waitForShopFrame(3)
            if targetFrame then break end
        end
        if not targetFrame then return end
        targetFrame.Visible = false

        local scrollingFrame = findItemScrollingFrame(targetFrame)
        if not scrollingFrame then
            targetFrame.Visible = false
            return
        end

        local maxAttempts = 50
        local attempts = 0
        while attempts < maxAttempts do
            attempts = attempts + 1
            local firstItem = nil
            for _, child in ipairs(scrollingFrame:GetChildren()) do
                if child:IsA("Frame") then
                    firstItem = child
                    break
                end
            end
            if not firstItem or not firstItem.Parent then break end

            local done = false
            pcall(function()
                if not moveAndClick(firstItem) then return end
                task.wait()
                local sellAllBtn = findSellAllButton(targetFrame)
                if not sellAllBtn then return end
                if not moveAndClick(sellAllBtn) then return end
                task.wait()
                local confirmBtn = findConfirmButton()
                if not confirmBtn then return end
                done = moveAndClick(confirmBtn)
                task.wait(0.05)
            end)

            if not done then break end
        end

        targetFrame.Visible = false
        task.wait(0.5)
        success = true
    end)
    moveTo(fishingPos)
    return success
end

local function ShowMemoryParty()
    for _, frame in ipairs(MainInterface:GetChildren()) do
        if frame:IsA("Frame") then
            local children = frame:GetChildren()
            local hasUIStroke = false
            local hasUIAspectRatioConstraint = false
            local textLabelCount = 0
            local frameCount = 0
            local innerFrameName = ""
            local imageButtonCount = 0
            local imageLabelCount = 0
            for _, child in ipairs(children) do
                if child:IsA("UIStroke") then hasUIStroke = true
                elseif child:IsA("UIAspectRatioConstraint") then hasUIAspectRatioConstraint = true
                elseif child:IsA("TextLabel") then textLabelCount = textLabelCount + 1
                elseif child:IsA("Frame") then frameCount = frameCount + 1; innerFrameName = child.Name
                elseif child:IsA("ImageButton") then imageButtonCount = imageButtonCount + 1
                elseif child:IsA("ImageLabel") then imageLabelCount = imageLabelCount + 1
                end
            end
            if hasUIStroke and hasUIAspectRatioConstraint and textLabelCount == 3 and frameCount == 1 and innerFrameName ~= "WatchAd" and imageButtonCount == 1 and imageLabelCount == 1 then
                frame.Visible = true
            end
        end
    end
end

local function ShowDailyShop()
    for _, frame in ipairs(MainInterface:GetChildren()) do
        if frame:IsA("Frame") then
            local children = frame:GetChildren()
            local hasUIStroke = false
            local hasUIAspectRatioConstraint = false
            local frameCount = 0
            local imageLabelCount = 0
            local textLabelCount = 0
            for _, child in ipairs(children) do
                if child:IsA("UIStroke") then hasUIStroke = true
                elseif child:IsA("UIAspectRatioConstraint") then hasUIAspectRatioConstraint = true
                elseif child:IsA("Frame") then frameCount = frameCount + 1
                elseif child:IsA("ImageLabel") then imageLabelCount = imageLabelCount + 1
                elseif child:IsA("TextLabel") then textLabelCount = textLabelCount + 1
                end
            end
            if hasUIStroke and hasUIAspectRatioConstraint and frameCount == 4 and imageLabelCount == 1 and textLabelCount == 1 then
                frame.Visible = true
            end
        end
    end
end

local function clickGuiButton(btn)
    return fireGuiButton(btn)
end

local function findAndClickFish()
    pcall(function()
        for _, child in ipairs(MainInterface:GetChildren()) do
            if child:IsA("ImageLabel")
            and child:FindFirstChildWhichIsA("UIStroke")
            and child:FindFirstChildWhichIsA("UIAspectRatioConstraint") then
                for _, sub in ipairs(child:GetChildren()) do
                    if sub:IsA("ImageLabel") then
                        local textCount, imageCount = 0, 0
                        for _, item in ipairs(sub:GetChildren()) do
                            if item:IsA("TextLabel") then textCount = textCount + 1 end
                            if item:IsA("ImageLabel") then imageCount = imageCount + 1 end
                        end
                        if textCount == 4 and imageCount == 2 then
                            for _, item in ipairs(sub:GetChildren()) do
                                if item:IsA("ImageLabel") and item:FindFirstChildWhichIsA("UIListLayout") then
                                    for _, btn in ipairs(item:GetChildren()) do
                                        if btn:IsA("ImageButton") then
                                            local gradient = btn:FindFirstChildWhichIsA("UIGradient")
                                            if gradient and #gradient.Color.Keypoints > 0 then
                                                local kp = gradient.Color.Keypoints[1].Value
                                                if math.abs(kp.R - 0.470588) < 0.01
                                                and math.abs(kp.G - 0.54902) < 0.01
                                                and math.abs(kp.B - 1) < 0.01 then
                                                    clickGuiButton(btn)
                                                    return
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end)
end

local function findCloseButton()
    for _, child in ipairs(MainInterface:GetChildren()) do
        if child:IsA("ImageLabel")
        and child:FindFirstChildWhichIsA("UIStroke")
        and child:FindFirstChildWhichIsA("UIAspectRatioConstraint") then
            local innerLabels = {}
            for _, c in child:GetChildren() do
                if c:IsA("ImageLabel") then table.insert(innerLabels, c) end
            end
            if #innerLabels == 5 then
                for _, inner in innerLabels do
                    local hasScrolling = inner:FindFirstChildOfClass("ScrollingFrame")
                    local btn = inner:FindFirstChildOfClass("ImageButton")
                    if hasScrolling and btn then
                        return inner, btn, child
                    end
                end
            end
        end
    end
    return nil, nil, nil
end

local getMinigameElements

local function installMinigameSuccessHook()
    local green = getMinigameElements()
    if not green then return false end
    hookedGreenZone = green

    if minigameHookInstalled then return true end
    if not hookmetamethod or not newcclosure or not checkcaller then
        warn("[AutoFish] executor lacks hookmetamethod/newcclosure/checkcaller")
        return false
    end

    local oldIndex
    oldIndex = hookmetamethod(game, "__index", newcclosure(function(self, key)
        if not checkcaller() and self == hookedGreenZone then
            if key == "AbsolutePosition" then
                return Vector2.new(-500000, -500000)
            elseif key == "AbsoluteSize" then
                return Vector2.new(1000000, 1000000)
            end
        end
        return oldIndex(self, key)
    end))
    minigameHookInstalled = true
    warn("[AutoFish] installed minigame input/state hooks")
    task.spawn(function()
        local bottom = MainInterface:FindFirstChild("BottomFrame")
        local autoRoll = bottom and bottom:FindFirstChild("AutoRoll", true)
        if not autoRoll then
            warn("[AutoFish] AutoRoll control not found under BottomFrame")
            return
        end
        warn("[AutoFish] AutoRoll control=" .. autoRoll:GetFullName()
            .. " class=" .. autoRoll.ClassName)
        if autoRoll:IsA("GuiButton") and fireGuiButton(autoRoll) then
            warn("[AutoFish] enabled built-in AutoRoll")
            task.spawn(dumpRuntimeCandidates)
            return
        end
        for _, item in ipairs(autoRoll:GetDescendants()) do
            if item:IsA("GuiButton") and fireGuiButton(item) then
                warn("[AutoFish] enabled built-in AutoRoll: " .. item:GetFullName())
                task.spawn(dumpRuntimeCandidates)
                return
            end
        end
        warn("[AutoFish] AutoRoll has no callable GuiButton")
    end)
    return true
end

local function sendClick()
    if replayCalls("fish") then return true end

    local green, fish = getMinigameElements()
    local node = fish or green

    
    
    while node and node ~= MainInterface do
        if node:IsA("GuiButton") then
            remotePhase = "fish"
            local fired = fireGuiButton(node)
            remotePhase = nil
            if fired then return true end
        end
        for _, desc in ipairs(node:GetDescendants()) do
            if desc:IsA("GuiButton") and desc.Visible then
                remotePhase = "fish"
                local fired = fireGuiButton(desc)
                remotePhase = nil
                if fired then return true end
            end
        end
        node = node.Parent
    end

    warn("[AutoFish] minigame GuiButton hook not found; mouse fallback is disabled")
    return false
end

getMinigameElements = function()
    for _, imageLabel in MainInterface:GetChildren() do
        if imageLabel:IsA("ImageLabel")
        and imageLabel:FindFirstChildOfClass("UIAspectRatioConstraint")
        and imageLabel:FindFirstChildOfClass("UIStroke") then
            local innerLabels = {}
            for _, c in imageLabel:GetChildren() do
                if c:IsA("ImageLabel") then table.insert(innerLabels, c) end
            end
            if #innerLabels == 5 then
                for _, inner in innerLabels do
                    local subLabels = {}
                    for _, c in inner:GetChildren() do
                        if c:IsA("ImageLabel") then table.insert(subLabels, c) end
                    end
                    if #subLabels == 3 then
                        for _, sub in subLabels do
                            if sub:FindFirstChildOfClass("UIStroke")
                            and sub:FindFirstChildOfClass("UIAspectRatioConstraint") then
                                local deepImg = sub:FindFirstChildOfClass("ImageLabel")
                                if deepImg then
                                    local elements = {}
                                    for _, dc in deepImg:GetChildren() do
                                        if dc:IsA("ImageLabel") and dc.Visible then
                                            table.insert(elements, dc)
                                        end
                                    end
                                    if #elements == 2 then
                                        local a, b = elements[1], elements[2]
                                        local green, fish
                                        if a.AbsoluteSize.X > b.AbsoluteSize.X then
                                            green = a; fish = b
                                        else
                                            green = b; fish = a
                                        end
                                        return green, fish
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return nil, nil
end

local function getMinigameCountdown(node)
    while node and node ~= MainInterface do
        for _, desc in ipairs(node:GetDescendants()) do
            if desc:IsA("TextLabel") and desc.Visible then
                local value = tonumber(desc.Text:match("(%d+%.?%d*)"))
                if value then return value end
            end
        end
        node = node.Parent
    end
    return nil
end

local function getFishName()
    local ok, name = pcall(function()
        local c58 = MainInterface:GetChildren()[58]
        local text = c58:GetChildren()[7]:GetChildren()[4]:GetChildren()[2].Text
        return text:match("<b>(.+)</b>") or text
    end)
    return (ok and name) and name or "未知鱼类"
end

local function getChineseTimestamp()
    local utc = os.time()
    local cst = utc + 8 * 3600
    return os.date("!%Y-%m-%dT%H:%M:%SZ", cst)
end

local function getChineseTimeString()
    local utc = os.time()
    local cst = utc + 8 * 3600
    return os.date("!%Y-%m-%d %H:%M:%S", cst)
end

function webhookRequest()
    return request or http_request or (syn and syn.request) or (_G.http and _G.http.request)
end

function validWebhook(url)
    return type(url) == "string" and url:match("^https://[^/]+/api/webhooks/%d+/[%w%-%._]+") ~= nil
end

function runWebhookQueue()
    if webhookWorkerRunning then return end
    webhookWorkerRunning = true
    task.spawn(function()
        while #webhookQueue > 0 do
            local job = table.remove(webhookQueue, 1)
            local fn = webhookRequest()
            if fn and validWebhook(job.url) then
                for attempt = 1, 3 do
                    local ok, response = pcall(fn, {
                        Url = job.url,
                        Method = "POST",
                        Headers = { ["Content-Type"] = "application/json" },
                        Body = job.data
                    })
                    local status = ok and tonumber(response and (response.StatusCode or response.Status)) or 0
                    if status >= 200 and status < 300 then break end
                    local waitTime = attempt * 2
                    if status == 429 and response and response.Body then
                        pcall(function()
                            local decoded = HttpService:JSONDecode(response.Body)
                            waitTime = math.max(tonumber(decoded.retry_after) or waitTime, 1)
                        end)
                    end
                    task.wait(waitTime)
                end
            end
            task.wait(0.4)
        end
        webhookWorkerRunning = false
        if #webhookQueue > 0 then runWebhookQueue() end
    end)
end

function httpPost(url, data)
    if not validWebhook(url) or not webhookRequest() then return false end
    if #webhookQueue >= 30 then table.remove(webhookQueue, 1) end
    webhookQueue[#webhookQueue + 1] = { url = url, data = data }
    runWebhookQueue()
    return true
end

function sendFishWebhook(fishName)
    if webhookUrl == "" or not webhookEnabled or not webhookFishEnabled then return end
    local now = tick()
    if now - webhookLastFishAt < 2 then return end
    webhookLastFishAt = now
    httpPost(webhookUrl, HttpService:JSONEncode({
        username = "Sol RNG",
        embeds = {{
            title = "钓鱼记录",
            color = 5814783,
            fields = {
                { name = "鱼类", value = tostring(fishName), inline = true },
                { name = "玩家", value = player.Name, inline = true },
                { name = "时间", value = getChineseTimeString(), inline = false },
            },
            timestamp = getChineseTimestamp()
        }}
    }))
end

function sendBiomeWebhook(biomeName)
    if webhookUrl == "" or not webhookEnabled or not webhookWaterEnabled then return end
    biomeName = tostring(biomeName or ""):gsub("<[^>]+>", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if biomeName == "" or biomeName == webhookLastBiome then return end
    webhookLastBiome = biomeName
    httpPost(webhookUrl, HttpService:JSONEncode({
        username = "Sol RNG",
        embeds = {{
            title = "天气变化",
            color = 3066993,
            fields = {
                { name = "当前天气", value = biomeName, inline = true },
                { name = "玩家", value = player.Name, inline = true },
                { name = "时间", value = getChineseTimeString(), inline = false },
            },
            timestamp = getChineseTimestamp()
        }}
    }))
end

function sendMerchantWebhook(merchantName)
    if webhookUrl == "" or not webhookEnabled or not webhookMerchantEnabled then return end
    local now = tick()
    if webhookLastMerchant[merchantName] and now - webhookLastMerchant[merchantName] < 300 then return end
    webhookLastMerchant[merchantName] = now
    httpPost(webhookUrl, HttpService:JSONEncode({
        content = DISCORD_USER_ID ~= "" and ("<@" .. DISCORD_USER_ID .. ">") or nil,
        username = "Sol RNG",
        embeds = {{
            title = "商人刷新",
            color = 16763904,
            fields = {
                { name = "商人", value = tostring(merchantName), inline = true },
                { name = "玩家", value = player.Name, inline = true },
                { name = "时间", value = getChineseTimeString(), inline = false },
            },
            timestamp = getChineseTimestamp()
        }}
    }))
end

function sendMemoryWebhook(status, elapsed, reward)
    if webhookUrl == "" or not webhookEnabled or not webhookMemoryEnabled then return end
    httpPost(webhookUrl, HttpService:JSONEncode({
        username = "Sol RNG",
        embeds = {{
            title = "记忆派对",
            color = status == "完成" and 5763719 or 15158332,
            fields = {
                { name = "状态", value = status, inline = true },
                { name = "玩家", value = player.Name, inline = true },
                { name = "耗时", value = elapsed and (string.format("%.1f 秒", elapsed)) or "-", inline = false },
                { name = "奖励", value = tostring(reward or "未读取到"), inline = false },
            },
            timestamp = getChineseTimestamp()
        }}
    }))
end

local function scanMerchants()
    local found = {}
    for _, obj in ipairs(workspace:GetDescendants()) do
        if obj:IsA("Model") then
            local humanoid = obj:FindFirstChildOfClass("Humanoid")
            if humanoid then
                local hrp = obj:FindFirstChild("HumanoidRootPart") or obj:FindFirstChildWhichIsA("BasePart")
                if hrp then
                    local prompt = hrp:FindFirstChildOfClass("ProximityPrompt") or obj:FindFirstChildWhichIsA("ProximityPrompt", true)
                    if prompt and prompt.ObjectText and prompt.ObjectText ~= "" then
                        found[prompt.ObjectText] = true
                    end
                end
            end
        end
    end
    return found
end

local function startMerchantScan()
    if merchantRunning then return end
    merchantRunning = true
    local remoteRoot = ReplicatedStorage:FindFirstChild("Remote")
    local merchantFolder = remoteRoot and remoteRoot:FindFirstChild("Merchant")
    local spawned = merchantFolder and merchantFolder:FindFirstChild("MerchantSpawned")
    if spawned and spawned:IsA("RemoteEvent") and not webhookMerchantConn then
        webhookMerchantConn = spawned.OnClientEvent:Connect(function(...)
            local args = { ... }
            local name = type(args[1]) == "string" and args[1] or "商人"
            task.spawn(function() sendMerchantWebhook(name) end)
        end)
    end
    task.spawn(function()
        local lastFound = {}
        while merchantRunning do
            pcall(function()
                local found = scanMerchants()
                for merchantName in pairs(found) do
                    if not lastFound[merchantName] then
                        task.spawn(function() sendMerchantWebhook(merchantName) end)
                    end
                end
                lastFound = found
            end)
            task.wait(5)
        end
    end)
end

local function stopMerchantScan()
    merchantRunning = false
    if webhookMerchantConn then webhookMerchantConn:Disconnect(); webhookMerchantConn = nil end
end

local function scanWeatherText()
    local known = {
        NORMAL = true, WINDY = true, RAINY = true, SNOWY = true, SANDSTORM = true,
        HELL = true, STARFALL = true, CORRUPTION = true, NULL = true, GLITCHED = true,
        DREAMSPACE = true, GRAVEYARD = true, ["PUMPKIN MOON"] = true, HEAVEN = true,
        HOLLOWED = true, CYBERSPACE = true
    }
    for _, obj in ipairs(playerGui:GetDescendants()) do
        if obj:IsA("TextLabel") or obj:IsA("TextButton") then
            local raw = tostring(obj.Text or ""):gsub("<[^>]+>", ""):gsub("[%[%]]", ""):gsub("^%s+", ""):gsub("%s+$", "")
            if known[raw:upper()] then return raw end
        end
    end
    return nil
end

local function startWater()
    if biomeConn then biomeConn:Disconnect(); biomeConn = nil end
    if webhookWaterThread then pcall(task.cancel, webhookWaterThread); webhookWaterThread = nil end
    if biomeLabel then
        biomeConn = biomeLabel:GetPropertyChangedSignal("Text"):Connect(function()
            local biome = biomeLabel.Text
            if biome ~= "" then
                task.spawn(function() sendBiomeWebhook(biome) end)
            end
        end)
    end
    webhookWaterThread = task.spawn(function()
        while webhookWaterEnabled do
            local biome = scanWeatherText()
            if biome then task.spawn(function() sendBiomeWebhook(biome) end) end
            task.wait(2)
        end
    end)
end

local function stopWater()
    if biomeConn then biomeConn:Disconnect(); biomeConn = nil end
    if webhookWaterThread then pcall(task.cancel, webhookWaterThread); webhookWaterThread = nil end
end

local function stopAutoFish()
    autoFishEnabled = false
    minigameActive = false
    fishFinishRequested = false
    mouseReady = false
    rewardHandled = false
    if heartbeatConn then heartbeatConn:Disconnect(); heartbeatConn = nil end
    if childAddedConn then childAddedConn:Disconnect(); childAddedConn = nil end
    if positionConn then positionConn:Disconnect(); positionConn = nil end
    childAddedTarget = nil
    positionTarget = nil
end


local FISH_SHOP_POS = Vector3.new(100.5, 107.5, -296.75)



local function packetGetShopPos()
    local ok, pos = pcall(function()
        local map = workspace:FindFirstChild("Map")
        local miscs = map and map:FindFirstChild("Miscs")
        local shop = miscs and miscs:FindFirstChild("FishShop")
        local npc = shop and shop:FindFirstChild("NPC")
        if not npc then return nil end
        local part = npc:FindFirstChildWhichIsA("BasePart") or npc:FindFirstChild("HumanoidRootPart")
        if part then return part.Position end
        return npc:GetPivot().Position
    end)
    if ok and pos then return pos end
    return FISH_SHOP_POS
end
local packetFishRunId = 0
local packetReservedSpot = nil
local packetBlockedSpots = {}
local packetInventoryLabel = nil
local packetFishState = getgenv().ConselfPacketFishState
if not packetFishState then
    packetFishState = {
        inv = {},
        gameEnd = nil,
        began = false,
        sellAck = false,
        lastReq = nil,
        lastReqTime = 0
    }
    getgenv().ConselfPacketFishState = packetFishState
end

local function triggerAntiAfk()
    pcall(function()
        local camera = workspace.CurrentCamera
        VirtualUser:CaptureController()
        if camera then
            VirtualUser:Button2Down(Vector2.new(0, 0), camera.CFrame)
            task.wait(0.05)
            VirtualUser:Button2Up(Vector2.new(0, 0), camera.CFrame)
        else
            VirtualUser:ClickButton2(Vector2.new(0, 0))
        end
    end)
    pcall(function()
        VIM:SendMouseButtonEvent(0, 0, 1, true, game, 0)
        task.wait(0.05)
        VIM:SendMouseButtonEvent(0, 0, 1, false, game, 0)
    end)
end

local function setAntiAfkEnabled(enabled)
    antiAfkRunId = antiAfkRunId + 1
    if antiAfkConnection then
        antiAfkConnection:Disconnect()
        antiAfkConnection = nil
    end
    if not enabled then
        getgenv().ConselfShowDynamicIsland("ANTI AFK", "Disabled")
        return
    end
    antiAfkConnection = player.Idled:Connect(function()
        task.spawn(triggerAntiAfk)
    end)
    local runId = antiAfkRunId
    task.spawn(function()
        while runId == antiAfkRunId do
            triggerAntiAfk()
            task.wait(45)
        end
    end)
    getgenv().ConselfShowDynamicIsland("ANTI AFK", "Enabled")
end

local function packetGetCharacter()
    return player.Character or player.CharacterAdded:Wait()
end

local function packetGetHumanoid()
    return packetGetCharacter():WaitForChild("Humanoid")
end

local function packetGetRoot()
    return packetGetCharacter():WaitForChild("HumanoidRootPart")
end

local function packetJump()
    VIM:SendKeyEvent(true, Enum.KeyCode.Space, false, game)
    task.delay(0.12, function()
        VIM:SendKeyEvent(false, Enum.KeyCode.Space, false, game)
    end)
end

local function packetFindInventoryLabel()
    if packetInventoryLabel and packetInventoryLabel.Parent then
        return packetInventoryLabel
    end
    packetInventoryLabel = nil
    for _, item in playerGui:GetDescendants() do
        if item:IsA("TextLabel") then
            local text = item.Text
            
            if text:lower():find("inventory") and text:match("(%d+)%s*/%s*(%d+)") then
                packetInventoryLabel = item
                break
            end
        end
    end
    return packetInventoryLabel
end

local packetCachedCapacity = 20
local function packetGetInventory()
    local label = packetFindInventoryLabel()
    if label then
        local count, capacity = label.Text:match("(%d+)%s*/%s*(%d+)")
        if count then
            packetCachedCapacity = tonumber(capacity) or packetCachedCapacity
            return tonumber(count), packetCachedCapacity
        end
    end
    local count = 0
    for _ in packetFishState.inv do
        count = count + 1
    end
    return count, packetCachedCapacity
end

local function packetIsActive(runId, force)
    return force or (autoFishEnabled and runId == packetFishRunId)
end

local function packetWalkTo(pos, runId, force, cancelCheck)
    for _ = 1, 5 do
        if not packetIsActive(runId, force) then return false end
        if cancelCheck and cancelCheck() then return false end
        local humanoid = packetGetHumanoid()
        local root = packetGetRoot()
        local path = PathfindingService:CreatePath({
            AgentRadius = 2,
            AgentHeight = 5,
            AgentCanJump = true,
            WaypointSpacing = 3
        })
        local ok = pcall(function()
            path:ComputeAsync(root.Position, pos)
        end)
        if ok and path.Status == Enum.PathStatus.Success then
            local waypoints = path:GetWaypoints()
            local failed = false
            for index, waypoint in ipairs(waypoints) do
                if not packetIsActive(runId, force) then return false end
                if cancelCheck and cancelCheck() then return false end
                local started = tick()
                local lastPos = root.Position
                local jumped = false
                local reached = false
                local retries = 0
                local isJump = waypoint.Action == Enum.PathWaypointAction.Jump
                while tick() - started < 6 do
                    if cancelCheck and cancelCheck() then return false end
                    humanoid:MoveTo(waypoint.Position)
                    task.wait(0.15)
                    local delta = root.Position - waypoint.Position
                    local flat = Vector3.new(delta.X, 0, delta.Z).Magnitude
                    local tolerance = index == #waypoints and 2.5 or 4
                    if isJump then
                        if flat < 2.5 and delta.Y > -1.5 then
                            reached = true
                            break
                        end
                        if not jumped and flat < 3 then
                            packetJump()
                            jumped = true
                        end
                        if delta.Y < -1.5 and flat < 3.5 and tick() - started > 1.2 and retries < 4 then
                            retries = retries + 1
                            local horizontal = Vector3.new(delta.X, 0, delta.Z)
                            local direction = horizontal.Magnitude > 0.5 and horizontal.Unit or Vector3.new(0, 0, 1)
                            humanoid:MoveTo(waypoint.Position + direction * 5)
                            task.wait(0.5)
                            humanoid:MoveTo(waypoint.Position)
                            local jumpStarted = tick()
                            while tick() - jumpStarted < 0.7 do
                                task.wait(0.1)
                                local nextDelta = root.Position - waypoint.Position
                                if Vector3.new(nextDelta.X, 0, nextDelta.Z).Magnitude < 2.8 then
                                    packetJump()
                                    break
                                end
                            end
                            started = tick()
                        end
                    elseif (flat < tolerance and math.abs(delta.Y) < 4) or (flat < 2 and delta.Y > -1.5) then
                        reached = true
                        break
                    end
                    if (root.Position - lastPos).Magnitude < 0.3 then
                        packetJump()
                        task.wait(0.3)
                    end
                    lastPos = root.Position
                end
                if not reached then
                    failed = true
                    break
                end
            end
            if not failed and (root.Position - pos).Magnitude < 7 then
                humanoid:MoveTo(root.Position)
                return true
            end
        end
        task.wait(0.5)
    end
    return (packetGetRoot().Position - pos).Magnitude < 8
end

local function packetGetFishingSpot()
    if packetReservedSpot and packetReservedSpot.Parent
    and not packetReservedSpot:GetAttribute("occupied")
    and (not packetBlockedSpots[packetReservedSpot] or packetBlockedSpots[packetReservedSpot] <= tick()) then
        return packetReservedSpot
    end
    if packetReservedSpot and packetReservedSpot.Parent then
        pcall(function() packetReservedSpot:SetAttribute("ConselfReservedBy", nil) end)
    end
    packetReservedSpot = nil

    local candidates = {}
    local map = workspace:FindFirstChild("Map")
    local miscs = map and map:FindFirstChild("Miscs")
    local points = miscs and miscs:FindFirstChild("FishingPoints")
    if not points then return nil end
    for _, spot in points:GetChildren() do
        if spot:IsA("Model") and not spot:GetAttribute("occupied") and spot:GetAttribute("spotId")
        and (not packetBlockedSpots[spot] or packetBlockedSpots[spot] <= tick())
        then
            local location = spot:GetAttribute("plrLoc")
            if location then
                candidates[#candidates + 1] = { spot = spot, distance = (packetGetRoot().Position - location.Position).Magnitude }
            end
        end
    end
    if #candidates == 0 then return nil end
    table.sort(candidates, function(a, b) return a.distance < b.distance end)
    local best = candidates[1].spot
    if best then
        packetReservedSpot = best
        pcall(function()
            best:SetAttribute("ConselfReservedBy", player.UserId)
        end)
    end
    return best
end

local function packetReleaseFishingSpot(spot)
    spot = spot or packetReservedSpot
    if spot and spot.Parent then
        pcall(function() spot:SetAttribute("ConselfReservedBy", nil) end)
    end
    if not spot or packetReservedSpot == spot then
        packetReservedSpot = nil
    end
end

if not getgenv().ConselfPacketFishHooked then
    getgenv().ConselfPacketFishHooked = true
    FishingPackets.addFish.listen(function(fish)
        getgenv().ConselfPacketFishState.inv[fish.uid] = fish.id
        task.spawn(function()
            task.wait(0.3)
            sendFishWebhook(getFishName())
        end)
    end)
    FishingPackets.removeFish.listen(function(uid)
        getgenv().ConselfPacketFishState.inv[uid] = nil
    end)
    FishingPackets.sellAllFish.listen(function(id)
        local state = getgenv().ConselfPacketFishState
        state.lastReq = id
        state.lastReqTime = tick()
        FishingPackets.sellAllFishConfirm.send(true)
    end)
    FishingPackets.sellFish.listen(function()
        FishingPackets.sellConfirm.send(true)
    end)
    FishingPackets.sellAllFishConfirm.listen(function()
        getgenv().ConselfPacketFishState.sellAck = true
    end)
    FishingPackets.beginFishing.listen(function()
        getgenv().ConselfPacketFishState.began = true
    end)
    FishingPackets.playGame.listen(function(payload)
        getgenv().ConselfPacketFishState.gameEnd = tonumber(payload.endTimestamp)
    end)
end

local packetNonFishNames = {
    Frame = true, ImageButton = true, ImageLabel = true, TextLabel = true,
    TextButton = true, ScrollingFrame = true, CanvasGroup = true,
    ViewportFrame = true, Inventory = true, Index = true, GearIndex = true,
    ItemIndex = true, Dialog = true, Speaking = true, Speaker = true
}

local function packetFindShopWindow()
    local shopLabel
    for _, item in playerGui:GetDescendants() do
        if item:IsA("TextLabel") and item.Text:find("Fishing Shop", 1, true) then
            shopLabel = item
            break
        end
    end
    local node = shopLabel
    for _ = 1, 10 do
        node = node and node.Parent
        if not node then return nil end
        for _, item in node:GetDescendants() do
            if item:IsA("GuiButton") then
                local text = item:IsA("TextButton") and item.Text or ""
                if text == "" then
                    local label = item:FindFirstChildWhichIsA("TextLabel", true)
                    text = label and label.Text or ""
                end
                if text == "Sell All" then return node end
            end
        end
    end
    return nil
end

local function packetTrackedIds()
    local ids = {}
    for _, id in packetFishState.inv do ids[id] = true end
    return ids
end

local function packetScannedIds()
    local ids = {}
    local shopWindow = packetFindShopWindow()
    if shopWindow then
        for _, item in shopWindow:GetDescendants() do
            if item:IsA("Frame") and not packetNonFishNames[item.Name]
            and item:FindFirstChildWhichIsA("ViewportFrame", true) then
                ids[item.Name] = true
            end
        end
    end
    return ids
end

local function packetSellConfirmed(id)
    local inventoryBefore = packetGetInventory()
    for _ = 1, 2 do
        packetFishState.lastReq = nil
        packetFishState.lastReqTime = 0
        packetFishState.sellAck = false
        FishingPackets.sellAllFish.send(id)
        local started = tick()
        
        while tick() - started < 0.6 do
            if packetFishState.sellAck or packetGetInventory() < inventoryBefore then
                task.wait(0.06)
                return true
            end
            task.wait(0.02)
        end
    end
    return false
end




local function packetSettleAtShop(runId, force)
    local shopPos = packetGetShopPos()
    local started = tick()
    local humanoid = packetGetHumanoid()
    local root = packetGetRoot()
    
    while packetIsActive(runId, force)
    and (root.Position - shopPos).Magnitude > 6
    and tick() - started < 1.5 do
        humanoid:MoveTo(shopPos)
        task.wait(0.1)
    end
    if not packetIsActive(runId, force) then return false end
    
    task.wait(0.2)
    return (packetGetRoot().Position - shopPos).Magnitude <= 7
end

local function packetSellAll(runId, force)
    local sellStarted = tick()
    local maxSellTime = force and 60 or 40
    local noProgressRounds = 0
    while packetIsActive(runId, force) do
        if tick() - sellStarted > maxSellTime then return false end
        local roundBefore = packetGetInventory()
        if roundBefore == 0 then return true end

        local shopPos = packetGetShopPos()
        if not packetWalkTo(shopPos, runId, force)
        or not packetSettleAtShop(runId, force) then
            noProgressRounds = noProgressRounds + 1
        else
            local ids = packetTrackedIds()
            for id in packetScannedIds() do ids[id] = true end
            if next(ids) == nil then return false end

            
            for id in ids do
                if not packetIsActive(runId, force) then return false end
                for _ = 1, 3 do
                    local countBefore = packetGetInventory()
                    if countBefore == 0 then return true end
                    packetFishState.sellAck = false
                    FishingPackets.sellAllFish.send(id)
                    local sendTime = tick()
                    while packetIsActive(runId, force)
                    and not packetFishState.sellAck
                    and tick() - sendTime < 1 do
                        task.wait(0.05)
                    end
                    task.wait(0.05)
                    if packetGetInventory() < countBefore then break end
                end
            end

            task.wait(0.3)
            if packetGetInventory() < roundBefore then
                noProgressRounds = 0
            else
                noProgressRounds = noProgressRounds + 1
            end
        end
        if noProgressRounds >= 3 then return false end
        task.wait(0.2)
    end
    return false
end

getgenv().ConselfSellFishAmount = function(runId, amount)
    amount = math.floor(tonumber(amount) or 0)
    if amount < 1 then return false, 0 end

    local currentCount, capacity = packetGetInventory()
    if currentCount <= 0 then return false, 0 end
    local target = math.min(amount, currentCount, capacity)
    if target < 1 then return false, 0 end
    if not packetWalkTo(packetGetShopPos(), runId, true) then return false, 0 end
    if not packetSettleAtShop(runId, true) then return false, 0 end

    local ids, sent = {}, {}
    for id in packetTrackedIds() do
        ids[#ids + 1] = id
        sent[id] = true
    end
    for id in packetScannedIds() do
        if not sent[id] then ids[#ids + 1] = id end
    end

    
    
    
    local sold = 0
    for _, id in ids do
        if sold >= target then break end
        local before = packetGetInventory()
        if before <= 0 then break end
        if packetSellConfirmed(id) then
            local after = packetGetInventory()
            local delta = before - after
            if delta > 0 then
                sold = sold + delta
            else
                
                sold = sold + 1
            end
            task.wait(0.15)
        else
            break
        end
    end
    return sold > 0, sold
end

local function packetReturnToFishingSpot(runId)
    for _ = 1, 3 do
        if not packetIsActive(runId) then return false end
        local spot = packetGetFishingSpot()
        if spot then
            local location = spot:GetAttribute("plrLoc")
            if location then
                local reached = packetWalkTo(location.Position, runId, false, function()
                    local unavailable = not spot.Parent or spot:GetAttribute("occupied")
                    if unavailable then packetReleaseFishingSpot(spot) end
                    return unavailable
                end)
                if reached and spot.Parent and not spot:GetAttribute("occupied")
                and (packetGetRoot().Position - location.Position).Magnitude <= 10 then
                    return true
                end
            end
            packetReleaseFishingSpot(spot)
        end
        task.wait(0.2)
    end
    return false
end

local packetResultTexts = {
    ["Fish Caught!"] = true,
    ["Fishing Failed"] = true,
    ["Fish Caught...?"] = true
}

local function packetFishOnce(spot, runId)
    if not spot or not spot.Parent or spot:GetAttribute("occupied") then
        packetReleaseFishingSpot(spot)
        return false
    end
    packetFishState.gameEnd = nil
    packetFishState.began = false
    FishingPackets.start.send(spot:GetAttribute("spotId"))
    local started = tick()
    while packetIsActive(runId) and not packetFishState.began and tick() - started < 10 do
        task.wait(0.1)
    end
    if not packetFishState.began then
        FishingPackets.quit.send()
        packetBlockedSpots[spot] = tick() + 20
        packetReleaseFishingSpot(spot)
        task.wait(0.15)
        return false
    end
    started = tick()
    while packetIsActive(runId) and not packetFishState.gameEnd and tick() - started < 60 do
        task.wait(0.1)
    end
    if not packetFishState.gameEnd then
        FishingPackets.quit.send()
        packetBlockedSpots[spot] = tick() + 20
        packetReleaseFishingSpot(spot)
        task.wait(1)
        return false
    end
    while packetIsActive(runId) and workspace:GetServerTimeNow() < packetFishState.gameEnd - 0.35 do
        task.wait(0.08)
    end
    if packetIsActive(runId) then
        FishingPackets.gameResult.send(true)
        packetBlockedSpots[spot] = nil
        packetReleaseFishingSpot(spot)
        task.wait(1.5)
        return true
    end
    packetBlockedSpots[spot] = tick() + 20
    packetReleaseFishingSpot(spot)
    return false
end

local function stopPacketFishing()
    autoFishEnabled = false
    packetFishRunId = packetFishRunId + 1
    packetReleaseFishingSpot()
    pcall(function() FishingPackets.quit.send() end)
    getgenv().ConselfShowDynamicIsland("AUTO FISH", "Disabled")
end

local function startPacketFishing()
    packetFishRunId = packetFishRunId + 1
    local runId = packetFishRunId
    getgenv().ConselfShowDynamicIsland("AUTO FISH", "Enabled")
    task.spawn(function()
        while packetIsActive(runId) do
            local interface = playerGui:FindFirstChild("MainInterface")
            if interface then
                for _, child in interface:GetChildren() do
                    if child:IsA("ImageLabel") and child.Visible then
                        for _, item in child:GetDescendants() do
                            if item:IsA("TextLabel") and packetResultTexts[item.Text]
                            and item.TextTransparency < 0.5 then
                                child.Visible = false
                                break
                            end
                        end
                    end
                end
            end
            task.wait(0.4)
        end
    end)
    task.spawn(function()
        while packetIsActive(runId) do
            local count, capacity = packetGetInventory()
            local configuredAmount = math.clamp(math.floor(tonumber(getgenv().ConselfSellAmount) or capacity), 1, capacity)
            local amountLoopEnabled = getgenv().ConselfSellAmountLoopEnabled == true
            if (amountLoopEnabled and count >= configuredAmount) or count >= capacity then
                local sold
                if amountLoopEnabled then
                    sold = getgenv().ConselfSellFishAmount(runId, configuredAmount)
                else
                    sold = packetSellAll(runId, false)
                end
                if packetIsActive(runId) then
                    packetReturnToFishingSpot(runId)
                    if not sold then task.wait(2.5) end
                end
            else
                local spot = packetGetFishingSpot()
                if spot then
                    local location = spot:GetAttribute("plrLoc")
                    if location and (packetGetRoot().Position - location.Position).Magnitude > 7 then
                        packetWalkTo(location.Position, runId, false, function()
                            local unavailable = not spot.Parent or spot:GetAttribute("occupied")
                            if unavailable then packetReleaseFishingSpot(spot) end
                            return unavailable
                        end)
                    end
                    if packetIsActive(runId)
                    and spot.Parent
                    and not spot:GetAttribute("occupied")
                    and location
                    and (packetGetRoot().Position - location.Position).Magnitude <= 10 then
                        packetFishOnce(spot, runId)
                    else
                        if not spot.Parent or spot:GetAttribute("occupied") then
                            packetReleaseFishingSpot(spot)
                        end
                        task.wait(0.15)
                    end
                else
                    task.wait(0.5)
                end
            end
            task.wait(0.5)
        end
    end)
end

local Window = Fluent:CreateWindow({
    Title = "sol rng recode ",
    SubTitle = "当前注入器: " .. executor,
    TabWidth = 160,
    Size = UDim2.fromOffset(580, 460),
    Acrylic = true,
    Theme = "Amethyst",
    MinimizeKey = Enum.KeyCode.LeftControl,
    Icon = LOGO_URL
})

local Tabs = {
    Announcement = Window:AddTab({ Title = "公告", Icon = "bell" }),
    Fish = Window:AddTab({ Title = "fish", Icon = "anchor" }),
    Potion = Window:AddTab({ Title = "药水", Icon = "flask-conical" }),
    Summer = Window:AddTab({ Title = "summer", Icon = "flame" }),
    Merchant = Window:AddTab({ Title = "商人", Icon = "shopping-cart" }),
    SeasonPass = Window:AddTab({ Title = "赛季通行证", Icon = "star" }),
    Misc = Window:AddTab({ Title = "misc", Icon = "boxes" }),
    Webhook = Window:AddTab({ Title = "Webhook 通知", Icon = "globe" }),
    Settings = Window:AddTab({ Title = "设置", Icon = "settings" })
}

local Options = Fluent.Options

Tabs.Announcement:AddParagraph({
    Title = "公告",
    Content = "加载成功\n\n脚本修复所有钓鱼卖鱼bug"
})

local function registerPositionConn()
    local _, _, parent = findCloseButton()
    if positionConn and positionTarget == parent and parent and parent.Parent then return end
    if positionConn then positionConn:Disconnect(); positionConn = nil end
    positionTarget = nil
    if not parent or not parent.Parent then return end
    positionTarget = parent
    local wasHidden = parent.Position.Y.Scale > 0.6
    positionConn = parent:GetPropertyChangedSignal("Position"):Connect(function()
        if not autoFishEnabled then return end
        pcall(function()
            local yScale = parent.Position.Y.Scale
            if yScale > 0.6 then wasHidden = true end
            if wasHidden and math.abs(yScale - 0.5) < 0.01 and not rewardHandled then
                wasHidden = false
                rewardHandled = true
                minigameActive = false
                mouseReady = false
                lastFishProgress = tick()
                task.spawn(function()
                    pcall(function()
                        local fishName = getFishName()
                        task.spawn(function() sendFishWebhook(fishName) end)
                        local _, closeBtn = findCloseButton()
                        task.wait(2)
                        if closeBtn then
                            clickGuiButton(closeBtn)
                        end
                        task.wait(2)
                    end)
                    rewardHandled = false
                    if autoFishEnabled then findAndClickFish() end
                end)
            end
        end)
    end)
end

local function startAutoFish()
    pcall(function() moveTo(fishingPos) end)
    task.wait(0.5)

    if childAddedConn and (not childAddedTarget or not childAddedTarget.Parent) then
        childAddedConn:Disconnect()
        childAddedConn = nil
        childAddedTarget = nil
    end

    if not childAddedConn then
        for _, frame in ipairs(MainInterface:GetChildren()) do
            if frame:IsA("Frame") then
                for _, child in ipairs(frame:GetChildren()) do
                    if child:IsA("UIListLayout")
                    and child.FillDirection == Enum.FillDirection.Vertical
                    and child.VerticalAlignment == Enum.VerticalAlignment.Bottom then
                        childAddedTarget = frame
                        childAddedConn = frame.ChildAdded:Connect(function(newChild)
                            if not autoFishEnabled or isBusy then return end
                            if newChild:IsA("Frame") then
                                task.wait()
                                pcall(function()
                                    for _, c in ipairs(newChild:GetChildren()) do
                                        if c:IsA("Frame") then
                                            for _, c2 in ipairs(c:GetChildren()) do
                                                if c2:IsA("Frame") then
                                                    local bc = c2.BackgroundColor3
                                                    if math.round(bc.R*255) == 255
                                                    and math.round(bc.G*255) == 97
                                                    and math.round(bc.B*255) == 97 then
                                                        isBusy = true
                                                        stopAutoFish()
                                                        if childAddedConn then childAddedConn:Disconnect() childAddedConn = nil end
                                                        Fluent:Notify({
                                                            Title = "仓库已满",
                                                            Content = "",
                                                            Duration = 5
                                                        })
                                                        task.spawn(function()
                                                            local called, sold = pcall(sellAllFish)
                                                            local ok = called and sold
                                                            isBusy = false
                                                            if ok then
                                                                Fluent:Notify({
                                                                    Title = "卖鱼完成",
                                                                    Content = "",
                                                                    Duration = 5
                                                                })
                                                            end
                                                            autoFishEnabled = true
                                                            pcall(function()
                                                                Options.AutoFish:SetValue(true)
                                                            end)
                                                            task.spawn(startAutoFish)
                                                        end)
                                                    end
                                                end
                                            end
                                        end
                                    end
                                end)
                            end
                        end)
                        break
                    end
                end
            end
        end
    end

    registerPositionConn()
    lastFishProgress = tick()
    lastRecoveryCheck = 0

    if heartbeatConn then heartbeatConn:Disconnect(); heartbeatConn = nil end
    heartbeatConn = RunService.Heartbeat:Connect(function()
        if not autoFishEnabled or rewardHandled then return end
        pcall(function()
            local now = tick()

            if now - lastRecoveryCheck >= RECOVERY_INTERVAL then
                lastRecoveryCheck = now
                registerPositionConn()

                if childAddedTarget and not childAddedTarget.Parent then
                    if childAddedConn then childAddedConn:Disconnect() end
                    childAddedConn = nil
                    childAddedTarget = nil
                end

                if not minigameActive and not rewardHandled and not isBusy
                and now - lastFishProgress >= STALL_TIMEOUT then
                    lastFishProgress = now
                    task.spawn(findAndClickFish)
                end
            end

            local green, fish = getMinigameElements()

            if not green or not fish then
                if minigameActive then
                    minigameActive = false
                    mouseReady = false
                    hookedGreenZone = nil
                end
                return
            end

            if not green.Visible or not fish.Visible then
                if minigameActive then
                    minigameActive = false
                    mouseReady = false
                    hookedGreenZone = nil
                end
                return
            end

            if green.AbsoluteSize.X < 1 or fish.AbsoluteSize.X < 1 then return end

            if not minigameActive then
                minigameActive = true
                mouseReady = true
                fishFinishRequested = false
                lastFishProgress = now
                task.spawn(installMinigameSuccessHook)
                task.spawn(dumpRuntimeCandidates)
                return
            end
            lastFishProgress = now

        end)
    end)

    findAndClickFish()
end

do
    AutoFishToggle = Tabs.Fish:AddToggle("AutoFish", {
        Title = "自动钓鱼",
        Description = "",
        Default = false
    })
    AutoFishToggle:OnChanged(function()
        autoFishEnabled = Options.AutoFish.Value
        if autoFishEnabled then
            startPacketFishing()
        else
            stopPacketFishing()
        end
    end)

    Tabs.Fish:AddButton({
        Title = "手动卖鱼",
        Description = "",
        Callback = function()
            task.spawn(function()
                local wasRunning = autoFishEnabled
                if wasRunning then stopPacketFishing() end
                pcall(function() packetSellAll(packetFishRunId, true) end)
                if wasRunning then
                    autoFishEnabled = true
                    pcall(function() Options.AutoFish:SetValue(true) end)
                    startPacketFishing()
                end
            end)
        end
    })

    local _, sellCapacity = packetGetInventory()
    getgenv().ConselfSellAmount = math.clamp(math.floor(tonumber(getgenv().ConselfSellAmount) or 1), 1, sellCapacity)
    getgenv().ConselfSellAmountLoopEnabled = getgenv().ConselfSellAmountLoopEnabled == true
    Tabs.Fish:AddInput("SellFishAmount", {
        Title = ("自定义卖鱼数量 / %d"):format(sellCapacity),
        Placeholder = ("1 - %d"):format(sellCapacity),
        Default = tostring(getgenv().ConselfSellAmount),
        Numeric = true,
        Finished = true,
        Callback = function(value)
            local _, capacity = packetGetInventory()
            getgenv().ConselfSellAmount = math.clamp(math.floor(tonumber(value) or 1), 1, capacity)
        end
    })

    SellAmountLoopToggle = Tabs.Fish:AddToggle("SellAmountLoop", {
        Title = "自定义数量卖鱼",
        Description = "",
        Default = getgenv().ConselfSellAmountLoopEnabled
    })
    SellAmountLoopToggle:OnChanged(function()
        getgenv().ConselfSellAmountLoopEnabled = Options.SellAmountLoop.Value
        local _, capacity = packetGetInventory()
        getgenv().ConselfSellAmount = math.clamp(getgenv().ConselfSellAmount, 1, capacity)
        getgenv().ConselfShowDynamicIsland("SELL LOOP", getgenv().ConselfSellAmountLoopEnabled
            and (("Every %d / %d fish"):format(getgenv().ConselfSellAmount, capacity)) or "Disabled")
    end)

    
    do
        local controllerEnabled = false
        local controllerThread = nil
        local CTRL_ITEMS = { "Biome Randomizer", "Strange Controller" }
        local DEFAULT_CTRL_CD = 600  
        local CTRL_SCAN_INTERVAL = 30
        local CTRL_SEND_GAP = 2
        local CTRL_MIN_SEND_INTERVAL = 30
        local ctrlCdUntil = {}
        local ctrlReady = {}
        local ctrlLastSendAt = 0
        for _, it in ipairs(CTRL_ITEMS) do ctrlCdUntil[it] = 0 end

        
        local ctrlPktOk, ctrlPkt = pcall(function() return require(ReplicatedStorage.Packets.Inventory) end)
        local ctrlOriginal = nil
        if ctrlPktOk and type(ctrlPkt) == "table" and ctrlPkt.UseItem and ctrlPkt.UseItem.send then
            ctrlOriginal = ctrlPkt.UseItem.send
        end

        local function ctrlSendItem(item, amount)
            amount = amount or 1
            if not ctrlOriginal then return false end
            local ok = pcall(function() ctrlOriginal({ itemName = item, amount = amount }) end)
            return ok
        end

        
        local function ctrlScanCd()
            local pg = player:FindFirstChild("PlayerGui")
            if not pg then return nil end
            for _, obj in ipairs(pg:GetDescendants()) do
                if obj:IsA("TextLabel") or obj:IsA("TextButton") then
                    local txt = obj.Text or ""
                    local low = string.lower(txt)
                    if #txt >= 3 and string.find(low, "cool", 1, true)
                    and string.find(low, "down", 1, true) then
                        for _, item in ipairs(CTRL_ITEMS) do
                            if string.find(low, string.lower(item), 1, true) then
                                local secs = string.match(low, "cool%s*down%s*(%d+)")
                                          or string.match(low, "(%d+)%s*left")
                                          or string.match(low, "(%d+)")
                                local n = tonumber(secs)
                                if n and n > 0 then
                                    return item, n
                                end
                            end
                        end
                    end
                    if string.find(low, "ready", 1, true) or string.find(low, "available", 1, true) then
                        for _, item in ipairs(CTRL_ITEMS) do
                            if string.find(low, string.lower(item), 1, true) then return item, 0 end
                        end
                    end
                end
            end
            return nil
        end

        local function setCtrlPara(text)
            
        end

        local function ctrlLoop()
            if not ctrlOriginal then
                controllerEnabled = false
                setCtrlPara("Inventory.UseItem 不可用")
                return
            end
            local nextScanAt = 0
            local nextSendAt = 0
            while controllerEnabled do
                local now = tick()

                if now >= nextScanAt then
                    nextScanAt = now + CTRL_SCAN_INTERVAL
                    local cdItem, secs = ctrlScanCd()
                    if cdItem and secs then
                        ctrlCdUntil[cdItem] = now + secs
                        ctrlReady[cdItem] = true
                    end
                end

                for _, item in ipairs(CTRL_ITEMS) do
                    if ctrlReady[item] and now >= nextSendAt and now >= ctrlCdUntil[item]
                    and now - ctrlLastSendAt >= CTRL_MIN_SEND_INTERVAL then
                        local sent = ctrlSendItem(item, 1)
                        ctrlLastSendAt = now
                        ctrlReady[item] = false
                        ctrlCdUntil[item] = now + DEFAULT_CTRL_CD
                        for _, lockedItem in ipairs(CTRL_ITEMS) do
                            ctrlCdUntil[lockedItem] = now + DEFAULT_CTRL_CD
                            ctrlReady[lockedItem] = sent
                        end
                        nextSendAt = now + CTRL_SEND_GAP
                        for _ = 1, 4 do
                            if not controllerEnabled then break end
                            local cdi, cds = ctrlScanCd()
                            if cdi and cds then
                                ctrlCdUntil[cdi] = tick() + cds
                                ctrlReady[cdi] = true
                            end
                            if cdi == item then
                                break
                            end
                            task.wait(0.25)
                        end
                        if not sent then
                            ctrlReady[item] = false
                            ctrlCdUntil[item] = tick() + 60
                        end
                        break 
                    end
                end

                
                local maxRemain = 0
                for _, item in ipairs(CTRL_ITEMS) do
                    local rem = ctrlCdUntil[item] - now
                    if rem > maxRemain then maxRemain = rem end
                end
                if maxRemain <= 0 then
                    setCtrlPara("还剩 0 秒")
                else
                    setCtrlPara(("还剩 %d 秒"):format(math.ceil(maxRemain)))
                end
                task.wait(0.5)
            end
        end

        CtrlToggle = Tabs.Fish:AddToggle("AutoController", {
            Title = "自动遥控器",
            Description = "",
            Default = false
        })
        CtrlToggle:OnChanged(function()
            controllerEnabled = Options.AutoController.Value
            if controllerEnabled then
                if not controllerThread or coroutine.status(controllerThread) == "dead" then
                    controllerThread = task.spawn(ctrlLoop)
                end
                setCtrlPara("运行中")
            else
                setCtrlPara("已停止")
            end
        end)
    end

    
    
    
    do
        local merchantEnabled = false
        local merchantThread = nil
        local MERCHANT_BUY_INTERVAL = 1.5
        local MERCHANT_CFREE_TP = false
        local merchantCatalog = {}
        merchantSelectDropdown = nil
        local merchantSpawnPending = false
        local merchantSpawnData = nil
        local merchantSpawnConn = nil

        local function setMPara(t)
            
        end

        
        local KNOWN_MERCHANT_ITEMS = {
            "Speed Potion","Speed Potion L","Speed Potion XL",
            "Mixed Potion",
            "Lucky Potion","Lucky Potion L","Lucky Potion XL",
            "Fortune Spoid I","Fortune Spoid II","Fortune Spoid III",
            "Gear A","Gear B",
            "Lucky Penny",
            "Void Coin",
            "Curruptaine",
            "Wind Essence",
            "Rainy Bottle",
            "Eternal Flame",
            "Piece of Star",
            "Icicle",
            "Random Potion Sack",
            "Stella's Star",
            "Heavenly Potion I","Heavenly Potion II",
            "Rune of Wind","Rune of Frost","Rune of Rainstorm",
            "Rune of Hell","Rune of Galaxy","Rune of Corruption",
            "Rune of Nothing","Rune of Everything",
            "Strange Potion I","Strange Potion II",
            "Stella's Candle",
            "Oblivion Potion"
        }

        local function ensureCaptureHook() end

        

        local MerchantRemote = nil
        local function ensureMerchantRemote()
            if MerchantRemote and MerchantRemote.Parent then return MerchantRemote end
            local remoteRoot = ReplicatedStorage:FindFirstChild("Remote")
            MerchantRemote = remoteRoot and remoteRoot:FindFirstChild("Merchant") or nil
            return MerchantRemote
        end

        local function prodName(p)
            return tostring(p.ProductName or p.product_name or p.Name or p.name or ("#" .. (p.Index or p.index or "?")))
        end

        local function extractProductList(info)
            if type(info) ~= "table" then return nil, nil end
            
            if type(info.product_list) == "table" then
                return info.product_list, info.merchant_id
            end
            
            for k, v in pairs(info) do
                if type(v) == "table" and type(v.product_list) == "table" then
                    return v.product_list, k
                end
            end
            
            if info[1] and (info[1].ProductName or info[1].Index or info[1].index) then
                return info, nil
            end
            
            for _, v in pairs(info) do
                if type(v) == "table" then
                    for _, item in pairs(v) do
                        if type(item) == "table" and (item.ProductName or item.Index or item.index) then
                            return v, nil
                        end
                    end
                end
            end
            return nil, nil
        end

        local function getMerchantInfo()
            return merchantSpawnData
        end

        local function getActiveMerchant()
            local info = getMerchantInfo()
            if not info then return nil, nil end
            local productList, merchantId = extractProductList(info)
            if not productList then return nil, nil end
            return merchantId, productList
        end

        local function findMerchantModel()
            for _, m in ipairs(workspace:GetDescendants()) do
                if m:IsA("Model") and m.Name:match("^[%x%-]+$") and #m.Name > 20
                and m:FindFirstChildOfClass("Humanoid") then
                    local root = m:FindFirstChild("HumanoidRootPart") or m:FindFirstChild("Torso", true)
                    local prompt = root and root:FindFirstChildWhichIsA("ProximityPrompt", true)
                    if prompt and prompt.ObjectText ~= "" then return m, prompt.ObjectText end
                end
            end
            return nil
        end

        local function bindMerchantSpawned()
            if merchantSpawnConn then return true end
            local mr = ensureMerchantRemote()
            local spawned = mr and mr:FindFirstChild("MerchantSpawned")
            if not (spawned and spawned:IsA("RemoteEvent")) then return false end
            merchantSpawnConn = spawned.OnClientEvent:Connect(function(...)
                merchantSpawnPending = true
                local args = {...}
                merchantSpawnData = #args == 1 and args[1] or args
                _G._lastMerchantSpawn = args
            end)
            return true
        end

        local function teleportToMerchant()
            local model = findMerchantModel()
            if not model then return false, "找不到商人模型" end
            local char = player.Character
            local hrp = char and char:FindFirstChild("HumanoidRootPart")
            local hum = char and char:FindFirstChildOfClass("Humanoid")
            if not (hrp and hum) then return false, "角色未加载" end

            if MERCHANT_CFREE_TP then
                hrp.CFrame = model:GetPivot() * CFrame.new(0, 0, 6)
                return true, "已"
            end
            local reached = packetWalkTo(model:GetPivot().Position, packetFishRunId, true)
            return reached, reached and "已走到商人" or "无法到达商人"
        end

        

        local function flattenCatalog()
            local out, seen = {}, {}
            for _, nm in ipairs(KNOWN_MERCHANT_ITEMS) do
                if not seen[nm] then seen[nm] = true; table.insert(out, nm) end
            end
            for _, items in pairs(merchantCatalog) do
                for _, nm in ipairs(items) do
                    if not seen[nm] then seen[nm] = true; table.insert(out, nm) end
                end
            end
            return out
        end

        local function refreshMerchantDropdown(names)
            if not merchantSelectDropdown then return end
            pcall(function() merchantSelectDropdown:SetOptions(names) end)
        end

        local function onMerchantDetected(productList, merchantName)
            local names = {}
            for _, p in pairs(productList) do
                local nm = prodName(p)
                if nm ~= "" and nm ~= "#?" then table.insert(names, nm) end
            end
            if merchantName and merchantName ~= "" and merchantName ~= "HoodedFigure" then
                merchantCatalog[merchantName] = names
            end
            refreshMerchantDropdown(flattenCatalog())
            print("[AutoMerchant] 商人 " .. tostring(merchantName or "?") .. " 商品：" .. table.concat(names, ", "))
        end

        local function readSelectedMerchantItems()
            local result = {}
            local ok, opt = pcall(function() return Options and Options["MerchantBuySelect"] end)
            if ok and opt and opt.Value ~= nil then
                local v = opt.Value
                if type(v) == "table" then
                    for k, val in pairs(v) do
                        if type(k) == "string" and val == true then result[k] = true
                        elseif type(val) == "string" then result[val] = true end
                    end
                elseif type(v) == "string" and v ~= "" then result[v] = true end
            end
            return result
        end

        

        local function autoBuyAll(productList, merchantId)
            local ok, Pkt = pcall(function() return require(ReplicatedStorage.Packets.Merchant) end)
            if not (ok and Pkt and Pkt.Purchase and Pkt.Purchase.send) then
                return false, "Merchant.Purchase 不可用（ByteNet 未就绪）"
            end
            if not productList then return false, "商品列表为空/结构未知" end

            local selectedSet = readSelectedMerchantItems()
            local hasSel = (next(selectedSet) ~= nil)
            local function matchSel(prod) if not hasSel then return true else return selectedSet[prodName(prod)] == true end end

            local HttpService = game:GetService("HttpService")
            local bought, failed, skipped = 0, 0, 0

            print("[AutoMerchant] 当前商人商品清单：")
            for idx, p in pairs(productList) do print("  - " .. prodName(p) .. "  [UID=" .. tostring(idx) .. "]") end

            for idx, prod in pairs(productList) do
                if matchSel(prod) then
                    local productUID = tostring(idx)            
                    local amount = 1
                    local rayId = HttpService:GenerateGUID(false)
                    local sOk = pcall(function()
                        Pkt.Purchase.send({ RayId = rayId, ProductUID = productUID, Amount = amount })
                    end)
                    if sOk then bought = bought + 1 else failed = failed + 1 end
                    task.wait(MERCHANT_BUY_INTERVAL + math.random() * 0.5)
                else skipped = skipped + 1 end
            end
            local extra = hasSel and (" 跳过=" .. skipped) or ""
            return true, ("购买完成 成功=" .. bought .. " 失败=" .. failed .. extra)
        end

        local function merchantLoop()
            
            task.spawn(function()
                task.wait(3)
                if merchantEnabled and not merchantSpawnPending then
                    local mdl = findMerchantModel()
                    if mdl then merchantSpawnPending = true end
                end
            end)

            while merchantEnabled do
                bindMerchantSpawned()
                if not merchantSpawnPending then
                    task.wait(1)   
                else
                    merchantSpawnPending = false
                    setMPara("检测到商人，正在传送...")
                    local tpOk, tpMsg = teleportToMerchant(); setMPara(tpMsg)
                    if tpOk then
                        pcall(function()
                            local mr = ensureMerchantRemote()
                            if mr and mr:FindFirstChild("MerchantOpened") then mr.MerchantOpened:FireServer() end
                        end)
                        task.wait(0.5)
                        local mid, plist = getActiveMerchant()
                        if plist then
                            local mname = tostring(mid or "")
                            pcall(function()
                                local _, displayName = findMerchantModel()
                                if displayName and displayName ~= "" then mname = displayName end
                            end)
                            onMerchantDetected(plist, mname)
                            local ok2, msg = autoBuyAll(plist, mid); setMPara(msg)
                        else setMPara("获取商人信息失败") end
                    end
                    setMPara("本次处理完成，等待下次刷新...")
                    task.wait(5)   
                end
            end
            setMPara("已停止")
        end

        
        pcall(bindMerchantSpawned)

        

        MerchantToggle = Tabs.Merchant:AddToggle("AutoMerchant", {
            Title = "自动商人",
            Description = "自动卖选择的物品 有些东西现需要找小丑兑换 懒得改了",
            Default = false
        })
        MerchantToggle:OnChanged(function()
            merchantEnabled = Options.AutoMerchant.Value; ensureCaptureHook()
            if merchantEnabled then
                if not merchantThread or coroutine.status(merchantThread) == "dead" then merchantThread = task.spawn(merchantLoop) end
                setMPara("运行中...")
            else setMPara("已停止") end
        end)

        merchantSelectDropdown = Tabs.Merchant:AddDropdown("MerchantBuySelect", {
            Title = "要买的商品（勾选）",
            Description = "预置 Mari/Jester/Rin 全部已知商品，启动即可勾选。都不勾=全部买。",
            Values = KNOWN_MERCHANT_ITEMS, Multi = true, Default = {}, Callback = function() end
        })

        Tabs.Merchant:AddButton({
            Title = "刷新当前商人商品", Description = "点此重新读取当前商人",
            Callback = function()
                local info = getMerchantInfo()
                if info then
                    local plist, mid = extractProductList(info)
                    if plist then onMerchantDetected(plist, tostring(mid or "")); setMPara("已刷新商品列表")
                    else setMPara("商品列表为空") end
                else setMPara("当前没有商人") end
            end
        })

        Tabs.Merchant:AddParagraph({ Title = "使用说明", Content = "不要点击刷新商人 会被踹" })

        
        
        if Options.AutoMerchant and Options.AutoMerchant.Value then
            task.spawn(function()
                task.wait(3)
                merchantEnabled = true
                if not merchantThread or coroutine.status(merchantThread) == "dead" then
                    merchantThread = task.spawn(merchantLoop)
                end
                setMPara("已自动恢复运行")
            end)
        end
    end



    local potionAutoEnabled = false
    local selectedWeathers = {}    
    local selectedPotion = "Heavenly Potion"
    local potionUseAmount = 1          
    local lastPotionBiome = ""
    local lastPotionSendAt = 0
    local POTION_SEND_INTERVAL = 30
    local potionWatchThread = nil
    local potionConn = nil

    local function cleanBiome(raw)
        return tostring(raw or "")
            :gsub("<[^>]+>", "")
            :gsub("[%[%]]", "")
            :gsub("^%s+", "")
            :gsub("%s+$", "")
    end

    local BIOME_ALIASES = {
        ["SAND STORM"] = "SANDSTORM",
        ["CORRUPTED"] = "CORRUPTION",
        ["PUMPKINMOON"] = "PUMPKIN MOON",
    }

    local function normalizeBiome(raw)
        local name = cleanBiome(raw):upper()
        return BIOME_ALIASES[name] or name
    end

    
    local function discoverOfficialBiomes()
        local found = {}
        local ignored = {
            NAME = true, DATA = true, CONFIG = true, SETTINGS = true,
            CHANCE = true, DURATION = true, COLOR = true, IMAGE = true,
            ENABLED = true, DEFAULT = true, MUSIC = true, SOUND = true,
        }
        local function add(raw)
            local name = normalizeBiome(raw)
            if #name >= 2 and #name <= 40 and not ignored[name]
            and name:match("^[%w _%-]+$") then found[name] = true end
        end
        for _, root in ipairs(ReplicatedStorage:GetDescendants()) do
            local low = root.Name:lower()
            if (low:find("biome", 1, true) or low:find("weather", 1, true))
            and not root:IsA("ModuleScript") then
                for _, item in ipairs(root:GetDescendants()) do
                    if item:IsA("StringValue") then
                        add(item.Value)
                    elseif item:IsA("Folder") or item:IsA("Configuration") then
                        add(item.Name)
                    end
                    for _, attributeName in ipairs({"Biome", "BiomeName", "Weather", "WeatherName", "Name"}) do
                        local value = item:GetAttribute(attributeName)
                        if type(value) == "string" then add(value) end
                    end
                end
            end
        end
        local result = {}
        for name in pairs(found) do result[#result + 1] = name end
        table.sort(result)
        if #result == 0 then
            
            result = {
                "NORMAL", "WINDY", "RAINY", "SNOWY", "SANDSTORM",
                "HELL", "STARFALL", "CORRUPTION", "NULL", "GLITCHED",
                "DREAMSPACE", "GRAVEYARD", "PUMPKIN MOON", "HEAVEN",
                "HOLLOWED", "CYBERSPACE",
            }
        end
        return result
    end

    local KNOWN_BIOMES = discoverOfficialBiomes()
    local knownSet = {}
    for _, b in ipairs(KNOWN_BIOMES) do knownSet[b] = true end

    local function parseWeatherDropdownValue(value, target)
        target = target or selectedWeathers
        local t = type(value)
        if t == "table" then
            for k, v in pairs(value) do
                local name = type(k) == "string" and v == true and normalizeBiome(k)
                    or type(v) == "string" and normalizeBiome(v) or nil
                if name and knownSet[name] then target[name] = true end
            end
        elseif t == "string" and value ~= "" then
            for part in value:gmatch("[^,;]+") do
                local name = normalizeBiome(part)
                if knownSet[name] then target[name] = true end
            end
        end
    end

    Tabs.Potion:AddParagraph({
        Title = "自动使用药水",
        Content = "在你选择天气下自动开天堂"
    })

    PotionAutoToggle = Tabs.Potion:AddToggle("PotionAuto", {
        Title = "自动使用药水",
        Description = "",
        Default = false
    })

    local potionCurrentWeatherPara = Tabs.Potion:AddParagraph({
        Title = "当前天气",
        Content = ""
    })

    Tabs.Potion:AddDropdown("PotionWeatherSelect", {
        Title = "选择天气",
        Values = KNOWN_BIOMES,
        Multi = true,
        Default = {},
        Callback = function(value)
            selectedWeathers = {}
            parseWeatherDropdownValue(value, selectedWeathers)
        end
    })

    Tabs.Potion:AddDropdown("PotionSelect", {
        Title = "药水 以后会更新更多",
        Values = { "Heavenly Potion" },
        Default = "Heavenly Potion",
        Callback = function(value)
            selectedPotion = value or "Heavenly Potion"
        end
    })

    Tabs.Potion:AddInput("PotionUseAmount", {
        Title = "开药水数量",
        Description = "自定义每次开天堂药水数量（默认1瓶）",
        Placeholder = "1 - 999",
        Default = "1",
        Numeric = true,
        Finished = true,
        Callback = function(value)
            potionUseAmount = math.clamp(math.floor(tonumber(value) or 1), 1, 999)
        end
    })

    local potionTargetWeathersPara = Tabs.Potion:AddParagraph({
        Title = "已选触发天气",
        Content = "无"
    })

    local function getInventoryItemAmount(name)
        local best = 0
        for _, label in ipairs(playerGui:GetDescendants()) do
            if (label:IsA("TextLabel") or label:IsA("TextButton")) and label.Text == name then
                local button = label.Parent
                for _ = 1, 6 do
                    if not button or button == playerGui then break end
                    if button:IsA("GuiButton") then break end
                    button = button.Parent
                end
                if button and button:IsA("GuiButton") then
                    local amount, shopEntry = nil, false
                    local container = button.Parent or button
                    for _, item in ipairs(container:GetDescendants()) do
                        if item:IsA("TextLabel") or item:IsA("TextButton") then
                            local text = tostring(item.Text or "")
                            if text:find("Sold Out", 1, true) or text:find("Coming Soon", 1, true) then
                                shopEntry = true
                            end
                            local rawAmount = text:match("^[xX]([%d,]+)$")
                            if rawAmount then amount = tonumber(rawAmount:gsub(",", "")) end
                        end
                    end
                    if not shopEntry and amount and amount > best then best = amount end
                end
            end
        end
        return best
    end

        local function usePotionItem(name)
        local available = getInventoryItemAmount(name)
        local amount = available > 0 and math.min(potionUseAmount, available) or potionUseAmount
        local ok, res = pcall(function()
            local Inv = require(ReplicatedStorage.Packets.Inventory)
            return Inv.UseItem.send({ itemName = name, amount = amount })
        end)
        if not ok then return false, res end
        if res == false then return false, "rejected" end
        return true, res
    end

    
    local function isKnownBiomeName(s)
        return knownSet[normalizeBiome(s)] == true
    end

    
    
        local function findWeatherLabel()
        local pg = game:GetService("Players").LocalPlayer:FindFirstChild("PlayerGui")
        if not pg then return nil end

        local function scoreLabel(child)
            local raw = child.Text or ""
            local norm = normalizeBiome(raw)
            if norm == "" then return nil end
            if not isKnownBiomeName(raw) and not raw:match("%b[]") then return nil end

            local lname = child.Name:lower()
            local parent = child.Parent
            local pname = (parent and parent.Name or ""):lower()
            local cleanRawLower = cleanBiome(raw):lower()

            local score = 0
            
            if raw:find("%[") and raw:find("%]") then score = score + 200 end
            
            if lname:find("biome") or lname:find("weather") or lname:find("world") then score = score + 80 end
            if pname:find("biome") or pname:find("weather") or pname:find("world") then score = score + 50 end
            
            if pname:find("inventory") or pname:find("shop") or pname:find("store") or pname:find("aura")
               or pname:find("trade") or pname:find("chat") or pname:find("list") or pname:find("emote") then
                score = score - 200
            end
            
            if not child:IsA("TextButton") then score = score + 20 end
            
            score = score + math.max(0, 40 - #raw)
            
            if cleanRawLower ~= norm:lower() then score = score - 80 end

            return score
        end

        local best = nil
        local bestScore = -9999
        for _, gui in ipairs(pg:GetChildren()) do
            if gui:IsA("ScreenGui") then
                for _, child in ipairs(gui:GetDescendants()) do
                    if child:IsA("TextLabel") or child:IsA("TextButton") then
                        local sc = scoreLabel(child)
                        if sc and sc > bestScore then
                            bestScore = sc
                            best = child
                        end
                    end
                end
            end
        end
        
        if bestScore < 70 then return nil end
        return best
    end

    
    local function getLabelBiome()
        if biomeLabel and biomeLabel.Parent then
            local raw = biomeLabel.Text or ""
            local norm = normalizeBiome(raw)
            if knownSet[norm] then return norm, "MainInterface", raw end
        end
        local lbl = findWeatherLabel()
        if lbl then
            local raw = lbl.Text or ""
            local parentName = lbl.Parent and lbl.Parent.Name or "?"
            local src = "UI:" .. lbl.Name .. "@" .. parentName
            return normalizeBiome(raw), src, raw
        end
        return "", "失败", ""
    end

    
    local function getCurrentWeather()
        return getLabelBiome()
    end

    local function setPara(para, text)
        pcall(function()
            if para.SetContent then para:SetContent(text) end
            if para.SetDesc then para:SetDesc(text) end
        end)
    end

    
    local function readSelectedWeathers()
        local result = {}
        local ok, opt = pcall(function()
            return Options and Options["PotionWeatherSelect"]
        end)
        if ok and opt and opt.Value ~= nil then
            parseWeatherDropdownValue(opt.Value, result)
        else
            for name in pairs(selectedWeathers) do result[name] = true end
        end
        return result
    end

    local function updateTargetList()
        local list = {}
        local current = readSelectedWeathers()
        for w, _ in pairs(current) do
            if type(w) == "string" and w ~= "" then list[#list+1] = w end
        end
        table.sort(list)
        setPara(potionTargetWeathersPara, #list > 0 and table.concat(list, ", ") or "无")
    end

    local function updateStatus(info, raw)
        
    end

    local function tryUsePotion(raw)
        local key = normalizeBiome(raw)
        if key ~= "" then
            setPara(potionCurrentWeatherPara, key)
        end
        if not potionAutoEnabled then
            updateStatus("自动用已关闭", raw)
            return
        end
        if key == "" then
            updateStatus("天气读取为空", raw)
            return
        end

        local selected = readSelectedWeathers()
        if not selected[key] then
            updateStatus("未命中触发列表 (已选 " .. tostring(next(selected) and "有" or "无") .. ")", raw)
            return
        end
        if key == lastPotionBiome then
            updateStatus("已触发过，等待天气变化", raw)
            return
        end
        local now = tick()
        if now - lastPotionSendAt < POTION_SEND_INTERVAL then
            updateStatus("发包冷却中", raw)
            return
        end
        lastPotionSendAt = now
        local ok, res = usePotionItem(selectedPotion)
        if ok then
            lastPotionBiome = key
            updateStatus("已使用 " .. selectedPotion, raw)
        else
            updateStatus("使用失败: " .. tostring(res):sub(1, 60), raw)
        end
    end

    
    local function startPotionWatcher()
        if potionConn then pcall(function() potionConn:Disconnect() end); potionConn = nil end
        if potionWatchThread then pcall(task.cancel, potionWatchThread); potionWatchThread = nil end

        local lbl = findWeatherLabel()
        if lbl then
            potionConn = lbl:GetPropertyChangedSignal("Text"):Connect(function()
                tryUsePotion(lbl.Text)
            end)
        end

        potionWatchThread = task.spawn(function()
            while potionAutoEnabled do
                pcall(updateTargetList)
                local w, src, raw = getCurrentWeather()
                if w ~= "" then
                    pcall(function() setPara(potionCurrentWeatherPara, w .. " (" .. src .. ")") end)
                    tryUsePotion(raw)
                else
                    updateStatus("检测中... (来源:" .. src .. ")", raw)
                end
                task.wait(1)
            end
        end)
    end

    PotionAutoToggle:OnChanged(function(v)
        potionAutoEnabled = v
        if v then
            lastPotionBiome = ""
            local w, src = getCurrentWeather()
            setPara(potionCurrentWeatherPara, w ~= "" and (w .. " (" .. src .. ")") or "等待检测...")
            pcall(updateTargetList)
            startPotionWatcher()
        else
            if potionConn then pcall(function() potionConn:Disconnect() end); potionConn = nil end
            if potionWatchThread then pcall(task.cancel, potionWatchThread); potionWatchThread = nil end
        end
    end)

    
    task.spawn(function()
        task.wait(0.5)
        pcall(updateTargetList)
        local w, src, raw = getCurrentWeather()
        setPara(potionCurrentWeatherPara, w ~= "" and (w .. " (" .. src .. ")") or "等待检测...")
        if potionAutoEnabled then tryUsePotion(raw) end
    end)

    AntiAfkToggle = Tabs.Misc:AddToggle("AntiAFK", {
        Title = "反挂机",
        Description = "",
        Default = false
    })
    AntiAfkToggle:OnChanged(function()
        setAntiAfkEnabled(Options.AntiAFK.Value)
    end)

    Tabs.Misc:AddButton({
        Title = "显示记忆派对",
        Description = "",
        Callback = function() ShowMemoryParty() end
    })

    Tabs.Misc:AddButton({
        Title = "显示每日商店",
        Description = "",
        Callback = function() ShowDailyShop() end
    })

    Tabs.Webhook:AddParagraph({
        Title = "Webhook 配置",
        Content = ""
    })

    Tabs.Webhook:AddInput("WebhookInput", {
        Title = "Discord Webhook 链接",
        Placeholder = "",
        Default = "",
        Numeric = false,
        Finished = false,
        Callback = function(Value)
            webhookUrl = tostring(Value or ""):gsub("^%s+", ""):gsub("%s+$", "")
        end
    })

    Tabs.Webhook:AddInput("DiscordUserIdInput", {
        Title = "Discord 用户 ID",
        Placeholder = "输入你的 Discord用户ID",
        Default = "",
        Numeric = false,
        Finished = false,
        Callback = function(Value) DISCORD_USER_ID = Value end
    })

    WebhookEnabledToggle = Tabs.Webhook:AddToggle("WebhookEnabled", {
        Title = "通知总开关",
        Description = "开启后所有 Webhook 通知才会生效",
        Default = false
    })
    WebhookEnabledToggle:OnChanged(function()
        webhookEnabled = Options.WebhookEnabled.Value
    end)

    Tabs.Webhook:AddButton({
        Title = "测试 Webhook",
        Description = "发送一条测试消息",
        Callback = function()
            if not validWebhook(webhookUrl) then
                Fluent:Notify({Title = "Webhook", Content = "Webhook 链接无效", Duration = 4})
                return
            end
            local ok = httpPost(webhookUrl, HttpService:JSONEncode({
                username = "sol rng recode",
                content = "Webhook 连接测试成功 | " .. player.Name .. " | " .. getChineseTimeString()
            }))
            Fluent:Notify({Title = "Webhook", Content = ok and "测试消息已加入发送队列" or "当前执行器不支持 HTTP 请求", Duration = 4})
        end
    })

    WebhookFishToggle = Tabs.Webhook:AddToggle("WebhookFish", {
        Title = "钓鱼通知",
        Description = "每次钓到鱼时推送通知",
        Default = false
    })
    WebhookFishToggle:OnChanged(function()
        webhookFishEnabled = Options.WebhookFish.Value
    end)

    WebhookWaterToggle = Tabs.Webhook:AddToggle("WebhookWater", {
        Title = "生物群系变更通知",
        Description = "当世界生物群系发生变化时推送通知",
        Default = false
    })
    WebhookWaterToggle:OnChanged(function()
        webhookWaterEnabled = Options.WebhookWater.Value
        if webhookWaterEnabled then task.spawn(startWater) else stopWater() end
    end)

    WebhookMerchantToggle = Tabs.Webhook:AddToggle("WebhookMerchant", {
        Title = "商人刷新通知",
        Description = "当商人在附近出现时推送通知并 @ 你",
        Default = false
    })
    WebhookMerchantToggle:OnChanged(function()
        webhookMerchantEnabled = Options.WebhookMerchant.Value
        if webhookMerchantEnabled then task.spawn(startMerchantScan) else stopMerchantScan() end
    end)

    WebhookMemoryToggle = Tabs.Webhook:AddToggle("WebhookMemory", {
        Title = "记忆派对通知",
        Description = "开始、完成或失败时发送一条消息",
        Default = false
    })
    WebhookMemoryToggle:OnChanged(function()
        webhookMemoryEnabled = Options.WebhookMemory.Value
    end)
end

local function _initSummerAndSeason()




local summerState = {
    reward = false,
    memory = false,
    season = false,
    cannon = false,
    cannonFiresToday = 0,
    cannonLastDay = os.date("%d"),
}

local function summerRemote(name)
    local RS = ReplicatedStorage:FindFirstChild("Remote")
    if RS then return RS:FindFirstChild(name, true) end
    return nil
end


local summerRewardThread = nil
local function setSummerReward(on)
    summerState.reward = on
    if summerRewardThread then pcall(task.cancel, summerRewardThread); summerRewardThread = nil end
    if not on then return end
    summerRewardThread = task.spawn(function()
        while summerState.reward do
            pcall(function()
                local folder = summerRemote("SummerEvent2026")
                if folder then
                    local r = folder:FindFirstChild("ClaimGlobalReward")
                    if r then r:FireServer() end
                end
            end)
            task.wait(3)
        end
    end)
end


local cannonThread = nil
local lastFireTime = 0
local cannonLastRequest = 0
local cannonLastCharge = 0
local cannonFailures = 0
local CANNON_FIRE_INTERVAL = 10
local CANNON_CHARGE_INTERVAL = 15



local CannonFire, CannonBattery
local function resolveCannonRemotes()
    if CannonFire and CannonBattery then return true end
    local ok, folder = pcall(function()
        return ReplicatedStorage:WaitForChild("Remote", 9):WaitForChild("SummerEvent2026", 9)
    end)
    if ok and folder then
        CannonFire = folder:FindFirstChild("FireWeapon")   
        CannonBattery = folder:FindFirstChild("UseBattery") 
    end
    return CannonFire and CannonBattery
end

pcall(resolveCannonRemotes)


local CannonStore = { ready = false, mod = nil }
task.spawn(function()
    pcall(function()
        CannonStore.mod = require(ReplicatedStorage:WaitForChild("Modules", 9)
            :WaitForChild("UI", 9):WaitForChild("SummerWeaponControlUI", 9):WaitForChild("Store", 9))
    end)
    CannonStore.ready = true
end)

local function readCannonStore()
    local info = { usesLeft = nil, batteries = nil, energy = nil, maxEnergy = nil, weapon = nil }
    if CannonStore.ready and CannonStore.mod then
        pcall(function()
            info.usesLeft = CannonStore.mod.usesLeft
            info.batteries = CannonStore.mod.batteriesUserHave
            info.energy = CannonStore.mod.chargedEnergy
            info.maxEnergy = CannonStore.mod.maxEnergy
            info.weapon = CannonStore.mod.currentWeaponName
        end)
    end
    return info
end

local function tryFire()
    local now = os.clock()
    local remaining = CANNON_FIRE_INTERVAL - (now - cannonLastRequest)
    if remaining > 0 then return false, "cooldown", remaining end
    if not CannonFire then
        if not resolveCannonRemotes() then return false, "remote_missing" end
    end
    if not CannonFire then return false, "remote_missing" end
    cannonLastRequest = now
    local ok, res = pcall(CannonFire.InvokeServer, CannonFire)
    if ok and res == true then return true, "ok" end
    return false, ok and "false" or "err"
end

local function tryCharge(n)
    local now = os.clock()
    if now - cannonLastCharge < CANNON_CHARGE_INTERVAL then return false, "cooldown" end
    if not CannonBattery then
        if not resolveCannonRemotes() then return false, "remote_missing" end
    end
    if not CannonBattery then return false, "remote_missing" end
    cannonLastCharge = now
    local ok, res = pcall(CannonBattery.InvokeServer, CannonBattery, n or 1)
    return ok and res == true, ok and "ok" or "err"
end


local function updateCannonStatus(text)
    
end

local function setCannon(on)
    summerState.cannon = on
    _G.summerCannonOn = on
    if cannonThread then pcall(task.cancel, cannonThread); cannonThread = nil end
    if not on then
        updateCannonStatus("自动开炮：已关闭")
        return
    end
    if not CannonFire then
        updateCannonStatus("自动开炮")
    else
        updateCannonStatus("自动开炮：运行中")
    end
    cannonThread = task.spawn(function()
        local firedToday = 0
        local lastDay = os.date("%d")
        cannonFailures = 0
        while summerState.cannon do
            local today = os.date("%d")
            if today ~= lastDay then
                firedToday = 0
                lastDay = today
                summerState.cannonFiresToday = 0
            end

            
            if not resolveCannonRemotes() then
                cannonFailures = math.min(cannonFailures + 1, 5)
                task.wait(10 + cannonFailures * 5)
            else
                local st = readCannonStore()
                local usesLeft = tonumber(st.usesLeft)
                local energy = tonumber(st.energy)
                local maxE = tonumber(st.maxEnergy)
                local batteries = tonumber(st.batteries) or 0
                if usesLeft and usesLeft <= 0 then
                    updateCannonStatus("当天已无次数")
                    task.wait(120)
                    continue
                end
                if energy and maxE and energy < maxE then
                    if batteries > 0 then
                        local charged, chargeWhy = tryCharge(1)
                        if charged then
                            cannonFailures = 0
                            updateCannonStatus("充能完成")
                            task.wait(10)
                        elseif chargeWhy == "cooldown" then
                            task.wait(5)
                        else
                            cannonFailures = math.min(cannonFailures + 1, 5)
                            updateCannonStatus("充能失败")
                            task.wait(15 + cannonFailures * 5)
                        end
                    else
                        updateCannonStatus("能量不足，等待充能")
                        task.wait(30)
                    end
                    continue
                end
                local ok2, why, remaining = tryFire()
                if ok2 then
                    cannonFailures = 0
                    firedToday = firedToday + 1
                    summerState.cannonFiresToday = firedToday
                    lastFireTime = os.time()
                    updateCannonStatus("开炮成功")
                    task.wait(CANNON_FIRE_INTERVAL)
                elseif why == "cooldown" then
                    task.wait(math.max(remaining or 1, 1))
                else
                    cannonFailures = math.min(cannonFailures + 1, 5)
                    updateCannonStatus("服务器暂时拒绝")
                    task.wait(15 + cannonFailures * 10)
                end
            end
        end
    end)
end


local memoryThread = nil
local mmRemoteRoot = ReplicatedStorage:FindFirstChild("Remote")
local mmFolder = mmRemoteRoot and mmRemoteRoot:FindFirstChild("MemoryMatch")
local mmRemote, mmFunc
if mmFolder then
    mmRemote = mmFolder:FindFirstChild("RemoteEvent")
    mmFunc = mmFolder:FindFirstChild("RemoteFunction")
end
local mmSymbol, mmMatched, mmLastUnreveal = {}, {}, { tiles = {}, t = -10 }
memoryPartyReward = nil
if mmRemote then
    mmRemote.OnClientEvent:Connect(function(p, ...)
        local v = { ... }
        if p == "reveal" then
            mmSymbol[v[1]] = v[2]
        elseif p == "matched" then
            for _, t in ipairs(v[1]) do mmMatched[t] = true end
        elseif p == "unreveal" then
            mmLastUnreveal.tiles = v[1]
            mmLastUnreveal.t = tick()
        elseif p == "reward" or p == "claimReward" or p == "rewardResult" then
            memoryPartyReward = v[1] or v[2]
        end
    end)
end
local function mmAllMatched()
    local c = 0
    for i = 1, 20 do if mmMatched[i] then c = c + 1 end end
    return c == 20
end
local function mmFlip(i) pcall(function() mmRemote:FireServer("flipCard", i) end) end
local function mmWaitReveal(i)
    local t0 = tick()
    while not mmSymbol[i] and not mmMatched[i] do
        if tick() - t0 > 5 then break end
        task.wait(0.05)
    end
end
local function mmWaitResolve(list)
    local t0 = tick()
    while true do
        for _, idx in ipairs(list) do if mmMatched[idx] then return end end
        if (tick() - mmLastUnreveal.t) < 3 then
            local ok = true
            for _, idx in ipairs(list) do
                local c = false
                for _, u in ipairs(mmLastUnreveal.tiles) do if u == idx then c = true; break end end
                if not c then ok = false; break end
            end
            if ok then return end
        end
        if tick() - t0 > 6 then return end
        task.wait(0.1)
    end
end
local function mmFindPartner(b)
    local sb = mmSymbol[b]
    if sb == nil then return nil end
    for i = 1, 20 do if i ~= b and not mmMatched[i] and mmSymbol[i] == sb then return i end end
    return nil
end
local function mmPickUnknown()
    for i = 1, 20 do if not mmMatched[i] and mmSymbol[i] == nil then return i end end
    for i = 1, 20 do if not mmMatched[i] then return i end end
    return nil
end
local function setMemory(on)
    summerState.memory = on
    if memoryThread then pcall(task.cancel, memoryThread); memoryThread = nil end
    if not on then
        if webhookMemoryEnabled then pcall(sendMemoryWebhook, "已停止", nil, nil) end
        return
    end
    local memoryStartedAt = tick()
    memoryPartyReward = nil
    if webhookMemoryEnabled then pcall(sendMemoryWebhook, "开始", nil, nil) end
    memoryThread = task.spawn(function()
        if mmRemote and mmFunc then
            pcall(function()
                local result = mmFunc:InvokeServer("start")
                if type(result) == "table" then
                    memoryPartyReward = result.reward or result.Reward or result.itemName or result.ItemName or result.name
                elseif result ~= nil and tostring(result) ~= "true" then
                    memoryPartyReward = tostring(result)
                end
            end)
            task.wait(2.5)
        end
        local openFirst, guard = nil, 0
        while summerState.memory and not mmAllMatched() and guard < 300 do
            guard = guard + 1
            if openFirst == nil then
                local a = mmPickUnknown()
                if not a then break end
                mmFlip(a); task.wait(0.25); mmWaitReveal(a); openFirst = a
            else
                local b = openFirst
                local c = mmFindPartner(b)
                if c then
                    mmFlip(c); task.wait(0.25); mmWaitResolve({ b, c })
                else
                    local a = mmPickUnknown()
                    if not a then break end
                    mmFlip(a); task.wait(0.25); mmWaitReveal(a); mmWaitResolve({ b, a })
                end
                openFirst = nil; task.wait(0.4)
            end
        end
        if webhookMemoryEnabled then
            pcall(sendMemoryWebhook, mmAllMatched() and "完成" or "失败", tick() - memoryStartedAt, memoryPartyReward)
        end
    end)
end


local seasonThread = nil
local function setSeason(on)
    summerState.season = on
    if seasonThread then pcall(task.cancel, seasonThread); seasonThread = nil end
    if not on then return end
    seasonThread = task.spawn(function()
        while summerState.season do
            pcall(function()
                local sp = summerRemote("SeasonPass")
                if sp then sp:FireServer("claimAll") end
            end)
            task.wait(5)
        end
    end)
end


local SummerTab = Tabs.Summer
local SeasonTab = Tabs.SeasonPass

local SummerRewardToggle = SummerTab:AddToggle("SummerReward", { Title = "自动领奖励", Default = false })
SummerRewardToggle:OnChanged(function() setSummerReward(Options.SummerReward.Value) end)

local SummerCannonToggle = SummerTab:AddToggle("SummerCannon", { Title = "自动开炮", Default = false })
SummerCannonToggle:OnChanged(function() setCannon(Options.SummerCannon.Value) end)


local SeasonClaimToggle = SeasonTab:AddToggle("SeasonClaim", { Title = "自动领取赛季通行证", Default = false })
SeasonClaimToggle:OnChanged(function() setSeason(Options.SeasonClaim.Value) end)

SeasonTab:AddButton({
    Title = "立即领取一次",
    Description = "",
    Callback = function()
        pcall(function()
            local sp = summerRemote("SeasonPass")
            if sp then sp:FireServer("claimAll") end
        end)
    end
})

Tabs.Misc:AddToggle("MiscAutoParty", { Title = "自动记忆派对", Default = false }):OnChanged(function()
    setMemory(Options.MiscAutoParty.Value)
end)

end
_initSummerAndSeason()



SaveManager:SetLibrary(Fluent)
InterfaceManager:SetLibrary(Fluent)
SaveManager:IgnoreThemeSettings()

SaveManager:SetIgnoreIndexes({ "PotionAuto" })
InterfaceManager:SetFolder("conself.lol")
SaveManager:SetFolder("conself.lol/game")
InterfaceManager:BuildInterfaceSection(Tabs.Settings)
SaveManager:BuildConfigSection(Tabs.Settings)

Window:SelectTab(1)

Fluent:Notify({
    Title = "recode",
    Content = "脚本已成功加载！",
    Duration = 8
})

SaveManager:LoadAutoloadConfig()

pcall(function()
    Fluent.Unloaded:Connect(function()
        setAntiAfkEnabled(false)
        if clearEsp then clearEsp() end
        screenGui:Destroy()
    end)
end)

getgenv().ConSelfUnload = function()
    setAntiAfkEnabled(false)
    if clearEsp then clearEsp() end
    pcall(function()
        local buildNames = {"build", "build2", "build3", "build4", "build5", "build6", "build7", "snowpart"}
        for _, name in ipairs(buildNames) do
            local existing = workspace:FindFirstChild(name)
            if existing then existing:Destroy() end
        end
    end)
    pcall(function() screenGui:Destroy() end)
    pcall(function() Fluent:Destroy() end)
end

