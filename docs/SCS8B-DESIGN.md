# SCS-8B — Optimized Channel-Budget Composite Transport

**Status: DESIGN PROPOSAL / THEORY.** Non-normative. Not yet implemented, not
yet in-game validated. This document complements the normative
[`SCS8-SPEC.md`](./SCS8-SPEC.md) (v1.0.0); it does not supersede it. The name
"SCS-8B" is provisional.

---

## 1. Goal

Re-allocate the composite channel budget so the SCS-8 transport occupies as
few channels as possible, leaving the majority free for application I/O, while
keeping frame-level conformance (codec, CRC, session layer, canonical vectors)
unchanged.

Target allocation chosen for this proposal:

- **Data plane:** 8 numeric channels (multi-tick byte-parallel bus).
- **Control plane:** 4 boolean channels (low-latency signaling, off the data
  bus).
- **Everything else:** left for user input/output.

---

## 2. Constraints (from SCS-8 v1.0.0, spec section 2)

| Property | Value |
|---|---|
| Numeric channels per direction | 32 (1-based), each carries 8 bits |
| Boolean channels per direction | 32 (1-based), each carries 1 bit |
| Tick rate | 60 ticks/second |
| Max frame | 32 bytes = 256 bits (header 7 + payload 24 + CRC-8 1) |
| Standard telemetry frame | 25 bytes = 200 bits (see §6) |

Per-direction per-tick capacity: 32×8 + 32×1 = **288 bits**. A max frame is
256 bits, so a single-tick full frame has a hard floor of 256/8 = **32 numeric
channels** — v1.0.0 already sits exactly on that floor. Any leftover-channel
design must therefore trade latency for channels (spread the frame over
multiple ticks).

---

## 3. Design overview

### 3.1 Data plane — 8 numeric channels

- Numeric output channels **1..8** carry this MC's frame bytes; numeric input
  channels **1..8** carry the peer's frame bytes.
- Byte-parallel, time-multiplexed: 8 bytes (one per channel) are placed on the
  bus each tick. A 25-byte frame therefore takes `ceil(25/8) = 4` ticks; a
  32-byte frame also takes 4 ticks.
- The frame format is **unchanged** — the same `SYNC/DST/SRC/TYPE/SEQ/LEN/
  FLAGS/PAYLOAD/CRC-8` bytes, big-endian, same CRC-8 (poly 0x07). Only the
  channel mapping and the tick spread change. `LEN` (header byte 5) tells the
  receiver the total frame length in-band, so no separate length signal is
  needed.

### 3.2 Control plane — 4 boolean channels

Boolean channels are **not** used for payload bits (see §7). They carry a
small, high-value signaling set. Each MC drives boolean output **1..4** with
its own control signals and reads boolean input **1..4** for the peer's. The
same four roles apply in each direction:

| Bool | Name | Direction / context | Purpose |
|---|---|---|---|
| 1 | `STROBE` | sender → peer | Marks the start of a transmitted frame so the peer begins latching the multi-tick bus. Generalizes the v1.0.0 STROBE. |
| 2 | `ACK_FAST` | receiver → peer | Asserted ~1 tick after CRC passes on the peer's frame. Fast out-of-band acknowledgement. |
| 3 | `NACK_FAST` | receiver → peer | Asserted on CRC failure. Fast loss signal. |
| 4 | `BUSY` | receiver → peer | Asserted while the receiver is mid-frame or at capacity; tells the peer not to send (source-side flow control). |

`STROBE` is a sender-context signal; `ACK_FAST`/`NACK_FAST`/`BUSY` are
receiver-context signals. They occupy distinct channels, so a full-duplex MC
can assert its own STROBE while acknowledging the peer without conflict.
`ACK_FAST` and `NACK_FAST` never need to be asserted simultaneously and MAY be
merged onto one channel (freeing one boolean) if a deployment prefers.

### 3.3 User I/O — the remainder

- Numeric output 9..32 and input 9..32: free for application use.
- Boolean output 5..32 and input 5..32: free for application use.

---

## 4. Channel budget

Per microcontroller (composite is bidirectional; each MC uses its output
channels to transmit and input channels to receive):

| Side | Total | SCS-8B transport | Free for user |
|---|---|---|---|
| Numeric out | 32 | 8 (data plane) | 24 |
| Numeric in | 32 | 8 (data plane) | 24 |
| Boolean out | 32 | 4 (control plane) | 28 |
| Boolean in | 32 | 4 (control plane) | 28 |

Compared with v1.0.0 (32 numeric consumed, ~2 boolean consumed, 0 numeric
leftover), SCS-8B frees **24 numeric + 28 boolean channels per direction**.

An optional **parallel discrete sideband** (e.g. an 8-boolean status word
updated every tick for live alarm/mode signals that the 1-second serial
telemetry cannot deliver with low latency) can be carved from the boolean
leftover, reducing free boolean channels to ~20. This is a deployment choice,
not part of the base design.

---

## 5. Timing and latency

With an 8-numeric data bus (8 bytes/tick = 480 B/s):

| Quantity | v1.0.0 (32-numeric, 1 tick) | SCS-8B (8-numeric, multi-tick) |
|---|---|---|
| Throughput | 1920 B/s | 480 B/s |
| 25-byte frame transfer | 1 tick (0.017 s) | 4 ticks (0.067 s) |
| ACK path | serial frame, ~10 tick round trip, contends for data bus | `ACK_FAST`, ~5 tick round trip, data bus stays free |
| Default `ack_timeout` | 120 ticks | may drop to ~18 ticks |

The fast ACK is the headline win: acknowledgement moves off the data bus, so
it neither delays the next frame nor blocks the bus, and the sender learns
success/failure in ~1 tick instead of waiting for a full serial round trip.
That permits a much tighter `ack_timeout`, giving faster loss recovery without
wasting retransmit bandwidth.

---

## 6. Why 25 bytes (the telemetry anchor)

The standard telemetry payload built by `examples/node.lua` is:

```
TAG_NODE_UPTIME (u32)        = tag(1) + len(1) + 4 = 6 bytes
TAG_PROTOCOL_VERSION (u16)   = tag(1) + len(1) + 2 = 4 bytes
TAG_NODE_STATUS (u8)         = tag(1) + len(1) + 1 = 3 bytes
tag 0x10 sensor (u16)        = tag(1) + len(1) + 2 = 4 bytes
                             ------------------------------
payload                                   = 17 bytes
frame = header(7) + payload(17) + CRC(1)  = 25 bytes = 200 bits
```

So the common case is a 25-byte frame, not the 32-byte maximum. `ceil(25/8) =
4` ticks. (Even v1.0.0, which pads to 32 channels, only *needs* 25 — the
padding is what consumes the spare 7. SCS-8B bounds the bus by the frame
length instead of padding to 32.)

---

## 7. Why not the alternatives

- **Booleans as extra data bits.** Adding boolean channels to the 8-numeric
  data bus widens it only marginally: +8 bool (72 bits/tick) or +16 bool
  (80 bits/tick) still takes 4 ticks for a 32-byte frame; even +32 bool
  (96 bits/tick) only reaches 3 ticks. Spending up to 32 booleans to save ~1
  tick is channel-hungry. Numbers are 8× denser, so payload belongs on the
  number bus.
- **All-boolean data plane.** 32 booleans = 32 bits/tick = 4 B/tick; a 256-bit
  frame takes 8 ticks and consumes all 32 booleans, leaving 0 boolean leftover
  but all 32 numeric. It is 8× channel-inefficient for the same job and only
  makes sense if a deployment specifically wants every leftover channel to be
  numeric.
- **Single-tick full frame.** Floor of 32 numeric channels (256 bits / 8). No
  numeric leftover is possible without shrinking the frame or going
  multi-tick.

---

## 8. Reliability and session interaction

Unchanged from v1.0.0, with one improvement:

- **CRC-8** still covers every byte SYNC..payload-end; a byte lost mid-transfer
  fails CRC and the session layer's ACK-timeout retransmission resends the
  identical frame (same SEQ). Dedup by `(SRC, SEQ)` is unchanged.
- **Fast ACK/NACK** replaces the serial `TYPE_ACK`/`TYPE_NACK` frames as the
  *transport* for the acknowledgement signal. The session layer's
  `on_ack`/`on_nack` logic (resolve pending SEQ, first match wins) is
  unchanged; only how the ACK reaches the sender changes. If explicit SEQ
  resolution is required, `ACK_FAST` can be replaced by an 8-boolean sideband
  carrying the ACKed SEQ in one tick (still off the data bus).
- **BUSY** flow control prevents the sender from firing into a busy peer,
  reducing source-side frame loss.

---

## 9. Implementation sketch

No frame-format change; the work is confined to the transport layer.

1. **Spec fork.** A new normative section (or an SCS-8B profile annex)
   replacing section 2's channel mapping: numbers 1..8 = frame bytes (multi-
   tick), booleans 1..4 = control plane. Section 2's "exactly 1 frame per tick
   per direction" becomes "1 frame per `ceil(len/8)` ticks per direction" for
   this profile.
2. **`lua/sw_binding.lua` (or a new `sw_binding_8b.lua`).** Replace the
   read-one-32-number-channel / write-32-number-channel transport with:
   - a TX state machine that queues frames and serializes them 8 bytes/tick,
     asserting `STROBE` at frame start;
   - an RX state machine that latches 8 bytes/tick, uses in-band `LEN` to know
     the frame extent, verifies CRC, and feeds the assembled frame to
     `session.feed`;
   - control-plane read/write for `ACK_FAST`/`NACK_FAST`/`BUSY`.
3. **Session layer (`scs8.lua` / `scs8.py`):** unchanged.
4. **Tests.** Keep `tests/vectors.json` and the codec suites (they pin the
   frame layer). Add a fake-wire binding suite mirroring
   `tests/test_binding.lua` for the multi-tick bus and the fast-ACK path.
5. **Bundles.** `tools/make_bundle.py` is unchanged (it inlines the libs); a
   SCS-8B example would bind the new transport.

---

## 10. Conformance impact

- Frame codec, CRC-8, TLV, TEXT split/join, session (SEQ/ACK/retry/dedup),
  addressing, and all canonical vectors remain valid — SCS-8B changes only the
  transport mapping, which sits below `build_frame`/`parse_frame`.
- A conformance claim for SCS-8B = SCS-8 v1.0.0 codec conformance **plus** the
  new multi-tick transport tests. Versioning: this is a MINOR-style additive
  transport profile (old receivers on the numeric bus can still be supported by
  deployments that keep both), though a pure-SCS-8B link is not wire-compatible
  with a pure-v1.0.0 link.

---

## 11. Open questions and in-game validation

This proposal is offline-derived; the following must be confirmed in-game
before trusting it (extends the v1.0.0 section 14 checklist):

- [ ] **Tick-ordering skew.** The two MCs tick at 60 Hz but may not be
      phase-aligned; a receiver that ticks before the sender writes can read a
      stale byte. Base design assumes a 1-tick hold per byte group (4-tick
      frame). If skew proves problematic, hold each group 2 ticks (8-tick
      frame) and rely on `STROBE` edge-latching for robustness. Decide by
      measurement.
- [ ] **STROBE reliability.** Confirm a 1-tick boolean assertion is observed
      by the peer exactly once (no missed/double edges) over a real link.
- [ ] **Fast ACK latency.** Measure the actual receiver→peer assertion delay;
      confirm ~1 tick and that it does not race the peer's CRC completion.
- [ ] **BUSY behavior.** Confirm flow control prevents source-side loss under
      back-to-back frames.
- [ ] **Ring relay latency.** A 4-tick frame costs 4 ticks/hop; a 5-node ring
      worst case is ~16–20 ticks to the hub. Confirm the tightened
      `ack_timeout` (~18 ticks) still covers the worst ring path, or tune per
      deployment.
- [ ] **Channel mapping.** Confirm numbers 1..8 and booleans 1..4 map as
      expected on a physical composite link (the v1.0.0 checklist already flags
      mapping as an assumption).

---

## 12. Provenance

Derived from a design discussion on 2026-12-20 exploring boolean-only and
mixed numeric/boolean transports for SCS-8. All throughput/latency figures in
this document were computed offline (Python) from the v1.0.0 constants; none
are in-game measured. Treat as a starting point for implementation and
validation, not a settled standard.