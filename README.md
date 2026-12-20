# stormworks-micro-serial — SCS-8

**SCS-8 v1.0.0** — Stormworks Composite Serial: an 8-bit binary communication
standard for microcontroller composite connections in *Stormworks: Build and
Rescue*. Send encoded byte strings (including ASCII text) between
microcontrollers, with addressing, CRC-8 integrity, ACK/retry semantics, and
a telemetry profile where every node reports to a central hub — over a star
of isolated links or a ring.

Normative spec: **docs/SCS8-SPEC.md**. Reference implementations:
`python/scs8.py` and `lua/scs8.lua` + `lua/sw_binding.lua`. Canonical test
vectors: `tests/vectors.json`.

## Layout

```
docs/SCS8-SPEC.md        normative standard (frame format, TLV, TEXT,
                         session layer, topologies, telemetry profile)
python/scs8.py           Python reference implementation + session layer
python/crosscheck.py     runs Lua engines and diffs against canonical vectors
lua/scs8.lua             Lua reference implementation (Lua 5.1..5.5 safe)
lua/sw_binding.lua       Stormworks composite transport binding ("swlink")
lua/json.lua             minimal JSON codec for tests
tools/gen_vectors.py     canonical vector generator
tools/make_bundle.py     single-file in-game bundle builder
tests/vectors.json       canonical conformance vectors
tests/test_scs8.py       Python conformance suite
tests/test_scs8.lua      Lua conformance suite (Lua 5.5 + LuaJIT)
tests/test_binding.lua   transport binding tests over a fake wire
tests/test_examples.lua  end-to-end smoke test of the bundled examples
examples/node.lua        telemetry node example (star or ring)
examples/hub.lua         telemetry hub example
dist/                    generated paste-ready bundles (make bundle)
Makefile                 vectors / test / crosscheck / bundle / smoke
```

## Quick start

```sh
make test          # regenerate vectors, run Python + Lua suites (both engines)
make crosscheck    # Lua engines vs canonical vectors, byte-for-byte
make bundle        # build dist/node.lua + dist/hub.lua for in-game paste
make smoke         # run the bundled node+hub examples against each other
```

Requirements: Python 3, Lua 5.4/5.5 (`lua`), LuaJIT (`luajit`) optional but
recommended (the reference must work on Stormworks' embedded dialect).

## Using in-game

1. Run `make bundle`.
2. Open your telemetry hub microcontroller in Stormworks, paste the contents
   of `dist/hub.lua` into its logic editor.
3. Open each node microcontroller, paste `dist/node.lua`, and edit the
   `ADDRESS` constant (unique 1..254 per node; hub is `0x01`).
4. Wiring:
   - **Star:** node composite output → hub composite input, and hub output →
     node input (one connection pair per node).
   - **Ring:** chain MCs; set `RING = true` in each node's config so frames
     not addressed to it are relayed (max 7 hops, loop-safe by dedup).
5. Watch `debug.log` output on the hub: HELLO, telemetry, and reassembled
   TEXT messages appear as they arrive.

## Sending a string message (any node)

```lua
-- on a link built with swlink.new({...})
local frames = scs8.split_text("engine temp 91.3C", 0x21)
for _, f in ipairs(frames) do
    link.send(HUB, scs8.TYPE_TEXT, f, true)   -- one frame per tick
end
```

The receiver reassembles by (SRC, MSGID) — see `examples/hub.lua` for the
complete handler.

## Reproducibility guarantees

- One canonical vector file (`tests/vectors.json`) pins every encoder,
  decoder, CRC, and parse-error reason byte-for-byte.
- Python and Lua suites each carry an *independent* CRC-8 implementation and
  must agree with the library and with each other.
- `python/crosscheck.py` proves the Lua implementation reproduces the
  canonical vectors on every available Lua engine.
- `tests/test_examples.lua` runs the actual paste-ready bundles end to end,
  so what you paste in-game is what was tested.

## Status

- Offline-verified: frame codec, CRC, TLV, TEXT split/join, session
  (ACK/retry/dedup), transport binding, relay math, bundled examples
  (Python 20/20, Lua 140/140 on Lua 5.5 and LuaJIT, binding 16/16, smoke
  6/6, crosscheck 132 comparisons OK).
- Needs in-game confirmation (see spec section 14 checklist): physical
  channel mapping, STROBE behavior, ring latency across multiple gates.

## License

MIT (see LICENSE).