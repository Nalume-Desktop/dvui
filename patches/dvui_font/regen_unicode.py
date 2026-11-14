#!/usr/bin/env python3
"""Reproduce Unicode 17.0.0 property tables; --check compares without writing."""
import hashlib
import pathlib
import sys
import urllib.request

BASE = "https://www.unicode.org/Public/17.0.0/ucd/"
FILES = ["auxiliary/GraphemeBreakProperty.txt", "emoji/emoji-data.txt", "DerivedCoreProperties.txt"]


def rows(name):
    raw = urllib.request.urlopen(BASE + name, timeout=30).read()
    print(f"{name}: sha256 {hashlib.sha256(raw).hexdigest()}", file=sys.stderr)
    for line in raw.decode().splitlines():
        body = line.split("#")[0].strip()
        if not body:
            continue
        fields = [part.strip() for part in body.split(";")]
        codepoints = fields[0].split("..")
        yield int(codepoints[0], 16), int(codepoints[-1], 16), fields[1:]


def generated():
    gcb = sorted((a, b, props[0]) for a, b, props in rows(FILES[0]))
    pictographic = sorted((a, b) for a, b, props in rows(FILES[1]) if props[0] == "Extended_Pictographic")
    incb = sorted((a, b, props[1]) for a, b, props in rows(FILES[2]) if props[0] == "InCB")
    for ranges in (gcb, pictographic, incb):
        assert all(a[1] < b[0] for a, b in zip(ranges, ranges[1:])), "Overlapping Unicode rows"
    lines = [
        "//! Unicode 17.0.0 grapheme properties. See README.md for provenance.",
        "pub const Property = enum { Other, CR, LF, Control, Extend, ZWJ, Regional_Indicator, Prepend, SpacingMark, L, V, T, LV, LVT };",
        "pub const Range = struct { first: u21, last: u21, property: Property };",
        "pub const ranges = [_]Range{",
    ]
    lines += [f"    .{{ .first = 0x{a:x}, .last = 0x{b:x}, .property = .{prop} }}," for a, b, prop in gcb]
    lines += ["};", "pub const SimpleRange = struct { first: u21, last: u21 };", "pub const pictographic = [_]SimpleRange{"]
    lines += [f"    .{{ .first = 0x{a:x}, .last = 0x{b:x} }}," for a, b in pictographic]
    lines += ["};", "pub const InCB = enum { None, Consonant, Extend, Linker };", "pub const InCBRange = struct { first: u21, last: u21, property: InCB };", "pub const incb = [_]InCBRange{"]
    lines += [f"    .{{ .first = 0x{a:x}, .last = 0x{b:x}, .property = .{prop} }}," for a, b, prop in incb]
    lines += ["};", ""]
    return "\n".join(lines)


if __name__ == "__main__":
    result = generated()
    if "--check" in sys.argv:
        assert result == pathlib.Path(__file__).with_name("UnicodeGrapheme.zig").read_text(), "Generated table drift"
        print("PASS Unicode 17.0.0 tables reproduce byte for byte")
    else:
        print(result, end="")
