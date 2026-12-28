-- Each track owns its styles and votes. No player or file access here.
local detection = {}
local preferred = { default = true, main = true, dialogue = true, dialog = true }
local excluded = {
    op = true, ed = true, os = true, opening = true, ending = true, credits = true,
    karaoke = true, kfx = true, lyrics = true, eyecatch = true, logo = true,
    caption = true, captions = true, furigana = true, note = true, notes = true, typesetting = true,
    openg = true, edeng = true, romaji = true,
    cart = true, titulo = true, ruby = true, ts = true, typeset = true,
}

local function trim(value)
    return value:match("^%s*(.-)%s*$")
end

function detection.signs_only(track)
    local title = (track.title or ""):lower()
    if title:find("dialog") or title:find("%f[%a]full%f[%A]") then return false end
    return track.forced or title:find("%f[%a]signs?%f[%A]") or title:find("%f[%a]songs?%f[%A]")
        or title:find("%f[%a]forced%f[%A]") or title:find("%f[%a]s%s*&%s*s%f[%A]")
end

local function blacklisted(name, patterns)
    if patterns then
        for _, pattern in ipairs(patterns) do
            if name:find(pattern) then return true end
        end
        return false
    end
    for word in name:gmatch("%a+") do
        if excluded[word] or word:find("^sign") or word:find("signs$") or word:find("^song") or word:find("^title") then return true end
    end
    return name:find("^tl[ _%-]*note")
end

local function format(line)
    local fields = {}
    for key in line:lower():gmatch("[^,]+") do fields[#fields + 1] = trim(key) end
    return fields
end

local standard = format("Name,Fontname,Fontsize,PrimaryColour,SecondaryColour,OutlineColour,BackColour,"
    .. "Bold,Italic,Underline,StrikeOut,ScaleX,ScaleY,Spacing,Angle,BorderStyle,Outline,Shadow,Alignment")

local function parse_styles(header)
    local ordered, by_name, fields = {}, {}, standard
    for line in header:gmatch("[^\r\n]+") do
        if line:match("^%s*%[Events%]") then break end
        local spec = line:match("^%s*Format:%s*(.+)")
        if spec then fields = format(spec) end
        local body = line:match("^%s*Style:%s*(.+)")
        if body then
            local style, i = {}, 1
            for value in (body .. ","):gmatch("([^,]*),") do
                local key = fields[i]
                if not key then break end
                if key == "name" or key == "fontname" or key == "fontsize" or key == "italic"
                    or key:find("colour", 1, true) then
                    style[key] = trim(value)
                end
                i = i + 1
            end
            local name = style.name
            style.font, style.size = style.fontname, tonumber(style.fontsize)
            if name and name ~= "" and style.font and style.font ~= "" and style.size and style.size > 0 then
                -- libass applies overrides case-insensitively. Conflicting definitions cannot be isolated.
                local lower = name:lower()
                local previous = by_name[lower]
                if not previous then
                    by_name[lower] = style
                    ordered[#ordered + 1] = style
                elseif previous.font ~= style.font or previous.size ~= style.size then
                    previous.conflict = true
                end
            end
        end
    end
    return ordered
end

function detection.scale(header)
    local width = tonumber(header:match("PlayResX:%s*(%d+)")) or 640
    local height = tonumber(header:match("PlayResY:%s*(%d+)")) or 360
    return math.max(width / 640, height / 360)
end

-- Alternate dialogue often has a separate size. It should not compete with
-- the main style for the initial guess, or bring in unrelated styles by size.
local function role(name)
    if preferred[name] then return "main" end
    if name:find("italic") or name:find("flashback") or name:find("overlap")
        or name:find("narrat") or name:find("internal") or name:find("%f[%a]alt")
        or name:find("top$") or name:find("thought") or name:find("think") or name:find("^second")
        or name:find("^character") or name:find("%adefault$") then
        return "alternate"
    end
    for word in name:gmatch("%a+") do
        if preferred[word] then return "main" end
    end
end

local function matches(group, complete)
    local result = {}
    for _, style in ipairs(group.styles) do
        local name = style.name:lower()
        local base = name:match("^([^%-]+)%-")
        local related = style.role or style.italic == "-1" or style.italic == "1" or (base and group.used[base])
        if group.used[name] or (not complete and related) then
            result[#result + 1] = style
        end
    end
    return result
end

function detection.parse(header, blacklist, debug_log)
    local track = { candidates = {}, total = 0, guess = {} }
    local groups, primary, count = {}, 0, 0
    local best, fallback
    local minimum = 18 * detection.scale(header)
    for _, style in ipairs(parse_styles(header)) do
        local name = style.name:lower()
        if not style.conflict and not blacklisted(name, blacklist) then
            local key = style.font .. "|" .. style.size
            local group = groups[key]
            if not group then
                group = { font = style.font, size = style.size, styles = {}, votes = 0, seen = {}, used = {} }
                groups[key] = group
                count = count + 1
            end
            track.candidates[name] = group
            style.role = role(name)
            group.styles[#group.styles + 1] = style
            if debug_log then debug_log(style.name, style.font, style.size) end
            if style.role == "main" then group.named = true end
            -- Rank ambiguous headers only for use when event sampling cannot decide.
            -- Arial Default is often an unused template.
            if group.size >= minimum then
                local rank = preferred[name] and 2 or group.named and 1 or 0
                group.rank = style.font:lower() == "arial" and 0 or math.max(group.rank or 0, rank)
                if not fallback or group.rank > fallback.rank
                    or (group.rank == fallback.rank and #group.styles > #fallback.styles) then
                    fallback = group
                end
            end
            if style.role ~= "alternate" and not group.primary then
                group.primary = true
                primary, best = primary + 1, group
            end
        end
    end
    -- A second family can be a completely unused template, even if named Default.
    -- Do not briefly apply it while checking the actual events.
    if primary == 1 and best.named and best.size >= minimum then
        track.guess = matches(best)
    elseif fallback then
        -- Before any votes, the main style may be the only one without a known role.
        track.fallback = fallback.styles
    elseif primary == 1 and #best.styles == 1 and not best.named and count == 1 then
        track.fallback = best.styles
    end
    return track
end

local function seconds(value)
    local h, m, s = value:match("^%s*(%d+):(%d+):(%d+%.?%d*)%s*$")
    if h then return h * 3600 + m * 60 + s end
end

function detection.add(track, start, name, text)
    name = trim(name):lower()
    local group = track.candidates[name]
    if not group or #text > 4096 then return end
    if text:find("{", 1, true) then
        if text:find("\\%a+%(") or text:find("\\p[1-9]") or text:find("\\f[snra]")
            or text:find("\\[kK]") or text:find("\\an[1345679]") then return end
        text = text:gsub("{[^}]*}", "")
    end
    if not text:find("%S") or text:find("♪", 1, true) then return end
    group.used[name] = true
    if group.seen[start] then return end
    group.seen[start] = true
    group.votes = group.votes + 1
    track.total = track.total + 1
    group.first = math.min(group.first or start, start)
    group.last = math.max(group.last or start, start)
    if not track.leader or group.votes > track.leader.votes then track.leader = group end
end

-- mpv always formats ass-full in the standard order. External files can specify their own.
function detection.add_lines(track, content)
    local fields
    for line in content:gmatch("[^\r\n]+") do
        local spec = line:match("^%s*Format:%s*(.+)")
        if spec then
            fields = format(spec)
            if fields[2] == "start" and fields[4] == "style" and fields[10] == "text" then fields = nil end
        end
        if line:match("^%s*%[Events%]") then fields = nil end
        local body = line:match("^%s*Dialogue:%s*(.+)")
        if body and #body <= 8192 then
            local start, name, text
            if fields then
                local pos = 1
                for _, key in ipairs(fields) do
                    if key == "text" then text = body:sub(pos) break end
                    local comma = body:find(",", pos, true)
                    if not comma then break end
                    if key == "start" then start = body:sub(pos, comma - 1) end
                    if key == "style" then name = body:sub(pos, comma - 1) end
                    pos = comma + 1
                end
            else
                start, name, text = body:match("^[^,]*,([^,]+),[^,]*,([^,]+),[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)$")
            end
            start = start and seconds(start)
            if start and name and text then detection.add(track, start, name, text) end
        end
    end
end

function detection.result(track, complete)
    local best = track.leader
    if not best or best.votes < 0.8 * track.total then return end
    if not complete and (best.votes < 4 or best.last - best.first < 100) then return end
    if complete and not best.named and best.votes < 3 then return end
    return matches(best, complete)
end

return detection
