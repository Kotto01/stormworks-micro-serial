#!/usr/bin/env lua
-- ===========================================================================
-- SCS-8 binding tests: end-to-end link behavior over a fake composite wire.
--
--   lua tests/test_binding.lua
--   luajit tests/test_binding.lua
-- ===========================================================================

local script = (arg and arg[0]) or ""
local dir = script:match("^(.*)[/\\][^/\\]+$") or "."
local root = dir .. "/.."
package.path = root .. "/lua/?.lua;" .. package.path

local scs8 = require("scs8")
local swlink = require("sw_binding")

local pass, fail = 0, 0
local failures = {}
local function check(name, ok, detail)
    if ok then
        pass = pass + 1
    else
        fail = fail + 1
        failures[#failures + 1] = name .. (detail and (": " .. detail) or "")
        print("FAIL  " .. name .. (detail and ("  [" .. detail .. "]") or ""))
    end
end

-- ---------------------------------------------------------------- fake wire

local function make_bus() return { nums = {}, bools = {} } end

local function transport(read_bus, write_bus)
    return {
        read = function()
            local nums, bools = {}, {}
            for i = 1, 32 do nums[i] = read_bus.nums[i] or 0 end
            return nums, bools
        end,
        write = function(nums, strobe)
            for i = 1, 32 do write_bus.nums[i] = nums[i] or 0 end
            write_bus.bools[1] = strobe and true or false
        end,
    }
end

-- ------------------------------------------------- test 1: node -> hub text+ACK

do
    local busAtoB, busBtoA = make_bus(), make_bus()
    local got = { hub_text = {}, hub_msgs = {}, acks = {} }

    local linkA = swlink.new({
        address = 2,
        transport = transport(busBtoA, busAtoB),
        on_ack = function(seq) got.acks[#got.acks + 1] = seq end,
    })
    local linkB = swlink.new({
        address = 1,   -- hub
        transport = transport(busAtoB, busBtoA),
        on_message = function(frame)
            got.hub_msgs[#got.hub_msgs + 1] = frame
            if frame.type == scs8.TYPE_TEXT then
                local msgid = string.byte(frame.payload, 1)
                local store = got.hub_text[msgid] or {}
                local idx = string.byte(frame.payload, 2)
                store[idx] = string.sub(frame.payload, 4)
                got.hub_text[msgid] = store
            end
        end,
    })

    local message = "FUEL 42 PCT / ALL SYSTEMS NOMINAL"   -- 33 bytes -> 2 frags
    local msgid = 0x07
    linkA.send_text(1, msgid, message, true)

    for _ = 1, 40 do
        linkA.tick()
        linkB.tick()
    end

    -- hub received both fragments and can reassemble
    local store = got.hub_text[msgid]
    check("e2e/hub_received_text", store ~= nil and store[0] ~= nil and store[1] ~= nil)
    if store and store[0] and store[1] then
        local frags = {
            string.char(msgid, 0, 2) .. store[0],
            string.char(msgid, 1, 2) .. store[1],
        }
        local m, text = scs8.join_text(frags)
        check("e2e/hub_reassembled", m == msgid and text == message,
              tostring(text))
    end

    -- node received the hub's auto-ACK for its last fragment
    check("e2e/node_got_ack", #got.acks >= 1)

    -- dedup: further ticks must not re-deliver the same frame
    local before = #got.hub_msgs
    for _ = 1, 10 do
        linkA.tick()
        linkB.tick()
    end
    check("e2e/dedup", #got.hub_msgs == before)
end

-- ------------------------------------------------- test 2: telemetry + session

do
    local busAtoB, busBtoA = make_bus(), make_bus()
    local got = { telemetry = {} }

    local linkA = swlink.new({
        address = 3,
        transport = transport(busBtoA, busAtoB),
    })
    local linkB = swlink.new({
        address = 1,
        transport = transport(busAtoB, busBtoA),
        on_message = function(frame)
            if frame.type == scs8.TYPE_TELEMETRY then
                got.telemetry[#got.telemetry + 1] = frame
            end
        end,
    })

    local payload = scs8.encode_tlv(scs8.TAG_NODE_UPTIME, 3600, "u32") ..
                    scs8.encode_tlv(0x10, 1234, "u16")
    linkA.send(1, scs8.TYPE_TELEMETRY, payload, false)
    for _ = 1, 10 do
        linkA.tick()
        linkB.tick()
    end

    check("telemetry/delivered", #got.telemetry == 1)
    if #got.telemetry == 1 then
        local f = got.telemetry[1]
        check("telemetry/fields", f.src == 3 and f.dst == 1
              and f.type == scs8.TYPE_TELEMETRY and not f.ack_req)
        local entries = scs8.decode_tlv(f.payload)
        check("telemetry/tlv", #entries == 2
              and entries[1].tag == 0x01 and entries[1].value == 3600
              and entries[2].tag == 0x10 and entries[2].value == 1234)
    end
end

-- ------------------------------------------------- test 3: relay flag math

do
    local busX, busY = make_bus(), make_bus()
    local link = swlink.new({ address = 2, transport = transport(busX, busY) })

    -- frame with hops=2, FORWARDED set, no ACK_REQ
    local frame = scs8.parse_frame(
        scs8.build_frame(1, 3, scs8.TYPE_TELEMETRY, 0x10, "abc",
                         scs8.FLAG_FORWARDED + (2 * 4)))
    check("relay/parse_flags", frame.hops == 2 and frame.forwarded and not frame.ack_req)

    check("relay/queues", link.relay(frame) == true)
    link.tick()   -- emit the relayed frame
    local emitted = table.concat((function()
        local t = {}
        for i = 1, 32 do t[i] = string.char(busY.nums[i] or 0) end
        return t
    end)())

    local rf = scs8.parse_frame(emitted)
    check("relay/hops_incremented", rf ~= nil and rf.hops == 3)
    check("relay/forwarded_set", rf ~= nil and rf.forwarded)
    check("relay/src_dst_unchanged", rf ~= nil and rf.src == 3 and rf.dst == 1)
    check("relay/payload_intact", rf ~= nil and rf.payload == "abc")

    -- saturation: hops=7 relay must refuse
    local full = scs8.parse_frame(
        scs8.build_frame(1, 3, scs8.TYPE_TELEMETRY, 0x11, "abc", 7 * 4))
    check("relay/saturates", link.relay(full) == false)
end

-- ------------------------------------------------- test 4: one frame per tick

do
    local busAtoB, busBtoA = make_bus(), make_bus()
    local linkA = swlink.new({ address = 2, transport = transport(busBtoA, busAtoB) })
    linkA.send(1, scs8.TYPE_HEARTBEAT, "", false)
    linkA.send(1, scs8.TYPE_HEARTBEAT, "", false)
    linkA.send(1, scs8.TYPE_HEARTBEAT, "", false)

    linkA.tick()
    local first = table.concat((function()
        local t = {}
        for i = 1, 32 do t[i] = string.char(busAtoB.nums[i] or 0) end
        return t
    end)())
    local f1 = scs8.parse_frame(first)
    check("rate/one_per_tick", f1 ~= nil and f1.seq == 0 and linkA.pending() == 2)
    linkA.tick()
    local second = table.concat((function()
        local t = {}
        for i = 1, 32 do t[i] = string.char(busAtoB.nums[i] or 0) end
        return t
    end)())
    local f2 = scs8.parse_frame(second)
    check("rate/second_frame", f2 ~= nil and f2.seq == 1)
end

-- ---------------------------------------------------------------- summary

print(string.format("test_binding: %d passed, %d failed", pass, fail))
if #failures > 0 then
    print("failures:")
    for i = 1, #failures do print("  - " .. failures[i]) end
end
os.exit(fail == 0 and 0 or 1)