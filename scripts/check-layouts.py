#!/usr/bin/env python3
"""Cross-check Matrix's built-in keyboard layouts against the X keyboard configuration database.

Usage: check-layouts.py <layouts.json from `matrix-vectors --layouts`> <directory with xkb symbols files>

For every character a Matrix layout types with a single key press, the key and modifiers must be
one of the places the xkb layout has that character. xkb is the Linux definition; Windows agrees
with it for the plain and shifted levels and for the common AltGr characters, which is what the
built-in tables cover. Differences are listed for a person to judge.
"""
import json
import re
import sys

layouts = json.load(open(sys.argv[1]))
xkb_dir = sys.argv[2]

ROWS = {
    "AE": [0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x2D, 0x2E],
    "AD": [0x14, 0x1A, 0x08, 0x15, 0x17, 0x1C, 0x18, 0x0C, 0x12, 0x13, 0x2F, 0x30],
    "AC": [0x04, 0x16, 0x07, 0x09, 0x0A, 0x0B, 0x0D, 0x0E, 0x0F, 0x33, 0x34],
    "AB": [0x1D, 0x1B, 0x06, 0x19, 0x05, 0x11, 0x10, 0x36, 0x37, 0x38],
}
SPECIAL = {"TLDE": 0x35, "BKSL": 0x31, "LSGT": 0x64, "SPCE": 0x2C, "AC12": 0x31}


def usage(key):
    if key in SPECIAL:
        return SPECIAL[key]
    m = re.fullmatch(r"(A[BCDE])(\d\d)", key)
    if m and 1 <= int(m.group(2)) <= len(ROWS[m.group(1)]):
        return ROWS[m.group(1)][int(m.group(2)) - 1]
    return None


NAMES = {
    "exclam": "!", "at": "@", "numbersign": "#", "dollar": "$", "percent": "%", "asciicircum": "^", "ampersand": "&",
    "asterisk": "*", "parenleft": "(", "parenright": ")", "minus": "-", "underscore": "_", "equal": "=", "plus": "+",
    "bracketleft": "[", "bracketright": "]", "braceleft": "{", "braceright": "}", "backslash": "\\", "bar": "|",
    "semicolon": ";", "colon": ":", "apostrophe": "'", "quotedbl": '"', "grave": "`", "asciitilde": "~", "comma": ",",
    "period": ".", "slash": "/", "less": "<", "greater": ">", "question": "?", "space": " ",
    "sterling": "£", "EuroSign": "€", "notsign": "¬", "brokenbar": "¦", "section": "§", "degree": "°", "ssharp": "ß",
    "twosuperior": "²", "threesuperior": "³", "mu": "µ", "currency": "¤",
    "adiaeresis": "ä", "Adiaeresis": "Ä", "odiaeresis": "ö", "Odiaeresis": "Ö", "udiaeresis": "ü", "Udiaeresis": "Ü",
    "eacute": "é", "Eacute": "É", "egrave": "è", "agrave": "à", "ugrave": "ù", "ccedilla": "ç",
    "aacute": "á", "Aacute": "Á", "iacute": "í", "Iacute": "Í", "oacute": "ó", "Oacute": "Ó", "uacute": "ú", "Uacute": "Ú",
}
DEAD = {"dead_circumflex": 0x302, "dead_acute": 0x301, "dead_grave": 0x300, "dead_diaeresis": 0x308, "dead_tilde": 0x303}


def keysym(name):
    if len(name) == 1:
        return name
    if name in NAMES:
        return NAMES[name]
    m = re.fullmatch(r"U([0-9A-Fa-f]{4,6})", name)
    if m:
        return chr(int(m.group(1), 16))
    return None


def sections(path):
    text = re.sub(r"//[^\n]*", "", open(path, encoding="utf-8", errors="replace").read())
    out, default = {}, None
    for m in re.finditer(r'((?:\w+\s+)*)xkb_symbols\s+"([^"]+)"\s*\{', text):
        depth, i = 1, m.end()
        while depth and i < len(text):
            depth += text[i] == "{"
            depth -= text[i] == "}"
            i += 1
        out[m.group(2)] = text[m.end():i - 1]
        if "default" in m.group(1) or default is None:
            default = m.group(2) if "default" in m.group(1) else default or m.group(2)
    return out, default


def resolve(file, variant=None, seen=()):
    """key name -> list of keysym names per level, with includes applied in order."""
    secs, default = sections(f"{xkb_dir}/{file}")
    variant = variant or default
    body = secs.get(variant)
    keys = {}
    if body is None or (file, variant) in seen:
        return keys
    for m in re.finditer(r'include\s+"([^"(]+)(?:\(([^)]+)\))?"|key\s+<(\w+)>\s*\{([^;]*?)\}\s*;', body, re.S):
        if m.group(1):
            try:
                keys.update(resolve(m.group(1), m.group(2), seen + ((file, variant),)))
            except FileNotFoundError:
                pass
        else:
            syms = re.search(r"\[([^\]]*)\]", re.sub(r"type(\[\w+\])?\s*=\s*\"[^\"]*\"\s*,?", "", m.group(4)))
            if syms:
                keys[m.group(3)] = [x.strip() for x in syms.group(1).split(",")]
    return keys


LEVEL_MODS = [0, 0x02, 0x40, 0x42]      # plain, Shift, AltGr, Shift+AltGr (HID modifier bits)
PAIRS = [("us", "us", None), ("uk", "gb", None), ("de", "de", None), ("fr-linux", "fr", None), ("fr", "fr", None)]
# Deliberate differences from xkb: Windows makes these two dead keys on the French layout, Linux does not.
WINDOWS_ONLY_DEAD = {"fr": {0x300, 0x303}}
same_key = lambda a, b: a == b or {a, b} == {0x31, 0x32}       # the ISO and ANSI positions of one key

problems = 0
for ours, file, variant in PAIRS:
    keys = resolve(file, variant)
    # The key left of Z on ISO keyboards comes from xkb's generic PC definition unless a layout overrides it.
    keys.setdefault("LSGT", ["less", "greater", "bar", "brokenbar"])
    places, deads = {}, {}
    for key, syms in keys.items():
        u = usage(key)
        if u is None:
            continue
        for level, name in enumerate(syms[:4]):
            c = keysym(name)
            if c is not None:
                places.setdefault(c, []).append((u, LEVEL_MODS[level]))
            if name in DEAD:
                deads.setdefault(DEAD[name], []).append((u, LEVEL_MODS[level]))
    layout = layouts[ours]
    wrong, unknown, checked = [], [], 0
    for c, chords in sorted(layout["direct"].items()):
        if len(chords) != 1 or c in "\n\t":
            continue
        u, mods = chords[0]
        if c not in places or c.isspace():
            if not c.isspace(): unknown.append(c)
            continue
        checked += 1
        if not any(same_key(u, pu) and mods == pm for pu, pm in places[c]):
            wrong.append(f"{c!r}: Matrix has key 0x{u:02x} mods 0x{mods:02x}; xkb has {[(hex(a), hex(b)) for a, b in places[c]]}")
    dead_wrong = []
    for mark, (u, mods) in layout["dead"].items():
        if int(mark, 16) in WINDOWS_ONLY_DEAD.get(ours, ()):
            continue
        cands = deads.get(int(mark, 16), [])
        if not any(same_key(u, pu) and mods == pm for pu, pm in cands):
            dead_wrong.append(f"dead U+{int(mark, 16):04X}: Matrix has key 0x{u:02x} mods 0x{mods:02x}; xkb has {[(hex(a), hex(b)) for a, b in cands]}")
    # Coverage: characters xkb puts on the plain and shifted levels that Matrix cannot type at all.
    typable = set(layout["direct"])
    missing = sorted({c for c, ps in places.items() if any(m in (0, 2) for _, m in ps)} - typable)
    status = "ok  " if not wrong and not dead_wrong else "DIFF"
    print(f"{status} {ours:9s} vs xkb {file}: {checked} single-key characters agree" + (f", {len(wrong) + len(dead_wrong)} differ" if wrong or dead_wrong else ""))
    for w in wrong + dead_wrong:
        print("       " + w)
    if unknown:
        print(f"       not found in xkb (cannot be checked): {' '.join(unknown)}")
    if missing:
        print(f"       on xkb's plain or shifted level but not typable by Matrix: {' '.join(missing)}")
    problems += len(wrong) + len(dead_wrong)
sys.exit(1 if problems else 0)
