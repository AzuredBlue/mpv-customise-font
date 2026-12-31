local detection = require "detection"
local scale = require "scaling"
local count = 0

local function check(actual, expected)
    count = count + 1
    assert(actual == expected, ("expected %s, got %s"):format(tostring(expected), tostring(actual)))
end

local header = [[
[Script Info]
PlayResX: 1280
PlayResY: 720
[V4+ Styles]
Format: Name, Fontname, Fontsize, Italic
Style: Default,Example,48,0
Style: Flashback,Example,48,-1
Style: Signs,Example,48,0
Style: OP,Example,48,0
]]
local track = detection.parse(header)
check(#track.guess, 2)
check(track.guess[1].name, "Default")
check(track.guess[2].name, "Flashback")
check(track.candidates.signs, nil)
check(track.candidates.op, nil)
check(not not detection.signs_only({title = "Signs & Songs"}), true)
check(detection.signs_only({title = "Full dialogue and signs"}), false)
check(detection.parse(header .. "Style: DEFAULT,Other,56,0").candidates.default, nil)

-- Ambiguous families need evidence over time. Signs, duplicate layers and lyrics do not vote.
track = detection.parse(header .. "Style: Other,Second,50,0")
check(#track.guess, 0)
detection.add_lines(track, [[
[Events]
Format: Style, Start, End, Text
Dialogue: Default,0:00:01.00,0:00:02.00,Hello, there
Dialogue: Default,0:00:01.00,0:00:02.00,Duplicate
Dialogue: Other,0:00:03.00,0:00:04.00,{\pos(10,20)}Sign
Dialogue: Other,0:00:05.00,0:00:06.00,♪ Lyrics
Dialogue: Flashback,0:00:07.00,0:00:08.00,Before
]])
check(track.total, 2)
check(detection.result(track, false), nil)
check(#detection.result(track, true), 2)
detection.add(track, 10, "Default", "Now")
detection.add(track, 110, "Default", "Later")
check(detection.result(track, false)[1].name, "Default")
detection.add(track, 120, "Other", "Also")
detection.add(track, 130, "Other", "Speaking")
check(detection.result(track, true), nil)

check(detection.scale(""), 1)
check(detection.scale(header), 2)
check(detection.scale("PlayResX: 1440\nPlayResY: 1080"), 3)
local options = { ass_font_size = 0, alternate_font_scale = 0.95 }
local primary = { size = 48 }
check(scale("FontName=Example,Outline=2,Shadow=0.5,MarginV=20,Bold=1", 2, primary, options),
    "FontName=Example,Outline=4.0,Shadow=1.0,MarginV=40.0,Bold=1")
check(scale("FontName=Example,FontSize=23.5", 2, primary, options), "FontName=Example,FontSize=47")
options.ass_font_size = 24
check(scale("FontName=Example", 3, primary, options), "FontName=Example,FontSize=72")
options.ass_font_size = 0
options.alternate_size = true
check(scale("FontName=Example", 2, primary, options), "FontName=Example,FontSize=46")
check(scale("FontName=Example", 2, nil, options), "FontName=Example")
print(count .. " checks passed")
