# SPDX-License-Identifier: GPL-3.0-only
import json
import os
from pathlib import Path
import re
import sys
import unicodedata
import xml.etree.ElementTree as ET

ID = re.compile(r"[a-z0-9][a-z0-9_-]{0,63}", re.ASCII)
EXCLUDED = {
    "vidwhacker", "webcollage", "webcollage-helper", "mapscroller", "testx11", "sonar",
}
# These renderers expect the upstream desktop/file grabber. The private X
# root has no desktop image or configured image directory. Upstream can find
# its own grabber and return a nonblank error/test pattern without input.
IMAGE_GRABBERS = {
    "carousel", "distort", "glslideshow", "jigsaw", "photopile", "ripples",
    "rotzoomer", "slidescreen", "slip", "spotlight", "twang", "zoom",
}


def normalize(value):
    return " ".join("".join(" " if unicodedata.category(ch).startswith("C") else ch
                            for ch in value).split())


def text(element):
    return normalize("".join(element.itertext()))


def catalog(prefix):
    hacks = prefix / "libexec/xscreensaver"
    for xml in sorted((prefix / "share/xscreensaver/config").glob("*.xml")):
        name = xml.stem
        if (not ID.fullmatch(name) or name.startswith("xscreensaver-")
                or name in EXCLUDED or name in IMAGE_GRABBERS or xml.is_symlink()):
            continue
        exe = hacks / name
        if (exe.is_symlink() or not exe.is_file() or not os.access(exe, os.X_OK)
                or exe.resolve().parent != hacks.resolve()):
            continue
        with exe.open("rb") as f:
            if f.read(4) != b"\x7fELF":
                continue
        entry = ET.parse(xml).getroot()
        if entry.tag != "screensaver" or entry.get("name") != name:
            continue
        label = entry.find("_label")
        description = entry.find("_description")
        # Upstream 6.15 actually spells _label as a root attribute.
        label = text(label) if label is not None else normalize(entry.get("_label", ""))
        gl_attr = entry.get("gl")
        if not label or description is None or not text(description) or gl_attr not in (None, "no", "yes"):
            continue
        yield name, label, text(description), gl_attr == "yes"


def literal(value):
    # After normalization there are no control characters; UTF-8 is legal Zig source.
    return json.dumps(str(value), ensure_ascii=False)


def main(out, prefix, xvfb, dri, helpers, fonts):
    prefix = Path(prefix)
    rows = list(catalog(prefix))
    if (not rows or not {"xmatrix", "glmatrix"} <= {row[0] for row in rows}
            or not any(row[3] for row in rows) or not any(not row[3] for row in rows)):
        raise SystemExit("xscreensaver catalog is missing required native renderers")
    lines = [
        'pub const HackCategory = enum { @"2d", gl };',
        "pub const Hack = struct { id: [:0]const u8, label: []const u8, description: []const u8, category: HackCategory, gl: bool };",
        f"pub const xvfb: [:0]const u8 = {literal(xvfb)};",
        f'pub const hack_dir: [:0]const u8 = {literal(prefix / "libexec/xscreensaver")};',
        f"pub const dri: [:0]const u8 = {literal(dri)};",
        f"pub const mesa_lib: [:0]const u8 = {literal(Path(dri).parent)};",
        f"pub const egl_vendor: [:0]const u8 = {literal(Path(dri).parents[1] / 'share/glvnd/egl_vendor.d/50_mesa.json')};",
        f"pub const helpers: [:0]const u8 = {literal(helpers)};",
        f"pub const fonts: [:0]const u8 = {literal(fonts)};",
        "pub const hacks: []const Hack = &.{",
    ]
    for name, label, description, gl in rows:
        category = ".gl" if gl else '.@"2d"'
        lines.append(f"    .{{ .id = {literal(name)}, .label = {literal(label)}, "
                     f".description = {literal(description)}, .category = {category}, .gl = {str(gl).lower()} }},")
    lines.append("};\n")
    Path(out).write_text("\n".join(lines), encoding="utf-8")


if __name__ == "__main__":
    main(*sys.argv[1:])
