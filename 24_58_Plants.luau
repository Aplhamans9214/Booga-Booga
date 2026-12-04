--========================================================
-- PROJECT 42 | FRUIT AUTO FARM
-- Christmas Edition  (optimized build + auto eat)
--========================================================

--// SINGLE-INSTANCE GUARD
-- Re-executing used to leave the old farm loop running next to the
-- new one (double the work = lag). This shuts the old one down first.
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

    AutoPlant = true,
    AutoHarvest = true,
    AutoMove = true,

    -- Auto Eat config
    AutoEat = true,
    EatFruit = "Bloodfruit",
    HungerThreshold = 70,
    EatCheckInterval = 0.25,
    EatCooldown = 1.2,

    SearchPriority = "Plant Boxes",

    ScanInterval = 0.20,

    -- Plant boxes / crops are now tracked through events.
    -- This is only a slow safety re-scan in case an event is missed.
    RescanInterval = 15,

    -- Minimum delay between fruit re-select attempts (stops spam + lag)
    SelectRetry = 0.5,

    -- Harvest = the same action as pressing F on a ripe plant (Pickup packet).
    -- The game checks 25 studs on the client; 22 leaves a safety margin.
    HarvestRange = 22,
    HarvestRetry = 1.5,      -- seconds before re-sending the same plant
    HarvestBackoff = 10,     -- seconds to wait if a plant keeps not harvesting
    MaxHarvestPerTick = 3,

    -- If nothing of the preferred type is found, go to the other type.
    -- Set to false for strict "only go to X" behaviour.
    FallbackToOtherTarget = true,

    PlantRetry = 1.5,
    HeightOffset = 1.5
}

--// SERVICES
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")
local CollectionService = game:GetService("CollectionService")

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

local autoPlant = CONFIG.AutoPlant
local autoHarvest = CONFIG.AutoHarvest
local autoMove = CONFIG.AutoMove
local autoEat = CONFIG.AutoEat

local eatFruitName = CONFIG.EatFruit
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
local lastCache = 0
local lastSelectAttempt = 0

local running = true
local connections = {}

local function track(connection)
    connections[#connections + 1] = connection
    return connection
end

--========================================================
-- SMALL HELPERS
--========================================================

-- Squared distance without the sqrt/square round trip
local function distSq(a, b)
    local dx = a.X - b.X
    local dy = a.Y - b.Y
    local dz = a.Z - b.Z

    return dx * dx + dy * dy + dz * dz
end

-- Prevents console spam (printing every 0.2s causes real lag)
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

    -- Only rebuild the table when something actually changed
    -- (this runs every tick, so no needless garbage)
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
-- TRACKING (event driven, replaces polling GetDescendants)
--========================================================

-- Plant Boxes live directly under workspace.Deployables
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

        -- free the retry entry so plantAttempts can't grow forever
        local id = inst:GetAttribute("EntityID")

        if id then
            plantAttempts[id] = nil
        end
    end
end

-- Harvestable plants are found through the game's own "Pickup" tag.
-- That is exactly what pressing F on a plant checks (functions.getItem),
-- so a plant that is not ripe is never in this list, and it does not
-- matter which folder the game puts planted crops in.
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

    -- forget old harvest records
    local now = os.clock()

    for id, record in pairs(harvestAttempts) do
        if now - record.time > 60 then
            harvestAttempts[id] = nil
        end
    end
end

-- A plant that keeps getting sent but never disappears is skipped for a while
local function harvestBlocked(entityID, now)
    local record = harvestAttempts[entityID]

    return record ~= nil
        and record.count >= 3
        and now - record.time < CONFIG.HarvestBackoff
end

-- Slow safety net only (every RescanInterval seconds)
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

-- Closest free Plant Box within radius (squared).
-- Cheap rejections happen first; tables are only built for the winner.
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

                if entityID and (box.PrimaryPart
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
-- AUTO PLANT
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

    if now - lastPlantRequest < currentHoeData.plantSpeed then
        return
    end

    local previous = plantAttempts[info.entityID] or 0

    if now - previous < CONFIG.PlantRetry then
        return
    end

    if not canUseTool(currentHoeData.plantSpeed) then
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

    -- Cooldown gates first: no point scanning while we can't plant anyway
    if os.clock() - lastPlantRequest < currentHoeData.plantSpeed then
        return
    end

    if not canUseTool(currentHoeData.plantSpeed) then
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
-- Same action as pressing F on a ripe plant:
--   Packets.Pickup.send(EntityID)   (game checks 25 studs client side)
-- The old version swung the hoe, which is not how plants are harvested.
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

                -- a long gap means a new grow cycle, so start counting again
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
-- MOVEMENT
-- NO FACE TOWARD TARGET
-- PRESERVES EXISTING CHARACTER ROTATION
--========================================================

local function stopMovement()
    currentTargetFallback = false

    if currentTween then
        currentTween:Cancel()
        currentTween = nil
    end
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

    if distance < 2 then return end

    stopMovement()

    -- IMPORTANT:
    -- Preserve the character's current rotation.
    -- Do not face toward the Plant Box.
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
        return
    end

    local moving = currentTween ~= nil
        and currentTween.PlaybackState == Enum.PlaybackState.Playing

    -- Walking to the preferred target: leave it alone until we arrive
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

    -- SEARCH PRIORITY
    --   "Plant Boxes" -> empty plant boxes first, harvestable plants second
    --   "Plants"      -> harvestable plants first, empty plant boxes second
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

    -- While already walking to a fallback target only the preferred type
    -- is checked, so we switch the moment something better shows up.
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
    else
        stopMovement()
    end
end

--========================================================
-- GUI
--========================================================

local oldGUI = PlayerGui:FindFirstChild("Project42")

if oldGUI then
    oldGUI:Destroy()
end

local FULL_SIZE = UDim2.fromOffset(290, 430)
local MINI_SIZE = UDim2.fromOffset(290, 65)

local gui = Instance.new("ScreenGui")
gui.Name = "Project42"
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = PlayerGui

local frame = Instance.new("Frame")
frame.Size = FULL_SIZE
frame.Position = UDim2.new(0, 25, 0.3, 0)
frame.BackgroundColor3 = Color3.fromRGB(20, 37, 32)
frame.BorderSizePixel = 0
frame.ClipsDescendants = true
frame.Parent = gui

local corner = Instance.new("UICorner")
corner.CornerRadius = UDim.new(0, 12)
corner.Parent = frame

local outline = Instance.new("UIStroke")
outline.Color = Color3.fromRGB(197, 157, 76)
outline.Thickness = 2
outline.Parent = frame

local header = Instance.new("Frame")
header.Name = "Header"
header.Size = UDim2.new(1, 0, 0, 65)
header.BackgroundColor3 = Color3.fromRGB(150, 39, 48)
header.BorderSizePixel = 0
header.Parent = frame

local headerCorner = Instance.new("UICorner")
headerCorner.CornerRadius = UDim.new(0, 12)
headerCorner.Parent = header

local title = Instance.new("TextLabel")
title.Size = UDim2.new(1, -84, 0, 38)
title.Position = UDim2.fromOffset(10, 5)
title.BackgroundTransparency = 1
title.Text = "FRUIT AUTO FARM"
title.TextColor3 = Color3.fromRGB(255, 229, 170)
title.Font = Enum.Font.GothamBlack
title.TextSize = 17
title.TextXAlignment = Enum.TextXAlignment.Left
title.TextTruncate = Enum.TextTruncate.AtEnd
title.Parent = header

-- Close hides the main panel; this small button always remains available to reopen it.
local reopenButton = Instance.new("TextButton")
reopenButton.Name = "ReopenButton"
reopenButton.Size = UDim2.fromOffset(112, 30)
reopenButton.Position = UDim2.new(0, 25, 0.3, 0)
reopenButton.BackgroundColor3 = Color3.fromRGB(150, 39, 48)
reopenButton.BorderSizePixel = 0
reopenButton.Text = "Project 42"
reopenButton.TextColor3 = Color3.fromRGB(255, 229, 170)
reopenButton.Font = Enum.Font.GothamBold
reopenButton.TextSize = 11
reopenButton.Visible = false
reopenButton.Parent = gui

local reopenCorner = Instance.new("UICorner")
reopenCorner.CornerRadius = UDim.new(0, 8)
reopenCorner.Parent = reopenButton

-- Minimize button (collapses the panel down to just the header)
local minimizeButton = Instance.new("TextButton")
minimizeButton.Name = "MinimizeButton"
minimizeButton.Size = UDim2.fromOffset(28, 26)
minimizeButton.Position = UDim2.new(1, -66, 0, 5)
minimizeButton.BackgroundColor3 = Color3.fromRGB(36, 91, 64)
minimizeButton.BorderSizePixel = 0
minimizeButton.Text = "-"
minimizeButton.TextColor3 = Color3.new(1, 1, 1)
minimizeButton.Font = Enum.Font.GothamBlack
minimizeButton.TextSize = 22
minimizeButton.Parent = header

local minimizeCorner = Instance.new("UICorner")
minimizeCorner.CornerRadius = UDim.new(0, 6)
minimizeCorner.Parent = minimizeButton

local closeButton = Instance.new("TextButton")
closeButton.Name = "CloseButton"
closeButton.Size = UDim2.fromOffset(28, 26)
closeButton.Position = UDim2.new(1, -34, 0, 5)
closeButton.BackgroundColor3 = Color3.fromRGB(105, 28, 36)
closeButton.BorderSizePixel = 0
closeButton.Text = "X"
closeButton.TextColor3 = Color3.new(1, 1, 1)
closeButton.Font = Enum.Font.GothamBlack
closeButton.TextSize = 20
closeButton.Parent = header

local closeCorner = Instance.new("UICorner")
closeCorner.CornerRadius = UDim.new(0, 6)
closeCorner.Parent = closeButton

track(closeButton.MouseButton1Click:Connect(function()
    -- reopen button appears where the panel was
    reopenButton.Position = frame.Position
    frame.Visible = false
    reopenButton.Visible = true
end))

track(reopenButton.MouseButton1Click:Connect(function()
    frame.Position = reopenButton.Position
    frame.Visible = true
    reopenButton.Visible = false
end))

--========================================================
-- DRAGGING (header handle, mouse + touch)
-- The global InputChanged listener only exists WHILE dragging,
-- so it no longer runs on every mouse move in the game.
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
        local size = frame.AbsoluteSize

        -- keep the panel on screen (header always reachable)
        local x = math.clamp(startX + delta.X, 0, math.max(0, screen.X - size.X))
        local y = math.clamp(startY + delta.Y, 0, math.max(0, screen.Y - 65))

        frame.Position = UDim2.fromOffset(x, y)
    end
end

track(header.InputBegan:Connect(function(input)
    if input.UserInputType == Enum.UserInputType.MouseButton1
        or input.UserInputType == Enum.UserInputType.Touch then

        stopDrag()

        dragging = true
        dragInput = input
        dragStart = input.Position

        local absolute = frame.AbsolutePosition - gui.AbsolutePosition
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

local subtitle = Instance.new("TextLabel")
subtitle.Size = UDim2.new(1, -20, 0, 16)
subtitle.Position = UDim2.fromOffset(10, 43)
subtitle.BackgroundTransparency = 1
subtitle.Text = "PROJECT 42  •  CHRISTMAS EDITION"
subtitle.TextColor3 = Color3.new(1, 1, 1)
subtitle.Font = Enum.Font.GothamBold
subtitle.TextSize = 9
subtitle.Parent = header

local status = Instance.new("TextLabel")
status.Size = UDim2.new(1, -20, 0, 28)
status.Position = UDim2.fromOffset(10, 68)
status.BackgroundTransparency = 1
status.Text = "Initializing..."
status.TextColor3 = Color3.fromRGB(130, 230, 160)
status.Font = Enum.Font.GothamSemibold
status.TextSize = 11
status.Parent = frame

-- Only touches the label when the text really changed
local lastStatusText = "Initializing..."

local function setStatus(text)
    if text == lastStatusText then return end

    lastStatusText = text
    status.Text = text
end

local controls = Instance.new("Frame")
controls.Size = UDim2.new(1, -20, 1, -105)
controls.Position = UDim2.fromOffset(10, 100)
controls.BackgroundTransparency = 1
controls.Parent = frame

local layout = Instance.new("UIListLayout")
layout.Padding = UDim.new(0, 6)
layout.SortOrder = Enum.SortOrder.LayoutOrder
layout.Parent = controls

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

    status.Visible = not state
    controls.Visible = not state

    sizeTween = TweenService:Create(
        frame,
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

    button.Size = UDim2.new(1, 0, 0, 34)
    button.BackgroundColor3 = Color3.fromRGB(36, 91, 64)
    button.BorderSizePixel = 0

    button.Text = text
    button.TextColor3 = Color3.fromRGB(255, 235, 195)
    button.Font = Enum.Font.GothamBold
    button.TextSize = 12

    button.LayoutOrder = order
    button.Parent = controls

    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, 6)
    c.Parent = button

    track(button.MouseButton1Click:Connect(callback))

    return button
end

local fruitButton
local priorityButton
local plantButton
local harvestButton
local moveButton
local eatButton
local radiusButton
local speedButton

local function updateUI()
    fruitButton.Text = "Fruit: " .. fruit

    priorityButton.Text = "Search Priority: " .. searchPriority

    plantButton.Text = "Auto Plant: " ..
        (autoPlant and "ON" or "OFF")

    harvestButton.Text = "Auto Harvest: " ..
        (autoHarvest and "ON" or "OFF")

    moveButton.Text = "Movement: " ..
        (autoMove and "ON" or "OFF")

    eatButton.Text = "Auto Eat (" .. eatFruitName .. "): " ..
        (autoEat and "ON" or "OFF")

    radiusButton.Text = "Search Radius: " .. searchRadius

    speedButton.Text = "Movement Speed: " .. moveSpeed

    plantButton.BackgroundColor3 = autoPlant
        and Color3.fromRGB(30, 125, 70)
        or Color3.fromRGB(120, 45, 48)

    harvestButton.BackgroundColor3 = autoHarvest
        and Color3.fromRGB(30, 125, 70)
        or Color3.fromRGB(120, 45, 48)

    moveButton.BackgroundColor3 = autoMove
        and Color3.fromRGB(30, 125, 70)
        or Color3.fromRGB(120, 45, 48)

    eatButton.BackgroundColor3 = autoEat
        and Color3.fromRGB(30, 125, 70)
        or Color3.fromRGB(120, 45, 48)

    priorityButton.BackgroundColor3 =
        searchPriority == "Plant Boxes"
        and Color3.fromRGB(155, 48, 54)
        or Color3.fromRGB(35, 105, 70)
end

fruitButton = createButton("Fruit", 1, function()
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

radiusButton = createButton("Search Radius", 7, function()
    searchRadius = searchRadius + CONFIG.RadiusStep

    if searchRadius > CONFIG.MaxRadius then
        searchRadius = CONFIG.MinRadius
    end

    updateUI()
end)

speedButton = createButton("Movement Speed", 8, function()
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

            -- Re-select is throttled so a missing fruit can't spam the toolbar
            if Toolbar.selectedFood ~= fruit then
                local now = os.clock()

                if now - lastSelectAttempt >= CONFIG.SelectRetry then
                    lastSelectAttempt = now
                    selectFruit(fruit)
                end
            end

            -- No fruit to plant? Keep harvesting instead of freezing the farm.
            local canPlant = Toolbar.selectedFood == fruit

            if canPlant then
                setStatus(currentHoeName
                    .. " | Range: "
                    .. currentHoeData.range
                    .. " | Speed: "
                    .. moveSpeed
                    .. " | Ripe: "
                    .. cropCount)
            else
                setStatus("No " .. fruit .. " selected, harvesting only | Ripe: " .. cropCount)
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
print("PROJECT 42 | FRUIT AUTO FARM")
print("Default Fruit: Bloodfruit")
print("Auto Eat: ENABLED (< " .. hungerThreshold .. " hunger)")
print("Movement Speed: 14 - 20")
print("Search Radius: 50 - 300")
print("Character rotation: PRESERVED")
print("Build: OPTIMIZED")
print("====================================")
