#!/usr/bin/env python3
"""Generate tests/vectors.json — the canonical SCS-8 conformance vectors.

Every conforming implementation (Lua reference, any future port) MUST
reproduce these values exactly. Regenerate only when the spec version
changes: `make vectors`.
"""
import json
import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "python"))

import scs8  # noqa: E402


def tlv(tag, vtype, value):
    return scs8.encode_tlv(tag, value, vtype)


def main():
    vectors = {
        "spec": "SCS-8",
        "version": "1.0.0",
        "generator": "python/scs8.py",
        "note": "All multi-byte integers big-endian; floats IEEE-754 binary32. "
                "CRC-8: poly 0x07, init 0x00, MSB-first, no reflect, no xorout.",
    }

    # ---- CRC-8 vectors -------------------------------------------------
    crc_inputs = [
        "",
        "A",
        "Stormworks",
        "\x00" * 32,
        "\xAA\x01\x02\x03\x04\x05\x06",          # heartbeat frame sans CRC
        "\x01\x02\x03\x04\x05",
    ]
    vectors["crc"] = [{"input": s.encode("latin-1").hex(), "crc": scs8.crc8(s.encode("latin-1"))}
                      for s in crc_inputs]

    # ---- frame vectors (build inputs + expected hex + expected parse) --
    frame_cases = [
        ("heartbeat", dict(dst=0x01, src=0x02, msg_type=0x02, seq=0x00,
                           payload=b"", flags=0x00)),
        ("hello_broadcast", dict(dst=0xFF, src=0x02, msg_type=0x01, seq=0x01,
                                 payload=bytes([0x02, 0x00, 0x01]), flags=0x00)),
        ("telemetry_tlv", dict(
            dst=0x01, src=0x02, msg_type=0x03, seq=0x2A,
            payload=tlv(0x10, "u16", 1234) + tlv(0x20, "f32", 21.5) + tlv(0x01, "u32", 3600),
            flags=0x00)),
        ("telemetry_ackreq", dict(
            dst=0x01, src=0x03, msg_type=0x03, seq=0x01,
            payload=tlv(0x03, "u8", 0x01), flags=0x01)),
        ("text_fragment", dict(
            dst=0x01, src=0x03, msg_type=0x08, seq=0x05,
            payload=bytes([0x07, 0x00, 0x01]) + b"HELLO HUB", flags=0x00)),
        ("ring_forwarded", dict(
            dst=0x01, src=0x02, msg_type=0x03, seq=0x10,
            payload=tlv(0x01, "u32", 60),
            flags=scs8.FLAG_FORWARDED | (2 << scs8.HOPS_SHIFT))),
        ("max_payload", dict(
            dst=0x01, src=0x02, msg_type=0x08, seq=0xFF,
            payload=bytes(range(0x10, 0x10 + 24)), flags=0x00)),
        ("ack", dict(dst=0x02, src=0x01, msg_type=0x06, seq=0x02,
                     payload=bytes([0x2A]), flags=0x00)),
        ("request_ping", dict(dst=0x01, src=0x02, msg_type=0x04, seq=0x07,
                              payload=bytes([0x01]), flags=0x01)),
        ("response", dict(dst=0x02, src=0x01, msg_type=0x05, seq=0x08,
                          payload=tlv(0x01, "u32", 120), flags=0x00)),
    ]
    frames = []
    for name, kw in frame_cases:
        data = scs8.build_frame(kw["dst"], kw["src"], kw["msg_type"],
                                kw["seq"], kw["payload"], kw["flags"])
        f = scs8.parse_frame(data)
        frames.append({
            "name": name,
            "build": {"dst": kw["dst"], "src": kw["src"], "type": kw["msg_type"],
                      "seq": kw["seq"], "payload": kw["payload"].hex(),
                      "flags": kw["flags"]},
            "hex": data.hex(),
            "parse": f.to_dict(),
        })
    vectors["frames"] = frames

    # ---- numeric codecs -------------------------------------------------
    numeric = []
    for codec, values in [
        ("u8", [0, 1, 127, 128, 255]),
        ("u16", [0, 1, 255, 256, 1234, 65535]),
        ("s16", [-32768, -1, 0, 1, 32767]),
        ("u32", [0, 1, 3600, 4294967295]),
        ("s32", [-2147483648, -1, 0, 1, 2147483647]),
    ]:
        for v in values:
            numeric.append({"codec": codec, "value": v,
                            "hex": scs8._CODECS[codec][0](v).hex()})
    for v in [0.0, 1.0, -1.0, 0.5, -2.5, 100.25, 1e38,
              1.401298464324817e-45,        # smallest denormal -> 0x00000001
              7.006492321624085e-46,        # 2^-150 -> rounds to 0x00000000
              math.inf, -math.inf]:
        label = v if math.isfinite(v) else ("inf" if v > 0 else "-inf")
        numeric.append({"codec": "f32", "value": label,
                        "hex": scs8.encode_f32(v).hex()})
    vectors["numeric"] = numeric

    # ---- TLV -------------------------------------------------------------
    vectors["tlv_encode"] = [
        {"tag": 0x10, "vtype": "u16", "value": 1234, "payload": tlv(0x10, "u16", 1234).hex()},
        {"tag": 0x01, "vtype": "u32", "value": 3600, "payload": tlv(0x01, "u32", 3600).hex()},
        {"tag": 0x20, "vtype": "f32", "value": 21.5, "payload": tlv(0x20, "f32", 21.5).hex()},
        {"tag": 0x40, "vtype": "ascii", "value": "FUEL", "payload": tlv(0x40, "ascii", "FUEL").hex()},
        {"tag": 0x03, "vtype": "u8", "value": 1, "payload": tlv(0x03, "u8", 1).hex()},
    ]
    vectors["tlv_decode"] = [
        {"stream": tlv(0x10, "u16", 1234).hex(),
         "decoded": [{"tag": 0x10, "value": 1234}]},
        {"stream": (tlv(0x01, "u32", 3600) + tlv(0x20, "f32", -4.75)).hex(),
         "decoded": [{"tag": 0x01, "value": 3600}, {"tag": 0x20, "value": -4.75}]},
        {"stream": tlv(0x40, "ascii", "OK").hex(),
         "decoded": [{"tag": 0x40, "value": "OK"}]},
        {"stream": tlv(0x99, "u16", 7).hex(),   # unknown tag -> raw bytes
         "decoded": [{"tag": 0x99, "value_hex": "0007"}]},
    ]

    # ---- TEXT fragmentation ---------------------------------------------
    text_cases = [
        ("short", 0x07, "HELLO HUB"),
        ("empty", 0x00, ""),
        ("exact21", 0x01, "A" * 21),
        ("multi22", 0x02, "B" * 22),
        ("multi45", 0x03, "The quick brown fox jumps over the lazy dog!"),
    ]
    vectors["text_split"] = []
    for name, msgid, text in text_cases:
        frags = scs8.split_text(msgid, text)
        vectors["text_split"].append({
            "name": name, "msgid": msgid, "text": text,
            "fragments": [f.hex() for f in frags],
        })
    # join vector: reassemble the multi45 fragments
    frags = scs8.split_text(0x03, "The quick brown fox jumps over the lazy dog!")
    vectors["text_join"] = {
        "fragments": [f.hex() for f in frags],
        "msgid": 0x03,
        "text": "The quick brown fox jumps over the lazy dog!",
    }

    # ---- error cases ------------------------------------------------------
    good = scs8.build_frame(0x01, 0x02, 0x03, 0x2A, tlv(0x10, "u16", 1234), 0)
    bad_sync = bytes([0xAB]) + good[1:]
    bad_crc = good[:-1] + bytes([(good[-1] ^ 0x01)])
    len25_body = bytes([0xAA, 0x01, 0x02, 0x03, 0x00, 25, 0x00]) + bytes(25)
    len25 = len25_body + bytes([scs8.crc8(len25_body)])
    truncated = good[:-2]
    vectors["errors"] = [
        {"name": "bad_sync", "hex": bad_sync.hex(), "reason": "sync"},
        {"name": "bad_crc", "hex": bad_crc.hex(), "reason": "crc"},
        {"name": "len_overflow", "hex": len25.hex(), "reason": "length"},
        {"name": "truncated", "hex": truncated.hex(), "reason": "truncated"},
    ]

    out = os.path.join(ROOT, "tests", "vectors.json")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w") as fh:
        json.dump(vectors, fh, indent=1, sort_keys=False)
        fh.write("\n")
    print(f"wrote {out} ({os.path.getsize(out)} bytes)")


if __name__ == "__main__":
    main()