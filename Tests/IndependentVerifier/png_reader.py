#!/usr/bin/env python3
"""A standard-library PNG reader for the S21a export verifier (brief section 6.5).

Independent of ImageIO and of libpng: the chunk walk, CRC check, `zlib` inflate and the five
scanline filters are implemented here from the PNG specification (ISO/IEC 15948).

  facts(path)                 structure: IHDR (size, bit depth, color type, interlace), every chunk
                              name in order with a CRC verdict, `iCCP` (profile name and the inflated
                              ICC bytes), `sRGB`, `cICP`, `gAMA`, `cHRM`, `pHYs`, `eXIf`, `iTXt`/`tEXt`/`zTXt` keys
  rows(path, first, count)    decoded samples of rows [first, first + count) as a list of
                              `bytes` (8-bit) or big-endian 16-bit `bytes`, 3 samples per pixel

Only what the app writes is accepted: color type 2 (truecolor RGB), 8 or 16 bits, not interlaced.
A palette (`PLTE`), alpha (`tRNS`, color types 4 and 6), grayscale or Adam7 is refused with
`PNGError`: an export must never be any of those. Decoding rows needs every row above them (the
filters reference the previous row), so `rows` unfilters from the top; a verifier that wants a
full 32 MP frame exactly uses a top strip here and a second full decoder elsewhere, and says so.

  png_reader.py <file> …      prints one JSON object per file (without pixel data)
"""

import json
import struct
import sys
import zlib

sys.dont_write_bytecode = True

SIGNATURE = b"\x89PNG\r\n\x1a\n"
MAX_CHUNKS = 1_000_000
MAX_ICC_BYTES = 16 << 20


class PNGError(Exception):
    pass


def chunks(data):
    """Yields (type, payload, crc_ok) of every chunk; raises on a malformed file."""
    if data[:8] != SIGNATURE:
        raise PNGError("not a PNG (signature)")
    offset = 8
    count = 0
    while offset < len(data):
        if offset + 12 > len(data):
            raise PNGError("truncated chunk header")
        length, kind = struct.unpack(">I4s", data[offset:offset + 8])
        if offset + 12 + length > len(data):
            raise PNGError("chunk longer than the file")
        payload = data[offset + 8:offset + 8 + length]
        crc = struct.unpack(">I", data[offset + 8 + length:offset + 12 + length])[0]
        count += 1
        if count > MAX_CHUNKS:
            raise PNGError("too many chunks")
        yield kind.decode("latin-1"), payload, zlib.crc32(kind + payload) & 0xFFFFFFFF == crc
        offset += 12 + length
        if kind == b"IEND":
            break
    if offset != len(data):
        raise PNGError("bytes after IEND")


def facts(path):
    with open(path, "rb") as handle:
        data = handle.read()
    result = {"chunks": [], "crcFailures": [], "idatBytes": 0, "icc": None, "iccName": None, "srgbIntent": None, "gamma": None,
              "chrm": None, "cicp": None, "phys": None, "exifBytes": None, "textKeys": [], "xmpBytes": None, "palette": False, "transparency": False}
    header = None
    for name, payload, crc_ok in chunks(data):
        result["chunks"].append(name)
        if not crc_ok:
            result["crcFailures"].append(name)
        if name == "IHDR":
            if len(payload) != 13:
                raise PNGError("IHDR length")
            width, height, depth, color, compression, filter_method, interlace = struct.unpack(">IIBBBBB", payload)
            header = {"width": width, "height": height, "bitDepth": depth, "colorType": color, "compression": compression,
                      "filter": filter_method, "interlace": interlace}
        elif name == "IDAT":
            result["idatBytes"] += len(payload)
        elif name == "PLTE":
            result["palette"] = True
        elif name == "tRNS":
            result["transparency"] = True
        elif name == "iCCP":
            end = payload.index(b"\0")
            result["iccName"] = payload[:end].decode("latin-1")
            if payload[end + 1] != 0:
                raise PNGError("iCCP compression method")
            inflater = zlib.decompressobj()
            icc = inflater.decompress(payload[end + 2:], MAX_ICC_BYTES)
            if inflater.unconsumed_tail:
                raise PNGError("iCCP profile over 16 MiB")
            result["icc"] = icc
        elif name == "sRGB":
            result["srgbIntent"] = payload[0]
        elif name == "cICP" and len(payload) == 4:
            result["cicp"] = {"primaries": payload[0], "transfer": payload[1], "matrix": payload[2], "fullRange": payload[3]}
        elif name == "gAMA":
            result["gamma"] = struct.unpack(">I", payload)[0] / 100000
        elif name == "cHRM":
            result["chrm"] = [value / 100000 for value in struct.unpack(">8I", payload)]
        elif name == "pHYs":
            x, y, unit = struct.unpack(">IIB", payload)
            result["phys"] = {"x": x, "y": y, "unit": unit, "ppi": round(x * 0.0254, 3) if unit == 1 else None}
        elif name == "eXIf":
            result["exifBytes"] = len(payload)
            result["exif"] = payload
        elif name in ("tEXt", "zTXt", "iTXt"):
            key = payload.split(b"\0", 1)[0].decode("latin-1")
            result["textKeys"].append(key)
            if name == "iTXt" and key == "XML:com.adobe.xmp":
                rest = payload.split(b"\0", 1)[1]
                compressed = rest[0]
                body = rest[2:].split(b"\0", 2)[2]
                xmp = zlib.decompress(body) if compressed else body
                result["xmpBytes"] = len(xmp)
                result["xmp"] = xmp
    if header is None or result["chunks"][0] != "IHDR":
        raise PNGError("IHDR is not the first chunk")
    if result["chunks"][-1] != "IEND":
        raise PNGError("no IEND")
    result.update(header)
    return result


def _paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def rows(path, first=0, count=None):
    """Decoded rows [first, first + count): each a `bytes` of width × 3 × (bitDepth / 8) samples."""
    with open(path, "rb") as handle:
        data = handle.read()
    header = None
    idat = []
    for name, payload, _ in chunks(data):
        if name == "IHDR":
            header = struct.unpack(">IIBBBBB", payload)
        elif name == "IDAT":
            idat.append(payload)
        elif name in ("PLTE", "tRNS"):
            raise PNGError(f"{name} present: not an opaque truecolor export")
    width, height, depth, color, compression, filter_method, interlace = header
    if color != 2 or depth not in (8, 16) or interlace != 0 or compression != 0 or filter_method != 0:
        raise PNGError(f"unsupported PNG layout: color type {color}, depth {depth}, interlace {interlace}")
    bpp = 3 * depth // 8
    stride = width * bpp
    last = height if count is None else min(height, first + count)
    inflater = zlib.decompressobj()
    stream = b"".join(idat)
    need = last * (stride + 1)
    raw = inflater.decompress(stream, need)
    if len(raw) < need:
        raise PNGError("IDAT ends before the requested rows")
    out = []
    previous = bytearray(stride)
    for y in range(last):
        start = y * (stride + 1)
        kind = raw[start]
        line = bytearray(raw[start + 1:start + 1 + stride])
        if kind == 1:
            for x in range(bpp, stride):
                line[x] = (line[x] + line[x - bpp]) & 0xFF
        elif kind == 2:
            for x in range(stride):
                line[x] = (line[x] + previous[x]) & 0xFF
        elif kind == 3:
            for x in range(stride):
                left = line[x - bpp] if x >= bpp else 0
                line[x] = (line[x] + ((left + previous[x]) >> 1)) & 0xFF
        elif kind == 4:
            for x in range(stride):
                left = line[x - bpp] if x >= bpp else 0
                upper_left = previous[x - bpp] if x >= bpp else 0
                line[x] = (line[x] + _paeth(left, previous[x], upper_left)) & 0xFF
        elif kind != 0:
            raise PNGError(f"filter type {kind}")
        if y >= first:
            out.append(bytes(line))
        previous = line
    return {"width": width, "height": height, "bitDepth": depth, "first": first, "rows": out}


if __name__ == "__main__":
    status = 0
    for name in sys.argv[1:]:
        try:
            result = facts(name)
            for key in ("icc", "exif", "xmp"):
                if result.get(key) is not None:
                    result[key + "Length"] = len(result.pop(key))
        except (PNGError, OSError, ValueError, struct.error, zlib.error, IndexError) as error:
            result = {"error": f"{type(error).__name__}: {error}"}
            status = 1
        result["file"] = name.rsplit("/", 1)[-1]
        print(json.dumps(result, sort_keys=True, default=str))
    sys.exit(status)
