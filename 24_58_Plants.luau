--========================================================
-- PROJECT 42 | FRUIT AUTO FARM
-- Christmas Edition  (optimized build + auto eat + fast plant)
--========================================================

--// SINGLE-INSTANCE GUARD
local Env = (getgenv and getgenv()) or _G

if Env.Project42_Cleanup then
    pcall(Env.Project42_Cleanup)
    Env.Project42_Cleanup = nil
end

--// CONFIG
local CONFIG = {
    DefaultFruit = "Bloodfruit",

    Fruits = {
        "Bloodfruit",
        "Lemon",
        "Pumpkin",
        "Berry"
    },

    SearchRadius = 100,
    MinRadius = 50,
    MaxRadius = 300,
    RadiusStep = 25,

    MoveSpeed = 16,
    MinSpeed = 14,
    MaxSpeed = 20,

    -- Faster planting config (seconds between plant packets)
    PlantCooldown = 0.15,
    PlantSpeedModes = {
        { label = "Normal", delay = 0.35 },
        { label = "Fast",   delay = 0.15 },
        { label = "Turbo",  delay = 0.05 }
    },
    DefaultPlantModeIndex = 3,

    AutoPlant = true,
    AutoHarvest = true,
    AutoMove = true,

    -- Auto Eat config
    AutoEat = true,
    EatFruit = "Bloodfruit",
    HungerThreshold = 70,
    EatCheckInterval = 0.25,
    EatCooldown = 1.2,

    -- Christmas GUI effects config
    SnowEnabled = true,
    SnowSpawnInterval = 0.14,

    SearchPriority = "Plant Boxes",

    -- Anti-AFK (automatically responds when Roblox marks the player idle)
    AntiAFK = true,

    ScanInterval = 0.10,
    RescanInterval = 15,
    SelectRetry = 0.5,

    HarvestRange = 22,
    HarvestRetry = 1.5,
    HarvestBackoff = 10,
    MaxHarvestPerTick = 3,

    FallbackToOtherTarget = true,

    PlantRetry = 0.25,
    HeightOffset = 1.5,

    -- Unreachable Plant Box failsafe: if the script gets no closer to a box
    -- (and doesn't manage to plant it) for this many seconds, it gives up on
    -- that box, blacklists it and moves on to the next one.
    BoxReachTimeout = 4
}

--// SERVICES
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local CollectionService = game:GetService("CollectionService")
local VirtualUser = game:GetService("VirtualUser")

local Player = Players.LocalPlayer
local PlayerGui = Player:WaitForChild("PlayerGui")

--// GAME MODULES
local Modules = ReplicatedStorage:WaitForChild("Modules")
local Game = ReplicatedStorage:WaitForChild("Game")

local Packets = require(Modules.util.packets)
local ItemIDS = require(Modules.data.itemIDS)
local ItemData = require(Modules.data.itemData)
local GameUtil = require(Modules.util.gameUtil)
local Clock = require(Modules.util.clock)

local Toolbar = require(Game.toolbar)

local Deployables = workspace:WaitForChild("Deployables")

--// STATE
local fruit = CONFIG.DefaultFruit
local fruitID = ItemIDS[fruit]

local plantModeIndex = math.clamp(
    CONFIG.DefaultPlantModeIndex or 1,
    1,
    #CONFIG.PlantSpeedModes
)
local plantCooldown = CONFIG.PlantSpeedModes[plantModeIndex].delay or CONFIG.PlantCooldown

local autoPlant = CONFIG.AutoPlant
local autoHarvest = CONFIG.AutoHarvest
local autoMove = CONFIG.AutoMove
local autoEat = CONFIG.AutoEat

local eatFruitName = table.find(CONFIG.Fruits, CONFIG.EatFruit)
    and CONFIG.EatFruit
    or CONFIG.Fruits[1]
local hungerThreshold = CONFIG.HungerThreshold
local eating = false

local searchPriority = CONFIG.SearchPriority

local searchRadius = CONFIG.SearchRadius
local moveSpeed = CONFIG.MoveSpeed

local currentHoeName = nil
local currentHoeData = nil

local lastPlantRequest = 0
local plantAttempts = {}

local currentTween = nil
local lastMovementUpdate = 0
local MovementUpdateInterval = 0.35

local trackedBoxes = {}
local trackedCrops = {}
local cropCount = 0
local harvestAttempts = {}
local currentTargetFallback = false

-- Unreachable Plant Box failsafe
local blacklistedBoxes = {} -- [entityID] = true (boxes we gave up on)
local boxWatch = nil -- progress tracker for the Plant Box we're heading to
local lastCache = 0
local lastSelectAttempt = 0

local running = true
local connections = {}

local function track(connection)
    connections[#connections + 1] = connection
    return connection
end

--// ANTI-AFK
-- Keep this connection in the shared cleanup list so it is disconnected
-- when the GUI/script is closed or replaced.
if CONFIG.AntiAFK then
    track(Player.Idled:Connect(function()
        local success, err = pcall(function()
            VirtualUser:CaptureController()
            VirtualUser:ClickButton2(Vector2.new())
        end)

        if success then
            print("[Project 42] Anti-AFK triggered")
        else
            warn("[Project 42] Anti-AFK error:", err)
        end
    end))
end

--========================================================
-- SMALL HELPERS
--========================================================

local function distSq(a, b)
    local dx = a.X - b.X
    local dy = a.Y - b.Y
    local dz = a.Z - b.Z

    return dx * dx + dy * dy + dz * dz
end

local warnTimes = {}

local function throttledWarn(key, ...)
    local now = os.clock()

    if now - (warnTimes[key] or 0) < 5 then
        return
    end

    warnTimes[key] = now
    warn(...)
end

--========================================================
-- FRUIT DATABASE
--========================================================

local fruitModels = {}

for itemName, info in pairs(ItemData) do
    if type(info) == "table" and info.grows then
        fruitModels[info.grows] = true
    end
end

--========================================================
-- CHARACTER (cached)
--========================================================

local cachedCharacter, cachedHumanoid, cachedRoot

local function getCharacter()
    local character = Player.Character

    if not character then
        cachedCharacter = nil
        return nil
    end

    if character == cachedCharacter
        and cachedHumanoid.Parent
        and cachedRoot.Parent then
        return cachedCharacter, cachedHumanoid, cachedRoot
    end

    local humanoid = character:FindFirstChildOfClass("Humanoid")

    local root = character:FindFirstChild("HumanoidRootPart")
        or character.PrimaryPart

    if not humanoid or not root then
        cachedCharacter = nil
        return nil
    end

    cachedCharacter = character
    cachedHumanoid = humanoid
    cachedRoot = root

    return character, humanoid, root
end

--========================================================
-- AUTO EAT
--========================================================

local function getFoodSlot(targetFruitName)
    local inventory = GameUtil.Data and GameUtil.Data.inventory

    if not inventory then
        return nil
    end

    for slot, item in ipairs(inventory) do
        if item and item.name == targetFruitName then
            local data = ItemData[item.name]

            if data and data.itemType == "food" then
                return slot
            end
        end
    end

    return nil
end

local function getHunger()
    local data = GameUtil.Data

    if not data or not data.stats then
        return nil
    end

    return data.stats.food
end

local function eatFruit()
    if eating or not running or not autoEat then
        return
    end

    local slot = getFoodSlot(eatFruitName)

    if not slot then
        return
    end

    eating = true

    local success, err = pcall(function()
        Packets.UseBagItem.send(slot)
    end)

    if not success then
        throttledWarn("autoeat", "[Project 42] Auto Eat Error:", err)
    end

    task.wait(CONFIG.EatCooldown)
    eating = false
end

--========================================================
-- INVENTORY FRUITS
--========================================================

local function getAvailableFruits()
    local data = GameUtil.Data

    if not data or not data.inventory then
        return {}
    end

    local available = {}

    for _, entry in ipairs(data.inventory) do
        local name = entry.name
        local info = name and ItemData[name]

        if info and info.grows and info.itemType == "food" then
            table.insert(available, name)
        end
    end

    return available
end

--========================================================
-- AUTOMATIC HOE DETECTION
--========================================================

local function clearHoe()
    currentHoeName = nil
    currentHoeData = nil
end

local function updateHoe()
    local data = GameUtil.Data

    if not data or not data.toolbar then
        clearHoe()
        return false
    end

    local equipped = data.equipped

    if not equipped then
        clearHoe()
        return false
    end

    local entry = data.toolbar[equipped]

    if not entry or not entry.name then
        clearHoe()
        return false
    end

    local name = entry.name
    local info = ItemData[name]

    if not info or info.toolType ~= "Hoe" then
        clearHoe()
        return false
    end

    local changed = currentHoeName ~= name

    if changed or not currentHoeData or currentHoeData.slot ~= equipped then
        currentHoeName = name

        currentHoeData = {
            name = name,
            slot = equipped,
            range = info.plantRange or 8,
            plantSpeed = info.plantSpeed or 0.8,
            speed = info.speed or 0.333333
        }
    end

    if changed then
        print("[Project 42] Detected Hoe:", name)

        pcall(function()
            Toolbar.drawFood(name)
        end)
    end

    return true
end

--========================================================
-- FRUIT SELECTION
--========================================================

local function selectFruit(name)
    if not table.find(CONFIG.Fruits, name) then
        return false
    end

    local id = ItemIDS[name]

    if not id then
        throttledWarn("id" .. name, "[Project 42] Fruit ID missing:", name)
        return false
    end

    if not GameUtil.hasItem(name) then
        throttledWarn("inv" .. name, "[Project 42] Fruit not in inventory:", name)
        return false
    end

    if not updateHoe() then
        return false
    end

    fruit = name
    fruitID = id

    local success, err = pcall(function()
        Toolbar.drawFood(currentHoeName)
    end)

    if not success then
        throttledWarn("toolbar", "[Project 42] Toolbar error:", err)
        return false
    end

    local available = getAvailableFruits()

    for i = 1, #available do
        if Toolbar.selectedFood == name then
            break
        end

        Toolbar.swapFood()
    end

    return Toolbar.selectedFood == name
end

--========================================================
-- TOOL COOLDOWN
--========================================================

local function canUseTool(delayTime)
    local data = GameUtil.Data

    if not data then return false end

    local now = Clock.getServerTime(true)
    local last = data.lastToolUse or 0

    return now - last >= delayTime
end

local function markToolUsed()
    local data = GameUtil.Data

    if data then
        data.lastToolUse = Clock.getServerTime(true)
    end
end

--========================================================
-- TRACKING
--========================================================

local function trackInstance(inst)
    if inst.Name == "Plant Box"
        and inst.Parent == Deployables
        and inst:IsA("Model") then
        trackedBoxes[inst] = true
    end
end

local function untrackInstance(inst)
    if trackedBoxes[inst] then
        trackedBoxes[inst] = nil

        local id = inst:GetAttribute("EntityID")

        if id then
            plantAttempts[id] = nil
        end
    end
end

local function isCropPickup(inst)
    if fruitModels[inst.Name] then
        return true
    end

    local model = inst:FindFirstAncestorWhichIsA("Model")

    return model ~= nil and fruitModels[model.Name] == true
end

local function trackCrop(inst)
    if trackedCrops[inst] then return end

    if inst:IsA("PVInstance")
        and inst:IsDescendantOf(workspace)
        and isCropPickup(inst) then

        trackedCrops[inst] = true
        cropCount = cropCount + 1
    end
end

local function untrackCrop(inst)
    if trackedCrops[inst] then
        trackedCrops[inst] = nil
        cropCount = cropCount - 1

        local id = inst:GetAttribute("EntityID")

        if id then
            harvestAttempts[id] = nil
        end
    end
end

local function fullRescan()
    table.clear(trackedBoxes)

    for _, inst in ipairs(Deployables:GetDescendants()) do
        trackInstance(inst)
    end

    table.clear(trackedCrops)
    cropCount = 0

    for _, inst in ipairs(CollectionService:GetTagged("Pickup")) do
        trackCrop(inst)
    end

    local now = os.clock()

    for id, record in pairs(harvestAttempts) do
        if now - record.time > 60 then
            harvestAttempts[id] = nil
        end
    end
end

local function harvestBlocked(entityID, now)
    local record = harvestAttempts[entityID]

    return record ~= nil
        and record.count >= 3
        and now - record.time < CONFIG.HarvestBackoff
end

local function refreshCache()
    local now = os.clock()

    if now - lastCache < CONFIG.RescanInterval then
        return
    end

    lastCache = now
    fullRescan()
end

track(Deployables.DescendantAdded:Connect(trackInstance))
track(Deployables.DescendantRemoving:Connect(untrackInstance))

track(CollectionService:GetInstanceAddedSignal("Pickup"):Connect(trackCrop))
track(CollectionService:GetInstanceRemovedSignal("Pickup"):Connect(untrackCrop))

fullRescan()
lastCache = os.clock()

--========================================================
-- SEARCH
--========================================================

local function findClosestBox(rootPos, radiusSquared)
    local closest
    local bestDistanceSquared = math.huge

    for box in pairs(trackedBoxes) do
        if not box:FindFirstChild("Seed") then
            local position = box:GetPivot().Position
            local d = distSq(rootPos, position)

            if d <= radiusSquared and d < bestDistanceSquared
                and box:FindFirstChild("Interactable") then

                local entityID = box:GetAttribute("EntityID")

                if entityID and not blacklistedBoxes[entityID]
                    and (box.PrimaryPart
                    or box:FindFirstChildWhichIsA("BasePart")) then

                    closest = {
                        model = box,
                        entityID = entityID,
                        position = position
                    }

                    bestDistanceSquared = d
                end
            end
        end
    end

    return closest
end

local function findClosestPlant(rootPos, radiusSquared, now)
    local closest
    local bestDistanceSquared = math.huge

    for crop in pairs(trackedCrops) do
        local position = crop:GetPivot().Position
        local d = distSq(rootPos, position)

        if d <= radiusSquared and d < bestDistanceSquared then
            local entityID = crop:GetAttribute("EntityID")

            if entityID
                and crop:HasTag("Pickup")
                and not harvestBlocked(entityID, now) then

                closest = {
                    model = crop,
                    entityID = entityID,
                    position = position
                }

                bestDistanceSquared = d
            end
        end
    end

    return closest
end

--========================================================
-- AUTO PLANT (FAST)
--========================================================

local function plantBox(info)
    if not autoPlant or not currentHoeData then
        return
    end

    if Toolbar.selectedFood ~= fruit then
        return
    end

    local character, humanoid, root = getCharacter()

    if not root then return end

    local allowedRange = math.min(25, currentHoeData.range)

    if distSq(root.Position, info.position) > allowedRange * allowedRange then
        return
    end

    local now = os.clock()

    if now - lastPlantRequest < plantCooldown then
        return
    end

    local previous = plantAttempts[info.entityID] or 0

    if now - previous < CONFIG.PlantRetry then
        return
    end

    local success, err = pcall(function()
        Packets.InteractStructure.send({
            entityID = info.entityID,
            itemID = fruitID
        })
    end)

    if not success then
        throttledWarn("plant", "[Project 42] Plant error:", err)
        return
    end

    lastPlantRequest = now
    plantAttempts[info.entityID] = now

    markToolUsed()
end

local function updatePlanting()
    if not autoPlant or not currentHoeData then
        return
    end

    if Toolbar.selectedFood ~= fruit then
        return
    end

    if os.clock() - lastPlantRequest < plantCooldown then
        return
    end

    local character, humanoid, root = getCharacter()

    if not root then return end

    local allowedRange = math.min(25, currentHoeData.range)

    local closest = findClosestBox(root.Position, allowedRange * allowedRange)

    if closest then
        plantBox(closest)
    end
end

--========================================================
-- AUTO HARVEST
--========================================================

local function harvestNearby()
    if not autoHarvest then
        return
    end

    local character, humanoid, root = getCharacter()

    if not root then return end

    local now = os.clock()
    local rootPos = root.Position
    local rangeSquared = CONFIG.HarvestRange * CONFIG.HarvestRange
    local sent = 0

    for crop in pairs(trackedCrops) do
        if sent >= CONFIG.MaxHarvestPerTick then
            break
        end

        local position = crop:GetPivot().Position

        if distSq(rootPos, position) <= rangeSquared then
            local entityID = crop:GetAttribute("EntityID")

            if entityID and crop:HasTag("Pickup") then
                local record = harvestAttempts[entityID]

                local count = 0

                if record and now - record.time < 30 then
                    count = record.count
                end

                local delay = count >= 3
                    and CONFIG.HarvestBackoff
                    or CONFIG.HarvestRetry

                if not record or now - record.time >= delay then
                    local success, err = pcall(function()
                        Packets.Pickup.send(entityID)
                    end)

                    if not success then
                        throttledWarn("harvest", "[Project 42] Harvest error:", err)
                        return
                    end

                    harvestAttempts[entityID] = {
                        time = now,
                        count = count + 1
                    }

                    sent = sent + 1
                end
            end
        end
    end
end

--========================================================
-- MOVEMENT (UNCHANGED SPEED)
--========================================================

local function stopMovement()
    currentTargetFallback = false

    if currentTween then
        currentTween:Cancel()
        currentTween = nil
    end
end

--========================================================
-- UNREACHABLE PLANT BOX FAILSAFE
--========================================================

local function beginBoxWatch(info)
    local now = os.clock()

    if boxWatch and boxWatch.id == info.entityID then
        boxWatch.position = info.position
        return
    end

    boxWatch = {
        id = info.entityID,
        position = info.position,
        bestDist = math.huge,
        lastProgress = now,
        lastTick = now
    }
end

local function watchBoxTarget(canPlant)
    local watch = boxWatch

    if not watch then return end

    -- can't plant right now (no fruit selected / auto plant off), nothing to judge
    if not autoPlant or not canPlant then
        boxWatch = nil
        return
    end

    local character, humanoid, root = getCharacter()

    if not root then return end

    local now = os.clock()

    -- the script was paused for a moment (no hoe, eating, respawn...), restart the timer
    if now - watch.lastTick > 1.5 then
        watch.bestDist = math.huge
        watch.lastProgress = now
    end

    watch.lastTick = now

    local dist = (root.Position - watch.position).Magnitude

    -- getting closer to the box counts as progress
    if dist < watch.bestDist - 0.75 then
        watch.bestDist = dist
        watch.lastProgress = now
        return
    end

    if now - watch.lastProgress < CONFIG.BoxReachTimeout then
        return
    end

    -- stuck: give up on this box for good and go for the next one
    blacklistedBoxes[watch.id] = true
    boxWatch = nil

    stopMovement()
    lastMovementUpdate = 0

    print("[Project 42] Couldn't reach a Plant Box, blacklisted it and moving on")
end

local function moveTo(info, targetType)
    if not autoMove then return end

    local character, humanoid, root = getCharacter()

    if not root or not currentHoeData then return end

    local direction = root.Position - info.position

    local horizontal = Vector3.new(
        direction.X,
        0,
        direction.Z
    )

    if horizontal.Magnitude < 0.1 then
        horizontal = Vector3.new(1, 0, 0)
    end

    horizontal = horizontal.Unit

    local standOff

    if targetType == "Plant Box" then
        standOff = math.max(3, currentHoeData.range * 0.55)
    else
        standOff = 3
    end

    local targetPosition = Vector3.new(
        info.position.X + horizontal.X * standOff,
        info.position.Y + humanoid.HipHeight
            + root.Size.Y / 2
            + CONFIG.HeightOffset,
        info.position.Z + horizontal.Z * standOff
    )

    local distance = (targetPosition - root.Position).Magnitude

    if targetType == "Plant Box" then
        beginBoxWatch(info)
    end

    if distance < 2 then return end

    stopMovement()

    local existingRotation = root.CFrame.Rotation
    local goal = CFrame.new(targetPosition) * existingRotation

    local duration = math.max(
        distance / moveSpeed,
        0.05
    )

    local tween = TweenService:Create(
        root,
        TweenInfo.new(duration, Enum.EasingStyle.Linear),
        {
            CFrame = goal
        }
    )

    currentTween = tween

    local completedConnection
    completedConnection = tween.Completed:Connect(function()
        completedConnection:Disconnect()

        if currentTween == tween then
            currentTween = nil
        end
    end)

    tween:Play()
end

local function updateMovement(canPlant)
    if not autoMove then
        stopMovement()
        boxWatch = nil
        return
    end

    watchBoxTarget(canPlant)

    local moving = currentTween ~= nil
        and currentTween.PlaybackState == Enum.PlaybackState.Playing

    if moving and not currentTargetFallback then
        return
    end

    local now = os.clock()
    if now - lastMovementUpdate < MovementUpdateInterval then
        return
    end
    lastMovementUpdate = now

    local character, humanoid, root = getCharacter()

    if not root then return end

    local rootPos = root.Position
    local radiusSquared = searchRadius * searchRadius

    local function pickBox()
        if autoPlant and canPlant then
            return findClosestBox(rootPos, radiusSquared)
        end
    end

    local function pickPlant()
        if autoHarvest then
            return findClosestPlant(rootPos, radiusSquared, now)
        end
    end

    local primary, primaryType, secondary, secondaryType

    if searchPriority == "Plant Boxes" then
        primary, primaryType = pickBox, "Plant Box"
        secondary, secondaryType = pickPlant, "Plant"
    else
        primary, primaryType = pickPlant, "Plant"
        secondary, secondaryType = pickBox, "Plant Box"
    end

    local target = primary()
    local targetType = primaryType
    local fallback = false

    if not target and not moving and CONFIG.FallbackToOtherTarget then
        target = secondary()
        targetType = secondaryType
        fallback = target ~= nil
    end

    if moving and not target then
        return
    end

    if target then
        moveTo(target, targetType)
        currentTargetFallback = fallback

        if targetType ~= "Plant Box" then
            boxWatch = nil
        end
    else
        stopMovement()
        boxWatch = nil
    end
end

--========================================================
-- CHRISTMAS EDITION GUI
--========================================================

local oldGUI = PlayerGui:FindFirstChild("Project42")

if oldGUI then
    oldGUI:Destroy()
end

local FULL_SIZE = UDim2.fromOffset(320, 644)
local MINI_SIZE = UDim2.fromOffset(320, 74)

local gui = Instance.new("ScreenGui")
gui.Name = "Project42"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = PlayerGui

local outerFrame = Instance.new("Frame")
outerFrame.Name = "OuterFrame"
outerFrame.Size = FULL_SIZE
outerFrame.Position = UDim2.new(0, 24, 0.12, 0)
outerFrame.BackgroundColor3 = Color3.fromRGB(215, 34, 48)
outerFrame.BorderSizePixel = 0
outerFrame.Parent = gui

local outerCorner = Instance.new("UICorner")
outerCorner.CornerRadius = UDim.new(0, 16)
outerCorner.Parent = outerFrame

local outerCandyGrad = Instance.new("UIGradient")
outerCandyGrad.Color = ColorSequence.new({
    ColorSequenceKeypoint.new(0.00, Color3.fromRGB(220, 34, 48)),
    ColorSequenceKeypoint.new(0.14, Color3.fromRGB(255, 250, 238)),
    ColorSequenceKeypoint.new(0.28, Color3.fromRGB(26, 134, 74)),
    ColorSequenceKeypoint.new(0.42, Color3.fromRGB(255, 214, 96)),
    ColorSequenceKeypoint.new(0.57, Color3.fromRGB(220, 34, 48)),
    ColorSequenceKeypoint.new(0.71, Color3.fromRGB(255, 250, 238)),
    ColorSequenceKeypoint.new(0.85, Color3.fromRGB(26, 134, 74)),
    ColorSequenceKeypoint.new(1.00, Color3.fromRGB(255, 214, 96))
})
outerCandyGrad.Rotation = 35
outerCandyGrad.Parent = outerFrame

local outerStroke = Instance.new("UIStroke")
outerStroke.Color = Color3.fromRGB(255, 220, 115)
outerStroke.Thickness = 2.4
outerStroke.Parent = outerFrame

local frame = Instance.new("Frame")
frame.Name = "MainFrame"
frame.Size = UDim2.new(1, -8, 1, -8)
frame.Position = UDim2.fromOffset(4, 4)
frame.BackgroundColor3 = Color3.fromRGB(12, 28, 23)
frame.BorderSizePixel = 0
frame.ClipsDescendants = true
frame.Parent = outerFrame

local frameGradient = Instance.new("UIGradient")
frameGradient.Color = ColorSequence.new({
    ColorSequenceKeypoint.new(0.0, Color3.fromRGB(15, 40, 33)),
    ColorSequenceKeypoint.new(0.55, Color3.fromRGB(11, 24, 29)),
    ColorSequenceKeypoint.new(1.0, Color3.fromRGB(38, 14, 22))
})
frameGradient.Rotation = 140
frameGradient.Parent = frame

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 13)
corner.Parent = frame

--========================================================
-- SNOWFALL LAYER
--========================================================

local snowLayer = Instance.new("Frame")
snowLayer.Name = "SnowLayer"
snowLayer.Size = UDim2.new(1, 0, 1, 0)
snowLayer.BackgroundTransparency = 1
snowLayer.BorderSizePixel = 0
snowLayer.ZIndex = 9
snowLayer.ClipsDescendants = true
snowLayer.Parent = frame

local activeSnowflakes = 0
local MAX_SNOWFLAKES = 42

local function spawnSnowflake()
    if not running or not CONFIG.SnowEnabled then return end
    if not outerFrame.Visible or minimized then return end
    if activeSnowflakes >= MAX_SNOWFLAKES then return end

    local width = frame.AbsoluteSize.X
    local height = frame.AbsoluteSize.Y
    if width < 40 or height < 80 then return end

    activeSnowflakes = activeSnowflakes + 1

    local useTextFlake = math.random() > 0.45
    local size = useTextFlake and math.random(12, 18) or math.random(6, 11)
    local startX = math.random(6, math.max(14, width - 16))
    local driftX = startX + math.random(-36, 36)
    local duration = math.random(28, 52) / 10

    local flake
    if useTextFlake then
        local glyphs = { "*", "•", "+" }
        flake = Instance.new("TextLabel")
        flake.Text = glyphs[math.random(1, #glyphs)]
        flake.TextColor3 = math.random() > 0.22
            and Color3.fromRGB(255, 255, 255)
            or Color3.fromRGB(255, 232, 145)
        flake.TextTransparency = math.random(0, 20) / 100
        flake.Font = Enum.Font.GothamBlack
        flake.TextSize = size
        flake.BackgroundTransparency = 1

        local flakeStroke = Instance.new("UIStroke")
        flakeStroke.Color = Color3.fromRGB(16, 48, 68)
        flakeStroke.Thickness = 1.1
        flakeStroke.Transparency = 0.25
        flakeStroke.Parent = flake
    else
        flake = Instance.new("Frame")
        flake.BackgroundColor3 = math.random() > 0.2
            and Color3.fromRGB(255, 255, 255)
            or Color3.fromRGB(232, 248, 255)
        flake.BackgroundTransparency = math.random(5, 25) / 100
        flake.BorderSizePixel = 0

        local fc = Instance.new("UICorner")
        fc.CornerRadius = UDim.new(1, 0)
        fc.Parent = flake

        local dotStroke = Instance.new("UIStroke")
        dotStroke.Color = Color3.fromRGB(130, 198, 240)
        dotStroke.Thickness = 1
        dotStroke.Transparency = 0.35
        dotStroke.Parent = flake
    end

    flake.Name = "Snow"
    flake.Size = UDim2.fromOffset(size, size)
    flake.Position = UDim2.fromOffset(startX, -size)
    flake.ZIndex = 9
    flake.Parent = snowLayer

    local goalProps = {
        Position = UDim2.fromOffset(driftX, height + size)
    }
    if useTextFlake then
        goalProps.TextTransparency = 0.85
        goalProps.Rotation = math.random(-90, 90)
    else
        goalProps.BackgroundTransparency = 0.85
    end

    local tween = TweenService:Create(
        flake,
        TweenInfo.new(duration, Enum.EasingStyle.Linear),
        goalProps
    )

    tween:Play()
    tween.Completed:Connect(function()
        flake:Destroy()
        activeSnowflakes = math.max(0, activeSnowflakes - 1)
    end)
end

task.spawn(function()
    while running do
        spawnSnowflake()
        task.wait(CONFIG.SnowSpawnInterval)
    end
end)

--========================================================
-- CHRISTMAS HEADER + SNOW CAP + HOLLY CORNERS
--========================================================

local header = Instance.new("Frame")
header.Name = "Header"
header.Size = UDim2.new(1, 0, 0, 66)
header.BackgroundColor3 = Color3.fromRGB(172, 24, 38)
header.BorderSizePixel = 0
header.ZIndex = 4
header.Parent = frame

local headerGradient = Instance.new("UIGradient")
headerGradient.Color = ColorSequence.new({
    ColorSequenceKeypoint.new(0.0, Color3.fromRGB(212, 34, 48)),
    ColorSequenceKeypoint.new(0.6, Color3.fromRGB(154, 18, 32)),
    ColorSequenceKeypoint.new(1.0, Color3.fromRGB(104, 12, 22))
})
headerGradient.Rotation = 90
headerGradient.Parent = header

local headerCorner = Instance.new("UICorner")
headerCorner.CornerRadius = UDim.new(0, 12)
headerCorner.Parent = header

local snowCap = Instance.new("Frame")
snowCap.Name = "SnowCap"
snowCap.Size = UDim2.new(1, 0, 0, 9)
snowCap.Position = UDim2.new(0, 0, 1, -4)
snowCap.BackgroundColor3 = Color3.fromRGB(250, 253, 255)
snowCap.BorderSizePixel = 0
snowCap.ZIndex = 6
snowCap.Parent = header

for i = 0, 10 do
    local puff = Instance.new("Frame")
    local w = (i % 2 == 0) and 42 or 34
    puff.Size = UDim2.fromOffset(w, 14)
    puff.Position = UDim2.fromOffset(i * 30 - 5, -4)
    puff.BackgroundColor3 = Color3.fromRGB(252, 254, 255)
    puff.BorderSizePixel = 0
    puff.ZIndex = 6
    puff.Parent = snowCap

    local pc = Instance.new("UICorner")
    pc.CornerRadius = UDim.new(1, 0)
    pc.Parent = puff
end

local function addHollyCluster(parent, pos)
    local holder = Instance.new("Frame")
    holder.Size = UDim2.fromOffset(26, 22)
    holder.Position = pos
    holder.BackgroundTransparency = 1
    holder.ZIndex = 8
    holder.Parent = parent

    local leaf1 = Instance.new("Frame")
    leaf1.Size = UDim2.fromOffset(14, 7)
    leaf1.Position = UDim2.fromOffset(1, 7)
    leaf1.Rotation = -28
    leaf1.BackgroundColor3 = Color3.fromRGB(26, 142, 68)
    leaf1.BorderSizePixel = 0
    leaf1.ZIndex = 8
    leaf1.Parent = holder
    Instance.new("UICorner", leaf1).CornerRadius = UDim.new(1, 0)

    local leaf2 = Instance.new("Frame")
    leaf2.Size = UDim2.fromOffset(14, 7)
    leaf2.Position = UDim2.fromOffset(10, 8)
    leaf2.Rotation = 26
    leaf2.BackgroundColor3 = Color3.fromRGB(20, 118, 56)
    leaf2.BorderSizePixel = 0
    leaf2.ZIndex = 8
    leaf2.Parent = holder
    Instance.new("UICorner", leaf2).CornerRadius = UDim.new(1, 0)

    local berryOffsets = {
        UDim2.fromOffset(8, 5),
        UDim2.fromOffset(13, 6),
        UDim2.fromOffset(10, 10)
    }
    for _, bPos in ipairs(berryOffsets) do
        local berry = Instance.new("Frame")
        berry.Size = UDim2.fromOffset(6, 6)
        berry.Position = bPos
        berry.BackgroundColor3 = Color3.fromRGB(255, 36, 52)
        berry.BorderSizePixel = 0
        berry.ZIndex = 9
        berry.Parent = holder
        Instance.new("UICorner", berry).CornerRadius = UDim.new(1, 0)
    end
end

addHollyCluster(header, UDim2.fromOffset(6, 4))

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, -112, 0, 30)
title.Position = UDim2.fromOffset(34, 6)
title.BackgroundTransparency = 1
title.Text = "FRUIT AUTO FARM"
title.TextColor3 = Color3.fromRGB(255, 240, 180)
title.Font = Enum.Font.GothamBlack
title.TextSize = 16
title.TextXAlignment = Enum.TextXAlignment.Left
title.TextTruncate = Enum.TextTruncate.AtEnd
title.ZIndex = 7
title.Parent = header

local titleStroke = Instance.new("UIStroke")
titleStroke.Color = Color3.fromRGB(70, 10, 16)
titleStroke.Thickness = 1.4
titleStroke.Parent = title

local subtitle = Instance.new("TextLabel")
subtitle.Size = UDim2.new(1, -96, 0, 18)
subtitle.Position = UDim2.fromOffset(14, 37)
subtitle.BackgroundTransparency = 1
subtitle.Text = "* PROJECT 42  •  CHRISTMAS EDITION *"
subtitle.TextColor3 = Color3.fromRGB(255, 248, 224)
subtitle.Font = Enum.Font.GothamBold
subtitle.TextSize = 10
subtitle.TextXAlignment = Enum.TextXAlignment.Left
subtitle.ZIndex = 7
subtitle.Parent = header

--========================================================
-- DOUBLE ROW TWINKLING STRING LIGHTS + HANGING ORNAMENTS
--========================================================

local lightsBar = Instance.new("Frame")
lightsBar.Name = "StringLights"
lightsBar.Size = UDim2.new(1, -12, 0, 34)
lightsBar.Position = UDim2.fromOffset(6, 68)
lightsBar.BackgroundTransparency = 1
lightsBar.ZIndex = 6
lightsBar.Parent = frame

local wire1 = Instance.new("Frame")
wire1.Size = UDim2.new(1, -8, 0, 2)
wire1.Position = UDim2.fromOffset(4, 3)
wire1.BackgroundColor3 = Color3.fromRGB(24, 58, 38)
wire1.BorderSizePixel = 0
wire1.ZIndex = 6
wire1.Parent = lightsBar

local wire2 = Instance.new("Frame")
wire2.Size = UDim2.new(1, -16, 0, 2)
wire2.Position = UDim2.fromOffset(8, 19)
wire2.BackgroundColor3 = Color3.fromRGB(24, 58, 38)
wire2.BorderSizePixel = 0
wire2.ZIndex = 6
wire2.Parent = lightsBar

local bulbColors = {
    Color3.fromRGB(255, 52, 68),
    Color3.fromRGB(255, 216, 64),
    Color3.fromRGB(52, 238, 122),
    Color3.fromRGB(82, 218, 255),
    Color3.fromRGB(255, 248, 228)
}

local bulbs = {}

local function addBulbRow(yWire, count, offsetShift)
    for i = 1, count do
        local xFrac = ((i - 0.5) / count) + (offsetShift or 0)
        xFrac = math.clamp(xFrac, 0.05, 0.95)
        local color = bulbColors[((i + math.floor(yWire)) % #bulbColors) + 1]

        local cap = Instance.new("Frame")
        cap.Size = UDim2.fromOffset(6, 4)
        cap.AnchorPoint = Vector2.new(0.5, 0)
        cap.Position = UDim2.new(xFrac, 0, 0, yWire)
        cap.BackgroundColor3 = Color3.fromRGB(48, 82, 56)
        cap.BorderSizePixel = 0
        cap.ZIndex = 7
        cap.Parent = lightsBar

        local bulb = Instance.new("Frame")
        bulb.Size = UDim2.fromOffset(9, 11)
        bulb.AnchorPoint = Vector2.new(0.5, 0)
        bulb.Position = UDim2.new(xFrac, 0, 0, yWire + 3)
        bulb.BackgroundColor3 = color
        bulb.BorderSizePixel = 0
        bulb.ZIndex = 7
        bulb.Parent = lightsBar

        local bc = Instance.new("UICorner")
        bc.CornerRadius = UDim.new(1, 0)
        bc.Parent = bulb

        local glow = Instance.new("UIStroke")
        glow.Color = color
        glow.Thickness = 2.2
        glow.Transparency = 0.25
        glow.Parent = bulb

        table.insert(bulbs, { frame = bulb, stroke = glow, group = (i + math.floor(yWire)) % 2 })
    end
end

addBulbRow(3, 12, 0)
addBulbRow(19, 10, 0.02)

local function addHangingBauble(xPos, baubleColor, stringLen)
    local hanger = Instance.new("Frame")
    hanger.Size = UDim2.fromOffset(18, stringLen + 14)
    hanger.Position = UDim2.fromOffset(xPos, 100)
    hanger.BackgroundTransparency = 1
    hanger.ZIndex = 7
    hanger.Parent = frame

    local thread = Instance.new("Frame")
    thread.Size = UDim2.fromOffset(2, stringLen)
    thread.Position = UDim2.fromOffset(8, 0)
    thread.BackgroundColor3 = Color3.fromRGB(245, 208, 108)
    thread.BorderSizePixel = 0
    thread.ZIndex = 7
    thread.Parent = hanger

    local topCap = Instance.new("Frame")
    topCap.Size = UDim2.fromOffset(6, 4)
    topCap.Position = UDim2.fromOffset(6, stringLen - 1)
    topCap.BackgroundColor3 = Color3.fromRGB(255, 224, 124)
    topCap.BorderSizePixel = 0
    topCap.ZIndex = 8
    topCap.Parent = hanger

    local orb = Instance.new("Frame")
    orb.Size = UDim2.fromOffset(14, 14)
    orb.Position = UDim2.fromOffset(2, stringLen + 2)
    orb.BackgroundColor3 = baubleColor
    orb.BorderSizePixel = 0
    orb.ZIndex = 8
    orb.Parent = hanger
    Instance.new("UICorner", orb).CornerRadius = UDim.new(1, 0)

    local shine = Instance.new("Frame")
    shine.Size = UDim2.fromOffset(4, 4)
    shine.Position = UDim2.fromOffset(4, 3)
    shine.BackgroundColor3 = Color3.fromRGB(255, 252, 240)
    shine.BorderSizePixel = 0
    shine.ZIndex = 9
    shine.Parent = orb
    Instance.new("UICorner", shine).CornerRadius = UDim.new(1, 0)
end

addHangingBauble(12, Color3.fromRGB(235, 38, 54), 10)
addHangingBauble(282, Color3.fromRGB(28, 148, 82), 10)

task.spawn(function()
    local phase = 0
    while running and lightsBar.Parent do
        phase = 1 - phase
        for _, b in ipairs(bulbs) do
            local lit = (b.group == phase)
            TweenService:Create(
                b.frame,
                TweenInfo.new(0.55, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut),
                { BackgroundTransparency = lit and 0 or 0.55 }
            ):Play()
            TweenService:Create(
                b.stroke,
                TweenInfo.new(0.55, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut),
                { Transparency = lit and 0.1 or 0.85 }
            ):Play()
        end
        task.wait(0.6)
    end
end)

--========================================================
-- FESTIVE CHRISTMAS BANNER (Tree, Wreath, Gift & Farm Status)
--========================================================

local sceneBanner = Instance.new("Frame")
sceneBanner.Name = "FestiveBanner"
sceneBanner.Size = UDim2.new(1, -24, 0, 62)
sceneBanner.Position = UDim2.fromOffset(12, 104)
sceneBanner.BackgroundColor3 = Color3.fromRGB(16, 44, 52)
sceneBanner.BorderSizePixel = 0
sceneBanner.ClipsDescendants = true
sceneBanner.ZIndex = 4
sceneBanner.Parent = frame

local sceneGrad = Instance.new("UIGradient")
sceneGrad.Color = ColorSequence.new({
    ColorSequenceKeypoint.new(0.0, Color3.fromRGB(14, 34, 56)),
    ColorSequenceKeypoint.new(0.65, Color3.fromRGB(22, 58, 52)),
    ColorSequenceKeypoint.new(1.0, Color3.fromRGB(64, 20, 34))
})
sceneGrad.Rotation = 15
sceneGrad.Parent = sceneBanner

local sceneCorner = Instance.new("UICorner")
sceneCorner.CornerRadius = UDim.new(0, 10)
sceneCorner.Parent = sceneBanner

local sceneStroke = Instance.new("UIStroke")
sceneStroke.Color = Color3.fromRGB(245, 204, 102)
sceneStroke.Transparency = 0.35
sceneStroke.Thickness = 1.4
sceneStroke.Parent = sceneBanner

local groundSnow = Instance.new("Frame")
groundSnow.Size = UDim2.new(1, 20, 0, 15)
groundSnow.Position = UDim2.new(0, -10, 1, -11)
groundSnow.BackgroundColor3 = Color3.fromRGB(244, 251, 255)
groundSnow.BorderSizePixel = 0
groundSnow.ZIndex = 5
groundSnow.Parent = sceneBanner
Instance.new("UICorner", groundSnow).CornerRadius = UDim.new(1, 0)

local treeHolder = Instance.new("Frame")
treeHolder.Size = UDim2.fromOffset(48, 54)
treeHolder.Position = UDim2.fromOffset(8, 4)
treeHolder.BackgroundTransparency = 1
treeHolder.ZIndex = 6
treeHolder.Parent = sceneBanner

local trunk = Instance.new("Frame")
trunk.Size = UDim2.fromOffset(8, 10)
trunk.AnchorPoint = Vector2.new(0.5, 0)
trunk.Position = UDim2.fromOffset(24, 42)
trunk.BackgroundColor3 = Color3.fromRGB(115, 68, 36)
trunk.BorderSizePixel = 0
trunk.ZIndex = 6
trunk.Parent = treeHolder
Instance.new("UICorner", trunk).CornerRadius = UDim.new(0, 2)

local tiers = {
    { w = 38, h = 14, y = 30, col = Color3.fromRGB(20, 118, 62) },
    { w = 30, h = 13, y = 20, col = Color3.fromRGB(28, 144, 76) },
    { w = 20, h = 12, y = 11, col = Color3.fromRGB(40, 172, 92) }
}
for _, t in ipairs(tiers) do
    local tier = Instance.new("Frame")
    tier.Size = UDim2.fromOffset(t.w, t.h)
    tier.AnchorPoint = Vector2.new(0.5, 0)
    tier.Position = UDim2.fromOffset(24, t.y)
    tier.BackgroundColor3 = t.col
    tier.BorderSizePixel = 0
    tier.ZIndex = 7
    tier.Parent = treeHolder
    Instance.new("UICorner", tier).CornerRadius = UDim.new(0, 5)
end

local treeOrnaments = {
    { x = 15, y = 34, col = Color3.fromRGB(255, 56, 70) },
    { x = 31, y = 35, col = Color3.fromRGB(255, 214, 72) },
    { x = 23, y = 31, col = Color3.fromRGB(88, 218, 255) },
    { x = 17, y = 23, col = Color3.fromRGB(255, 214, 72) },
    { x = 29, y = 24, col = Color3.fromRGB(255, 56, 70) },
    { x = 23, y = 15, col = Color3.fromRGB(255, 248, 224) }
}
for _, o in ipairs(treeOrnaments) do
    local orb = Instance.new("Frame")
    orb.Size = UDim2.fromOffset(4, 4)
    orb.Position = UDim2.fromOffset(o.x, o.y)
    orb.BackgroundColor3 = o.col
    orb.BorderSizePixel = 0
    orb.ZIndex = 8
    orb.Parent = treeHolder
    Instance.new("UICorner", orb).CornerRadius = UDim.new(1, 0)
end

local starDot = Instance.new("Frame")
starDot.Size = UDim2.fromOffset(8, 8)
starDot.AnchorPoint = Vector2.new(0.5, 0.5)
starDot.Position = UDim2.fromOffset(24, 6)
starDot.BackgroundColor3 = Color3.fromRGB(255, 228, 92)
starDot.BorderSizePixel = 0
starDot.ZIndex = 9
starDot.Parent = treeHolder
Instance.new("UICorner", starDot).CornerRadius = UDim.new(1, 0)
local starGlow = Instance.new("UIStroke", starDot)
starGlow.Color = Color3.fromRGB(255, 246, 175)
starGlow.Thickness = 2

local giftBox = Instance.new("Frame")
giftBox.Size = UDim2.fromOffset(11, 10)
giftBox.Position = UDim2.fromOffset(42, 41)
giftBox.BackgroundColor3 = Color3.fromRGB(225, 42, 58)
giftBox.BorderSizePixel = 0
giftBox.ZIndex = 7
giftBox.Parent = treeHolder
Instance.new("UICorner", giftBox).CornerRadius = UDim.new(0, 2)

local giftRibbon = Instance.new("Frame")
giftRibbon.Size = UDim2.new(0, 3, 1, 0)
giftRibbon.Position = UDim2.fromOffset(4, 0)
giftRibbon.BackgroundColor3 = Color3.fromRGB(255, 216, 92)
giftRibbon.BorderSizePixel = 0
giftRibbon.ZIndex = 8
giftRibbon.Parent = giftBox

local wreathBadge = Instance.new("Frame")
wreathBadge.Size = UDim2.fromOffset(22, 22)
wreathBadge.Position = UDim2.new(1, -28, 0, 5)
wreathBadge.BackgroundTransparency = 1
wreathBadge.ZIndex = 7
wreathBadge.Parent = sceneBanner

local wreathRing = Instance.new("Frame")
wreathRing.Size = UDim2.fromOffset(18, 18)
wreathRing.Position = UDim2.fromOffset(2, 2)
wreathRing.BackgroundTransparency = 1
wreathRing.ZIndex = 7
wreathRing.Parent = wreathBadge
Instance.new("UICorner", wreathRing).CornerRadius = UDim.new(1, 0)
local wStroke = Instance.new("UIStroke", wreathRing)
wStroke.Color = Color3.fromRGB(34, 158, 82)
wStroke.Thickness = 3.5

local wreathBow = Instance.new("Frame")
wreathBow.Size = UDim2.fromOffset(8, 6)
wreathBow.AnchorPoint = Vector2.new(0.5, 0.5)
wreathBow.Position = UDim2.fromOffset(11, 2)
wreathBow.BackgroundColor3 = Color3.fromRGB(255, 44, 62)
wreathBow.BorderSizePixel = 0
wreathBow.ZIndex = 8
wreathBow.Parent = wreathBadge
Instance.new("UICorner", wreathBow).CornerRadius = UDim.new(1, 0)

local statusTitle = Instance.new("TextLabel")
statusTitle.Size = UDim2.new(1, -96, 0, 16)
statusTitle.Position = UDim2.fromOffset(64, 8)
statusTitle.BackgroundTransparency = 1
statusTitle.Text = "FARM STATUS"
statusTitle.TextColor3 = Color3.fromRGB(255, 226, 134)
statusTitle.Font = Enum.Font.GothamBlack
statusTitle.TextSize = 10
statusTitle.TextXAlignment = Enum.TextXAlignment.Left
statusTitle.ZIndex = 7
statusTitle.Parent = sceneBanner

local status = Instance.new("TextLabel")
status.Size = UDim2.new(1, -76, 0, 24)
status.Position = UDim2.fromOffset(64, 24)
status.BackgroundTransparency = 1
status.Text = "Initializing..."
status.TextColor3 = Color3.fromRGB(198, 255, 220)
status.Font = Enum.Font.GothamSemibold
status.TextSize = 11
status.TextXAlignment = Enum.TextXAlignment.Left
status.TextTruncate = Enum.TextTruncate.AtEnd
status.ZIndex = 7
status.Parent = sceneBanner

local lastStatusText = "Initializing..."

local function setStatus(text)
    if text == lastStatusText then return end

    lastStatusText = text
    status.Text = text
end

--========================================================
-- REOPEN TAG + MINIMIZE / CLOSE BUTTONS
--========================================================

local reopenButton = Instance.new("TextButton")
reopenButton.Name = "ReopenButton"
reopenButton.Size = UDim2.fromOffset(146, 34)
reopenButton.Position = UDim2.new(0, 24, 0.12, 0)
reopenButton.BackgroundColor3 = Color3.fromRGB(172, 24, 38)
reopenButton.BorderSizePixel = 0
reopenButton.Text = "* Project 42 Xmas *"
reopenButton.TextColor3 = Color3.fromRGB(255, 240, 180)
reopenButton.Font = Enum.Font.GothamBlack
reopenButton.TextSize = 12
reopenButton.Visible = false
reopenButton.Parent = gui

local reopenCorner = Instance.new("UICorner")
reopenCorner.CornerRadius = UDim.new(0, 10)
reopenCorner.Parent = reopenButton

local reopenStroke = Instance.new("UIStroke")
reopenStroke.Color = Color3.fromRGB(255, 218, 108)
reopenStroke.Thickness = 2
reopenStroke.Parent = reopenButton

local minimizeButton = Instance.new("TextButton")
minimizeButton.Name = "MinimizeButton"
minimizeButton.Size = UDim2.fromOffset(28, 26)
minimizeButton.Position = UDim2.new(1, -68, 0, 8)
minimizeButton.BackgroundColor3 = Color3.fromRGB(28, 118, 68)
minimizeButton.BorderSizePixel = 0
minimizeButton.Text = "-"
minimizeButton.TextColor3 = Color3.new(1, 1, 1)
minimizeButton.Font = Enum.Font.GothamBlack
minimizeButton.TextSize = 20
minimizeButton.ZIndex = 8
minimizeButton.Parent = header

Instance.new("UICorner", minimizeButton).CornerRadius = UDim.new(0, 7)
local minStroke = Instance.new("UIStroke", minimizeButton)
minStroke.Color = Color3.fromRGB(255, 224, 130)
minStroke.Thickness = 1

local closeButton = Instance.new("TextButton")
closeButton.Name = "CloseButton"
closeButton.Size = UDim2.fromOffset(28, 26)
closeButton.Position = UDim2.new(1, -35, 0, 8)
closeButton.BackgroundColor3 = Color3.fromRGB(96, 18, 28)
closeButton.BorderSizePixel = 0
closeButton.Text = "X"
closeButton.TextColor3 = Color3.new(1, 1, 1)
closeButton.Font = Enum.Font.GothamBlack
closeButton.TextSize = 15
closeButton.ZIndex = 8
closeButton.Parent = header

Instance.new("UICorner", closeButton).CornerRadius = UDim.new(0, 7)
local closeStroke = Instance.new("UIStroke", closeButton)
closeStroke.Color = Color3.fromRGB(255, 224, 130)
closeStroke.Thickness = 1

track(closeButton.MouseButton1Click:Connect(function()
    reopenButton.Position = outerFrame.Position
    outerFrame.Visible = false
    reopenButton.Visible = true
end))

track(reopenButton.MouseButton1Click:Connect(function()
    outerFrame.Position = reopenButton.Position
    outerFrame.Visible = true
    reopenButton.Visible = false
end))

--========================================================
-- DRAGGING
--========================================================

local dragging = false
local dragInput = nil
local dragStart = nil
local startX, startY = 0, 0
local dragConnection = nil

local function stopDrag()
    dragging = false
    dragInput = nil

    if dragConnection then
        dragConnection:Disconnect()
        dragConnection = nil
    end
end

local function onDragMove(input)
    if not dragging then return end

    if input == dragInput
        or input.UserInputType == Enum.UserInputType.MouseMovement then

        local delta = input.Position - dragStart

        local screen = gui.AbsoluteSize
        local size = outerFrame.AbsoluteSize

        local x = math.clamp(startX + delta.X, 0, math.max(0, screen.X - size.X))
        local y = math.clamp(startY + delta.Y, 0, math.max(0, screen.Y - 74))

        outerFrame.Position = UDim2.fromOffset(x, y)
    end
end

track(header.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then

        stopDrag()

        dragging = true
        dragInput = input
        dragStart = input.Position

        local absolute = outerFrame.AbsolutePosition - gui.AbsolutePosition
        startX, startY = absolute.X, absolute.Y

        dragConnection = UserInputService.InputChanged:Connect(onDragMove)

        local endedConnection
        endedConnection = input.Changed:Connect(function()
            if input.UserInputState == Enum.UserInputState.End then
                endedConnection:Disconnect()

                if dragInput == input then
                    stopDrag()
                end
            end
        end)
    end
end))

--========================================================
-- CONTROLS CONTAINER & FOOTER SNOWDRIFT
--========================================================

local controls = Instance.new("Frame")
controls.Size = UDim2.new(1, -24, 1, -184)
controls.Position = UDim2.fromOffset(12, 172)
controls.BackgroundTransparency = 1
controls.ZIndex = 4
controls.Parent = frame

local layout = Instance.new("UIListLayout")
layout.Padding = UDim.new(0, 6)
layout.SortOrder = Enum.SortOrder.LayoutOrder
layout.Parent = controls

local bottomSnow = Instance.new("Frame")
bottomSnow.Name = "BottomSnow"
bottomSnow.Size = UDim2.new(1, 16, 0, 14)
bottomSnow.Position = UDim2.new(0, -8, 1, -8)
bottomSnow.BackgroundColor3 = Color3.fromRGB(246, 252, 255)
bottomSnow.BackgroundTransparency = 0.05
bottomSnow.BorderSizePixel = 0
bottomSnow.ZIndex = 8
bottomSnow.Parent = frame
Instance.new("UICorner", bottomSnow).CornerRadius = UDim.new(1, 0)

--========================================================
-- MINIMIZE
--========================================================

local minimized = false
local sizeTween = nil

local function setMinimized(state)
    minimized = state
    minimizeButton.Text = state and "+" or "-"

    if sizeTween then
        sizeTween:Cancel()
    end

    lightsBar.Visible = not state
    sceneBanner.Visible = not state
    controls.Visible = not state
    snowLayer.Visible = not state
    bottomSnow.Visible = not state

    sizeTween = TweenService:Create(
        outerFrame,
        TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
        { Size = state and MINI_SIZE or FULL_SIZE }
    )

    sizeTween:Play()
end

track(minimizeButton.MouseButton1Click:Connect(function()
    setMinimized(not minimized)
end))

--========================================================
-- GUI CONTROLS
--========================================================

local function createButton(text, order, callback)
    local button = Instance.new("TextButton")

    button.Size = UDim2.new(1, 0, 0, 36)
    button.BackgroundColor3 = Color3.fromRGB(28, 96, 64)
    button.BorderSizePixel = 0

    button.Text = text
    button.TextColor3 = Color3.fromRGB(255, 246, 218)
    button.Font = Enum.Font.GothamBold
    button.TextSize = 12
    button.ZIndex = 5

    button.LayoutOrder = order
    button.Parent = controls

    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 8)
    c.Parent = button

    local bgGrad = Instance.new("UIGradient")
    bgGrad.Color = ColorSequence.new({
        ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 255, 255)),
        ColorSequenceKeypoint.new(1, Color3.fromRGB(205, 215, 210))
    })
    bgGrad.Rotation = 90
    bgGrad.Parent = button

    local s = Instance.new("UIStroke")
    s.Color = Color3.fromRGB(245, 204, 102)
    s.Transparency = 0.5
    s.Thickness = 1.2
    s.Parent = button

    local frost = Instance.new("Frame")
    frost.Size = UDim2.new(1, -12, 0, 2)
    frost.Position = UDim2.fromOffset(6, 1)
    frost.BackgroundColor3 = Color3.fromRGB(252, 255, 255)
    frost.BackgroundTransparency = 0.35
    frost.BorderSizePixel = 0
    frost.ZIndex = 6
    frost.Parent = button
    Instance.new("UICorner", frost).CornerRadius = UDim.new(1, 0)

    track(button.MouseEnter:Connect(function()
        TweenService:Create(
            s,
            TweenInfo.new(0.12),
            { Transparency = 0.1, Thickness = 1.6 }
        ):Play()
    end))

    track(button.MouseLeave:Connect(function()
        TweenService:Create(
            s,
            TweenInfo.new(0.12),
            { Transparency = 0.5, Thickness = 1.2 }
        ):Play()
    end))

    track(button.MouseButton1Click:Connect(callback))

    return button
end

local fruitButton
local priorityButton
local plantButton
local harvestButton
local moveButton
local eatButton
local eatFruitButton
local radiusButton
local speedButton

local function updateUI()
    fruitButton.Text = "Farm Fruit: " .. fruit

    priorityButton.Text = "Search Priority: " .. searchPriority

    plantButton.Text = "Auto Plant: " ..
        (autoPlant and "ON" or "OFF")

    harvestButton.Text = "Auto Harvest: " ..
        (autoHarvest and "ON" or "OFF")

    moveButton.Text = "Movement: " ..
        (autoMove and "ON" or "OFF")

    eatButton.Text = "Auto Eat: " ..
        (autoEat and "ON" or "OFF")

    eatFruitButton.Text = "Eat Fruit: " .. eatFruitName

    radiusButton.Text = "Search Radius: " .. searchRadius

    speedButton.Text = "Movement Speed: " .. moveSpeed

    local ON_COLOR = Color3.fromRGB(26, 134, 74)
    local OFF_COLOR = Color3.fromRGB(148, 32, 44)

    plantButton.BackgroundColor3 = autoPlant and ON_COLOR or OFF_COLOR
    harvestButton.BackgroundColor3 = autoHarvest and ON_COLOR or OFF_COLOR
    moveButton.BackgroundColor3 = autoMove and ON_COLOR or OFF_COLOR
    eatButton.BackgroundColor3 = autoEat and ON_COLOR or OFF_COLOR

    fruitButton.BackgroundColor3 = Color3.fromRGB(164, 38, 52)
    eatFruitButton.BackgroundColor3 = Color3.fromRGB(142, 46, 76)
    radiusButton.BackgroundColor3 = Color3.fromRGB(26, 86, 108)
    speedButton.BackgroundColor3 = Color3.fromRGB(26, 86, 108)

    priorityButton.BackgroundColor3 =
        searchPriority == "Plant Boxes"
        and Color3.fromRGB(168, 42, 54)
        or Color3.fromRGB(28, 116, 70)
end

fruitButton = createButton("Farm Fruit", 1, function()
    local index = table.find(CONFIG.Fruits, fruit) or 1
    local nextFruit = CONFIG.Fruits[(index % #CONFIG.Fruits) + 1]

    if selectFruit(nextFruit) then
        setStatus("Selected: " .. nextFruit)
    else
        setStatus("Fruit unavailable: " .. nextFruit)
    end

    updateUI()
end)

priorityButton = createButton("Search Priority", 2, function()
    searchPriority = searchPriority == "Plant Boxes"
        and "Plants"
        or "Plant Boxes"

    stopMovement()
    updateUI()
end)

plantButton = createButton("Auto Plant", 3, function()
    autoPlant = not autoPlant
    updateUI()
end)

harvestButton = createButton("Auto Harvest", 4, function()
    autoHarvest = not autoHarvest
    updateUI()
end)

moveButton = createButton("Movement", 5, function()
    autoMove = not autoMove

    if not autoMove then
        stopMovement()
    end

    updateUI()
end)

eatButton = createButton("Auto Eat", 6, function()
    autoEat = not autoEat
    updateUI()
end)

eatFruitButton = createButton("Eat Fruit", 7, function()
    local index = table.find(CONFIG.Fruits, eatFruitName) or 1
    eatFruitName = CONFIG.Fruits[(index % #CONFIG.Fruits) + 1]
    setStatus("Eat Fruit: " .. eatFruitName)
    updateUI()
end)

radiusButton = createButton("Search Radius", 8, function()
    searchRadius = searchRadius + CONFIG.RadiusStep

    if searchRadius > CONFIG.MaxRadius then
        searchRadius = CONFIG.MinRadius
    end

    updateUI()
end)

speedButton = createButton("Movement Speed", 9, function()
    moveSpeed = moveSpeed + 1

    if moveSpeed > CONFIG.MaxSpeed then
        moveSpeed = CONFIG.MinSpeed
    end

    updateUI()
end)

--========================================================
-- INITIALIZATION
--========================================================

updateUI()

local function initialize()
    updateHoe()

    if currentHoeName then
        if selectFruit(CONFIG.DefaultFruit) then
            setStatus("Ready | " .. currentHoeName)
        else
            setStatus("Bloodfruit missing from inventory")
        end
    else
        setStatus("Waiting for equipped Hoe")
    end
end

initialize()

--========================================================
-- AUTO EAT LOOP
--========================================================

task.spawn(function()
    while running do
        if autoEat then
            local hunger = getHunger()

            if hunger and hunger < hungerThreshold then
                eatFruit()
            end
        end

        task.wait(CONFIG.EatCheckInterval)
    end
end)

--========================================================
-- MAIN LOOP
--========================================================

task.spawn(function()
    while running do
        local success, err = pcall(function()
            refreshCache()

            updateHoe()

            if not currentHoeData then
                setStatus("Equip a Hoe")
                return
            end

            if Toolbar.selectedFood ~= fruit then
                local now = os.clock()

                if now - lastSelectAttempt >= CONFIG.SelectRetry then
                    lastSelectAttempt = now
                    selectFruit(fruit)
                end
            end

            local canPlant = Toolbar.selectedFood == fruit

            if canPlant then
                setStatus(currentHoeName
                    .. " | Plt: "
                    .. plantCooldown
                    .. "s | Spd: "
                    .. moveSpeed
                    .. " | Ripe: "
                    .. cropCount)
            else
                setStatus("No " .. fruit .. " selected, harvesting | Ripe: " .. cropCount)
            end

            updatePlanting()
            harvestNearby()
            updateMovement(canPlant)
        end)

        if not success then
            throttledWarn("loop", "[Project 42] Error:", err)
            setStatus("Recovering...")
        end

        task.wait(CONFIG.ScanInterval)
    end
end)

--========================================================
-- RESPAWN
--========================================================

track(Player.CharacterAdded:Connect(function()
    stopMovement()

    currentHoeName = nil
    currentHoeData = nil

    cachedCharacter = nil

    table.clear(plantAttempts)
    boxWatch = nil

    task.wait(1)

    if not running then return end

    lastCache = 0
    initialize()
end))

--========================================================
-- CLEANUP
--========================================================

local function cleanup()
    running = false

    stopMovement()
    stopDrag()

    for _, connection in ipairs(connections) do
        pcall(function()
            connection:Disconnect()
        end)
    end

    table.clear(connections)

    if gui then
        gui:Destroy()
    end
end

Env.Project42_Cleanup = cleanup

if typeof(script) == "Instance" then
    track(script.Destroying:Connect(cleanup))
end

print("====================================")
print("PROJECT 42 | CHRISTMAS EDITION")
print("Farm Fruit: " .. fruit)
print("Plant Cooldown: " .. plantCooldown .. "s")
print("Eat Fruit: " .. eatFruitName .. " (< " .. hungerThreshold .. " hunger)")
print("Anti-AFK: " .. (CONFIG.AntiAFK and "Enabled" or "Disabled"))
print("Build: OPTIMIZED + FAST PLANT UI")
print("====================================")
