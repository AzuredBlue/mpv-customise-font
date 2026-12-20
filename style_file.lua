-- Locate literal values so saving an edit leaves comments and formatting intact.
-- Computed Lua configurations can still be loaded, but are never rewritten.
local function parse(source)
    local pos = 1
    local function skip()
        pos = source:match("^%s*()", pos)
        while source:sub(pos, pos+1) == "--" do
            local eq = source:match("^%-%-%[(=*)%[", pos)
            local stop = eq and ("]" .. eq .. "]") or "\n"
            local _, last = source:find(stop, pos + 2, true)
            pos = source:match("^%s*()", (last or #source) + 1)
        end
    end

    local function value()
        skip()
        local node = {first = pos}
        local ch = source:sub(pos, pos)
        if ch == "{" then
            node.fields = {}
            pos = pos + 1
            skip()
            while source:sub(pos, pos) ~= "}" do
                local key, start = source:match("^([%a_][%w_]*)%s*=()", pos)
                if key then pos = start else key = #node.fields + 1 end
                assert(not node.fields[key])
                node.fields[key] = value()
                skip()
                if source:sub(pos, pos) == "}" then break end
                pos = assert(source:match("^[,;]()", pos))
                skip()
            end
            pos = pos + 1
        elseif ch == '"' or ch == "'" then
            pos = pos + 1
            while source:sub(pos, pos) ~= ch do
                assert(pos <= #source)
                pos = pos + (source:sub(pos, pos) == "\\" and 2 or 1)
            end
            pos = pos + 1
        else
            pos = assert(source:match("^[%w_.%-]+()", pos))
        end
        node.last = pos - 1
        return node
    end

    skip()
    pos = assert(source:match("^return%f[%W]()", pos))
    local root = value().fields
    skip()
    assert(source:sub(pos):match("^;?%s*$"))
    return root.styles and root.styles.fields or root
end

local function literal(value)
    if type(value) == "string" then return string.format("%q", value) end
    return tostring(value)
end

local function patch(source, styles, drafts)
    if not source then
        local lines = {"return {"}
        for i, style in ipairs(styles.ass) do
            lines[#lines+1] = "    " .. literal(drafts[i] or style) .. ","
        end
        return table.concat(lines, "\n") .. "\n}\n"
    end
    local ok, entries = pcall(parse, source)
    if not ok or not entries then return nil, "Only literal Lua style lists can be edited" end
    local edits = {}
    local function replace(node, text)
        edits[#edits+1] = {node.first, node.last, text}
    end

    -- Edit overrides on the preset, never the shared defaults.
    local function patch_entry(entry, index, draft)
        if not entry.fields then return replace(entry, literal(draft)) end

        local added = {}
        for _, field in ipairs(styles.fields) do
            local value = styles.value(draft, field)
            if value ~= styles.value(styles.ass[index], field) then
                if type(field.kind) == "number" then value = tonumber(value) end
                if field.key == "blur" and value == nil then value = false end
                local old = entry.fields[field.key]
                if old then
                    replace(old, literal(value))
                else
                    added[#added+1] = field.key .. " = " .. literal(value)
                end
            end
        end
        if #added == 0 then return end
        local indent = source:match("^{([ \t]*\r?\n[ \t]*)", entry.first) or " "
        local text = table.concat(added, "," .. indent)
        local separator = source:match("^%s", entry.first+1) and "," or ", "
        replace({first=entry.first+1, last=entry.first}, indent .. text .. separator)
    end

    for i, draft in pairs(drafts) do
        local entry = entries[i]
        if not entry then return nil, "Style list changed. Reload with Ctrl+r" end
        patch_entry(entry, i, draft)
    end
    -- Replace from the end so earlier source offsets stay valid.
    table.sort(edits, function(a, b) return a[1] > b[1] end)
    for _, edit in ipairs(edits) do
        source = source:sub(1, edit[1]-1) .. edit[3] .. source:sub(edit[2]+1)
    end
    return source
end

local file = {}

function file.read(path)
    local f, err, code = io.open(path, "rb")
    if not f then
        if code == 2 then return nil end -- No custom file yet.
        return nil, err
    end
    local data, reason = f:read("*a")
    f:close()
    return data, reason
end

local function replace_file(tmp, path)
    local saved, err = os.rename(tmp, path)
    if saved or package.config:sub(1, 1) ~= "\\" then return saved, err end
    -- Windows rename cannot replace an existing file.
    local backup = path .. ".bak"
    if not os.rename(path, backup) then return nil, err end
    saved, err = os.rename(tmp, path)
    if saved then os.remove(backup) else os.rename(backup, path) end
    return saved, err
end

function file.save(path, source, styles, drafts)
    local current, err = file.read(path)
    if err then return nil, err end
    if current ~= source then return nil, "custom-styles.lua changed. Cancel and reload with Ctrl+r" end

    local data, problem = patch(source, styles, drafts)
    if not data then return nil, problem end
    local chunk, reason = (loadstring or load)(data, "@" .. path)
    if not chunk then return nil, reason end

    local tmp = path .. ".tmp"
    local f, message = io.open(tmp, "wb")
    if not f then return nil, message end
    local written = f:write(data)
    local closed = f:close()
    if written and closed then
        local saved, failure = replace_file(tmp, path)
        if saved then return data end
        message = failure
    end
    os.remove(tmp)
    return nil, message or "Could not write custom-styles.lua"
end

return file
