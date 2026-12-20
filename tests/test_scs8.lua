#!/usr/bin/env lua
-- ===========================================================================
-- SCS-8 conformance tests for the Lua reference implementation.
--
--   lua    tests/test_scs8.lua              # run checks
--   luajit tests/test_scs8.lua              # run checks (5.1 semantics)
--   lua    tests/test_scs8.lua --emit OUT   # also write computed results
--                                           # (consumed by python/crosscheck.py)
-- ===========================================================================

-- locate repo root from this script's path
local script = (arg and arg[0]) or ""
local dir = script:match("^(.*)[/\\][^/\\]+$") or "."
local root = dir .. "/.."
package.path = root .. "/lua/?.lua;" .. package.path

local scs8 = require("scs8")
local json = require("json")

local function bytes_from_hex(h)
    return (h:gsub("%x%x", function(c) return string.char(tonumber(c, 16)) end))
end

local file = io.open(root .. "/tests/vectors.json", "r")
assert(file, "vectors.json not found (run: make vectors)")
local vectors = json.decode(file:read("*a"))
file:close()

local pass, fail = 0, 0
local failures = {}
local results = { crc = {}, frames = {}, numeric = {}, tlv_encode = {},
                  tlv_decode = {}, text_split = {}, text_join = {}, errors = {} }

local function check(name, ok, detail)
    if ok then
        pass = pass + 1
    else
        fail = fail + 1
        failures[#failures + 1] = name .. (detail and (": " .. detail) or "")
        print("FAIL  " .. name .. (detail and ("  [" .. detail .. "]") or ""))
    end
end

local function hexeq(got, want, name)
    check(name, got == want, string.format("got %s want %s", tostring(got), tostring(want)))
end

local function f32val(v)
    if v == "inf" then return math.huge end
    if v == "-inf" then return -math.huge end
    return v
end

-- ---------------------------------------------------------------- CRC

for i, v in ipairs(vectors.crc) do
    local data = bytes_from_hex(v.input)
    local got = scs8.crc8(data)
    hexeq(string.format("%02x", got), string.format("%02x", v.crc), "crc[" .. i .. "]")
    results.crc[i] = { input = v.input, crc = got }
end

-- Independent table-driven CRC-8 (different algorithm, must agree).
do
    local function bxor8(a, b)
        local r = 0
        for k = 0, 7 do
            local ab, bb = a % 2, b % 2
            if ab ~= bb then r = r + 2 ^ k end
            a = math.floor(a / 2)
            b = math.floor(b / 2)
        end
        return r
    end
    local table8 = {}
    for i = 0, 255 do
        local c = i
        for _ = 1, 8 do
            if c >= 128 then
                c = (c * 2) % 256
                c = bxor8(c, 7)
            else
                c = (c * 2) % 256
            end
        end
        table8[i + 1] = c
    end
    local function crc8_table(data)
        local crc = 0
        for i = 1, #data do
            crc = table8[bxor8(crc, string.byte(data, i)) + 1]
        end
        return crc
    end
    -- Lehmann RNG: deterministic across Lua versions
    local seed = 8
    local function rnd01()
        seed = (seed * 48271) % 2147483647
        return seed / 2147483647
    end
    local mismatch = 0
    for _ = 1, 200 do
        local n = math.floor(rnd01() * 40)
        local data = {}
        for i = 1, n do data[i] = string.char(math.floor(rnd01() * 256)) end
        local s = table.concat(data)
        if scs8.crc8(s) ~= crc8_table(s) then mismatch = mismatch + 1 end
    end
    check("crc/independent_table", mismatch == 0, mismatch .. " mismatches")
end

-- ---------------------------------------------------------------- frames

for i, v in ipairs(vectors.frames) do
    local b = v.build
    local payload = bytes_from_hex(b.payload)
    local data = scs8.build_frame(b.dst, b.src, b.type, b.seq, payload, b.flags)
    hexeq(scs8.hex(data), v.hex, "frame/" .. v.name .. "/build")
    results.frames[i] = { name = v.name, hex = scs8.hex(data) }

    local f, err = scs8.parse_frame(bytes_from_hex(v.hex))
    local ok = (f ~= nil)
    if ok then
        ok = f.dst == v.parse.dst and f.src == v.parse.src
            and f.type == v.parse.type and f.seq == v.parse.seq
            and f.length == v.parse.length and f.flags == v.parse.flags
            and scs8.hex(f.payload) == v.parse.payload
            and f.ack_req == (v.parse.flags % 2 == 1)
            and f.forwarded == (v.parse.flags % 4 >= 2)
            and f.hops == math.floor((v.parse.flags % 32) / 4)
    end
    check("frame/" .. v.name .. "/parse", ok, (not ok and err) or nil)
end

-- ---------------------------------------------------------------- numeric

for i, v in ipairs(vectors.numeric) do
    local val = f32val(v.value)
    local enc = scs8["encode_" .. v.codec]
    local dec = scs8["decode_" .. v.codec]
    local got = enc(val)
    hexeq(scs8.hex(got), v.hex, "numeric/" .. v.codec .. "/" .. tostring(v.value))
    results.numeric[i] = { codec = v.codec, value = tostring(v.value),
                           hex = scs8.hex(got) }
    -- decode round-trip must reproduce identical bytes
    local back = dec(bytes_from_hex(v.hex))
    hexeq(scs8.hex(enc(back)), v.hex,
          "numeric/" .. v.codec .. "/" .. tostring(v.value) .. "/roundtrip")
end

-- ---------------------------------------------------------------- TLV

for i, v in ipairs(vectors.tlv_encode) do
    local got = scs8.encode_tlv(v.tag, v.value, v.vtype)
    hexeq(scs8.hex(got), v.payload, "tlv_enc[" .. i .. "]")
    results.tlv_encode[i] = { tag = v.tag, vtype = v.vtype, payload = scs8.hex(got) }
end

for i, v in ipairs(vectors.tlv_decode) do
    local stream = bytes_from_hex(v.stream)
    local ok, res = pcall(scs8.decode_tlv, stream)
    check("tlv_dec[" .. i .. "]/ok", ok, tostring(res))
    if ok then
        local entries = res
        check("tlv_dec[" .. i .. "]/count", #entries == #v.decoded)
        for j, exp in ipairs(v.decoded) do
            local e = entries[j]
            check("tlv_dec[" .. i .. "]/tag", e ~= nil and e.tag == exp.tag)
            if e and exp.value_hex then
                check("tlv_dec[" .. i .. "]/raw", scs8.hex(e.raw) == exp.value_hex)
            elseif e and exp.value ~= nil then
                check("tlv_dec[" .. i .. "]/value", e.value == exp.value,
                      tostring(e.value) .. " vs " .. tostring(exp.value))
            end
        end
        results.tlv_decode[i] = { stream = v.stream }
    end
end

-- ---------------------------------------------------------------- TEXT

for i, v in ipairs(vectors.text_split) do
    local frags = scs8.split_text(v.msgid, v.text)
    local got = {}
    for j, f in ipairs(frags) do got[j] = scs8.hex(f) end
    local ok = (#got == #v.fragments)
    if ok then
        for j = 1, #got do
            if got[j] ~= v.fragments[j] then
                ok = false
                break
            end
        end
    end
    check("text_split/" .. v.name, ok)
    results.text_split[i] = { name = v.name, fragments = got }
end

do
    local v = vectors.text_join
    local frags = {}
    for j, h in ipairs(v.fragments) do frags[j] = bytes_from_hex(h) end
    local msgid, text = scs8.join_text(frags)
    check("text_join/msgid", msgid == v.msgid, tostring(msgid))
    check("text_join/text", text == v.text)
    results.text_join = { msgid = msgid or -1, text = text or "" }
end

-- ---------------------------------------------------------------- errors

for i, v in ipairs(vectors.errors) do
    local f, reason = scs8.parse_frame(bytes_from_hex(v.hex))
    check("error/" .. v.name, f == nil and reason == v.reason,
          "got frame=" .. tostring(f) .. " reason=" .. tostring(reason))
    results.errors[i] = { name = v.name, reason = reason or "" }
end

-- ---------------------------------------------------------------- sessions

do
    local events = { ack = {}, giveup = {} }
    local s = scs8.new_session({
        address = 2,
        on_ack = function(q) events.ack[#events.ack + 1] = q end,
        on_giveup = function(q) events.giveup[#events.giveup + 1] = q end,
    })
    local frame = s.send(1, scs8.TYPE_TELEMETRY,
                         scs8.encode_tlv(0x10, 1234, "u16"), true)
    local parsed = scs8.parse_frame(frame)
    check("session/ackreq_flag", parsed.ack_req == true)
    local ack = scs8.build_frame(2, 1, scs8.TYPE_ACK, 0x77, string.char(parsed.seq))
    s.feed(ack)
    check("session/ack_delivered",
          #events.ack == 1 and events.ack[1] == parsed.seq)
    for _ = 1, 500 do s.tick() end
    check("session/no_giveup_after_ack", #events.giveup == 0)
end

do
    local events = { giveup = {} }
    local s = scs8.new_session({
        address = 2, ack_timeout = 5, max_retries = 2,
        on_giveup = function(q) events.giveup[#events.giveup + 1] = q end,
    })
    local frame = s.send(1, scs8.TYPE_TEXT, string.char(1, 0, 1) .. "hi", true)
    local seq = scs8.parse_frame(frame).seq
    local resends, same = 0, true
    for _ = 1, 50 do
        local r = s.tick()
        for i = 1, #r do
            resends = resends + 1
            if r[i] ~= frame then same = false end
        end
    end
    check("session/retries", resends == 2 and same)
    check("session/giveup", #events.giveup == 1 and events.giveup[1] == seq)
end

do
    local s = scs8.new_session({ address = 2 })
    local inbound = scs8.build_frame(2, 3, scs8.TYPE_TELEMETRY, 0x09,
                                     scs8.encode_tlv(0x10, 1, "u16"),
                                     scs8.FLAG_ACK_REQ)
    local out = s.feed(inbound)
    check("session/autoack", out ~= nil and #out == 1)
    if out and #out == 1 then
        local ack = scs8.parse_frame(out[1])
        check("session/autoack_fields",
              ack.type == scs8.TYPE_ACK and ack.dst == 3 and ack.src == 2
              and ack.seq ~= 0x09 and scs8.hex(ack.payload) == "09")
    end
end

-- ---------------------------------------------------------------- emit

local emit_path
for i = 1, (arg and #arg) or 0 do
    if arg[i] == "--emit" and arg[i + 1] then emit_path = arg[i + 1] end
end
if emit_path then
    local f = io.open(emit_path, "w")
    f:write(json.encode(results))
    f:close()
    print("emitted " .. emit_path)
end

-- ---------------------------------------------------------------- summary

local runner = script:match("([^/]+)$") or "test"
print(string.format("%s: %d passed, %d failed", runner, pass, fail))
if #failures > 0 then
    print("failures:")
    for i = 1, #failures do print("  - " .. failures[i]) end
end
os.exit(fail == 0 and 0 or 1)