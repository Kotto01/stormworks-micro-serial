# SCS-8 — Stormworks Composite Serial

**Version 1.0.0** — an 8-bit binary communication standard for microcontroller
composite connections in *Stormworks: Build and Rescue*.

SCS-8 carries encoded byte strings (including ASCII text) between
microcontrollers over composite connections, with addressing, integrity
checking, request/response + ACK semantics, and a telemetry profile in which
every node reports back to a central **telemetry hub** — over a star of
isolated point-to-point links or over a ring.

This document is normative. The reference implementations
(`python/scs8.py`, `lua/scs8.lua`, `lua/sw_binding.lua`) and the canonical
vector set (`tests/vectors.json`) are the conformance anchors.

---

## 1. Conformance terminology

- **MUST / MUST NOT** — absolute requirements.
- **SHOULD / SHOULD NOT** — strongly recommended; deviations need justification.
- **MAY** — optional.

An implementation **conforms** if it reproduces every byte in
`tests/vectors.json` for the operations it implements (section 12).

---

## 2. Transport layer: Stormworks composite connections

SCS-8 rides on the composite connection between two microcontrollers.

| Property | Value |
|---|---|
| Number channels per composite connection | 32 (index 1..32, 1-based) |
| Boolean channels per composite connection | 32 (index 1..32, 1-based) |
| Game tick rate | 60 ticks/second |
| MC logic gate latency | 1 tick per gate; a direct MC↔MC composite link adds no extra latency |
| Frames per tick per direction | exactly 1 (the composite carries one frame at a time) |

Channel mapping used by the reference binding (`lua/sw_binding.lua`):

| Composite channel | Use |
|---|---|
| Output number 1..32 | Frame bytes 0..31 (byte *i* → channel *i+1*) |
| Output boolean 1 | **STROBE** — toggles state on every transmitted frame |
| Input number 1..32 | Peer frame bytes 0..31 |
| Input boolean 2 | Peer **BUSY** flag (reserved in v1.0; receivers MUST NOT rely on it) |

Because a frame is at most 32 bytes, one frame fits exactly in the 32 number
channels. Bytes beyond the frame length MUST be 0.

**Dialect note.** Stormworks' embedded Lua is a modified dialect; the
reference Lua code avoids dialect-specific features where possible and
resolves bitwise operations at load time (native operators → LuaJIT `bit`
library → pure arithmetic). Implementations MUST run on their target dialect
without modification.

---

## 3. Frame format

All multi-byte integers are **big-endian**. All floats are **IEEE-754
binary32** (section 7).

```
 0        1        2        3        4        5        6        7 ...      last
+--------+--------+--------+--------+--------+--------+--------+-------- ... +--------+
| SYNC   | DST    | SRC    | TYPE   | SEQ    | LEN    | FLAGS  | PAYLOAD  ... | CRC-8  |
| 0xAA   | addr   | addr   | u8     | u8     | u8     | u8     | 0..24 B ... | (over  |
|        |        |        |        |        |        |        |          ... | bytes  |
|        |        |        |        |        |        |        |          ... | 0..N-1]|
+--------+--------+--------+--------+--------+--------+--------+-------- ... +--------+
```

- `HEADER_LEN` = 7 bytes; `MAX_PAYLOAD` = 24 bytes; `MAX_FRAME` = 32 bytes.
- `LEN` counts payload bytes only (0..24). It is present even when 0.
- **CRC-8** is computed over every byte from SYNC through the end of the
  payload (i.e. all bytes except the CRC byte itself).

### 3.1 CRC-8 parameters

| Parameter | Value |
|---|---|
| Polynomial | 0x07 |
| Init value | 0x00 |
| Input reflection | none |
| Output reflection | none |
| XOR output | 0x00 |

Check vector: `crc8("A") = 0xC0` (192).

### 3.2 FLAGS byte

```
 bit:  7 6 5   4 3 2   1         0
      +-----+---------+---------+
      | RSV |  HOPS   |FWRK|ACKR|
      +-----+---------+---------+
```

| Bit(s) | Name | Meaning |
|---|---|---|
| 0 | `ACK_REQ` | Sender requests an ACK for this frame (section 10). |
| 1 | `FORWARDED` | Frame was relayed at least once (ring topology). |
| 2..4 | `HOPS` | Relay count, 0..7 (`MAX_HOPS` = 7). |
| 5..7 | reserved | MUST be 0 on transmit; receivers MUST ignore. |

### 3.3 Parse rules

A receiver MUST reject a frame when:

1. byte 0 ≠ 0xAA → reason `sync`
2. the stream is shorter than `HEADER_LEN + LEN + 1` → reason `truncated`
3. `LEN` > 24 → reason `length`
4. the trailing CRC-8 does not match → reason `crc`

A frame is otherwise **valid** and its fields MUST be exposed exactly as
encoded (no normalization).

---

## 4. Addressing and roles

| Address | Meaning |
|---|---|
| `0x00` | Unassigned / reserved. MUST NOT appear as DST or SRC of a valid frame. |
| `0x01`..`0xFE` | Valid node addresses. |
| `0xFF` | Broadcast. |

- The **telemetry hub MUST use address `0x01`** (`HUB_DEFAULT`) unless a
  deployment explicitly reassigns it.
- Every node address MUST be unique within a topology.
- Roles are announced in HELLO payloads (section 6), not encoded in the
  address: `ROLE_HUB = 0x01`, `ROLE_NODE = 0x02`, `ROLE_RELAY = 0x03`.

Delivery rules:

- A node processes a frame when `DST == its address` or `DST == 0xFF`.
- Frames with any other DST are not its business — except in ring mode,
  where they are relayed (section 11.2).

---

## 5. Message types

| Value | Type | Payload |
|---|---|---|
| `0x01` | `HELLO` | 1 byte: role (`ROLE_*`). Sent on startup. |
| `0x02` | `HEARTBEAT` | Optional 1 byte: sender address. Empty payload is valid. |
| `0x03` | `TELEMETRY` | TLV stream (section 8). |
| `0x04` | `REQUEST` | 1 byte request code + optional arguments. |
| `0x05` | `RESPONSE` | Implementation-defined per request code. |
| `0x06` | `ACK` | Exactly 1 byte: the SEQ being acknowledged. |
| `0x07` | `NACK` | Exactly 1 byte: the SEQ being negatively acknowledged. |
| `0x08` | `TEXT` | Fragment header + ASCII data (section 9). |

`TYPE_MAX = 0x08`. Types above `TYPE_MAX` MUST be rejected on parse
(reserved for future versions).

Standard request codes: `REQ_PING = 0x01` (RESPONSE echoes a u16),
`REQ_GET_TELEMETRY = 0x02` (RESPONSE is a TELEMETRY-style TLV stream).

---

## 6. Numeric encodings

- Integers: big-endian, two's complement for signed.
  `u8`, `s16`, `u16`, `s32`, `u32` codecs are provided by both references.
- Floats: **IEEE-754 binary32**, round-to-nearest-even, on the wire as 4
  big-endian bytes.
  - Exact values MUST round-trip: `decode(encode(v)) == v` for all f32
    representable `v`.
  - Denormals MUST be supported: `2^-149` → `00000001`; `2^-150` →
    `00000000` (rounds to zero, ties-to-even).
  - Infinities: `+inf` → `7f800000`, `-inf` → `ff800000`.
  - **Overflow rule (normative):** a finite value outside f32 range MUST be
    encoded as signed infinity bytes (not an error). Example: `3.5e38` →
    `7f800000`. This keeps senders total (no exception paths in hot loops).
  - NaN: encoders MAY emit `ffffffff`; receivers MUST accept any NaN
    encoding (`7fC00000`..`ffffffFF` with exponent 0xFF and nonzero mantissa).

---

## 7. TLV payload encoding

Structured payloads (TELEMETRY, RESPONSE) use a tag-length-value stream:

```
TAG (1 byte) | LEN (1 byte) | VALUE (LEN bytes)
```

- Entries concatenate back-to-back; there is no stream terminator.
- `LEN` is 0..255. A TLV stream fits one frame only while the total is
  ≤ 24 bytes; longer streams MUST be split across frames of the same
  message type and SRC/SEQ-grouped by the application (or use TEXT).

### 7.1 Standard tag registry

| Tag | Name | Type | Notes |
|---|---|---|---|
| `0x01` | `TAG_NODE_UPTIME` | u32 | Ticks since node start. |
| `0x02` | `TAG_PROTOCOL_VERSION` | u16 | `(major << 8) | minor`. |
| `0x03` | `TAG_NODE_STATUS` | u8 | Bit flags; bit0 = reporting. |
| `0x10`..`0xEF` | user-defined | any | Deployments MUST NOT collide without coordination. |
| `0xF0`..`0xFF` | reserved | any | Future standard tags. |

Decoders MUST keep unknown tags as raw bytes (tag + value preserved, no
interpretation).

---

## 8. TEXT messages (encoded strings)

TEXT carries ASCII strings across one or more frames.

Fragment payload layout (3-byte header + data):

```
MSGID (1) | IDX (1) | CNT (1) | DATA (0..21 bytes)
```

- `MSGID` (0..255): message identifier. Re-assemblers MUST key buffers by
  (SRC, MSGID). Senders SHOULD avoid reusing a MSGID against the same
  destination until the previous message completed.
- `IDX`: 0-based fragment index. `CNT`: total fragments (1..255).
- `DATA`: ASCII only (0x00..0x7F). Non-ASCII senders MUST encode first
  (e.g. UTF-8 is out of scope for v1.0).
- Per-fragment data limit: 21 bytes → max message 255 × 21 = 5355 bytes.
- Empty message → exactly one fragment with `DATA` length 0.
- Reassembly rules: collect fragments by (SRC, MSGID); a message is
  complete when indices 0..CNT-1 are all present. Duplicated (SRC, MSGID,
  IDX) MUST be treated as the same fragment (idempotent overwrite).
- `join_text` MUST fail with `frag_mismatch` on: inconsistent CNT, duplicate
  conflicting IDX, `IDX >= CNT`, short fragment (< 3 bytes), or mismatched
  MSGID; and with `frag_incomplete` when indices are missing.

---

## 9. Session layer

- **SEQ**: 1-byte, wraps 255 → 0. Every frame carries the sender's current
  SEQ (even ACK/NACK frames carry their own next SEQ).
- **ACK semantics**: a receiver with `ACK_REQ` set and `auto_ack` enabled
  (default) MUST send `ACK(dst=frame.src, src=self, payload=char(frame.seq))`.
  Senders disable auto-ACK per session when they prefer manual control.
- **Retransmission**: a sender with `ACK_REQ` set MUST retransmit the
  identical frame (same SEQ, same bytes) after `ack_timeout` ticks
  (default 120 = 2 s), up to `max_retries` times (default 3), then give up
  (notify the application).
- **ACK handling**: on receiving ACK/NACK whose payload byte matches a
  pending SEQ, the sender resolves that pending entry (first match wins;
  late/duplicate ACKs for unknown SEQs are ignored).
- **Broadcast**: frames with DST 0xFF are processed by every node. A
  broadcast sender SHOULD NOT set `ACK_REQ` (multiple ACKs would arrive;
  the first resolves the pending entry, the rest are ignored).
- **Deduplication**: receivers MUST drop frames whose (SRC, SEQ) pair was
  seen within the last 256 distinct keys (reference window). This makes
  ring relays and retransmission idempotent.

---

## 10. Topologies

### 10.1 Star (isolated connections to the hub)

Every node has a dedicated composite link pair to the hub MC:

```
        composite A            composite B
  node2 <-------------> hub <-------------> node3
                     (etc.)
```

- Wiring: node output composite → hub input composite; hub output composite
  → node input composite. Two physical composite connections per node
  (one per direction), or one bidirectional composite cable if the game
  version supports it on a single cable.
- `relay` is false. The hub address is 0x01. All telemetry flows to the hub.
- This is the simplest, lowest-latency topology: 1 tick per hop.

### 10.2 Ring

MCs are chained so each composite output feeds the next node's composite
input (and the return path is chained likewise):

```
  hub(0x01) <---> node2 <---> node3 <---> node4(=hub, closes the ring)
```

- Every ring MC sets `relay = true`.
- **Relay rule:** a frame not addressed to the relaying node (DST ≠ own
  address, DST ≠ broadcast, SRC ≠ own address) MUST be re-emitted with:
  - `HOPS` incremented by 1 (refuse to relay when `HOPS` ≥ 7),
  - `FORWARDED` set,
  - SRC and DST unchanged,
  - all other bytes unchanged (including SEQ — retransmission idempotence
    depends on it).
- Loop prevention: the dedup window (section 9) plus the HOPS cap guarantee
  termination even with duplicate composite paths.
- Latency: `HOPS` ticks per full traverse (1 tick per MC gate). A ring of
  N nodes gives worst-case N-1 ticks to the hub.

### 10.3 Isolated point-to-point

A single MC↔MC link with no hub: identical frame rules; addressing is just
the two node addresses. Useful for inter-vehicle or subsystem links.

---

## 11. Telemetry profile

Default cadence (the reference examples; deployments MAY tune):

| Stream | Type | Cadence | ACK |
|---|---|---|---|
| Presence | HELLO (role byte) | once at startup | yes |
| Liveness | HEARTBEAT | every 300 ticks (5 s) | no |
| Data | TELEMETRY (TLV) | every 60 ticks (1 s) | yes |

Standard TELEMETRY payload for a node (built by `examples/node.lua`):

```
TAG_NODE_UPTIME (u32) | TAG_PROTOCOL_VERSION (u16) | TAG_NODE_STATUS (u8) | 0x10 sensor (u16)
```

Hub behavior (reference `examples/hub.lua`):

- Track per-node `last_seen`, `uptime`, `status`, `version`.
- Log unknown tags verbatim.
- Flag nodes silent for > 600 ticks (10 s).
- Reassemble and display TEXT messages from any node.

---

## 12. Conformance and reproducibility

The standard is reproducible by construction:

1. **Canonical vectors.** `tools/gen_vectors.py` (Python reference) writes
   `tests/vectors.json`: CRC vectors, frame build/parse vectors (hex +
   field expectations), numeric codec vectors (including f32 edge cases),
   TLV encode/decode vectors, TEXT split/join vectors, and parse-error
   vectors with exact reason strings.
2. **Test suites.**
   - `tests/test_scs8.py` — Python conformance (independent table CRC
     cross-check, f32 property tests vs `struct`, session behaviors).
   - `tests/test_scs8.lua` — Lua conformance; runs on Lua 5.5 and LuaJIT;
     `--emit OUT` writes computed results for cross-checking.
   - `tests/test_binding.lua` — transport binding over a fake wire
     (end-to-end text+ACK, telemetry, dedup, relay math, one-frame-per-tick).
   - `tests/test_examples.lua` — runs the actual paste-ready bundles
     (`dist/node.lua`, `dist/hub.lua`) against each other end to end.
3. **Cross-language check.** `python/crosscheck.py` runs the Lua suite under
   each available engine and compares every computed value against
   `tests/vectors.json` byte-for-byte.

`make test` runs everything; `make crosscheck` runs the cross-language
check; `make bundle` regenerates the paste-ready in-game scripts.

### Versioning rules

- **MAJOR**: incompatible frame-layout or semantic changes.
- **MINOR**: additive changes (new types/tags/flags) that old receivers can
  ignore safely (reserved bits/types make this possible by design).
- Every version bump MUST regenerate `tests/vectors.json` and update the
  `version` field inside it.

---

## 13. Implementation notes (portability)

- **Lua dialects.** Avoid native bitwise syntax in source files when LuaJIT
  must parse them (5.1 has no `&`/`~` operators); load such snippets from
  strings, or use the `bit` library, or pure arithmetic (all three are
  implemented in `lua/scs8.lua` with load-time selection).
- **f32 without `struct`.** The Lua reference implements round-to-nearest-even
  manually (`frexp` → scale → `round_half_even`); it matches CPython's
  `struct.pack(">f")` on every vector, including denormals and overflow.
- **Python reference.** `python/scs8.py` uses `struct` for f32 and catches
  `OverflowError` to apply the overflow→infinity rule (section 6).
- **Stormworks API surface** (verified against the game's Lua reference and
  community scripts): `input.getNumber(i)` / `input.getBool(i)`,
  `output.setNumber(i, v)` / `output.setBool(i, v)` with 1-based channels
  1..32; `onTick()` at 60 Hz; `debug.log(msg)`; `property.getNumber/getBool/
  getText(label)`; `async.httpGet(port, url)` + `httpReply(port, req, resp)`;
  `screen.*` drawing API; `map.screenToMap/mapToScreen`.
- **No filesystem in-game.** Stormworks MC Lua has no `require`; ship
  single-file bundles (`make bundle`) for in-game use.

---

## 14. In-game validation checklist (offline-verified items marked)

- [ ] Two MCs connected by composite cables exchange frames (verify channel
      mapping 1..32 ↔ bytes 0..31 with a probe script before trusting the
      binding). *(offline: frame codec verified; wire mapping assumed from
      API docs — confirm in-game)*
- [ ] STROBE toggles on output boolean 1 per transmitted frame.
- [ ] Hub receives HELLO + TELEMETRY from ≥ 2 nodes (star). *(offline:
      `tests/test_examples.lua` verifies the full stack on a fake wire)*
- [ ] ACKs resolve pending sends; retransmission fires after 120 ticks when
      the return path is cut. *(offline: session tests)*
- [ ] Ring: cut one ring leg and confirm frames still reach the hub via the
      other direction with HOPS incremented. *(offline: relay math tested)*
- [ ] TEXT > 21 bytes reassembles at the hub. *(offline: split/join vectors)*

---

## 15. Changelog

### 1.0.0 (initial)
- Frame layout, CRC-8 (poly 0x07), addressing, 8 message types, flags
  (ACK_REQ, FORWARDED, HOPS), TLV + standard tag registry, TEXT
  fragmentation, session layer (SEQ wrap, ACK/NACK, retries, dedup),
  star/ring/isolated topologies, telemetry profile, canonical vectors,
  Python + Lua reference implementations, conformance suites.