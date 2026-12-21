-- ASS detection is independent of mpv. Each track owns its styles and votes.
local detection = {}
local preferred = { default = true, main = true, dialogue = true, dialog = true }

local function blacklisted(name, patterns)
    if name:find("OP") or name:find("ED") then return true end
    local lower = name:lower()
    for _, pattern in ipairs(patterns) do
        if lower:find(pattern) then return true end
    end
    return false
end

local function parse_styles(header)
    local ordered, by_name = {}, {}
    for line in header:gmatch("Style:([^\r\n]+)") do
        local fields = {}
        for field in line:gmatch("[^,]+") do
            fields[#fields + 1] = field:match("^%s*(.-)%s*$")
            if #fields == 7 then break end
        end
        if #fields == 7 then
            local name = fields[1]
            local style = by_name[name]
            if not style then
                style = { name = name }
                by_name[name] = style
                ordered[#ordered + 1] = style
            end
            style.font, style.size = fields[2], tonumber(fields[3]) or 0
            style.primarycolour, style.secondarycolour = fields[4], fields[5]
            style.outlinecolour, style.backcolour = fields[6], fields[7]
        end
    end
    return ordered
end

-- Prefer exact dialogue names, then frequency, then file order. A partial
-- "default" breaks frequency ties only when no exact name qualified.
local function better(group, best)
    if not best then return true end
    if group.named ~= best.named then return group.named > best.named end
    if #group.styles ~= #best.styles then return #group.styles > #best.styles end
    return group.named == 0 and group.default and not best.default
end

function detection.scale(header)
    local width = tonumber(header:match("PlayResX:%s*(%d+)")) or 640
    local height = tonumber(header:match("PlayResY:%s*(%d+)")) or 360
    return math.max(width / 640, height / 360)
end

function detection.parse(header, blacklist, debug_log)
    local scale = detection.scale(header)
    local minimum = math.floor(18 * scale + 0.5)
    local track = { scale = scale, styles = parse_styles(header), candidates = {}, total = 0 }
    local groups, ordered = {}, {}

    if debug_log then debug_log("Fonts guessing from:") end
    for _, style in ipairs(track.styles) do
        local name = style.name
        if style.size > minimum and not blacklisted(name, blacklist) then
            local key = style.font .. "|" .. style.size
            local group = groups[key]
            if not group then
                group = { font = style.font, size = style.size, styles = {}, named = 0, votes = 0, seen = {} }
                groups[key] = group
                ordered[#ordered + 1] = group
            end
            track.candidates[name] = group
            group.styles[#group.styles + 1] = style
            -- Arial is often an unused Aegisub template.
            if preferred[name:lower()] and style.font:lower() ~= "arial" then
                group.named = group.named + 1
            end
            if name:lower():find("default") then group.default = true end
            if debug_log then
                debug_log(string.format("Style: %s - %s, %s, %s, %s, %s, %s", name, style.font,
                    style.size, style.primarycolour, style.secondarycolour, style.outlinecolour, style.backcolour))
            end
        end
    end

    if debug_log and #ordered > 0 then debug_log("Font+Size frequencies:") end
    local best
    for _, group in ipairs(ordered) do
        if debug_log then debug_log("  " .. group.font .. "|" .. group.size .. ": " .. #group.styles) end
        if better(group, best) then best = group end
    end
    track.guess = best and best.styles or {}
    track.combinations = #ordered
    return track
end

function detection.dialogue(event)
    return event:match("^Dialogue:[^,]*,([^,]+),[^,]*,([^,]+),[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)$")
end

function detection.visible(text)
    return text:gsub("{[^}]*}", ""):match("%S")
end

local function is_sign(text)
    return text:match("\\[%a]+%(") or text:match("\\p[1-9]") or text:match("\\f[snra]")
end

function detection.add_lines(track, content)
    for event in content:gmatch("[^\r\n]+") do
        local start, name, text = detection.dialogue(event)
        local group = name and track.candidates[name:match("^%s*(.-)%s*$")]
        -- Count overlapping probes and layered subtitles once per font, size and start.
        if group and not group.seen[start] and not is_sign(text) and detection.visible(text) then
            group.seen[start] = true
            group.votes = group.votes + 1
            track.total = track.total + 1
            local h, m, s = start:match("(%d+):(%d+):([%d%.]+)")
            local seconds = h and h * 3600 + m * 60 + s or 0
            group.first = math.min(group.first or seconds, seconds)
            group.last = math.max(group.last or seconds, seconds)
            if not track.leader or group.votes > track.leader.votes then track.leader = group end
        end
    end
end

function detection.result(track, partial)
    local best = track.leader
    if not best then return end
    -- A cache sample needs a strong majority spread beyond a typical opening.
    if partial and (best.votes < 8 or best.votes < 0.8 * track.total or best.last - best.first < 100) then
        return
    end

    local matches = {}
    for _, style in ipairs(track.styles) do
        -- Signs can share the dialogue font. Only eligible styles may be replaced.
        if track.candidates[style.name] and style.font == best.font and math.abs(style.size - best.size) <= 1 then
            matches[#matches + 1] = style
        end
    end
    return matches, best
end

return detection
