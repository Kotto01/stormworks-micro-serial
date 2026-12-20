-- ===========================================================================
-- SCS-8 Stormworks composite transport binding ("swlink").
--
-- Maps SCS-8 frames onto Stormworks microcontroller composite channels:
--   * output composite number channels 1..32  -> frame bytes 0..31
--   * output composite bool channel 1         -> STROBE (toggles per frame)
--   * input composite number channels 1..32   <- peer frame bytes
--   * input composite bool channel 2          -> peer BUSY (reserved, v1.0)
--
-- Uses the global `input`/`output` tables when running inside Stormworks;
-- otherwise uses an injectable transport (for offline tests).
-- ===========================================================================

local M = {}

local scs8 = _G.SCS8
if not scs8 then
    local ok, mod = pcall(require, "scs8")
    if not ok then error("swlink: scs8 module not found", 2) end
    scs8 = mod
end
M.scs8 = scs8

local CHANNELS     = 32
local STROBE_BOOL  = 1     -- output bool: toggles on every transmitted frame
local BUSY_IN_BOOL = 2     -- input bool: peer busy flag (reserved in v1.0)

local DEDUP_WINDOW = 256   -- (src,seq) keys retained for duplicate rejection

-- ---------------------------------------------------------------- helpers

local function clamp_byte(v)
    v = math.floor(v or 0)
    if v < 0 then return 0 end
    if v > 255 then return 255 end
    return v
end

local function game_transport()
    if type(input) == "table" and type(input.getNumber) == "function"
       and type(output) == "table" and type(output.setNumber) == "function" then
        return {
            read = function()
                local nums, bools = {}, {}
                for i = 1, CHANNELS do
                    nums[i] = clamp_byte(input.getNumber(i))
                    bools[i] = input.getBool(i) and true or false
                end
                return nums, bools
            end,
            write = function(nums, strobe)
                for i = 1, CHANNELS do
                    output.setNumber(i, nums[i] or 0)
                end
                if output.setBool then output.setBool(STROBE_BOOL, strobe) end
            end,
        }
    end
    return nil
end

-- ---------------------------------------------------------------- link

-- opts:
--   address (required), hub, ack_timeout, max_retries, auto_ack,
--   relay (true = ring relay: re-emit frames not addressed to us),
--   transport { read = fn() -> nums, bools ; write = fn(nums, strobe) },
--   on_message, on_ack, on_nack, on_giveup
function M.new(opts)
    opts = opts or {}
    local link = {}

    link.session = scs8.new_session({
        address     = opts.address,
        hub         = opts.hub,
        ack_timeout = opts.ack_timeout,
        max_retries = opts.max_retries,
        auto_ack    = opts.auto_ack,
        on_message  = opts.on_message,
        on_ack      = opts.on_ack,
        on_nack     = opts.on_nack,
        on_giveup   = opts.on_giveup,
    })
    link.address = link.session.address
    link.transport = opts.transport or game_transport()
    link.relay_enabled = opts.relay and true or false
    link.out_queue = {}          -- FIFO of frames awaiting transmission
    link.seen = {}               -- dedup keys "src*256+seq" -> true
    link.seen_order = {}         -- FIFO of keys (bounded by DEDUP_WINDOW)
    link.strobe = false
    link.stats = { rx = 0, tx = 0, dup = 0, err = 0 }

    local function mark_seen(src, seq)
        local key = src * 256 + seq
        if link.seen[key] then
            link.stats.dup = link.stats.dup + 1
            return true
        end
        link.seen[key] = true
        link.seen_order[#link.seen_order + 1] = key
        if #link.seen_order > DEDUP_WINDOW then
            local old = table.remove(link.seen_order, 1)
            link.seen[old] = nil
        end
        return false
    end

    local function write_frame(f)
        local nums = {}
        for i = 1, CHANNELS do
            nums[i] = (i <= #f) and string.byte(f, i) or 0
        end
        link.strobe = not link.strobe
        link.transport.write(nums, link.strobe)
        link.stats.tx = link.stats.tx + 1
    end

    local function queue(f)
        link.out_queue[#link.out_queue + 1] = f
    end

    -- Queue an outbound frame. Returns its SEQ.
    function link.send(dst, mtype, payload, ack_req)
        local frame = link.session.send(dst, mtype, payload or "", ack_req)
        queue(frame)
        return scs8.parse_frame(frame).seq
    end

    -- Queue a TEXT message (fragmented). Returns the msgid.
    function link.send_text(dst, msgid, text, ack_req)
        local frags = scs8.split_text(msgid, text)
        for i = 1, #frags do
            queue(link.session.send(dst, scs8.TYPE_TEXT, frags[i],
                                    ack_req and (i == #frags) or false))
        end
        return msgid
    end

    -- Ring relay: re-emit a frame not addressed to us with HOPS+1 and
    -- FORWARDED set (SRC stays the original sender). Returns true if queued.
    function link.relay(frame)
        if frame.hops >= scs8.MAX_HOPS then return false end
        local flags = frame.flags - frame.hops * 4   -- clear old HOPS bits
        flags = flags + (frame.hops + 1) * 4         -- set new HOPS value
        if flags % 4 < 2 then flags = flags + 2 end  -- set FORWARDED bit
        queue(scs8.build_frame(frame.dst, frame.src, frame.type, frame.seq,
                               frame.payload, flags))
        return true
    end

    -- Advance the link one game tick. Call from onTick().
    function link.tick()
        if not link.transport then return end

        -- 1. receive: read composite input, parse one frame candidate
        local nums = link.transport.read()
        local data = {}
        for i = 1, CHANNELS do data[i] = string.char(nums[i] or 0) end
        local s = table.concat(data)
        local frame, err = scs8.parse_frame(s)
        if frame then
            link.stats.rx = link.stats.rx + 1
            if not mark_seen(frame.src, frame.seq) then
                if link.relay_enabled
                   and frame.dst ~= link.address
                   and frame.dst ~= scs8.ADDR_BROADCAST
                   and frame.src ~= link.address then
                    -- ring relay: not for us -> re-emit with HOPS+1
                    link.relay(frame)
                else
                    local outs = link.session.feed(s)
                    if outs then
                        for i = 1, #outs do queue(outs[i]) end
                    end
                end
            end
        elseif err and err ~= "truncated" and err ~= "sync" then
            link.stats.err = link.stats.err + 1
        end

        -- 2. session timers: retransmissions
        local retrans = link.session.tick()
        for i = 1, #retrans do queue(retrans[i]) end

        -- 3. transmit at most one frame per tick (composite carries one frame)
        local f = table.remove(link.out_queue, 1)
        if f then write_frame(f) end
    end

    function link.pending()
        return #link.out_queue
    end

    return link
end

_G.SWLINK = M

return M