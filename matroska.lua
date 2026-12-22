-- Read embedded ASS lines straight from a local Matroska file, without demuxing it.
-- The file's index (Cues) has the position of every subtitle block, so a few small reads are enough.
-- Independent of mpv. Anything missing or unexpected returns nil, so the caller can fall back.
local matroska = {}

local EBML, SEGMENT, SEEK_HEAD, INFO = 0x1A45DFA3, 0x18538067, 0x114D9B74, 0x1549A966
local TRACKS, CUES, CLUSTER = 0x1654AE6B, 0x1C53BB6B, 0x1F43B675
local BLOCK_GROUP, BLOCK, SIMPLE_BLOCK = 0xA0, 0xA1, 0xA3
local MAX_INDEX, MAX_LINE = 16 * 1024 * 1024, 64 * 1024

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
    local value = 0
    for i = first, last do value = value * 256 + data:byte(i) end
    return value
end

-- Iterate over the elements in data[first, last], as id, first, last of their content
local function elements(data, first, last)
    local pos = first or 1
    last = last or #data
    return function()
        if pos > last then return end
        local id, size_pos = vint(data, pos, true)
        if not id then return end
        local size, start = vint(data, size_pos)
        if not size or start + size - 1 > last then return end
        pos = start + size
        return id, start, pos - 1
    end
end

-- Read an element's header, as id, size and position of its content
local function header(file, pos)
    if not file:seek("set", pos) then return end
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
local function read_seek_head(file, pos, segment, found, nested)
    local data = content(file, pos, SEEK_HEAD, MAX_INDEX) or ""
    for _, first, last in elements(data) do
        local target, offset
        for key, a, b in elements(data, first, last) do
            if key == 0x53AB then target = uint(data, a, b) end
            if key == 0x53AC then offset = uint(data, a, b) end
        end
        if target == SEEK_HEAD and offset and not nested then
            read_seek_head(file, segment + offset, segment, found, true)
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
        pos = start + size
    end
    return segment, found
end

-- Compressed tracks are rare for ASS (mkvmerge and FFmpeg don't compress them by default)
local function is_plain_track(data, number)
    for _, first, last in elements(data) do
        local track, encoded
        for key, a, b in elements(data, first, last) do
            if key == 0xD7 then track = uint(data, a, b) end
            if key == 0x6D80 then encoded = true end
        end
        if track == number then return not encoded end
    end
end

-- Index entries of a track: start and end in seconds, cluster position and offset inside it
local function read_cues(data, number, segment, tick)
    local lines = {}
    for _, first, last in elements(data) do
        local time
        for key, a, b in elements(data, first, last) do
            if key == 0xB3 then
                time = uint(data, a, b) * tick
            elseif key == 0xB7 then
                local track, cluster, offset, duration
                for field, c, d in elements(data, a, b) do
                    if field == 0xF7 then track = uint(data, c, d)
                    elseif field == 0xF1 then cluster = uint(data, c, d)
                    elseif field == 0xF0 then offset = uint(data, c, d)
                    elseif field == 0xB2 then duration = uint(data, c, d) end
                end
                if track == number and time and cluster and offset and duration then
                    lines[#lines + 1] = {
                        start = time, ["end"] = time + duration * tick, cluster = segment + cluster, offset = offset
                    }
                end
            end
        end
    end
    return lines
end

-- Truncated to centiseconds, like sub-text/ass-full
local function timestamp(seconds)
    local cs = math.floor(math.floor(seconds * 1000 + 0.5) / 10)
    return string.format("%d:%02d:%02d.%02d", math.floor(cs / 360000), math.floor(cs / 6000) % 60,
        math.floor(cs / 100) % 60, cs % 100)
end

-- Open the subtitle track with this track number. Close track.file when done.
function matroska.open(path, number)
    local file = io.open(path, "rb")
    if not file then return end

    local segment, found = locate(file)
    local tracks = segment and content(file, found[TRACKS], TRACKS, MAX_INDEX)
    local index = tracks and is_plain_track(tracks, number) and content(file, found[CUES], CUES, MAX_INDEX)
    if index then
        local scale = 1000000
        local info = content(file, found[INFO], INFO, MAX_INDEX) or ""
        for key, a, b in elements(info) do
            if key == 0x2AD7B1 then scale = uint(info, a, b) end
        end
        local lines = read_cues(index, number, segment, scale / 1e9)
        if #lines > 0 then return { file = file, number = number, lines = lines } end
    end
    file:close()
end

-- Read the Layer and the fields from Style onwards of the subtitle block at this position
local function read_block(track, pos)
    local id, size, start = header(track.file, pos)
    -- mkvmerge before 6.4 points to the block inside its group
    if (id ~= BLOCK_GROUP and id ~= BLOCK and id ~= SIMPLE_BLOCK) or size > MAX_LINE
        or not track.file:seek("set", start) then
        return
    end
    local data = track.file:read(size)
    if not data or #data ~= size then return end

    local first, last = 1, size
    if id == BLOCK_GROUP then
        first = nil
        for key, a, b in elements(data) do
            if key == BLOCK then first, last = a, b end
        end
        if not first then return end
    end
    local number, body = vint(data, first)
    if number ~= track.number then return end
    -- Skip the relative timestamp and flags. The line is ReadOrder,Layer,Style,...
    return data:sub(body + 3, last):match("^[^,]*,([^,]*),([^\r\n%z]*)")
end

-- Read an indexed line, in the format of an .ass file
function matroska.read(track, line)
    -- Offsets don't include the cluster's header. Its size rarely changes in a file,
    -- so try the last one first, as every extra seek is slow on hard drives.
    local layer, fields
    if track.header_size then
        layer, fields = read_block(track, line.cluster + track.header_size + line.offset)
    end
    if not layer then
        local id, _, start = header(track.file, line.cluster)
        if id ~= CLUSTER then return end
        track.header_size = start - line.cluster
        layer, fields = read_block(track, start + line.offset)
    end
    if layer then
        return string.format("Dialogue: %s,%s,%s,%s", layer, timestamp(line.start), timestamp(line["end"]), fields)
    end
end

return matroska
