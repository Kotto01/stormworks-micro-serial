-- ===========================================================================
-- json.lua — minimal JSON codec for SCS-8 test suites.
-- Supports objects, arrays, strings (with \u escapes), numbers, true/false/null.
-- Enough for tests/vectors.json and the conformance emit format.
-- ===========================================================================

local json = {}

local function skip_ws(s, i)
    while i <= #s do
        local c = s:sub(i, i)
        if c == " " or c == "\t" or c == "\n" or c == "\r" then
            i = i + 1
        else
            break
        end
    end
    return i
end

local function parse_string(s, i)
    -- s:sub(i, i) must be '"'
    local out = {}
    i = i + 1
    while true do
        local c = s:sub(i, i)
        if c == '"' then
            return table.concat(out), i + 1
        elseif c == "\\" then
            local e = s:sub(i + 1, i + 1)
            i = i + 2
            if e == '"' then out[#out + 1] = '"'
            elseif e == "\\" then out[#out + 1] = "\\"
            elseif e == "/" then out[#out + 1] = "/"
            elseif e == "b" then out[#out + 1] = "\b"
            elseif e == "f" then out[#out + 1] = "\f"
            elseif e == "n" then out[#out + 1] = "\n"
            elseif e == "r" then out[#out + 1] = "\r"
            elseif e == "t" then out[#out + 1] = "\t"
            elseif e == "u" then
                local cp = tonumber(s:sub(i, i + 3), 16)
                i = i + 4
                if cp < 128 then
                    out[#out + 1] = string.char(cp)
                elseif cp < 2048 then
                    out[#out + 1] = string.char(192 + math.floor(cp / 64), 128 + cp % 64)
                else
                    out[#out + 1] = string.char(224 + math.floor(cp / 4096),
                        128 + math.floor(cp / 64) % 64, 128 + cp % 64)
                end
            else
                error("json: bad escape '\\" .. e .. "'")
            end
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
end

local function parse_number(s, i)
    local j = i
    while j <= #s do
        local c = s:sub(j, j)
        if c:match("[-+0-9.eE]") then
            j = j + 1
        else
            break
        end
    end
    local num = tonumber(s:sub(i, j - 1))
    if not num then error("json: bad number at " .. i) end
    return num, j
end

local function parse_value(s, i)
    i = skip_ws(s, i)
    local c = s:sub(i, i)
    if c == '"' then
        return parse_string(s, i)
    elseif c == "{" then
        local obj = {}
        i = skip_ws(s, i + 1)
        if s:sub(i, i) == "}" then return obj, i + 1 end
        while true do
            i = skip_ws(s, i)
            local key
            key, i = parse_string(s, i)
            i = skip_ws(s, i)
            if s:sub(i, i) ~= ":" then error("json: expected ':' at " .. i) end
            local val
            val, i = parse_value(s, i + 1)
            obj[key] = val
            i = skip_ws(s, i)
            local d = s:sub(i, i)
            if d == "," then i = i + 1
            elseif d == "}" then return obj, i + 1
            else error("json: expected ',' or '}' at " .. i) end
        end
    elseif c == "[" then
        local arr = {}
        i = skip_ws(s, i + 1)
        if s:sub(i, i) == "]" then return arr, i + 1 end
        while true do
            local val
            val, i = parse_value(s, i)
            arr[#arr + 1] = val
            i = skip_ws(s, i)
            local d = s:sub(i, i)
            if d == "," then i = i + 1
            elseif d == "]" then return arr, i + 1
            else error("json: expected ',' or ']' at " .. i) end
        end
    elseif s:sub(i, i + 3) == "true" then
        return true, i + 4
    elseif s:sub(i, i + 4) == "false" then
        return false, i + 5
    elseif s:sub(i, i + 3) == "null" then
        return nil, i + 4
    else
        return parse_number(s, i)
    end
end

function json.decode(s)
    local val, i = parse_value(s, 1)
    i = skip_ws(s, i)
    if i <= #s then error("json: trailing content at " .. i) end
    return val
end

local function encode_string(val)
    local out = { '"' }
    for i = 1, #val do
        local c = val:sub(i, i)
        local b = string.byte(c)
        if c == '"' then out[#out + 1] = '\\"'
        elseif c == "\\" then out[#out + 1] = "\\\\"
        elseif b == 10 then out[#out + 1] = "\\n"
        elseif b == 13 then out[#out + 1] = "\\r"
        elseif b == 9 then out[#out + 1] = "\\t"
        elseif b < 32 then out[#out + 1] = "\\u" .. string.format("%04x", b)
        else out[#out + 1] = c end
    end
    out[#out + 1] = '"'
    return table.concat(out)
end

local function encode_value(val)
    local t = type(val)
    if t == "string" then
        return encode_string(val)
    elseif t == "number" then
        if val == math.floor(val) and math.abs(val) < 2 ^ 53 then
            return string.format("%d", val)
        end
        return string.format("%.17g", val)
    elseif t == "boolean" then
        return val and "true" or "false"
    elseif t == "table" then
        local n = #val
        local is_array = (n > 0)
        if is_array then
            for k in pairs(val) do
                if type(k) ~= "number" or k < 1 or k > n or k ~= math.floor(k) then
                    is_array = false
                    break
                end
            end
        else
            for _ in pairs(val) do is_array = false break end
        end
        if is_array then
            local parts = {}
            for i = 1, n do parts[i] = encode_value(val[i]) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local parts = {}
        local keys = {}
        for k in pairs(val) do keys[#keys + 1] = k end
        table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
        for _, k in ipairs(keys) do
            parts[#parts + 1] = encode_string(tostring(k)) .. ":" .. encode_value(val[k])
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    error("json: cannot encode type " .. t)
end

function json.encode(val)
    return encode_value(val)
end

return json