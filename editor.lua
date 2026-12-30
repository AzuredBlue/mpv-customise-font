local mp = require "mp"
local overlay = mp.create_osd_overlay("ass-events")
local editor = {}
local panel = require "panel"

local mouse_section = mp.get_script_name() .. "_editor_mouse"
local picker_section = mouse_section .. "_picker"
local channels = {"Red", "Green", "Blue", "Opacity"}
local accents = {"7070FF", "89DD70", "FFAB70", "FFFFFF"}
local bar_x, bar_width = 114, 272
local row_height, slider_height = 24, 23

local function escape(value)
    return (tostring(value):gsub("[\1\r\n\253-\255]", ""):gsub("[\\{}]", {["\\"]="\\\226\129\160", ["{"]="\\{", ["}"]="}\226\129\160"}))
end

local function draw_picker(y, rgba, channel, rect, label)
    rect(356, y - row_height + 2, 30, 16, string.format("%02X%02X%02X", rgba[3], rgba[2], rgba[1]))
    for j, name in ipairs(channels) do
        local fill = math.floor(bar_width * rgba[j] / 255 + 0.5)
        label(26, y, 18, channel == j and "FFFFFF" or "CCCCCC", name)
        if j == channel then label(10, y, 18, "FFFFFF", "›") end
        rect(bar_x, y + 7, bar_width, 7, "555555")
        rect(bar_x, y + 7, fill, 7, accents[j])
        rect(bar_x + fill - 2, y + 2, 4, 17, "FFFFFF")
        label(397, y, 18, "FFFFFF", rgba[j])
        y = y + slider_height
    end
    return y + 3
end

function editor.open(styles, index, ass, size, preview)
    if editor.cancel then return end
    -- Store drafts by ASS index, even when SRT skips fontless presets.
    local presets = ass and styles.editable or styles.srt
    local drafts, position = {}, 1
    for i, source in ipairs(presets) do
        if source == index then position = i end
    end
    if not presets[1] then return panel.message("No editable styles") end
    index = presets[position]

    local fields, bindings = {}, {}
    for _, field in ipairs(styles.fields) do
        if field.key ~= "secondary_color" and (ass or field.key ~= "margin") then
            fields[#fields+1] = field
        end
    end
    local draft, focus, input, warning = styles.ass[index], 1
    local channel, dragging -- No selected channel means the picker is closed.
    local rows, sliders, scale_x, scale_y
    local ui, view, repeat_button

    local function components()
        local field = fields[focus]
        local hex = styles.value(draft, field) or ""
        if not hex:match("^#%x%x%x%x%x%x") then hex = field.key == "color" and "#FFFFFF" or "#000000" end
        local rgba = {}
        for byte in hex:gmatch("%x%x") do rgba[#rgba+1] = tonumber(byte, 16) end
        rgba[4] = rgba[4] or 255
        return rgba
    end

    local function render()
        local kind = fields[focus].kind
        local hint
        if kind == "text" then hint = #presets > 1 and "← → Style   Type font" or "Type a font" end
        if kind == "color" then hint = channel and "← Close    ↑ ↓ Channel    − + Value" or "→ Open picker" end
        if view then
            view.focus, view.input, view.channel = focus, input, channel
            view.hint = warning or (kind == "text" and "Type a font name"
                or kind == "color" and (channel and "Value" or "Open picker"))
            view.warning = warning
            view.position, view.count = position, #presets
            if channel then view.rgba = components() end
            view.values = {}
            for i, field in ipairs(fields) do view.values[i] = styles.value(draft, field) end
            return ui.redraw()
        end
        local w, h = mp.get_osd_size()
        if not w or w == 0 or h == 0 then return end
        local height = math.max(720, math.ceil(510 * h / w))
        overlay.res_y, overlay.res_x = height, math.floor(height * w / h)
        scale_x, scale_y = overlay.res_x / w, height / h
        rows, sliders = {}, nil
        local lines = {}
        local function label(x, y, size, color, text)
            lines[#lines+1] = string.format(
                [[{\an7\pos(%d,%d)\bord2\3c&H000000&\shad0\q2\fs%d\1c&H%s&}%s]], x, y, size, color, escape(text))
        end
        local function rect(x, y, width, height, color)
            if width <= 0 then return end
            lines[#lines+1] = string.format(
                [[{\an7\pos(%d,%d)\bord1\3c&H111111&\shad0\1c&H%s&\p1}m 0 0 l %d 0 %d %d 0 %d]],
                x, y, color, width, width, height, height)
        end
        local y = 18
        for i, field in ipairs(fields) do
            local value = styles.value(draft, field)
            if field.kind == "boolean" then value = value and "On" or "Off" end
            rows[i] = y
            if i == focus then
                label(10, y, 20, "FFFFFF", "›")
                if input then value = input .. "│" end
            end
            local color = i == focus and "FFFFFF" or "CCCCCC"
            local title = field.label
            if i == 1 and #presets > 1 then title = ("‹    %d / %d    ›"):format(position, #presets) end
            label(26, y, 20, color, title)
            label(164, y, 20, "FFFFFF", value or "Auto")
            y = y + row_height
            if i == focus and channel then
                sliders = y
                y = draw_picker(y, components(), channel, rect, label)
            end
        end
        mp.set_mouse_area(0, 0, math.ceil(436 / scale_x), math.ceil(y / scale_y), mouse_section)
        if warning or hint then label(26, y + 6, 17, "CCCCCC", warning or hint) end
        overlay.data = table.concat(lines, "\n")
        overlay:update()
    end

    local function update(style)
        draft, warning = style, nil
        drafts[index] = style ~= styles.ass[index] and style or nil
        preview(draft)
        render()
    end

    local function set_field(replacement)
        local key = fields[focus].ass
        local result, count = ("," .. draft):gsub("," .. key .. "=[^,]*", function() return replacement end)
        if count == 0 then result = result .. replacement end
        update(result:sub(2))
    end

    local function change(value, typing)
        input = typing and value or nil
        local field = fields[focus]
        local ok, encoded = pcall(styles.encode, field, value)
        if not ok then
            warning = tostring(encoded):gsub("^.-:%d+: ", "")
            return render()
        end
        set_field("," .. field.ass .. "=" .. encoded)
    end

    local function adjust_channel(step, target)
        if not channel then return end
        local rgba = components()
        local value = math.max(0, math.min(255, target or rgba[channel] + step))
        if rgba[channel] == value and not input and styles.value(draft, fields[focus]) then return render() end
        rgba[channel] = value
        change(string.format("#%02X%02X%02X%02X", rgba[1], rgba[2], rgba[3], rgba[4]))
    end

    local function select_field(i, open_picker)
        if warning and input then return end
        focus, dragging, input, warning = i, false, nil, nil
        channel = open_picker and 1 or nil
        render()
    end

    local function move(step, skip_channels)
        if channel and not skip_channels then
            channel = (channel - 1 + step) % #channels + 1
            return render()
        end
        select_field((focus - 1 + step) % #fields + 1)
    end

    local function cycle(step)
        if #presets < 2 or (warning and input) then return end
        position = (position - 1 + step) % #presets + 1
        index = presets[position]
        input, dragging = nil, false
        update(drafts[index] or styles.ass[index])
    end

    local function adjust(step)
        local field = fields[focus]
        if field.key == "font" then return cycle(step) end
        if field.kind == "color" then
            channel = step > 0 and (channel or 1) or nil
            dragging = false
            return render()
        end
        local value = styles.value(draft, field)
        if field.kind == "boolean" then return change(not value) end
        if field.key == "blur" then
            input = nil
            if step < 0 and (tonumber(value) or 0) <= 0 then return set_field("") end
            if not value then return change(0) end
        end
        local fallback = field.key == "size" and size or 0
        local n = (tonumber(value) or fallback) + step * field.kind
        if math.abs(n) < 1e-9 then n = 0 end
        change(math.max(field.key == "size" and 0.5 or 0, n))
    end

    local function append(text)
        if fields[focus].kind == "color" then
            if text == ">" then return adjust(1) end
            if text == "<" then return adjust(-1) end
            if channel and (text == "-" or text == "+") then
                return adjust_channel(text == "-" and -1 or 1)
            end
        end
        if fields[focus].kind == "boolean" or not text or text == "" then return end
        change((input or "") .. text:gsub("[\r\n]", ""), true)
    end

    local function drag(_, pos)
        if not pos then return end
        if view and not dragging then
            local hot, button
            if pos.hover then hot, button = view.hit(pos) end
            if view.hot ~= hot or view.button ~= button then
                view.hot, view.button = hot, button
                ui.redraw()
            end
        end
        if not dragging then return end
        local fraction = view and view.fraction(pos) or (pos.x * scale_x - bar_x) / bar_width
        adjust_channel(0, math.floor(fraction * 255 + 0.5))
    end

    local function click()
        local pos = mp.get_property_native("mouse-pos")
        if not pos then return end
        if view then
            local i, step = view.hit(pos)
            if not i or (warning and input) then return end
            view.hot, view.button = i, step
            view.down, view.pressed = i, step
            ui.capture(true)
            if i > #fields then
                channel, dragging = i - #fields, step
                if dragging then return drag(nil, pos) end
                return render()
            end
            local kind = fields[i].kind
            select_field(i, kind == "color" and (i ~= focus or not channel))
            if step or kind == "boolean" then adjust(step or 1) end
            if step and type(kind) == "number" then
                local rate = mp.get_property_number("input-ar-rate", 40)
                if rate <= 0 then return end
                local delay = mp.get_property_number("input-ar-delay", 200) / 1000
                repeat_button = mp.add_timeout(delay, function()
                    if view.hot ~= i or view.button ~= step or focus ~= i then return end
                    adjust(step)
                    repeat_button.timeout = 1 / rate
                    repeat_button:resume()
                end)
            end
            return
        end
        if not rows then return end
        local x, y = pos.x * scale_x, pos.y * scale_y
        if x < 12 or x > 436 then return end
        if sliders and y >= sliders and y < sliders + slider_height * #channels then
            channel = math.floor((y - sliders) / slider_height) + 1
            if x < bar_x - 6 or x > bar_x + bar_width + 6 then return render() end
            dragging = true
            drag(nil, pos)
            return
        end
        for i, top in ipairs(rows) do
            if y >= top and y < top + row_height then
                if i == 1 and #presets > 1 and x < 154 then
                    select_field(1)
                    return cycle(x < 82 and -1 or 1)
                end
                return select_field(i, fields[i].kind == "color" and (i ~= focus or not channel))
            end
        end
    end

    local function release()
        dragging = false
        if repeat_button then repeat_button:kill() repeat_button = nil end
        if view then
            view.down, view.pressed = nil, nil
            ui.capture(false)
            drag(nil, mp.get_property_native("mouse-pos"))
            ui.redraw()
        end
    end

    local function connect()
        local current = panel.connect()
        if current == ui then return end
        if ui then
            release()
            mp.set_mouse_area(0, 0, 0, 0, picker_section)
            ui.clear()
        else overlay:remove() end
        ui, view, dragging = current, nil, false
        if ui then
            view = panel.new(ui, fields, channels, mouse_section, picker_section)
            ui.panel(view.paint)
        end
        render()
    end

    local function close(selection)
        mp.disable_key_bindings(mouse_section)
        mp.disable_key_bindings(picker_section)
        if repeat_button then repeat_button:kill() end
        mp.unobserve_property(drag)
        mp.unobserve_property(render)
        mp.unobserve_property(connect)
        for _, name in ipairs(bindings) do mp.remove_key_binding(name) end
        if ui then ui.close() else overlay:remove() end
        editor.cancel = nil
        preview(nil, selection)
    end
    editor.cancel = close

    local function save()
        if warning and input then return end
        input = nil
        local ok, err = styles.save(drafts)
        if not ok then
            warning = err
            return render()
        end
        close(ass and index or position)
        panel.message(next(drafts) and "Styles saved" or "Style selected")
    end

    -- Only capture editor shortcuts while the overlay is visible.
    local function bind(key, fn, flags)
        local name = "style_editor_" .. key
        bindings[#bindings+1] = name
        mp.add_forced_key_binding(key, name, function(event)
            if not ui or not ui.menu then fn(event) end
        end, flags)
    end
    local function pair(previous, next_key, action, step, repeatable)
        local flags = repeatable and {repeatable = true} or nil
        bind(previous, function() action(-step) end, flags)
        bind(next_key, function() action(step) end, flags)
    end
    bind("ESC", function() close() end)
    bind("ENTER", save)
    bind("KP_ENTER", save)
    pair("PGUP", "PGDWN", cycle, 1)
    pair("Shift+TAB", "TAB", function(step) move(step, true) end, 1)
    pair("UP", "DOWN", move, 1, true)
    pair("LEFT", "RIGHT", adjust, 1, true)
    pair("Shift+LEFT", "Shift+RIGHT", adjust_channel, 10, true)
    bind("Ctrl+v", function() append(mp.get_property("clipboard/text")) end)
    bind("Ctrl+BS", function()
        input = nil
        update(styles.base[index])
    end)
    bind("DEL", function()
        input = nil
        local key = fields[focus].ass
        local saved = ("," .. styles.ass[index]):match("," .. key .. "=[^,]*")
        set_field(saved or "")
    end)
    bind("BS", function()
        if fields[focus].kind == "boolean" then return end
        local text = (input or styles.value(draft, fields[focus]) or ""):gsub("[\1-\127\194-\244][\128-\191]*$", "")
        change(text, true)
    end, {repeatable=true})
    bind("any_unicode", function(e)
        if e.event == "down" or e.event == "repeat" or e.event == "press" then append(e.key_text) end
    end, {complex=true, repeatable=true})
    -- Confine mouse capture to the menu so mpv can still drag the window elsewhere.
    for _, section in ipairs({mouse_section, picker_section}) do
        mp.set_key_bindings({
            {"MBTN_LEFT", release, click},
            {"MBTN_LEFT_DBL", "ignore"},
        }, section, "force")
        mp.set_mouse_area(0, 0, 0, 0, section)
        mp.enable_key_bindings(section, "allow-hide-cursor")
    end
    mp.observe_property("mouse-pos", "native", drag)
    mp.observe_property("osd-dimensions", "native", render)
    mp.observe_property(panel.property, "native", connect)
    preview(draft)
    connect()
    if not ui then
        mp.osd_message("", 0)
        render()
    end
end

return editor
