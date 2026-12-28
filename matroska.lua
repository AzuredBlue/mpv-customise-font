-- Read embedded ASS lines straight from a local Matroska file, without demuxing it.
-- Some muxers include subtitle block offsets in Cues. Other files use playback observations.
-- Independent of mpv. Anything missing or unexpected returns nil, so the caller can fall back.
local matroska = {}

local EBML, SEGMENT, SEEK_HEAD, INFO = 0x1A45DFA3, 0x18538067, 0x114D9B74, 0x1549A966
local TRACKS, CUES, CLUSTER = 0x1654AE6B, 0x1C53BB6B, 0x1F43B675
local BLOCK_GROUP, BLOCK, SIMPLE_BLOCK = 0xA0, 0xA1, 0xA3
local MAX_INDEX, MAX_LINE = 2 * 1024 * 1024, 64 * 1024

-- Variable-length integer. IDs keep their length marker, sizes and track numbers don't.
local function vint(data, pos, is_id)
    local first = data:byte(pos)
    if not first or first == 0 then return end
    local length, marker = 1, 128
    while first < marker do length, marker = length + 1, marker / 2 end
    if #data < pos + length - 1 then return end
    local value = is_id and first or first - marker
    for i = pos + 1, pos + length - 1 do value = value * 256 + data:byte(i) end
    return value, pos + length
end

local function uint(data, first, last)
    if last - first >= 8 then return 0 end
    local value = 0
    for i = first, last do value = value * 256 + data:byte(i) end
    return value
end

-- One iterator per buffer. The previous end offset is the control variable,
-- so even a large index needs no per-element closures or temporary tables.
local function elements(data)
    return function(limit, last)
        if last >= limit then return end
        local id, size_pos = vint(data, last + 1, true)
        if not id then return end
        local size, start = vint(data, size_pos)
        if size and size <= limit - start + 1 then return start + size - 1, id, start end
    end
end

-- Read an element's header, as id, size and position of its content
local function header(file, pos)
    if pos < 0 or pos > 2^53 or not file:seek("set", pos) then return end
    local data = file:read(12)
    if not data then return end
    local id, size_pos = vint(data, 1, true)
    if not id then return end
    local size, start = vint(data, size_pos)
    if size then return id, size, pos + start - 1 end
end

local function content(file, pos, wanted, limit)
    if not pos then return end
    local id, size, start = header(file, pos)
    if id ~= wanted or size > limit or not file:seek("set", start) then return end
    local data = file:read(size)
    if data and #data == size then return data end
end

-- Add the positions listed in a SeekHead. In some files the first one only points to a second one at the end.
local function read_seek_head(file, pos, segment, found)
    local data = content(file, pos, SEEK_HEAD, MAX_INDEX) or ""
    local next_element = elements(data)
    for last, _, first in next_element, #data, 0 do
        local target, offset
        for b, key, a in next_element, last, first - 1 do
            if key == 0x53AB then target = uint(data, a, b) end
            if key == 0x53AC then offset = uint(data, a, b) end
        end
        if target == SEEK_HEAD and offset and not found.nested then
            found.nested = true
            read_seek_head(file, segment + offset, segment, found)
        elseif target and offset and not found[target] then
            found[target] = segment + offset
        end
    end
end

-- Positions of the top-level elements, from those before the first cluster and the SeekHead
local function locate(file)
    local id, size, start = header(file, 0)
    if id ~= EBML then return end
    id, size, start = header(file, start + size)
    if id ~= SEGMENT then return end

    local segment, pos, found = start, start, {}
    for _ = 1, 32 do
        id, size, start = header(file, pos)
        if not id or id == CLUSTER then break end
        found[id] = pos
        if id == SEEK_HEAD then read_seek_head(file, pos, segment, found) end
        if found[TRACKS] and found[CUES] and found[INFO] then break end
        pos = start + size
    end
    return segment, found
end

-- Compressed tracks are rare for ASS (mkvmerge and FFmpeg don't compress them by default)
local function is_plain_track(data, number)
    local next_element = elements(data)
    for last, _, first in next_element, #data, 0 do
        local track, encoded
        for b, key, a in next_element, last, first - 1 do
            if key == 0xD7 then track = uint(data, a, b) end
            if key == 0x6D80 then encoded = true end
        end
        if track == number then return not encoded end
    end
end

-- Cues are time ordered. Discard layered starts and implausible durations before
-- allocating samples. Use layered starts only if there are too few single ones.
local function read_cues(data, number, segment, tick, duration)
    local single, shared = {}, {}
    local previous, duplicate
    local function flush()
        if previous then
            local lines = duplicate and shared or single
            lines[#lines + 1] = previous
        end
    end
    local next_element = elements(data)
    for last, id, first in next_element, #data, 0 do
        if id == 0xBB then
            local time
            for b, key, a in next_element, last, first - 1 do
                if key == 0xB3 then
                    time = uint(data, a, b) * tick
                elseif key == 0xB7 and time then
                    local track, cluster, offset, length
                    for d, field, c in next_element, b, a - 1 do
                        if field == 0xF7 then
                            track = uint(data, c, d)
                            if track ~= number then break end
                        elseif field == 0xF1 then cluster = uint(data, c, d)
                        elseif field == 0xF0 then offset = uint(data, c, d)
                        elseif field == 0xB2 then length = uint(data, c, d) * tick end
                    end
                    if track == number and cluster and offset and (not length or length >= 0.4 and length <= 9)
                        and time < duration * 0.9 then
                        if previous and previous.start == time then
                            duplicate = true
                        else
                            flush()
                            previous = { start = time, cluster = segment + cluster, offset = offset }
                            duplicate = false
                        end
                    end
                end
            end
        end
    end
    flush()
    if #single < 6 and #shared > #single then return shared end
    return single
end

-- Open the subtitle track with this track number. Close track.file when done.
function matroska.open(path, number, duration)
    local file = io.open(path, "rb")
    if not file then return end

    local segment, found = locate(file)
    local tracks = segment and content(file, found[TRACKS], TRACKS, MAX_INDEX)
    if tracks and is_plain_track(tracks, number) and found[CUES] then
        local scale = 1000000
        local info = content(file, found[INFO], INFO, MAX_INDEX) or ""
        for b, key, a in elements(info), #info, 0 do
            if key == 0x2AD7B1 then scale = uint(info, a, b) end
        end
        local index = content(file, found[CUES], CUES, MAX_INDEX) or ""
        local lines = read_cues(index, number, segment, scale / 1e9, duration or math.huge)
        if #lines > 0 then return { file = file, number = number, lines = lines } end
    end
    file:close()
end

-- Read header and payload together. Most dialogue fits in a single small read.
local function read_block(track, pos)
    local file = track.file
    if pos > 2^53 or not file:seek("set", pos) then return end
    local data = file:read(512)
    if not data then return end
    local id = data:byte(1)
    if id ~= BLOCK_GROUP and id ~= BLOCK and id ~= SIMPLE_BLOCK then return end
    local size, first = vint(data, 2)
    if not size or size > MAX_LINE then return end
    local last = first + size - 1
    if last > #data then
        data = data .. (file:read(last - #data) or "")
        if last > #data then return end
    end
    if id == BLOCK_GROUP then
        local block
        for b, key, a in elements(data), last, first - 1 do
            if key == BLOCK then block, last = a, b break end
        end
        if not block then return end
        first = block
    end
    local number, body = vint(data, first)
    if number ~= track.number then return end
    -- Skip timestamp and flags, then ReadOrder and Layer in the ASS packet.
    return data:sub(body + 3, last):match("^%d+,[^,]*,([^,]+),[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)$")
end

function matroska.read(track, line)
    -- CueRelativePosition excludes the cluster header, usually the same size within a file.
    if track.header_size then
        local name, text = read_block(track, line.cluster + track.header_size + line.offset)
        if name then return name, text end
    end
    local id, _, start = header(track.file, line.cluster)
    if id ~= CLUSTER then return end
    track.header_size = start - line.cluster
    return read_block(track, start + line.offset)
end

return matroska
