#!/usr/bin/env lua
-- ===========================================================================
-- SCS-8 example smoke test: runs dist/node.lua and dist/hub.lua (the actual
-- paste-ready bundles) against each other over a fake composite wire and
-- verifies telemetry + ACK flow end to end.
--
-- Requires the bundles:  make bundle
--
--   lua tests/test_examples.lua
-- ===========================================================================

local script = (arg and arg[0]) or ""
local dir = script:match("^(.*)[/\\][^/\\]+$") or "."
local root = dir .. "/.."

local function load_file(path)
    local f = io.open(path, "r")
    assert(f, "missing " .. path .. " (run: make bundle)")
    local code = f:read("*a")
    f:close()
    return code
end

local node_code = load_file(root .. "/dist/node.lua")
local hub_code  = load_file(root .. "/dist/hub.lua")

-- fake wires: node output -> hub input, hub output -> node input
local bus_n2h = { nums = {}, bools = {} }
local bus_h2n = { nums = {}, bools = {} }

local function make_env(bus_out, bus_in, logs)
    local env = setmetatable({}, { __index = _G })
    env.output = {
        setNumber = function(i, v) bus_out.nums[i] = v end,
        setBool   = function(i, v) bus_out.bools[i] = v and true or false end,
    }
    env.input = {
        getNumber = function(i) return bus_in.nums[i] or 0 end,
        getBool   = function(i) return bus_in.bools[i] or false end,
    }
    env.debug = { log = function(msg) logs[#logs + 1] = tostring(msg) end }
    return env
end

local node_logs, hub_logs = {}, {}
local node_env = make_env(bus_n2h, bus_h2n, node_logs)
local hub_env  = make_env(bus_h2n, bus_n2h, hub_logs)

local function load_into(code, env)
    local chunk, err
    if jit then
        chunk, err = loadstring(code)
        if chunk then setfenv(chunk, env) end
    else
        chunk, err = load(code, "bundle", "t", env)
    end
    assert(chunk, "bundle failed to load: " .. tostring(err))
    local ok, run_err = pcall(chunk)
    assert(ok, "bundle load error: " .. tostring(run_err))
    return env
end

load_into(node_code, node_env)
load_into(hub_code, hub_env)
assert(type(node_env.onTick) == "function", "node bundle defines no onTick")
assert(type(hub_env.onTick) == "function", "hub bundle defines no onTick")

-- run 400 game ticks (~6.7 s): HELLO + several telemetry cycles + heartbeat
for _ = 1, 400 do
    node_env.onTick()
    hub_env.onTick()
end

local pass, fail = 0, 0
local function check(name, ok, detail)
    if ok then pass = pass + 1 else
        fail = fail + 1
        print("FAIL  " .. name .. (detail and ("  [" .. detail .. "]") or ""))
    end
end

local function any_log(logs, pattern)
    for _, line in ipairs(logs) do
        if line:find(pattern, 1, true) then return true end
    end
    return false
end

check("smoke/hub_sees_node", any_log(hub_logs, "node 2 joined"))
check("smoke/hub_sees_hello", any_log(hub_logs, "HELLO from 2"))
check("smoke/hub_gets_telemetry", any_log(hub_logs, "SCS-8: telemetry node=2"))
check("smoke/node_gets_ack", any_log(node_logs, "SCS-8: ack for seq"))
check("smoke/hub_silent_check_runs", #hub_logs > 0)

-- node should have no giveup events within 400 ticks (acks keep arriving)
check("smoke/no_giveup", not any_log(node_logs, "gave up"))

print(string.format("test_examples: %d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)