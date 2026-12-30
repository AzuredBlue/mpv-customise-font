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
    local ui = panel.connect()
    if ui then
        ui.message(text, detail, seconds)
    else
        local plain = text:gsub("[\1\253-\255]", "")
        local stop = plain:find("[^\128-\191]", 49)
        if stop then plain = plain:sub(1, stop - 1) .. "…" end
        mp.osd_message(detail and plain .. "  " .. detail or plain, seconds)
    end
end

local width, picker = 318, 308
local track, length = 80, 174

function panel.new(ui, fields, channels, section)
    local view, rows = {}, {}
    local draw = ui.draw
    local x, y, S, py
    local px = width + 8
    local open = ui.spring(0, 330, 27, 0.005)
    local toggle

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
        if i == 1 and view.count > 1 and mx < 100 then return i, mx < 53 and -1 or 1 end
        if type(fields[i].kind) == "number" then
            if mx > width - 40 then return i, 1 end
            if mx > width - 138 and mx < width - 104 then return i, -1 end
        end
        return i
    end

    function view.paint(put, theme, w, h, dt, p, a)
        local C = theme.colors
        local height = #fields * 35 + 9
        local left = math.min(theme.left * theme.scale, w * 0.15)
        y = math.min(theme.top * theme.scale, h * 0.3)
        local room = h - y - math.min(theme.bottom * theme.scale, h * 0.22)
        S = math.min(theme.scale, (w - left - math.min(theme.right * theme.scale, w * 0.15)) / (width + 8 + picker), room / (height + 40))
        x = left - (1 - p) * 12 * S
        py = math.min(height - 149, math.max(0, (view.focus - 1) * 35 - 52))
        local function row(i, left, top, wide, first, last, chosen)
            rows[i] = rows[i] or {}
            rows[i].chosen = chosen
            ui.row(put, C, S, rows[i], view.hot == i, view.down == i, first, last,
                x + (left + 6) * S, y + top * S, (wide - 12) * S, a, nil, dt)
        end
        local function label(text, left, cy, ink, align, size, weight, clip)
            put(draw.text(text, x + left * S, y + cy * S, (size or 13) * S, ink, a,
                { an = align or 4, weight = weight, extra = clip }))
        end
        local function box(left, top, wide, tall, radius, fill)
            put(draw.shape(draw.rect(x + left * S, y + top * S, wide * S, tall * S, radius * S), fill, a))
        end
        ui.plate(put, S, x, y, width * S, height * S, 20 * S, a, C.surface)
        for i, field in ipairs(fields) do
            local cy = 22 + (i - 1) * 35
            local selected = view.focus == i
            row(i, 0, cy - 16, width, i == 1, i == #fields, selected)
            local ink = selected and view.hot ~= i and C.primary or C.ink
            if i == 1 and view.count > 1 then
                label("‹", 22, cy, ink, 5, 20)
                label(view.position .. "/" .. view.count, 53, cy, ink, 5, 12, 600)
                label("›", 84, cy, ink, 5, 20)
            else
                label(field.label, 18, cy, ink)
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
                    label("−", width - 121, cy, ink, 5, 16)
                    label("+", width - 23, cy, ink, 5, 16)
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
        if view.hint then
            local text, wide = draw.fit(view.hint, 12 * S, 500, (width - 24) * S)
            ui.plate(put, S, x, y + (height + 8) * S, wide + 24 * S, 32 * S, 16 * S, a, C.surface)
            label(text, 12, height + 24, view.warning and C.primary or C.dim, 4, 12)
        end
        if view.channel then
            open.t = 1
            local slide = open:step(dt)
            a = a * math.min(1, slide)
            local left = px + (1 - slide) * 12
            ui.plate(put, S, x + left * S, y + py * S, picker * S, 149 * S, 20 * S, a, C.surface)
            for j, name in ipairs(channels) do
                local cy = py + 22 + (j - 1) * 35
                local selected = j == view.channel
                row(#fields + j, left, cy - 16, picker, j == 1, j == #channels, selected)
                label(name, left + 18, cy, selected and view.hot ~= #fields + j and C.primary or C.ink)
                label(tostring(view.rgba[j]), left + picker - 18, cy, C.ink, 6, 13, 600)
                ui.slider(put, C, S * 0.8, x + (left + track) * S, y + (cy - 16) * S, length / 0.8,
                    length / 0.8 * view.rgba[j] / 255, selected and view.down == #fields + j, a)
            end
        else
            open:set(0)
        end
        local right = left + (view.channel and px + picker or width) * S
        if view.right ~= right or view.y ~= y or view.left ~= left then
            mp.set_mouse_area(math.floor(left), math.floor(y), math.ceil(right), math.ceil(y + height * S), section)
            view.right, view.y, view.left = right, y, left
        end
    end
    return view
end

return panel
