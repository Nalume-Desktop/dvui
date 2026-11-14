#!/usr/bin/env python3
"""Fast pinned-source guard tests; no Zig build or dependency-cache writes."""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
PATCH = ROOT / "patches/dvui_font_patch.zig"
PIN = ROOT / "zig-pkg/dvui-0.5.0-dev-AQFJmXDjAwEHIxpBJwDOv2Zr5SyowlM6WazmPzqrgdBI/src"


def arguments(body):
    parts, begin, depth, quoted, escape = [], 0, 0, False, False
    for i, char in enumerate(body):
        if quoted:
            if escape:
                escape = False
            elif char == "\\":
                escape = True
            elif char == '"':
                quoted = False
        elif char == '"':
            quoted = True
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
        elif char == "," and depth == 0:
            parts.append(body[begin:i].strip())
            begin = i + 1
    parts.append(body[begin:].strip())
    return parts


def value(token):
    if token.startswith('"'):
        return json.loads(token)
    if token.startswith("@embedFile("):
        return (PATCH.parent / json.loads(token[11:-1])).read_text()
    return int(token)


def transform(source, program):
    for match in re.finditer(r'try (one|each|before|between|append)\(gpa, (?:&p|p), ((?:"(?:\\.|[^"\\])*"|[^"])*?)\);', program):
        method = match[1]
        args = [value(token) for token in arguments(match[2])]
        if method == "append":
            source += args[0]
        elif method == "between":
            start, end, replacement = args
            assert source.count(start) == source.count(end) == 1, (method, start, end)
            lo, hi = source.index(start), source.index(end)
            assert lo < hi
            source = source[:lo] + replacement + source[hi:]
        else:
            needle, replacement = args[:2]
            expected = args[2] if method == "each" else 1
            assert source.count(needle) == expected, (method, needle, source.count(needle), expected)
            source = source.replace(needle, replacement + needle if method == "before" else replacement)
    return source


def main():
    patch = PATCH.read_text()
    font = patch[patch.index("fn patchFont("):patch.index("fn patchRender(")]
    render = patch[patch.index("fn patchRender("):patch.index("fn one(")]
    window = patch[patch.index('else if (std.mem.eql(u8, leaf, "Window.zig"))'):patch.index('} else if (std.mem.eql(u8, leaf, "render.zig"))')]
    layout = patch[patch.index('else if (std.mem.eql(u8, leaf, "widgets/TextLayoutWidget.zig"))'):patch.index('} else if (std.mem.eql(u8, leaf, "widgets/TextEntryWidget.zig"))')]
    output = {}
    for leaf, program in [("Font.zig", font), ("render.zig", render), ("Window.zig", window), ("widgets/TextLayoutWidget.zig", layout)]:
        output[leaf] = transform((PIN / leaf).read_text(), program)
        print(f"PASS {leaf}: pinned transformation guards")
    assert "Pipeline.kern(previous, resolved)" in output["Font.zig"]
    assert "Pipeline.kern(previous, resolved)" in output["render.zig"]
    assert "FT_Open_Face(dvui.ft2lib, &args, @intCast(source.face_index), &face)" in output["Font.zig"]
    assert "_font_epoch" in output["widgets/TextLayoutWidget.zig"]
    assert "clipboard.patchSource(gpa, p)" in patch
    print("PASS common measurement/drawing and clipboard composition boundaries")
    if len(sys.argv) > 1:
        dest = pathlib.Path(sys.argv[1])
        for leaf, text in output.items():
            path = dest / leaf
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)


if __name__ == "__main__":
    main()
