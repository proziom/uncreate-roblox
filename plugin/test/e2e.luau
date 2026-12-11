--[[
	End-to-end test: several mock Studio places run the real plugin modules
	(src/*.luau) against a real uncreate-server and must converge.
	Run via test/run_e2e.sh (it builds and starts the server).

	[ @Claude | 23.10.2026 ]
	edited [ @Claude | 23.10.2026 ]
]]

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local task = require("@lune/task")
local net = require("@lune/net")
local serde = require("@lune/serde")
local mock = require("./rbxmock")

local URL = process.env.UNCREATE_URL or "127.0.0.1:7878"
local KEY = process.env.UNCREATE_KEY or "test"
local SRC = process.env.UNCREATE_SRC or "../src/"

local Instance, Vector3, Color3, CFrame = mock.Instance, mock.Vector3, mock.Color3, mock.CFrame

-- Loads the plugin's modules into a sandbox whose `game` is this place.
local function loadSession(game)
	local loaded = {}
	local env
	local parent = setmetatable({}, {
		__index = function(_, name)
			return { __module = name }
		end,
	})
	local function req(token)
		local name = token.__module
		if loaded[name] == nil then
			local fn = luau.load(fs.readFile(SRC .. name .. ".luau"), {
				debugName = game.Name .. "/" .. name,
				environment = env,
			})
			loaded[name] = { value = fn() }
		end
		return loaded[name].value
	end
	env = {
		game = game,
		script = { Parent = parent },
		require = req,
		typeof = mock.typeof,
		task = task,
		Instance = Instance,
		Vector3 = Vector3,
		CFrame = CFrame,
		Color3 = Color3,
		UDim2 = mock.UDim2,
		TweenInfo = mock.TweenInfo,
		Vector2 = mock.Vector2,
		Region3 = mock.Region3,
		Enum = mock.Enum,
	}
	return req({ __module = "Session" })
end

local failures = 0
local function check(cond, what)
	if cond then
		print("  ok   " .. what)
	else
		failures += 1
		print("  FAIL " .. what)
	end
end

local function waitUntil(cond, timeout)
	local deadline = os.clock() + (timeout or 10)
	while os.clock() < deadline do
		if cond() then
			return true
		end
		task.wait(0.05)
	end
	return cond()
end

local function serverRev()
	local r = net.request({ url = "http://" .. URL .. "/status", headers = { ["X-Key"] = KEY } })
	return serde.decode("json", r.body).rev
end

local ROOTS = { "Workspace", "Lighting", "ReplicatedStorage", "ServerScriptService", "StarterPlayer" }
local TERRAIN_BOUNDS = "0,0,0,128,64,128" -- exactly one 32×16×32 voxel chunk

-- Canonical text of everything sync should make identical, ids included.
local function dump(game)
	local lines = {}
	local function fmt(v)
		local t = mock.typeof(v)
		if t == "Vector3" or t == "Color3" then
			return t .. "(" .. (v.X or v.R) .. "," .. (v.Y or v.G) .. "," .. (v.Z or v.B) .. ")"
		elseif t == "CFrame" then
			return "CF(" .. table.concat({ v:GetComponents() }, ",") .. ")"
		elseif t == "Instance" then
			return "->" .. tostring(v:GetAttribute("UncreateId") or v.Name)
		end
		return tostring(v)
	end
	local function walk(node, path)
		local children = node:GetChildren()
		table.sort(children, function(a, b)
			return tostring(a:GetAttribute("UncreateId") or a.Name) < tostring(b:GetAttribute("UncreateId") or b.Name)
		end)
		for _, c in children do
			if c.Archivable and c.ClassName ~= "Terrain" and c.ClassName ~= "Camera" then
				local p = path .. "/" .. c.Name
				local props = {}
				for k, v in c._props do
					table.insert(props, k .. "=" .. fmt(v))
				end
				table.sort(props)
				local attrs = {}
				for k, v in c._attrs do
					table.insert(attrs, k .. "=" .. fmt(v))
				end
				table.sort(attrs)
				table.insert(
					lines,
					p
						.. " ["
						.. c.ClassName
						.. "] "
						.. table.concat(props, " ")
						.. " | "
						.. table.concat(attrs, " ")
						.. " | tags="
						.. table.concat(c:GetTags(), ",")
				)
				walk(c, p)
			end
		end
	end
	for _, r in ROOTS do
		local s = game:GetService(r)
		table.insert(lines, "#" .. r .. " ClockTime=" .. tostring(rawget(s._props, "ClockTime")))
		walk(s, r)
	end
	return table.concat(lines, "\n")
end

local function diff(a, b)
	local la, lb = string.split(a, "\n"), string.split(b, "\n")
	for i = 1, math.max(#la, #lb) do
		if la[i] ~= lb[i] then
			return ("line %d:\n    A: %s\n    B: %s"):format(i, tostring(la[i]), tostring(lb[i]))
		end
	end
	return "(equal)"
end

local function connect(game, name)
	local Session = loadSession(game)
	local state = { status = "Idle", logs = {} }
	local session = Session.new(URL, KEY, name, {
		OnStatus = function(status, text)
			state.status = status
			state.text = text
			if status == "Error" then
				print(("    [%s] ERROR %s"):format(name, text))
			end
		end,
		OnLog = function(text)
			table.insert(state.logs, text)
			print(("    [%s] %s"):format(name, text))
		end,
		OnPeers = function(peers)
			state.peers = peers
		end,
		Confirm = function()
			return true
		end,
	}, TERRAIN_BOUNDS)
	session:Start()
	state.session = session
	return state
end

local function converge(a, b, what, timeout)
	local ok = waitUntil(function()
		return dump(a) == dump(b)
	end, timeout or 8)
	check(ok, what)
	if not ok then
		print("    " .. diff(dump(a), dump(b)))
	end
	return ok
end

local function main()
-------------------------------------------------------------------------------
print("1. host uploads a place")
local gameA = mock.newGame("A")
do
	local ws = gameA:GetService("Workspace")
	ws.Terrain:SetCell(0, 0, 0, mock.Enum.Material.Grass, 1, 0)
	local map = Instance.new("Model", ws)
	map.Name = "Map"
	for i = 1, 30 do
		local p = Instance.new("Part", map)
		p.Name = "P" .. i
		p.CFrame = CFrame.new(i, 0, 0)
	end
	local weld = Instance.new("ObjectValue", gameA:GetService("ReplicatedStorage"))
	weld.Name = "PointsAtP1"
	weld.Value = map.P1 -- crosses roots: must survive via manifest.refs
	map.P2:AddTag("Spawn") -- travels inside the snapshot
	local s = Instance.new("Script", gameA:GetService("ServerScriptService"))
	s.Name = "Main"
	s.Source = "print('hello')"
	local sps = gameA:GetService("StarterPlayer").StarterPlayerScripts
	local ls = Instance.new("LocalScript", sps)
	ls.Name = "Client"
	ls.Source = "-- client"
	gameA:GetService("Lighting").ClockTime = 6
	local hidden = Instance.new("Part", ws)
	hidden.Name = "NotArchivable"
	hidden.Archivable = false
end
local A = connect(gameA, "Alice")
check(waitUntil(function()
	return A.status == "Live"
end, 15), "A is live as host")

-------------------------------------------------------------------------------
print("2. joiner replaces its place with the project")
local gameB = mock.newGame("B")
Instance.new("Part", gameB:GetService("Workspace")).Name = "Baseplate"
gameB:GetService("Workspace").Terrain:SetCell(2, 0, 0, mock.Enum.Material.Air, 0, 1) -- pre-existing local water
local B = connect(gameB, "Bob")
check(waitUntil(function()
	return B.status == "Live"
end, 15), "B is live")
converge(gameA, gameB, "B matches A after join")
check(gameB:GetService("Workspace"):FindFirstChild("Baseplate") == nil, "B's own content was replaced")
check(gameB:GetService("ReplicatedStorage").PointsAtP1.Value == gameB:GetService("Workspace").Map.P1, "cross-root reference restored")
check(gameB:GetService("Lighting").ClockTime == 6, "service property synced")
local terrainB = gameB:GetService("Workspace").Terrain
local materialB, solidB, liquidB = terrainB:GetCell(0, 0, 0)
check(materialB == mock.Enum.Material.Grass and solidB == 1 and liquidB == 0, "Terrain snapshot restores voxel channels")
local waterMaterial, waterSolid, waterLiquid = terrainB:GetCell(2, 0, 0)
check(waterMaterial == mock.Enum.Material.Air and waterSolid == 0 and waterLiquid == 0,
	"snapshot clearing removes pre-existing liquid voxels too")

print("2c. Terrain updates are manual and converge")
terrainB:SetCell(1, 0, 0, mock.Enum.Material.Sand, 0.625, 0.25)
task.wait(0.4)
local beforeUpdateMaterial = gameA:GetService("Workspace").Terrain:GetCell(1, 0, 0)
check(beforeUpdateMaterial == mock.Enum.Material.Air, "Terrain is not polled in the background")
check(B.session:UpdateTerrain(), "Update Terrain starts a manual scan")
check(waitUntil(function()
	local material, solid, liquid = gameA:GetService("Workspace").Terrain:GetCell(1, 0, 0)
	return material == mock.Enum.Material.Sand and solid == 0.625 and liquid == 0.25
end, 10), "manual Terrain update reaches A")
terrainB:SetCell(1, 0, 0, mock.Enum.Material.Air, 0, 0)
task.wait(0.4)
local beforeDeleteUpdate = gameA:GetService("Workspace").Terrain:GetCell(1, 0, 0)
check(beforeDeleteUpdate == mock.Enum.Material.Sand, "Terrain deletion waits for manual update")
check(B.session:UpdateTerrain(), "second manual Terrain scan starts")
check(waitUntil(function()
	local material, solid, liquid = gameA:GetService("Workspace").Terrain:GetCell(1, 0, 0)
	return material == mock.Enum.Material.Air and solid == 0 and liquid == 0
end, 10), "manual Terrain deletion reaches A")

print("2b. flying heads: B sees where A's camera is")
gameA:GetService("Workspace").CurrentCamera.CFrame = CFrame.lookAt(Vector3.new(50, 20, -30), Vector3.new(0, 0, 0))
local function headOf(game, name)
	local folder = game:GetService("CoreGui"):FindFirstChild("UncreatePresence")
	local group = folder and folder:FindFirstChild(name)
	return group and group:FindFirstChild("Head")
end
check(waitUntil(function()
	local head = headOf(gameB, "Alice")
	return head ~= nil and (head.CFrame.Position - Vector3.new(50, 20, -30)).Magnitude < 0.05
end, 6), "B shows Alice's head at her camera (after gliding there)")
check(waitUntil(function()
	return headOf(gameA, "Bob") ~= nil
end, 6), "A shows Bob's head")
check(headOf(gameA, "Alice") == nil, "nobody sees their own head")
check(gameB:GetService("Workspace"):FindFirstChild("UncreatePresence") == nil, "heads are not part of the place")
do
	local gameE = mock.newGame("E")
	local E = connect(gameE, "Eve")
	check(waitUntil(function()
		return headOf(gameA, "Eve") ~= nil
	end, 15), "A shows Eve's head")
	E.session:Stop()
	check(waitUntil(function()
		return headOf(gameA, "Eve") == nil
	end, 4), "Eve's head disappears as soon as she disconnects")
	local reconnected = connect(gameE, "Eve")
	check(waitUntil(function()
		return reconnected.status == "Live" and headOf(gameA, "Eve") ~= nil
	end, 15), "Eve reconnects")
	task.wait(2)
	check(headOf(gameE, "Eve") == nil, "after reconnecting, Eve does not see a ghost of herself")
	reconnected.session:Stop()
end

-------------------------------------------------------------------------------
print("3. property, name, attribute, source edits")
local mapA = gameA:GetService("Workspace").Map
mapA.P1.CFrame = CFrame.new(100, 5, 0)
mapA.P2.Color = Color3.new(1, 0, 0)
mapA.P3.Name = "Renamed"
mapA.P4:SetAttribute("Health", 50)
gameA:GetService("ServerScriptService").Main.Source = "print('edited by A')"
converge(gameA, gameB, "edits reach B")

local mapB = gameB:GetService("Workspace").Map
mapB.P5.Anchored = true
mapB.P4:SetAttribute("Health", nil)
gameB:GetService("Lighting").ClockTime = 20
converge(gameA, gameB, "edits from B reach A")

-------------------------------------------------------------------------------
print("3c. open scripts share concurrent text edits")
local scriptA = gameA:GetService("ServerScriptService").Main
local scriptB = gameB:GetService("ServerScriptService").Main
local docA = mock.openScriptDocument(gameA, scriptA)
local docB = mock.openScriptDocument(gameB, scriptB)
task.wait(0.2)
check(docA:GetText() == docB:GetText(), "both open documents start from the same CRDT state")
local textRev = serverRev()
mock.editScriptDocument(docA, "abc")
check(waitUntil(function()
	return docA:GetText() == "abc" and docB:GetText() == "abc"
end, 10), "whole-document replacement syncs through the text CRDT")
-- Two inserts at the same anchor happen before either poll can deliver the
-- other's operation; both characters must survive in the deterministic order.
mock.editScriptDocument(docA, "aXbc", {
	{ range = { start = { line = 1, character = 2 }, ["end"] = { line = 1, character = 2 } }, text = "X" },
})
mock.editScriptDocument(docB, "aYbc", {
	{ range = { start = { line = 1, character = 2 }, ["end"] = { line = 1, character = 2 } }, text = "Y" },
})
check(waitUntil(function()
	return docA:GetText() == docB:GetText() and string.find(docA:GetText(), "X", 1, true) ~= nil
		and string.find(docA:GetText(), "Y", 1, true) ~= nil
end, 12), "concurrent same-position script inserts converge without losing either edit")
mock.editScriptDocument(docA, "print('Привет 🙂')")
check(waitUntil(function()
	return docA:GetText() == "print('Привет 🙂')" and docB:GetText() == docA:GetText()
end, 10), "UTF-8 text replacements preserve multibyte codepoint boundaries")
check(serverRev() > textRev, "script text edits are logged in the shared operation log")
mock.closeScriptDocument(docB)
mock.closeScriptDocument(docA)
if process.env.UNCREATE_STOP_AFTER_TEXT == "1" then
	A.session:Stop()
	B.session:Stop()
	return -- fast focused run for text/terrain/protocol debugging
end

-------------------------------------------------------------------------------
print("3b. tags")
check(mapB.P2:HasTag("Spawn"), "tags arrive with the snapshot")
mapA.P1:AddTag("Lava") -- a tag new to the whole place: the TagAdded path
mapA.P2:AddTag("Lava") -- an existing tag on another part
converge(gameA, gameB, "tags added on A reach B")
mapB.P2:RemoveTag("Spawn")
mapB.P14:AddTag("Coin")
converge(gameA, gameB, "tag removed / added on B reach A")
check(not mapA.P2:HasTag("Spawn") and mapA.P14:HasTag("Coin"), "A has B's tag edits")
local tagged = Instance.new("Part")
tagged.Name = "TaggedNew"
tagged:AddTag("Lava")
tagged.Parent = gameB:GetService("Workspace")
converge(gameA, gameB, "a new tagged part arrives tagged")

-------------------------------------------------------------------------------
print("4. create, duplicate, move, delete")
local folder = Instance.new("Folder")
folder.Name = "NewStuff"
for i = 1, 3 do
	local p = Instance.new("Part", folder)
	p.Name = "N" .. i
end
folder.Parent = gameB:GetService("Workspace")
converge(gameA, gameB, "new subtree from B reaches A")
local copy = mapA.P6:Clone() -- carries P6's UncreateId
copy.Name = "P6copy"
copy.Parent = mapA
converge(gameA, gameB, "duplicate gets its own id")
check(copy:GetAttribute("UncreateId") ~= mapA.P6:GetAttribute("UncreateId"), "copy was re-stamped")
mapA.P7.Parent = gameA:GetService("ReplicatedStorage")
converge(gameA, gameB, "move across roots")
mapB.P8:Destroy()
gameB:GetService("Workspace").NewStuff.N1:Destroy()
converge(gameA, gameB, "deletes from B reach A")

-------------------------------------------------------------------------------
print("5. cut & paste (delete + copy with same id in one flush)")
local p9 = mapA.P9
local pasted = p9:Clone()
p9.Parent = nil
pasted.Parent = gameA:GetService("Workspace")
converge(gameA, gameB, "cut/paste converges")

-------------------------------------------------------------------------------
print("6. concurrent writes to one property converge")
for round = 1, 5 do
	mapA.P10.CFrame = CFrame.new(round, 1, 1)
	mapB.P10.CFrame = CFrame.new(round, 2, 2)
	task.wait(0.03 * round)
end
converge(gameA, gameB, "same-key race settles to one value", 10)
mapA.P11.Transparency = 0.5
mapB.P11.Name = "BothTouched"
converge(gameA, gameB, "different keys on one instance both survive")
check(mapA.BothTouched and mapA.BothTouched.Transparency == 0.5, "both edits kept")

-------------------------------------------------------------------------------
print("7. bursts coalesce (dragging)")
local before = 0
for i = 1, 200 do
	mapA.P12.CFrame = CFrame.new(i, i, i)
	if i % 20 == 0 then
		task.wait()
	end
end
converge(gameA, gameB, "drag burst arrives as final value")
local _ = before

-------------------------------------------------------------------------------
print("7b. no echo loops: an idle project produces no traffic")
task.wait(0.5)
local revIdle = serverRev()
task.wait(1.5)
check(serverRev() == revIdle, ("rev stable while idle (%d)"):format(revIdle))

-------------------------------------------------------------------------------
print("7c. scale: 3000-part model, then move all of it")
local t0 = os.clock()
local big = Instance.new("Model")
big.Name = "City"
for i = 1, 3000 do
	local p = Instance.new("Part", big)
	p.Name = "B" .. i
	p.CFrame = CFrame.new(i, 0, 0)
end
big.Parent = gameA:GetService("Workspace")
converge(gameA, gameB, "3000-part model arrives", 30)
print(("    create+deliver: %.2f s"):format(os.clock() - t0))
t0 = os.clock()
local revBefore = serverRev()
for _, p in big:GetChildren() do
	p.CFrame = CFrame.new(p.CFrame.Position.X, 10, 0)
end
converge(gameA, gameB, "moving 3000 parts arrives", 30)
print(("    move+deliver: %.2f s, batches used: %d"):format(os.clock() - t0, serverRev() - revBefore))
big:Destroy()
converge(gameA, gameB, "deleting it arrives")

-------------------------------------------------------------------------------
print("8. late joiner, then compaction, then another joiner")
task.wait(0.5)
local revBeforeC = serverRev()
local gameC = mock.newGame("C")
local C = connect(gameC, "Chi")
check(waitUntil(function()
	return C.status == "Live"
end, 15), "C is live")
converge(gameA, gameC, "late joiner C matches A (snapshot + log replay)")
task.wait(1)
check(serverRev() == revBeforeC, "joining sends nothing (no tag or property echoes)")
A.session:UploadSnapshot()
check(waitUntil(function()
	for _, line in A.logs do
		if string.find(line, "Snapshot @", 1, true) then
			return true
		end
	end
	return false
end, 10), "A uploaded a compacted snapshot")
mapB.P13.Name = "AfterSnapshot"
converge(gameA, gameB, "edits continue after compaction")
local gameD = mock.newGame("D")
local D = connect(gameD, "Dan")
check(waitUntil(function()
	return D.status == "Live"
end, 15), "D is live")
converge(gameA, gameD, "joiner after compaction matches")
local terrainD = gameD:GetService("Workspace").Terrain
local finalMaterial, finalSolid, finalLiquid = terrainD:GetCell(0, 0, 0)
local emptyMaterial, emptySolid, emptyLiquid = terrainD:GetCell(1, 0, 0)
check(finalMaterial == mock.Enum.Material.Grass and finalSolid == 1 and finalLiquid == 0
	and emptyMaterial == mock.Enum.Material.Air and emptySolid == 0 and emptyLiquid == 0,
	"compacted Terrain snapshot restores occupied and empty voxels")
converge(gameC, gameD, "all four places agree")
check(A.peers ~= nil and #A.peers == 4, "presence lists 4 people")

-------------------------------------------------------------------------------
print("9. starting a play test clears local documents and remote presence")
gameA:GetService("RunService")._isEdit = false
check(waitUntil(function()
	return A.status == "Idle" and A.session:ClientId() == 0
end, 5), "Studio leaving Edit mode stops the session and clears local state")
check(waitUntil(function()
	for _, peer in B.peers or {} do
		if peer.name == "Alice" then
			return false
		end
	end
	return true
end, 5), "play-test start removes Alice from remote presence")

-------------------------------------------------------------------------------
print("9b. resync protects unsent local edits")
local recoveryGame = mock.newGame("Recovery")
local R = connect(recoveryGame, "Recovery")
check(waitUntil(function()
	return R.status == "Live"
end, 15), "recovery client joins before local edits")
local recoveryScript = recoveryGame:GetService("ServerScriptService"):FindFirstChild("Main")
assert(recoveryScript ~= nil)
R.session:_captureText(recoveryScript, "print('local recovery copy')", nil)
local recoveryPart = Instance.new("Part", recoveryGame:GetService("Workspace"))
recoveryPart.Name = "PreservedLocalEdit"
R.session._added[recoveryPart] = true
R.session:_resync(R.session._gen, "test pending edit")
check(R.status == "Error" and R.session:ClientId() == 0, "pending edits stop automatic destructive resync")
check(recoveryPart.Parent == recoveryGame:GetService("Workspace"), "unsent instance edit remains in the local place")
check(recoveryScript.Source == "print('local recovery copy')", "unsent open-script CRDT text is saved back to Source")

-------------------------------------------------------------------------------
print("10. a malformed remote batch must pause, not skip, its revision")
local stableRev = serverRev()
check(waitUntil(function()
	return B.session._appliedRev >= stableRev and C.session._appliedRev >= stableRev and D.session._appliedRev >= stableRev
end, 5), "live peers are caught up before fault injection")
stableRev = serverRev()
local badHelloResponse = net.request({
	url = "http://" .. URL .. "/hello?name=BrokenBatch",
	method = "POST",
	headers = { ["X-Key"] = KEY },
	body = "",
})
local badHello = serde.decode("json", badHelloResponse.body)
local badId = badHello.client
local badBatchResponse = net.request({
	url = ("http://%s/ops?client=%d"):format(URL, badId),
	method = "POST",
	headers = { ["X-Key"] = KEY, ["Content-Type"] = "application/json" },
	body = '[{"t":"unknown"}]',
})
check(badBatchResponse.body ~= nil and serverRev() == stableRev + 1, "fault injection batch reaches the relay")
check(waitUntil(function()
	return B.status == "Error" and B.session._appliedRev == stableRev
end, 5), "client reports the bad revision without acknowledging past it")
net.request({
	url = ("http://%s/bye?client=%d"):format(URL, badId),
	method = "POST",
	headers = { ["X-Key"] = KEY },
	body = "",
})

for _, s in { A, B, C, D, R } do
	s.session:Stop()
end
end

local ok, err = pcall(main)
if not ok then
	failures += 1
	print("  FAIL crashed: " .. tostring(err))
end
print(failures == 0 and "E2E PASSED" or ("E2E FAILED: " .. failures))
process.exit(failures == 0 and 0 or 1)
