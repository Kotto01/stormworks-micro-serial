"""
SCS-8 — Stormworks Composite Serial, 8-bit microcontroller link standard.
Reference implementation (Python). See docs/SCS8-SPEC.md (normative).

Conformance: every implementation MUST reproduce the algorithms in
tests/vectors.json exactly. All multi-byte integers are big-endian.
Float values are IEEE-754 binary32, round-to-nearest-even.
"""

import math
import struct

# ---------------------------------------------------------------- constants

SYNC = 0xAA
ADDR_UNASSIGNED = 0x00          # 0x00 reserved: unconfigured node
ADDR_BROADCAST = 0xFF
HUB_DEFAULT = 0x01              # recommended hub address
ADDR_MIN = 0x01
ADDR_MAX = 0xFE

TYPE_HELLO = 0x01
TYPE_HEARTBEAT = 0x02
TYPE_TELEMETRY = 0x03
TYPE_REQUEST = 0x04
TYPE_RESPONSE = 0x05
TYPE_ACK = 0x06
TYPE_NACK = 0x07
TYPE_TEXT = 0x08
TYPE_MAX = 0x08                 # highest defined type in v1.0

FLAG_ACK_REQ = 0x01             # receiver should ACK
FLAG_FORWARDED = 0x02           # frame was re-emitted by a ring relay
HOPS_SHIFT = 2
HOPS_MASK = 0x1E                # bits 2..4
MAX_HOPS = 7                    # bits 2..4 saturate at 7

HEADER_LEN = 7
MAX_PAYLOAD = 24                # LEN field is 0..24
MAX_FRAME = HEADER_LEN + MAX_PAYLOAD + 1   # = 32 (fits one composite)

CRC_POLY = 0x07                 # CRC-8: x^8 + x^2 + x + 1
CRC_INIT = 0x00
CRC_XOROUT = 0x00               # none; no input/output reflection

TEXT_HDR_LEN = 3                # msgid(1) + idx(1) + cnt(1)
TEXT_MAX_DATA = MAX_PAYLOAD - TEXT_HDR_LEN   # 21 bytes per fragment
TEXT_MAX_MSG = 255 * TEXT_MAX_DATA

# TLV tag registry (v1.0)
TAG_NODE_UPTIME = 0x01          # u32, ticks since boot
TAG_PROTOCOL_VERSION = 0x02     # u16, (major << 8) | minor
TAG_NODE_STATUS = 0x03          # u8, bit0 = busy, bits 1..7 reserved
# 0x10..0x1F -> u16 generic sensor value
# 0x20..0x2F -> f32 generic sensor value
# 0x30..0x3F -> s16 generic sensor value
# 0x40..0x4F -> ASCII string field

# Request codes (TYPE_REQUEST / TYPE_RESPONSE payloads)
REQ_PING = 0x01
REQ_GET_TELEMETRY = 0x02

# NACK reasons
NACK_REASON_UNSUPPORTED = 0x01
NACK_REASON_OVERFLOW = 0x02

# Roles (TYPE_HELLO payload byte 0)
ROLE_HUB = 0x01
ROLE_NODE = 0x02
ROLE_RELAY = 0x03

PROTOCOL_VERSION = (1, 0)       # major, minor of this spec


class ProtocolError(Exception):
    """Raised on any framing/encoding violation."""
    def __init__(self, reason, detail=None):
        super().__init__(f"{reason}: {detail}" if detail else reason)
        self.reason = reason
        self.detail = detail


# ---------------------------------------------------------------- CRC-8

def crc8(data: bytes) -> int:
    """CRC-8 over `data`: poly 0x07, init 0x00, MSB-first, no reflect, no xorout."""
    crc = CRC_INIT
    for b in data:
        crc ^= b
        for _ in range(8):
            if crc & 0x80:
                crc = ((crc << 1) ^ CRC_POLY) & 0xFF
            else:
                crc = (crc << 1) & 0xFF
    return crc


# ---------------------------------------------------------------- framing

def build_frame(dst: int, src: int, msg_type: int, seq: int,
                payload: bytes = b"", flags: int = 0) -> bytes:
    """Encode one SCS-8 frame (SYNC..CRC inclusive)."""
    if not (ADDR_MIN <= dst <= ADDR_BROADCAST):
        raise ProtocolError("dst", dst)
    if not (ADDR_MIN <= src <= ADDR_MAX):
        raise ProtocolError("src", src)
    if not (0 <= msg_type <= TYPE_MAX):
        raise ProtocolError("type", msg_type)
    if not (0 <= seq <= 0xFF):
        raise ProtocolError("seq", seq)
    if len(payload) > MAX_PAYLOAD:
        raise ProtocolError("payload_too_long", len(payload))
    if flags & ~0xFF:
        raise ProtocolError("flags", flags)
    header = bytes([SYNC, dst, src, msg_type, seq & 0xFF, len(payload), flags])
    body = header + payload
    return body + bytes([crc8(body)])


class Frame:
    """Parsed SCS-8 frame."""
    __slots__ = ("dst", "src", "type", "seq", "length", "flags",
                 "ack_req", "forwarded", "hops", "payload")

    def __init__(self, dst, src, msg_type, seq, length, flags, payload):
        self.dst = dst
        self.src = src
        self.type = msg_type
        self.seq = seq
        self.length = length
        self.flags = flags
        self.ack_req = bool(flags & FLAG_ACK_REQ)
        self.forwarded = bool(flags & FLAG_FORWARDED)
        self.hops = (flags & HOPS_MASK) >> HOPS_SHIFT
        self.payload = payload

    def to_dict(self):
        return {
            "dst": self.dst, "src": self.src, "type": self.type,
            "seq": self.seq, "length": self.length, "flags": self.flags,
            "ack_req": self.ack_req, "forwarded": self.forwarded,
            "hops": self.hops, "payload": self.payload.hex(),
        }

    def __repr__(self):
        return (f"Frame(dst=0x{self.dst:02X}, src=0x{self.src:02X}, "
                f"type=0x{self.type:02X}, seq=0x{self.seq:02X}, "
                f"len={self.length}, flags=0x{self.flags:02X}, "
                f"payload={self.payload.hex()})")


def parse_frame(data: bytes) -> Frame:
    """Decode one frame. Raises ProtocolError(reason) on any violation.

    Reasons: "truncated", "sync", "length", "crc".
    """
    if len(data) < HEADER_LEN + 1:
        raise ProtocolError("truncated", len(data))
    if data[0] != SYNC:
        raise ProtocolError("sync", f"0x{data[0]:02X}")
    length = data[5]
    if length > MAX_PAYLOAD:
        raise ProtocolError("length", length)
    if len(data) < HEADER_LEN + length + 1:
        raise ProtocolError("truncated", len(data))
    body = data[:HEADER_LEN + length]
    want = crc8(body)
    if data[HEADER_LEN + length] != want:
        raise ProtocolError("crc", f"got 0x{data[HEADER_LEN + length]:02X} want 0x{want:02X}")
    return Frame(data[1], data[2], data[3], data[4], length, data[6],
                 data[HEADER_LEN:HEADER_LEN + length])


# ---------------------------------------------------------------- numeric codecs

def encode_u8(v):  return bytes([v & 0xFF])
def decode_u8(b):  return b[0]

def encode_u16(v): return struct.pack(">H", v & 0xFFFF)
def decode_u16(b): return struct.unpack(">H", bytes(b))[0]

def encode_s16(v): return struct.pack(">h", v)
def decode_s16(b): return struct.unpack(">h", bytes(b))[0]

def encode_u32(v): return struct.pack(">I", v & 0xFFFFFFFF)
def decode_u32(b): return struct.unpack(">I", bytes(b))[0]

def encode_s32(v): return struct.pack(">i", v)
def decode_s32(b): return struct.unpack(">i", bytes(b))[0]

def encode_f32(v):
    try:
        return struct.pack(">f", v)
    except OverflowError:
        # Finite values beyond binary32 range encode as signed infinity,
        # matching the Lua reference implementation (spec section 6.3).
        return struct.pack(">f", math.inf if v > 0 else -math.inf)
def decode_f32(b): return struct.unpack(">f", bytes(b))[0]


# ---------------------------------------------------------------- TLV

def tlv_type_for_tag(tag: int):
    """Registry lookup: tag -> codec name, or None for unknown tags."""
    if tag == TAG_NODE_UPTIME:
        return "u32"
    if tag == TAG_PROTOCOL_VERSION:
        return "u16"
    if tag == TAG_NODE_STATUS:
        return "u8"
    if 0x10 <= tag <= 0x1F:
        return "u16"
    if 0x20 <= tag <= 0x2F:
        return "f32"
    if 0x30 <= tag <= 0x3F:
        return "s16"
    if 0x40 <= tag <= 0x4F:
        return "ascii"
    return None


_CODECS = {
    "u8": (encode_u8, decode_u8),
    "u16": (encode_u16, decode_u16),
    "s16": (encode_s16, decode_s16),
    "u32": (encode_u32, decode_u32),
    "s32": (encode_s32, decode_s32),
    "f32": (encode_f32, decode_f32),
}


def encode_tlv(tag: int, value, vtype: str) -> bytes:
    """Encode one TLV record: TAG(1) LEN(1) VALUE(LEN)."""
    if vtype == "ascii":
        val = value.encode("ascii") if isinstance(value, str) else bytes(value)
    else:
        enc = _CODECS[vtype][0]
        val = enc(value)
    if len(val) > 255:
        raise ProtocolError("tlv_too_long", len(val))
    return bytes([tag, len(val)]) + val


def decode_tlv(stream: bytes):
    """Decode a TLV stream. Returns list of (tag, value).

    Known tags decode via the registry; unknown tags yield raw bytes.
    Raises ProtocolError("tlv_truncated") on a malformed stream.
    """
    out = []
    i = 0
    n = len(stream)
    while i < n:
        if i + 2 > n:
            raise ProtocolError("tlv_truncated", i)
        tag = stream[i]
        ln = stream[i + 1]
        if i + 2 + ln > n:
            raise ProtocolError("tlv_truncated", i)
        val = stream[i + 2:i + 2 + ln]
        vtype = tlv_type_for_tag(tag)
        if vtype is None:
            out.append((tag, val))
        elif vtype == "ascii":
            out.append((tag, val.decode("ascii")))
        else:
            out.append((tag, _CODECS[vtype][1](val)))
        i += 2 + ln
    return out


# ---------------------------------------------------------------- text messages

def split_text(msgid: int, text: str):
    """Split `text` into TEXT payload fragments.

    Fragment payload layout: MSGID(1) IDX(1) CNT(1) DATA(<=21).
    Returns list of payload byte-strings.
    """
    data = text.encode("ascii")
    if len(data) > TEXT_MAX_MSG:
        raise ProtocolError("text_too_long", len(data))
    if not (0 <= msgid <= 0xFF):
        raise ProtocolError("msgid", msgid)
    chunks = [data[i:i + TEXT_MAX_DATA] for i in range(0, len(data), TEXT_MAX_DATA)]
    if not chunks:
        chunks = [b""]                      # empty message -> one empty fragment
    cnt = len(chunks)
    return [bytes([msgid, i, cnt]) + c for i, c in enumerate(chunks)]


def join_text(fragments):
    """Reassemble TEXT fragments (list of payload byte-strings).

    Returns (msgid, text). Raises ProtocolError("frag_mismatch") if the
    CNT fields disagree or indices are out of range.
    """
    if not fragments:
        raise ProtocolError("frag_mismatch", "no fragments")
    msgid = fragments[0][0]
    cnt = fragments[0][2]
    if cnt < 1:
        raise ProtocolError("frag_mismatch", cnt)
    parts = [None] * cnt
    for frag in fragments:
        if frag[0] != msgid:
            raise ProtocolError("frag_mismatch", "msgid")
        idx, total = frag[1], frag[2]
        if total != cnt:
            raise ProtocolError("frag_mismatch", "cnt")
        if idx >= cnt:
            raise ProtocolError("frag_mismatch", "idx")
        parts[idx] = frag[TEXT_HDR_LEN:]
    if any(p is None for p in parts):
        raise ProtocolError("frag_incomplete", "missing fragments")
    return msgid, b"".join(parts).decode("ascii")


# ---------------------------------------------------------------- session layer

class Session:
    """Reliability session: sequence numbering, ACK tracking, retry.

    Driven by the caller:
      - send(...)   -> build next outbound frame
      - feed(frame) -> handle one received frame; returns list of frames
                       to transmit now (auto-ACKs)
      - tick()      -> advance timers; returns list of frames to retransmit
    Callbacks: on_message(frame), on_ack(seq), on_nack(seq, reason),
               on_giveup(seq).
    """

    def __init__(self, address, hub=HUB_DEFAULT, ack_timeout=120, max_retries=3,
                 auto_ack=True, on_message=None, on_ack=None, on_nack=None,
                 on_giveup=None):
        if not (ADDR_MIN <= address <= ADDR_MAX):
            raise ProtocolError("address", address)
        self.address = address
        self.hub = hub
        self.ack_timeout = ack_timeout      # in ticks
        self.max_retries = max_retries
        self.auto_ack = auto_ack
        self.on_message = on_message
        self.on_ack = on_ack
        self.on_nack = on_nack
        self.on_giveup = on_giveup
        self._seq = 0                       # next sequence number
        self._pending = {}                  # seq -> {"frame", "retries", "due"}

    def _next_seq(self):
        seq = self._seq
        self._seq = (self._seq + 1) & 0xFF
        return seq

    def send(self, dst, msg_type, payload=b"", ack_req=False):
        seq = self._next_seq()
        flags = FLAG_ACK_REQ if ack_req else 0
        frame = build_frame(dst, self.address, msg_type, seq, payload, flags)
        if ack_req:
            self._pending[seq] = {"frame": frame, "retries": 0, "due": self.ack_timeout}
        return frame

    def feed(self, data):
        """Process one received frame string. Returns frames to send now."""
        frame = parse_frame(data)
        out = []
        if frame.type == TYPE_ACK:
            if len(frame.payload) != 1:
                raise ProtocolError("ack_payload", len(frame.payload))
            seq = frame.payload[0]
            if self._pending.pop(seq, None) is not None and self.on_ack:
                self.on_ack(seq)
            return out
        if frame.type == TYPE_NACK:
            if len(frame.payload) != 1:
                raise ProtocolError("nack_payload", len(frame.payload))
            seq = frame.payload[0]
            if self._pending.pop(seq, None) is not None and self.on_nack:
                self.on_nack(seq, frame.payload[0])
            return out
        # addressed to me?
        if frame.dst != self.address and frame.dst != ADDR_BROADCAST:
            return out
        if frame.ack_req and self.auto_ack and frame.src != self.address:
            out.append(build_frame(frame.src, self.address, TYPE_ACK,
                                   self._next_seq(), bytes([frame.seq])))
        if self.on_message:
            self.on_message(frame)
        return out

    def tick(self):
        """Advance all pending deadlines by one tick. Returns frames to resend."""
        out = []
        for seq in list(self._pending.keys()):
            p = self._pending[seq]
            p["due"] -= 1
            if p["due"] > 0:
                continue
            if p["retries"] < self.max_retries:
                p["retries"] += 1
                p["due"] = self.ack_timeout
                out.append(p["frame"])       # same SEQ => same frame
            else:
                del self._pending[seq]
                if self.on_giveup:
                    self.on_giveup(seq)
        return out


# ---------------------------------------------------------------- helpers

def frame_hex(dst, src, msg_type, seq, payload=b"", flags=0):
    """Convenience: build a frame and return its lowercase hex string."""
    return build_frame(dst, src, msg_type, seq, payload, flags).hex()