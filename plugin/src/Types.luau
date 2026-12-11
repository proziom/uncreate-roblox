--!strict
--[[
	Types — shared vocabulary of the Uncreate plugin: wire shapes exchanged with
	uncreate-server and the small records modules pass to each other. Depends on nothing.

	Wire op (one element of a batch posted to /ops), by `t`:
		"new"  { id?, p, b, z? }  instance subtree as rbxm (base64, zstd if z=1)
		"set"  { id, k, v }       property k = encoded value v ("Parent" = move)
		"attr" { id, k, v }       attribute k = encoded value v
		"tag"     { id, k, v }       tag k is present (v = true) or absent (false)
		"del"     { id }             destroy instance and its subtree
		"text"    { id, a, c, n, s, d } RGA text insertion plus tombstone ranges
		"terrain" { tx, ty, tz, sx, sy, sz, b, z? } compressed voxel chunk
	Ids are strings: "@Workspace" for roots, opaque strings for instances.

	[ @Claude | 23.10.2026 ]
	edited [ @Claude | 23.10.2026 ]
]]

export type Op = {
	t: string,
	id: string?,
	p: string?,
	b: string?,
	z: number?,
	k: string?,
	v: any,
	-- Collaborative text edit (RGA): anchor, author/sequence, inserted text, tombstone ranges.
	a: string?,
	c: number?,
	n: number?,
	s: string?,
	d: { { c: number, n: number, l: number } }?,
	-- Terrain voxel chunk, in 4-stud cell coordinates.
	tx: number?,
	ty: number?,
	tz: number?,
	sx: number?,
	sy: number?,
	sz: number?,
}

export type Batch = {
	r: number,
	c: number,
	o: { Op },
}

export type Peer = {
	id: number,
	name: string,
	cam: { number }?, -- camera {x, y, z, lookX, lookY, lookZ}; absent until known
}

export type Hello = {
	proto: number,
	client: number,
	rev: number,
	snapRev: number,
	logStart: number,
	hasSnap: boolean,
	project: string?, -- the server's project name (its data folder)
}

export type PollReply = {
	resync: boolean?,
	rev: number?,
	snapRev: number?,
	want: boolean?,
	more: boolean?,
	upto: number?, -- the reply covers the log up to this rev (own batches are not echoed)
	peers: { Peer }?,
	b: { Batch }?,
}

export type ChunkInfo = {
	root: string?, -- instance tree root; absent for text/terrain blobs
	first: number, -- index of the first server part
	n: number, -- number of parts
	z: number, -- 1 when zstd-compressed
}

export type TerrainChunkInfo = {
	x: number,
	y: number,
	z: number,
	sx: number,
	sy: number,
	sz: number,
	first: number,
	n: number,
	zstd: number,
}

export type BlobInfo = { first: number, n: number, z: number }

export type TerrainInfo = {
	bounds: { number }, -- minX,minY,minZ,maxX,maxY,maxZ in studs
	chunks: { TerrainChunkInfo }, -- only chunks with at least one non-empty voxel
}

export type RefFix = { string } -- { instanceId, property, targetId }

export type Manifest = {
	v: number,
	roots: { [string]: { [string]: any } }, -- rootId -> property -> encoded value
	chunks: { ChunkInfo }, -- serialized instance trees
	refs: { RefFix },
	texts: { [string]: BlobInfo }?, -- script id -> compressed CRDT state blob
	terrain: TerrainInfo?,
}

export type SnapshotHeader = {
	snapRev: number,
	chunks: number,
	manifest: Manifest,
}

export type Status = "Idle" | "Connecting" | "Loading" | "Live" | "Error"

return nil
