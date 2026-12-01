#!/usr/bin/env python3
"""Synthetic media writers for the S23c Lightroom fixtures and fuzz seeds. Standard library only.

Everything here is made by the project, from the public JPEG (ITU-T T.81, JFIF 1.02), TIFF 6.0 and
DNG 1.4 specifications. These are not Adobe's format writers, and no byte comes from a real catalog,
preview or photo:

  jpeg(width, height, color_fn)     a baseline JFIF JPEG (SOF0, YCbCr 4:4:4, the Annex K Huffman
                                    tables). Each 8x8 block is one flat color, so only DC
                                    coefficients are coded. Lightroom stores each preview pyramid
                                    level as this kind of plain JPEG file.
  dng(width, height, color_fn, ...) a little-endian DNG 1.4 with one uncompressed LinearRaw RGB main
                                    image in IFD0 (strips or 16x16 tiles). It stands in for a Smart
                                    Preview, which in Lightroom is a lossy DNG of up to 2,560 px.
  tiff_file(...)                    the generic TIFF layout dng() uses. The fuzz seeds use it to
                                    build hostile variants.

Output is deterministic: no timestamps and no randomness.
"""
import struct
import sys

sys.dont_write_bytecode = True

# ---- JPEG ---------------------------------------------------------------------------------------

# ITU-T T.81 Annex K.3: the typical Huffman tables (BITS: code counts per length 1..16; HUFFVAL).
DC_LUMINANCE_BITS = (0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0)
DC_LUMINANCE_VALUES = tuple(range(12))
DC_CHROMINANCE_BITS = (0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0)
DC_CHROMINANCE_VALUES = tuple(range(12))
AC_LUMINANCE_BITS = (0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7D)
AC_LUMINANCE_VALUES = (
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
    0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xA1, 0x08, 0x23, 0x42, 0xB1, 0xC1, 0x15, 0x52, 0xD1, 0xF0,
    0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0A, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2A, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
    0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
    0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7,
    0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3, 0xC4, 0xC5,
    0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA, 0xE1, 0xE2,
    0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF1, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
    0xF9, 0xFA,
)
AC_CHROMINANCE_BITS = (0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77)
AC_CHROMINANCE_VALUES = (
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
    0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xA1, 0xB1, 0xC1, 0x09, 0x23, 0x33, 0x52, 0xF0,
    0x15, 0x62, 0x72, 0xD1, 0x0A, 0x16, 0x24, 0x34, 0xE1, 0x25, 0xF1, 0x17, 0x18, 0x19, 0x1A, 0x26,
    0x27, 0x28, 0x29, 0x2A, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
    0x49, 0x4A, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
    0x69, 0x6A, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7A, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8A, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9A, 0xA2, 0xA3, 0xA4, 0xA5,
    0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xB2, 0xB3, 0xB4, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, 0xBA, 0xC2, 0xC3,
    0xC4, 0xC5, 0xC6, 0xC7, 0xC8, 0xC9, 0xCA, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8, 0xD9, 0xDA,
    0xE2, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, 0xEA, 0xF2, 0xF3, 0xF4, 0xF5, 0xF6, 0xF7, 0xF8,
    0xF9, 0xFA,
)
# Every AC symbol (EOB, ZRL and run/size 0..15 x 1..10) appears exactly once in each AC table.
_AC_SYMBOLS = sorted([0x00, 0xF0] + [run << 4 | size for run in range(16) for size in range(1, 11)])
assert sorted(AC_LUMINANCE_VALUES) == _AC_SYMBOLS and sum(AC_LUMINANCE_BITS) == 162
assert sorted(AC_CHROMINANCE_VALUES) == _AC_SYMBOLS and sum(AC_CHROMINANCE_BITS) == 162
assert sum(DC_LUMINANCE_BITS) == 12 and sum(DC_CHROMINANCE_BITS) == 12

# One quantization table for all three components. The DC step is 8, so a flat block of sample v
# codes the quantized DC value v - 128 and decodes back to v exactly. AC steps are never used.
QUANTIZATION = (8,) + (16,) * 63


def _codes(bits, values):
    """Canonical Huffman codes (T.81 Annex C): symbol -> (code, length)."""
    codes, code, index = {}, 0, 0
    for length in range(1, 17):
        for _ in range(bits[length - 1]):
            codes[values[index]] = (code, length)
            code += 1
            index += 1
        code <<= 1
    return codes


_DC_CODES = (_codes(DC_LUMINANCE_BITS, DC_LUMINANCE_VALUES), _codes(DC_CHROMINANCE_BITS, DC_CHROMINANCE_VALUES))
_AC_CODES = (_codes(AC_LUMINANCE_BITS, AC_LUMINANCE_VALUES), _codes(AC_CHROMINANCE_BITS, AC_CHROMINANCE_VALUES))


class _BitWriter:
    def __init__(self):
        self.out = bytearray()
        self.accumulator = 0
        self.count = 0

    def write(self, value, length):
        for shift in range(length - 1, -1, -1):
            self.accumulator = (self.accumulator << 1) | ((value >> shift) & 1)
            self.count += 1
            if self.count == 8:
                self._emit()

    def _emit(self):
        self.out.append(self.accumulator)
        if self.accumulator == 0xFF:
            self.out.append(0x00)          # byte stuffing
        self.accumulator = 0
        self.count = 0

    def flush(self):
        """Pads the last byte with 1-bits (T.81 F.1.2.3)."""
        if self.count:
            self.write((1 << (8 - self.count)) - 1, 8 - self.count)


def _segment(marker, payload):
    return bytes((0xFF, marker)) + struct.pack(">H", len(payload) + 2) + bytes(payload)


def _ycbcr(rgb):
    r, g, b = (max(0, min(255, int(c))) for c in rgb)
    clamp = lambda value: max(0, min(255, int(value + 0.5) if value >= 0 else 0))  # noqa: E731
    y = clamp(0.299 * r + 0.587 * g + 0.114 * b)
    cb = clamp(-0.168736 * r - 0.331264 * g + 0.5 * b + 128)
    cr = clamp(0.5 * r - 0.418688 * g - 0.081312 * b + 128)
    return y, cb, cr


def jpeg_parts(width, height, color_fn, restart_interval=0):
    """The pieces of jpeg() for seed builders: (header segments before the scan, each a whole
    marker segment as bytes; the scan: its SOS segment followed by the entropy-coded data). The
    file is SOI + segments + scan + EOI."""
    if width < 1 or height < 1 or width > 65535 or height > 65535:
        raise ValueError("JPEG sides must be 1...65535")
    app0 = _segment(0xE0, b"JFIF\x00" + bytes((1, 2, 0)) + struct.pack(">HH", 1, 1) + bytes((0, 0)))
    dqt = _segment(0xDB, bytes((0x00,)) + bytes(QUANTIZATION))
    sof0 = _segment(0xC0, bytes((8,)) + struct.pack(">HH", height, width) + bytes((3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0)))
    dht = _segment(0xC4, b"".join(
        bytes((table_class << 4 | table_id,)) + bytes(bits) + bytes(values)
        for table_class, table_id, bits, values in (
            (0, 0, DC_LUMINANCE_BITS, DC_LUMINANCE_VALUES), (1, 0, AC_LUMINANCE_BITS, AC_LUMINANCE_VALUES),
            (0, 1, DC_CHROMINANCE_BITS, DC_CHROMINANCE_VALUES), (1, 1, AC_CHROMINANCE_BITS, AC_CHROMINANCE_VALUES))))
    segments = [app0, dqt, sof0, dht]
    if restart_interval:
        segments.append(_segment(0xDD, struct.pack(">H", restart_interval)))
    sos = _segment(0xDA, bytes((3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0)))

    blocks_across, blocks_down = (width + 7) // 8, (height + 7) // 8
    writer = _BitWriter()
    entropy = bytearray()
    predictors = [0, 0, 0]
    mcus = blocks_across * blocks_down
    restarts = 0
    for index in range(mcus):
        block_y, block_x = divmod(index, blocks_across)
        for component, sample in enumerate(_ycbcr(color_fn(block_x, block_y))):
            table = 0 if component == 0 else 1
            value = sample - 128
            difference = value - predictors[component]
            predictors[component] = value
            size = abs(difference).bit_length()
            code, length = _DC_CODES[table][size]
            writer.write(code, length)
            if size:
                writer.write(difference if difference > 0 else difference + (1 << size) - 1, size)
            code, length = _AC_CODES[table][0x00]   # EOB: all 63 AC coefficients are zero
            writer.write(code, length)
        if restart_interval and (index + 1) % restart_interval == 0 and index + 1 < mcus:
            writer.flush()
            entropy += writer.out
            writer.out = bytearray()
            entropy += bytes((0xFF, 0xD0 + restarts % 8))
            restarts += 1
            predictors = [0, 0, 0]
    writer.flush()
    entropy += writer.out
    return segments, sos + bytes(entropy)


def jpeg(width, height, color_fn, restart_interval=0):
    """A baseline JFIF JPEG of `width` x `height` (any size of at least 1 px; partial blocks are
    padded). `color_fn(block_x, block_y) -> (r, g, b)` (0...255) gives each 8x8 block's flat color.
    Synthetic and project-made."""
    segments, scan = jpeg_parts(width, height, color_fn, restart_interval)
    return b"\xFF\xD8" + b"".join(segments) + scan + b"\xFF\xD9"


# ---- TIFF / DNG ---------------------------------------------------------------------------------

BYTE, ASCII, SHORT, LONG, RATIONAL, UNDEFINED, SRATIONAL, IFD = 1, 2, 3, 4, 5, 7, 10, 13
TYPE_SIZES = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4}


class Ref:
    """An offset resolved at layout time: Ref("block", i) is data block i, Ref("ifd", i) IFD i."""

    def __init__(self, kind, index):
        self.kind = kind
        self.index = index


def block(index):
    return Ref("block", index)


def ifd(index):
    return Ref("ifd", index)


def _encode(entry, little, resolve):
    """(count, value bytes) of one entry (tag, type, values[, count])."""
    tag, kind, values = entry[0], entry[1], entry[2]
    order = "<" if little else ">"
    if kind not in TYPE_SIZES:                       # an unknown type: raw bytes, explicit count
        return entry[3], bytes(values)
    if kind in (1, 2, 6, 7):
        data = bytes(values)
        return (entry[3] if len(entry) > 3 else len(data)), data
    formats = {3: "H", 4: "I", 8: "h", 9: "i", 11: "f", 12: "d", 13: "I"}
    if kind in formats:
        data = b"".join(struct.pack(order + formats[kind], resolve(value)) for value in values)
    else:                                            # RATIONAL / SRATIONAL pairs
        pair = "II" if kind == RATIONAL else "ii"
        data = b"".join(struct.pack(order + pair, numerator, denominator) for numerator, denominator in values)
    return (entry[3] if len(entry) > 3 else len(values)), data


def _payload_size(entry):
    tag, kind, values = entry[0], entry[1], entry[2]
    if kind not in TYPE_SIZES or kind in (1, 2, 6, 7):
        return len(bytes(values))
    return len(values) * TYPE_SIZES[kind]


def tiff_file(ifds, blocks, little=True, next_ifd=None, sort=True, magic=42):
    """A classic TIFF file: the header, then each IFD (in list order, IFD0 first) followed by its
    values larger than 4 bytes (each at an even offset), then the data blocks (each at an even
    offset). An IFD is a list of entries (tag, type, values[, count]); values may hold Ref()s.
    `next_ifd` maps an IFD's index to the index of the IFD chained after it (absent: 0). Entries are sorted by tag
    (stable, so a duplicated tag stays duplicated) unless `sort` is False."""
    ifds = [sorted(entries, key=lambda e: e[0]) if sort else list(entries) for entries in ifds]
    offsets, position = [], 8
    for entries in ifds:
        offsets.append(position)
        position += 2 + 12 * len(entries) + 4
        for entry in entries:
            size = _payload_size(entry)
            if size > 4:
                position += size + (size & 1)
    block_offsets = []
    for data in blocks:
        position += position & 1
        block_offsets.append(position)
        position += len(data)

    def resolve(value):
        if isinstance(value, Ref):
            return block_offsets[value.index] if value.kind == "block" else offsets[value.index]
        return value

    order = "<" if little else ">"
    out = bytearray(b"II" if little else b"MM")
    out += struct.pack(order + "HI", magic, offsets[0] if ifds else 0)
    for index, entries in enumerate(ifds):
        assert len(out) == offsets[index]
        overflow = bytearray()
        overflow_start = offsets[index] + 2 + 12 * len(entries) + 4
        table = bytearray(struct.pack(order + "H", len(entries)))
        for entry in entries:
            count, data = _encode(entry, little, resolve)
            if len(data) <= 4:
                field = data + bytes(4 - len(data))
            else:
                field = struct.pack(order + "I", overflow_start + len(overflow))
                overflow += data
                if len(data) & 1:
                    overflow.append(0)
            table += struct.pack(order + "HHI", entry[0], entry[1], count) + field
        following = (next_ifd or {}).get(index)
        table +=struct.pack(order + "I", offsets[following] if following is not None else 0)
        out += table + overflow
    for offset, data in zip(block_offsets, blocks):
        out += bytes(offset - len(out))
        out += data
    assert len(out) == position
    return bytes(out)


# XYZ (D65) -> linear sRGB: the inverse of IEC 61966-2-1's sRGB -> XYZ matrix. A camera whose
# native space is linear sRGB has this as its ColorMatrix1 under D65.
XYZ_TO_SRGB = ((3.2404542, -1.5371385, -0.4985314), (-0.9692660, 1.8760108, 0.0415560), (0.0556434, -0.2040259, 1.0572252))


def _pixels(width, height, color_fn, bits, little, x0=0, y0=0, columns=None, rows=None):
    columns = width if columns is None else columns
    rows = height if rows is None else rows
    maximum = (1 << bits) - 1
    sample = (lambda v: bytes((v,))) if bits == 8 else (lambda v: struct.pack("<H" if little else ">H", v))  # noqa: E731
    out = bytearray()
    for y in range(y0, y0 + rows):
        for x in range(x0, x0 + columns):
            if x < width and y < height:
                for channel in color_fn(x, y):
                    out += sample(max(0, min(255, int(channel))) * maximum // 255)
            else:
                out += sample(0) * 3          # tile padding
    return bytes(out)


def dng_parts(width, height, color_fn, camera_model="Synthetic SP", tiled=False, bits=16, little=True, tile_size=16):
    """(IFD0 entries, data blocks) of dng(), for seed builders that change single entries."""
    if bits not in (8, 16):
        raise ValueError("bits must be 8 or 16")
    if width < 1 or height < 1:
        raise ValueError("sides must be at least 1")
    entries = [
        (254, LONG, [0]),
        (256, LONG, [width]),
        (257, LONG, [height]),
        (258, SHORT, [bits] * 3),
        (259, SHORT, [1]),
        (262, SHORT, [34892]),
        (274, SHORT, [1]),
        (277, SHORT, [3]),
        (284, SHORT, [1]),
        (50706, BYTE, [1, 4, 0, 0]),
        (50707, BYTE, [1, 1, 0, 0]),
        (50708, ASCII, camera_model.encode("ascii") + b"\x00"),
        (50714, SHORT, [0, 0, 0]),
        (50717, LONG, [(1 << bits) - 1] * 3),
        (50721, SRATIONAL, [(int(round(value * 10000)), 10000) for row in XYZ_TO_SRGB for value in row]),
        (50728, RATIONAL, [(1, 1)] * 3),
        (50778, SHORT, [21]),
    ]
    blocks = []
    if tiled:
        across, down = (width + tile_size - 1) // tile_size, (height + tile_size - 1) // tile_size
        for tile_y in range(down):
            for tile_x in range(across):
                blocks.append(_pixels(width, height, color_fn, bits, little, tile_x * tile_size, tile_y * tile_size, tile_size, tile_size))
        entries += [(322, SHORT, [tile_size]), (323, SHORT, [tile_size]),
                    (324, LONG, [block(index) for index in range(len(blocks))]), (325, LONG, [len(data) for data in blocks])]
    else:
        blocks.append(_pixels(width, height, color_fn, bits, little))
        entries += [(273, LONG, [block(0)]), (278, LONG, [height]), (279, LONG, [len(blocks[0])])]
    return entries, blocks


def dng(width, height, color_fn, camera_model="Synthetic SP", tiled=False, bits=16, little=True):
    """A DNG 1.4 whose IFD0 is an uncompressed LinearRaw RGB main image (`bits` 8 or 16 per
    sample; one strip, or 16x16 tiles with `tiled`). `color_fn(x, y) -> (r, g, b)` (0...255) gives
    each pixel, scaled to the white level. ColorMatrix1 is XYZ -> linear sRGB under D65
    (CalibrationIlluminant1 21) and AsShotNeutral is 1, 1, 1, so the camera space is linear sRGB.
    Little-endian unless `little` is False. Synthetic and project-made."""
    entries, blocks = dng_parts(width, height, color_fn, camera_model, tiled, bits, little)
    return tiff_file([entries], blocks, little=little)
