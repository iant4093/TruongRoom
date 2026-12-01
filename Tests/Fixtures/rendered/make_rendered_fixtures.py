#!/usr/bin/env python3
"""Synthetic rendered-format fixtures for S19d-1 (the ImageIO rendered provider, ADR-047).

Standard library only: the PNG, TIFF, baseline JPEG and ICC writers are written here, so the
fixtures are project-made, deterministic and contain no private data. No ImageIO, CoreGraphics,
Pillow or numpy is used to make them.

  make_rendered_fixtures.py [--out <folder>] [--check]
        writes the committed tiny fixtures (64x32) and expected.json next to this script, or
        with --check verifies that the committed files equal what this script generates
  make_rendered_fixtures.py --large <folder> [--width 1536 --height 1024]
        writes larger copies of the real-use cases (a CMYK JPEG, a transparent PNG, a tagged
        and an untagged JPEG) for the XCUITest scenarios (never committed)
  make_rendered_fixtures.py --measure <folder>
        writes `large-16000x16000-gray8.png` (about 250 KB): a complete, valid 256-megapixel
        8-bit image just under the pixel cap, for the opt-in decode-memory measurement
        (HEAVY to decode: phase 2 only, under the heavy lease; never committed)

The picture: four flat quadrants (red, green / blue, gray) and a white landmark block in the
top-left corner, so a color error, a wrong orientation or a mirrored image is visible in a
handful of samples. Quadrant edges lie on 8-pixel boundaries, so the JPEG blocks are flat and
the all-ones quantization table makes the JPEG values exact to about one level.

Two more committed fixtures cannot be made by the standard library (HEVC): `rgb8-srgb.heic` and
`rgb8-p3.heic` are this script's `rgb8-srgb.png` and `rgb8-p3.png` re-encoded once on macOS 27.0.1
with `/usr/bin/sips -s format heic -s formatOptions 100 <png> --out <heic>` (project-made
pictures, no private data; the P3 one keeps the "TR Test P3" profile). They are listed in
EXTERNAL below with their SHA-256; `--check` verifies those hashes instead of regenerating.

expected.json holds, written by this script's own arithmetic (an independent reference for the
Swift tests): the patch colors, each orientation's displayed layout, the linear Rec.2020 values
of the patches for sRGB sources and for the project-made "TR Test P3" profile, and per file the
facts the provider must report.
"""

import argparse
import hashlib
import json
import math
import os
import struct
import sys
import zlib

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
WIDTH, HEIGHT = 64, 32

# Fixtures made once by an OS encoder from this script's own pictures (see the module docstring).
EXTERNAL = {
    "rgb8-srgb.heic": {"sha256": "7986cbfb8f6b894f64ea97bf5eaf3efda670cddff1597c64db7fbf35982768e0", "bytes": 1002,
                       "facts": {"decodability": "decodable", "bits": 8, "tagged": True, "format": "heif", "profile": "sRGB IEC61966-2.1",
                                 "lossy": True, "madeBy": "sips from rgb8-srgb.png"}},
    "rgb8-p3.heic": {"sha256": "7dcb0191dc99e60addc2021d111a12c6c51ea72f0b07145b418c66f70e18f60c", "bytes": 3587,
                     "facts": {"decodability": "decodable", "bits": 8, "tagged": True, "format": "heif", "profile": "TR Test P3",
                               "primaries": "p3", "lossy": True, "madeBy": "sips from rgb8-p3.png"}},
}

PATCHES = {"red": (200, 30, 30), "green": (30, 200, 30), "blue": (30, 30, 200), "gray": (128, 128, 128), "white": (255, 255, 255)}


# ---- The picture -------------------------------------------------------------------------

def patch_name(x, y, width, height):
    if x < width // 8 and y < height // 4:
        return "white"
    left, top = x < width // 2, y < height // 2
    return "red" if top and left else "green" if top else "blue" if left else "gray"


def picture(width, height):
    return [[PATCHES[patch_name(x, y, width, height)] for x in range(width)] for y in range(height)]


def oriented_layout(orientation, width, height):
    """The displayed size and the patch at eight displayed sample points (quadrants and corners)."""
    def stored(x, y, w, h):  # displayed (x, y) -> stored (x, y), per the EXIF definition
        return {1: (x, y), 2: (w - 1 - x, y), 3: (w - 1 - x, h - 1 - y), 4: (x, h - 1 - y),
                5: (y, x), 6: (y, h - 1 - x), 7: (w - 1 - y, h - 1 - x), 8: (w - 1 - y, x)}[orientation]
    dw, dh = (height, width) if orientation >= 5 else (width, height)
    def sample(x, y):
        sx, sy = stored(x, y, width, height)
        return {"x": x, "y": y, "patch": patch_name(sx, sy, width, height)}
    # Displayed sample points (upper-left origin) and the patch each must show: one inside every
    # quadrant (clear of the landmark) and one in every corner.
    return {
        "width": dw, "height": dh,
        "samples": [sample(dw // 4 + dw // 8, dh // 4 + dh // 8), sample(3 * dw // 4, dh // 4), sample(dw // 4, 3 * dh // 4),
                    sample(3 * dw // 4, 3 * dh // 4), sample(1, 1), sample(dw - 2, 1), sample(1, dh - 2), sample(dw - 2, dh - 2)],
    }


# ---- Color reference (independent arithmetic) ----------------------------------------------

def srgb_eotf(v):
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def primaries_to_xyz(primaries, white):
    """RGB -> XYZ from xy chromaticities (rows X, Y, Z)."""
    (xr, yr), (xg, yg), (xb, yb) = primaries
    xw, yw = white
    cols = [(x / y, 1.0, (1 - x - y) / y) for x, y in ((xr, yr), (xg, yg), (xb, yb))]
    w = (xw / yw, 1.0, (1 - xw - yw) / yw)
    m = [[cols[c][r] for c in range(3)] for r in range(3)]
    s = solve3(m, w)
    return [[m[r][c] * s[c] for c in range(3)] for r in range(3)]


def solve3(m, v):
    inv = invert3(m)
    return [sum(inv[r][c] * v[c] for c in range(3)) for r in range(3)]


def invert3(m):
    a, b, c = m[0]
    d, e, f = m[1]
    g, h, i = m[2]
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return [[(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
            [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
            [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]]


def mul3(a, b):
    return [[sum(a[r][k] * b[k][c] for k in range(3)) for c in range(3)] for r in range(3)]


def apply3(m, v):
    return [sum(m[r][c] * v[c] for c in range(3)) for r in range(3)]


D65 = (0.3127, 0.3290)
D50_XYZ = (0.9642, 1.0, 0.8249)
SRGB = ((0.640, 0.330), (0.300, 0.600), (0.150, 0.060))
P3 = ((0.680, 0.320), (0.265, 0.690), (0.150, 0.060))
REC2020 = ((0.708, 0.292), (0.170, 0.797), (0.131, 0.046))
BRADFORD = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]


def bradford(source_white_xyz, destination_white_xyz):
    s = apply3(BRADFORD, source_white_xyz)
    d = apply3(BRADFORD, destination_white_xyz)
    scale = [[d[0] / s[0], 0, 0], [0, d[1] / s[1], 0], [0, 0, d[2] / s[2]]]
    return mul3(invert3(BRADFORD), mul3(scale, BRADFORD))


def linear_rec2020(rgb8, primaries):
    """8-bit values with the sRGB transfer in `primaries` (D65) -> linear Rec.2020."""
    linear = [srgb_eotf(v / 255.0) for v in rgb8]
    to_2020 = mul3(invert3(primaries_to_xyz(REC2020, D65)), primaries_to_xyz(primaries, D65))
    return [round(v, 6) for v in apply3(to_2020, linear)]


# ---- ICC: a project-made v2 matrix profile -------------------------------------------------

def s15f16(value):
    return struct.pack(">i", int(round(value * 65536)))


def icc_profile(description, primaries):
    """A v2.4 display matrix/TRC profile: `primaries` at D65 adapted to the D50 PCS (Bradford),
    with the sRGB transfer sampled in a 1024-entry curve shared by the three channels."""
    d65_xyz = (D65[0] / D65[1], 1.0, (1 - D65[0] - D65[1]) / D65[1])
    adapt = bradford(d65_xyz, D50_XYZ)
    colorants = mul3(adapt, primaries_to_xyz(primaries, D65))
    def xyz(values):
        return b"XYZ \0\0\0\0" + b"".join(s15f16(v) for v in values)
    text = description.encode("ascii")
    desc = b"desc\0\0\0\0" + struct.pack(">I", len(text) + 1) + text + b"\0" + b"\0" * (4 + 4 + 2 + 1 + 67)
    cprt = b"text\0\0\0\0" + b"No copyright; made for TruongRoom tests.\0"
    curve = b"curv\0\0\0\0" + struct.pack(">I", 1024) + b"".join(
        struct.pack(">H", int(round(srgb_eotf(i / 1023.0) * 65535))) for i in range(1024))
    chad = b"sf32\0\0\0\0" + b"".join(s15f16(adapt[r][c]) for r in range(3) for c in range(3))
    tags = [(b"desc", desc), (b"cprt", cprt), (b"wtpt", xyz(D50_XYZ)), (b"chad", chad),
            (b"rXYZ", xyz([colorants[r][0] for r in range(3)])), (b"gXYZ", xyz([colorants[r][1] for r in range(3)])),
            (b"bXYZ", xyz([colorants[r][2] for r in range(3)])), (b"rTRC", curve), (b"gTRC", curve), (b"bTRC", curve)]
    table_size = 4 + 12 * len(tags)
    offset = 128 + table_size
    body = b""
    table = struct.pack(">I", len(tags))
    placed = {}
    for signature, data in tags:
        if data not in placed:
            padding = (-len(body)) % 4
            body += b"\0" * padding
            placed[data] = (offset + len(body), len(data))
            body += data
        table += signature + struct.pack(">II", *placed[data])
    body += b"\0" * ((-len(body)) % 4)
    size = 128 + table_size + len(body)
    header = (struct.pack(">I", size) + b"\0\0\0\0" + struct.pack(">I", 0x02400000) + b"mntrRGB XYZ "
              + struct.pack(">6H", 2026, 10, 2, 0, 0, 0) + b"acsp" + b"APPL" + b"\0" * 4 + b"\0" * 4 + b"\0" * 4 + b"\0" * 8
              + struct.pack(">I", 0) + b"".join(s15f16(v) for v in D50_XYZ) + b"\0" * 4 + b"\0" * 16 + b"\0" * 28)
    assert len(header) == 128, len(header)
    return header + table + body


# ---- PNG -------------------------------------------------------------------------------------

def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)


def png(width, height, color_type, depth, rows, extra_chunks=(), idat=None):
    """`rows`: one bytes object per scanline (without the filter byte)."""
    out = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, depth, color_type, 0, 0, 0))
    for kind, data in extra_chunks:
        out += png_chunk(kind, data)
    if idat is None:
        idat = zlib.compress(b"".join(b"\0" + row for row in rows), 9)
    return out + png_chunk(b"IDAT", idat) + png_chunk(b"IEND", b"")


def png_rows(image, depth=8, alpha=None):
    rows = []
    for y, line in enumerate(image):
        row = bytearray()
        for x, (r, g, b) in enumerate(line):
            samples = [r, g, b] + ([alpha(x, y)] if alpha else [])
            for sample in samples:
                row += struct.pack(">H", sample * 257) if depth == 16 else bytes([sample])
        rows.append(bytes(row))
    return rows


SRGB_CHUNK = (b"sRGB", b"\0")


def iccp(name, profile):
    return (b"iCCP", name.encode("ascii") + b"\0\0" + zlib.compress(profile, 9))


# ---- TIFF (little-endian, uncompressed, one strip) ---------------------------------------------

def tiff(pages):
    """`pages`: list of dicts {width, height, bits, samples, photometric, data, extra: [(tag, type, values)]}."""
    out = bytearray(b"II*\0\0\0\0\0")
    previous_next = 4
    for page in pages:
        while len(out) % 2:
            out += b"\0"
        strip_offset = len(out)
        out += page["data"]
        while len(out) % 2:
            out += b"\0"
        entries = [
            (256, 4, [page["width"]]), (257, 4, [page["height"]]), (258, 3, [page["bits"]] * page["samples"]),
            (259, 3, [page.get("compression", 1)]),
            (262, 3, [page["photometric"]]), (273, 4, [strip_offset]), (277, 3, [page["samples"]]), (278, 4, [page["height"]]),
            (279, 4, [page.get("stripBytes", len(page["data"]))]), (284, 3, [1]),
        ] + list(page.get("extra", []))
        entries.sort()
        blobs = []
        for tag, kind, values in entries:
            size = {1: 1, 3: 2, 4: 4, 7: 1}[kind]
            if kind in (1, 7):
                blobs.append(bytes(values))
            else:
                blobs.append(b"".join(struct.pack("<H" if kind == 3 else "<I", v) for v in values))
            assert len(blobs[-1]) == size * len(values)
        # Out-of-line values first, then the IFD.
        offsets = []
        for blob in blobs:
            if len(blob) > 4:
                while len(out) % 2:
                    out += b"\0"
                offsets.append(len(out))
                out += blob
            else:
                offsets.append(None)
        while len(out) % 2:
            out += b"\0"
        ifd_offset = len(out)
        out[previous_next:previous_next + 4] = struct.pack("<I", ifd_offset)
        out += struct.pack("<H", len(entries))
        for (tag, kind, values), blob, offset in zip(entries, blobs, offsets):
            value = struct.pack("<I", offset) if offset is not None else blob + b"\0" * (4 - len(blob))
            out += struct.pack("<HHI", tag, kind, len(values)) + value
        previous_next = len(out)
        out += b"\0\0\0\0"
    return bytes(out)


def tiff_page(image, bits=8, photometric=2, convert=None, samples=3, extra=(), sample_format=None):
    data = bytearray()
    for y, line in enumerate(image):
        for x, pixel in enumerate(line):
            values = convert(pixel, x, y) if convert else pixel
            for value in values:
                if sample_format == 3:
                    data += struct.pack("<f", value)
                elif bits == 16:
                    data += struct.pack("<H", value * 257)
                else:
                    data += bytes([value])
    extras = list(extra) + ([(339, 3, [sample_format] * samples)] if sample_format else [])
    return {"width": len(image[0]), "height": len(image), "bits": bits, "samples": samples, "photometric": photometric,
            "data": bytes(data), "extra": extras}


# ---- Baseline JPEG (4:4:4, all-ones quantization, the Annex K luminance Huffman tables) -----------

DC_BITS = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0]
DC_VALUES = list(range(12))
AC_BITS = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D]
AC_VALUES = [
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91,
    0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0, 0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A,
    0x25, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x53,
    0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79,
    0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5,
    0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9,
    0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2,
    0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8, 0xF9, 0xFA,
]
ZIGZAG = [0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49,
          56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63]
COSINES = [[math.cos((2 * x + 1) * u * math.pi / 16) for x in range(8)] for u in range(8)]


def huffman_codes(bits, values):
    codes, code, index = {}, 0, 0
    for length in range(1, 17):
        for _ in range(bits[length - 1]):
            codes[values[index]] = (code, length)
            code += 1
            index += 1
        code <<= 1
    return codes


DC_CODES = huffman_codes(DC_BITS, DC_VALUES)
AC_CODES = huffman_codes(AC_BITS, AC_VALUES)


class BitWriter:
    def __init__(self):
        self.out = bytearray()
        self.accumulator = 0
        self.count = 0

    def write(self, value, length):
        self.accumulator = (self.accumulator << length) | (value & ((1 << length) - 1))
        self.count += length
        while self.count >= 8:
            byte = (self.accumulator >> (self.count - 8)) & 0xFF
            self.out.append(byte)
            if byte == 0xFF:
                self.out.append(0)
            self.count -= 8
        self.accumulator &= (1 << self.count) - 1

    def flush(self):
        if self.count:
            self.write((1 << (8 - self.count)) - 1, 8 - self.count)
        return bytes(self.out)


def magnitude(value):
    size = abs(value).bit_length()
    return size, (value if value >= 0 else value + (1 << size) - 1)


def block_coefficients(block):
    """Forward DCT of an 8x8 block of level-shifted samples, rounded (quantization 1), zigzag order."""
    first = block[0][0]
    if all(sample == first for row in block for sample in row):
        return [int(round(first * 8))] + [0] * 63  # a flat block has only its DC term
    coefficients = [0] * 64
    for u in range(8):
        for v in range(8):
            total = 0.0
            for y in range(8):
                row, cy = block[y], COSINES[u][y]
                for x in range(8):
                    total += row[x] * cy * COSINES[v][x]
            scale = (0.5 if u else 1 / math.sqrt(8)) * (0.5 if v else 1 / math.sqrt(8))
            coefficients[u * 8 + v] = int(round(total * scale))
    return [coefficients[index] for index in ZIGZAG]


def jpeg(planes, width, height, markers=()):
    """`planes`: one list of rows of 0…255 samples per component (already in the stored space)."""
    components = len(planes)
    out = bytearray(b"\xFF\xD8")
    for marker, data in markers:
        out += bytes([0xFF, marker]) + struct.pack(">H", len(data) + 2) + data
    out += b"\xFF\xDB" + struct.pack(">H", 67) + b"\0" + bytes([1] * 64)
    out += b"\xFF\xC0" + struct.pack(">HBHHB", 8 + 3 * components, 8, height, width, components)
    for index in range(components):
        out += bytes([index + 1, 0x11, 0])
    for table_class, bits, values in ((0x00, DC_BITS, DC_VALUES), (0x10, AC_BITS, AC_VALUES)):
        out += b"\xFF\xC4" + struct.pack(">H", 19 + len(values)) + bytes([table_class]) + bytes(bits) + bytes(values)
    out += b"\xFF\xDA" + struct.pack(">HB", 6 + 2 * components, components)
    for index in range(components):
        out += bytes([index + 1, 0x00])
    out += bytes([0, 63, 0])
    writer = BitWriter()
    previous = [0] * components
    for block_y in range(0, height, 8):
        for block_x in range(0, width, 8):
            for index, plane in enumerate(planes):
                block = [[plane[min(block_y + y, height - 1)][min(block_x + x, width - 1)] - 128 for x in range(8)] for y in range(8)]
                coefficients = block_coefficients(block)
                size, bits = magnitude(coefficients[0] - previous[index])
                previous[index] = coefficients[0]
                writer.write(*DC_CODES[size])
                if size:
                    writer.write(bits, size)
                run = 0
                last = max((i for i in range(1, 64) if coefficients[i]), default=0)
                for i in range(1, last + 1):
                    if coefficients[i] == 0:
                        run += 1
                        continue
                    while run > 15:
                        writer.write(*AC_CODES[0xF0])
                        run -= 16
                    size, bits = magnitude(coefficients[i])
                    writer.write(*AC_CODES[(run << 4) | size])
                    writer.write(bits, size)
                    run = 0
                if last < 63:
                    writer.write(*AC_CODES[0x00])
    return bytes(out) + writer.flush() + b"\xFF\xD9"


JFIF = (0xE0, b"JFIF\0\x01\x01\x00\x00\x01\x00\x01\x00\x00")
ADOBE_CMYK = (0xEE, b"Adobe\0\x64\0\0\0\0\0")  # version 100, flags 0, transform 0 (no color transform)


def exif_orientation(orientation):
    ifd = struct.pack("<H", 1) + struct.pack("<HHIHH", 0x0112, 3, 1, orientation, 0) + struct.pack("<I", 0)
    return (0xE1, b"Exif\0\0" + b"II*\0" + struct.pack("<I", 8) + ifd)


def exif_color_space(value):
    """Exif with IFD0 -> Exif IFD -> ColorSpace (0xA001): 1 = sRGB, 65535 = uncalibrated."""
    ifd0 = struct.pack("<H", 1) + struct.pack("<HHII", 0x8769, 4, 1, 8 + 2 + 12 + 4) + struct.pack("<I", 0)
    exif = struct.pack("<H", 1) + struct.pack("<HHIHH", 0xA001, 3, 1, value, 0) + struct.pack("<I", 0)
    return (0xE1, b"Exif\0\0" + b"II*\0" + struct.pack("<I", 8) + ifd0 + exif)


def zero_stream(row_bytes, rows):
    """zlib stream of `rows` scanlines of `row_bytes` zero bytes, built without holding them."""
    compressor = zlib.compressobj(9)
    out = bytearray()
    chunk = bytes(row_bytes) * 64
    remaining = rows
    while remaining > 0:
        count = min(64, remaining)
        out += compressor.compress(chunk[:row_bytes * count])
        remaining -= count
    return bytes(out + compressor.flush())


def icc_markers(profile):
    return [(0xE2, b"ICC_PROFILE\0" + bytes([1, 1]) + profile)]


def ycbcr_planes(image):
    planes = ([], [], [])
    for line in image:
        rows = ([], [], [])
        for r, g, b in line:
            rows[0].append(min(255, max(0, int(round(0.299 * r + 0.587 * g + 0.114 * b)))))
            rows[1].append(min(255, max(0, int(round(-0.168736 * r - 0.331264 * g + 0.5 * b + 128)))))
            rows[2].append(min(255, max(0, int(round(0.5 * r - 0.418688 * g - 0.081312 * b + 128)))))
        for plane, row in zip(planes, rows):
            plane.append(row)
    return list(planes)


def cmyk_of(pixel):
    r, g, b = (v / 255.0 for v in pixel)
    k = 1 - max(r, g, b)
    if k >= 1:
        return (0, 0, 0, 255)
    return tuple(int(round(255 * v)) for v in ((1 - r - k) / (1 - k), (1 - g - k) / (1 - k), (1 - b - k) / (1 - k), k))


def cmyk_planes(image):
    """Adobe-marker CMYK JPEGs store inverted ink values (255 = no ink), as Photoshop writes them."""
    planes = [[], [], [], []]
    for line in image:
        rows = [[], [], [], []]
        for pixel in line:
            for row, value in zip(rows, cmyk_of(pixel)):
                row.append(255 - value)
        for plane, row in zip(planes, rows):
            plane.append(row)
    return planes


def gray_of(pixel):
    return int(round(0.299 * pixel[0] + 0.587 * pixel[1] + 0.114 * pixel[2]))


def checker_alpha(width, height):
    return lambda x, y: 255 if (x * 8 // width + y * 4 // height) % 2 == 0 else 64


# ---- The fixture set ---------------------------------------------------------------------------

def fixtures(width=WIDTH, height=HEIGHT):
    image = picture(width, height)
    p3 = icc_profile("TR Test P3", P3)
    srgb = icc_profile("TR Test sRGB", SRGB)
    palette = sorted(set(PATCHES.values()))
    files = {}

    def add(name, data, **facts):
        files[name] = (data, facts)

    add("rgb8-srgb.png", png(width, height, 2, 8, png_rows(image), [SRGB_CHUNK]),
        decodability="decodable", bits=8, tagged=True, format="png")
    add("rgb16-srgb.png", png(width, height, 2, 16, png_rows(image, 16), [SRGB_CHUNK]),
        decodability="decodable", bits=16, tagged=True, format="png")
    add("rgb8-untagged.png", png(width, height, 2, 8, png_rows(image)),
        decodability="decodable", bits=8, tagged=False, format="png", notes=["untaggedAssumedSRGB"])
    add("rgb8-p3.png", png(width, height, 2, 8, png_rows(image), [iccp("TR Test P3", p3)]),
        decodability="decodable", bits=8, tagged=True, format="png", profile="TR Test P3", primaries="p3")
    add("rgba8-alpha.png", png(width, height, 6, 8, png_rows(image, alpha=checker_alpha(width, height)), [SRGB_CHUNK]),
        decodability="renderedTransparency", format="png")
    add("rgba8-opaque-alpha.png", png(width, height, 6, 8, png_rows(image, alpha=lambda x, y: 255), [SRGB_CHUNK]),
        decodability="renderedTransparency", format="png")
    add("indexed8.png", png(width, height, 3, 8, [bytes(palette.index(pixel) for pixel in line) for line in image],
                            [SRGB_CHUNK, (b"PLTE", b"".join(bytes(color) for color in palette))]),
        decodability="renderedIndexedColor", format="png")
    add("gray8.png", png(width, height, 0, 8, [bytes(gray_of(pixel) for pixel in line) for line in image], [SRGB_CHUNK]),
        decodability="decodable", bits=8, format="png", gray=True)
    # Decompression bombs. (a) Complete, valid files: a tiny file that really is a 400-megapixel
    # image (1-bit, all black), so ImageIO reads its size and the pixel cap must refuse it.
    add("bomb-20000x20000-1bit.png", png(20000, 20000, 0, 1, None, idat=zero_stream(1 + 2500, 20000)),
        decodability="renderedTooManyPixels", format="png", bomb=True, pixels=400_000_000)
    # (b) A header that declares a huge image with almost no data behind it (ImageIO reads no
    # size from these: refused as unreadable, never decoded).
    add("bomb-60000x60000-nodata.png", png(60000, 60000, 2, 8, None, [SRGB_CHUNK], idat=zlib.compress(b"\0" * 64, 9)),
        decodability="refused", format="png", bomb=True)

    icc_tag = lambda profile: [(34675, 7, list(profile))]
    add("rgb16-srgb.tif", tiff([tiff_page(image, bits=16, extra=icc_tag(srgb))]),
        decodability="decodable", bits=16, tagged=True, format="tiff", profile="TR Test sRGB")
    add("rgb8-untagged.tif", tiff([tiff_page(image)]),
        decodability="decodable", bits=8, tagged=False, format="tiff", notes=["untaggedAssumedSRGB"])
    for orientation in range(1, 9):
        add(f"orientation-{orientation}.tif", tiff([tiff_page(image, extra=icc_tag(srgb) + [(274, 3, [orientation])])]),
            decodability="decodable", bits=8, tagged=True, format="tiff", orientation=orientation)
    add("cmyk8.tif", tiff([tiff_page(image, photometric=5, samples=4, convert=lambda p, x, y: cmyk_of(p), extra=[(332, 3, [1])])]),
        decodability="renderedCMYK", format="tiff")
    add("rgba8-alpha.tif", tiff([tiff_page(image, samples=4, convert=lambda p, x, y: p + (checker_alpha(width, height)(x, y),),
                                           extra=[(338, 3, [2])])]),
        decodability="renderedTransparency", format="tiff")
    add("float32.tif", tiff([tiff_page(image, bits=32, convert=lambda p, x, y: tuple(v / 255.0 for v in p), sample_format=3)]),
        decodability="renderedFloatSamples", format="tiff")
    add("two-pages.tif", tiff([tiff_page(image, extra=icc_tag(srgb)), tiff_page(picture(width // 2, height // 2), extra=icc_tag(srgb))]),
        decodability="decodable", bits=8, tagged=True, format="tiff", notes=["multiImageFirstUsed"], images=2)
    # The Q07.R15 class (an 8 KB TIFF that peaked at 28.9 GB): a complete Deflate-compressed
    # bilevel TIFF of 400 megapixels, and a header that declares 2.5 gigapixels with 192 bytes.
    packed = zero_stream(2500, 20000)
    add("bomb-20000x20000-1bit.tif",
        tiff([{"width": 20000, "height": 20000, "bits": 1, "samples": 1, "photometric": 1, "data": packed, "compression": 8}]),
        decodability="renderedTooManyPixels", format="tiff", bomb=True, pixels=400_000_000)
    bomb_page = tiff_page(picture(8, 8))
    bomb_page.update(width=50000, height=50000)
    add("bomb-50000x50000-nodata.tif", tiff([bomb_page]), decodability="refused", format="tiff", bomb=True)

    add("rgb8-untagged.jpg", jpeg(ycbcr_planes(image), width, height, [JFIF]),
        decodability="decodable", bits=8, tagged=False, format="jpeg", notes=["untaggedAssumedSRGB"], lossy=True)
    add("rgb8-p3.jpg", jpeg(ycbcr_planes(image), width, height, [JFIF] + icc_markers(p3)),
        decodability="decodable", bits=8, tagged=True, format="jpeg", profile="TR Test P3", primaries="p3", lossy=True)
    add("rgb8-srgb-orientation-6.jpg", jpeg(ycbcr_planes(image), width, height, [exif_orientation(6)] + icc_markers(srgb)),
        decodability="decodable", bits=8, tagged=True, format="jpeg", profile="TR Test sRGB", orientation=6, lossy=True)
    add("rgb8-exif-srgb.jpg", jpeg(ycbcr_planes(image), width, height, [exif_color_space(1)]),
        decodability="decodable", bits=8, tagged=True, format="jpeg", lossy=True)
    add("gray8.jpg", jpeg([[[gray_of(pixel) for pixel in line] for line in image]], width, height, [JFIF]),
        decodability="decodable", bits=8, format="jpeg", gray=True, lossy=True)
    add("cmyk8.jpg", jpeg(cmyk_planes(image), width, height, [ADOBE_CMYK]), decodability="renderedCMYK", format="jpeg")
    return files


def expected(files, width=WIDTH, height=HEIGHT):
    return {
        "generator": "Tests/Fixtures/rendered/make_rendered_fixtures.py",
        "width": width, "height": height,
        "patches": {name: list(value) for name, value in PATCHES.items()},
        "patchCenters": {"red": [width // 4 + width // 8, height // 4 + height // 8], "green": [3 * width // 4, height // 4],
                         "blue": [width // 4, 3 * height // 4], "gray": [3 * width // 4, 3 * height // 4],
                         "white": [width // 16, height // 8]},
        "linearRec2020": {
            "srgb": {name: linear_rec2020(value, SRGB) for name, value in PATCHES.items()},
            "p3": {name: linear_rec2020(value, P3) for name, value in PATCHES.items()},
        },
        "orientations": {str(o): oriented_layout(o, width, height) for o in range(1, 9)},
        "files": dict(
            {name: dict(facts, bytes=len(data), sha256=hashlib.sha256(data).hexdigest()) for name, (data, facts) in sorted(files.items())},
            **{name: dict(entry["facts"], bytes=entry["bytes"], sha256=entry["sha256"]) for name, entry in EXTERNAL.items()}),
    }


def write_all(folder, files, document):
    os.makedirs(folder, exist_ok=True)
    for name, (data, _) in files.items():
        with open(os.path.join(folder, name), "wb") as handle:
            handle.write(data)
    with open(os.path.join(folder, "expected.json"), "w", encoding="utf-8") as handle:
        json.dump(document, handle, indent=1, sort_keys=True)
        handle.write("\n")


def large(folder, width, height):
    """The real-use cases at a size worth looking at (S19d-1 RU scenarios; never committed)."""
    if width % 16 or height % 16:
        raise SystemExit("--width and --height must be multiples of 16")
    image = picture(width, height)
    srgb = icc_profile("TR Test sRGB", SRGB)
    files = {
        "synthetic-cmyk.jpg": jpeg(cmyk_planes(image), width, height, [ADOBE_CMYK]),
        "synthetic-alpha.png": png(width, height, 6, 8, png_rows(image, alpha=checker_alpha(width, height)), [SRGB_CHUNK]),
        "synthetic-srgb.jpg": jpeg(ycbcr_planes(image), width, height, [JFIF] + icc_markers(srgb)),
        "synthetic-untagged.jpg": jpeg(ycbcr_planes(image), width, height, [JFIF]),
        "synthetic-16bit.tif": tiff([tiff_page(image, bits=16, extra=[(34675, 7, list(srgb))])]),
        "synthetic-bomb-20000x20000.png": png(20000, 20000, 0, 1, None, idat=zero_stream(1 + 2500, 20000)),
    }
    os.makedirs(folder, exist_ok=True)
    manifest = {"width": width, "height": height, "patches": {k: list(v) for k, v in PATCHES.items()},
                "linearRec2020": {"srgb": {name: linear_rec2020(value, SRGB) for name, value in PATCHES.items()}}, "files": {}}
    for name, data in files.items():
        with open(os.path.join(folder, name), "wb") as handle:
            handle.write(data)
        manifest["files"][name] = {"bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}
    with open(os.path.join(folder, "synthetic-manifest.json"), "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=1, sort_keys=True)
        handle.write("\n")
    return manifest


def measure(folder):
    """The largest image the provider accepts (2^28 pixels, 8-bit gray, all black): tiny on disk."""
    os.makedirs(folder, exist_ok=True)
    name = "large-16000x16000-gray8.png"
    data = png(16000, 16000, 0, 8, None, idat=zero_stream(1 + 16000, 16000))
    with open(os.path.join(folder, name), "wb") as handle:
        handle.write(data)
    return {"written": name, "bytes": len(data), "pixels": 16000 * 16000}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", default=HERE)
    parser.add_argument("--measure")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--large")
    parser.add_argument("--width", type=int, default=1536)
    parser.add_argument("--height", type=int, default=1024)
    args = parser.parse_args()
    if args.measure:
        print(json.dumps(measure(args.measure)))
        return 0
    if args.large:
        manifest = large(args.large, args.width, args.height)
        print(json.dumps({"written": sorted(manifest["files"])}))
        return 0
    files = fixtures()
    document = expected(files)
    if args.check:
        problems = []
        for name, (data, _) in files.items():
            path = os.path.join(args.out, name)
            if not os.path.exists(path) or open(path, "rb").read() != data:
                problems.append(name)
        for name, entry in EXTERNAL.items():
            path = os.path.join(args.out, name)
            if not os.path.exists(path) or hashlib.sha256(open(path, "rb").read()).hexdigest() != entry["sha256"]:
                problems.append(name)
        path = os.path.join(args.out, "expected.json")
        if not os.path.exists(path) or json.load(open(path, encoding="utf-8")) != document:
            problems.append("expected.json")
        print(json.dumps({"result": "FAIL" if problems else "PASS", "differ": problems}))
        return 1 if problems else 0
    write_all(args.out, files, document)
    print(json.dumps({"written": len(files) + 1, "bytes": sum(len(data) for data, _ in files.values())}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
