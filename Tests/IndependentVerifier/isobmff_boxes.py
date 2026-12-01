#!/usr/bin/env python3
"""Independent container readers for the S21a export verifier (brief section 6.5; standard library only).

Written from the public specifications, separately from the app's Swift reader
(`PhotoParsers/Containers/ISOBMFFImageFacts.swift`), so the two can disagree:

* **HEIF / AVIF** (ISO/IEC 14496-12, 23008-12; AV1-ISOBMFF, AVIF): `ftyp` brands; the `meta` box's
  `pitm`, `iinf`, `ipco` and `ipma`; per item its type and its properties `ispe` (size), `pixi`
  (bits per channel), `colr` (`nclx` triple or an ICC profile), `av1C` / `hvcC` (the coded bit
  depth and chroma format), `irot`, `imir`; Exif and XMP items by type.
* **JPEG XL** (ISO/IEC 18181-1/-2): the container boxes (`Exif`, `xml `, `brob`, `jxlc`/`jxlp`, `jxll`)
  and the codestream's `SizeHeader` and `ImageMetadata` (bit depth, orientation, `xyb_encoded`,
  the enumerated color encoding or "ICC follows"), read with an LSB-first bit reader. It does not
  decode pixels: that is `djxl` (stated as not independent of libjxl) and ImageIO in another process.
* **ICC**: class, color space, description, the rXYZ/gXYZ/bXYZ colorants and the TRC kind, for V160.

Every reader is bounded by the buffer it is given and raises `ContainerError` with a fixed phrase;
nothing here trusts a length field beyond the end of its parent.

  isobmff_boxes.py <file> …      prints one JSON object per file
"""

import hashlib
import json
import struct
import sys

sys.dont_write_bytecode = True

MAX_BOXES = 100_000
MAX_DEPTH = 8


class ContainerError(Exception):
    pass


def _need(buffer, start, count, what):
    if start < 0 or count < 0 or start + count > len(buffer):
        raise ContainerError(f"truncated {what}")
    return buffer[start:start + count]


def iter_boxes(buffer, start, end):
    """Yields (type bytes, payload start, payload end) of the boxes in [start, end)."""
    offset = start
    seen = 0
    while offset + 8 <= end:
        size, kind = struct.unpack(">I4s", buffer[offset:offset + 8])
        header = 8
        if size == 1:
            if offset + 16 > end:
                raise ContainerError("truncated large box header")
            size = struct.unpack(">Q", buffer[offset + 8:offset + 16])[0]
            header = 16
        elif size == 0:
            size = end - offset
        if size < header or offset + size > end:
            raise ContainerError("box size outside its parent")
        seen += 1
        if seen > MAX_BOXES:
            raise ContainerError("too many boxes")
        yield kind, offset + header, offset + size
        offset += size
    if offset != end:
        raise ContainerError("bytes after the last box")


# ---- ICC ----------------------------------------------------------------------------------------

def icc_facts(icc):
    """Class, space, description, colorants (PCS XYZ, D50) and TRC kinds of an ICC profile."""
    if len(icc) < 132:
        return {"valid": False}
    facts = {"valid": True, "bytes": len(icc), "sha256": hashlib.sha256(icc).hexdigest(),
             "class": icc[12:16].decode("latin-1"), "space": icc[16:20].decode("latin-1"), "pcs": icc[20:24].decode("latin-1"),
             "version": f"{icc[8]}.{icc[9] >> 4}", "description": None, "colorants": {}, "trc": {}}
    count = struct.unpack(">I", icc[128:132])[0]
    if count > 512 or 132 + 12 * count > len(icc):
        return {"valid": False}
    for index in range(count):
        tag, offset, size = struct.unpack(">4sII", icc[132 + 12 * index:144 + 12 * index])
        if offset + size > len(icc):
            return {"valid": False}
        body = icc[offset:offset + size]
        name = tag.decode("latin-1")
        if tag == b"desc":
            if body[:4] == b"desc" and len(body) >= 12:
                length = struct.unpack(">I", body[8:12])[0]
                facts["description"] = body[12:12 + length].rstrip(b"\0").decode("latin-1", "replace")
            elif body[:4] == b"mluc" and len(body) >= 28:
                records = struct.unpack(">I", body[8:12])[0]
                if records:
                    length, start = struct.unpack(">II", body[20:28])
                    facts["description"] = body[start:start + length].decode("utf-16-be", "replace")
        elif tag in (b"rXYZ", b"gXYZ", b"bXYZ", b"wtpt") and body[:4] == b"XYZ " and len(body) >= 20:
            facts["colorants"][name] = [value / 65536.0 for value in struct.unpack(">iii", body[8:20])]
        elif tag in (b"rTRC", b"gTRC", b"bTRC"):
            if body[:4] == b"para" and len(body) >= 12:
                kind = struct.unpack(">H", body[8:10])[0]
                counts = {0: 1, 1: 3, 2: 4, 3: 5, 4: 7}.get(kind, 0)
                values = [v / 65536.0 for v in struct.unpack(f">{counts}i", body[12:12 + 4 * counts])] if len(body) >= 12 + 4 * counts else []
                facts["trc"][name] = {"type": "para", "function": kind, "parameters": values}
            elif body[:4] == b"curv" and len(body) >= 12:
                entries = struct.unpack(">I", body[8:12])[0]
                if entries == 0:
                    facts["trc"][name] = {"type": "curv", "gamma": 1.0}
                elif entries == 1 and len(body) >= 14:
                    facts["trc"][name] = {"type": "curv", "gamma": struct.unpack(">H", body[12:14])[0] / 256.0}
                else:
                    # Lease 12: the sampled curve itself (u16 / 65535), so a checker can compare it with the space's curve
                    # (macOS 27's sRGB profile is the HP sRGB IEC61966-2.1 v2.1 profile with 1,024-entry tables).
                    table = list(struct.unpack(f">{entries}H", body[12:12 + 2 * entries])) if len(body) >= 12 + 2 * entries else []
                    facts["trc"][name] = {"type": "curv", "entries": entries, "table": [v / 65535.0 for v in table]}
    return facts


# ---- HEIF / AVIF --------------------------------------------------------------------------------

def _av1c(payload):
    if len(payload) < 4 or payload[0] != 0x81:
        raise ContainerError("av1C marker/version")
    high, twelve, mono = (payload[2] >> 6) & 1, (payload[2] >> 5) & 1, (payload[2] >> 4) & 1
    sub_x, sub_y = (payload[2] >> 3) & 1, (payload[2] >> 2) & 1
    depth = 12 if (high and twelve) else (10 if high else 8)
    chroma = "4:0:0" if mono else ("4:2:0" if (sub_x and sub_y) else ("4:2:2" if sub_x else "4:4:4"))
    return {"profile": payload[1] >> 5, "level": payload[1] & 31, "bitDepth": depth, "chroma": chroma}


def _hvcc(payload):
    if len(payload) < 23:
        raise ContainerError("hvcC too short")
    chroma = {0: "4:0:0", 1: "4:2:0", 2: "4:2:2", 3: "4:4:4"}[payload[16] & 3]
    return {"profile": payload[1] & 31, "bitDepth": (payload[17] & 7) + 8, "bitDepthChroma": (payload[18] & 7) + 8, "chroma": chroma}


def _property(kind, buffer, start, end):
    payload = buffer[start:end]
    name = kind.decode("latin-1")
    if kind == b"ispe":
        width, height = struct.unpack(">II", _need(payload, 4, 8, "ispe"))
        return {"type": name, "width": width, "height": height}
    if kind == b"pixi":
        channels = _need(payload, 4, 1, "pixi")[0]
        return {"type": name, "bits": list(_need(payload, 5, channels, "pixi"))}
    if kind == b"colr":
        colour_type = _need(payload, 0, 4, "colr")
        if colour_type == b"nclx":
            primaries, transfer, matrix = struct.unpack(">HHH", _need(payload, 4, 6, "colr nclx"))
            return {"type": name, "colour": "nclx", "primaries": primaries, "transfer": transfer, "matrix": matrix,
                    "fullRange": _need(payload, 10, 1, "colr nclx")[0] >> 7}
        if colour_type in (b"prof", b"rICC"):
            return {"type": name, "colour": colour_type.decode(), "icc": icc_facts(payload[4:])}
        return {"type": name, "colour": colour_type.decode("latin-1", "replace")}
    if kind == b"av1C":
        return {"type": name, **_av1c(payload)}
    if kind == b"hvcC":
        return {"type": name, **_hvcc(payload)}
    if kind == b"irot":
        return {"type": name, "angle": _need(payload, 0, 1, "irot")[0] & 3}
    if kind == b"imir":
        return {"type": name, "axis": _need(payload, 0, 1, "imir")[0] & 1}
    return {"type": name}


def heif_facts(buffer):
    """Facts of a HEIF/AVIF file: brands, items, and the primary item's properties."""
    facts = {"container": "isobmff", "brands": [], "primaryItem": None, "items": {}, "properties": [], "associations": {},
             "topLevel": []}
    meta = None
    for kind, start, end in iter_boxes(buffer, 0, len(buffer)):
        if not facts["topLevel"] and kind != b"ftyp":
            raise ContainerError("the file does not start with ftyp")
        facts["topLevel"].append(kind.decode("latin-1"))
        if kind == b"ftyp":
            payload = buffer[start:end]
            facts["brands"] = [payload[0:4].decode("latin-1")] + [payload[i:i + 4].decode("latin-1") for i in range(8, len(payload) - 3, 4)]
        elif kind == b"meta" and meta is None:
            meta = (start + 4, end)  # FullBox
    if meta is None:
        raise ContainerError("no meta box")
    for kind, start, end in iter_boxes(buffer, meta[0], meta[1]):
        if kind == b"pitm":
            version = buffer[start]
            facts["primaryItem"] = struct.unpack(">H" if version == 0 else ">I", _need(buffer, start + 4, 2 if version == 0 else 4, "pitm"))[0]
        elif kind == b"iinf":
            version = buffer[start]
            first = start + 4 + (2 if version == 0 else 4)
            for inner, s, e in iter_boxes(buffer, first, end):
                if inner != b"infe":
                    continue
                v = buffer[s]
                if v < 2:
                    continue
                if v == 2:
                    item_id, type_at = struct.unpack(">H", buffer[s + 4:s + 6])[0], s + 8
                else:
                    item_id, type_at = struct.unpack(">I", buffer[s + 4:s + 8])[0], s + 10
                item_type = buffer[type_at:type_at + 4].decode("latin-1")
                rest = buffer[type_at + 4:e].split(b"\0")
                entry = {"type": item_type}
                if item_type == "mime" and len(rest) > 1:
                    entry["contentType"] = rest[1].decode("latin-1", "replace")
                facts["items"][item_id] = entry
        elif kind == b"iprp":
            for inner, s, e in iter_boxes(buffer, start, end):
                if inner == b"ipco":
                    for prop, ps, pe in iter_boxes(buffer, s, e):
                        facts["properties"].append(_property(prop, buffer, ps, pe))
                elif inner == b"ipma":
                    version, flags = buffer[s], struct.unpack(">I", b"\0" + buffer[s + 1:s + 4])[0]
                    at = s + 4
                    entries = struct.unpack(">I", _need(buffer, at, 4, "ipma"))[0]
                    at += 4
                    for _ in range(entries):
                        if version < 1:
                            item_id = struct.unpack(">H", _need(buffer, at, 2, "ipma"))[0]
                            at += 2
                        else:
                            item_id = struct.unpack(">I", _need(buffer, at, 4, "ipma"))[0]
                            at += 4
                        count = _need(buffer, at, 1, "ipma")[0]
                        at += 1
                        indices = []
                        for _ in range(count):
                            if flags & 1:
                                value = struct.unpack(">H", _need(buffer, at, 2, "ipma"))[0]
                                at += 2
                                indices.append(value & 0x7FFF)
                            else:
                                value = _need(buffer, at, 1, "ipma")[0]
                                at += 1
                                indices.append(value & 0x7F)
                        facts["associations"].setdefault(item_id, []).extend(indices)
    primary = facts["primaryItem"]
    if primary is None:
        raise ContainerError("no primary item")
    indices = facts["associations"].get(primary, [])
    if any(not 0 < i <= len(facts["properties"]) for i in indices):
        raise ContainerError("a property association points outside ipco")
    own = [facts["properties"][i - 1] for i in indices]
    facts["primary"] = {
        "type": facts["items"].get(primary, {}).get("type"),
        "ispe": next(({"width": p["width"], "height": p["height"]} for p in own if p["type"] == "ispe"), None),
        "pixi": next((p["bits"] for p in own if p["type"] == "pixi"), None),
        "colr": [p for p in own if p["type"] == "colr"],
        "irot": [p["angle"] for p in own if p["type"] == "irot"],
        "imir": [p["axis"] for p in own if p["type"] == "imir"],
    }
    codec = [p for p in facts["properties"] if p["type"] in ("av1C", "hvcC")]
    facts["codec"] = {"type": codec[0]["type"] if codec else None,
                      "bitDepths": sorted({p["bitDepth"] for p in codec}), "chroma": sorted({p["chroma"] for p in codec})}
    facts["allIrot"] = [p["angle"] for p in facts["properties"] if p["type"] == "irot"]
    facts["exifItems"] = sum(1 for item in facts["items"].values() if item["type"] == "Exif")
    facts["xmpItems"] = sum(1 for item in facts["items"].values() if item["type"] == "mime" and "rdf+xml" in item.get("contentType", ""))
    return facts


# ---- JPEG XL ------------------------------------------------------------------------------------

JXL_CONTAINER_SIGNATURE = b"\x00\x00\x00\x0cJXL \r\n\x87\n"


class BitReader:
    """LSB-first bit reader (ISO/IEC 18181-1 B.2.1)."""

    def __init__(self, data):
        self.data = data
        self.position = 0

    def bits(self, count):
        value = 0
        for index in range(count):
            byte = self.position >> 3
            if byte >= len(self.data):
                raise ContainerError("truncated JPEG XL header")
            value |= ((self.data[byte] >> (self.position & 7)) & 1) << index
            self.position += 1
        return value

    def bool(self):
        return self.bits(1) == 1

    def u32(self, *distributions):
        """U32(d0, d1, d2, d3): each d is a constant int or (offset, bits)."""
        choice = distributions[self.bits(2)]
        if isinstance(choice, tuple):
            return choice[0] + self.bits(choice[1])
        return choice

    def enum(self):
        return self.u32(0, 1, (2, 4), (18, 6))

    def u64(self):
        selector = self.bits(2)
        if selector == 0:
            return 0
        if selector == 1:
            return 1 + self.bits(4)
        if selector == 2:
            return 17 + self.bits(8)
        value = self.bits(12)
        shift = 12
        while self.bool():
            if shift == 60:
                value |= self.bits(4) << shift
                break
            value |= self.bits(8) << shift
            shift += 8
        return value


RATIOS = {1: (1, 1), 2: (12, 10), 3: (4, 3), 4: (3, 2), 5: (16, 9), 6: (5, 4), 7: (2, 1)}
JXL_PRIMARIES = {1: "srgb", 2: "custom", 9: "bt2100", 11: "p3"}
JXL_TRANSFER = {1: "bt709", 2: "unknown", 8: "linear", 13: "srgb", 16: "pq", 17: "dci", 18: "hlg"}
JXL_WHITE = {1: "d65", 2: "custom", 10: "e", 11: "dci"}


def _size_header(reader):
    small = reader.bool()
    if small:
        height = (reader.bits(5) + 1) * 8
    else:
        height = reader.u32((1, 9), (1, 13), (1, 18), (1, 30))
    ratio = reader.bits(3)
    if ratio:
        numerator, denominator = RATIOS[ratio]
        width = height * numerator // denominator
    elif small:
        width = (reader.bits(5) + 1) * 8
    else:
        width = reader.u32((1, 9), (1, 13), (1, 18), (1, 30))
    return width, height


def _customxy(reader):
    def one():
        value = reader.u32((0, 19), (524288, 19), (1048576, 20), (2097152, 21))
        return (value >> 1) ^ (-(value & 1))  # UnpackSigned
    return one(), one()


def jxl_codestream_facts(codestream):
    """SizeHeader + ImageMetadata of a JPEG XL codestream (starting at FF 0A)."""
    if codestream[:2] != b"\xff\x0a":
        raise ContainerError("not a JPEG XL codestream")
    reader = BitReader(codestream[2:])
    width, height = _size_header(reader)
    facts = {"width": width, "height": height, "orientation": 1, "bitsPerSample": 8, "floatSamples": False,
             "xybEncoded": True, "extraChannels": 0, "color": {"wantICC": False, "colorSpace": "rgb", "whitePoint": "d65",
                                                                "primaries": "srgb", "transfer": "srgb", "intent": "relative"}}
    all_default = reader.bool()
    if all_default:
        return facts
    extra_fields = reader.bool()
    if extra_fields:
        facts["orientation"] = reader.bits(3) + 1
        if reader.bool():  # have_intrinsic_size
            _size_header(reader)
        if reader.bool():  # have_preview
            div8 = reader.bool()
            if div8:
                reader.u32(16, 32, (1, 5), (33, 9))
            else:
                reader.u32((1, 6), (65, 8), (321, 10), (1345, 12))
            ratio = reader.bits(3)
            if ratio == 0:
                if div8:
                    reader.u32(16, 32, (1, 5), (33, 9))
                else:
                    reader.u32((1, 6), (65, 8), (321, 10), (1345, 12))
        if reader.bool():  # have_animation
            reader.u32(100, 1000, (1, 10), (1, 30))
            reader.u32(1, 1001, (1, 8), (1, 10))
            reader.u32(0, (0, 3), (0, 16), (0, 32))
            reader.bool()
    # BitDepth
    if reader.bool():
        facts["floatSamples"] = True
        facts["bitsPerSample"] = reader.u32(32, 16, 24, (1, 6))
        reader.bits(4)
    else:
        facts["bitsPerSample"] = reader.u32(8, 10, 12, (1, 6))
    facts["modular16BitBuffers"] = reader.bool()
    extra_channels = reader.u32(0, 1, (2, 4), (1, 12))
    facts["extraChannels"] = extra_channels
    if extra_channels:
        # Extra channel descriptions are not needed for opaque RGB exports; their presence alone is a finding.
        facts["color"] = None
        facts["note"] = "extra channels present: color encoding not parsed"
        return facts
    facts["xybEncoded"] = reader.bool()
    # ColourEncoding
    color = facts["color"]
    if not reader.bool():  # all_default
        color["wantICC"] = reader.bool()
        space = reader.enum()
        color["colorSpace"] = {0: "rgb", 1: "gray", 2: "xyb", 3: "unknown"}.get(space, str(space))
        use_description = not color["wantICC"]
        not_xyb = space != 2
        if use_description and not_xyb:
            white = reader.enum()
            color["whitePoint"] = JXL_WHITE.get(white, str(white))
            if white == 2:
                color["whiteXY"] = _customxy(reader)
        if use_description and not_xyb and space != 1:
            primaries = reader.enum()
            color["primaries"] = JXL_PRIMARIES.get(primaries, str(primaries))
            if primaries == 2:
                color["primariesXY"] = [_customxy(reader) for _ in range(3)]
        if use_description:
            if reader.bool():  # have_gamma
                color["transfer"] = "gamma"
                color["gamma"] = reader.bits(24) / 10_000_000
            else:
                transfer = reader.enum()
                color["transfer"] = JXL_TRANSFER.get(transfer, str(transfer))
            intent = reader.enum()
            color["intent"] = {0: "perceptual", 1: "relative", 2: "saturation", 3: "absolute"}.get(intent, str(intent))
        else:
            color["primaries"] = color["transfer"] = color["whitePoint"] = None
    return facts


def jxl_facts(buffer):
    """Container boxes and codestream header facts of a JPEG XL file."""
    facts = {"container": "jxl", "boxes": [], "exifBoxes": 0, "xmlBoxes": 0, "brotliBoxes": [], "level": None}
    if buffer[:2] == b"\xff\x0a":
        facts["boxes"] = ["naked-codestream"]
        facts["codestream"] = jxl_codestream_facts(buffer[:4096])
        return facts
    if buffer[:12] != JXL_CONTAINER_SIGNATURE:
        raise ContainerError("not a JPEG XL file")
    codestream = b""
    for kind, start, end in iter_boxes(buffer, 0, len(buffer)):
        name = kind.decode("latin-1")
        facts["boxes"].append(name)
        if kind == b"Exif":
            facts["exifBoxes"] += 1
            facts["exif"] = buffer[start:end]
        elif kind == b"xml ":
            facts["xmlBoxes"] += 1
            facts["xmp"] = buffer[start:end]
        elif kind == b"brob":
            facts["brotliBoxes"].append(buffer[start:start + 4].decode("latin-1"))
        elif kind == b"jxll":
            facts["level"] = buffer[start]
        elif kind == b"jxlc" and not codestream:
            codestream = buffer[start:min(end, start + 4096)]
        elif kind == b"jxlp" and len(codestream) < 4096:
            codestream += buffer[start + 4:min(end, start + 4 + 4096)]
    if not codestream:
        raise ContainerError("no codestream box")
    facts["codestream"] = jxl_codestream_facts(codestream)
    return facts


def sniff(buffer):
    if buffer[:2] == b"\xff\x0a" or buffer[:12] == JXL_CONTAINER_SIGNATURE:
        return "jxl"
    if buffer[4:8] == b"ftyp":
        return "isobmff"
    return None


def file_facts(path):
    with open(path, "rb") as handle:
        buffer = handle.read()
    kind = sniff(buffer)
    if kind == "jxl":
        facts = jxl_facts(buffer)
        for key in ("exif", "xmp"):
            if key in facts:
                facts[key + "Bytes"] = len(facts.pop(key))
        return facts
    if kind == "isobmff":
        return heif_facts(buffer)
    raise ContainerError("neither ISOBMFF nor JPEG XL")


if __name__ == "__main__":
    status = 0
    for name in sys.argv[1:]:
        try:
            result = file_facts(name)
        except (ContainerError, OSError, struct.error, IndexError, KeyError) as error:
            result = {"error": f"{type(error).__name__}: {error}"}
            status = 1
        result["file"] = name.rsplit("/", 1)[-1]
        print(json.dumps(result, sort_keys=True, default=str))
    sys.exit(status)
