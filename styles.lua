-- Styles in the ASS format, you can copy them from the subtitle file. These are some examples
-- They will scale based on PlayRes
-- You can also specify FontSize to override the one in the config (as some fonts are bigger than others)
local builtins = {
    "FontName=Trebuchet MS,Bold=0,PrimaryColour=&H00FFFFFF,SecondaryColour=&H000000FF,OutlineColour=&H00000000,BackColour=&H00000000,Outline=2,Shadow=1",
    "FontName=LTFinnegan Medium,Bold=0,PrimaryColour=&H00FFFFFF,SecondaryColour=&H000000FF,OutlineColour=&H00000000,BackColour=&H00000000,Outline=1,Shadow=0.23,MarginV=20",
    "FontName=Gandhi Sans,Bold=1,PrimaryColour=&H00FFFFFF,SecondaryColour=&H00FFFFFF,OutlineColour=&H00211211,BackColour=&H7F000000,Outline=1.1,Shadow=0.5,MarginV=20",
    "FontName=SinaNovaW01-Regular,Bold=1,PrimaryColour=&H00FFFFFF,SecondaryColour=&H00FFFFFF,OutlineColour=&H002b2524,BackColour=&H80161010,Outline=1.45,Shadow=0.75,MarginV=20",
    ""
}

local mp = require "mp"
local utils = require "mp.utils"
local M = { base = {}, ass = {} }

-- The editor and both file formats share one description of each setting.
local function field(key, ass, label, kind)
    return {key = key, ass = ass, label = label, kind = kind}
end

M.fields = {
    field("font", "FontName", "Font", "text"),
    field("size", "FontSize", "Size", 0.5),
    field("bold", "Bold", "Bold", "boolean"),
    field("color", "PrimaryColour", "Text color", "color"),
    field("outline", "Outline", "Outline", 0.1),
    field("outline_color", "OutlineColour", "Outline color", "color"),
    field("shadow", "Shadow", "Shadow", 0.1),
    field("shadow_color", "BackColour", "Shadow color", "color"),
    field("blur", "Blur", "Blur", 0.1),
    field("margin", "MarginV", "Vertical margin", 1),
    field("secondary_color", "SecondaryColour", "Secondary", "color"),
}

-- ASS stores transparency followed by BGR. The editor uses RGBA opacity.
local function rgba(value)
    local a, b, g, r = value:match("^&H(%x%x)(%x%x)(%x%x)(%x%x)$")
    if not a then return value end
    return "#" .. r .. g .. b .. (a == "00" and "" or string.format("%02X", 255 - tonumber(a, 16)))
end

function M.encode(field, value)
    local kind = field.kind
    if kind == "color" then
        local hex = tostring(value):match("^#(%x+)$")
        assert(hex and (#hex == 6 or #hex == 8), "Expected #RRGGBB or #RRGGBBAA")
        local alpha = tonumber(hex:sub(7), 16) or 255
        return string.format("&H%02X%s%s%s", 255 - alpha, hex:sub(5,6), hex:sub(3,4), hex:sub(1,2)):upper()
    elseif kind == "boolean" then
        assert(type(value) == "boolean", "Expected true or false")
        return value and "1" or "0"
    elseif kind == "text" then
        assert(type(value) == "string" and value:find("%S") and not value:find("[,\r\n]"), "Enter a font name without commas")
    else
        local n = tonumber(value)
        assert(n and n >= 0 and n < math.huge and (field.key ~= "size" or n > 0), "Invalid " .. field.label)
        return tostring(n)
    end
    return value
end

function M.value(style, field)
    local v = ("," .. style):match("," .. field.ass .. "=([^,]+)")
    if v and field.kind == "color" then return rgba(v) end
    if field.kind == "boolean" then return v == "1" or v == "-1" end
    return v
end

local function compile(entry, defaults)
    if type(entry) == "string" then return entry end
    assert(type(entry) == "table", "Expected a style table or ASS string")
    local parts = {}
    for _, field in ipairs(M.fields) do
        local value = entry[field.key]
        if value == nil then value = defaults[field.key] end
        if value ~= nil and not (field.key == "blur" and value == false) then
            parts[#parts+1] = field.ass .. "=" .. M.encode(field, value)
        end
    end
    parts[#parts+1] = entry.extra or defaults.extra
    assert(#parts > 0, "Empty style")
    return table.concat(parts, ",")
end

local function mpv_color(value)
    if not value then return end
    local hex = rgba(value)
    if hex == value then return value end
    return "#" .. (#hex == 9 and hex:sub(8) or "FF") .. hex:sub(2,7)
end

function M.to_srt(style, default_size)
    local p = {}
    for k, v in style:gmatch("(%w+)=([^,]+)") do p[k] = v end
    return {
        ["sub-font"] = p.FontName,
        ["sub-bold"] = p.Bold == "1" or p.Bold == "-1",
        ["sub-border-color"] = mpv_color(p.OutlineColour),
        ["sub-shadow-color"] = mpv_color(p.BackColour),
        ["sub-border-size"] = (tonumber(p.Outline) or 0) * 2,
        ["sub-shadow-offset"] = (tonumber(p.Shadow) or 0) * 2,
        ["sub-blur"] = tonumber(p.Blur) or 0,
        ["sub-font-size"] = tonumber(p.FontSize) and tonumber(p.FontSize) * 2 or default_size,
        ["sub-color"] = p.PrimaryColour ~= "&H00FFFFFF" and mpv_color(p.PrimaryColour) or nil,
    }
end

local file = require "style_file"
local path = utils.join_path(mp.get_script_directory(), "custom-styles.lua")
local source, read_error = file.read(path)

local function load_styles()
    if read_error then error(read_error) end
    local config = source and require("custom-styles") or builtins
    local entries, defaults = config.styles or config, config.defaults or {}
    assert(#entries > 0, "No styles defined")
    for i, entry in ipairs(entries) do
        local valid, style = pcall(compile, entry, defaults)
        if not valid then error("Style " .. i .. ": " .. style, 0) end
        M.base[i] = style
    end
end

local ok, err = pcall(load_styles)
if not ok then
    M.base, M.error = builtins, tostring(err)
    mp.msg.error(M.error)
end
if M.base[#M.base] ~= "" then table.insert(M.base, "") end

-- Both formats reference the same ASS strings. SRT requires a font name.
local function index_presets()
    M.editable, M.srt = {}, {}
    for i, style in ipairs(M.ass) do
        if style ~= "" then table.insert(M.editable, i) end
        if style:find("FontName=[^,]+") then table.insert(M.srt, i) end
    end
end

function M.save(drafts)
    if not next(drafts) then return true end
    if M.error then return nil, M.error end
    local data, err = file.save(path, source, M, drafts)
    if not data then return nil, err end
    source = data
    for i, style in pairs(drafts) do M.ass[i] = style end
    index_presets()
    return true
end

for i, style in ipairs(M.base) do M.ass[i] = style end
index_presets()
return M
