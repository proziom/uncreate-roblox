--!strict
--[[
	TerrainSync — bounded, chunked voxel synchronization for Workspace.Terrain.

	Terrain is a singleton, non-archivable service child; Roblox does not
	serialize TerrainRegion through SerializationService. We use the supported
	ReadVoxelChannels / WriteVoxelChannels APIs instead. Each chunk stores
	material id (u16), solid occupancy (f32) and liquid occupancy (f32) per
	voxel, then goes through the same zstd/base64 transport as instance blobs.

	A fixed cell-aligned bounds box is explicit and visible in the plugin UI.
	Terrain has no reliable per-brush edit signal, so live polling is disabled;
	changes are detected by the explicit Update Terrain action. Snapshots still
	read/restore their bounded area. The default is a conservative 1,024 × 384
	× 1,024 stud box; edit the bounds field for bigger/smaller worlds. Only
	changed chunks are sent. Snapshot restore clears only this box.
]]

export type Bounds = { x0: number, y0: number, z0: number, x1: number, y1: number, z1: number }
export type Coord = { x: number, y: number, z: number, sx: number, sy: number, sz: number, key: string }

local TerrainSync = {}

TerrainSync.DEFAULT_TEXT = "-512,-128,-512,512,256,512"
TerrainSync.CELL_STUDS = 4
TerrainSync.CHUNK_X = 32 -- 128 studs
TerrainSync.CHUNK_Y = 16 -- 64 studs
TerrainSync.CHUNK_Z = 32 -- 128 studs
TerrainSync.MAX_TOTAL_CELLS = 16_777_216
TerrainSync.MAX_CELL_COORD = 32_000
TerrainSync.FORMAT = "UCTV"
TerrainSync.VERSION = 1
local HEADER_BYTES = 10
local BYTES_PER_CELL = 10
local CHANNELS = { "SolidMaterial", "SolidOccupancy", "LiquidOccupancy" }
local MAX_U16 = 65_535

local MATERIAL_BY_VALUE: { [number]: Enum.Material } = {}
local AIR_VALUE = Enum.Material.Air.Value
for _, item in Enum.Material:GetEnumItems() do
	MATERIAL_BY_VALUE[item.Value] = item :: Enum.Material
end

local function finite(value: number): boolean
	return value == value and value ~= math.huge and value ~= -math.huge
end

local function floorDiv(value: number, divisor: number): number
	return math.floor(value / divisor)
end

local function ceilDiv(value: number, divisor: number): number
	return math.ceil(value / divisor)
end

local function makeBounds(minX: number, minY: number, minZ: number, maxX: number, maxY: number, maxZ: number): (Bounds?, string?)
	for _, n in { minX, minY, minZ, maxX, maxY, maxZ } do
		if not finite(n) then
			return nil, "all six terrain bounds must be finite numbers"
		end
	end
	if maxX <= minX or maxY <= minY or maxZ <= minZ then
		return nil, "each terrain maximum must be greater than its minimum"
	end
	local cell = TerrainSync.CELL_STUDS
	local x0 = floorDiv(floorDiv(minX, cell), TerrainSync.CHUNK_X) * TerrainSync.CHUNK_X
	local y0 = floorDiv(floorDiv(minY, cell), TerrainSync.CHUNK_Y) * TerrainSync.CHUNK_Y
	local z0 = floorDiv(floorDiv(minZ, cell), TerrainSync.CHUNK_Z) * TerrainSync.CHUNK_Z
	local x1 = ceilDiv(ceilDiv(maxX, cell), TerrainSync.CHUNK_X) * TerrainSync.CHUNK_X
	local y1 = ceilDiv(ceilDiv(maxY, cell), TerrainSync.CHUNK_Y) * TerrainSync.CHUNK_Y
	local z1 = ceilDiv(ceilDiv(maxZ, cell), TerrainSync.CHUNK_Z) * TerrainSync.CHUNK_Z
	if math.abs(x0) > TerrainSync.MAX_CELL_COORD or math.abs(y0) > TerrainSync.MAX_CELL_COORD or math.abs(z0) > TerrainSync.MAX_CELL_COORD
		or math.abs(x1) > TerrainSync.MAX_CELL_COORD or math.abs(y1) > TerrainSync.MAX_CELL_COORD or math.abs(z1) > TerrainSync.MAX_CELL_COORD then
		return nil, "terrain bounds exceed Roblox's supported cell range"
	end
	local cells = (x1 - x0) * (y1 - y0) * (z1 - z0)
	if cells <= 0 or cells > TerrainSync.MAX_TOTAL_CELLS then
		return nil, ("terrain bounds contain %.0f voxels; the limit is %.0f"):format(cells, TerrainSync.MAX_TOTAL_CELLS)
	end
	return { x0 = x0, y0 = y0, z0 = z0, x1 = x1, y1 = y1, z1 = z1 }, nil
end

function TerrainSync.ParseBounds(text: string?): (Bounds?, string?)
	local source = if type(text) == "string" and text ~= "" then text else TerrainSync.DEFAULT_TEXT
	local values: { number } = {}
	for piece in string.gmatch(source .. ",", "(.-),") do
		local value = tonumber((string.gsub(piece, "^%s*(.-)%s*$", "%1")))
		if value == nil then
			return nil, "enter six comma-separated coordinates in studs"
		end
		table.insert(values, value)
	end
	if #values ~= 6 then
		return nil, "enter exactly six coordinates: minX,minY,minZ,maxX,maxY,maxZ"
	end
	return makeBounds(values[1], values[2], values[3], values[4], values[5], values[6])
end

function TerrainSync.FromWire(values: any): (Bounds?, string?)
	if type(values) ~= "table" or #values ~= 6 then
		return nil, "snapshot has no valid terrain bounds"
	end
	for i = 1, 6 do
		if type(values[i]) ~= "number" or not finite(values[i]) then
			return nil, "snapshot terrain bounds are invalid"
		end
	end
	return makeBounds(values[1], values[2], values[3], values[4], values[5], values[6])
end

function TerrainSync.ToWire(bounds: Bounds): { number }
	local cell = TerrainSync.CELL_STUDS
	return { bounds.x0 * cell, bounds.y0 * cell, bounds.z0 * cell, bounds.x1 * cell, bounds.y1 * cell, bounds.z1 * cell }
end

function TerrainSync.Format(bounds: Bounds): string
	local values = TerrainSync.ToWire(bounds)
	return ("%.0f,%.0f,%.0f,%.0f,%.0f,%.0f"):format(table.unpack(values))
end

function TerrainSync.ChunkKey(x: number, y: number, z: number): string
	return tostring(x) .. "," .. tostring(y) .. "," .. tostring(z)
end

function TerrainSync.Chunks(bounds: Bounds): { Coord }
	local out: { Coord } = {}
	for x = bounds.x0, bounds.x1 - 1, TerrainSync.CHUNK_X do
		for y = bounds.y0, bounds.y1 - 1, TerrainSync.CHUNK_Y do
			for z = bounds.z0, bounds.z1 - 1, TerrainSync.CHUNK_Z do
				table.insert(out, {
					x = x,
					y = y,
					z = z,
					sx = math.min(TerrainSync.CHUNK_X, bounds.x1 - x),
					sy = math.min(TerrainSync.CHUNK_Y, bounds.y1 - y),
					sz = math.min(TerrainSync.CHUNK_Z, bounds.z1 - z),
					key = TerrainSync.ChunkKey(x, y, z),
				})
			end
		end
	end
	return out
end

function TerrainSync.Contains(bounds: Bounds, x: number, y: number, z: number): boolean
	return x >= bounds.x0 and x < bounds.x1 and y >= bounds.y0 and y < bounds.y1 and z >= bounds.z0 and z < bounds.z1
		and x % TerrainSync.CHUNK_X == 0 and y % TerrainSync.CHUNK_Y == 0 and z % TerrainSync.CHUNK_Z == 0
end

function TerrainSync.Coord(x: number, y: number, z: number): Coord
	return {
		x = x,
		y = y,
		z = z,
		sx = TerrainSync.CHUNK_X,
		sy = TerrainSync.CHUNK_Y,
		sz = TerrainSync.CHUNK_Z,
		key = TerrainSync.ChunkKey(x, y, z),
	}
end

local function regionFor(coord: Coord): Region3
	local cell = TerrainSync.CELL_STUDS
	return Region3.new(
		Vector3.new(coord.x * cell, coord.y * cell, coord.z * cell),
		Vector3.new((coord.x + coord.sx) * cell, (coord.y + coord.sy) * cell, (coord.z + coord.sz) * cell)
	)
end

local function writeHeader(raw: buffer, coord: Coord)
	for i = 1, #TerrainSync.FORMAT do
		buffer.writeu8(raw, i - 1, string.byte(TerrainSync.FORMAT, i))
	end
	buffer.writeu8(raw, 4, TerrainSync.VERSION)
	buffer.writeu16(raw, 5, coord.sx)
	buffer.writeu16(raw, 7, coord.sy)
	buffer.writeu8(raw, 9, coord.sz)
end

function TerrainSync.ReadChunk(terrain: Terrain, coord: Coord): (buffer, boolean)
	local channels = terrain:ReadVoxelChannels(regionFor(coord), TerrainSync.CELL_STUDS, CHANNELS)
	local materials = channels.SolidMaterial
	local solid = channels.SolidOccupancy
	local liquid = channels.LiquidOccupancy
	if materials == nil or solid == nil or liquid == nil then
		error("ReadVoxelChannels did not return all requested terrain channels")
	end
	local count = coord.sx * coord.sy * coord.sz
	local raw = buffer.create(HEADER_BYTES + count * BYTES_PER_CELL)
	writeHeader(raw, coord)
	local offset = HEADER_BYTES
	local occupied = false
	for x = 1, coord.sx do
		for y = 1, coord.sy do
			for z = 1, coord.sz do
				local material = materials[x][y][z]
				local materialValue = material.Value
				local solidValue = math.clamp(solid[x][y][z], 0, 1)
				local liquidValue = math.clamp(liquid[x][y][z], 0, 1)
				if materialValue < 0 or materialValue > MAX_U16 then
					error("terrain material id is outside the wire format")
				end
				buffer.writeu16(raw, offset, materialValue)
				buffer.writef32(raw, offset + 2, solidValue)
				buffer.writef32(raw, offset + 6, liquidValue)
				offset += BYTES_PER_CELL
				if (materialValue ~= AIR_VALUE and solidValue > 0) or liquidValue > 0 then
					occupied = true
				end
			end
		end
	end
	return raw, occupied
end

local function create3D(sx: number, sy: number, sz: number, initial: any): any
	local data = table.create(sx)
	for x = 1, sx do
		local plane = table.create(sy)
		for y = 1, sy do
			local row = table.create(sz, initial)
			plane[y] = row
		end
		data[x] = plane
	end
	data.Size = Vector3.new(sx, sy, sz)
	return data
end

function TerrainSync.EmptyChunk(coord: Coord): buffer
	local count = coord.sx * coord.sy * coord.sz
	local raw = buffer.create(HEADER_BYTES + count * BYTES_PER_CELL)
	writeHeader(raw, coord)
	local offset = HEADER_BYTES
	for _ = 1, count do
		buffer.writeu16(raw, offset, AIR_VALUE)
		buffer.writef32(raw, offset + 2, 0)
		buffer.writef32(raw, offset + 6, 0)
		offset += BYTES_PER_CELL
	end
	return raw
end

function TerrainSync.ApplyChunk(terrain: Terrain, coord: Coord, raw: buffer)
	local expected = HEADER_BYTES + coord.sx * coord.sy * coord.sz * BYTES_PER_CELL
	if buffer.len(raw) ~= expected then
		error("terrain chunk has an invalid byte length")
	end
	if buffer.tostring(raw):sub(1, 4) ~= TerrainSync.FORMAT or buffer.readu8(raw, 4) ~= TerrainSync.VERSION then
		error("terrain chunk uses an unsupported format")
	end
	if buffer.readu16(raw, 5) ~= coord.sx or buffer.readu16(raw, 7) ~= coord.sy or buffer.readu8(raw, 9) ~= coord.sz then
		error("terrain chunk dimensions do not match its descriptor")
	end
	local materials = create3D(coord.sx, coord.sy, coord.sz, Enum.Material.Air)
	local solid = create3D(coord.sx, coord.sy, coord.sz, 0)
	local liquid = create3D(coord.sx, coord.sy, coord.sz, 0)
	local offset = HEADER_BYTES
	for x = 1, coord.sx do
		for y = 1, coord.sy do
			for z = 1, coord.sz do
				local materialId = buffer.readu16(raw, offset)
				materials[x][y][z] = MATERIAL_BY_VALUE[materialId] or Enum.Material.Air
				solid[x][y][z] = buffer.readf32(raw, offset + 2)
				liquid[x][y][z] = buffer.readf32(raw, offset + 6)
				offset += BYTES_PER_CELL
			end
		end
	end
	terrain:WriteVoxelChannels(regionFor(coord), TerrainSync.CELL_STUDS, {
		SolidMaterial = materials,
		SolidOccupancy = solid,
		LiquidOccupancy = liquid,
	})
end

-- CRC/FNV-style fingerprint plus Adler checksum; the compact fingerprint
-- avoids retaining a second copy of every voxel chunk in the live scanner.
function TerrainSync.Fingerprint(raw: buffer): string
	local fnv = 2_166_136_261
	local a, b = 1, 0
	for offset = 0, buffer.len(raw) - 1 do
		local byte = buffer.readu8(raw, offset)
		fnv = bit32.bxor(fnv, byte)
		fnv = bit32.band(bit32.lshift(fnv, 24) + bit32.lshift(fnv, 8) + fnv * 147, 0xFFFFFFFF)
		a = (a + byte) % 65_521
		b = (b + a) % 65_521
	end
	return ("%08x%04x%04x"):format(fnv, b, a)
end

function TerrainSync.Clear(terrain: Terrain, bounds: Bounds, cancelled: () -> boolean?, progress: ((number, number) -> ())?)
	local chunks = TerrainSync.Chunks(bounds)
	for index, coord in chunks do
		if cancelled and cancelled() then
			return false
		end
		-- Write all three channels explicitly: filling with Air may not clear
		-- LiquidOccupancy, so water-only voxels must not leak across snapshots.
		TerrainSync.ApplyChunk(terrain, coord, TerrainSync.EmptyChunk(coord))
		if progress and index % 8 == 0 then
			progress(index, #chunks)
		end
	end
	return true
end

return TerrainSync
