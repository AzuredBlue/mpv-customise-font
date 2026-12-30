local mp = require "mp"
local panel = {}
panel.property = "user-data/expressive-osc/ui"
local kit, directory

-- Recheck on use. Either script can be loaded first, or on its own.
function panel.connect()
    local theme = mp.get_property_native(panel.property)
    if type(theme) ~= "table" or theme.version ~= 1 or type(theme.dir) ~= "string" then return end
    if directory ~= theme.dir then
        local load = loadfile(theme.dir .. "/ui.lua")
        if not load then return end
        local ok, ui = pcall(load, theme)
        if not ok then return end
        kit, directory = ui, theme.dir
    end
    return kit
end

function panel.message(text, detail, seconds)
    if mp.get_property_native(panel.property) then
        mp.commandv("script-message-to", "expressive_osc", "message", text, detail or "", seconds or 2)
    else
        local plain = text:gsub("[\1\253-\255]", "")
        local stop = plain:find("[^\128-\191]", 49)
        if stop then plain = plain:sub(1, stop - 1) .. "…" end
        mp.osd_message(detail and plain .. "  " .. detail or plain, seconds)
    end
end

local width, picker = 318, 308
local track, length = 80, 174

function panel.new(ui, fields, channels, section, picker_section)
    local view, rows = {}, {}
    local draw = ui.draw
    local x, y, S, py
    local px = width + 8
    local open = ui.spring(0, 330, 27, 0.0006)
    local picked, anchor, buttons = nil, nil, {}
    local toggle
    local still = {} -- what the panel was last drawn in full for

    function view.fraction(pos)
        return ((pos.x - x) / S - px - track) / length
    end

    function view.hit(pos)
        if not x or not pos then return end
        local mx, my = (pos.x - x) / S, (pos.y - y) / S
        if view.channel and mx >= px and mx < px + picker and my >= py + 6 and my < py + 143 then
            return #fields + math.floor((my - py - 6) / 35) + 1, mx >= px + track - 6 and mx <= px + track + length + 6
        end
        if mx < 6 or mx > width - 6 or my < 6 or my >= #fields * 35 + 3 then return end
        local i = math.floor((my - 6) / 35) + 1
        if i == 1 and view.count > 1 then
            if mx < 38 then return i, -1 end
            if mx > 68 and mx < 100 then return i, 1 end
        end
        if type(fields[i].kind) == "number" then
            if mx > width - 40 then return i, 1 end
            if mx > width - 138 and mx < width - 104 then return i, -1 end
        end
        return i
    end

    function view.paint(emit, theme, w, h, dt, p, _, emit_above)
        local C = theme.colors
        local height = #fields * 35 + 9
        x = math.min(theme.left * theme.scale, w * 0.15)
        y = math.min(theme.top * theme.scale, h * 0.3)
        local room = h - y - math.min(theme.bottom * theme.scale, h * 0.22)
        local available = w - x - math.min(theme.right * theme.scale, w * 0.15)
        S = math.min(theme.scale, available / (width + 8 + picker), room / (height + 40))
        if view.channel then
            local center = 22 + (view.focus - 1) * 35
            py = math.min(height - 149, math.max(0, center - 74))
            picked, anchor = view.channel, center - py
        end
        local side = view.channel and py
        if view.side ~= side or view.x ~= x or view.y ~= y or view.scale ~= S then
            local areas = {}
            local function area(id, dx, dy, wide, tall)
                local x0, y0 = math.floor(x + dx * S), math.floor(y + dy * S)
                local x1, y1 = math.ceil(x + (dx + wide) * S), math.ceil(y + (dy + tall) * S)
                mp.set_mouse_area(x0, y0, x1, y1, id)
                areas[#areas+1] = {x0=x0, y0=y0, x1=x1, y1=y1}
            end
            area(section, 0, 0, width, height)
            if side then area(picker_section, px, py, picker, 149)
            else mp.set_mouse_area(0, 0, 0, 0, picker_section) end
            ui.capture(view.down ~= nil, areas)
            view.side, view.x, view.y, view.scale = side, x, y, S
        end
        -- A dragged slider changes only its own row and that of its color, so the others are not drawn again.
        local now = {theme, w, h, p, view.focus, view.channel, view.position, view.warning}
        local only = still.rest and (view.down or 0) > #fields
        for i = 1, 8 do only = only and still[i] == now[i] end
        local a, clip, target = 1, ""
        if not only then a, clip = ui.grow(emit, C, S, x, y, width * S, height * S, p) end
        local function put(event) if event then target(clip .. event) end end
        local function row(i, left, top, wide, first, last, chosen)
            rows[i] = rows[i] or {}
            rows[i].chosen = chosen
            ui.row(put, C, S, rows[i], view.hot == i, view.down == i and type(view.pressed) ~= "number", first, last,
                x + (left + 6) * S, y + top * S, (wide - 12) * S, a, nil, dt)
        end
        local function label(text, left, cy, ink, align, size, weight, clip)
            put(draw.text(text, x + left * S, y + cy * S, (size or 13) * S, ink, a,
                { an = align or 4, weight = weight, extra = clip }))
        end
        local function box(left, top, wide, tall, radius, fill)
            put(draw.shape(draw.rect(x + left * S, y + top * S, wide * S, tall * S, radius * S), fill, a))
        end
        local function button(i, dx, cy, icon, step)
            local id = i * step
            local scale = buttons[id] or ui.spring(1, 312, 28)
            buttons[id] = scale
            local hot = view.hot == i and view.button == step
            local down = hot and view.down == i and view.pressed == step
            scale.t = down and 0.9 or hot and 1.12 or 1
            local z = scale:step(dt)
            local radius = 11 * z
            if hot then box(dx - radius, cy - radius, 2 * radius, 2 * radius, radius, down and C.primary or C.tone) end
            put(draw.icon(icon, x + dx * S, y + cy * S, 0.86 * S * z, 0, down and C.on_primary or C.ink, a))
        end
        local function entry(i, field)
            local cy = 22 + (i - 1) * 35
            local selected = view.focus == i
            target = selected and emit_above or emit
            row(i, 0, cy - 16, width, i == 1, i == #fields, selected)
            if i == 1 and view.count > 1 then
                button(i, 22, cy, "left", -1)
                label(view.position .. "/" .. view.count, 53, cy, C.ink, 5, 12, 600)
                button(i, 84, cy, "right", 1)
            else
                label(field.label, 18, cy, C.ink)
            end
            local value = view.values[i]
            if field.kind == "boolean" then
                toggle = toggle or ui.spring(value and 1 or 0, 312, 28)
                toggle.t = value and 1 or 0
                local t = math.max(0, math.min(1, toggle:step(dt)))
                box(width - 54, cy - 10, 36, 20, 10, ui.color.mix(C.track, C.primary, t))
                box(width - 51 + 16 * t, cy - 7, 14, 14, 7, value and C.on_primary or C.ink)
            else
                local right, align, room = width - 18, 6, 196
                if field.kind == "color" then
                    right, room = width - 58, 122
                    box(width - 48, cy - 10, 30, 20, 10, C.dim)
                    box(width - 47, cy - 9, 28, 18, 9, ui.color.hex((value or ""):sub(1, 7)) or C.box)
                elseif field.kind ~= "text" then
                    right, align, room = width - 72, 5, 62
                    button(i, width - 121, cy, "minus", -1)
                    button(i, width - 23, cy, "plus", 1)
                end
                if selected and view.input then
                    local edge = right + (align == 5 and room / 2 or 0)
                    local clip = ("\\clip(%d,0,%d,%d)"):format(x + (edge - room) * S, x + edge * S, h)
                    local text = view.input .. "│"
                    if align == 5 and #view.input < 6 then label(text, right, cy, C.ink, 5, 13, 600)
                    else label(text, edge, cy, C.ink, 6, 13, 600, clip) end
                else
                    local text = value or "Auto"
                    if field.kind == "text" or (field.kind ~= "color" and #text > 6) then text = draw.fit(text, 13 * S, 600, room * S) end
                    label(text, right, cy, value and C.ink or C.dim, align, 13, 600)
                end
            end
        end
        for i, field in ipairs(fields) do if not only or i == view.focus then entry(i, field) end end
        if view.hint and p > 0.94 and not only then
            local arrows = not view.warning and fields[view.focus].kind == "color"
            local inset = arrows and (view.channel and 48 or 34) or 12
            local text, wide = draw.fit(view.hint, 12 * S, 500, (width - inset - 12) * S)
            a = math.min(1, (p - 0.94) / 0.06)
            local cy = height * math.max(1, p) + 24
            ui.plate(emit, S, x, y + (cy - 16) * S, wide + (inset + 12) * S, 32 * S, 16 * S, a, C.surface)
            clip, target = "", emit
            if arrows then
                put(draw.icon(view.channel and "minus" or "arrow", x + 19 * S, y + cy * S, 0.8 * S, 0, C.dim, a))
                if view.channel then put(draw.icon("plus", x + 34 * S, y + cy * S, 0.8 * S, 0, C.dim, a)) end
            end
            label(text, inset, cy, view.warning and C.primary or C.dim, 4, 12)
        end
        open.t = view.channel and 1 or 0
        local f = math.min(p, open:step(dt))
        if f <= 0 then
            open:set(0)
            still = {}
            return
        end
        if not only then a, clip = ui.grow(emit, C, S, x + px * S, y + py * S, picker * S, 149 * S, f, anchor * S) end
        local function slider(j, name)
            local cy = py + 22 + (j - 1) * 35
            target = j == picked and emit_above or emit
            row(#fields + j, px, cy - 16, picker, j == 1, j == #channels, j == picked)
            label(name, px + 18, cy, C.ink)
            label(tostring(view.rgba[j]), px + picker - 18, cy, C.ink, 6, 13, 600)
            ui.slider(put, C, S * 0.8, x + (px + track) * S, y + (cy - 16) * S, length / 0.8,
                length / 0.8 * view.rgba[j] / 255, view.down == #fields + j, a)
        end
        for j, name in ipairs(channels) do if not only or j == picked then slider(j, name) end end
        if not only then
            still = now
            still.rest = not ui.moving
        end
        return only
    end
    return view
end

return panel
