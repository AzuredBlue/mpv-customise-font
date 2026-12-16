local mp = require 'mp'
local utils = require 'mp.utils'
local msg = require 'mp.msg'
local mpoptions = require('mp.options')

local DEFAULT_PLAYRESX = 640
local DEFAULT_PLAYRESY = 360
local cached_scale = nil

-- The fonts to be replaced with "only_modify_default_font"
-- Default meaning the main font used for subtitles
-- avoiding to replace other fonts, like signs
local default_styles = {}
local matching_styles = {}
local ass_subtitle = false
local sub_data = nil

local style_combinations = 0

local abort_handle = nil
-- Incremented on every subtitle track change, so stale FFmpeg results are discarded
local track_generation = 0

-- Reading the cached subtitle lines, before falling back to FFmpeg
local probe_timer = nil
local probe_lines = {}
local probe_start = 0
local PROBE_DEADLINE = 2
-- Keep the time spent hiding subtitles short, even on fully cached tracks
local PROBE_BATCH = 64
-- The user's demuxer-readahead-secs, while it is raised for probing
local probe_readahead = nil

-- Forward declarations
local parsed_style_map = nil
-- Style names in the order they appear in the file, so guessing is deterministic
local parsed_style_order = nil
local apply_ass_style = nil
local prefix_style = nil
local should_conserve = nil


-- Script replaces sub-ass-style-override, if there were any other overrides in conf
-- save them for "Default"
local existing_sub_style = nil;

-- All of these options can be modified in the customise_font.conf
local options = {
    -- Show which fonts are being replaced
    debug = false,
    -- If it should set the subs to a higher position than default
    set_sub_pos = true,
    -- If it should only try to modify the font used for subtitles, instead of all
    only_modify_default_font = true,
    -- Without cache=yes, temporarily read further ahead so the default font can be found
    -- from the cached subtitle lines instead of ffmpeg
    raise_readahead = false,
    -- If not nil, it will override the ass font size with this value, multiplied by the scale factor
    -- from PlayResX. I would recommend around ~26
    ass_font_size = 0,

    -- If it should try to conserve the colors of the original fonts
    -- If your style doesnt set the colours, it will conserve the originals
    -- If it sets the color of the  font, this will override that if theres more than
    -- 1 font with different colors
    conserve_style_color = true,

    -- Font sizes for SRT. 44-48 seems to be the best for me.
    -- Scale is the value the default font size is multiplied by
    -- when alternate_size is on. I recommend values 0.9 - 1.1
    default_font_size = 44,
    alternate_font_scale = 0.95,

    -- Default style values
    -- These are modified whenever you change style, no need to manually modify them
    ass_index = 1,
    non_ass_index = 1,
    alternate_size = false,

    -- Blacklist these from being guessed as the default value
    -- blacklist = { "sign", "song", "^ed", "^op", "title", "^os", "ending", "opening"}
    blacklist = "sign;song;^ed;^op;title;^os;ending;opening;kfx;karaoke;eyecatch"
}

mpoptions.read_options(options, "customise_font")

if type(options.blacklist) == "string" and options.blacklist ~= "" then
    local dirs = {}
    for dir in string.gmatch(options.blacklist, "([^,;]+)") do
        table.insert(dirs, (dir:gsub("^%s*(.-)%s*$", "%1"):gsub('[\'"]', '')))
    end
    options.blacklist = dirs
elseif type(options.blacklist) == "string" then
    options.blacklist = {}
end

-- Add your own styles here
local styles = require("styles")

local script_dir = (debug.getinfo(1).source:match("@?(.*/)") or "./")

local script_opts_dir = script_dir:match("^(.-)[/\\]scripts[/\\]")

if script_opts_dir then
    script_opts_dir = utils.join_path(script_opts_dir, "script-opts")
else
    script_opts_dir = os.getenv("APPDATA") and
        utils.join_path(utils.join_path(os.getenv("APPDATA"), "mpv"), "script-opts") or
        os.getenv("HOME") and
        utils.join_path(utils.join_path(utils.join_path(os.getenv("HOME"), ".config"), "mpv"), "script-opts") or
        nil
end

local function get_config_path()
    return script_opts_dir
end

local function set_property_if_diff(name, value)
    if type(value) == "boolean" then
        value = value and "yes" or "no"
    end
    local current_value = mp.get_property(name)
    if current_value ~= tostring(value) then
        mp.set_property(name, tostring(value))
    end
end

local function printDebug(...)
    if options.debug then
        print(...)
    end
end

local function get_playres_scale()
    if cached_scale then return cached_scale end
    if sub_data == "" then return 1.0 end

    local playresx = tonumber(sub_data:match("PlayResX:%s*(%d+)")) or DEFAULT_PLAYRESX
    local playresy = tonumber(sub_data:match("PlayResY:%s*(%d+)")) or DEFAULT_PLAYRESY

    cached_scale = math.max(playresx / DEFAULT_PLAYRESX, playresy / DEFAULT_PLAYRESY)
    return cached_scale
end

local function scale_ass_style(style, scale)
    if scale == 1 then return style end

    return style:gsub("([%w]+)=([%d%.]+)", function(key, val)
        local scaled_properties = { Outline = true, Shadow = true, MarginV = true }
        if scaled_properties[key] then
            return string.format("%s=%.1f", key, tonumber(val) * scale)
        end
        return string.format("%s=%s", key, val)
    end)
end

-- Try to get the 'most popular one'
local function matches_blacklist(name)
    local lower = name:lower()
    -- Also match OP and ED capitalised
    if name:find("OP") or name:find("ED") then
        return true
    end

    if type(options.blacklist) == "table" then
        for _, pat in ipairs(options.blacklist) do
            if lower:find(pat) then
                return true
            end
        end
    end
    return false
end

-- Parse the styles from the subtitle
local function build_style_map()
    if parsed_style_map then return end
    parsed_style_map = {}
    parsed_style_order = {}
    
    if not sub_data then return end

    for style_line in sub_data:gmatch("Style:([^\r\n]+)") do
        local params = {}
        for param in style_line:gmatch("([^,]+)") do
            table.insert(params, param:match("^%s*(.-)%s*$"))
        end
        if #params >= 7 then
            local name = params[1]
            local fontname = params[2]
            local fontsize = params[3]
            if not parsed_style_map[name] then
                table.insert(parsed_style_order, name)
            end
            parsed_style_map[name] = { 
                font = fontname, 
                size = tonumber(fontsize) or 0,
                primary_color = params[4],
                secondary_color = params[5],
                outline_color = params[6],
                back_color = params[7]
            }
        end
    end
end

local function guess_font_from_metadata()
    if not options.only_modify_default_font then return end
    if not sub_data or not sub_data:find("Styles%]") then return end

    local blacklist = options.blacklist
    local whitelist = { "default" }

    local function matches_whitelist(name)
        local lower = name:lower()
        for _, pat in ipairs(whitelist) do
            if lower == pat or lower:find(pat) then
                return true
            end
        end
        return false
    end
    
    build_style_map()

    -- Avoid small-sized fonts, usually used for signs
    local scale = get_playres_scale()
    local minimum_size = math.floor(18 * scale + 0.5)

    -- Styles with these exact names are almost always the dialogue style
    local preferred = { default = true, main = true, dialogue = true, dialog = true }

    local freq = {}
    local named = {}
    local styleDetails = {}
    local orderKeys = {}
    local max_freq = 0
    local max_count = 0
    printDebug("Fonts guessing from:")
    
    for _, name in ipairs(parsed_style_order) do
         local info = parsed_style_map[name]
         if not matches_blacklist(name) and info.size > minimum_size then
            local key = info.font .. "|" .. info.size

            -- "Default" in Arial is the untouched Aegisub template style, usually unused
            if preferred[name:lower()] and info.font:lower() ~= "arial" then
                named[key] = (named[key] or 0) + 1
            end

            if not freq[key] then
                freq[key] = 0
                table.insert(orderKeys, key)
            end
            freq[key] = freq[key] + 1

            if freq[key] > max_freq then
                max_freq = freq[key]
                max_count = 1
            elseif freq[key] == max_freq then
                max_count = max_count + 1
            end

            styleDetails[key] = styleDetails[key] or {}
            local style_info = {
                name = name,
                font = info.font,
                size = info.size,
                primary_color = info.primary_color,
                secondary_color = info.secondary_color,
                outline_color = info.outline_color,
                back_color = info.back_color
            }
            table.insert(styleDetails[key], style_info)

            printDebug(string.format("Style: %s - %s, %s, %s, %s, %s, %s",
                    name, info.font, info.size,
                    info.primary_color, info.secondary_color, info.outline_color, info.back_color))
        end
    end
    
    style_combinations = #orderKeys

    if next(freq) ~= nil then
        printDebug("Font+Size frequencies:")
        for key, count in pairs(freq) do
            printDebug("  " .. key .. ": " .. count)
        end
    end

    -- Choose the key to replace
    local chosenKey, firstTiedKey = nil, nil

    -- Prefer the key with a dialogue-like style name, the most common one if there are several
    local best_named = 0
    for _, key in ipairs(orderKeys) do
        local count = named[key] or 0
        if count > best_named or (count > 0 and count == best_named and freq[key] > freq[chosenKey]) then
            chosenKey, best_named = key, count
        end
    end

    -- Otherwise choose the most common key
    for _, key in ipairs(orderKeys) do
        if chosenKey then break end
        if freq[key] == max_freq then
            -- Choose from the ones that are the most common
            if not firstTiedKey then
                firstTiedKey = key
            end
            -- If theres more than 1 key tied in first place
            if max_count > 1 then
                -- Try to match it to the whitelist to decide
                for _, style_info in ipairs(styleDetails[key]) do
                    if matches_whitelist(style_info.name) then
                        chosenKey = key
                        break
                    end
                end
            end
            if chosenKey then break end
        end
    end
    if not chosenKey then
        chosenKey = firstTiedKey
    end

    -- For some reason, this runs faster than auto-selecting subtitles
    -- So sub_data can have old information
    -- If sub_data happens to have only blacklisted styles, it will error
    -- And only doing a return here will make it so it has enough time for sub_data
    -- to update to the new track
    -- I've spent so much time debugging this.
    if not chosenKey then
        printDebug("No key was chosen!")
        return
    end

    default_styles = styleDetails[chosenKey]
    matching_styles = {}

    -- TODO: If it uses the same font and the size is similar, consider it too? Need to test.

    for _, style_info in ipairs(default_styles) do
        table.insert(matching_styles, style_info.name)
        matching_styles[style_info.name] = {
            name = style_info.name,
            font = style_info.font,
            size = tonumber(style_info.size),
            primary_color = style_info.primary_color,
            secondary_color = style_info.secondary_color,
            outline_color = style_info.outline_color,
            back_color = style_info.back_color
        }
    end

    local style_list_str = (#matching_styles > 0 and table.concat(matching_styles, ", ")) or "none"
    print(string.format("Heuristic approach chose: replacing font '%s' (size %s) used by %d styles: %s",
        default_styles[1] and default_styles[1].font or "nil",
        default_styles[1] and default_styles[1].size or "nil",
        #matching_styles,
        style_list_str))
end

local function abort_ffmpeg()
    if abort_handle then
        mp.abort_async_command(abort_handle)
        abort_handle = nil
    end
end

local function stop_probe()
    if probe_timer then
        probe_timer:kill()
        probe_timer = nil
    end
    if probe_readahead then
        mp.set_property_number("demuxer-readahead-secs", probe_readahead)
        probe_readahead = nil
    end
end

-- Find the most used font+size combination in "Dialogue:" lines and apply it.
-- With min_votes, only a clear winner is accepted.
local function apply_detected_font(content, source, start_time, min_votes)
    local scale = get_playres_scale()
    local minimum_size = math.floor(18 * scale + 0.5)

    local font_size_usage = {}
    local seen = {}
    local max_usage = 0
    local total_usage = 0
    local most_used_key = nil

    for event in content:gmatch("[^\r\n]+") do
        local start, style, text = event:match("^Dialogue:[^,]*,([^,]+),[^,]*,([^,]+),[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)$")
        style = style and style:match("^%s*(.-)%s*$")
        local info = parsed_style_map[style]
        -- Ignore empty lines and complex inline ASS override tags
        local is_sign = text and (text:match("\\[%a]+%(") or text:match("\\p[1-9]") or text:match("\\f[snra]"))
        if info and not is_sign and text:gsub("{[^}]*}", ""):match("%S")
            and not matches_blacklist(style) and info.size > minimum_size then
            local key = info.font .. "|" .. info.size
            -- Multiple layers of the same subtitle only get one vote per font and size
            seen[key] = seen[key] or {}
            if not seen[key][start] then
                seen[key][start] = true
                font_size_usage[key] = (font_size_usage[key] or 0) + 1
                total_usage = total_usage + 1
                if font_size_usage[key] > max_usage then
                    max_usage = font_size_usage[key]
                    most_used_key = key
                end
            end
        end
    end

    if not most_used_key then
        return false
    end

    if min_votes and (max_usage < min_votes or max_usage < 0.8 * total_usage) then
        return false
    end

    local end_time = mp.get_time()
    local duration_taken = end_time - start_time

    local target_font, target_size_str = most_used_key:match("^(.-)|(.*)$")
    local target_size = tonumber(target_size_str) or 0

    default_styles = {}
    matching_styles = {}

    for name, info in pairs(parsed_style_map) do
        if info.font == target_font and math.abs(info.size - target_size) <= 1 then
            local style_data = {
                name = name,
                font = info.font,
                size = info.size,
                primary_color = info.primary_color,
                secondary_color = info.secondary_color,
                outline_color = info.outline_color,
                back_color = info.back_color
            }
            table.insert(default_styles, style_data)
            table.insert(matching_styles, name)
            matching_styles[name] = style_data
        end
    end

    local style_list = table.concat(matching_styles, ", ")
    print(string.format("%s detected font: %s (Size: %s) used by [%s] (%.4fs)", source, target_font, target_size, style_list, duration_taken))

    -- Apply the new detected default style
    apply_ass_style()
    return true
end

-- Read cached future lines with their ASS style, without seeking.
-- Shifting sub-delay makes a future line the "current" one for sub-text/ass-full.
-- Everything runs as a single command list, so other scripts never see the temporary delay.
-- The video thread can still draw a frame in between, so subtitles are hidden during the list,
-- and it only runs when nothing is on screen, so hiding them changes nothing either.
local function probe_cached_lines(probed)
    local now = mp.get_property_number("time-pos")
    local delay = mp.get_property_number("sub-delay")
    local visibility = mp.get_property("sub-visibility")
    local lines = mp.get_property_native("sub-lines")
    if not now or not delay or not visibility or not lines then
        return
    end

    -- Empty events (no text, or only override tags) draw nothing, so they don't count as on screen
    for event in (mp.get_property("sub-text/ass-full") or ""):gmatch("[^\r\n]+") do
        local text = event:match("^Dialogue:[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,[^,]*,(.*)$") or event
        if text:gsub("{[^}]*}", ""):match("%S") then
            return
        end
    end
    local sub_now = now - delay
    local guard = 0.5 * mp.get_property_number("speed", 1)
    for _, line in ipairs(lines) do
        if line.start > sub_now - 0.05 and line.start < sub_now + guard then
            return
        end
    end

    local duration = mp.get_property_number("duration") or math.huge
    local candidates = {}
    for _, line in ipairs(lines) do
        local length = (line["end"] or line.start) - line.start
        -- Skip very short or long lines and the ending
        if length >= 0.4 and length <= 9 and line.start < duration * 0.9 and not probed[line.start] then
            table.insert(candidates, line)
        end
    end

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
    if tonumber(generation) ~= track_generation then
        return
    end
    for line in text:gmatch("[^\r\n]+") do
        -- A line can be probed twice when lines overlap, only count it once
        probe_lines[line] = true
    end
end)

mp.register_script_message("probe-done", function(generation)
    if tonumber(generation) ~= track_generation or not probe_timer or not parsed_style_map then
        return
    end
    local content = {}
    for line in pairs(probe_lines) do
        table.insert(content, line)
    end
    if apply_detected_font(table.concat(content, "\n"), "Cached subtitles", probe_start, 8) then
        stop_probe()
    end
end)

local function run_ffmpeg(start_time)
    local path = mp.get_property("path")
    local track = mp.get_property_native("current-tracks/sub")
    
    if not path or not track or not track["ff-index"] then
        return
    end

    local input = path
    if track.external then
        input = track["external-filename"]
        if not input then return end
    end

    local video_duration = mp.get_property_native("duration") or 0
    local seek_time = 0
    if video_duration > 0 then
        -- Seek to the middle to avoid the opening and ending
        seek_time = video_duration * 0.5
    end

    -- Take a sample of the subtitle track to get the most used font+size combination
    local args = {
        "ffmpeg", 
        "-loglevel", "quiet", 
        "-ss", string.format("%.2f", seek_time),
        "-i", input,
        "-t", "60",
        "-map", "0:" .. track["ff-index"], 
        "-f", "ass", 
        "-"
    }

    -- Abort any pending FFmpeg process from a previous call
    abort_ffmpeg()

    local generation = track_generation
    local handle
    handle = mp.command_native_async({
        name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true
    }, function(success, res, err)
        -- An aborted process can finish after a new one started, don't clear the new handle
        if abort_handle == handle then
            abort_handle = nil
        end

        if not success or not res or res.status ~= 0 then
            return
        end

        -- The subtitle track changed while FFmpeg was running
        if generation ~= track_generation or mp.get_property("path") ~= path or not parsed_style_map then
            return
        end

        local content = res.stdout
        if not content or content == "" then
            return
        end

        if not apply_detected_font(content, "FFmpeg", start_time) then
            printDebug(string.format("Could not detect font (%.4fs)", mp.get_time() - start_time))
        end
    end)
    abort_handle = handle
end

-- Bound synchronous reads on the script thread. Larger files use the normal probe.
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

local function get_default_font_and_styles()
    -- Heuristic guess of the "default" font, based on the most used style.
    guess_font_from_metadata()

    -- Apply the guessed styles immediately
    apply_ass_style()

    -- Every style is modified, no need to find the default one
    if not options.only_modify_default_font then
        return
    end

    -- The heuristic approach can fail sometimes, so try to find the actual default font
    -- from the cached subtitle lines, then using ffmpeg.
    -- They are slower, hence we apply the heuristic first since it's basically instant.

    -- Don't bother with only 1 style, thats the default.
    if style_combinations == 1 then
        return
    end

    local start_time = mp.get_time()

    local track = mp.get_property_native("current-tracks/sub")
    if track and track.external then
        local content = read_external_ass(track["external-filename"])
        if content and apply_detected_font(content, "External ASS", start_time) then
            return
        end
    end

    -- Probing segmented files (ordered chapters, EDL, discs) would switch the subtitle segment for good
    local demuxer = mp.get_property("current-demuxer")
    if demuxer == "timeline" or demuxer == "disc"
        or mp.get_property("play-direction") == "backward"
        or mp.get_property_number("sub-speed", 1) ~= 1
        or mp.get_property_number("sub-fps", 0) ~= 0 then
        run_ffmpeg(start_time)
        return
    end

    -- Without the cache only ~1s of embedded subtitles is read ahead, too little to probe.
    -- If enabled, read further ahead while probing (still limited by demuxer-max-bytes).
    -- External subtitle files are always loaded whole.
    if mp.get_property("cache") ~= "yes" and not (track and track.external) then
        if not options.raise_readahead then
            run_ffmpeg(start_time)
            return
        end
        probe_readahead = mp.get_property_number("demuxer-readahead-secs")
        mp.set_property_number("demuxer-readahead-secs", 3600)
    end

    local probed = {}
    probe_lines = {}
    probe_start = start_time
    probe_timer = mp.add_periodic_timer(0.25, function()
        -- No need to wait for the deadline if every line has been probed and no more are being read
        if mp.get_time() - start_time > PROBE_DEADLINE
            or (probe_cached_lines(probed) and mp.get_property_bool("demuxer-cache-idle")) then
            stop_probe()
            printDebug("Not enough cached subtitle lines, using FFmpeg")
            run_ffmpeg(start_time)
        end
    end)
end

should_conserve = function()
    local first_color = nil
    for _, style_info in ipairs(default_styles) do
        local outline_color = style_info.outline_color
        if outline_color then
            if not first_color then
                first_color = outline_color
            elseif first_color ~= outline_color then
                return true
            end
        end
    end

    -- If theres only one outline color, give priority to the one in ass overrides
    -- If theres multiple, conserve, since:
    -- If it contains black, its probably the default font, and the other colors are the ALTs
    -- If it doesnt, trying to guess what to replace and not is a pain, so just conserve.

    return false
end

local function hex_to_rgb(h)
    h = h:gsub("^#", "")
    if #h == 3 then
        h = h:sub(1, 1) .. h:sub(1, 1) .. h:sub(2, 2) .. h:sub(2, 2) .. h:sub(3, 3) .. h:sub(3, 3)
    end
    h = h:sub(-6)
    local r = tonumber(h:sub(1, 2), 16) or 0
    local g = tonumber(h:sub(3, 4), 16) or 0
    local b = tonumber(h:sub(5, 6), 16) or 0
    return r, g, b
end

local function srgb_to_linear(c)
    c = c / 255.0
    if c <= 0.03928 then
        return c / 12.92
    else
        return ((c + 0.055) / 1.055) ^ 2.4
    end
end

local function luminance_from_hex(h)
    local r, g, b = hex_to_rgb(h)
    local rl = srgb_to_linear(r)
    local gl = srgb_to_linear(g)
    local bl = srgb_to_linear(b)
    return 0.2126 * rl + 0.7152 * gl + 0.0722 * bl
end

-- Prefix the style with the style names, so it only changes them.
prefix_style = function(scaled_style)
    local all_parts = {}
    local conserve = should_conserve()
    -- How dark the outline needs to be to be replaced
    local DARKNESS_THRESHOLD = 0.03

    -- if conserve and options.conserve_style_color and options.debug then
    --     print("More than 1 color detected in the font! Conserving colors.")
    -- end

    for _, style_name in ipairs(matching_styles) do
        local parts = {}
        local info = matching_styles[style_name]

        for param in scaled_style:gmatch("([^,]+)") do
            local key, value = param:match("^([^=]+)=(.+)$")

            if key and value then
                if options.conserve_style_color and conserve and key:find("Colour$") then
                    local color_field = key:lower():gsub("colour", "_color")

                    -- Decide if the specific color should be modified
                    local modify = false
                    if info and color_field and info[color_field] then
                        local colorval = tostring(info[color_field])
                        local hex = colorval:match("([0-9a-fA-F]+)$")

                        if hex and #hex >= 6 then
                            hex = hex:sub(-6):lower()
                            hex = hex:sub(5, 6) .. hex:sub(3, 4) .. hex:sub(1, 2)

                            local lum = luminance_from_hex(hex)

                            if ((color_field == "outline_color" or color_field == "back_color") and lum <= DARKNESS_THRESHOLD)
                                or (color_field == "primary_color" and hex == "ffffff")
                                or (color_field == "secondary_color" and hex == "ff0000") then
                                modify = true
                            end
                        end
                    end

                    if modify then
                        table.insert(parts, style_name .. "." .. key .. "=" .. value)
                    end
                else
                    table.insert(parts, style_name .. "." .. key .. "=" .. value)
                end
            else
                table.insert(parts, param)
            end
        end
        table.insert(all_parts, table.concat(parts, ","))
    end

    return table.concat(all_parts, ",")
end

apply_ass_style = function()
    local style = styles.ass[options.ass_index]
    if not style then return end

    -- If its the "Default" style, use the user's mpv.conf style
    if style == "" and existing_sub_style ~= nil then
        set_property_if_diff("sub-ass-style-overrides", existing_sub_style)
        return
    end

    -- Scale the style based on the PlayRes
    local scale = get_playres_scale()
    local scaled_style = style

    if options.alternate_size and #default_styles > 0 then
        scale = scale * options.alternate_font_scale

        local first_style = default_styles[1]
        if first_style then
            local size = first_style.size
            local existing_fs = scaled_style:match("FontSize=([%d%.]+)")

            if options.ass_font_size ~= 0 or existing_fs then
                size = existing_fs and tonumber(existing_fs) or options.ass_font_size
                size = math.floor(size * scale + 0.5)
            end

            if size then
                size = math.floor((options.alternate_font_scale * tonumber(size)) + 0.5)
                scaled_style = scaled_style:gsub(",?FontSize=[%d%.]+", "")
                scaled_style = scaled_style .. ",FontSize=" .. tostring(size)
            end
        end
    else
        local existing_fs = scaled_style:match("FontSize=([%d%.]+)")
        -- Override also if not on alternate size
        if options.ass_font_size ~= 0 or existing_fs then
            -- If scaled_style already contains a FontSize= value, use that as the base size.
            local base_size = existing_fs and tonumber(existing_fs) or options.ass_font_size
            -- Remove any existing FontSize=... to avoid duplication when appending the computed value
            scaled_style = scaled_style:gsub(",?FontSize=[%d%.]+", "")
            local size = math.floor(base_size * scale + 0.5)
            scaled_style = scaled_style .. ",FontSize=" .. tostring(size)
        end
    end

    scaled_style = scale_ass_style(scaled_style, scale)

    if #matching_styles > 0 then
        scaled_style = prefix_style(scaled_style)
    end

    -- local aspect_ratio = mp.get_property("video-params/aspect-name")
    -- Doesnt work since it can be nil when launching, width and height cant be nil
    local w = mp.get_property("video-params/w", 1920)
    local h = mp.get_property("video-params/h", 1080)
    local dar = w / h
    local dar_r = math.floor(dar * 100 + 0.5) / 100
    local aspect_ratio = string.format("%.2f:1", dar_r)

    -- Fallback LayoutRes if not in 16:9 (can mess up subtitles)
    if aspect_ratio ~= "1.78:1" then
        scaled_style = scaled_style .. ",LayoutResX=0,LayoutResY=0"
    end

    set_property_if_diff("sub-ass-style-overrides", scaled_style)

    if options.set_sub_pos then set_property_if_diff("sub-pos", 98) end
end

local function apply_non_ass_style()
    local style = styles.non_ass[options.non_ass_index]
    if not style then return end

    -- Use the style's FontSize if it has one, otherwise the default
    local font_size = style.font_size or options.default_font_size
    if options.alternate_size then
        font_size = math.floor(options.alternate_font_scale * font_size + 0.5)
    end

    set_property_if_diff("sub-font-size", font_size)

    for key, value in pairs(style) do
        if key ~= "name" and key ~= "font_size" then
            local mpv_property_name = "sub-" .. string.gsub(key, "_", "-")
            set_property_if_diff(mpv_property_name, value)
        end
    end

    if options.set_sub_pos then set_property_if_diff("sub-pos", 98) end
end

local function save_config()
    local config_path = utils.join_path(get_config_path(), "customise_font.conf")

    local dynamic = {
        ass_index = options.ass_index,
        non_ass_index = options.non_ass_index,
        alternate_size = options.alternate_size and "yes" or "no"
    }

    local lines = {}
    local handled = {}
    local file = io.open(config_path, "r")
    if file then
        for line in file:lines() do
            local key = line:match("^%s*([%w_]+)%s*=")
            if key and dynamic[key] then
                table.insert(lines, string.format("%s=%s", key, dynamic[key]))
                handled[key] = true
            else
                table.insert(lines, line)
            end
        end
        file:close()
    end

    for key, value in pairs(dynamic) do
        if not handled[key] then
            table.insert(lines, string.format("%s=%s", key, value))
        end
    end

    file = io.open(config_path, "w")
    if file then
        file:write(table.concat(lines, "\n"))
        file:close()
    end
end

local function is_ass_subtitle()
    if ass_subtitle == nil then
        local track = mp.get_property_native("current-tracks/sub")
        ass_subtitle = track and track.codec == "ass"
    end

    return ass_subtitle
end

local function toggle_font_size()
    options.alternate_size = not options.alternate_size
    if is_ass_subtitle() then
        apply_ass_style()
        mp.osd_message("ASS Font Size: " .. (options.alternate_size and "Alt" or "Normal"), 2)
    else
        apply_non_ass_style()
        mp.osd_message("SRT Font Size: " .. (options.alternate_size and "Alt" or "Normal"), 2)
    end
end

local function cycle_styles(direction)
    if is_ass_subtitle() then
        options.ass_index = (options.ass_index + direction - 1) % #styles.ass + 1
        apply_ass_style()
        local style_str = styles.ass[options.ass_index]
        local style_name = style_str:match("FontName=([^,]+)") or "Default"
        mp.osd_message("ASS Style: " .. style_name .. " (" .. options.ass_index .. ")", 2)
    else
        options.non_ass_index = (options.non_ass_index + direction - 1) % #styles.non_ass + 1
        apply_non_ass_style()
        mp.osd_message("SRT Style: " .. styles.non_ass[options.non_ass_index].name, 2)
    end
end

-- Change default font when the subtitles are changed
mp.observe_property("current-tracks/sub", "native", function(name, value)
    if existing_sub_style == nil then
        existing_sub_style = mp.get_property("sub-ass-style-overrides");
    end

    track_generation = track_generation + 1
    abort_ffmpeg()
    stop_probe()

    ass_subtitle = nil
    cached_scale = nil
    parsed_style_map = nil
    parsed_style_order = nil
    if is_ass_subtitle() then
        printDebug("Detected change in subtitle tracks!")
        sub_data = mp.get_property("sub-ass-extradata") or ""
        get_default_font_and_styles()
    else
        apply_non_ass_style()
    end
end
)

-- Save config on shutdown
mp.register_event("shutdown", function()
    save_config()
end)

local function reload()
    package.loaded["styles"] = nil
    package.loaded["custom-styles"] = nil
    styles = require("styles")
    cycle_styles(0)
end

-- Key Bindings
mp.add_key_binding("k", "cycle_styles_forward", function() cycle_styles(1) end)
mp.add_key_binding("K", "cycle_styles_backward", function() cycle_styles(-1) end)
mp.add_key_binding("Ctrl+k", "toggle_font_size", toggle_font_size)
mp.add_key_binding("Ctrl+r", "reload", reload)
