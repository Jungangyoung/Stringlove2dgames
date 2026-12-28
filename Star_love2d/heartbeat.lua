--[[
heartbeat.lua 1.0.0
Records where each frame's time goes in a LÖVE game (11.5 and 12), for the "Heartbeat for LÖVE" VS Code extension.

Setup: put this as the last line of main.lua, then run the game with --heartbeat:
    require("heartbeat").start()

To time a part of your own code:
    heartbeat.PushNamedScope("enemies") ... heartbeat.PopScope()
To mark a moment, and to follow a number of your own:
    heartbeat.Mark("boss appears")    heartbeat.Value("enemies", #enemies)
To see inside your functions without scopes, run the game with --heartbeat-sample instead of --heartbeat.

It does nothing unless the game is run with one of those, so it's safe to ship.
To remove it: delete this file and the start() line, and any calls to it you added.

License (zlib):
Copyright (c) 2026 Seraphine Software

This software is provided 'as-is', without any express or implied warranty. In no event will the authors be held
liable for any damages arising from the use of this software.

Permission is granted to anyone to use this software for any purpose, including commercial applications, and to alter
it and redistribute it freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not claim that you wrote the original software.
   If you use this software in a product, an acknowledgment in the product documentation would be appreciated but is
   not required.
2. Altered source versions must be plainly marked as such, and must not be misrepresented as being the original
   software.
3. This notice may not be removed or altered from any source distribution.
]]

local heartbeat = { VERSION = "1.0.0" }

local love = rawget(_G, "love")
local coroutine_running, coroutine_status = coroutine.running, coroutine.status
local collectgarbage, type = collectgarbage, type

local ROOT = "Heartbeat"   -- the scope that is the whole frame; the viewer looks for this name
local FLUSH_SECONDS = 0.2  -- how often finished frames go to the writer thread...
local FLUSH_NUMBERS = 4096 -- ...or sooner, once this many numbers are waiting
local MOST_WAITING = 200   -- batches the writer can fall behind by before frames are skipped
local LONGEST_WAIT = 2       -- seconds the writer gets to finish when the game quits
local MOST_WARNINGS = 20
local MOST_MARKS = 1000      -- in a frame
local SAMPLE_MILLISECONDS = 1
local SAMPLE_DEPTH = 32      -- functions kept of a sample's stack
local MOST_STACKS = 20000
local DEFAULT_MEGABYTES = 1024
local MAIN = {}            -- stands for "not in a coroutine"

local started = false
local recording = false
local captureOpen = false
local wantsSamples = false
local maxBytes
local outFolder
local getTime, getStats, sleep

----------------------------------------------------------------------------------------------------------------------
-- The writer thread. It has its own Lua state, so the garbage it makes never shows up in the game's memory, and the
-- game never waits for the disk. It's sent, in order: a string for each new name, { isStack = true, name, file, line,
-- name, file, line... } for each new stack, a number once (the seconds between samples), a batch of numbers (a block of
-- memory, or a table without LuaJIT's FFI), and false to finish. Names and stacks are numbered from 1 as they come.
--
-- Each record in a capture is a 4-byte big-endian length, then a MessagePack map of the frame and its scopes.
----------------------------------------------------------------------------------------------------------------------

-- A batch is [1] where it ends, then its frames. A frame is FRAME_NUMBERS numbers (endFrame), then SCOPE_NUMBERS for
-- each of its scopes (closeTop) in the order they closed, then its marks, values and samples (addExtras).
local BATCH_START, FRAME_NUMBERS, SCOPE_NUMBERS = 1, 11, 12

local WRITER = [==[
local input, output, place, inSaveDirectory, maxBytes, BATCH_START, FRAME_NUMBERS, SCOPE_NUMBERS = ...
require("love.data")
require("love.filesystem")

local floor, char, concat = math.floor, string.char, table.concat
local packValues = love.data.pack

local function text(value)
    local size = #value
    if size < 32 then return char(0xa0 + size) .. value end
    if size < 256 then return char(0xd9, size) .. value end
    if size < 65536 then return packValues("string", ">I1I2", 0xda, size) .. value end
    return packValues("string", ">I1I4", 0xdb, size) .. value
end

local function double(value)
    return packValues("string", ">I1d", 0xcb, value)
end

local smallCounts = {}
for i = 0, 127 do smallCounts[i] = char(i) end

local function count(value)
    if smallCounts[value] then return smallCounts[value] end
    if value < 0 or value ~= floor(value) or value >= 2 ^ 32 then return double(value) end
    if value < 65536 then return packValues("string", ">I1I2", 0xcd, value) end
    return packValues("string", ">I1I4", 0xce, value)
end

local function arrayStart(size)
    if size < 16 then return char(0x90 + size) end
    if size < 65536 then return packValues("string", ">I1I2", 0xdc, size) end
    return packValues("string", ">I1I4", 0xdd, size)
end

-- a scope's six doubles are packed in one go: a key, the byte that says "double", the double, the next key...
local keys = {}
local timesFormat = ">"
for i, key in ipairs({ "startTime", "endTime", "startGCMemory", "endGCMemory", "startTextureMemory", "endTextureMemory" }) do
    keys[i] = text(key) .. "\203"
    timesFormat = timesFormat .. "c" .. #keys[i] .. "d"
end
local startKey, endKey, startMemoryKey, endMemoryKey, startTextureKey, endTextureKey = unpack(keys)

local frameStart = text("frame") .. char(0x88) .. text("FPS")
local drawsKey, batchedKey = text("drawCalls"), text("drawCallsBatched")
local canvasesKey, shadersKey = text("canvasSwitches"), text("shaderSwitches")
local textureMemoryKey, memoryKey, scopesKey = text("textureMemory"), text("gcMemory"), text("scopes")
local recorderTimeKey = text("recorderTime")

local names, nameFields, parentFields = {}, {}, {} -- each name, as it's written by itself and as a scope's fields
local pieces, used = {}, 0

local function add(piece)
    used = used + 1
    pieces[used] = piece
end

local function addCount(key, value)
    if value == 0 then return 0 end
    add(key)
    add(count(value))
    return 1
end

local function addScope(batch, at)
    add("")
    local start = used -- the size of the map goes here once its fields are known
    local fields = 7
    add(nameFields[batch[at + 1]])
    if batch[at + 2] ~= 0 then
        add(parentFields[batch[at + 2]])
        fields = 8
    end
    add(packValues("string", timesFormat, startKey, batch[at + 3], endKey, batch[at + 4], startMemoryKey, batch[at + 5],
        endMemoryKey, batch[at + 6], startTextureKey, batch[at + 7], endTextureKey, batch[at + 8]))
    fields = fields + addCount(drawsKey, batch[at + 9]) + addCount(batchedKey, batch[at + 10])
        + addCount(canvasesKey, batch[at + 11]) + addCount(shadersKey, batch[at + 12])
    pieces[start] = char(0x80 + fields)
end

local STATES = { [0] = "N", "I", "C", "G", "J" }
local markStart, timeKey = char(0x82) .. text("name"), text("time")
local sampleStart, countKey, stateKey = char(0x83) .. text("stack"), text("count"), text("state")
local stackStart, framesKey = char(0x82) .. text("id"), text("frames")
local stacks, stacksWritten = {}, {}
local sampleInterval, hasWrittenInterval

local function mapStart(size)
    if size < 16 then return char(0x80 + size) end
    return packValues("string", ">I1I2", 0xde, size)
end

local sources = {} -- [file] = its lines, or false

-- What a function is called where it's written. LuaJIT only knows what it was called by, which may be "callback" or "fn".
local function definedName(file, line)
    if sources[file] == nil then
        local ok, source = pcall(love.filesystem.read, file)
        sources[file] = false
        if ok and type(source) == "string" then
            local lines = {}
            for each in (source .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = each end
            sources[file] = lines
        end
    end
    local code = sources[file] and sources[file][line]
    if not code then return nil end
    return code:match("function%s+([%w_.:]+)%s*%(") or code:match("([%a_][%w_.]*)%s*=%s*function%s*%(")
end

local function encodeStack(id, message)
    local encoded = { stackStart, count(id), framesKey, arrayStart(#message / 3) }
    for i = 1, #message, 3 do
        local name, file, line = message[i], message[i + 1], message[i + 2]
        if file and name ~= "main chunk" then name = definedName(file, line) or name end
        encoded[#encoded + 1] = char(0x80 + (name and 1 or 0) + (file and 1 or 0) + (line and 1 or 0))
        if name then encoded[#encoded + 1] = text("name") .. text(name) end
        if file then encoded[#encoded + 1] = text("file") .. text(file) end
        if line then encoded[#encoded + 1] = text("line") .. count(line) end
    end
    return concat(encoded)
end

-- Adds a frame's marks, values and samples. Returns how many fields that made, and where they end.
local function addExtras(batch, at, marks, values, samples)
    local fields = 0
    if marks > 0 then
        fields = fields + 1
        add(text("marks") .. arrayStart(marks))
        for _ = 1, marks do
            add(markStart) add(names[batch[at + 1]]) add(timeKey) add(double(batch[at + 2]))
            at = at + 2
        end
    end
    if values > 0 then
        fields = fields + 1
        add(text("values") .. mapStart(values))
        for _ = 1, values do
            add(names[batch[at + 1]]) add(count(batch[at + 2]))
            at = at + 2
        end
    end
    if samples == 0 then return fields, at end

    fields = fields + 1
    local newStacks = {}
    add(text("samples") .. arrayStart(samples))
    for _ = 1, samples do
        local id = batch[at + 1]
        add(sampleStart) add(count(id)) add(countKey) add(count(batch[at + 2])) add(stateKey) add(text(STATES[batch[at + 3]]))
        if not stacksWritten[id] then
            stacksWritten[id] = true
            newStacks[#newStacks + 1] = stacks[id]
        end
        at = at + 3
    end
    if #newStacks > 0 then
        fields = fields + 1
        add(text("stacks") .. arrayStart(#newStacks))
        for i = 1, #newStacks do add(newStacks[i]) end
    end
    if not hasWrittenInterval then
        hasWrittenInterval = true
        fields = fields + 1
        add(text("sampleInterval") .. double(sampleInterval))
    end
    return fields, at
end

-- the frame after batch[at] as a whole record, and where the next one is
local function buildRecord(batch, at)
    local scopes = batch[at + 1]
    local root = at + FRAME_NUMBERS + (scopes - 1) * SCOPE_NUMBERS -- it closes last
    local seconds = batch[root + 4] - batch[root + 3]
    used = 0
    add("") -- the size of the map goes here, as a scope's does
    add(frameStart)
    add(count(seconds > 0 and floor(1 / seconds + 0.5) or 0))
    add(drawsKey) add(count(batch[at + 2]))
    add(batchedKey) add(count(batch[at + 3]))
    add(canvasesKey) add(count(batch[at + 4]))
    add(shadersKey) add(count(batch[at + 5]))
    add(textureMemoryKey) add(double(batch[at + 6]))
    add(memoryKey) add(double(batch[at + 7]))
    add(recorderTimeKey) add(double(batch[at + 8]))
    add(scopesKey) add(arrayStart(scopes))
    for scope = 0, scopes - 1 do addScope(batch, at + FRAME_NUMBERS + scope * SCOPE_NUMBERS) end
    local extras, last = addExtras(batch, root + SCOPE_NUMBERS, batch[at + 9], batch[at + 10], batch[at + 11])
    pieces[1] = char(0x82 + extras)
    local payload = concat(pieces, "", 1, used)
    return packValues("string", ">I4", #payload) .. payload, last
end

local function openCapture()
    if inSaveDirectory then return (love.filesystem.openFile or love.filesystem.newFile)(place, "a") end
    return io.open(place, "ab")
end

local function write()
    local file = assert(openCapture())
    local written, records, isFull = 0, {}, false
    while not isFull do
        local message = input:demand()
        if message == false then break end
        if type(message) == "string" then
            names[#names + 1] = text(message)
            nameFields[#names] = text("name") .. names[#names]
            parentFields[#names] = text("parentName") .. names[#names]
        elseif type(message) == "number" then
            sampleInterval, hasWrittenInterval = message, false
        elseif type(message) == "table" and message.isStack then
            stacks[#stacks + 1] = encodeStack(#stacks + 1, message)
        else
            local batch = message
            if type(message) ~= "table" then
                batch = require("ffi").cast("double*", message:getFFIPointer()) - 1 -- counted from 1, as a table is
            end
            local at, last, recordCount = BATCH_START, batch[1], 0
            while at < last do
                local record, after = buildRecord(batch, at)
                isFull = written + #record > maxBytes
                if isFull then break end
                recordCount = recordCount + 1
                records[recordCount] = record
                written = written + #record
                at = after
            end
            assert(file:write(concat(records, "", 1, recordCount)))
            assert(file:flush())
        end
    end
    file:close()
    if isFull then
        output:push(("the capture reached its limit of %g MB, so recording has stopped"):format(maxBytes / 1024 ^ 2))
    end
end

-- an error here must never reach the game
local ok, problem = pcall(write)
if not ok then output:push("recording has stopped: " .. tostring(problem)) end
]==]

----------------------------------------------------------------------------------------------------------------------
-- Finished frames wait in a buffer of plain numbers until they're handed to the writer. Nothing here makes garbage
-- per scope: the buffer is a block of memory through the FFI where there is one, and a reused table where not.
----------------------------------------------------------------------------------------------------------------------

local writer, toWriter, fromWriter
local ffi, buffer, bufferData
local capacity, used = 0, BATCH_START
local tableLength = 0 -- how far the table has been filled
local lastFlush = 0
local nameIds, names, nameCount = {}, {}, 0

local function findFFI()
    local hasFFI, library = pcall(require, "ffi")
    if not hasFFI or type(library) ~= "table" then return nil end
    local works = pcall(function()
        local data = love.data.newByteData(8)
        local numbers = library.cast("double*", data:getFFIPointer())
        numbers[0] = 0.5
        assert(numbers[0] == 0.5)
    end)
    return works and library or nil
end

local function newBuffer(size)
    capacity = size
    bufferData = love.data.newByteData(size * 8)
    buffer = ffi.cast("double*", bufferData:getFFIPointer()) - 1 -- counted from 1, as a table is
end

-- Makes sure there's room for this many more numbers.
local function reserve(count)
    if used + count <= capacity then return end
    local before, beforeData = buffer, bufferData
    newBuffer(math.max(capacity * 2, used + count))
    ffi.copy(buffer + 1, before + 1, used * 8)
    beforeData:release()
end

local function flush(now)
    lastFlush = now
    if used == BATCH_START then return end
    buffer[1] = used
    if ffi then
        toWriter:push(bufferData)
        bufferData:release() -- the writer has its own hold on it
        newBuffer(capacity)
    else
        for i = used + 1, tableLength do buffer[i] = nil end -- pushing copies the whole table, so what's left of a longer one goes
        tableLength = used
        toWriter:push(buffer)
    end
    used = BATCH_START
end

----------------------------------------------------------------------------------------------------------------------
-- The open scopes, one entry each in every list. isPushed: opened by PushNamedScope, so PopScope may close it. The
-- others are closed by the call that opened them. owner is the coroutine it was opened in.
----------------------------------------------------------------------------------------------------------------------

local depth = 0
local serial = 0
local calling = false -- for the samples: what a wrapper has just called. If it's one of LÖVE's own it isn't in the stack
local openId, openSerial, isPushed, owner = {}, {}, {}, {}
local startTime, startMemory, startTexture = {}, {}, {}
local startDraws, startBatched, startCanvases, startShaders = {}, {}, {}, {}

-- coroutine -> how many of its pushed scopes were closed for it, and so how many PopScope calls to let pass
local alreadyClosed = setmetatable({}, { __mode = "k" })

-- LÖVE sets the draw counts back to zero in present(), and a frame is stored after it. So a frame's counts are the
-- highest seen by any of its scopes; the last look is as the love.graphics.present scope opens.
local stats = { drawcalls = 0, drawcallsbatched = 0, canvasswitches = 0, shaderswitches = 0, texturememory = 0 }
local frameDraws, frameBatched, frameCanvases, frameShaders = 0, 0, 0, 0
local frameStart, frameScopes, framePresents = 0, 0, 0

local warned, warnings = {}, 0
local function warn(key, message)
    if warned[key] or warnings >= MOST_WARNINGS then return end
    warned[key] = true
    warnings = warnings + 1
    print("heartbeat: " .. message)
end

local function describe(at)
    return at == 1 and "the frame" or '"' .. names[openId[at]] .. '"'
end

local function readStats()
    getStats(stats)
    if stats.drawcalls > frameDraws then frameDraws = stats.drawcalls end
    if stats.drawcallsbatched > frameBatched then frameBatched = stats.drawcallsbatched end
    if stats.canvasswitches > frameCanvases then frameCanvases = stats.canvasswitches end
    if stats.shaderswitches > frameShaders then frameShaders = stats.shaderswitches end
end

local function newName(name)
    name = tostring(name)
    if nameIds[name] then return nameIds[name] end
    nameCount = nameCount + 1
    nameIds[name] = nameCount
    names[nameCount] = name
    toWriter:push(name)
    return nameCount
end

-- Returns a number that tells this scope from any other, for closeScope.
local function openScope(name, pushed, thread)
    local id = nameIds[name] or newName(name)
    calling = false
    depth = depth + 1
    serial = serial + 1
    openId[depth], openSerial[depth], isPushed[depth], owner[depth] = id, serial, pushed, thread
    readStats()
    startDraws[depth], startBatched[depth] = stats.drawcalls, stats.drawcallsbatched
    startCanvases[depth], startShaders[depth] = stats.canvasswitches, stats.shaderswitches
    startTexture[depth] = stats.texturememory / 1048576
    startMemory[depth] = collectgarbage("count") / 1024
    startTime[depth] = getTime() -- last, so this function's own time isn't in it
    return serial
end

-- how many were made since the scope opened. One that has present() inside it can't say
local function made(now, before)
    return now > before and now - before or 0
end

local function closeTop()
    local endTime = getTime() -- first, for the same reason
    local endMemory = collectgarbage("count") / 1024
    readStats()
    if used + SCOPE_NUMBERS > capacity then reserve(SCOPE_NUMBERS) end
    local numbers, at = buffer, used
    numbers[at + 1] = openId[depth]
    numbers[at + 2] = depth > 1 and openId[depth - 1] or 0
    numbers[at + 3] = startTime[depth]
    numbers[at + 4] = endTime
    numbers[at + 5] = startMemory[depth]
    numbers[at + 6] = endMemory
    numbers[at + 7] = startTexture[depth]
    numbers[at + 8] = stats.texturememory / 1048576
    numbers[at + 9] = made(stats.drawcalls, startDraws[depth])
    numbers[at + 10] = made(stats.drawcallsbatched, startBatched[depth])
    numbers[at + 11] = made(stats.canvasswitches, startCanvases[depth])
    numbers[at + 12] = made(stats.shaderswitches, startShaders[depth])
    used = at + SCOPE_NUMBERS
    frameScopes = frameScopes + 1
    depth = depth - 1
end

-- Closes the innermost scope because something around it is ending. isExpected: it's no mistake of the game's.
local function closeLeftOver(isExpected)
    if isPushed[depth] then
        local thread = owner[depth]
        if isExpected or thread ~= MAIN and coroutine_status(thread) == "suspended" then
            alreadyClosed[thread] = (alreadyClosed[thread] or 0) + 1
        else
            warn("open " .. names[openId[depth]], ("scope %s was still open when %s ended. Is a PopScope() missing, or "
                .. "skipped by a return or an error?"):format(describe(depth), describe(depth - 1)))
        end
    end
    closeTop()
end

-- Scopes have to nest in time, so one left open by a coroutine that has yielded ends as soon as anything else opens or
-- closes a scope. The coroutine's own PopScope, later, is let pass.
local function closeYielded(thread)
    while depth > 1 and owner[depth] ~= thread and owner[depth] ~= MAIN do
        local status = coroutine_status(owner[depth])
        if status ~= "suspended" and status ~= "dead" then return end
        closeLeftOver(false)
    end
end

local function closeScope(at, id)
    if at > depth or openSerial[at] ~= id then return end -- its frame ended first, and closed it
    while depth > at do closeLeftOver(false) end
    closeTop()
end

----------------------------------------------------------------------------------------------------------------------
-- What recording costs the game, which each frame says. The work done once a frame and each sample are timed. Scopes,
-- marks and values are counted, at what measureCosts found one to take: timing each would double what it costs.
----------------------------------------------------------------------------------------------------------------------

local scopeCost, callCost = 0, 0 -- seconds for a push and its pop, and for a Mark or a Value
local recorderTime = 0 -- what's been timed since the last frame was stored
local frameCalls = 0 -- the frame's marks and values, kept or not

----------------------------------------------------------------------------------------------------------------------
-- Sampling: LuaJIT's own profiler interrupts the game about every millisecond, and says which functions it's in.
--
-- A stack is counted by which functions it goes through, not which lines, so all the samples in a function add up to one
-- entry, and its line is where the function starts. LuaJIT gives a stack as text, with the lines reached (without making
-- garbage, once it has been seen), so what each text means is worked out once and then looked up.
--
-- This file's functions are left out of the stacks they pass through. Time in the recorder itself is a function of its
-- own, inside whatever called it.
----------------------------------------------------------------------------------------------------------------------

local OWN_SOURCE = debug.getinfo(1, "S").source
local OWN_NAME = "(heartbeat.lua recording)"
local STATE_NUMBERS = { N = 0, I = 1, C = 2, G = 3, J = 4 } -- as STATES above

local profiler
local frameThread -- the coroutine that runs the main loop
local mainThread -- LuaJIT's main one, which only a sample can say
local loopStack -- { frames, id } of the main loop's function and nothing else
local functionNames = setmetatable({}, { __mode = "k" }) -- for those with no name where they're written
local isLoop = setmetatable({}, { __mode = "k" }) -- the wrappers around the main loop: what's outside them isn't kept
local definitionNames = {}
local stacksByText, textCount = {}, 0 -- [the main loop's stack, when in another coroutine][this one's] = { frames, isOwn, id }
local stackIds, stackCount, newStacks = {}, 0, {}
local sampleCounts, samplesTaken, sampleKinds = {}, {}, 0 -- [stack id * 5 + state], and which of them aren't zero
local isCollecting, ownSamples, hasSamples = false, 0, false
local onSample -- instead of all that, while it's set
local samplingSince, allSamples = nil, 0 -- every one there has been, used or not
local isOnWindows, frameShift = false, 0
local firstFrameTime

-- frames: { name, file, line, name, file, line... }, innermost first, false for what isn't known
local function stackIdOf(frames)
    local message, key = { isStack = true }, {}
    for i = #frames - 2, 1, -3 do
        local name, file, line = frames[i], frames[i + 1], frames[i + 2]
        message[#message + 1] = name
        message[#message + 1] = file
        message[#message + 1] = line
        key[#key + 1] = file and file .. ":" .. line or tostring(name)
    end
    key = table.concat(key, "\n")
    if not stackIds[key] then
        stackCount = stackCount + 1
        stackIds[key] = stackCount
        newStacks[#newStacks + 1] = message
    end
    return stackIds[key]
end

local function addFrame(frames, name, file, line)
    local size = #frames
    frames[size + 1], frames[size + 2], frames[size + 3] = name, file, line
end

local function describeFunction(frames, info)
    local name = functionNames[info.func] or info.name or false
    if info.what == "C" then return addFrame(frames, name or "C function", false, false) end
    if info.what == "main" then name = "main chunk" end
    local file = info.source:sub(1, 1) == "@" and info.source:sub(2) or info.short_src
    local line = math.max(info.linedefined, 1)
    local definition = file .. ":" .. line
    if functionNames[info.func] or not definitionNames[definition] then definitionNames[definition] = name end
    addFrame(frames, definitionNames[definition], file, line)
end

local function describeStack(thread)
    local frames, isOwn, isInLua = {}, false, false
    local threads = { thread, thread ~= frameThread and frameThread or nil }
    for _, each in ipairs(threads) do
        for level = 0, SAMPLE_DEPTH - 1 do
            local info = debug.getinfo(each, level, "Snf")
            if not info then break end
            if info.source ~= OWN_SOURCE then
                if #frames < SAMPLE_DEPTH * 3 then describeFunction(frames, info) end
                isInLua = isInLua or info.what ~= "C"
            elseif not isInLua and not isOwn then
                isOwn = true
                frames = { OWN_NAME, false, false } -- and not the C function it was calling
            end
            if isLoop[info.func] then break end
        end
    end
    if #frames == 0 then addFrame(frames, "(main loop)", false, false) end
    return { isOwn = isOwn, frames = frames }
end

local function describeCall(stack, name)
    local frames = { name }
    for i = 2, #stack.frames do frames[i] = stack.frames[i] end
    return { frames = frames }
end

local function countSamples(id, state, count)
    local kind = id * 5 + state
    local before = sampleCounts[kind] or 0
    if before == 0 then
        sampleKinds = sampleKinds + 1
        samplesTaken[sampleKinds] = kind
    end
    sampleCounts[kind] = before + count
end

local function addSample(thread, count, state)
    if depth == 0 then return end -- between frames, where all there is to see is this file
    local text = profiler.dumpstack(thread, "pl;", SAMPLE_DEPTH)
    local outerText = ""
    if thread ~= frameThread and frameThread then outerText = profiler.dumpstack(frameThread, "pl;", SAMPLE_DEPTH) end
    local stacks = stacksByText[outerText]
    if not stacks then
        stacks = {}
        stacksByText[outerText] = stacks
    end
    local stack = stacks[text]
    if not stack then
        if textCount >= MOST_STACKS then
            return countSamples(stackIdOf({ "(too many different stacks)", false, false }), STATE_NUMBERS[state], count)
        end
        textCount = textCount + 1
        stack = describeStack(thread)
        stacks[text] = stack
    end
    if stack.isOwn and #stack.frames == 3 and loopStack then
        stack = loopStack -- the time was in the last thing the main loop did, which in LÖVE's is to sleep
    elseif stack.isOwn and calling and state == "C" then
        stack.calls = stack.calls or {}
        stack.calls[calling] = stack.calls[calling] or describeCall(stack, calling)
        stack = stack.calls[calling]
    end
    stack.id = stack.id or stackIdOf(stack.frames) -- now, so stacks are numbered in the order they're first counted
    countSamples(stack.id, STATE_NUMBERS[state], count)
end

-- What LuaJIT calls: between any two instructions of the game or of this file, so it touches nothing but what's above.
-- An error out of it would end the game's process.
local function takeSample(thread, count, state)
    allSamples = allSamples + count
    if onSample then return onSample(thread, count) end
    local start = getTime()
    hasSamples = true
    if isCollecting or not pcall(addSample, thread, count, state) then ownSamples = ownSamples + count end
    recorderTime = recorderTime + (getTime() - start)
end

-- LuaJIT has one profiler for everyone, and starting it stops the one before. This finds the function it calls now.
local function runningProfiler()
    if not debug.getregistry then return nil end
    for key, value in pairs(debug.getregistry()) do
        if type(key) == "number" and key < 0 and key > -1e-300 and type(value) == "function" then return value end
    end
end

-- Measures how long there really is between samples: Windows makes a millisecond nearly two, and Linux may make it four.
-- It varies as the game runs, so this is only for the first frames: endFrame sends the average so far.
local function measureInterval()
    local first, last, counted = nil, nil, 0
    onSample = function(thread, count)
        last = getTime()
        if first then counted = counted + count else first = last end
        mainThread = thread
    end
    local start = getTime()
    while counted < 25 and getTime() - start < 0.2 do end
    onSample = nil
    if coroutine_running() then mainThread = nil end
    return counted > 0 and (last - first) / counted or SAMPLE_MILLISECONDS / 1000
end

local function ignoreSample() end

-- Windows wakes threads on the ticks of one clock. LÖVE's loop sleeps for a moment every frame, so each frame would
-- start with a sample, and the ones after it would always come at the same places in it. This has each frame start a
-- different part of a tick later, so that they come everywhere.
local function shiftFrame(start)
    frameShift = (frameShift + 0.618034) % 1 -- the golden ratio spreads them evenly
    onSample = ignoreSample
    while getTime() - start < frameShift * 0.001 do end
    onSample = nil
end

local function startSampling()
    local hasProfiler, library = pcall(require, "jit.profile")
    if not hasProfiler or type(library) ~= "table" or not library.dumpstack then
        print("heartbeat: this LÖVE can't take samples, so only scopes are recorded")
    elseif runningProfiler() then
        print("heartbeat: another profiler is running, so no samples are taken, and only scopes are recorded")
    else
        profiler = library
        samplingSince, allSamples = getTime(), 0
        profiler.start("li" .. SAMPLE_MILLISECONDS, takeSample) -- l: compiled code can be interrupted at every line
        toWriter:push(measureInterval())
        isOnWindows = love.system.getOS() == "Windows"
    end
end

local function stopSampling()
    if profiler and runningProfiler() == takeSample then profiler.stop() end
    profiler = nil
end

----------------------------------------------------------------------------------------------------------------------
-- Marks and values
----------------------------------------------------------------------------------------------------------------------

local frameNumber = 0
local markCount, markIds, markTimes = 0, {}, {}
local valueCount, valueIds, valueNumbers = 0, {}, {}
local valuePlaces, valueFrames = {}, {} -- by name: where this frame's is, if there's one in this frame

-- Puts the frame's marks, values and samples after its scopes, and returns how many there are of each.
local function addExtras()
    isCollecting = true
    if ownSamples > 0 then
        countSamples(stackIdOf({ OWN_NAME, false, false }), STATE_NUMBERS.I, ownSamples)
        ownSamples = 0
    end
    for i = 1, #newStacks do
        toWriter:push(newStacks[i])
        newStacks[i] = nil
    end
    local samples = sampleKinds
    reserve(markCount * 2 + valueCount * 2 + samples * 3)
    local numbers, at = buffer, used
    for i = 1, markCount do
        numbers[at + 1], numbers[at + 2] = markIds[i], markTimes[i]
        at = at + 2
    end
    for i = 1, valueCount do
        numbers[at + 1], numbers[at + 2] = valueIds[i], valueNumbers[i]
        at = at + 2
    end
    for i = 1, samples do
        local kind = samplesTaken[i]
        local state = kind % 5
        numbers[at + 1], numbers[at + 2], numbers[at + 3] = (kind - state) / 5, sampleCounts[kind], state
        sampleCounts[kind] = 0
        at = at + 3
    end
    used, sampleKinds = at, 0
    isCollecting = false
    return markCount, valueCount, samples
end

----------------------------------------------------------------------------------------------------------------------
-- Frames
----------------------------------------------------------------------------------------------------------------------

local openCapture, installCallbacks, stopRecording
local callbackDepth = { ["love.update"] = 0, ["love.draw"] = 0 }

local function beginFrame()
    if not captureOpen and not openCapture() then return end
    local start = getTime()
    installCallbacks()
    reserve(FRAME_NUMBERS)
    frameStart = used
    for i = used + 1, used + FRAME_NUMBERS do buffer[i] = 0 end
    used = used + FRAME_NUMBERS
    frameDraws, frameBatched, frameCanvases, frameShaders = 0, 0, 0, 0
    frameScopes, framePresents, frameCalls = 0, 0, 0
    frameNumber = frameNumber + 1
    markCount, valueCount = 0, 0
    callbackDepth["love.update"], callbackDepth["love.draw"] = 0, 0
    frameThread = coroutine_running() or mainThread
    if profiler and isOnWindows then shiftFrame(start) end
    recorderTime = recorderTime + (getTime() - start)
    openScope(ROOT, false, coroutine_running() or MAIN)
end

local function discardFrame()
    tableLength = math.max(tableLength, used)
    used = frameStart
    depth = 0
end

local function endFrame(isExpected)
    while depth > 1 do closeLeftOver(isExpected) end
    closeTop()
    local start = getTime()
    local marks, values, samples = addExtras()
    local numbers, at = buffer, frameStart
    numbers[at + 1] = frameScopes
    numbers[at + 2], numbers[at + 3] = frameDraws, frameBatched
    numbers[at + 4], numbers[at + 5] = frameCanvases, frameShaders
    numbers[at + 6] = stats.texturememory / 1048576
    numbers[at + 7] = collectgarbage("count") / 1024
    numbers[at + 9], numbers[at + 10], numbers[at + 11] = marks, values, samples
    local stored = getTime()
    numbers[at + 8] = recorderTime + (stored - start) + frameScopes * scopeCost + frameCalls * callCost

    if toWriter:getCount() > MOST_WAITING then
        discardFrame()
        warn("slow", "frames are being made faster than they can be written, so some are left out")
    end
    if profiler and not hasSamples and stored - firstFrameTime > 2 then
        warn("no samples", "no samples are arriving. Is a profiler running in one of the game's threads?")
    end
    if used >= FLUSH_NUMBERS or stored - lastFlush >= FLUSH_SECONDS then
        if profiler and allSamples > 0 then toWriter:push((stored - samplingSince) / allSamples) end
        flush(stored)
        local problem = fromWriter:pop()
        if problem then
            print("heartbeat: " .. problem)
            stopRecording(true)
        end
    end
    recorderTime = getTime() - stored -- handing this frame over is in the next one's
end

----------------------------------------------------------------------------------------------------------------------
-- Catching the game's callbacks
--
-- love.run is wrapped, not replaced, so a game's own one still works: each call of the function it returns is a
-- frame. An old-style love.run that loops inside itself never returns one; then a frame ends with each present().
--
-- love.update and love.draw are looked at again at the start of every frame, after every event and after love.update,
-- and wrapped if they've changed. A wrapper only ever calls the function it was made for, and does nothing when it's
-- called from inside another one, so a library that keeps the old callback and calls it from its own is fine.
--
-- Input callbacks are timed where LÖVE hands out events (love.handlers), so the game can swap those freely.
----------------------------------------------------------------------------------------------------------------------

local replaced = {} -- [table] = { [key] = { original, wrapper } }, to put back at the end
local isWrapper = setmetatable({}, { __mode = "k" })
local currentWrapper = {}

local function replace(holder, key, wrapper)
    replaced[holder] = replaced[holder] or {}
    replaced[holder][key] = { original = holder[key], wrapper = wrapper }
    holder[key] = wrapper
end

local function putBack()
    for holder, entries in pairs(replaced) do
        for key, entry in pairs(entries) do
            if holder[key] == entry.wrapper then holder[key] = entry.original end
        end
    end
    replaced = {}
end

local watchCallback

local function endCallback(at, id, ...)
    closeScope(at, id)
    if recording then
        watchCallback("update", "love.update")
        watchCallback("draw", "love.draw")
    end
    return ...
end

local function wrapCallback(callback, scope)
    local function wrapper(...)
        if depth == 0 then return callback(...) end
        local outer = callbackDepth[scope]
        if outer > 0 and outer <= depth and names[openId[outer]] == scope then return callback(...) end
        local thread = coroutine_running() or MAIN
        closeYielded(thread)
        local id = openScope(scope, false, thread)
        callbackDepth[scope] = depth
        return endCallback(depth, id, callback(...))
    end
    isWrapper[wrapper] = true
    functionNames[callback] = scope
    return wrapper
end

function watchCallback(name, scope)
    local callback = love[name]
    if callback == currentWrapper[name] or type(callback) ~= "function" then return end
    if isWrapper[callback] then -- a library has put back what it found
        currentWrapper[name] = callback
        return
    end
    currentWrapper[name] = wrapCallback(callback, scope)
    replace(love, name, currentWrapper[name])
end

local function wrapHandler(name, handler)
    local scope = "love." .. name
    return function(...)
        if depth == 0 or love[name] == nil then return handler(...) end
        local thread = coroutine_running() or MAIN
        closeYielded(thread)
        local id = openScope(scope, false, thread)
        return endCallback(depth, id, handler(...))
    end
end

-- Finishes the capture before LÖVE shows its error screen. The game's error handler is called from the end of this
-- one, so it finds the same traceback as without it.
local function watchErrorHandler()
    local name = love.errorhandler and "errorhandler" or "errhand"
    local handler = love[name]
    if type(handler) ~= "function" or handler == currentWrapper.error then return end
    currentWrapper.error = function(...)
        pcall(stopRecording, false)
        return handler(...)
    end
    replace(love, name, currentWrapper.error)
end

local areHandlersWrapped = false
function installCallbacks()
    watchCallback("update", "love.update")
    watchCallback("draw", "love.draw")
    watchErrorHandler()
    if areHandlersWrapped or type(love.handlers) ~= "table" then return end
    areHandlersWrapped = true
    for name, handler in pairs(love.handlers) do
        if type(name) == "string" and type(handler) == "function" then
            replace(love.handlers, name, wrapHandler(name, handler))
        end
    end
end

-- fn timed as a scope whoever calls it, then after(where the scope is, its number, what fn returned)
local function wrapFunction(holder, key, scope, after)
    if type(holder) ~= "table" or type(holder[key]) ~= "function" then return end
    local fn = holder[key]
    replace(holder, key, function(...)
        if not recording then return fn(...) end
        if depth == 0 then return after(1, -1, fn(...)) end
        local thread = coroutine_running() or MAIN
        closeYielded(thread)
        local id = openScope(scope, false, thread)
        calling = scope
        return after(depth, id, fn(...))
    end)
end

local function endCall(at, id, ...)
    calling = false
    closeScope(at, id)
    return ...
end

local stepsRunning = 0 -- calls under way of the function love.run returned: LÖVE 12 can make one inside another
local framesEndAtPresent = true -- until love.run has returned its function

local function hasOnlyPushedScopes()
    for i = 2, depth do
        if not isPushed[i] then return false end
    end
    return depth > 0
end

local function endPresent(at, id, ...)
    calling = false
    closeScope(at, id)
    framePresents = framePresents + 1
    -- a second one in a frame, and not from inside a callback: love.run's function has a loop of its own
    if framePresents > 1 and not framesEndAtPresent then framesEndAtPresent = hasOnlyPushedScopes() end
    if recording and framesEndAtPresent then
        if depth > 0 then endFrame(true) end
        if recording then beginFrame() end
    end
    return ...
end

local function endStep(result, ...)
    stepsRunning = stepsRunning - 1
    if recording and depth > 0 then
        endFrame(stepsRunning > 0 or result ~= nil)
        if recording and stepsRunning > 0 then beginFrame() end
    end
    if result then stopRecording(false) end -- the game is quitting
    return result, ...
end

local function wrapStep(step)
    local function wrapper(...)
        if not recording then return step(...) end
        if stepsRunning > 0 then
            if depth > 0 then endFrame(true) end
        else
            if depth > 0 then discardFrame() end -- began with a present() in love.load: not a frame of the game
            framesEndAtPresent = false
        end
        stepsRunning = stepsRunning + 1
        if recording then beginFrame() end
        return endStep(step(...))
    end
    functionNames[step] = "love.run"
    isLoop[wrapper] = true
    loopStack = { frames = {} }
    describeFunction(loopStack.frames, debug.getinfo(step, "Sf"))
    return wrapper
end

local function endRun(step, ...)
    if type(step) == "function" then return wrapStep(step), ... end
    stopRecording(false) -- it had a loop of its own, and the game is quitting
    return step, ...
end

isLoop[endStep], isLoop[endRun] = true, true -- called from the end of the wrappers, and so in their place

-- Gives the writer time for the last few frames. It mustn't keep the game from closing, however slow the disk is, and
-- Thread:wait would.
local function waitForWriter()
    local start = getTime()
    while writer:isRunning() and getTime() - start < LONGEST_WAIT do sleep(0.001) end
    local problem = fromWriter:pop()
    if writer:isRunning() then
        problem = "the disk is taking too long, so the last frames may be missing from the capture"
    end
    if problem then print("heartbeat: " .. problem) end
end

function stopRecording(isWriterGone)
    if not recording then return end
    recording = false
    stopSampling()
    if captureOpen and not isWriterGone then
        if depth > 0 then endFrame(true) end
        flush(0)
        toWriter:push(false)
        waitForWriter()
    end
    depth = 0
    putBack()
end

----------------------------------------------------------------------------------------------------------------------
-- The capture's file
----------------------------------------------------------------------------------------------------------------------

-- Makes an empty file in a folder and returns its path, or nil if it can't be written there. (On Windows io.open can't
-- open a path with letters like é in it. LÖVE 12's openNativeFile can, but the viewer couldn't read the file meanwhile.)
local function createInFolder(folder, name)
    for attempt = 1, 99 do
        local path = folder .. "/" .. name .. (attempt > 1 and "_" .. attempt or "") .. ".heartbeat"
        local existing = io.open(path, "rb")
        if not existing then
            local file = io.open(path, "wb")
            if file then file:close() end
            return file and path or nil
        end
        existing:close()
    end
end

local function createInSaveDirectory(name)
    for attempt = 1, 99 do
        local file = name .. (attempt > 1 and "_" .. attempt or "") .. ".heartbeat"
        if not love.filesystem.getInfo(file) then
            return love.filesystem.write(file, "") and file or nil
        end
    end
end

local DESKTOP = { Windows = true, ["OS X"] = true, macOS = true, Linux = true }

-- Returns the capture's path, or its name in the save directory and true. Lua can't make a folder in the game's own
-- directory, so captures only go there when there's a "captures" folder already.
local function createCapture()
    local name = os.date("%Y-%m-%d_%H%M%S")
    if outFolder then
        local path = createInFolder(outFolder, name)
        if path then return path, false end
        print("heartbeat: can't write to " .. outFolder)
    end
    if DESKTOP[love.system.getOS()] and not love.filesystem.isFused() then
        local path = createInFolder(love.filesystem.getSource():gsub("\\", "/") .. "/captures", name)
        if path then return path, false end
    end
    return createInSaveDirectory(name), true
end

-- Times a push and its pop, and a Mark or a Value, as they'll run in the game: the best of a few short batches, after
-- enough of them for LuaJIT to have compiled what it's going to.
local function measureCosts()
    isCollecting = true
    frameStart = used
    openScope(ROOT, false, coroutine_running() or MAIN)
    scopeCost, callCost = math.huge, math.huge
    for _ = 1, 20 do
        local start = getTime()
        for _ = 1, 50 do
            heartbeat.PushNamedScope(ROOT)
            heartbeat.PopScope()
        end
        local between = getTime()
        for _ = 1, 25 do
            heartbeat.Mark(ROOT)
            heartbeat.Value(ROOT, 1)
        end
        scopeCost = math.min(scopeCost, (between - start) / 50)
        callCost = math.min(callCost, (getTime() - between) / 50)
        tableLength = math.max(tableLength, used)
        used, markCount = frameStart, 0
    end
    depth, ownSamples, recorderTime = 0, 0, 0
    isCollecting = false
end

function openCapture()
    local ok, place, inSaveDirectory = pcall(createCapture)
    local problem = not ok and place or not place and "there's nowhere to write to"
    if not problem then
        ok, problem = pcall(function()
            toWriter, fromWriter = love.thread.newChannel(), love.thread.newChannel()
            writer = love.thread.newThread(WRITER)
            writer:start(toWriter, fromWriter, place, inSaveDirectory, maxBytes, BATCH_START, FRAME_NUMBERS, SCOPE_NUMBERS)
        end)
    end
    if problem then
        print("heartbeat: can't record: " .. tostring(problem))
        stopRecording(true)
        return false
    end
    print("heartbeat: recording to " .. (inSaveDirectory and love.filesystem.getSaveDirectory() .. "/" or "") .. place)
    captureOpen = true
    ffi = findFFI()
    if ffi then
        newBuffer(FLUSH_NUMBERS * 2)
    else
        buffer, capacity = { 0 }, math.huge
    end
    if wantsSamples then startSampling() end
    measureCosts()
    lastFlush = getTime()
    firstFrameTime = lastFlush
    return true
end

----------------------------------------------------------------------------------------------------------------------
-- For the game to call. Each works as heartbeat.Name(...) and as heartbeat:Name(...). With no recording, each does
-- nothing, or only calls the function it's given.
----------------------------------------------------------------------------------------------------------------------

-- Starts timing a part of the frame, until PopScope. Scopes can go inside each other.
function heartbeat.PushNamedScope(name, methodName)
    if not recording then return end
    if name == heartbeat then name = methodName end
    local thread = coroutine_running() or MAIN
    if depth == 0 then -- before the first frame, so there's nothing for it to be in
        alreadyClosed[thread] = (alreadyClosed[thread] or 0) + 1
        return
    end
    if owner[depth] ~= thread then closeYielded(thread) end
    openScope(name, true, thread)
end

-- Ends the scope that PushNamedScope last started.
function heartbeat.PopScope()
    if not recording then return end
    local thread = coroutine_running() or MAIN
    if depth > 0 then
        if owner[depth] ~= thread then closeYielded(thread) end
        if isPushed[depth] and owner[depth] == thread then
            closeTop()
            return
        end
    end
    local closed = alreadyClosed[thread]
    if closed and closed > 0 then
        alreadyClosed[thread] = closed - 1
    elseif depth > 0 then
        warn("extra " .. names[openId[depth]], ("PopScope() in %s has no PushNamedScope() to end"):format(describe(depth)))
    end
end

local function callInScope(name, fn, ...)
    if depth == 0 then return fn(...) end
    local thread = coroutine_running() or MAIN
    if owner[depth] ~= thread then closeYielded(thread) end
    local id = openScope(name, false, thread)
    calling = name
    return endCall(depth, id, fn(...))
end

local function withNamedScope(name, fn, ...)
    if not recording then return fn(...) end
    return callInScope(name, fn, ...)
end

-- Calls fn(...) as a scope, and returns what it returns.
function heartbeat.WithNamedScope(name, fn, ...)
    if name == heartbeat then return withNamedScope(fn, ...) end
    return withNamedScope(name, fn, ...)
end

-- Returns a function that does what fn does, as a scope:  enemy.draw = heartbeat.Scoped("enemy.draw", enemy.draw)
function heartbeat.Scoped(name, fn, methodFn)
    if name == heartbeat then name, fn = fn, methodFn end
    if started and not recording then return fn end
    return function(...)
        if not recording then return fn(...) end
        return callInScope(name, fn, ...)
    end
end

-- Marks this moment in the capture, by name.
function heartbeat.Mark(name, methodName)
    if not recording or depth == 0 then return end
    if name == heartbeat then name = methodName end
    frameCalls = frameCalls + 1
    if markCount >= MOST_MARKS then
        warn("marks", ("only the first %d marks in a frame are kept"):format(MOST_MARKS))
        return
    end
    markCount = markCount + 1
    markIds[markCount], markTimes[markCount] = nameIds[name] or newName(name), getTime()
end

-- Records a number of the game's own for this frame. The last one with a name is the one that's kept.
function heartbeat.Value(name, number, methodNumber)
    if not recording or depth == 0 then return end
    if name == heartbeat then name, number = number, methodNumber end
    if type(number) ~= "number" or number ~= number or number == math.huge or number == -math.huge then
        warn("value", ('Value("%s") needs a number, and got %s'):format(tostring(name), tostring(number)))
        return
    end
    frameCalls = frameCalls + 1
    local id = nameIds[name] or newName(name)
    if valueFrames[id] ~= frameNumber then
        valueCount = valueCount + 1
        valueFrames[id], valuePlaces[id], valueIds[valueCount] = frameNumber, valueCount, id
    end
    valueNumbers[valuePlaces[id]] = number
end

function heartbeat.IsRecording()
    return recording
end

local function readArguments()
    local isAsked, isSampling, folder = false, false, nil
    local arguments = love.rawGameArguments or rawget(_G, "arg")
    if type(arguments) ~= "table" then return false, false end
    for _, argument in pairs(arguments) do
        if argument == "--heartbeat" then
            isAsked = true
        elseif argument == "--heartbeat-sample" then
            isAsked, isSampling = true, true
        elseif type(argument) == "string" and argument:sub(1, 16) == "--heartbeat-out=" then
            folder = argument:sub(17):gsub("\\", "/"):gsub("(.)/+$", "%1")
        end
    end
    return isAsked, isSampling, folder ~= "" and folder or nil
end

-- Call it once, as the last line of main.lua. Options, none of them needed:
--   record        true to record without --heartbeat
--   sample        true to take samples whenever it's recording, as --heartbeat-sample does
--   maxMegabytes  how big a capture may get before recording stops (1024)
-- Returns whether it's recording.
function heartbeat.start(options, methodOptions)
    if options == heartbeat then options = methodOptions end
    if started or not love then return recording end
    started = true
    options = options or {}
    local isAsked, isSampling, folder = readArguments()
    if not isAsked and not options.record then return false end

    local hasModules = pcall(function()
        for _, name in ipairs({ "data", "filesystem", "graphics", "system", "thread", "timer" }) do require("love." .. name) end
    end)
    if not hasModules or love.system.getOS() == "Web" then
        print("heartbeat: can't record here")
        return false
    end
    getTime, getStats, sleep = love.timer.getTime, love.graphics.getStats, love.timer.sleep
    maxBytes = (options.maxMegabytes or DEFAULT_MEGABYTES) * 1024 ^ 2
    outFolder = folder
    wantsSamples = isSampling or options.sample == true
    recording = true

    watchErrorHandler()
    wrapFunction(love.graphics, "present", "love.graphics.present", endPresent)
    wrapFunction(love.event, "pump", "love.event.pump", endCall)
    if type(love.run) == "function" then
        local run = love.run
        replace(love, "run", function(...)
            if not recording then return run(...) end
            return endRun(run(...))
        end)
        functionNames[run] = "love.run"
        isLoop[love.run] = true
    end
    return true
end

return heartbeat
