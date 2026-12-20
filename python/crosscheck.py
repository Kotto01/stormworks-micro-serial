#!/usr/bin/env python3
"""SCS-8 cross-language conformance check.

Runs the Lua reference implementation under one or more Lua engines and
compares every computed result against tests/vectors.json byte-for-byte.
This is what makes the standard "easily reproducible": one canonical vector
set, any conforming implementation must match it exactly.

Usage:
    python3 python/crosscheck.py            # lua 5.5 + luajit if available
    python3 python/crosscheck.py lua        # one engine only
"""

import json
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VECTORS = os.path.join(ROOT, "tests", "vectors.json")
RUNNER = os.path.join(ROOT, "tests", "test_scs8.lua")
ENGINES = {"lua": "lua", "luajit": "luajit"}


def load_vectors():
    with open(VECTORS) as f:
        return json.load(f)


def run_engine(engine, results_path):
    cmd = [ENGINES[engine], RUNNER, "--emit", results_path]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(proc.stdout)
        print(proc.stderr, file=sys.stderr)
        return None
    with open(results_path) as f:
        return json.load(f)


def compare(engine, vectors, results):
    """Return (checked, mismatches)."""
    checked = 0
    bad = []

    def eq(name, got, want):
        nonlocal checked
        checked += 1
        if got != want:
            bad.append(f"{engine}/{name}: got {got!r} want {want!r}")

    # CRC
    for i, v in enumerate(vectors["crc"], start=1):
        eq(f"crc[{i}]", results["crc"][i - 1]["crc"], v["crc"])

    # Frames (build hex + parse handled inside the runner; compare hex here)
    for i, v in enumerate(vectors["frames"], start=1):
        eq(f"frame/{v['name']}", results["frames"][i - 1]["hex"], v["hex"])

    # Numeric codecs
    for i, v in enumerate(vectors["numeric"], start=1):
        eq(f"numeric/{v['codec']}/{v['value']}",
           results["numeric"][i - 1]["hex"], v["hex"])

    # TLV encode
    for i, v in enumerate(vectors["tlv_encode"], start=1):
        eq(f"tlv_enc[{i}]", results["tlv_encode"][i - 1]["payload"], v["payload"])

    # Text split
    for i, v in enumerate(vectors["text_split"], start=1):
        eq(f"text_split/{v['name']}",
           results["text_split"][i - 1]["fragments"], v["fragments"])

    # Errors (reason strings)
    for i, v in enumerate(vectors["errors"], start=1):
        eq(f"error/{v['name']}", results["errors"][i - 1]["reason"], v["reason"])

    return checked, bad


def main(argv):
    engines = argv[1:] or list(ENGINES)
    unknown = [e for e in engines if e not in ENGINES]
    if unknown:
        print(f"unknown engine(s): {', '.join(unknown)}", file=sys.stderr)
        return 2

    vectors = load_vectors()
    total_bad = []
    total_checked = 0

    for engine in engines:
        if shutil.which(ENGINES[engine]) is None:
            print(f"{engine}: not installed, skipping")
            continue
        results_path = os.path.join(ROOT, "tests", f"results_{engine}.json")
        results = run_engine(engine, results_path)
        if results is None:
            print(f"{engine:7s} FAILED (runner error)")
            total_bad.append(f"{engine}: runner failed")
            continue
        checked, bad = compare(engine, vectors, results)
        total_checked += checked
        total_bad.extend(bad)
        status = "OK" if not bad else f"{len(bad)} MISMATCH"
        print(f"{engine:7s} {checked} vectors compared: {status}")

    if total_bad:
        print("\nmismatches:")
        for b in total_bad:
            print("  - " + b)
        return 1
    print(f"\ncrosscheck OK: {total_checked} vector comparisons across {len(engines)} engine(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))