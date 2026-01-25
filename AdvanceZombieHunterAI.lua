--// Smooth Path AI (Wander -> Chase -> Return) + Intermediate Features (This Lua Code Implemented on Backrooms Insanity - Level 1)
--// Author: gravioleknight
--//
--// WHAT THIS SCRIPT DOES:
--// - Wander: NPC patrols between random points in workspace.MonsterPath
--// - Chase: NPC targets the nearest valid player and chases them
--// - Return: if the target is lost, NPC returns to patrol route and resumes wandering
--// - Smooth movement: uses a waypoint-follow system driven by Humanoid.MoveToFinished
--//   (avoids constant MoveTo spam, so walk animations stay smooth)
--// - Wall handling: checks Line Of Sight; if blocked, it uses PathfindingService
--// - SafeZone rules: players inside SafeZone cannot be targeted, and the NPC will
--//   move out if it accidentally overlaps a SafeZone
--//
--// INTERMEDIATE FEATURES INCLUDED:
--// - Pathfinding costs using PathfindingModifier labels ("SafeZone", optional "Danger")
--// - Raycast-based Line Of Sight checks (wall detection)
--// - OverlapParams checks for SafeZone detection (server-side hitbox overlap)
--// - State-based AI logic (Wander / Chase / Return) with clear transitions
--// - Simple optimization choices (repath cooldown, no redundant MoveTo calls)
--//
--// ------------------------------
--// REQUIRED SETUP (MUST DO):
--// ------------------------------
--// 1) NPC Model:
--//    - Put this Script inside the NPC Model (script.Parent = the NPC)
--//    - NPC must contain:
--//       * Humanoid
--//       * HumanoidRootPart
--//
--// 2) Patrol Points:
--//    - Create a Folder in Workspace named: MonsterPath
--//    - Put multiple Parts inside it (these are patrol targets)
--//    - These Parts should be anchored and CanCollide can be OFF (recommended)
--//
--// 3) SafeZone:
--//    - Any Part named exactly "SafeZone" will be treated as a no-go area
--//    - Add a PathfindingModifier to each SafeZone Part:
--//       * Label = "SafeZone"
--//    - Optional: SafeZone can be CanCollide ON if you want it physically blocked
--//
--// 4) vars Folder (for animations / UI / debugging):
--//    - Under THIS Script, create a Folder named: vars
--//    - Inside vars, create BoolValues:
--//       * Attacking
--//       * Chasing
--//       * Wandering
--//    - The script sets these values automatically based on AI state
--//
--// ------------------------------
--// OPTIONAL SETUP:
--// ------------------------------
--// - Add PathfindingModifier.Label = "Danger" to Parts/areas you want the NPC to avoid.
--//   This script treats "Danger" as impossible (infinite cost), same as SafeZone.
--//
--// NOTES:
--// - This AI runs on the server. Smoothness depends on avoiding unnecessary MoveTo calls,
--//   which is why waypoint stepping is handled using MoveToFinished.
--// - Keep the NPC unanchored and not welded to anchored parts for best movement behavior.

---------------------------------------------------------------------
-- SETTINGS
---------------------------------------------------------------------
local SearchDistance = 100
local ZombieDamage = 67
local DamageWait = 1

local CHASE_SPEED = 25
local WANDER_SPEED = 12

---------------------------------------------------------------------
-- SERVICES / REFERENCES
---------------------------------------------------------------------
local Players = game:GetService("Players")
local PathfindingService = game:GetService("PathfindingService")

local zombie = script.Parent
local human = zombie:FindFirstChildOfClass("Humanoid")
local hroot = zombie:WaitForChild("HumanoidRootPart")

-- REQUIRED: Folder named "vars" under this Script
-- Add BoolValues: Attacking, Chasing, Wandering
local vars = script:WaitForChild("vars")
local Attacking = vars:WaitForChild("Attacking")
local Chasing = vars:WaitForChild("Chasing")
local Wandering = vars:WaitForChild("Wandering")

local spawnPos = hroot.Position
local currentState = "Wandering"

---------------------------------------------------------------------
-- PATROL POINTS
---------------------------------------------------------------------
local MonsterPathFolder = workspace:WaitForChild("MonsterPath")
local pathParts = MonsterPathFolder:GetChildren()
local currentGoalPart = nil

---------------------------------------------------------------------
-- SAFE ZONE COLLECTION (cached + refresh)
---------------------------------------------------------------------
local safeZones = {}

local function refreshSafeZones()
	table.clear(safeZones)
	local folder = workspace:FindFirstChild("Workshop") or workspace
	for _, v in pairs(folder:GetDescendants()) do
		if v.Name == "SafeZone" and v:IsA("BasePart") then
			table.insert(safeZones, v)
		end
	end
end

refreshSafeZones()

-- refresh sometimes in case you add/remove SafeZones runtime
task.spawn(function()
	while task.wait(5) do
		refreshSafeZones()
	end
end)

local function isTargetSafe(targetPart)
	if not targetPart then return true end
	if #safeZones == 0 then return false end

	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = safeZones

	local results = workspace:GetPartsInPart(targetPart, params)
	return #results > 0
end

-- Hard fallback: if the zombie itself overlaps any SafeZone, force out
local function isZombieInsideSafeZone()
	if #safeZones == 0 then return false end

	local params = OverlapParams.new()
	params.FilterType = Enum.RaycastFilterType.Include
	params.FilterDescendantsInstances = safeZones

	local results = workspace:GetPartsInPart(hroot, params)
	return #results > 0
end

---------------------------------------------------------------------
-- LINE OF SIGHT CHECK (wall detection)
---------------------------------------------------------------------
local function hasLineOfSightTo(targetPart)
	if not targetPart then return false end

	local origin = hroot.Position + Vector3.new(0, 2, 0)
	local goal = targetPart.Position + Vector3.new(0, 2, 0)
	local dir = goal - origin

	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Blacklist
	rp.FilterDescendantsInstances = { zombie } -- ignore zombie

	local result = workspace:Raycast(origin, dir, rp)
	if not result then
		return true
	end

	return result.Instance and result.Instance:IsDescendantOf(targetPart.Parent)
end

---------------------------------------------------------------------
-- TARGET ACQUISITION
---------------------------------------------------------------------
local function GetClosestChaseableTarget()
	local closest, shortest = nil, SearchDistance

	for _, model in pairs(workspace:GetChildren()) do
		local plr = Players:GetPlayerFromCharacter(model)
		if plr and model ~= zombie then
			local hum = model:FindFirstChildOfClass("Humanoid")
			local root = model:FindFirstChild("HumanoidRootPart")

			if hum and root and hum.Health > 0 then
				if not isTargetSafe(root) then
					local dist = (root.Position - hroot.Position).Magnitude
					if dist < shortest then
						shortest, closest = dist, root
					end
				end
			end
		end
	end

	return closest
end

---------------------------------------------------------------------
-- PATHFINDING (SafeZone & Danger treated as impossible)
---------------------------------------------------------------------
local function getPathWaypoints(targetPos)
	local path = PathfindingService:CreatePath({
		AgentRadius = 3,
		AgentHeight = 6,
		AgentCanJump = true,
		Costs = {
			["Danger"] = math.huge,
			["SafeZone"] = math.huge, -- requires PathfindingModifier Label="SafeZone"
		}
	})

	local ok = pcall(function()
		path:ComputeAsync(hroot.Position, targetPos)
	end)

	if ok and path.Status == Enum.PathStatus.Success then
		return path:GetWaypoints(), path
	end

	return nil, path
end

---------------------------------------------------------------------
-- SMOOTH MOVEMENT CONTROLLER (no MoveTo spam)
---------------------------------------------------------------------
local currentWaypoints = nil
local waypointIndex = 2
local currentPathObj = nil

local lastMoveToPos = nil
local repathCooldown = 0
local REPATH_INTERVAL = 0.6

local lastPosition = hroot.Position
local stuckTimer = 0
local STUCK_THRESHOLD = 2

local function clearPath()
	currentWaypoints = nil
	waypointIndex = 2
	currentPathObj = nil
	lastMoveToPos = nil
end

local function moveToPosition(pos)
	-- Prevent spamming the same target point (helps animation smoothness)
	if lastMoveToPos and (pos - lastMoveToPos).Magnitude < 1 then
		return
	end
	lastMoveToPos = pos
	human:MoveTo(pos)
end

local function followPathTo(destination)
	local waypoints, pathObj = getPathWaypoints(destination)
	if not waypoints or #waypoints < 2 then
		clearPath()
		moveToPosition(destination)
		return
	end

	currentWaypoints = waypoints
	waypointIndex = 2
	currentPathObj = pathObj

	-- If blocked later, clear so we repath next tick
	if currentPathObj then
		currentPathObj.Blocked:Connect(function(blockedIdx)
			if currentWaypoints and blockedIdx >= waypointIndex then
				clearPath()
			end
		end)
	end

	moveToPosition(currentWaypoints[waypointIndex].Position)
end

human.MoveToFinished:Connect(function(reached)
	if not currentWaypoints then return end

	if reached then
		waypointIndex += 1
		if waypointIndex <= #currentWaypoints then
			moveToPosition(currentWaypoints[waypointIndex].Position)
		else
			clearPath()
		end
	else
		-- Failed to reach target => clear so we can repath
		clearPath()
	end
end)

---------------------------------------------------------------------
-- DAMAGE SYSTEM ONLY (no scream/popup)
---------------------------------------------------------------------
local damagedb = false

local function AttemptAttack(targetCharacter)
	if damagedb or human.Health <= 0 then return end

	local enemyHum = targetCharacter:FindFirstChildOfClass("Humanoid")
	local enemyRoot = targetCharacter:FindFirstChild("HumanoidRootPart")

	if enemyHum and enemyHum.Health > 0 and enemyRoot and not isTargetSafe(enemyRoot) then
		damagedb = true
		Attacking.Value = true

		enemyHum:TakeDamage(ZombieDamage)

		task.delay(DamageWait, function()
			Attacking.Value = false
			damagedb = false
		end)
	end
end

-- Touch attack
for _, part in pairs(zombie:GetChildren()) do
	if part:IsA("BasePart") then
		part.Touched:Connect(function(hit)
			if hit.Parent and hit.Parent:IsA("Model") and hit.Parent ~= zombie then
				if Players:GetPlayerFromCharacter(hit.Parent) then
					AttemptAttack(hit.Parent)
				end
			end
		end)
	end
end

---------------------------------------------------------------------
-- MAIN AI LOOP
---------------------------------------------------------------------
task.spawn(function()
	while task.wait(0.1) do
		if not human or human.Health <= 0 then break end

		local currentPos = hroot.Position

		-- STUCK DETECTOR
		if human.MoveDirection.Magnitude > 0 then
			local distanceMoved = (currentPos - lastPosition).Magnitude
			if distanceMoved < 0.2 then
				stuckTimer += 0.1
			else
				stuckTimer = 0
			end
		else
			stuckTimer = 0
		end
		lastPosition = currentPos

		if stuckTimer >= STUCK_THRESHOLD then
			human.Jump = true
			clearPath()
			currentGoalPart = nil
			human:MoveTo(hroot.Position)
			stuckTimer = 0
			task.wait(0.2)
		end

		-- HARD SAFETY: do not allow zombie to remain inside SafeZone
		if isZombieInsideSafeZone() then
			clearPath()
			human:MoveTo(spawnPos)
			task.wait(0.2)
			continue
		end

		local target = GetClosestChaseableTarget()

		-- STATE SWITCHING
		if target then
			currentState = "Chasing"
		elseif currentState == "Chasing" then
			currentState = "Returning"
			clearPath()
		end

		-- EXECUTE STATES
		if currentState == "Chasing" and target then
			Chasing.Value = true
			Wandering.Value = false
			human.WalkSpeed = CHASE_SPEED

			local canSee = hasLineOfSightTo(target)
			repathCooldown -= 0.1

			if canSee then
				-- Direct chase only if line-of-sight is clear
				clearPath()
				moveToPosition(target.Position)
			else
				-- Pathfind if blocked, but don’t recompute every tick
				if (not currentWaypoints) or repathCooldown <= 0 then
					repathCooldown = REPATH_INTERVAL
					followPathTo(target.Position)
				end
			end

		elseif currentState == "Returning" then
			Chasing.Value = false
			Wandering.Value = true
			human.WalkSpeed = WANDER_SPEED

			if not currentGoalPart then
				currentGoalPart = pathParts[math.random(1, #pathParts)]
			end

			if currentGoalPart and (hroot.Position - currentGoalPart.Position).Magnitude < 5 then
				currentState = "Wandering"
				clearPath()
			else
				if currentGoalPart and not currentWaypoints then
					followPathTo(currentGoalPart.Position)
				end
			end

		elseif currentState == "Wandering" then
			Chasing.Value = false
			Wandering.Value = true
			human.WalkSpeed = WANDER_SPEED

			if not currentGoalPart or (hroot.Position - currentGoalPart.Position).Magnitude < 6 then
				local newPoint = pathParts[math.random(1, #pathParts)]
				if #pathParts > 1 then
					while newPoint == currentGoalPart do
						newPoint = pathParts[math.random(1, #pathParts)]
					end
				end
				currentGoalPart = newPoint
				clearPath()
			end

			if currentGoalPart and not currentWaypoints then
				followPathTo(currentGoalPart.Position)
			end
		end
	end
end)
