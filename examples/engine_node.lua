-- ===========================================================================
-- SCS-8 example: ENGINE TELEMETRY NODE
--
-- Role: engine sensor node. Reads engine parameters from analog input
--       channels (wire tachometer, coolant temperature, oil pressure,
--       fuel level and throttle sensors to the MC) and reports them to
--       the telemetry hub (address 0x01) as SCS-8 TELEMETRY frames.
-- Topology: star (direct composite link to the hub) or ring (RING = true).
--
-- Engine parameter tags (user-defined range 0x10..0xEF; tags 0x20..0x2F
-- decode as f32 in the reference decoder, docs/SCS8-SPEC.md section 7.1):
--   0x20  ENGINE_RPM               f32  revolutions per minute
--   0x21  ENGINE_COOLANT_TEMP_C    f32  degrees Celsius
--   0x22  ENGINE_OIL_PRESSURE_KPA  f32  kilopascals
--   0x23  ENGINE_FUEL_LEVEL_PCT    f32  percent 0..100
--   0x24  ENGINE_THROTTLE_PCT      f32  percent 0..100
--
-- Wire layout: 2 TELEMETRY frames per cycle, each <= 24 bytes. The spec
-- allows splitting a TLV stream across frames of the same message type,
-- grouped by SRC (docs/SCS8-SPEC.md section 7):
--   frame 1: TAG_NODE_UPTIME | TAG_NODE_STATUS | RPM | COOLANT    (24 B)
--   frame 2: TAG_PROTOCOL_VERSION | OIL | FUEL | THROTTLE         (23 B)
-- A parameter whose input channel is 0 (below) is omitted from the stream;
-- the fixed layout lets the hub correlate both frames by SRC.
--
-- In-game usage:
--   1. Build the bundle first:  make bundle
--   2. Paste dist/engine_node.lua into the microcontroller's logic editor.
--   3. Wire engine sensors to the MC input channels configured in CH below.
--      Stormworks analog sensors deliver a normalized 0..1 signal; the
--      SCALE table maps it to physical units (value = raw*scale + offset).
--      Sensor channels must sit OUTSIDE the composite window: input/output
--      channels 1..32 carry the SCS-8 frame bytes (lua/sw_binding.lua).
--   4. Wire this node's composite OUTPUT -> hub's composite INPUT (star),
--      or -> the next ring node's composite (ring); wire the reverse path
--      for the return direction.
--   5. Set ADDRESS to a unique 1..254 value for this node.
--
-- Offline syntax check:  luajit -bl examples/engine_node.lua > /dev/null
-- ===========================================================================

local scs8 = require("scs8")
local swlink = require("sw_binding")

-- --------------------------------------------------------------- config
local ADDRESS   = 10        -- THIS node's address (1..254, unique per node)
local HUB       = 1         -- telemetry hub address (standard: 0x01)
local RING      = false     -- true if this node sits in a ring and relays
local HEARTBEAT_EVERY = 300 -- ticks (5 s)
local TELEMETRY_EVERY = 60  -- ticks (1 s)

-- MC input channel per engine parameter (1-based); 0 omits the parameter.
-- Keep these above 32: composite frame bytes occupy channels 1..32.
local CH = {
    rpm      = 33,
    coolant  = 34,
    oil      = 35,
    fuel     = 36,
    throttle = 37,
}

-- Physical scaling: value = raw * scale + offset, raw clamped to 0..1.
local SCALE = {
    rpm      = { scale = 8000, offset = 0    },  -- 0..8000 rpm
    coolant  = { scale = 200,  offset = -50  },  -- -50..150 degC
    oil      = { scale = 1000, offset = 0    },  -- 0..1000 kPa
    fuel     = { scale = 100,  offset = 0    },  -- 0..100 %
    throttle = { scale = 100,  offset = 0    },  -- 0..100 %
}

local TAG_ENGINE_RPM      = 0x20
local TAG_ENGINE_COOLANT  = 0x21
local TAG_ENGINE_OIL      = 0x22
local TAG_ENGINE_FUEL     = 0x23
local TAG_ENGINE_THROTTLE = 0x24

local PARAMS = { "rpm", "coolant", "oil", "fuel", "throttle" }

-- --------------------------------------------------------------- state
local tick_count = 0

-- --------------------------------------------------------------- sensors

local function read_param(name)
    local ch = CH[name]
    if ch == 0 then return nil end
    local raw = input.getNumber(ch) or 0
    if raw < 0 then raw = 0 end
    if raw > 1 then raw = 1 end
    local s = SCALE[name]
    return raw * s.scale + s.offset
end

local function tlv_param(name, tag)
    local v = read_param(name)
    if v == nil then return "" end
    return scs8.encode_tlv(tag, v, "f32")
end

local function node_status()
    local status = 0x01              -- bit0: reporting
    for _, name in ipairs(PARAMS) do
        if CH[name] == 0 then
            status = status + 0x02   -- bit1: sensor set incomplete
            break
        end
    end
    return status
end

-- --------------------------------------------------------------- payload

function build_telemetry_a()
    -- 24 bytes: uptime(9) + status(3) + rpm(6) + coolant(6)
    return scs8.encode_tlv(scs8.TAG_NODE_UPTIME, tick_count, "u32")
        .. scs8.encode_tlv(scs8.TAG_NODE_STATUS, node_status(), "u8")
        .. tlv_param("rpm", TAG_ENGINE_RPM)
        .. tlv_param("coolant", TAG_ENGINE_COOLANT)
end

function build_telemetry_b()
    -- 23 bytes: version(5) + oil(6) + fuel(6) + throttle(6)
    return scs8.encode_tlv(scs8.TAG_PROTOCOL_VERSION,
                           scs8.VERSION_MAJOR * 256 + scs8.VERSION_MINOR, "u16")
        .. tlv_param("oil", TAG_ENGINE_OIL)
        .. tlv_param("fuel", TAG_ENGINE_FUEL)
        .. tlv_param("throttle", TAG_ENGINE_THROTTLE)
end

-- --------------------------------------------------------------- link
local link = swlink.new({
    address = ADDRESS,
    hub = HUB,
    relay = RING,
    ack_timeout = 120,     -- ticks before retransmission
    max_retries = 3,
    on_ack = function(seq)
        debug.log("SCS-8: engine node ack for seq " .. seq)
    end,
    on_giveup = function(seq)
        debug.log("SCS-8: engine node gave up on seq " .. seq)
    end,
    on_message = function(frame)
        if frame.type == scs8.TYPE_REQUEST then
            local req = string.byte(frame.payload, 1)
            if req == scs8.REQ_PING then
                link.send(frame.src, scs8.TYPE_RESPONSE,
                          scs8.encode_u16(tick_count % 65536), false)
            elseif req == scs8.REQ_GET_TELEMETRY then
                -- Answer with both telemetry frames so the requester gets
                -- the complete engine state.
                link.send(frame.src, scs8.TYPE_RESPONSE, build_telemetry_a(), false)
                link.send(frame.src, scs8.TYPE_RESPONSE, build_telemetry_b(), false)
            end
        end
    end,
})

-- --------------------------------------------------------------- game hooks
function onTick()
    tick_count = tick_count + 1
    link.tick()

    if tick_count == 1 then
        -- announce presence: HELLO carries the node role byte
        link.send(HUB, scs8.TYPE_HELLO, string.char(scs8.ROLE_NODE), true)
    end

    if tick_count % HEARTBEAT_EVERY == 0 then
        link.send(HUB, scs8.TYPE_HEARTBEAT, string.char(ADDRESS), false)
    end

    if tick_count % TELEMETRY_EVERY == 0 then
        link.send(HUB, scs8.TYPE_TELEMETRY, build_telemetry_a(), true)
        link.send(HUB, scs8.TYPE_TELEMETRY, build_telemetry_b(), true)
    end
end