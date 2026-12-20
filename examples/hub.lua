-- ===========================================================================
-- SCS-8 example: TELEMETRY HUB
--
-- Role: central collector. All nodes report to this address (0x01).
-- Topology: star (each node has its own composite link to the hub MC) or
--           ring (set RING = true; this MC relays frames addressed to others).
--
-- In-game usage:
--   1. Build the bundle first:  make bundle
--   2. Paste dist/hub.lua into the hub microcontroller's logic editor.
--   3. Wire one composite link per node (star), or chain node composites
--      for a ring.
--
-- Offline syntax check:  luajit -bl examples/hub.lua > /dev/null
-- ===========================================================================

local scs8 = require("scs8")
local swlink = require("sw_binding")

-- --------------------------------------------------------------- config
local ADDRESS = 1        -- the hub is address 0x01 by standard
local RING    = false    -- true if this hub sits in a ring

-- --------------------------------------------------------------- state
local nodes = {}         -- src address -> { last_seen = tick, uptime = nil, ... }
local text_inbox = {}    -- msgid -> { total, parts }
local tick_count = 0

local function note_node(src)
    local n = nodes[src]
    if not n then
        n = { last_seen = tick_count, uptime = nil, status = nil, version = nil }
        nodes[src] = n
        debug.log("SCS-8: node " .. src .. " joined")
    end
    n.last_seen = tick_count
end

-- --------------------------------------------------------------- link
local link = swlink.new({
    address = ADDRESS,
    hub = ADDRESS,
    relay = RING,
    on_message = function(frame)
        note_node(frame.src)

        if frame.type == scs8.TYPE_HELLO then
            local role = string.byte(frame.payload, 1) or 0
            local names = { [scs8.ROLE_HUB] = "hub", [scs8.ROLE_NODE] = "node",
                            [scs8.ROLE_RELAY] = "relay" }
            debug.log("SCS-8: HELLO from " .. frame.src .. " role="
                      .. (names[role] or "?"))

        elseif frame.type == scs8.TYPE_HEARTBEAT then
            -- liveness only; nothing to decode
            return

        elseif frame.type == scs8.TYPE_TELEMETRY then
            local ok, entries = pcall(scs8.decode_tlv, frame.payload)
            if not ok then
                debug.log("SCS-8: bad TLV from " .. frame.src)
                return
            end
            for _, e in ipairs(entries) do
                if e.tag == scs8.TAG_NODE_UPTIME then
                    nodes[frame.src].uptime = e.value
                elseif e.tag == scs8.TAG_PROTOCOL_VERSION then
                    nodes[frame.src].version = e.value
                elseif e.tag == scs8.TAG_NODE_STATUS then
                    nodes[frame.src].status = e.value
                else
                    debug.log("SCS-8: node " .. frame.src
                              .. " tag 0x" .. string.format("%02x", e.tag)
                              .. " = " .. tostring(e.value))
                end
            end
            local n = nodes[frame.src]
            debug.log("SCS-8: telemetry node=" .. frame.src
                      .. " uptime=" .. tostring(n.uptime)
                      .. " status=" .. tostring(n.status))

        elseif frame.type == scs8.TYPE_TEXT then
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
                debug.log("SCS-8: TEXT from " .. frame.src .. ": " .. text)
                text_inbox[msgid] = nil
            end
        end
    end,
})

-- --------------------------------------------------------------- game hooks
function onTick()
    tick_count = tick_count + 1
    link.tick()

    -- Report which nodes are silent (no heartbeat/telemetry for 10 s).
    if tick_count % 600 == 0 then
        for src, n in pairs(nodes) do
            if tick_count - n.last_seen > 600 then
                debug.log("SCS-8: node " .. src .. " silent >10s")
            end
        end
    end
end