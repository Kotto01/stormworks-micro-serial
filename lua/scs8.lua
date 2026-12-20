-- ===========================================================================
-- SCS-8 — Stormworks Composite Serial, 8-bit microcontroller link standard.
-- Reference implementation (Lua). Normative spec: docs/SCS8-SPEC.md v1.0.0
--
-- Runs on LuaJIT (5.1), Lua 5.3+, and the Stormworks microcontroller Lua
-- dialect. Bit operations are resolved at load time: native operators ->
-- LuaJIT `bit` library -> pure arithmetic fallback. No external dependencies.
-- ===========================================================================

local M = {}

-- ---------------------------------------------------------------- constants

M.SYNC            = 0xAA
M.ADDR_UNASSIGNED = 0x00
M.ADDR_BROADCAST  = 0xFF
M.HUB_DEFAULT     = 0x01
M.ADDR_MIN        = 0x01
M.ADDR_MAX        = 0xFE

M.TYPE_HELLO      = 0x01
M.TYPE_HEARTBEAT  = 0x02
M.TYPE_TELEMETRY  = 0x03
M.TYPE_REQUEST    = 0x04
M.TYPE_RESPONSE   = 0x05
M.TYPE_ACK        = 0x06
M.TYPE_NACK       = 0x07
M.TYPE_TEXT       = 0x08
M.TYPE_MAX        = 0x08

M.FLAG_ACK_REQ    = 0x01
M.FLAG_FORWARDED  = 0x02
M.HOPS_SHIFT      = 2
M.HOPS_MASK       = 0x1E
M.MAX_HOPS        = 7

M.HEADER_LEN      = 7
M.MAX_PAYLOAD     = 24
M.MAX_FRAME       = 32

M.TEXT_HDR_LEN    = 3
M.TEXT_MAX_DATA   = M.MAX_PAYLOAD - M.TEXT_HDR_LEN   -- 21
M.TEXT_MAX_MSG    = 255 * M.TEXT_MAX_DATA

M.TAG_NODE_UPTIME      = 0x01   -- u32 ticks
M.TAG_PROTOCOL_VERSION = 0x02   -- u16 (major<<8)|minor
M.TAG_NODE_STATUS      = 0x03   -- u8 bitflags

M.REQ_PING          = 0x01
M.REQ_GET_TELEMETRY = 0x02

M.ROLE_HUB   = 0x01
M.ROLE_NODE  = 0x02
M.ROLE_RELAY = 0x03

M.VERSION_MAJOR = 1
M.VERSION_MINOR = 0

-- ---------------------------------------------------------------- bit layer

local MODE            -- "native" | "bitlib" | "arith"
local Bit
local bxor, band      -- assigned below per MODE

local function compile_ok(src)
    local loader = load or loadstring
    if not loader then return false end
    local chunk = loader(src)
    return chunk ~= nil
end

do
    if compile_ok("return (1 & 2) == 0") then
        MODE = "native"
    else
        local ok, lib = pcall(require, "bit")
        if ok and type(lib) == "table" and lib.bxor then
            MODE = "bitlib"
            Bit = lib
        else
            MODE = "arith"
        end
    end
end

-- Pure-arithmetic implementations (valid syntax in every dialect).
local bxor_cache
local function bxor_arith(a, b)
    if not bxor_cache then
        bxor_cache = {}
        for i = 0, 255 do
            local row = {}
            for j = 0, 255 do
                local r, x, y = 0, i, j
                for k = 0, 7 do
                    local xb, yb = x % 2, y % 2
                    if xb ~= yb then r = r + 2 ^ k end
                    x = math.floor(x / 2)
                    y = math.floor(y / 2)
                end
                row[j] = r
            end
            bxor_cache[i] = row
        end
    end
    return bxor_cache[a][b]
end

local function band_arith(a, b)
    local r = 0
    for k = 0, 7 do
        local xb, yb = a % 2, b % 2
        if xb == 1 and yb == 1 then r = r + 2 ^ k end
        a = math.floor(a / 2)
        b = math.floor(b / 2)
    end
    return r
end

-- Native-operator syntax lives inside strings so 5.1 parsers never see it.
if MODE == "native" then
    local loader = load or loadstring
    bxor = assert(loader("return function(a, b) return a ~ b end"))()
    band = assert(loader("return function(a, b) return a & b end"))()
elseif MODE == "bitlib" then
    bxor = function(a, b) return Bit.bxor(a, b) end
    band = function(a, b) return Bit.band(a, b) end
else
    bxor, band = bxor_arith, band_arith
end

-- byte-safe shifts (inputs assumed 0..255)
local function shl(a, n) return band(a * (2 ^ n), 0xFF) end
local function shr(a, n) return math.floor(a / (2 ^ n)) end

-- ---------------------------------------------------------------- CRC-8

function M.crc8(data)
    local crc = 0
    for i = 1, #data do
        crc = bxor(crc, string.byte(data, i))
        for _ = 1, 8 do
            if band(crc, 0x80) ~= 0 then
                crc = band(bxor(shl(crc, 1), 0x07), 0xFF)
            else
                crc = band(shl(crc, 1), 0xFF)
            end
        end
    end
    return crc
end

-- ---------------------------------------------------------------- framing

local function chk(v, lo, hi, name)
    if type(v) ~= "number" or v < lo or v > hi or v ~= math.floor(v) then
        error("scs8: " .. name .. " out of range: " .. tostring(v), 3)
    end
    return math.floor(v)
end

function M.build_frame(dst, src, mtype, seq, payload, flags)
    payload = payload or ""
    flags = flags or 0
    chk(dst, M.ADDR_MIN, M.ADDR_BROADCAST, "dst")
    chk(src, M.ADDR_MIN, M.ADDR_MAX, "src")
    chk(mtype, 0, M.TYPE_MAX, "type")
    chk(seq, 0, 0xFF, "seq")
    chk(flags, 0, 0xFF, "flags")
    if #payload > M.MAX_PAYLOAD then
        error("scs8: payload too long: " .. #payload, 2)
    end
    local body = string.char(M.SYNC, dst, src, mtype, seq, #payload, flags) .. payload
    return body .. string.char(M.crc8(body))
end

-- Returns a frame table, or nil + reason ("truncated"|"sync"|"length"|"crc").
function M.parse_frame(data)
    if type(data) ~= "string" then return nil, "type" end
    if #data < M.HEADER_LEN + 1 then return nil, "truncated" end
    if string.byte(data, 1) ~= M.SYNC then return nil, "sync" end
    local length = string.byte(data, 6)
    if length > M.MAX_PAYLOAD then return nil, "length" end
    if #data < M.HEADER_LEN + length + 1 then return nil, "truncated" end
    local body = string.sub(data, 1, M.HEADER_LEN + length)
    local want = M.crc8(body)
    if string.byte(data, M.HEADER_LEN + length + 1) ~= want then
        return nil, "crc"
    end
    local flags = string.byte(data, 7)
    return {
        dst       = string.byte(data, 2),
        src       = string.byte(data, 3),
        type      = string.byte(data, 4),
        seq       = string.byte(data, 5),
        length    = length,
        flags     = flags,
        ack_req   = band(flags, M.FLAG_ACK_REQ) ~= 0,
        forwarded = band(flags, M.FLAG_FORWARDED) ~= 0,
        hops      = shr(band(flags, M.HOPS_MASK), M.HOPS_SHIFT),
        payload   = string.sub(data, M.HEADER_LEN + 1, M.HEADER_LEN + length),
    }
end

-- ---------------------------------------------------------------- codecs

function M.encode_u8(v)  return string.char(chk(v, 0, 0xFF, "u8")) end
function M.decode_u8(s, i) return string.byte(s, i or 1) end

function M.encode_u16(v)
    v = chk(v, 0, 0xFFFF, "u16")
    return string.char(math.floor(v / 256), v % 256)
end
function M.decode_u16(s, i)
    i = i or 1
    return string.byte(s, i) * 256 + string.byte(s, i + 1)
end

function M.encode_s16(v)
    chk(v, -32768, 32767, "s16")
    if v < 0 then v = v + 65536 end
    return string.char(math.floor(v / 256), v % 256)
end
function M.decode_s16(s, i)
    i = i or 1
    local v = string.byte(s, i) * 256 + string.byte(s, i + 1)
    if v >= 32768 then v = v - 65536 end
    return v
end

function M.encode_u32(v)
    v = chk(v, 0, 4294967295, "u32")
    local b3 = v % 256
    local b2 = math.floor(v / 256) % 256
    local b1 = math.floor(v / 65536) % 256
    local b0 = math.floor(v / 16777216) % 256
    return string.char(b0, b1, b2, b3)
end
function M.decode_u32(s, i)
    i = i or 1
    return ((string.byte(s, i) * 256 + string.byte(s, i + 1)) * 256
            + string.byte(s, i + 2)) * 256 + string.byte(s, i + 3)
end

function M.encode_s32(v)
    chk(v, -2147483648, 2147483647, "s32")
    if v < 0 then v = v + 4294967296 end
    return M.encode_u32(v)
end
function M.decode_s32(s, i)
    local v = M.decode_u32(s, i)
    if v >= 2147483648 then v = v - 4294967296 end
    return v
end

-- IEEE-754 binary32, big-endian, round-to-nearest-even (matches Python struct).
local function round_half_even(x)
    local f = math.floor(x)
    local r = x - f
    if r > 0.5 or (r == 0.5 and f % 2 == 1) then f = f + 1 end
    return f
end

function M.encode_f32(x)
    if x ~= x then return "\255\255\255\255" end          -- NaN
    local sign = 0
    local v = x
    if v < 0 then sign = 128; v = -v end
    if v == 0 then return string.char(sign, 0, 0, 0) end
    if v == math.huge then return string.char(sign + 127, 128, 0, 0) end
    local m, e = math.frexp(v)                            -- v = m * 2^e
    local E = e - 1                                       -- unbiased exponent
    if E > 127 then
        return string.char(sign + 127, 128, 0, 0)         -- overflow -> inf
    end
    local exp, mant
    if E >= -126 then
        local frac = v * (2 ^ (-E))                       -- in [1, 2)
        mant = round_half_even((frac - 1) * 8388608)
        exp = E + 127
        if mant == 8388608 then mant = 0; exp = exp + 1 end
    else
        mant = round_half_even(v * (2 ^ 149))             -- denormal
        if mant >= 8388608 then mant = 0; exp = 1 else exp = 0 end
    end
    local total = sign * 16777216 + exp * 8388608 + mant  -- sign*2^24 == signbit*2^31
    local b0 = math.floor(total / 16777216)
    local b1 = math.floor(total / 65536) % 256
    local b2 = math.floor(total / 256) % 256
    local b3 = total % 256
    return string.char(b0, b1, b2, b3)
end

function M.decode_f32(s, i)
    i = i or 1
    local b0, b1, b2, b3 = string.byte(s, i, i + 3)
    local total = ((b0 * 256 + b1) * 256 + b2) * 256 + b3
    local sign = 1
    if total >= 2147483648 then sign = -1; total = total - 2147483648 end
    local exp = math.floor(total / 8388608)
    local mant = total % 8388608
    if exp == 255 then return sign * math.huge end        -- inf/NaN (undistinguished)
    if exp == 0 then return sign * mant * (2 ^ -149) end  -- denormal
    return sign * (8388608 + mant) * (2 ^ (exp - 127 - 23))
end

-- ---------------------------------------------------------------- TLV

local REGISTRY = {
    [0x01] = "u32",
    [0x02] = "u16",
    [0x03] = "u8",
}

function M.tlv_type_for_tag(tag)
    local t = REGISTRY[tag]
    if t then return t end
    if tag >= 0x10 and tag <= 0x1F then return "u16" end
    if tag >= 0x20 and tag <= 0x2F then return "f32" end
    if tag >= 0x30 and tag <= 0x3F then return "s16" end
    if tag >= 0x40 and tag <= 0x4F then return "ascii" end
    return nil
end

function M.encode_tlv(tag, value, vtype)
    local val
    if vtype == "ascii" then
        val = value
    else
        local enc = M["encode_" .. vtype]
        if not enc then error("scs8: unknown tlv vtype: " .. tostring(vtype), 2) end
        val = enc(value)
    end
    if #val > 255 then error("scs8: tlv value too long", 2) end
    return string.char(tag, #val) .. val
end

-- Returns a list of { tag = int, type = string|nil, value = any, raw = string }.
function M.decode_tlv(stream)
    local out = {}
    local i, n = 1, #stream
    while i <= n do
        if i + 1 > n then error("scs8: tlv truncated at " .. i, 2) end
        local tag = string.byte(stream, i)
        local ln = string.byte(stream, i + 1)
        if i + ln + 1 > n then error("scs8: tlv truncated at " .. i, 2) end
        local val = string.sub(stream, i + 2, i + ln + 1)
        local vtype = M.tlv_type_for_tag(tag)
        local entry = { tag = tag, type = vtype, raw = val }
        if vtype == nil then
            entry.value = nil
        elseif vtype == "ascii" then
            entry.value = val
        else
            entry.value = M["decode_" .. vtype](val)
        end
        out[#out + 1] = entry
        i = i + 2 + ln
    end
    return out
end

-- ---------------------------------------------------------------- TEXT

-- Returns a list of payload strings: MSGID(1) IDX(1) CNT(1) DATA(<=21).
function M.split_text(msgid, text)
    chk(msgid, 0, 0xFF, "msgid")
    if #text > M.TEXT_MAX_MSG then
        error("scs8: text too long: " .. #text, 2)
    end
    local cnt = math.max(1, math.ceil(#text / M.TEXT_MAX_DATA))
    local frags = {}
    for idx = 0, cnt - 1 do
        local start = idx * M.TEXT_MAX_DATA + 1
        local stop = math.min(start + M.TEXT_MAX_DATA - 1, #text)
        frags[#frags + 1] = string.char(msgid, idx, cnt) .. string.sub(text, start, stop)
    end
    return frags
end

-- frags: list of payload strings. Returns msgid, text or nil + reason.
function M.join_text(frags)
    if not frags or #frags == 0 then return nil, "frag_mismatch" end
    local msgid = string.byte(frags[1], 1)
    local cnt = string.byte(frags[1], 3)
    if cnt < 1 then return nil, "frag_mismatch" end
    local parts = {}
    for i = 1, #frags do
        local frag = frags[i]
        if #frag < M.TEXT_HDR_LEN then return nil, "frag_mismatch" end
        if string.byte(frag, 1) ~= msgid then return nil, "frag_mismatch" end
        local idx, total = string.byte(frag, 2), string.byte(frag, 3)
        if total ~= cnt then return nil, "frag_mismatch" end
        if idx >= cnt then return nil, "frag_mismatch" end
        parts[idx + 1] = string.sub(frag, M.TEXT_HDR_LEN + 1)
    end
    local buf = {}
    for i = 0, cnt - 1 do
        if not parts[i + 1] then return nil, "frag_incomplete" end
        buf[#buf + 1] = parts[i + 1]
    end
    return msgid, table.concat(buf)
end

-- ---------------------------------------------------------------- session

-- opts: address (required), hub, ack_timeout (ticks), max_retries,
--       auto_ack, on_message, on_ack, on_nack, on_giveup
function M.new_session(opts)
    opts = opts or {}
    local self = {}
    self.address = chk(opts.address or 0, M.ADDR_MIN, M.ADDR_MAX, "address")
    self.hub = opts.hub or M.HUB_DEFAULT
    self.ack_timeout = opts.ack_timeout or 120
    self.max_retries = opts.max_retries or 3
    self.auto_ack = opts.auto_ack ~= false
    self.on_message = opts.on_message
    self.on_ack = opts.on_ack
    self.on_nack = opts.on_nack
    self.on_giveup = opts.on_giveup

    local seq = 0
    local pending = {}   -- seq -> { frame, retries, due }

    local function next_seq()
        local s = seq
        seq = (seq + 1) % 256
        return s
    end

    function self.send(dst, mtype, payload, ack_req)
        local s = next_seq()
        local flags = ack_req and M.FLAG_ACK_REQ or 0
        local frame = M.build_frame(dst, self.address, mtype, s, payload or "", flags)
        if ack_req then
            pending[s] = { frame = frame, retries = 0, due = self.ack_timeout }
        end
        return frame
    end

    -- Returns a list of frames to transmit now (auto-ACKs), or nil + reason.
    -- DOT-CALL convention: session:feed-style colon calls would pass self
    -- as `data`; use feed(data), send(...), tick().
    function self.feed(data)
        local frame, err = M.parse_frame(data)
        if not frame then return nil, err end
        local out = {}
        if frame.type == M.TYPE_ACK or frame.type == M.TYPE_NACK then
            if frame.length ~= 1 then return nil, "ack_payload" end
            local acked = string.byte(frame.payload, 1)
            local p = pending[acked]
            if p then
                pending[acked] = nil
                if frame.type == M.TYPE_ACK and self.on_ack then
                    self.on_ack(acked)
                elseif frame.type == M.TYPE_NACK and self.on_nack then
                    self.on_nack(acked, string.byte(frame.payload, 1))
                end
            end
            return out
        end
        if frame.dst ~= self.address and frame.dst ~= M.ADDR_BROADCAST then
            return out
        end
        if frame.ack_req and self.auto_ack and frame.src ~= self.address then
            out[#out + 1] = M.build_frame(frame.src, self.address, M.TYPE_ACK,
                                          next_seq(), string.char(frame.seq))
        end
        if self.on_message then self.on_message(frame) end
        return out
    end

    -- Returns a list of frames to retransmit (same SEQ => same frame).
    function self.tick()
        local out = {}
        for s in pairs(pending) do
            local p = pending[s]
            p.due = p.due - 1
            if p.due <= 0 then
                if p.retries < self.max_retries then
                    p.retries = p.retries + 1
                    p.due = self.ack_timeout
                    out[#out + 1] = p.frame
                else
                    pending[s] = nil
                    if self.on_giveup then self.on_giveup(s) end
                end
            end
        end
        return out
    end

    return self
end

-- ---------------------------------------------------------------- misc

M.hex = function(data)
    return (data:gsub(".", function(c) return string.format("%02x", string.byte(c)) end))
end

_G.SCS8 = M   -- convenience for single-file bundles

return M