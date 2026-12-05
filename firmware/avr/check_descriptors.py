#!/usr/bin/env python3
"""Parse the HID report descriptors in Descriptors.c and check the report sizes they declare.

Usage: python3 check_descriptors.py [Descriptors.c]
A descriptor that does not parse, or whose reports are not the size the firmware sends, would
make the target ignore the device, so this is checked without needing hardware.
"""
import re
import sys
from pathlib import Path

path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).with_name("Descriptors.c")
source = re.sub(r"/\*.*?\*/", "", path.read_text(), flags=re.S)
MACROS = {"REPORT_ID_MOUSE_ABS": 1, "REPORT_ID_MOUSE_REL": 2, "REPORT_ID_CONSUMER": 3, "VENDOR_EPSIZE": 64}


def array(name):
    body = re.search(rf"PROGMEM {name}\[\] = \{{(.*?)\}};", source, re.S).group(1)
    return [MACROS[t] if t in MACROS else int(t, 16) for t in re.findall(r"[A-Za-z_][A-Za-z_0-9]*|0x[0-9A-Fa-f]+", body)]


def parse(data):
    """Return {(kind, report_id): bits} and check structure. kind is 'in' or 'out'."""
    sizes, depth, i = {}, 0, 0
    g = {"size": 0, "count": 0, "id": 0, "page": None}
    usages = 0
    while i < len(data):
        prefix = data[i]
        n = [0, 1, 2, 4][prefix & 3]
        tag, kind = prefix >> 4, (prefix >> 2) & 3
        assert i + n < len(data) + 0 or n == 0, "item runs past the end"
        value = int.from_bytes(bytes(data[i + 1:i + 1 + n]), "little")
        i += 1 + n
        if kind == 1:      # global
            if tag == 0: g["page"] = value
            elif tag == 7: g["size"] = value
            elif tag == 8: g["id"] = value
            elif tag == 9: g["count"] = value
        elif kind == 2:    # local
            usages += 1
        elif kind == 0:    # main
            if tag == 10: depth += 1
            elif tag == 12:
                depth -= 1
                assert depth >= 0, "unbalanced End Collection"
            elif tag in (8, 9):
                assert g["page"] is not None, "data item before any usage page"
                assert value & 1 or usages, "data item without a usage"     # constant padding needs none
                key = ("in" if tag == 8 else "out", g["id"])
                sizes[key] = sizes.get(key, 0) + g["size"] * g["count"]
            usages = 0
    assert depth == 0, "collection left open"
    assert i == len(data), "trailing bytes"
    return sizes


expected = {
    "KeyboardReport": {("in", 0): 64, ("out", 0): 8},                      # 8-byte boot report, 1 byte of LEDs
    "PointerReport": {("in", 1): 7 * 8, ("in", 2): 5 * 8, ("in", 3): 2 * 8},  # payloads of the serial protocol
    "VendorReport": {("in", 0): 64 * 8, ("out", 0): 64 * 8},
}
ok = True
for name, want in expected.items():
    try:
        got = parse(array(name))
    except AssertionError as e:
        print(f"FAIL {name}: {e}")
        ok = False
        continue
    if got == want:
        print(f"ok - {name}: " + ", ".join(f"{k[0]} id {k[1]} = {v // 8} bytes" for k, v in sorted(got.items())))
    else:
        print(f"FAIL {name}: declares {got}, firmware sends {want}")
        ok = False
    if any(bits % 8 for bits in got.values()):
        print(f"FAIL {name}: a report is not a whole number of bytes")
        ok = False
sys.exit(0 if ok else 1)
