local mp = require "mp"
local utils = require "mp.utils"
local detection = require "detection"
local matroska = require "matroska"
local styles = require "styles"
local editor = require "editor"
local panel = require "panel"
local preview_style
local mpoptions = require "mp.options"

local ass_subtitle = false
local selected = {}
local scale = 1
local existing_sub_style

local observer, expected_overrides, detect_start
local INDEX_LIMIT = 0.5

local options = {
    debug = false,
    set_sub_pos = true,
    only_modify_default_font = true,
    raise_readahead = true, -- Accepted for compatibility. Detection never changes readahead.
    ass_font_size = 0, -- zero keeps the original size
    conserve_style_color = true,
    default_font_size = 44,
    alternate_font_scale = 0.95,
    ass_index = 1,
    non_ass_index = 1,
    alternate_size = false,
    blacklist = ""
}

mpoptions.read_options(options, "customise_font")
if not styles.ass[options.ass_index] then options.ass_index = 1 end
if not styles.srt[options.non_ass_index] then options.non_ass_index = 1 end

local blacklist
for pattern in options.blacklist:gmatch("[^,;]+") do
    blacklist = blacklist or {}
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

local function apply_ass_style(keep_position)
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

    if options.set_sub_pos and not keep_position then set_property_if_diff("sub-pos", 98) end
end

local function stop_probe()
    if observer then
        mp.unobserve_property(observer)
        observer = nil
    end
end

local function select_styles(matches, source)
    selected = matches
    if options.debug and matches[1] then
        local names = {}
        for i, style in ipairs(matches) do names[i] = style.name end
        print(string.format("%s chose %s (%s) for [%s] in %.1f ms", source, matches[1].font, matches[1].size,
            table.concat(names, ", "), (mp.get_time() - detect_start) * 1000))
    end
end

-- Observe actual events without changing the player's timing, visibility or cache.
local function watch_dialogue(parsed, current)
    local changes = 0
    expected_overrides = mp.get_property("sub-ass-style-overrides")
    local function update(_, content)
        if observer ~= update or not content or content == "" then return end
        changes = changes + 1
        detection.add_lines(parsed, content)
        local matches = detection.result(parsed)
        if matches or parsed.total >= 64 or changes >= 256 then
            stop_probe()
            if matches and current() and mp.get_property("sub-ass-style-overrides") == expected_overrides then
                select_styles(matches, "Playback")
                apply_ass_style(true)
            end
        end
    end
    observer = update
    mp.observe_property("sub-text/ass-full", "string", observer)
end

local function read_external(path, parsed)
    local file = io.open(path, "rb")
    if not file then return end
    local limit = 512 * 1024
    local content = file:read(limit + 1)
    file:close()
    if not content then return end
    local complete = #content <= limit
    if not complete then content = content:match("^(.*)[\r\n]") or "" end
    detection.add_lines(parsed, content)
    return detection.result(parsed, complete), complete and parsed.total == 0
end

local function read_index(path, number, parsed)
    local start = mp.get_time()
    local indexed = matroska.open(path, number, mp.get_property_number("duration"))
    if not indexed then return end

    local lines, matches, read = indexed.lines, nil, 0
    local count = math.min(24, #lines)
    local empty_limit = math.min(count, 12)
    -- Take one line from each quarter in file order before filling the gaps.
    local stride = math.ceil(count / 4)
    for i = 0, stride * 4 - 1 do
        if mp.get_time() - start >= INDEX_LIMIT then break end
        local slot = (i % 4) * stride + math.floor(i / 4)
        if slot < count then
            local line = lines[math.floor((slot + 0.5) * #lines / count) + 1]
            local name, text = matroska.read(indexed, line)
            if name then
                read = read + 1
                detection.add(parsed, line.start, name, text)
                if read == empty_limit and parsed.total == 0 then break end
                matches = detection.result(parsed)
                if matches then break end
            end
        end
    end
    indexed.file:close()
    return matches, read == empty_limit and parsed.total == 0
end

local function detect_ass(track)
    detect_start = mp.get_time()
    local header = mp.get_property("sub-ass-extradata") or ""
    selected = {}
    scale = detection.scale(header)
    if not options.only_modify_default_font or detection.signs_only(track) then return apply_ass_style() end

    local parsed = detection.parse(header, blacklist, options.debug and print)
    if not next(parsed.candidates) then return apply_ass_style() end
    -- A single blocking read can outlast the index budget.
    local provisional = parsed.fallback and not track.external
    if not track.external and (parsed.guess[1] or parsed.fallback) then
        select_styles(parsed.fallback or parsed.guess, "Styles")
        apply_ass_style()
        if not provisional then return end
    end

    local media = mp.get_property("path")
    local function current()
        return mp.get_property("path") == media and mp.get_property_number("sid") == track.id
    end
    local overrides = mp.get_property("sub-ass-style-overrides")
    local position = mp.get_property("sub-pos")
    local path = media
    if track.external then path = track["external-filename"] end
    local matches, empty
    if path and not path:find("://", 1, true) then
        local info = utils.file_info(path)
        if info and info.is_file then
            if track.external and path:lower():match("%.ass$") then
                matches, empty = read_external(path, parsed)
            elseif track["src-id"] then
                matches, empty = read_index(path, track["src-id"], parsed)
            end
        end
    end
    if not current() or mp.get_property("sub-ass-style-overrides") ~= overrides then return end
    if matches then
        select_styles(matches, "Subtitle events")
    elseif empty then
        selected = {}
    elseif not provisional then
        select_styles(parsed.fallback or parsed.guess, "Styles")
    end
    apply_ass_style(provisional or mp.get_property("sub-pos") ~= position)
    if not matches and not empty then watch_dialogue(parsed, current) end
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
    -- Preset and editor changes still allow a pending dialogue correction.
    if observer then expected_overrides = mp.get_property("sub-ass-style-overrides") end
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
    panel.message(options.alternate_size and "Alternate size" or "Normal size")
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
    local style = styles.ass[current_index()]
    if style == "" then return panel.message("Original") end
    local position = options[key]
    if ass_subtitle then
        count = #styles.editable
        for i, index in ipairs(styles.editable) do
            if index == position then position = i break end
        end
    end
    panel.message(styles.value(style, styles.fields[1]) or "Default font", position .. "/" .. count)
end

-- Change default font when the subtitles are changed
mp.observe_property("current-tracks/sub", "native", function(_, value)
    if editor.cancel then editor.cancel() end
    if existing_sub_style == nil then
        existing_sub_style = mp.get_property("sub-ass-style-overrides")
    end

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

mp.register_event("start-file", stop_probe)
mp.register_event("shutdown", save_config)

local function reload()
    if editor.cancel then return end
    package.loaded["styles"] = nil
    package.loaded["custom-styles"] = nil
    local updated = require("styles")
    if updated.error then
        local style = updated.error:match("Style %d+")
        return panel.message(style and ("Invalid " .. style:lower()) or "Reload failed", nil, 4)
    end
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
