-- ===========================================================================
-- SCS-8 example: TELEMETRY NODE
--
-- Role: sensor node that reports to the hub (address 0x01).
-- Topology: works on a star (direct composite link to the hub) or on a ring
--           (set RING = true; frames not addressed to this node are relayed).
--
-- In-game usage:
--   1. Build the bundle first:  make bundle
--   2. Paste dist/node.lua into the microcontroller's logic editor.
--   3. Wire this node's composite OUTPUT -> hub's composite INPUT (star),
--      or -> the next ring node's composite (ring). Wire the reverse path
--      for the return direction.
--   4. Set ADDRESS below to a unique 1..254 value for this node.
--
-- Offline syntax check:  luajit -bl examples/node.lua > /dev/null
-- ===========================================================================

local scs8 = require("scs8")
local swlink = require("sw_binding")

-- --------------------------------------------------------------- config
local ADDRESS   = 2        -- THIS node's address (1..254, unique per node)
local HUB       = 1        -- telemetry hub address (standard: 0x01)
local RING      = false    -- true if this node sits in a ring and relays
local HEARTBEAT_EVERY = 300   -- ticks (5 s)
local TELEMETRY_EVERY = 60    -- ticks (1 s)

-- --------------------------------------------------------------- state
local tick_count = 0
local text_inbox = {}      -- msgid -> { total, parts } (incoming TEXT frags)

-- --------------------------------------------------------------- payload
function build_telemetry()
    -- Standard telemetry frame: TLV entries, see docs/SCS8-SPEC.md section 9.
    local status = 0x01            -- bit0: reporting; adjust per node health
    return scs8.encode_tlv(scs8.TAG_NODE_UPTIME, tick_count, "u32")
        .. scs8.encode_tlv(scs8.TAG_PROTOCOL_VERSION,
                           scs8.VERSION_MAJOR * 256 + scs8.VERSION_MINOR, "u16")
        .. scs8.encode_tlv(scs8.TAG_NODE_STATUS, status, "u8")
        .. scs8.encode_tlv(0x10, read_sensor(), "u16")
end

function read_sensor()
    -- Example sensor: a ramping 0..65535 sawtooth so the hub stream is
    -- visibly alive. Replace with a real input, e.g.:
    --   local v = input.getNumber(1) or 0        -- any spare input channel
    --   return math.floor(math.max(0, math.min(1, v)) * 65535)
    return (tick_count * 251) % 65536
end

-- --------------------------------------------------------------- link
local link = swlink.new({
    address = ADDRESS,
    hub = HUB,
    relay = RING,
    ack_timeout = 120,     -- ticks before retransmission
    max_retries = 3,
    on_ack = function(seq)
        debug.log("SCS-8: ack for seq " .. seq)
    end,
    on_giveup = function(seq)
        debug.log("SCS-8: gave up on seq " .. seq)
    end,
    on_message = function(frame)
        if frame.type == scs8.TYPE_REQUEST then
            local req = string.byte(frame.payload, 1)
            if req == scs8.REQ_PING then
                link.send(frame.src, scs8.TYPE_RESPONSE,
                          scs8.encode_u16(tick_count % 65536), false)
            elseif req == scs8.REQ_GET_TELEMETRY then
                link.send(frame.src, scs8.TYPE_RESPONSE, build_telemetry(), false)
            end
        elseif frame.type == scs8.TYPE_TEXT then
            -- A TEXT fragment arrived; reassemble when all parts are here.
            local msgid = string.byte(frame.payload, 1)
            local idx = string.byte(frame.payload, 2)
            local total = string.byte(frame.payload, 3)
            local store = text_inbox[msgid]
            if not store then
                store = { total = total, parts = {} }
                text_inbox[msgid] = store
            end
            store.parts[idx] = string.sub(frame.payload, 4)
            local complete = true
            for i = 0, store.total - 1 do
                if not store.parts[i] then complete = false end
            end
            if complete then
                local frags = {}
                for i = 0, store.total - 1 do
                    frags[#frags + 1] = string.char(msgid, i, store.total)
                                       .. store.parts[i]
                end
                local _, text = scs8.join_text(frags)
                debug.log("SCS-8: text from " .. frame.src .. ": " .. text)
                text_inbox[msgid] = nil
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
        link.send(HUB, scs8.TYPE_TELEMETRY, build_telemetry(), true)
    end
end