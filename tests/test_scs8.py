#!/usr/bin/env python3
"""SCS-8 conformance tests for the Python reference implementation.

Run: python3 tests/test_scs8.py   (or `make test`)
"""
import json
import math
import os
import random
import struct
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(ROOT, "python"))

import scs8  # noqa: E402

VECTORS = json.load(open(os.path.join(HERE, "vectors.json")))


def hexs(b):
    return b.hex() if isinstance(b, bytes) else b


class TestCRC(unittest.TestCase):
    def test_vectors(self):
        for v in VECTORS["crc"]:
            data = bytes.fromhex(v["input"])
            self.assertEqual(scs8.crc8(data), v["crc"], f"crc of {v['input']!r}")

    def test_independent_table_implementation(self):
        # A second, structurally different CRC-8 implementation must agree.
        table = []
        for i in range(256):
            c = i
            for _ in range(8):
                c = ((c << 1) ^ 0x07) & 0xFF if c & 0x80 else (c << 1) & 0xFF
            table.append(c)

        def crc8_table(data):
            crc = 0
            for b in data:
                crc = table[crc ^ b]
            return crc

        rng = random.Random(8)
        for _ in range(200):
            data = bytes(rng.randrange(256) for _ in range(rng.randrange(0, 40)))
            self.assertEqual(scs8.crc8(data), crc8_table(data))


class TestFrames(unittest.TestCase):
    def test_build_vectors(self):
        for v in VECTORS["frames"]:
            b = v["build"]
            data = scs8.build_frame(b["dst"], b["src"], b["type"], b["seq"],
                                    bytes.fromhex(b["payload"]), b["flags"])
            self.assertEqual(hexs(data), v["hex"], f"frame {v['name']}")

    def test_parse_vectors(self):
        for v in VECTORS["frames"]:
            f = scs8.parse_frame(bytes.fromhex(v["hex"]))
            exp = v["parse"]
            self.assertEqual(f.to_dict(), exp, f"parse {v['name']}")

    def test_roundtrip_property(self):
        rng = random.Random(42)
        for _ in range(300):
            dst = rng.choice([1, 2, 3, 0xFE, 0xFF])
            src = rng.randrange(1, 0xFF)
            t = rng.randrange(0, scs8.TYPE_MAX + 1)
            seq = rng.randrange(256)
            n = rng.randrange(0, scs8.MAX_PAYLOAD + 1)
            payload = bytes(rng.randrange(256) for _ in range(n))
            flags = rng.randrange(256)
            f = scs8.parse_frame(scs8.build_frame(dst, src, t, seq, payload, flags))
            self.assertEqual((f.dst, f.src, f.type, f.seq, f.length, f.flags),
                             (dst, src, t, seq, n, flags))
            self.assertEqual(f.payload, payload)
            self.assertLessEqual(len(scs8.build_frame(dst, src, t, seq, payload, flags)),
                                 scs8.MAX_FRAME)

    def test_error_vectors(self):
        for v in VECTORS["errors"]:
            with self.assertRaises(scs8.ProtocolError) as cm:
                scs8.parse_frame(bytes.fromhex(v["hex"]))
            self.assertEqual(cm.exception.reason, v["reason"], v["name"])


class TestNumeric(unittest.TestCase):
    def test_vectors(self):
        for v in VECTORS["numeric"]:
            codec, val = v["codec"], v["value"]
            if isinstance(val, str):          # "inf" / "-inf"
                val = math.inf if val == "inf" else -math.inf
            enc, dec = scs8._CODECS[codec]
            self.assertEqual(hexs(enc(val)), v["hex"], f"{codec} {val}")
            back = dec(bytes.fromhex(v["hex"]))
            if codec == "f32":
                self.assertEqual(struct.pack(">f", back).hex(), v["hex"], f"f32 {val}")
            else:
                self.assertEqual(back, val, f"{codec} {val}")

    def test_f32_matches_struct_on_random(self):
        rng = random.Random(7)
        for _ in range(200):
            x = rng.uniform(-1e6, 1e6)
            self.assertEqual(scs8.encode_f32(x), struct.pack(">f", x))


class TestTLV(unittest.TestCase):
    def test_encode_vectors(self):
        for v in VECTORS["tlv_encode"]:
            self.assertEqual(hexs(scs8.encode_tlv(v["tag"], v["value"], v["vtype"])),
                             v["payload"])

    def test_decode_vectors(self):
        for v in VECTORS["tlv_decode"]:
            out = scs8.decode_tlv(bytes.fromhex(v["stream"]))
            self.assertEqual(len(out), len(v["decoded"]))
            for (tag, val), exp in zip(out, v["decoded"]):
                self.assertEqual(tag, exp["tag"])
                if "value_hex" in exp:
                    self.assertEqual(val.hex(), exp["value_hex"])
                else:
                    self.assertEqual(val, exp["value"])

    def test_tlv_truncated(self):
        with self.assertRaises(scs8.ProtocolError) as cm:
            scs8.decode_tlv(bytes([0x10, 5, 0x01]))
        self.assertEqual(cm.exception.reason, "tlv_truncated")


class TestText(unittest.TestCase):
    def test_split_vectors(self):
        for v in VECTORS["text_split"]:
            frags = scs8.split_text(v["msgid"], v["text"])
            self.assertEqual([hexs(f) for f in frags], v["fragments"], v["name"])

    def test_join_vector(self):
        v = VECTORS["text_join"]
        frags = [bytes.fromhex(f) for f in v["fragments"]]
        msgid, text = scs8.join_text(frags)
        self.assertEqual(msgid, v["msgid"])
        self.assertEqual(text, v["text"])

    def test_split_join_property(self):
        rng = random.Random(99)
        alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .!?"
        for _ in range(100):
            n = rng.randrange(0, 600)
            text = "".join(rng.choice(alphabet) for _ in range(n))
            msgid = rng.randrange(256)
            frags = scs8.split_text(msgid, text)
            self.assertEqual(scs8.join_text(frags), (msgid, text))

    def test_too_long(self):
        with self.assertRaises(scs8.ProtocolError):
            scs8.split_text(1, "x" * (scs8.TEXT_MAX_MSG + 1))


class TestSession(unittest.TestCase):
    def _mk(self, **kw):
        events = {"message": [], "ack": [], "nack": [], "giveup": []}
        s = scs8.Session(
            address=kw.pop("address", 0x02),
            on_message=lambda f: events["message"].append(f),
            on_ack=lambda q: events["ack"].append(q),
            on_nack=lambda q, r: events["nack"].append((q, r)),
            on_giveup=lambda q: events["giveup"].append(q),
            **kw)
        return s, events

    def test_ack_resolves_pending(self):
        s, ev = self._mk()
        f = s.send(0x01, scs8.TYPE_TELEMETRY, b"\x10\x02\x04\xd2", ack_req=True)
        parsed = scs8.parse_frame(f)
        self.assertTrue(parsed.ack_req)
        ack = scs8.build_frame(0x02, 0x01, scs8.TYPE_ACK, 0x77, bytes([parsed.seq]))
        s.feed(ack)
        self.assertEqual(ev["ack"], [parsed.seq])
        # no retransmissions afterwards
        for _ in range(500):
            s.tick()
        self.assertEqual(ev["giveup"], [])

    def test_retry_then_giveup(self):
        s, ev = self._mk(ack_timeout=5, max_retries=2)
        f = s.send(0x01, scs8.TYPE_TEXT, bytes([1, 0, 1]) + b"hi", ack_req=True)
        seq = scs8.parse_frame(f).seq
        resends = []
        for _ in range(50):
            resends.extend(s.tick())
        self.assertEqual(len(resends), 2)
        for r in resends:
            self.assertEqual(r, f)          # same SEQ => identical frame
        self.assertEqual(ev["giveup"], [seq])

    def test_auto_ack_of_inbound(self):
        s, ev = self._mk()
        inbound = scs8.build_frame(0x02, 0x03, scs8.TYPE_TELEMETRY, 0x09,
                                   b"\x10\x02\x00\x01", scs8.FLAG_ACK_REQ)
        out = s.feed(inbound)
        self.assertEqual(len(out), 1)
        ack = scs8.parse_frame(out[0])
        self.assertEqual(ack.type, scs8.TYPE_ACK)
        self.assertEqual(ack.dst, 0x03)
        self.assertEqual(ack.src, 0x02)
        self.assertEqual(ack.payload, bytes([0x09]))

    def test_broadcast_delivered_unicast_ignored(self):
        s, ev = self._mk()
        bcast = scs8.build_frame(0xFF, 0x05, scs8.TYPE_HEARTBEAT, 0x01)
        s.feed(bcast)
        self.assertEqual(len(ev["message"]), 1)
        other = scs8.build_frame(0x07, 0x05, scs8.TYPE_HEARTBEAT, 0x02)
        s.feed(other)
        self.assertEqual(len(ev["message"]), 1)

    def test_sequence_wraps(self):
        s, _ = self._mk()
        seqs = set()
        for _ in range(600):
            seqs.add(scs8.parse_frame(s.send(0x01, scs8.TYPE_HEARTBEAT)).seq)
        self.assertEqual(len(seqs), 256)


if __name__ == "__main__":
    unittest.main(verbosity=2)