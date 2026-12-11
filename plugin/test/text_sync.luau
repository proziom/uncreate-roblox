-- Focused tests for the operation-based text CRDT. Run with `lune run text_sync.luau`.
local fs = require("@lune/fs")
local luau = require("@lune/luau")
local SRC = if fs.isDir("plugin/src") then "plugin/src/" else "../src/"
local TextSync = luau.load(fs.readFile(SRC .. "TextSync.luau"), { debugName = "TextSync" })()

local function equal(actual, expected, message)
	assert(actual == expected, ("%s: expected %q, got %q"):format(message, expected, actual))
end

-- A small edit inside the string must retain the unchanged suffix and prefix.
do
	local state = TextSync.New("script", "print('hello')")
	local startByte, endByte, replacement = TextSync.Diff("print('hello')", "print('edited by A')")
	local op, nextSequence, err = TextSync.ReplaceRange(state, startByte, endByte, replacement, 7, 1)
	assert(op and not err and nextSequence > 1)
	equal(TextSync.GetText(state), "print('edited by A')", "in-place replacement")
end

-- Concurrent inserts after the same anchor converge regardless of arrival order.
do
	local a = TextSync.New("script", "abc")
	local b = TextSync.New("script", "abc")
	local opA = TextSync.ReplaceRange(a, 1, 1, "X", 11, 1)
	local opB = TextSync.ReplaceRange(b, 1, 1, "Y", 22, 1)
	assert(opA and opB)
	assert(TextSync.Apply(a, opB))
	assert(TextSync.Apply(b, opA))
	equal(TextSync.GetText(a), TextSync.GetText(b), "concurrent insertion order")
	assert(string.find(TextSync.GetText(a), "X", 1, true) and string.find(TextSync.GetText(a), "Y", 1, true))
end

-- UTF-8 ranges use byte offsets but never split a codepoint.
do
	local oldText, newText = "print('old')", "print('Привет 🙂')"
	local state = TextSync.New("unicode", oldText)
	local startByte, endByte, replacement = TextSync.Diff(oldText, newText)
	local op, _, err = TextSync.ReplaceRange(state, startByte, endByte, replacement, 9, 1)
	assert(op and not err)
	equal(TextSync.GetText(state), newText, "UTF-8 replacement")
	local restored = TextSync.Deserialize("unicode", TextSync.Serialize(state))
	equal(TextSync.GetText(restored), newText, "UTF-8 snapshot round trip")
end

-- Rejecting a malformed insertion must not partially apply its delete runs.
do
	local state = TextSync.New("safe", "safe")
	local malformed = {
		t = "text",
		id = "safe",
		a = "missing:anchor",
		c = 1,
		n = 1,
		s = "x",
		d = { { c = 0, n = 1, l = 4 } },
	}
	local ok = TextSync.Apply(state, malformed)
	assert(not ok, "malformed anchor must be rejected")
	equal(TextSync.GetText(state), "safe", "failed operation is atomic")
end

-- A multi-change editor notification is validated as a whole before any
-- replacement is committed; invalid UTF-8 must not leak an earlier range.
do
	local state = TextSync.New("atomic-document", "abcdef")
	local invalidUtf8 = string.char(0xFF)
	local changes = {
		{ range = { start = { line = 1, character = 5 }, ["end"] = { line = 1, character = 6 } }, text = "X" },
		{ range = { start = { line = 1, character = 2 }, ["end"] = { line = 1, character = 3 } }, text = invalidUtf8 },
	}
	local ops, sequence, err = TextSync.ApplyDocumentChanges(state, "abcdef", "abZdef", changes, 31, 1)
	assert(not err and #ops > 0 and sequence > 1, "invalid change details should fall back to a safe full diff")
	equal(TextSync.GetText(state), "abZdef", "malformed multi-change fallback")

	local unchanged = TextSync.New("atomic-document-invalid", "abcdef")
	local badText = "abcXf" .. invalidUtf8
	local rejected, unchangedSequence, invalidErr = TextSync.ApplyDocumentChanges(
		unchanged,
		"abcdef",
		badText,
		changes,
		32,
		1
	)
	assert(invalidErr and #rejected == 0 and unchangedSequence == 1, "invalid final UTF-8 should be rejected without operations")
	equal(TextSync.GetText(unchanged), "abcdef", "invalid document change is atomic")
end

-- Deletes must only reference known nodes; otherwise a malformed operation
-- could silently lose a later insertion while still looking successful.
do
	local state = TextSync.New("missing-delete", "abc")
	local op = {
		t = "text",
		id = "missing-delete",
		a = "0:1",
		c = 41,
		n = 1,
		s = "X",
		d = { { c = 999, n = 1, l = 1 } },
	}
	local ok = TextSync.Apply(state, op)
	assert(not ok, "delete of an unknown CRDT node must be rejected")
	equal(TextSync.GetText(state), "abc", "missing delete reference is atomic")
end

-- Corrupt snapshots with cycles must be rejected, not materialized as empty text.
do
	local malformed = buffer.create(28)
	for i, byte in { string.byte("UCTX", 1, 4) } do
		buffer.writeu8(malformed, i - 1, byte)
	end
	buffer.writeu8(malformed, 4, 1) -- format version
	buffer.writeu32(malformed, 5, 1) -- one node
	buffer.writeu32(malformed, 9, 7) -- author
	buffer.writeu32(malformed, 13, 1) -- sequence
	buffer.writeu32(malformed, 17, 7) -- parent author = self
	buffer.writeu32(malformed, 21, 1) -- parent sequence = self
	buffer.writeu8(malformed, 25, 0) -- not deleted
	buffer.writeu8(malformed, 26, 1) -- one UTF-8 byte
	buffer.writeu8(malformed, 27, string.byte("x"))
	local ok = pcall(TextSync.Deserialize, "cyclic", malformed)
	assert(not ok, "cyclic text snapshot must be rejected")
end

-- Sparse line indexing keeps ScriptDocument range conversion bounded for
-- large, multi-line source while preserving UTF-8 byte coordinates.
do
	local lines = table.create(300)
	for i = 1, 300 do
		lines[i] = if i % 2 == 0 then "Привет" else ("line-%d"):format(i)
	end
	local text = table.concat(lines, "\n")
	local oldLines = table.create(300, "x")
	local newLines = table.clone(oldLines)
	local changes = {}
	for _, line in { 1, 129, 257 } do
		newLines[line] = "y"
		table.insert(changes, {
			range = { start = { line = line, character = 1 }, ["end"] = { line = line, character = 2 } },
			text = "y",
		})
	end
	local oldMulti, newMulti = table.concat(oldLines, "\n"), table.concat(newLines, "\n")
	local multiState = TextSync.New("multiline", oldMulti)
	local multiOps, _, multiError = TextSync.ApplyDocumentChanges(multiState, oldMulti, newMulti, changes, 51, 1)
	assert(not multiError and #multiOps == 3, "multi-range updates across sparse line blocks")
	equal(TextSync.GetText(multiState), newMulti, "multi-range large-script edit")

	local function expectedOffset(line, character)
		local offset = character - 1
		for i = 1, line - 1 do
			offset += #lines[i] + 1
		end
		return offset
	end
	for _, position in { { 1, 1 }, { 128, 4 }, { 129, 7 }, { 257, 2 }, { 300, 3 } } do
		local line, character = position[1], position[2]
		local offset = expectedOffset(line, character)
		equal(TextSync.LineCharToOffset(text, line, character), offset, "sparse line-to-byte boundary")
		local foundLine, foundCharacter = TextSync.OffsetToLineChar(text, offset)
		assert(foundLine == line and foundCharacter == character, "sparse byte-to-line boundary")
	end
	local startOffset, endOffset = expectedOffset(129, 7), expectedOffset(257, 2)
	local startLine, startCharacter, endLine, endCharacter = TextSync.OffsetsToLineChars(text, startOffset, endOffset)
	assert(startLine == 129 and startCharacter == 7 and endLine == 257 and endCharacter == 2,
		"range coordinates share one sparse index")
	local reverseStartLine, reverseStartCharacter, reverseEndLine, reverseEndCharacter =
		TextSync.OffsetsToLineChars(text, endOffset, startOffset)
	assert(reverseStartLine == 257 and reverseStartCharacter == 2 and reverseEndLine == 129 and reverseEndCharacter == 7,
		"range coordinates preserve reversed offsets")

	local longText = table.concat(table.create(3000, "x"), "\n")
	local earlyStartLine, earlyStartCharacter, earlyEndLine, earlyEndCharacter =
		TextSync.OffsetsToLineChars(longText, 100, 201)
	assert(earlyStartLine == 51 and earlyStartCharacter == 1 and earlyEndLine == 101 and earlyEndCharacter == 2,
		"early edits use the linear coordinate path")
	local lateStartLine, lateStartCharacter, lateEndLine, lateEndCharacter =
		TextSync.OffsetsToLineChars(longText, 4998, #longText)
	assert(lateStartLine == 2500 and lateStartCharacter == 1 and lateEndLine == 3000 and lateEndCharacter == 2,
		"late edits use the sparse index path")
	local trailingLine, trailingCharacter = TextSync.OffsetToLineChar("a\n", 2)
	assert(TextSync.LineCharToOffset("a\n", 2, 1) == 2 and trailingLine == 2 and trailingCharacter == 1,
		"trailing empty line is indexed correctly")
end

print("TEXT SYNC TESTS PASSED")
