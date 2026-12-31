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

return function(style, scale, primary, options)
    local alternate = options.alternate_size and primary
    local factor = alternate and scale * options.alternate_font_scale or scale
    local size = tonumber(style:match("FontSize=([%d%.]+)"))
    if size or options.ass_font_size ~= 0 then
        size = math.floor((size or options.ass_font_size) * factor + 0.5)
    end
    if alternate then
        -- Preserve the separate rounding step for explicitly sized fonts.
        size = math.floor((size or primary.size) * options.alternate_font_scale + 0.5)
    end
    if size then
        style = style:gsub(",?FontSize=[%d%.]+", "") .. ",FontSize=" .. size
    end

    return (scale_ass_style(style, factor))
end
