--!strict
--[[
	Snapshot — the project as a set of rbxm chunks plus a manifest.

	Building:  Plan (group the synced children of every root into chunks of
	about GROUP_INSTANCES instances, record root properties and references
	that cross chunks) → Pack (serialize, zstd, cut into PART_CHARS pieces)
	→ Upload (begin / part… / commit).
	Loading:   FetchHeader, then FetchChunk per chunk; the Session places
	the instances (it owns the registry and the echo bookkeeping).

	Everything here yields on Studio or HTTP calls and errors with a
	readable message on failure.

	[ @Claude | 23.10.2026 ]
]]

local SerializationService = game:GetService("SerializationService")

local Codec = require(script.Parent.Codec)
local Net = require(script.Parent.Net)
local Registry = require(script.Parent.Registry)
local Schema = require(script.Parent.Schema)
local Strings = require(script.Parent.Strings)
local TerrainSync = require(script.Parent.TerrainSync)
local Types = require(script.Parent.Types)

local GROUP_INSTANCES = 4000 -- instances per serialized chunk
local PART_CHARS = 3 * 1024 * 1024 -- base64 chars per HTTP request

export type Group = { root: string, list: { Instance } }
export type Progress = (stage: "pack" | "upload", done: number, total: number) -> ()

local Snapshot = {}

-- Root properties into the manifest; synced children into groups, one
-- rbxm chunk each. Also ids anything not registered yet.
function Snapshot.Plan(reg: Registry.Registry, resolver: Codec.Resolver, terrainBounds: TerrainSync.Bounds?): (Types.Manifest, { Group })
	local manifest: Types.Manifest = { v = 2, roots = {}, chunks = {}, refs = {}, texts = {} }
	if terrainBounds then
		manifest.terrain = { bounds = TerrainSync.ToWire(terrainBounds), chunks = {} }
	end
	local groups: { Group } = {}
	for _, rootId in reg:RootIds() do
		local root = reg:Root(rootId) :: Instance
		local props: { [string]: any } = {}
		local rootProps: { string } = Schema.ROOT_PROPS[rootId] or {}
		for _, prop in rootProps do
			local readOk, value = pcall(Schema.Get, root, prop)
			if readOk then
				local encOk, encoded = Codec.Encode(value, resolver)
				if encOk then
					props[prop] = encoded
				end
			end
		end
		manifest.roots[rootId] = props

		local current: { Instance } = {}
		local count = 0
		for _, child in reg:SyncedChildren(root) do
			reg:RegisterTree(child) -- no-op for registered nodes
			local size = #child:GetDescendants() + 1
			if count > 0 and count + size > GROUP_INSTANCES then
				table.insert(groups, { root = rootId, list = current })
				current, count = {}, 0
			end
			table.insert(current, child)
			count += size
		end
		if #current > 0 then
			table.insert(groups, { root = rootId, list = current })
		end
	end
	Snapshot._collectCrossRefs(reg, manifest, groups)
	return manifest, groups
end

-- rbxm drops references that leave a chunk; the manifest lists them so a
-- joiner restores them after every chunk is placed.
function Snapshot._collectCrossRefs(reg: Registry.Registry, manifest: Types.Manifest, groups: { Group })
	local groupOf: { [Instance]: number } = {}
	for index, group in groups do
		for _, child in group.list do
			groupOf[child] = index
		end
	end
	for index, group in groups do
		for _, child in group.list do
			Registry.Walk(child, function(node: Instance)
				Schema.ForEachRef(node, function(prop: string, target: Instance)
					local top = reg:TopLevelOf(target)
					local nodeId, targetId = reg:IdOf(node), reg:IdOf(target)
					if nodeId and targetId and (top == nil or groupOf[top] ~= index) then
						table.insert(manifest.refs, { nodeId, prop, targetId })
					end
				end)
			end)
		end
	end
end

local function serialize(list: { Instance }): (boolean, any)
	return pcall(SerializationService.SerializeInstancesAsync, SerializationService, list)
end

-- Serializes instance groups, compressed script CRDT states, and bounded
-- Terrain voxel chunks into server parts. Empty Terrain chunks are described
-- implicitly by the manifest bounds and need no upload after the restore box
-- has been cleared. One bad instance is retried member-by-member; Terrain or
-- text snapshot errors abort instead of silently losing collaborative state.
-- Returns nil when cancelled, plus the exact Terrain fingerprints used as the
-- baseline for the live scanner.
function Snapshot.Pack(
	manifest: Types.Manifest,
	groups: { Group },
	cancelled: () -> boolean,
	skipped: (inst: Instance, reason: string) -> (),
	progress: Progress?,
	textStates: { [string]: buffer }?
): ({ string }?, { [string]: string }?)
	local parts: { string } = {}
	local terrainHashes: { [string]: string } = {}
	local textCount = 0
	for _ in textStates or {} do
		textCount += 1
	end
	local terrainCoords: { TerrainSync.Coord } = {}
	if manifest.terrain then
		local bounds, err = TerrainSync.FromWire(manifest.terrain.bounds)
		if not bounds then
			error("invalid Terrain snapshot bounds: " .. tostring(err), 0)
		end
		terrainCoords = TerrainSync.Chunks(bounds :: TerrainSync.Bounds)
	end
	local totalWork = #groups + textCount + #terrainCoords
	local completed = 0

	local function addBlob(raw: buffer): Types.BlobInfo
		local text, compressed = Codec.Pack(raw)
		local first = #parts
		for pos = 1, #text, PART_CHARS do
			table.insert(parts, string.sub(text, pos, pos + PART_CHARS - 1))
		end
		return { first = first, n = #parts - first, z = if compressed then 1 else 0 }
	end

	local function addInstanceChunk(rootId: string, raw: buffer)
		local blob = addBlob(raw)
		table.insert(manifest.chunks, {
			root = rootId,
			first = blob.first,
			n = blob.n,
			z = blob.z,
		})
	end

	for _, group in groups do
		if cancelled() then
			return nil, nil
		end
		local ok, raw = serialize(group.list)
		if ok then
			addInstanceChunk(group.root, raw)
		else
			for _, inst in group.list do
				local oneOk, one = serialize({ inst })
				if oneOk then
					addInstanceChunk(group.root, one)
				else
					skipped(inst, tostring(one))
				end
			end
		end
		completed += 1
		if progress then
			progress("pack", completed, math.max(1, totalWork))
		end
	end

	manifest.texts = {}
	for id, raw in textStates or {} do
		if cancelled() then
			return nil, nil
		end
		manifest.texts[id] = addBlob(raw)
		completed += 1
		if progress then
			progress("pack", completed, math.max(1, totalWork))
		end
	end

	if manifest.terrain then
		local terrain = game:GetService("Workspace").Terrain
		for _, coord in terrainCoords do
			if cancelled() then
				return nil, nil
			end
			local raw, occupied = TerrainSync.ReadChunk(terrain, coord)
			terrainHashes[coord.key] = TerrainSync.Fingerprint(raw)
			if occupied then
				local blob = addBlob(raw)
				table.insert(manifest.terrain.chunks, {
					x = coord.x,
					y = coord.y,
					z = coord.z,
					sx = coord.sx,
					sy = coord.sy,
					sz = coord.sz,
					first = blob.first,
					n = blob.n,
					zstd = blob.z,
				})
			end
			completed += 1
			if progress and completed % 4 == 0 then
				progress("pack", completed, math.max(1, totalWork))
			end
		end
	end
	return parts, terrainHashes
end

-- Uploads a packed snapshot taken at `base`. Returns "sent", "current" (the
-- server already has a snapshot at least this new) or "cancelled".
function Snapshot.Upload(
	net: Net.Net,
	clientId: number,
	base: number,
	manifest: Types.Manifest,
	parts: { string },
	cancelled: () -> boolean,
	progress: Progress?
): "sent" | "current" | "cancelled"
	local beginOk, reply = net:Json("POST", ("/snap/begin?client=%d&base=%d"):format(clientId, base), "")
	if not beginOk then
		if reply == "snapshot is already current" then
			return "current"
		end
		error(Strings.ErrSnapshotRefused:format(tostring(reply)), 0)
	end
	local token: number = reply.token
	for i, part in parts do
		if cancelled() then
			return "cancelled"
		end
		local partOk, status = net:Request("POST", ("/snap/part?token=%d&i=%d"):format(token, i - 1), part)
		if not partOk then
			error(Strings.ErrPartUpload:format(i - 1, status), 0)
		end
		if progress then
			progress("upload", i, #parts)
		end
	end
	local commitOk, commitReply =
		net:Json("POST", ("/snap/commit?token=%d&chunks=%d"):format(token, #parts), Net.ToJson(manifest))
	if not commitOk then
		error(Strings.ErrCommit:format(tostring(commitReply)), 0)
	end
	return "sent"
end

function Snapshot.FetchHeader(net: Net.Net): Types.SnapshotHeader
	local ok, reply = net:Json("GET", "/snap/manifest")
	if not ok then
		error(Strings.ErrManifest:format(tostring(reply)), 0)
	end
	return reply
end

-- Downloads and decodes a part range. Returns nil when the server replaced
-- the snapshot meanwhile; errors on any other failed request.
function Snapshot.FetchBlob(net: Net.Net, snapRev: number, first: number, count: number, compressed: boolean): buffer?
	local parts: { string } = {}
	for i = first, first + count - 1 do
		local ok, status, text = net:Request("GET", ("/snap/chunk?i=%d&rev=%d"):format(i, snapRev))
		if not ok then
			if status == 409 then
				return nil
			end
			error(Strings.ErrChunk:format(i, status), 0)
		end
		table.insert(parts, text)
	end
	return Codec.Unpack(table.concat(parts), compressed)
end

function Snapshot.FetchChunk(net: Net.Net, snapRev: number, chunk: Types.ChunkInfo): buffer?
	return Snapshot.FetchBlob(net, snapRev, chunk.first, chunk.n, chunk.z == 1)
end

return Snapshot
