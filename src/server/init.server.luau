-- procedural block world, all Parts (no Roblox Terrain)
-- walk = chunks load, walk away = they unload. R = brand new world

local Players = game:GetService("Players")
local Lighting = game:GetService("Lighting")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- world sizes (chunk = 25 studs, block = 5 studs -> 5x5 blocks per chunk)
local CHUNK_STUDS = 25
local BLOCK_STUDS = 5
local BLOCKS_PER_CHUNK = CHUNK_STUDS / BLOCK_STUDS
local SEA_LEVEL = 6
local BEDROCK_Y = 0
local MAX_HEIGHT = 22
local RENDER_RADIUS = 4 -- how many chunks around you stay loaded
local UNLOAD_RADIUS = 6 -- farther than this and they get deleted
local CHUNKS_PER_TICK = 1 -- don't build everything at once, 1 chunk per step

local worldSeed = math.floor(os.clock() * 100000) % 1000000 + 1337 -- changes when you hit R

local worldRoot = Instance.new("Folder")
worldRoot.Name = "BlockWorld"
worldRoot.Parent = workspace

-- state tables
local loaded = {} -- chunks that already exist
local queued = {} -- chunks waiting to be built
local queueList = {}
local playerChunk = {} -- which chunk each player is in
local blockPool = {} -- recycled parts so we don't spam Instance.new
local regenerating = false
local regenCooldown = {}
local SAFE_SPAWN_X = 0
local SAFE_SPAWN_Z = 0

-- biomes: temp/moisture pick which one you get, tree = chance of a tree
local BIOMES = {
	Plains = { temp = { 0.35, 0.65 }, moist = { 0.35, 0.7 }, top = "Grass", sub = "Dirt", depth = 3, tree = 0.02 },
	Forest = { temp = { 0.4, 0.7 }, moist = { 0.55, 1 }, top = "Grass", sub = "Dirt", depth = 3, tree = 0.05 },
	Desert = { temp = { 0.65, 1 }, moist = { 0, 0.35 }, top = "Sand", sub = "Sand", depth = 4, tree = 0, cactus = 0.015 },
	Tundra = { temp = { 0, 0.35 }, moist = { 0.2, 0.8 }, top = "Snow", sub = "Dirt", depth = 2, tree = 0.008 },
	Mountains = { temp = { 0.3, 0.8 }, moist = { 0.2, 0.6 }, top = "Stone", sub = "Stone", depth = 2, tree = 0.005 },
	Swamp = { temp = { 0.45, 0.75 }, moist = { 0.7, 1 }, top = "Mud", sub = "Dirt", depth = 3, tree = 0.035 },
}

-- look of each block type
local BLOCKS = {
	Bedrock = { Material = Enum.Material.Slate, Color = Color3.fromRGB(35, 35, 40) },
	Stone = { Material = Enum.Material.Slate, Color = Color3.fromRGB(140, 140, 145) },
	Grass = { Material = Enum.Material.Grass, Color = Color3.fromRGB(106, 154, 67) },
	Dirt = { Material = Enum.Material.Ground, Color = Color3.fromRGB(120, 86, 58) },
	Sand = { Material = Enum.Material.Sand, Color = Color3.fromRGB(220, 205, 140) },
	Snow = { Material = Enum.Material.Snow, Color = Color3.fromRGB(240, 245, 255) },
	Mud = { Material = Enum.Material.Mud, Color = Color3.fromRGB(70, 85, 60) },
	Wood = { Material = Enum.Material.WoodPlanks, Color = Color3.fromRGB(150, 110, 70) },
	Leaves = { Material = Enum.Material.Grass, Color = Color3.fromRGB(70, 160, 70) },
	Water = { Material = Enum.Material.Glass, Color = Color3.fromRGB(40, 120, 200), Transparency = 0.35 },
	OreIron = { Material = Enum.Material.Metal, Color = Color3.fromRGB(180, 150, 130) },
	OreGold = { Material = Enum.Material.Neon, Color = Color3.fromRGB(255, 210, 60) },
	Cactus = { Material = Enum.Material.Sand, Color = Color3.fromRGB(90, 170, 80) },
}

-- chunk helpers (id like "2:-1")
local function chunkKey(cx, cz)
	return cx .. ":" .. cz
end

local function parseKey(key)
	local a, b = string.match(key, "([^:]+):([^:]+)")
	return tonumber(a), tonumber(b)
end

local function studToChunk(sx, sz)
	return math.floor(sx / CHUNK_STUDS), math.floor(sz / CHUNK_STUDS)
end

local function chunkOrigin(cx, cz)
	return cx * CHUNK_STUDS, cz * CHUNK_STUDS
end

-- noise: seed means same coord always gives same result until you change worldSeed
local function noise3(x, y, z, scale, seedOff)
	return math.noise(
		(x + worldSeed) * scale + seedOff,
		(y + worldSeed * 2) * scale,
		(z + worldSeed * 3) * scale + seedOff
	)
end

-- fbm = stacked noise layers (terrain looks less flat than one pass)
local function fbm2(x, z, oct, persist, lac, scale)
	local sum, amp, freq, norm = 0, 1, 1, 0
	for _ = 1, oct do
		sum += noise3(x * freq, 0, z * freq, scale, 0) * amp
		norm += amp
		amp *= persist
		freq *= lac
	end
	return sum / norm
end

local function fbm3(x, y, z, oct, persist, lac, scale)
	local sum, amp, freq, norm = 0, 1, 1, 0
	for _ = 1, oct do
		sum += noise3(x * freq, y * freq, z * freq, scale, 500) * amp
		norm += amp
		freq *= lac
	end
	return sum / norm
end

local function clamp(v, a, b)
	return math.max(a, math.min(b, v))
end

-- fixed random-ish number per coord (trees and stuff)
local function hash2(x, z)
	return (x * 73856093 + z * 19349663 + worldSeed) % 10000 / 10000
end

local function pickBiome(bx, bz)
	local temp = fbm2(bx, bz, 4, 0.52, 2.05, 0.04) * 0.5 + 0.5
	local moist = fbm2(bx + 80, bz - 40, 4, 0.52, 2.05, 0.045) * 0.5 + 0.5
	local mountain = fbm2(bx, bz, 3, 0.5, 2, 0.12)
	if mountain > 0.42 then
		return BIOMES.Mountains, mountain
	end
	for _, biome in pairs(BIOMES) do
		if biome ~= BIOMES.Mountains then
			if temp >= biome.temp[1] and temp <= biome.temp[2] and moist >= biome.moist[1] and moist <= biome.moist[2] then
				return biome, mountain
			end
		end
	end
	return BIOMES.Plains, mountain
end

local function sampleHeight(bx, bz, biome, mountain)
	local cont = fbm2(bx, bz, 5, 0.5, 2, 0.018)
	local hill = fbm2(bx, bz, 4, 0.48, 2.1, 0.07)
	local peak = fbm2(bx, bz, 3, 0.55, 2.2, 0.16)
	local h = SEA_LEVEL + cont * 6 + hill * 5
	if biome == BIOMES.Mountains then
		h += (mountain - 0.35) * 14 + peak * 6
	elseif biome == BIOMES.Desert then
		h += hill * 2
	elseif biome == BIOMES.Swamp then
		h -= 1
	end
	return clamp(math.floor(h), BEDROCK_Y + 3, MAX_HEIGHT)
end

local function isCave(bx, y, bz)
	if y < 3 or y > MAX_HEIGHT - 3 then
		return false
	end
	return fbm3(bx, y, bz, 3, 0.5, 2, 0.22) > 0.36
end

-- which block goes at this Y in the column
local function blockAtColumn(bx, bz, y, surfaceY, biome)
	if y == BEDROCK_Y then
		return "Bedrock"
	end
	if isCave(bx, y, bz) then
		return nil
	end
	local depth = surfaceY - y
	if depth <= 0 then
		if surfaceY > SEA_LEVEL + 10 and biome ~= BIOMES.Desert then
			return "Snow"
		end
		if surfaceY >= SEA_LEVEL - 1 and surfaceY <= SEA_LEVEL + 1 and fbm2(bx, bz, 2, 0.5, 2, 0.25) > -0.05 then
			return "Sand"
		end
		return biome.top
	end
	if depth <= biome.depth then
		return biome.sub
	end
	if y < 10 and fbm3(bx * 3, y * 3, bz * 3, 2, 0.5, 2, 0.35) > 0.55 then
		return y < 6 and "OreGold" or "OreIron"
	end
	return "Stone"
end

-- part pool: when a chunk dies we stash the parts and reuse them
local function acquirePart()
	local p = table.remove(blockPool)
	if p then
		p.Parent = nil
		p.Transparency = 0
		p.CanCollide = true
		return p
	end
	local part = Instance.new("Part")
	part.Anchored = true
	part.TopSurface = Enum.SurfaceType.Studs
	part.BottomSurface = Enum.SurfaceType.Studs
	part.CastShadow = true
	return part
end

local function releasePart(part)
	part.Parent = nil
	table.insert(blockPool, part)
end

local function applyBlockStyle(part, blockId)
	local def = BLOCKS[blockId]
	part.Material = def.Material
	part.Color = def.Color
	part.Transparency = def.Transparency or 0
	part.CanCollide = blockId ~= "Water"
	part.Name = blockId
end

-- same block type in a row = one tall part (less lag)
local function pushRun(folder, bx, bz, y0, y1, blockId, ox, oz)
	if y0 > y1 then
		return
	end
	local count = y1 - y0 + 1
	local part = acquirePart()
	applyBlockStyle(part, blockId)
	local sizeY = count * BLOCK_STUDS
	part.Size = Vector3.new(BLOCK_STUDS, sizeY, BLOCK_STUDS)
	local centerY = (y0 + y1) * 0.5 * BLOCK_STUDS + BLOCK_STUDS * 0.5
	part.CFrame = CFrame.new(ox + bx * BLOCK_STUDS + BLOCK_STUDS * 0.5, centerY, oz + bz * BLOCK_STUDS + BLOCK_STUDS * 0.5)
	part.Parent = folder
end

local function fillWater(folder, bx, bz, fromY, ox, oz)
	for y = fromY, SEA_LEVEL do
		if not isCave(bx, y, bz) then
			local part = acquirePart()
			applyBlockStyle(part, "Water")
			part.Size = Vector3.new(BLOCK_STUDS, BLOCK_STUDS, BLOCK_STUDS)
			part.CFrame = CFrame.new(ox + bx * BLOCK_STUDS + BLOCK_STUDS * 0.5, y * BLOCK_STUDS + BLOCK_STUDS * 0.5, oz + bz * BLOCK_STUDS + BLOCK_STUDS * 0.5)
			part.Parent = folder
		end
	end
end

local function placeTree(folder, bx, bz, surfaceY, ox, oz)
	local trunk = 3 + (bx % 2)
	for i = 0, trunk - 1 do
		local part = acquirePart()
		applyBlockStyle(part, "Wood")
		part.Size = Vector3.new(BLOCK_STUDS, BLOCK_STUDS, BLOCK_STUDS)
		part.CFrame = CFrame.new(ox + bx * BLOCK_STUDS + BLOCK_STUDS * 0.5, (surfaceY + 1 + i) * BLOCK_STUDS + BLOCK_STUDS * 0.5, oz + bz * BLOCK_STUDS + BLOCK_STUDS * 0.5)
		part.Parent = folder
	end
	for dx = -1, 1 do
		for dz = -1, 1 do
			for dy = 0, 1 do
				if math.abs(dx) + math.abs(dz) + dy < 3 then
					local lx = bx + dx
					local lz = bz + dz
					if lx >= 0 and lx < BLOCKS_PER_CHUNK and lz >= 0 and lz < BLOCKS_PER_CHUNK then
						local part = acquirePart()
						applyBlockStyle(part, "Leaves")
						part.Size = Vector3.new(BLOCK_STUDS, BLOCK_STUDS, BLOCK_STUDS)
						part.CFrame = CFrame.new(ox + lx * BLOCK_STUDS + BLOCK_STUDS * 0.5, (surfaceY + trunk + dy) * BLOCK_STUDS + BLOCK_STUDS * 0.5, oz + lz * BLOCK_STUDS + BLOCK_STUDS * 0.5)
						part.Parent = folder
					end
				end
			end
		end
	end
end

local function placeCactus(folder, bx, bz, surfaceY, ox, oz)
	local h = 2 + (bz % 2)
	for i = 0, h - 1 do
		local part = acquirePart()
		applyBlockStyle(part, "Cactus")
		part.Size = Vector3.new(BLOCK_STUDS, BLOCK_STUDS, BLOCK_STUDS)
		part.CFrame = CFrame.new(ox + bx * BLOCK_STUDS + BLOCK_STUDS * 0.5, (surfaceY + 1 + i) * BLOCK_STUDS + BLOCK_STUDS * 0.5, oz + bz * BLOCK_STUDS + BLOCK_STUDS * 0.5)
		part.Parent = folder
	end
end

-- full column inside the chunk
local function buildColumn(folder, gx, gz, lx, lz, ox, oz, biome, mountain)
	local surfaceY = sampleHeight(gx, gz, biome, mountain)
	local runId, runStart
	for y = BEDROCK_Y, surfaceY do
		local id = blockAtColumn(gx, gz, y, surfaceY, biome)
		if id then
			if id ~= runId then
				if runId then
					pushRun(folder, lx, lz, runStart, y - 1, runId, ox, oz)
				end
				runId = id
				runStart = y
			end
		elseif runId then
			pushRun(folder, lx, lz, runStart, y - 1, runId, ox, oz)
			runId = nil
		end
	end
	if runId then
		pushRun(folder, lx, lz, runStart, surfaceY, runId, ox, oz)
	end
	if surfaceY < SEA_LEVEL then
		fillWater(folder, lx, lz, surfaceY + 1, ox, oz)
	end
	if surfaceY > SEA_LEVEL and biome.tree > 0 and hash2(gx, gz) < biome.tree then
		placeTree(folder, lx, lz, surfaceY, ox, oz)
	elseif biome.cactus and hash2(gx + 3, gz + 7) < biome.cactus then
		placeCactus(folder, lx, lz, surfaceY, ox, oz)
	end
end

-- builds one whole chunk (folder full of parts)
local function generateChunk(cx, cz)
	local key = chunkKey(cx, cz)
	if loaded[key] then
		return
	end
	local ox, oz = chunkOrigin(cx, cz)
	local folder = Instance.new("Folder")
	folder.Name = "Chunk_" .. key
	folder.Parent = worldRoot
	for lx = 0, BLOCKS_PER_CHUNK - 1 do
		for lz = 0, BLOCKS_PER_CHUNK - 1 do
			local gx = cx * BLOCKS_PER_CHUNK + lx
			local gz = cz * BLOCKS_PER_CHUNK + lz
			local biome, mountain = pickBiome(gx, gz)
			buildColumn(folder, gx, gz, lx, lz, ox, oz, biome, mountain)
		end
	end
	loaded[key] = folder
end

local function destroyChunk(cx, cz)
	local key = chunkKey(cx, cz)
	local folder = loaded[key]
	if not folder then
		return
	end
	for _, child in folder:GetChildren() do
		releasePart(child)
	end
	folder:Destroy()
	loaded[key] = nil
end

local function destroyAllChunks()
	local keys = {}
	for key in pairs(loaded) do
		table.insert(keys, key)
	end
	for _, key in ipairs(keys) do
		local cx, cz = parseKey(key)
		destroyChunk(cx, cz)
	end
end

local function clearGenerationQueue()
	table.clear(queued)
	table.clear(queueList)
end

local function enqueue(cx, cz, priority)
	local key = chunkKey(cx, cz)
	if loaded[key] or queued[key] then
		if queued[key] then
			queued[key].priority = math.max(queued[key].priority, priority)
		end
		return
	end
	queued[key] = { cx = cx, cz = cz, priority = priority }
	table.insert(queueList, key)
end

local function sortQueue()
	table.sort(queueList, function(a, b)
		return (queued[a].priority or 0) > (queued[b].priority or 0)
	end)
end

local function processQueue()
	local n = 0
	while n < CHUNKS_PER_TICK and #queueList > 0 do
		sortQueue()
		local key = table.remove(queueList, 1)
		local job = queued[key]
		queued[key] = nil
		if job and not loaded[key] then
			generateChunk(job.cx, job.cz)
			n += 1
		end
	end
end

-- which chunks we need around cx,cz
local function desiredSet(cx, cz)
	local set = {}
	for dx = -RENDER_RADIUS, RENDER_RADIUS do
		for dz = -RENDER_RADIUS, RENDER_RADIUS do
			if dx * dx + dz * dz <= RENDER_RADIUS * RENDER_RADIUS then
				local nx, nz = cx + dx, cz + dz
				set[chunkKey(nx, nz)] = { nx, nz, math.sqrt(dx * dx + dz * dz) }
			end
		end
	end
	return set
end

local function gatherAllNeeded()
	local union = {}
	for _, info in pairs(playerChunk) do
		for key, data in pairs(desiredSet(info.cx, info.cz)) do
			local prev = union[key]
			if not prev or data[3] < prev[3] then
				union[key] = data
			end
		end
	end
	return union
end

local function minChunkDistToPlayers(cx, cz)
	local best = math.huge
	for _, info in pairs(playerChunk) do
		best = math.min(best, math.max(math.abs(cx - info.cx), math.abs(cz - info.cz)))
	end
	return best
end

-- figure out what to load and what to dump
local function refreshWorld()
	local needed = gatherAllNeeded()
	for key, data in pairs(needed) do
		enqueue(data[1], data[2], 120 - data[3] * 15)
	end
	for key, _ in pairs(loaded) do
		if not needed[key] then
			local lx, lz = parseKey(key)
			if minChunkDistToPlayers(lx, lz) > UNLOAD_RADIUS then
				destroyChunk(lx, lz)
			end
		end
	end
	processQueue()
end

-- fired when you walk into a different chunk
local function onPlayerEnteredChunk(plr, cx, cz)
	playerChunk[plr] = { cx = cx, cz = cz }
	refreshWorld()
end

-- the 9 spawn chunks (0,0 and neighbors)
local function bootstrapSpawn()
	generateChunk(0, 0)
	for dx = -1, 1 do
		for dz = -1, 1 do
			if not (dx == 0 and dz == 0) then
				generateChunk(dx, dz)
			end
		end
	end
end

local function surfaceHeightAtStuds(sx, sz)
	local bx = math.floor(sx / BLOCK_STUDS)
	local bz = math.floor(sz / BLOCK_STUDS)
	local biome, mountain = pickBiome(bx, bz)
	return sampleHeight(bx, bz, biome, mountain) * BLOCK_STUDS + BLOCK_STUDS * 2
end

local function teleportOntoGround(plr)
	local char = plr.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if hrp then
		local y = surfaceHeightAtStuds(SAFE_SPAWN_X, SAFE_SPAWN_Z)
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.AssemblyAngularVelocity = Vector3.zero
		hrp.CFrame = CFrame.new(SAFE_SPAWN_X, y, SAFE_SPAWN_Z)
		if hum then
			hum:ChangeState(Enum.HumanoidStateType.Landed)
		end
	end
end

-- on regen: anchor you above ground briefly so you don't fall through
local function placePlayerSafe(plr)
	local char = plr.Character
	if not char then
		return
	end
	local hrp = char:FindFirstChild("HumanoidRootPart")
	local hum = char:FindFirstChildOfClass("Humanoid")
	if not hrp or not hum then
		return
	end
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero
	hrp.Anchored = true
	if hum then
		hum.Sit = false
		hum.PlatformStand = false
	end
	local y = surfaceHeightAtStuds(SAFE_SPAWN_X, SAFE_SPAWN_Z)
	hrp.CFrame = CFrame.new(SAFE_SPAWN_X, y, SAFE_SPAWN_Z)
	task.defer(function()
		if hrp.Parent then
			hrp.Anchored = false
			hum:ChangeState(Enum.HumanoidStateType.Landed)
		end
	end)
end

-- R from client: wipe everything, new seed, safe respawn
local function regenWorld(plr)
	if regenerating then
		return
	end
	local last = regenCooldown[plr]
	if last and tick() - last < 2.5 then
		return
	end
	regenCooldown[plr] = tick()
	regenerating = true
	clearGenerationQueue()
	destroyAllChunks()
	worldSeed = math.floor(tick() * 50000) % 1000000 + math.random(1, 999999)
	for _, other in Players:GetPlayers() do
		placePlayerSafe(other)
	end
	task.wait(0.05)
	bootstrapSpawn()
	for _, other in Players:GetPlayers() do
		playerChunk[other] = { cx = 0, cz = 0 }
		placePlayerSafe(other)
	end
	refreshWorld()
	regenerating = false
end

local function watchPlayer(plr)
	plr.CharacterAdded:Connect(function()
		task.wait(0.2)
		if not regenerating then
			teleportOntoGround(plr)
		end
	end)
end

local function setup()
	local base = workspace:FindFirstChild("Baseplate")
	if base then
		base:Destroy()
	end
	Lighting.ClockTime = 14
	Lighting.Brightness = 2
	Lighting.GlobalShadows = true
	Lighting.FogEnd = 500
	Lighting.FogStart = 80
end

-- client fires this on R (server can't read keyboard)
local regenEvent = Instance.new("RemoteEvent")
regenEvent.Name = "BlockWorldRegen"
regenEvent.Parent = ReplicatedStorage

regenEvent.OnServerEvent:Connect(function(plr)
	regenWorld(plr)
end)

Players.PlayerAdded:Connect(function(plr)
	watchPlayer(plr)
end)

for _, plr in Players:GetPlayers() do
	watchPlayer(plr)
end

setup()
bootstrapSpawn()

-- loop: only reacts when you change chunk (not every frame)
task.spawn(function()
	while true do
		if not regenerating then
			for _, plr in Players:GetPlayers() do
				local char = plr.Character
				local hrp = char and char:FindFirstChild("HumanoidRootPart")
				if hrp then
					local cx, cz = studToChunk(hrp.Position.X, hrp.Position.Z)
					local prev = playerChunk[plr]
					if not prev or prev.cx ~= cx or prev.cz ~= cz then
						onPlayerEnteredChunk(plr, cx, cz)
					end
				end
			end
			if #queueList > 0 then
				processQueue()
			end
		end
		task.wait(0.15)
	end
end)

-- players already in game when the script started
for _, plr in Players:GetPlayers() do
	if plr.Character then
		teleportOntoGround(plr)
	end
	local hrp = plr.Character and plr.Character:FindFirstChild("HumanoidRootPart")
	if hrp then
		local cx, cz = studToChunk(hrp.Position.X, hrp.Position.Z)
		onPlayerEnteredChunk(plr, cx, cz)
	end
end
