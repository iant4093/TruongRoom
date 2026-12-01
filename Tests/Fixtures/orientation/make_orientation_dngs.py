#!/usr/bin/env python3
"""Project-made orientation fixtures (S04 A2; MIT, no third-party content).

  make_orientation_dngs.py write [--dir DIR]   writes orientation-1.dng … orientation-8.dng,
                                               expected.json and manifest.json into DIR
                                               (default: this folder)
  make_orientation_dngs.py check [--dir DIR]   regenerates in memory and verifies the committed
                                               files byte for byte (exit 1 on any difference)

Each fixture is a minimal uncompressed LinearRaw DNG (DNG 1.4), 256 x 192, three 16-bit
samples per pixel, camera space = linear sRGB (ColorMatrix1 = XYZ(D65) -> linear sRGB,
CalibrationIlluminant1 = D65, AsShotNeutral 1,1,1). The stored image is identical in all
eight files; only the TIFF Orientation tag (274) differs.

Size (B1-E follow-up, fix list item 2): the first version was 128 x 96 with 4-pixel cells. On
macOS 27.0.1 ImageIO reads NO image from such a small DNG (CGImageSourceGetCount 0, typed
public.tiff) and CIRAWFilter decodes nothing, so it was not a DNG Apple's RAW engine accepts.
Measured with this generator's layout: 128 x 96, 128 x 128 and 144 x 96 are refused; 160 x 120,
128 x 192, 256 x 96 and larger are typed com.adobe.raw-image, sized and decoded (decoder 8.dng).
256 x 192 (8-pixel cells, the same 32 x 24 grid and masks) keeps a wide margin.

Landmarks sit on a 32 x 24 grid of 8 x 8-pixel cells, bright (0.8 linear) on a dark
background (0.05): one dot in the top-left corner, two in the top-right, three in the
bottom-right, four in the bottom-left (a vertical column) and a bar along the top edge. No
symmetry of the rectangle maps this pattern onto itself, so each of the eight orientations
has a distinct expected layout.

expected.json holds, per orientation, the displayed (oriented) cell mask computed here
from the EXIF definition, independently of the app's Swift implementation:

  value  row 0 of the stored image is shown at   column 0 is shown at
  1      top                                     left
  2      top                                     right
  3      bottom                                  right
  4      bottom                                  left
  5      left                                    top
  6      right                                   top
  7      right                                   bottom
  8      left                                    bottom
"""

import argparse
import hashlib
import json
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
WIDTH, HEIGHT = 256, 192
CELL = 8
COLS, ROWS = WIDTH // CELL, HEIGHT // CELL
DARK, BRIGHT = 0.05, 0.8


def stored_mask():
    """The stored (unoriented) cell mask, rows of '#'/'.'."""
    cells = [[False] * COLS for _ in range(ROWS)]
    def on(c, r):
        cells[r][c] = True
    on(1, 1)                                   # top-left: 1 dot
    on(COLS - 5, 1); on(COLS - 2, 1)           # top-right: 2 dots in a row
    for c in (COLS - 8, COLS - 5, COLS - 2):   # bottom-right: 3 dots in a row
        on(c, ROWS - 2)
    for r in (ROWS - 11, ROWS - 8, ROWS - 5, ROWS - 2):  # bottom-left: 4 dots in a column
        on(1, r)
    for c in range(12, 20):                    # top bar
        on(c, 0)
    return cells


def oriented_mask(cells, orientation):
    """Applies the EXIF display mapping to a stored mask (rows x cols)."""
    rows, cols = len(cells), len(cells[0])
    def stored(x, y):
        return cells[y][x]
    if orientation in (1, 2, 3, 4):
        out_w, out_h = cols, rows
    else:
        out_w, out_h = rows, cols
    out = [[False] * out_w for _ in range(out_h)]
    for y in range(rows):
        for x in range(cols):
            value = stored(x, y)
            # Where stored (x, y) is displayed, from the table in the module docstring.
            if orientation == 1:
                dx, dy = x, y
            elif orientation == 2:
                dx, dy = cols - 1 - x, y
            elif orientation == 3:
                dx, dy = cols - 1 - x, rows - 1 - y
            elif orientation == 4:
                dx, dy = x, rows - 1 - y
            elif orientation == 5:
                dx, dy = y, x
            elif orientation == 6:
                dx, dy = rows - 1 - y, x
            elif orientation == 7:
                dx, dy = rows - 1 - y, cols - 1 - x
            else:  # 8
                dx, dy = y, cols - 1 - x
            out[dy][dx] = value
    return out


def mask_text(cells):
    return ["".join("#" if v else "." for v in row) for row in cells]


def pixels(cells):
    """Row-major RGB uint16 samples of the stored image."""
    data = bytearray()
    for y in range(HEIGHT):
        for x in range(WIDTH):
            value = BRIGHT if cells[y // CELL][x // CELL] else DARK
            sample = int(round(value * 65535))
            data += struct.pack("<HHH", sample, sample, sample)
    return bytes(data)


def srational(value, denominator=10000):
    return (int(round(value * denominator)), denominator)


def dng(orientation, cells):
    """A little-endian TIFF/DNG with one IFD and one strip."""
    image = pixels(cells)
    entries = []  # (tag, type, count, payload bytes)
    SHORT, LONG, ASCII, RATIONAL, SRATIONAL, BYTE = 3, 4, 2, 5, 10, 1

    def add(tag, kind, values):
        if kind == ASCII:
            payload = values.encode("ascii") + b"\0"
            count = len(payload)
        elif kind == SHORT:
            payload = b"".join(struct.pack("<H", v) for v in values)
            count = len(values)
        elif kind == LONG:
            payload = b"".join(struct.pack("<I", v) for v in values)
            count = len(values)
        elif kind == BYTE:
            payload = bytes(values)
            count = len(values)
        elif kind == RATIONAL:
            payload = b"".join(struct.pack("<II", n, d) for n, d in values)
            count = len(values)
        elif kind == SRATIONAL:
            payload = b"".join(struct.pack("<ii", n, d) for n, d in values)
            count = len(values)
        entries.append((tag, kind, count, payload))

    xyz_to_srgb = [3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434, -0.2040259, 1.0572252]
    add(254, LONG, [0])
    add(256, LONG, [WIDTH])
    add(257, LONG, [HEIGHT])
    add(258, SHORT, [16, 16, 16])
    add(259, SHORT, [1])
    add(262, SHORT, [34892])  # LinearRaw
    add(271, ASCII, "TruongRoom")
    add(272, ASCII, "Orientation Fixture")
    add(273, LONG, [0])  # patched below
    add(274, SHORT, [orientation])
    add(277, SHORT, [3])
    add(278, LONG, [HEIGHT])
    add(279, LONG, [len(image)])
    add(284, SHORT, [1])
    add(305, ASCII, "TruongRoom make_orientation_dngs.py 2")
    add(34665, LONG, [0])  # EXIF IFD, patched below
    add(50706, BYTE, [1, 4, 0, 0])
    add(50707, BYTE, [1, 1, 0, 0])
    add(50708, ASCII, "TruongRoom Orientation Fixture")
    add(50713, SHORT, [1, 1])      # BlackLevelRepeatDim
    add(50714, LONG, [0, 0, 0])    # BlackLevel per sample
    add(50717, LONG, [65535])
    add(50721, SRATIONAL, [srational(v) for v in xyz_to_srgb])
    add(50728, RATIONAL, [(1, 1), (1, 1), (1, 1)])
    add(50778, SHORT, [21])  # D65
    entries.sort(key=lambda e: e[0])

    # A small EXIF IFD (exposure 1/100 s, f/4, ISO 100), as camera DNGs carry one.
    exif_entries = [
        (33434, RATIONAL, 1, struct.pack("<II", 1, 100)),
        (33437, RATIONAL, 1, struct.pack("<II", 4, 1)),
        (34855, SHORT, 1, struct.pack("<H", 100)),
    ]

    header = 8
    ifd_size = 2 + len(entries) * 12 + 4
    extra_offset = header + ifd_size
    extra = bytearray()
    records = []
    for tag, kind, count, payload in entries:
        if len(payload) <= 4:
            records.append((tag, kind, count, payload.ljust(4, b"\0"), None))
        else:
            if (extra_offset + len(extra)) % 2:
                extra += b"\0"
            records.append((tag, kind, count, None, extra_offset + len(extra)))
            extra += payload
    if (extra_offset + len(extra)) % 2:
        extra += b"\0"
    exif_offset = extra_offset + len(extra)
    exif_size = 2 + len(exif_entries) * 12 + 4
    exif_extra_offset = exif_offset + exif_size
    exif_extra = bytearray()
    exif_block = bytearray(struct.pack("<H", len(exif_entries)))
    for tag, kind, count, payload in exif_entries:
        exif_block += struct.pack("<HHI", tag, kind, count)
        if len(payload) <= 4:
            exif_block += payload.ljust(4, b"\0")
        else:
            exif_block += struct.pack("<I", exif_extra_offset + len(exif_extra))
            exif_extra += payload
    exif_block += struct.pack("<I", 0)
    strip_offset = exif_extra_offset + len(exif_extra)
    padding = (-strip_offset) % 16
    strip_offset += padding
    out = bytearray(b"II*\0" + struct.pack("<I", header))
    out += struct.pack("<H", len(records))
    for tag, kind, count, inline, offset in records:
        if tag == 273:
            inline = struct.pack("<I", strip_offset)
        if tag == 34665:
            inline = struct.pack("<I", exif_offset)
        out += struct.pack("<HHI", tag, kind, count)
        out += inline if inline is not None else struct.pack("<I", offset)
    out += struct.pack("<I", 0)
    out += extra
    assert len(out) == exif_offset
    out += exif_block + exif_extra + b"\0" * padding
    assert len(out) == strip_offset
    out += image
    return bytes(out)


def build():
    cells = stored_mask()
    files = {f"orientation-{n}.dng": dng(n, cells) for n in range(1, 9)}
    expected = {
        "schemaVersion": 1,
        "tool": "Tests/Fixtures/orientation/make_orientation_dngs.py",
        "storedWidth": WIDTH, "storedHeight": HEIGHT, "cellSize": CELL,
        "dark": DARK, "bright": BRIGHT,
        "stored": mask_text(cells),
        "oriented": {str(n): mask_text(oriented_mask(cells, n)) for n in range(1, 9)},
    }
    expected_bytes = (json.dumps(expected, indent=2, sort_keys=True) + "\n").encode("utf-8")
    manifest = {
        "schemaVersion": 1,
        "license": "MIT (project-made; see LICENSE)",
        "generator": "make_orientation_dngs.py write",
        "files": {name: {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
                  for name, data in sorted(list(files.items()) + [("expected.json", expected_bytes)])},
    }
    manifest_bytes = (json.dumps(manifest, indent=2, sort_keys=True) + "\n").encode("utf-8")
    files["expected.json"] = expected_bytes
    files["manifest.json"] = manifest_bytes
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["write", "check"])
    parser.add_argument("--dir", default=HERE)
    args = parser.parse_args()
    files = build()
    if args.command == "write":
        os.makedirs(args.dir, exist_ok=True)
        for name, data in files.items():
            with open(os.path.join(args.dir, name), "wb") as handle:
                handle.write(data)
        print(json.dumps({"written": sorted(files)}))
        return 0
    different = []
    for name, data in files.items():
        try:
            with open(os.path.join(args.dir, name), "rb") as handle:
                if handle.read() != data:
                    different.append(name)
        except OSError:
            different.append(name)
    print(json.dumps({"result": "PASS" if not different else "FAIL", "different": different}))
    return 1 if different else 0


if __name__ == "__main__":
    sys.exit(main())
