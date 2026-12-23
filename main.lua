local mp = require "mp"
local utils = require "mp.utils"
local detection = require "detection"
local matroska = require "matroska"
local styles = require "styles"
local editor = require "editor"
local preview_style
local mpoptions = require "mp.options"

local ass_subtitle = false
local selected = {}
local scale = 1
local existing_sub_style

-- Ignore delayed probe messages after switching tracks.
local track_generation = 0
local probe_timer, probe_observer, probe_track, probe_start, probe_readahead
local PROBE_BATCH = 64
local RAISED_READAHEAD = 3600
local READAHEAD_LIMIT = 30
local INDEX_LIMIT = 0.5
local SIGNS_ONLY = 32

local options = {
    debug = false,
    set_sub_pos = true,
    only_modify_default_font = true,
    raise_readahead = true,
    ass_font_size = 0, -- zero keeps the original size
    conserve_style_color = true,
    default_font_size = 44,
    alternate_font_scale = 0.95,
    ass_index = 1,
    non_ass_index = 1,
    alternate_size = false,
    blacklist = "sign;song;^ed;^op;title;^os;ending;opening;kfx;karaoke;eyecatch"
}

mpoptions.read_options(options, "customise_font")
if not styles.ass[options.ass_index] then options.ass_index = 1 end
if not styles.srt[options.non_ass_index] then options.non_ass_index = 1 end

local blacklist = {}
for pattern in options.blacklist:gmatch("[^,;]+") do
    blacklist[#blacklist + 1] = pattern:match("^%s*(.-)%s*$"):gsub("['\"]", "")
end

local config_root = mp.get_script_directory():match("^(.-)[/\\]scripts[/\\]")
local script_opts_dir = config_root and utils.join_path(config_root, "script-opts")
    or mp.command_native({"expand-path", "~~/script-opts"})

local function set_property_if_diff(name, value)
    if type(value) == "boolean" then value = value and "yes" or "no" end
    value = tostring(value)
    if mp.get_property(name) ~= value then mp.set_property(name, value) end
end

local scaled_properties = { Outline = true, Shadow = true, MarginV = true }

local function scale_ass_style(style, scale)
    if scale == 1 then return style end

    return style:gsub("([%w]+)=([%d%.]+)", function(key, val)
        if scaled_properties[key] then
            return string.format("%s=%.1f", key, tonumber(val) * scale)
        end
        return string.format("%s=%s", key, val)
    end)
end

local function multiple_outlines()
    for _, style in ipairs(selected) do
        if style.outlinecolour ~= selected[1].outlinecolour then return true end
    end
    return false
end

local function srgb_to_linear(c)
    c = c / 255.0
    if c <= 0.03928 then return c / 12.92 end
    return ((c + 0.055) / 1.055) ^ 2.4
end

-- ASS colours end in BBGGRR. Preserve nonstandard colours on alternate styles.
local function replace_color(key, style)
    key = key:lower()
    local color = style[key]
    if not color then return false end
    local b, g, r = color:lower():match("(%x%x)(%x%x)(%x%x)$")
    if not b then return false end
    if key == "primarycolour" then return r .. g .. b == "ffffff" end
    if key == "secondarycolour" then return r .. g .. b == "ff0000" end
    local luminance = 0.2126 * srgb_to_linear(tonumber(r, 16))
        + 0.7152 * srgb_to_linear(tonumber(g, 16))
        + 0.0722 * srgb_to_linear(tonumber(b, 16))
    return luminance <= 0.03
end

local function prefix_style(overrides)
    local parts = {}
    local conserve = options.conserve_style_color and multiple_outlines()
    for _, style in ipairs(selected) do
        for param in overrides:gmatch("[^,]+") do
            local key = param:match("^([^=]+)=.+$")
            if not key then
                parts[#parts + 1] = param
            elseif not conserve or not key:find("Colour$") or replace_color(key, style) then
                parts[#parts + 1] = style.name .. "." .. param
            end
        end
    end
    return table.concat(parts, ",")
end

local function apply_ass_style()
    local style = preview_style or styles.ass[options.ass_index]
    if not style then return end

    -- If its the "Default" style, or no style is eligible (signs-only tracks), use the user's mpv.conf style
    local none_eligible = options.only_modify_default_font and #selected == 0
    if (style == "" or none_eligible) and existing_sub_style ~= nil then
        set_property_if_diff("sub-ass-style-overrides", existing_sub_style)
        return
    end

    local alternate = options.alternate_size and selected[1]
    local factor = alternate and scale * options.alternate_font_scale or scale
    local size = tonumber(style:match("FontSize=([%d%.]+)"))
    if size or options.ass_font_size ~= 0 then
        size = math.floor((size or options.ass_font_size) * factor + 0.5)
    end
    if alternate then
        -- Preserve the separate rounding step for explicitly sized fonts.
        size = math.floor((size or selected[1].size) * options.alternate_font_scale + 0.5)
    end
    if size then
        style = style:gsub(",?FontSize=[%d%.]+", "") .. ",FontSize=" .. size
    end

    local scaled_style = scale_ass_style(style, factor)
    if #selected > 0 then scaled_style = prefix_style(scaled_style) end

    -- Fall back to PlayRes outside 16:9.
    local w = mp.get_property_number("video-params/w", 1920)
    local h = mp.get_property_number("video-params/h", 1080)
    if math.floor(w / h * 100 + 0.5) ~= 178 then
        scaled_style = scaled_style .. ",LayoutResX=0,LayoutResY=0"
    end

    set_property_if_diff("sub-ass-style-overrides", scaled_style)

    if options.set_sub_pos then set_property_if_diff("sub-pos", 98) end
end

local function restore_readahead()
    -- Leave it alone if the user changed it in the meantime
    if probe_readahead and mp.get_property_number("demuxer-readahead-secs") == RAISED_READAHEAD then
        mp.set_property_number("demuxer-readahead-secs", probe_readahead)
    end
    probe_readahead = nil
end

local function stop_probe()
    if probe_timer then
        probe_timer:kill()
        probe_timer = nil
        mp.unobserve_property(probe_observer)
    end
    probe_track = nil
    restore_readahead()
end

local function select_styles(matches, source, group, start)
    selected = matches
    local names = {}
    for i, style in ipairs(matches) do names[i] = style.name end
    if not start then
        print(string.format("Heuristic approach chose: replacing font '%s' (size %s) used by %d styles: %s",
            group.font, group.size, #matches, table.concat(names, ", ")))
        return
    end
    local elapsed = string.format(" (%.4fs)", mp.get_time() - start)
    print(string.format("%s detected font: %s (Size: %s) used by [%s]%s",
        source, group.font, group.size, table.concat(names, ", "), elapsed))
end

-- Replace the guess once the checked dialogue has a clear winner. Returns true if it does.
local function select_winner(track, source, start, partial)
    local matches, group = detection.result(track, partial)
    if not matches then return false end
    select_styles(matches, source, group, start)
    apply_ass_style()
    return true
end

local function report_no_winner()
    if options.debug then print("No clear dialogue winner, keeping the heuristic guess") end
end

-- Empty events (no text, or only override tags) draw nothing, so they don't count as on screen
local function visible_events(content)
    local events = {}
    for event in (content or ""):gmatch("[^\r\n]+") do
        local _, _, text = detection.dialogue(event)
        if detection.visible(text or event) then events[event] = true end
    end
    return events
end

local function probe_candidates(lines, probed)
    local duration = mp.get_property_number("duration") or math.huge
    local candidates = {}
    for _, line in ipairs(lines) do
        local length = (line["end"] or line.start) - line.start
        -- Skip very short or long lines and the ending
        if length >= 0.4 and length <= 9 and line.start < duration * 0.9 and not probed[line.start] then
            table.insert(candidates, line)
        end
    end
    return candidates
end

-- Read cached future lines with their ASS style, without seeking.
-- Shifting sub-delay makes a future line the "current" one for sub-text/ass-full.
-- Everything runs as a single command list, so other scripts never see the temporary delay.
-- The video thread can still draw a frame in between, so subtitles are hidden during the list,
-- and it only runs when nothing is on screen, or right after every line on screen was replaced,
-- so no line that stays on screen can blink.
local function probe_cached_lines(probed, replaced)
    local now = mp.get_property_number("time-pos")
    local delay = mp.get_property_number("sub-delay")
    local visibility = mp.get_property("sub-visibility")
    local lines = mp.get_property_native("sub-lines")
    if not now or not delay or not visibility or not lines then
        return
    end

    if not replaced then
        if next(visible_events(mp.get_property("sub-text/ass-full"))) then return end
        local sub_now = now - delay
        local guard = 0.5 * mp.get_property_number("speed", 1)
        for _, line in ipairs(lines) do
            if line.start > sub_now - 0.05 and line.start < sub_now + guard then
                return
            end
        end
    end

    local candidates = probe_candidates(lines, probed)

    -- Lines probed on earlier ticks are skipped, so each tick only reads newly cached lines
    local count = math.min(PROBE_BATCH, #candidates)
    if count == 0 then
        -- Every cached line has been probed
        return true
    end

    local name = mp.get_script_name()
    local commands = { "no-osd set sub-visibility no" }
    for i = 1, count do
        -- Spread the probes over all cached lines
        local line = candidates[math.floor((i - 0.5) * #candidates / count) + 1]
        probed[line.start] = true
        table.insert(commands, string.format("no-osd set sub-delay %.17g", now - (line.start + line["end"]) / 2))
        table.insert(commands, string.format('expand-properties script-message-to %s probe-line %d "${sub-text/ass-full}"', name, track_generation))
    end
    table.insert(commands, string.format("no-osd set sub-delay %.17g", delay))
    table.insert(commands, "no-osd set sub-visibility " .. visibility)
    table.insert(commands, string.format("script-message-to %s probe-done %d", name, track_generation))
    mp.command(table.concat(commands, "; "))
end

mp.register_script_message("probe-line", function(generation, text)
    if tonumber(generation) == track_generation and probe_track then
        detection.add_lines(probe_track, text)
    end
end)

mp.register_script_message("probe-done", function(generation)
    if tonumber(generation) ~= track_generation or not probe_track then return end
    if select_winner(probe_track, "Cached subtitles", probe_start, true) then stop_probe() end
end)

-- Fallback for everything the other routes can't read or finish in time: streams, files without
-- a subtitle index, slow drives and large external files.
local function start_cache_probe(parsed, external, start_time)
    -- Probing segmented files (ordered chapters, EDL, discs) would switch the subtitle segment for good
    local demuxer = mp.get_property("current-demuxer")
    if demuxer == "timeline" or demuxer == "disc"
        or mp.get_property("play-direction") == "backward"
        or mp.get_property_number("sub-speed", 1) ~= 1
        or mp.get_property_number("sub-fps", 0) ~= 0 then
        return
    end

    -- Without the cache only ~1s of embedded subtitles is read ahead, too little to probe.
    -- If enabled, read further ahead while probing (still limited by demuxer-max-bytes).
    -- External subtitle files are always loaded whole.
    if options.raise_readahead and mp.get_property("cache") ~= "yes" and not external then
        local readahead = mp.get_property_number("demuxer-readahead-secs")
        if readahead and readahead < RAISED_READAHEAD then
            probe_readahead = readahead
            mp.set_property_number("demuxer-readahead-secs", RAISED_READAHEAD)
        end
    end

    local probed = {}
    -- How far the cache reached when every line in it had been probed
    local probed_until = nil
    probe_track = parsed
    probe_start = start_time
    local function probe(replaced)
        if mp.get_time() - start_time > READAHEAD_LIMIT then
            restore_readahead()
        end

        -- Wait until more lines could have been read, unless everything already is
        local cache = mp.get_property_native("demuxer-cache-state") or {}
        local cache_end = cache["cache-end"] or 0
        local complete = external or cache["eof-cached"]
        if probed_until and not complete and math.abs(cache_end - probed_until) < 10 then
            return
        end

        probed_until = nil
        if probe_cached_lines(probed, replaced) then
            probed_until = cache_end
            if complete then
                report_no_winner()
                stop_probe()
            end
        end
    end
    probe_timer = mp.add_periodic_timer(0.25, function() probe(false) end)

    -- Back-to-back lines can leave no gap for minutes, so also probe when one replaces another
    local on_screen
    probe_observer = function(_, content)
        local previous = on_screen
        on_screen = visible_events(content)
        if not previous then return end -- Initial value, not a change
        for event in pairs(on_screen) do
            if previous[event] then return end
        end
        probe(true)
    end
    mp.observe_property("sub-text/ass-full", "string", probe_observer)
end

-- Bound synchronous reads on the script thread. Larger files use the cached lines.
local function read_external_ass(path)
    if not path or not path:lower():match("%.ass$") then return end
    local limit = 4 * 1024 * 1024
    local info = utils.file_info(path)
    if not info or not info.is_file or info.size > limit then return end

    local file = io.open(path, "rb")
    if not file then return end
    local content = file:read(limit + 1)
    file:close()
    if content and #content <= limit then return content end
end

-- Read a few lines through the index of a local Matroska file, without waiting for mpv to cache them.
-- Returns true if there is nothing left to probe.
local function read_indexed_lines(track, parsed, start)
    local path = track.external and track["external-filename"] or mp.get_property("path")
    local number = track["src-id"]
    local info = path and number and utils.file_info(path)
    if not info or not info.is_file then return end
    local indexed = matroska.open(path, number)
    if not indexed then return end

    -- Layered signs share their start time and dialogue rarely does, so read unshared lines first
    local starts, single, shared = {}, {}, {}
    for _, line in ipairs(indexed.lines) do starts[line.start] = (starts[line.start] or 0) + 1 end
    for _, line in ipairs(probe_candidates(indexed.lines, {})) do
        table.insert(starts[line.start] == 1 and single or shared, line)
    end

    local position, count, found = 0, 0, false
    -- Reading competes with mpv for the drive and blocks the script, so leave slow ones to the cached lines
    while not found and #single + #shared > 0 and mp.get_time() - start < INDEX_LIMIT do
        local lines = #single > 0 and single or shared
        -- Golden ratio steps keep the lines spread over the whole file, however many are read
        position = (position + 0.618034) % 1
        local line = table.remove(lines, math.floor(position * #lines) + 1)
        detection.add_lines(parsed, matroska.read(indexed, line) or "")
        found = select_winner(parsed, "Indexed subtitles", start, true)
        count = count + 1
        -- Tracks with dialogue show some in this many lines, so the rest must be signs
        if count == SIGNS_ONLY and parsed.total == 0 then single, shared = {}, {} end
    end
    indexed.file:close()

    if found then return true end
    if #single + #shared == 0 then
        report_no_winner()
        return true
    end
end

local function detect_ass(track)
    local header = mp.get_property("sub-ass-extradata") or ""
    selected = {}
    if not options.only_modify_default_font then
        scale = detection.scale(header)
        return apply_ass_style()
    end

    local parsed = detection.parse(header, blacklist, options.debug and print)
    scale = parsed.scale
    if parsed.guess[1] then
        select_styles(parsed.guess, "Heuristic", parsed.guess[1])
    elseif options.debug then
        print("No key was chosen!")
    end
    apply_ass_style()
    if parsed.combinations <= 1 then return end

    local start_time = mp.get_time()
    local content = track.external and read_external_ass(track["external-filename"])
    if content then
        detection.add_lines(parsed, content)
        if select_winner(parsed, "External ASS", start_time, false) then return end
    end

    if read_indexed_lines(track, parsed, start_time) then return end
    start_cache_probe(parsed, track.external, start_time)
end

-- Keep mpv's colors for presets that inherit them, including cancelled previews.
local original_colors = {}
for _, name in ipairs({"sub-color", "sub-border-color", "sub-shadow-color"}) do
    original_colors[name] = mp.get_property(name)
end

local function apply_non_ass_style()
    local preset = preview_style or styles.ass[styles.srt[options.non_ass_index]]
    if not preset then return end
    local props = styles.to_srt(preset, options.default_font_size)
    if options.alternate_size then
        props["sub-font-size"] = math.floor(options.alternate_font_scale * props["sub-font-size"] + 0.5)
    end
    for name, value in pairs(original_colors) do props[name] = props[name] or value end
    for name, value in pairs(props) do set_property_if_diff(name, value) end
    if options.set_sub_pos then set_property_if_diff("sub-pos", 98) end
end

local function apply_style()
    if ass_subtitle then apply_ass_style() else apply_non_ass_style() end
end

local function save_config()
    local config_path = utils.join_path(script_opts_dir, "customise_font.conf")

    local dynamic = {
        ass_index = options.ass_index,
        non_ass_index = options.non_ass_index,
        alternate_size = options.alternate_size and "yes" or "no"
    }

    local lines, handled = {}, {}
    local file = io.open(config_path, "r")
    if file then
        for line in file:lines() do
            local key = line:match("^%s*([%w_]+)%s*=")
            if dynamic[key] then handled[key] = true end
            lines[#lines+1] = dynamic[key] and (key .. "=" .. dynamic[key]) or line
        end
        file:close()
    end
    for key, value in pairs(dynamic) do
        if not handled[key] then lines[#lines+1] = key .. "=" .. value end
    end
    file = io.open(config_path, "w")
    if file then
        file:write(table.concat(lines, "\n"))
        file:close()
    end
end

local function toggle_font_size()
    if editor.cancel then return end
    options.alternate_size = not options.alternate_size
    apply_style()
    local mode = options.alternate_size and "Alt" or "Normal"
    mp.osd_message((ass_subtitle and "ASS" or "SRT") .. " Font Size: " .. mode, 2)
end

local function current_index()
    return ass_subtitle and options.ass_index or styles.srt[options.non_ass_index]
end

local function cycle_styles(direction)
    if editor.cancel then return end
    local key = ass_subtitle and "ass_index" or "non_ass_index"
    local count = ass_subtitle and #styles.ass or #styles.srt
    if count == 0 then return end
    options[key] = (options[key] - 1 + direction) % count + 1
    apply_style()
    local name = styles.ass[current_index()]:match("FontName=([^,]+)") or "Default"
    local message = ass_subtitle and ("ASS Style: " .. name .. " (" .. options.ass_index .. ")")
        or ("SRT Style: " .. name)
    mp.osd_message(message, 2)
end

-- Change default font when the subtitles are changed
mp.observe_property("current-tracks/sub", "native", function(_, value)
    if editor.cancel then editor.cancel() end
    if existing_sub_style == nil then
        existing_sub_style = mp.get_property("sub-ass-style-overrides")
    end

    track_generation = track_generation + 1
    stop_probe()

    ass_subtitle = value and value.codec == "ass"
    if ass_subtitle then
        if options.debug then print("Detected change in subtitle tracks!") end
        detect_ass(value)
    else
        selected = {}
        apply_non_ass_style()
    end
end)

mp.register_event("shutdown", save_config)

local function reload()
    if editor.cancel then return end
    package.loaded["styles"] = nil
    package.loaded["custom-styles"] = nil
    local updated = require("styles")
    if updated.error then return mp.osd_message(updated.error, 5) end
    styles = updated
    cycle_styles(0)
end

local function edit_style()
    local size = options.default_font_size / 2
    if ass_subtitle then
        size = options.ass_font_size ~= 0 and options.ass_font_size
            or (selected[1] and selected[1].size / scale or 24)
    end
    editor.open(styles, current_index(), ass_subtitle, size, function(draft, selection)
        if selection then
            options[ass_subtitle and "ass_index" or "non_ass_index"] = selection
        end
        preview_style = draft
        apply_style()
    end)
end

-- Key Bindings
mp.add_key_binding("Alt+k", "edit_style", edit_style)
mp.add_key_binding("k", "cycle_styles_forward", function() cycle_styles(1) end)
mp.add_key_binding("K", "cycle_styles_backward", function() cycle_styles(-1) end)
mp.add_key_binding("Ctrl+k", "toggle_font_size", toggle_font_size)
mp.add_key_binding("Ctrl+r", "reload", reload)
