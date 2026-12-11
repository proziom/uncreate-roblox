--!strict
--[[
	TextSync — operation-based RGA text CRDT for collaborative Luau editing.

	Each Unicode codepoint is a node with a stable (client, sequence) id and a
	left-neighbour id. Deletes are tombstones. Concurrent inserts at the same
	position use a deterministic descending id order, so all peers materialize
	the same source without sending whole-script replacements.

	The CRDT state is serialized into snapshot blobs. That matters: after a
	server compaction, a late joiner must inherit the same character ids and
	tombstones as already-connected editors, not invent ids from current text.

	Text offsets passed to ScriptDocument are UTF-8 byte offsets. Internal
	positions are codepoints; the boundary helpers keep the two representations
	aligned, including for non-ASCII comments and identifiers.
]]

export type DeleteRun = { c: number, n: number, l: number }
export type Operation = {
	t: string,
	id: string,
	a: string,
	c: number,
	n: number,
	s: string,
	d: { DeleteRun },
}

type Node = {
	author: number,
	seq: number,
	parent: string,
	char: string,
	deleted: boolean,
}

export type State = {
	scriptId: string,
	nodes: { [string]: Node },
	children: { [string]: { string } },
	nodeCount: number,
	_visible: { string }?,
	_text: string?,
}

local TextSync = {}
local ROOT = "0:0"
local MAGIC = "UCTX"
local FORMAT_VERSION = 1
local HEADER_BYTES = 9
local RECORD_FIXED_BYTES = 18
local MAX_INSERT_CODEPOINTS = 1_000_000
local MAX_SNAPSHOT_NODES = 8_000_000

local function keyOf(author: number, seq: number): string
	return tostring(author) .. ":" .. tostring(seq)
end

local function splitKey(key: string): (number, number)
	local colon = string.find(key, ":", 1, true)
	if not colon then
		return -1, -1
	end
	local author = tonumber(string.sub(key, 1, colon - 1))
	local seq = tonumber(string.sub(key, colon + 1))
	if author == nil or seq == nil or author < 0 or seq < 0 or author % 1 ~= 0 or seq % 1 ~= 0 then
		return -1, -1
	end
	return author, seq
end

local function insertChild(state: State, parent: string, id: string)
	local list = state.children[parent]
	if list == nil then
		list = {}
		state.children[parent] = list
	end
	local node = state.nodes[id]
	local index = #list + 1
	while index > 1 do
		local previous = state.nodes[list[index - 1]]
		if previous.author < node.author or (previous.author == node.author and previous.seq < node.seq) then
			index -= 1
		else
			break
		end
	end
	table.insert(list, index, id)
end

local function invalidate(state: State)
	state._visible = nil
	state._text = nil
end

local function addNode(state: State, author: number, seq: number, parent: string, char: string, deleted: boolean)
	local id = keyOf(author, seq)
	local previous = state.nodes[id]
	if previous then
		if previous.char ~= char or previous.parent ~= parent then
			error("text CRDT id collision at " .. id)
		end
		if deleted then
			previous.deleted = true
		end
		return id
	end
	if parent ~= ROOT and state.nodes[parent] == nil then
		error("text CRDT insertion anchor is missing: " .. parent)
	end
	state.nodes[id] = {
		author = author,
		seq = seq,
		parent = parent,
		char = char,
		deleted = deleted,
	}
	state.nodeCount += 1
	insertChild(state, parent, id)
	return id
end

local function materialize(state: State): ({ string }, string)
	if state._visible and state._text then
		return state._visible, state._text
	end
	local visible: { string } = {}
	local text: { string } = {}
	local stack: { string } = {}
	local roots = state.children[ROOT] or {}
	for i = #roots, 1, -1 do
		table.insert(stack, roots[i])
	end
	while #stack > 0 do
		local id = table.remove(stack) :: string
		local node = state.nodes[id]
		if node and not node.deleted then
			table.insert(visible, id)
			table.insert(text, node.char)
		end
		local children = state.children[id]
		if children then
			for i = #children, 1, -1 do
				table.insert(stack, children[i])
			end
		end
	end
	local joined = table.concat(text)
	state._visible = visible
	state._text = joined
	return visible, joined
end

function TextSync.New(scriptId: string, text: string): State
	local codepointCount = utf8.len(text)
	if codepointCount == nil or codepointCount > MAX_SNAPSHOT_NODES then
		error("script text is invalid UTF-8 or exceeds the CRDT node limit")
	end
	local state: State = {
		scriptId = scriptId,
		nodes = {},
		children = {},
		nodeCount = 0,
		_visible = {},
		_text = "",
	}
	local parent = ROOT
	local seq = 0
	local visible: { string } = {}
	for _, codepoint in utf8.codes(text) do
		seq += 1
		local char = utf8.char(codepoint)
		local id = addNode(state, 0, seq, parent, char, false)
		table.insert(visible, id)
		parent = id
	end
	state._visible = visible
	state._text = text
	return state
end

function TextSync.GetText(state: State): string
	local _, text = materialize(state)
	return text
end

function TextSync.NodeCount(state: State): number
	return state.nodeCount
end

local function validUInt(value: any, minimum: number): boolean
	return type(value) == "number" and value >= minimum and value <= 4_294_967_295 and value % 1 == 0
end

local function finiteNumber(value: any): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function validDeleteRun(run: any): boolean
	return type(run) == "table"
		and validUInt(run.c, 0)
		and validUInt(run.n, 1)
		and validUInt(run.l, 1)
		and run.l <= MAX_SNAPSHOT_NODES
		and run.n + run.l - 1 <= 4_294_967_295
end

local function markDeleteRun(state: State, run: DeleteRun)
	for seq = run.n, run.n + run.l - 1 do
		local node = state.nodes[keyOf(run.c, seq)]
		if node then
			node.deleted = true
		end
	end
end

function TextSync.Apply(state: State, op: Operation): (boolean, string?)
	if type(op) ~= "table" then
		return false, "text operation is not an object"
	end
	if op.t ~= "text" or op.id ~= state.scriptId then
		return false, "text operation does not match its script"
	end
	if op.d ~= nil and type(op.d) ~= "table" then
		return false, "invalid text delete list"
	end
	if op.a ~= nil and type(op.a) ~= "string" then
		return false, "invalid text insertion anchor"
	end
	if not validUInt(op.c, 1) then
		return false, "invalid text operation author"
	end
	if not validUInt(op.n, 1) then
		return false, "invalid text operation sequence"
	end
	if op.s ~= nil and type(op.s) ~= "string" then
		return false, "invalid text insertion"
	end

	-- Validate every deletion reference and the complete insertion chain before
	-- mutating anything. A malformed remote op must never leave partial edits.
	local deleteCount = 0
	for _, run in op.d or {} do
		if not validDeleteRun(run) then
			return false, "invalid text delete range"
		end
		deleteCount += run.l
		if deleteCount > state.nodeCount then
			return false, "text delete ranges exceed the known node count"
		end
		for seq = run.n, run.n + run.l - 1 do
			if state.nodes[keyOf(run.c, seq)] == nil then
				return false, "text delete range references a missing node"
			end
		end
	end

	local insertion = if type(op.s) == "string" then op.s else ""
	local insertCount = if #insertion > 0 then utf8.len(insertion) else 0
	local author = op.c
	local startSeq = op.n
	local firstParent = if op.a ~= nil and op.a ~= "" then op.a else ROOT
	local planned: { [string]: { char: string, parent: string } } = {}
	local plannedCount = 0
	if #insertion > 0 then
		if insertCount == nil or insertCount > MAX_INSERT_CODEPOINTS or startSeq + insertCount > 4_294_967_295 then
			return false, "invalid or oversized text insertion"
		end
		if firstParent ~= ROOT and state.nodes[firstParent] == nil then
			return false, "text insertion anchor is not present"
		end
		local parent = firstParent
		local sequence = startSeq
		for _, codepoint in utf8.codes(insertion) do
			local char = utf8.char(codepoint)
			local id = keyOf(author, sequence)
			local existing = state.nodes[id]
			if existing then
				if existing.char ~= char or existing.parent ~= parent then
					return false, "text CRDT id collision at " .. id
				end
			else
				local plannedParent = planned[parent]
				if parent ~= ROOT and state.nodes[parent] == nil and plannedParent == nil then
					return false, "text insertion chain has a missing anchor"
				end
				planned[id] = { char = char, parent = parent }
				plannedCount += 1
			end
			parent = id
			sequence += 1
		end
	end
	if state.nodeCount + plannedCount > MAX_SNAPSHOT_NODES then
		return false, "text state exceeds the snapshot node limit"
	end

	for _, run in op.d or {} do
		markDeleteRun(state, run)
	end
	if #insertion > 0 then
		local parent = firstParent
		local sequence = startSeq
		for _, codepoint in utf8.codes(insertion) do
			parent = addNode(state, author, sequence, parent, utf8.char(codepoint), false)
			sequence += 1
		end
	end
	invalidate(state)
	return true, nil
end

local function byteOffsetToIndex(visible: { string }, state: State, offset: number, roundUp: boolean): number
	local wanted = math.max(0, offset)
	local bytes = 0
	for i, id in visible do
		local size = #state.nodes[id].char
		local after = bytes + size
		if wanted < after then
			return if roundUp then i else i - 1
		elseif wanted == after then
			return i
		end
		bytes = after
	end
	return #visible
end

local function deleteRuns(state: State, visible: { string }, first: number, last: number): { DeleteRun }
	local out: { DeleteRun } = {}
	local previousAuthor, previousSeq = -1, -1
	local current: DeleteRun? = nil
	for index = first, last do
		local node = state.nodes[visible[index]]
		if current and node.author == previousAuthor and node.seq == previousSeq + 1 then
			current.l += 1
		else
			current = { c = node.author, n = node.seq, l = 1 }
			table.insert(out, current)
		end
		previousAuthor, previousSeq = node.author, node.seq
	end
	return out
end

function TextSync.ReplaceRange(
	state: State,
	startByte: number,
	endByte: number,
	replacement: string,
	author: number,
	nextSequence: number
): (Operation?, number, string?)
	local visible, currentText = materialize(state)
	if type(replacement) ~= "string" or utf8.len(replacement) == nil then
		return nil, nextSequence, "replacement is not valid UTF-8"
	end
	local startIndex = byteOffsetToIndex(visible, state, math.clamp(startByte, 0, #currentText), false)
	local endIndex = byteOffsetToIndex(visible, state, math.clamp(endByte, 0, #currentText), true)
	if endIndex < startIndex then
		endIndex = startIndex
	end
	local insertCount = utf8.len(replacement) or 0
	if insertCount > MAX_INSERT_CODEPOINTS or nextSequence + insertCount > 4_294_967_295 then
		return nil, nextSequence, "text edit is too large"
	end
	if startIndex == endIndex and replacement == "" then
		return nil, nextSequence, nil
	end
	local deletes = if endIndex > startIndex then deleteRuns(state, visible, startIndex + 1, endIndex) else {}
	local anchor = if startIndex > 0 then visible[startIndex] else ROOT
	local op: Operation = {
		t = "text",
		id = state.scriptId,
		a = anchor,
		c = author,
		n = nextSequence,
		s = replacement,
		d = deletes,
	}
	local ok, err = TextSync.Apply(state, op)
	if not ok then
		return nil, nextSequence, err
	end
	return op, nextSequence + insertCount, nil
end

local function isUtf8Continuation(byte: number?): boolean
	return byte ~= nil and byte >= 0x80 and byte <= 0xBF
end

-- Returns one UTF-8-safe contiguous replacement from oldText to newText.
function TextSync.Diff(oldText: string, newText: string): (number, number, string)
	if oldText == newText then
		return 0, 0, ""
	end
	local prefix = 0
	local limit = math.min(#oldText, #newText)
	while prefix < limit and string.byte(oldText, prefix + 1) == string.byte(newText, prefix + 1) do
		prefix += 1
	end
	while prefix > 0 and (isUtf8Continuation(string.byte(oldText, prefix + 1)) or isUtf8Continuation(string.byte(newText, prefix + 1))) do
		prefix -= 1
	end
	local suffix = 0
	while suffix < #oldText - prefix and suffix < #newText - prefix do
		if string.byte(oldText, #oldText - suffix) ~= string.byte(newText, #newText - suffix) then
			break
		end
		suffix += 1
	end
	local oldEnd = #oldText - suffix
	local newEnd = #newText - suffix
	while oldEnd < #oldText and isUtf8Continuation(string.byte(oldText, oldEnd + 1)) do
		oldEnd += 1
	end
	while newEnd < #newText and isUtf8Continuation(string.byte(newText, newEnd + 1)) do
		newEnd += 1
	end
	oldEnd = math.max(prefix, oldEnd)
	newEnd = math.max(prefix, newEnd)
	return prefix, oldEnd, string.sub(newText, prefix + 1, newEnd)
end

local LINE_INDEX_STRIDE = 128
local LINE_INDEX_MIN_BYTES = 4096
local LINE_INDEX_LINEAR_FRACTION = 2 / 3
local LINE_INDEX_FORCE_RANGE_COUNT = 64
type LineIndex = { starts: { number }, lineCount: number }

local function directLineCharToOffset(text: string, line: number, character: number): number
	if not finiteNumber(line) or not finiteNumber(character) then
		return #text
	end
	local wantedLine = math.clamp(math.floor(line), 1, #text + 1)
	local wantedChar = math.clamp(math.floor(character), 1, #text + 1)
	local lineStart = 1
	for _ = 2, wantedLine do
		local newline = string.find(text, "\n", lineStart, true)
		if newline == nil then
			return #text
		end
		lineStart = newline + 1
	end
	local newline = string.find(text, "\n", lineStart, true)
	local lineEnd = newline or (#text + 1)
	return math.clamp(lineStart + wantedChar - 2, lineStart - 1, lineEnd - 1)
end

-- Sparse line starts keep coordinate conversion fast without allocating one
-- table entry per line in minified or generated multi-megabyte scripts.
local function buildLineIndex(text: string): LineIndex
	local starts: { number } = { 1 }
	local lineCount = 1
	for i = 1, #text do
		if string.byte(text, i) == 10 then
			lineCount += 1
			if (lineCount - 1) % LINE_INDEX_STRIDE == 0 then
				table.insert(starts, i + 1)
			end
		end
	end
	return { starts = starts, lineCount = lineCount }
end

-- Converts ScriptDocument's 1-based UTF-8 byte line/character to a 0-based
-- absolute byte offset. The sparse index bounds each lookup to at most 127
-- newline searches, regardless of total source length.
local function lineCharToOffset(index: LineIndex, text: string, line: number, character: number): number
	if not finiteNumber(line) or not finiteNumber(character) then
		return #text
	end
	local wantedLine = math.max(1, math.floor(line))
	if wantedLine > index.lineCount then
		return #text
	end
	local wantedChar = math.clamp(math.floor(character), 1, #text + 1)
	local block = math.floor((wantedLine - 1) / LINE_INDEX_STRIDE) + 1
	local currentLine = (block - 1) * LINE_INDEX_STRIDE + 1
	local lineStart = index.starts[block]
	while currentLine < wantedLine do
		local newline = string.find(text, "\n", lineStart, true)
		if newline == nil then
			return #text
		end
		lineStart = newline + 1
		currentLine += 1
	end
	local newline = string.find(text, "\n", lineStart, true)
	local lineEnd = newline or (#text + 1)
	return math.clamp(lineStart + wantedChar - 2, lineStart - 1, lineEnd - 1)
end

local function offsetToLineChar(index: LineIndex, text: string, offset: number): (number, number)
	local safeOffset = if finiteNumber(offset) then math.floor(offset) else 0
	local target = math.clamp(safeOffset, 0, #text)
	local low, high = 1, #index.starts
	local block = 1
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if index.starts[middle] <= target + 1 then
			block = middle
			low = middle + 1
		else
			high = middle - 1
		end
	end
	local line = (block - 1) * LINE_INDEX_STRIDE + 1
	local lineStart = index.starts[block]
	while true do
		local newline = string.find(text, "\n", lineStart, true)
		if newline == nil or newline > target then
			break
		end
		line += 1
		lineStart = newline + 1
	end
	return line, target - lineStart + 2
end

-- Public helpers retain the same 1-based ScriptDocument coordinates.
function TextSync.LineCharToOffset(text: string, line: number, character: number): number
	if not finiteNumber(line) or not finiteNumber(character) then
		return #text
	end
	if math.floor(line) <= LINE_INDEX_STRIDE then
		return directLineCharToOffset(text, line, character)
	end
	return lineCharToOffset(buildLineIndex(text), text, line, character)
end

function TextSync.OffsetToLineChar(text: string, offset: number): (number, number)
	local line, character = TextSync.OffsetsToLineChars(text, offset, offset)
	return line, character
end

function TextSync.OffsetsToLineChars(text: string, startOffset: number, endOffset: number): (number, number, number, number)
	local safeStart = if finiteNumber(startOffset) then math.floor(startOffset) else 0
	local safeEnd = if finiteNumber(endOffset) then math.floor(endOffset) else 0
	local startTarget = math.clamp(safeStart, 0, #text)
	local endTarget = math.clamp(safeEnd, 0, #text)
	local limit = math.max(startTarget, endTarget)
	if #text < LINE_INDEX_MIN_BYTES or limit <= #text * LINE_INDEX_LINEAR_FRACTION then
		local line, lineStart = 1, 1
		local startLine, startCharacter = 1, 1
		local endLine, endCharacter = 1, 1
		for i = 1, limit do
			if string.byte(text, i) == 10 then
				line += 1
				lineStart = i + 1
			end
			if i == startTarget then
				startLine, startCharacter = line, startTarget - lineStart + 2
			end
			if i == endTarget then
				endLine, endCharacter = line, endTarget - lineStart + 2
			end
		end
		return startLine, startCharacter, endLine, endCharacter
	end
	local index = buildLineIndex(text)
	local startLine, startCharacter = offsetToLineChar(index, text, startOffset)
	local endLine, endCharacter = offsetToLineChar(index, text, endOffset)
	return startLine, startCharacter, endLine, endCharacter
end

function TextSync.ApplyDocumentChanges(
	state: State,
	oldText: string,
	newText: string,
	changes: any,
	author: number,
	nextSequence: number
): ({ Operation }, number, string?)
	local ops: { Operation } = {}
	if type(oldText) ~= "string" or utf8.len(oldText) == nil then
		return ops, nextSequence, "previous document text is not valid UTF-8"
	end
	if type(newText) ~= "string" or utf8.len(newText) == nil then
		return ops, nextSequence, "new document text is not valid UTF-8"
	end

	local parsed: { { start: number, finish: number, text: string } } = {}
	local changesValid = type(changes) == "table"
	local forceLineIndex = changesValid and #changes >= LINE_INDEX_FORCE_RANGE_COUNT
	local lineIndex: LineIndex? = nil
	local function coordinateToOffset(line: number, character: number): number
		if lineIndex == nil and not forceLineIndex and finiteNumber(line) and math.floor(line) <= LINE_INDEX_STRIDE then
			return directLineCharToOffset(oldText, line, character)
		end
		if lineIndex == nil then
			lineIndex = buildLineIndex(oldText)
		end
		return lineCharToOffset(lineIndex :: LineIndex, oldText, line, character)
	end
	if changesValid then
		for _, change in changes do
			if type(change) ~= "table" then
				changesValid = false
				break
			end
			local range = change.range
			local start = type(range) == "table" and range.start
			local finish = type(range) == "table" and range["end"]
			if type(start) ~= "table" or type(finish) ~= "table"
				or not finiteNumber(start.line) or not finiteNumber(start.character)
				or not finiteNumber(finish.line) or not finiteNumber(finish.character)
				or type(change.text) ~= "string" or utf8.len(change.text) == nil then
				changesValid = false
				break
			end
			table.insert(parsed, {
				start = coordinateToOffset(start.line, start.character),
				finish = coordinateToOffset(finish.line, finish.character),
				text = change.text,
			})
		end
	end
	table.sort(parsed, function(a, b)
		return a.start > b.start
	end)
	local lastStart = math.huge
	local valid = changesValid and #parsed > 0
	local inserted = 0
	local sequence = nextSequence
	local hasOperation = false
	for _, change in parsed do
		if change.finish < change.start or change.finish > lastStart then
			valid = false
			break
		end
		lastStart = change.start
		local insertCount = utf8.len(change.text)
		if insertCount == nil then
			valid = false
			break
		end
		if change.finish > change.start or insertCount > 0 then
			hasOperation = true
		end
		inserted += insertCount
		if insertCount > 0 then
			if insertCount > MAX_INSERT_CODEPOINTS or not validUInt(author, 1) or not validUInt(sequence, 1)
				or sequence + insertCount > 4_294_967_295 then
				valid = false
				break
			end
			for _ in utf8.codes(change.text) do
				if state.nodes[keyOf(author, sequence)] then
					valid = false
					break
				end
				sequence += 1
			end
			if not valid then
				break
			end
		end
	end
	if hasOperation and (not validUInt(author, 1) or not validUInt(nextSequence, 1)) then
		valid = false
	end
	if state.nodeCount + inserted > MAX_SNAPSHOT_NODES then
		valid = false
	end
	if valid then
		for _, change in parsed do
			local op, nextSeq, err = TextSync.ReplaceRange(state, change.start, change.finish, change.text, author, nextSequence)
			nextSequence = nextSeq
			if err then
				return ops, nextSequence, err
			end
			if op then
				table.insert(ops, op)
			end
		end
	end
	if not valid or TextSync.GetText(state) ~= newText then
		local current = TextSync.GetText(state)
		local start, finish, replacement = TextSync.Diff(current, newText)
		local op, nextSeq, err = TextSync.ReplaceRange(state, start, finish, replacement, author, nextSequence)
		nextSequence = nextSeq
		if err then
			return ops, nextSequence, err
		end
		if op then
			table.insert(ops, op)
		end
	end
	return ops, nextSequence, nil
end

function TextSync.Serialize(state: State): buffer
	local ids: { string } = {}
	for id in state.nodes do
		table.insert(ids, id)
	end
	if #ids ~= state.nodeCount or #ids > MAX_SNAPSHOT_NODES then
		error("text CRDT node count is inconsistent or exceeds the snapshot limit")
	end
	table.sort(ids, function(a, b)
		local an, bn = state.nodes[a], state.nodes[b]
		return an.author == bn.author and an.seq < bn.seq or an.author < bn.author
	end)
	local byteCount = HEADER_BYTES
	for _, id in ids do
		byteCount += RECORD_FIXED_BYTES + #state.nodes[id].char
	end
	local out = buffer.create(byteCount)
	for i = 1, #MAGIC do
		buffer.writeu8(out, i - 1, string.byte(MAGIC, i))
	end
	buffer.writeu8(out, 4, FORMAT_VERSION)
	buffer.writeu32(out, 5, #ids)
	local offset = HEADER_BYTES
	for _, id in ids do
		local node = state.nodes[id]
		local parentAuthor, parentSeq = splitKey(node.parent)
		buffer.writeu32(out, offset, node.author)
		buffer.writeu32(out, offset + 4, node.seq)
		buffer.writeu32(out, offset + 8, math.max(0, parentAuthor))
		buffer.writeu32(out, offset + 12, math.max(0, parentSeq))
		buffer.writeu8(out, offset + 16, if node.deleted then 1 else 0)
		buffer.writeu8(out, offset + 17, #node.char)
		for i = 1, #node.char do
			buffer.writeu8(out, offset + RECORD_FIXED_BYTES + i - 1, string.byte(node.char, i))
		end
		offset += RECORD_FIXED_BYTES + #node.char
	end
	return out
end

function TextSync.Deserialize(scriptId: string, input: buffer): State
	if type(scriptId) ~= "string" then
		error("text snapshot has no script id")
	end
	local bytes = buffer.tostring(input)
	if buffer.len(input) < HEADER_BYTES or string.sub(bytes, 1, 4) ~= MAGIC then
		error("bad text snapshot header")
	end
	if buffer.readu8(input, 4) ~= FORMAT_VERSION then
		error("unsupported text snapshot version")
	end
	local count = buffer.readu32(input, 5)
	if count > MAX_SNAPSHOT_NODES then
		error("text snapshot is too large")
	end
	local state: State = { scriptId = scriptId, nodes = {}, children = {}, nodeCount = 0 }
	local offset = HEADER_BYTES
	for _ = 1, count do
		if offset + RECORD_FIXED_BYTES > buffer.len(input) then
			error("truncated text snapshot")
		end
		local author = buffer.readu32(input, offset)
		local seq = buffer.readu32(input, offset + 4)
		local parentAuthor = buffer.readu32(input, offset + 8)
		local parentSeq = buffer.readu32(input, offset + 12)
		local flags = buffer.readu8(input, offset + 16)
		local charBytes = buffer.readu8(input, offset + 17)
		if seq == 0 or flags > 1 then
			error("text snapshot contains an invalid node id or flags")
		end
		if charBytes < 1 or charBytes > 4 or offset + RECORD_FIXED_BYTES + charBytes > buffer.len(input) then
			error("bad text snapshot character record")
		end
		local char = string.sub(bytes, offset + RECORD_FIXED_BYTES + 1, offset + RECORD_FIXED_BYTES + charBytes)
		if utf8.len(char) ~= 1 then
			error("text snapshot contains an invalid codepoint")
		end
		local parent = if parentAuthor == 0 and parentSeq == 0 then ROOT else keyOf(parentAuthor, parentSeq)
		local id = keyOf(author, seq)
		if state.nodes[id] then
			error("duplicate text snapshot node " .. id)
		end
		state.nodes[id] = { author = author, seq = seq, parent = parent, char = char, deleted = flags == 1 }
		offset += RECORD_FIXED_BYTES + charBytes
	end
	if offset ~= buffer.len(input) then
		error("text snapshot has trailing bytes")
	end
	state.nodeCount = count

	-- Build child lists in linear time, then sort each sibling set once.
	-- Repeated sorted insertion here becomes quadratic for long-lived scripts
	-- with many edits at the same anchor.
	for id, node in state.nodes do
		if node.parent ~= ROOT and state.nodes[node.parent] == nil then
			error("text snapshot refers to a missing parent")
		end
		local children = state.children[node.parent]
		if children == nil then
			children = {}
			state.children[node.parent] = children
		end
		table.insert(children, id)
	end
	for _, siblings in state.children do
		table.sort(siblings, function(a, b)
			local left, right = state.nodes[a], state.nodes[b]
			return left.author == right.author and left.seq > right.seq or left.author > right.author
		end)
	end

	-- Every node must be reachable from ROOT. Missing parents are caught
	-- above; any remaining nodes are part of a cycle or another bad component.
	local visited: { [string]: true } = {}
	local stack: { string } = {}
	local roots = state.children[ROOT] or {}
	for i = #roots, 1, -1 do
		table.insert(stack, roots[i])
	end
	local reachable = 0
	while #stack > 0 do
		local id = table.remove(stack) :: string
		if visited[id] then
			error("text snapshot contains a cycle")
		end
		visited[id] = true
		reachable += 1
		local children = state.children[id]
		if children then
			for i = #children, 1, -1 do
				table.insert(stack, children[i])
			end
		end
	end
	if reachable ~= count then
		error("text snapshot contains unreachable nodes or a cycle")
	end
	materialize(state)
	return state
end

return TextSync
