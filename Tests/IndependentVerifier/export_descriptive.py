#!/usr/bin/env python3
"""Independent reader and oracle of the descriptive metadata in export outputs (S21e; C19-16).

Standard library only (the container walkers of `isobmff_boxes.py` and `png_reader.py`, which are
this verifier's own, are reused). Written from the public specifications and from the S21e rules
as documents state them, separately from the app's Swift code, so the two can disagree.

Two halves:

1. **What a file says.** `read_descriptive(path, fmt)` finds every standard carrier of title,
   caption, creator, copyright, location text and keywords in a JPEG, TIFF, PNG, HEIC, AVIF or
   JPEG XL file (and, for the "embedded side", in a CR3 original):

   * the XMP packet (JPEG APP1, TIFF tag 700, PNG `iTXt XML:com.adobe.xmp`, the HEIF `mime`
     item, the JPEG XL `xml ` box): `dc:title`, `dc:description`, `dc:creator`, `dc:rights`,
     `dc:subject`, `lr:hierarchicalSubject`, `photoshop:City/State/Country`,
     `Iptc4xmpCore:Location`, `tiff:Artist`, `tiff:Copyright`, `tiff:ImageDescription`;
   * Exif/TIFF IFD0 (JPEG APP1, TIFF itself, PNG `eXIf`, the HEIF `Exif` item, the JPEG XL
     `Exif` box, a CR3's `CMT1`): Artist 315, Copyright 33432, ImageDescription 270;
   * IPTC-IIM record 2 (JPEG APP13 / TIFF tag 34377 Photoshop resource 0x0404, TIFF tag 33723):
     2:05, 2:25, 2:80, 2:90, 2:92, 2:95, 2:101, 2:116, 2:120; a JPEG's Photoshop block may span
     several APP13 segments (their payloads are joined before the resources are parsed); every
     dataset's length is kept (`iimBlocks`), and a block cut inside a dataset is a problem;
   * a JPEG's Extended XMP (XMP specification part 3, 1.1.3.1): the APP1 segments
     `http://ns.adobe.com/xmp/extension/` (GUID, full length, offset, portion) are reassembled
     and checked: the portions cover the full length exactly once, the MD5 of the whole is the
     GUID, and the standard packet names that GUID in `xmpNote:HasExtendedXMP`. Anything else is a
     reported problem (an output with it fails), never a silently ignored list;
   * PNG `tEXt`/`iTXt` keywords Title, Author, Description, Copyright.

   XMP is parsed with the standard library XML parser under bounds: at most 1 MiB, and a packet
   with a DOCTYPE or an entity declaration is refused before parsing.

2. **What the catalog says it must be.** `Oracle` reads the frozen revision of every export item
   (`job_items.revision_id` → `revisions.descriptive_hash` → `descriptive_sets.body`), the keyword
   rows and the item's frozen settings, and computes per field: the exact catalog value, "absent",
   or "the original's own value" (the catalog sets none); and the flat and hierarchical keyword
   lists by each keyword's export flags.

   export_descriptive.py <file> [format]      prints what one file says, as JSON
"""

import json
import os
import re
import struct
import sys
import unicodedata
import xml.etree.ElementTree as ElementTree
import zlib

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import isobmff_boxes  # noqa: E402
import png_reader  # noqa: E402

MAX_XMP_BYTES = 1 << 20
MAX_METADATA_BYTES = 8 << 20
TEXT_BOUND_BYTES = 1024            # title, creator, copyright and location text: UTF-8 bytes
CAPTION_BOUND_SCALARS = 2000       # the caption: the catalog's own limit, in Unicode scalars
IIM_CAPTION_BYTES = 2000           # the caption's IPTC-IIM carrier (dataset 2:120)
CAPTION_XMP_ONLY_NOTE = "caption: XMP only, too long for IIM"
IIM_KEYWORD_BYTES = 64             # one keyword in IPTC-IIM (dataset 2:25)
IIM_COUNTRY_CODE_BYTES = 3         # 2:100 Country/Primary Location Code
# Batch B1-J (ADR-096 item 3), measured on macOS 27.0.1: the largest IIM block (records 1 and 2) ImageIO's
# JPEG writer stores correctly in its one APP13 segment (2 length bytes + "Photoshop 3.0\0" 14 + resource
# 0x0404 header 12 + the block padded to even + resource 0x0425 (MD5) 28 ≤ 65,535). A TIFF has no such
# bound within the export's bounds (tag 33723's count is 32-bit).
JPEG_IIM_BYTES = 65_478
IPTC_NOTE_PREFIX = "IPTC "
IIM_PREFIX_FORMATS = ("jpeg", "tiff")   # where an IIM keyword list may be a recorded prefix (ADR-096 item 3)
# The name an item's IPTC line uses for a value → its IIM record 2 dataset.
IPTC_NOTE_DATASETS = {"title": 5, "caption": 120, "creator": 80, "copyright": 116, "sublocation": 92, "city": 90, "state": 95,
                      "country": 101, "country code": 100, "keywords": 25}
IPTC_LINE = re.compile(r"IPTC [^;.]*; full (?:values|list) in XMP\.")
KEYWORDS_XMP_ONLY_NOTE = "keywords: XMP only, too long for IIM"
EXTENDED_XMP_SIGNATURE = b"http://ns.adobe.com/xmp/extension/\0"
XMP_NOTE_NS = "http://ns.adobe.com/xmp/note/"
FLAT_KEYWORD_BOUND = 1024          # entries of dc:subject
HIERARCHY_BOUND = 512              # entries of lr:hierarchicalSubject
FLAT_KEYWORD_BYTES = 262_144       # the flat list's text as written into a packet (XML-escaped UTF-8)
HIERARCHY_BYTES = 524_288          # the hierarchy's text as written
KEYWORDS_OVER_BOUND = "keywords: over the export size bound"
HIERARCHY_OVER_BOUND = "keyword hierarchy: over the export size bound"
HIERARCHY_WITHOUT_KEYWORDS = "keyword hierarchy: not written without the keyword list"
XMP_PACKET_BOUND = 1 << 20
MAX_DEPTH = 32
HIERARCHY_SEPARATOR = "|"

FIELDS = ("title", "caption", "creator", "copyright", "sublocation", "city", "state", "country")
LOCATION_FIELDS = ("sublocation", "city", "state", "country")
LIST_FIELDS = ("keywords", "hierarchical")
EXTENSION_FORMATS = {"jpg": "jpeg", "jpeg": "jpeg", "tif": "tiff", "tiff": "tiff", "png": "png", "heic": "heic", "heif": "heic",
                     "avif": "avif", "jxl": "jxl", "cr3": "cr3"}

NS = {
    "rdf": "http://www.w3.org/1999/02/22-rdf-syntax-ns#",
    "dc": "http://purl.org/dc/elements/1.1/",
    "photoshop": "http://ns.adobe.com/photoshop/1.0/",
    "iptc": "http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/",
    "lr": "http://ns.adobe.com/lightroom/1.0/",
    "tiff": "http://ns.adobe.com/tiff/1.0/",
    "xml": "http://www.w3.org/XML/1998/namespace",
}
# (namespace, local name) → (field, carrier label)
XMP_PROPERTIES = {
    (NS["dc"], "title"): ("title", "xmp:dc:title"),
    (NS["dc"], "description"): ("caption", "xmp:dc:description"),
    (NS["dc"], "creator"): ("creator", "xmp:dc:creator"),
    (NS["dc"], "rights"): ("copyright", "xmp:dc:rights"),
    (NS["dc"], "subject"): ("keywords", "xmp:dc:subject"),
    (NS["lr"], "hierarchicalSubject"): ("hierarchical", "xmp:lr:hierarchicalSubject"),
    (NS["photoshop"], "City"): ("city", "xmp:photoshop:City"),
    (NS["photoshop"], "State"): ("state", "xmp:photoshop:State"),
    (NS["photoshop"], "Country"): ("country", "xmp:photoshop:Country"),
    (NS["iptc"], "Location"): ("sublocation", "xmp:Iptc4xmpCore:Location"),
    (NS["tiff"], "Artist"): ("creator", "xmp:tiff:Artist"),
    (NS["tiff"], "Copyright"): ("copyright", "xmp:tiff:Copyright"),
    (NS["tiff"], "ImageDescription"): ("caption", "xmp:tiff:ImageDescription"),
}
# IIM record 2 dataset → (field, repeatable, the standard's size bound in bytes)
IIM_DATASETS = {5: ("title", False, 64), 25: ("keywords", True, 64), 80: ("creator", True, 32), 90: ("city", False, 32),
                92: ("sublocation", False, 32), 95: ("state", False, 32), 101: ("country", False, 64), 116: ("copyright", False, 128),
                120: ("caption", False, 2000)}
# Source: IIM 4.2 from memory, unverified against the spec text (phase 2 checks each bound against what ImageIO writes).
# field → the size bound of its IIM dataset in bytes (IPTC-NAA Information Interchange Model 4.2, chapter 6,
# record 2: 2:05 Object Name 64, 2:80 By-line 32, 2:90 City 32, 2:92 Sub-location 32, 2:95 Province/State 32,
# 2:101 Country/Primary Location Name 64, 2:116 Copyright Notice 128, 2:120 Caption/Abstract 2,000; 2:25 Keywords 64 each)
IIM_BOUNDS = {field: bound for field, _, bound in IIM_DATASETS.values()}
EXIF_TAGS = {315: "creator", 33432: "copyright", 270: "caption"}
PNG_TEXT_KEYS = {"Title": "title", "Author": "creator", "Description": "caption", "Copyright": "copyright"}
TIFF_SIZES = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8, 13: 4}


class ReadError(Exception):
    pass


def nfc(text):
    return unicodedata.normalize("NFC", text)


def lookup_key(name):
    """The keyword uniqueness key: NFC + full case folding (V83 checks this rule against Foundation's keys)."""
    return nfc(name).casefold()


# ---- TIFF / Exif ---------------------------------------------------------------------------------

def tiff_tags(data, base=0):
    """{tag: (type, count, raw value bytes)} of IFD0 of the TIFF stream at `data[base:]`. Bounded by the buffer."""
    if len(data) < base + 8 or data[base:base + 2] not in (b"II", b"MM"):
        raise ReadError("not a TIFF stream")
    order = "<" if data[base:base + 2] == b"II" else ">"
    if struct.unpack(order + "H", data[base + 2:base + 4])[0] != 42:
        raise ReadError("not a classic TIFF stream")
    at = base + struct.unpack(order + "I", data[base + 4:base + 8])[0]
    if at + 2 > len(data):
        raise ReadError("IFD0 outside the stream")
    count = struct.unpack(order + "H", data[at:at + 2])[0]
    tags = {}
    for index in range(min(count, 4096)):
        entry = at + 2 + 12 * index
        if entry + 12 > len(data):
            raise ReadError("truncated IFD0")
        tag, kind, n = struct.unpack(order + "HHI", data[entry:entry + 8])
        size = TIFF_SIZES.get(kind, 1) * n
        if size > MAX_METADATA_BYTES:
            continue
        start = entry + 8 if size <= 4 else base + struct.unpack(order + "I", data[entry + 8:entry + 12])[0]
        if start + size > len(data):
            continue
        tags.setdefault(tag, (kind, n, data[start:start + size]))
    return tags


def text_of(raw):
    """A TIFF ASCII (or PNG text) value: UTF-8 when it is valid UTF-8 (what ImageIO writes), else Latin-1."""
    raw = raw.split(b"\0")[0] if b"\0" in raw else raw
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("latin-1")


def exif_values(stream, base=0):
    found = []
    try:
        tags = tiff_tags(stream, base)
    except (ReadError, struct.error) as error:
        return found, [f"Exif: {error}"]
    for tag, field in EXIF_TAGS.items():
        if tag in tags and tags[tag][0] == 2:
            value = text_of(tags[tag][2]).strip()
            if value:
                found.append((field, f"exif:{tag}", value))
    return found, []


# ---- IPTC-IIM ------------------------------------------------------------------------------------

def photoshop_resource(irb, wanted=0x0404):
    """The data of one Photoshop image resource (8BIM) in an IRB, or None."""
    offset = 0
    while offset + 12 <= len(irb):
        if irb[offset:offset + 4] != b"8BIM":
            return None
        identifier = struct.unpack(">H", irb[offset + 4:offset + 6])[0]
        name_length = irb[offset + 6]
        offset += 6 + 1 + name_length
        offset += offset % 2
        if offset + 4 > len(irb):
            return None
        size = struct.unpack(">I", irb[offset:offset + 4])[0]
        offset += 4
        if offset + size > len(irb):
            return None
        if identifier == wanted:
            return irb[offset:offset + size]
        offset += size + size % 2
    return None


def photoshop_iim(irb):
    """(the IIM data of resource 0x0404 or None, a problem or None) of a whole Photoshop image resource
    block (a JPEG's APP13 payloads joined in order). A block that ends inside a resource, or that does
    not consist of `8BIM` resources, is a problem: the IIM in it cannot be claimed present or absent."""
    offset, found = 0, None
    while offset < len(irb):
        if len(irb) - offset < 12 and not irb[offset:].strip(b"\0"):
            break                                          # trailing padding
        if irb[offset:offset + 4] != b"8BIM":
            return found, "the Photoshop resource block is malformed (no 8BIM signature where a resource starts)"
        if offset + 7 > len(irb):
            return found, "the Photoshop resource block ends inside a resource header"
        identifier = struct.unpack(">H", irb[offset + 4:offset + 6])[0]
        name_length = irb[offset + 6]
        offset += 6 + 1 + name_length
        offset += offset % 2
        if offset + 4 > len(irb):
            return found, "the Photoshop resource block ends inside a resource header"
        size = struct.unpack(">I", irb[offset:offset + 4])[0]
        offset += 4
        if offset + size > len(irb):
            return found, f"Photoshop resource 0x{identifier:04X} is cut: {size} bytes declared, {len(irb) - offset} present"
        if identifier == 0x0404 and found is None:
            found = irb[offset:offset + size]
        offset += size + size % 2
    return found, None


def iim_values(data):
    """[(field, carrier, text or raw bytes)] of IIM record 2, plus whether 1:90 declares UTF-8."""
    found, utf8, offset, guard = [], False, 0, 0
    raw_values = []
    while offset + 5 <= len(data) and guard < 100_000:
        guard += 1
        if data[offset] != 0x1C:
            break
        record, dataset, length = data[offset + 1], data[offset + 2], struct.unpack(">H", data[offset + 3:offset + 5])[0]
        offset += 5
        if length & 0x8000:
            width = length & 0x7FFF
            if width > 4 or offset + width > len(data):
                break
            length = int.from_bytes(data[offset:offset + width], "big")
            offset += width
        if offset + length > len(data):
            break
        value = data[offset:offset + length]
        offset += length
        if record == 1 and dataset == 90 and value == b"\x1b%G":
            utf8 = True
        elif record == 2 and dataset in IIM_DATASETS:
            raw_values.append((dataset, value))
    for dataset, value in raw_values:
        field = IIM_DATASETS[dataset][0]
        found.append((field, f"iim:2:{dataset}", value))
    return found, utf8


def iim_layout(data):
    """[(record, dataset, length)] of an IIM block and its problems: a block that ends inside a
    dataset (a cut value), or bytes that are not datasets, is a problem, never silently ignored."""
    out, problems, offset = [], [], 0
    while offset < len(data):
        if data[offset] != 0x1C:
            if data[offset:].strip(b"\0"):
                problems.append(f"IPTC-IIM: no dataset marker at byte {offset} of {len(data)}")
            break
        if offset + 5 > len(data):
            problems.append("IPTC-IIM: the block ends inside a dataset header")
            break
        record, dataset, length = data[offset + 1], data[offset + 2], struct.unpack(">H", data[offset + 3:offset + 5])[0]
        offset += 5
        if length & 0x8000:
            width = length & 0x7FFF
            if width > 4 or offset + width > len(data):
                problems.append(f"IPTC-IIM: a malformed extended length in {record}:{dataset}")
                break
            length = int.from_bytes(data[offset:offset + width], "big")
            offset += width
        if offset + length > len(data):
            problems.append(f"IPTC-IIM: dataset {record}:{dataset} is cut ({length} bytes declared, {len(data) - offset} present)")
            break
        out.append((record, dataset, length))
        offset += length
    return out, problems


def iim_bound_problems(reading, fmt, only=None):
    """Batch B1-J (ADR-096 item 3): every IPTC-IIM dataset of the file within its bound (IIM 4.2
    record 2; 2:100 three bytes), no cut dataset, and a JPEG's block within what one APP13 segment
    holds (``JPEG_IIM_BYTES``). `only`: the record 2 dataset numbers to judge (the block's own
    problems always count)."""
    problems = []
    for block in reading.get("iimBlocks", []):
        problems += block["problems"]
        for record, dataset, length in block["datasets"]:
            if only is not None and dataset not in only:
                continue
            bound = IIM_COUNTRY_CODE_BYTES if (record, dataset) == (2, 100) else (IIM_DATASETS[dataset][2] if record == 2 and dataset in IIM_DATASETS else None)
            if bound is not None and length > bound:
                problems.append(f"IPTC-IIM 2:{dataset} holds {length} bytes, over its bound of {bound}")
        if fmt == "jpeg" and block["bytes"] > JPEG_IIM_BYTES:
            problems.append(f"IPTC-IIM block of {block['bytes']} bytes: more than one APP13 segment holds ({JPEG_IIM_BYTES})")
    return problems


def iptc_note(omitted, written, total, too_long):
    """The item's one line about what a JPEG's or TIFF's IPTC-IIM left out (ADR-096 item 3), written
    here from the rule's wording: "IPTC keywords limited to 75; full list in XMP", "IPTC title,
    caption not written (too long); full values in XMP", or None when nothing was left out.
    `omitted` are field names in panel order (and "country code")."""
    names = list(omitted)
    limited = None
    if written < total:
        if written == 0 and too_long:
            names.append("keywords")
        else:
            limited = f"keywords limited to {written}"
    parts = ([", ".join(names) + " not written (too long)"] if names else []) + ([limited] if limited else [])
    if not parts:
        return None
    only_keywords = all(name == "keywords" for name in names)
    return IPTC_NOTE_PREFIX + ", ".join(parts) + "; " + ("full list" if only_keywords else "full values") + " in XMP"


def iptc_note_names(note):
    """The names an item's IPTC line lists as not written ("IPTC title, caption not written (too long), …" →
    {"title", "caption"}); empty for no line."""
    if not note or not note.startswith(IPTC_NOTE_PREFIX) or " not written (too long)" not in note:
        return set()
    return {name.strip() for name in note[len(IPTC_NOTE_PREFIX):].split(" not written (too long)")[0].split(",")}


def iim_dataset_counts(reading):
    """{record 2 dataset number: how many} in the file's IIM blocks."""
    counts = {}
    for block in reading.get("iimBlocks", []):
        for record, dataset, _ in block["datasets"]:
            if record == 2:
                counts[dataset] = counts.get(dataset, 0) + 1
    return counts


def iptc_line_problems(reading, fmt, recorded_note, outcome_detail):
    """Batch B1-J (ADR-096 item 3): the item's IPTC line as recorded and as shown. The completed item's
    stored detail (`job_items.outcome_detail`, what the Export workspace shows) holds exactly one IPTC
    line, equal to the provenance's `iptcNote`, or none when the provenance has none; only a JPEG or
    TIFF has one; the line is well formed; and it reports nothing falsely: no value it names as not
    written has an IIM dataset in the file, and "keywords limited to N" is the file's count of 2:25."""
    problems = []
    lines = IPTC_LINE.findall(outcome_detail or "")
    if recorded_note is not None and fmt not in IIM_PREFIX_FORMATS:
        problems.append(f"a {fmt} file has no IPTC-IIM, but the item's record has an IPTC line {recorded_note!r}")
    if len(lines) > 1:
        problems.append(f"the item's detail holds {len(lines)} IPTC lines: {lines}")
    wanted = [recorded_note + "."] if recorded_note else []
    if lines != wanted:
        problems.append(f"the item's detail shows {lines}, its provenance records {recorded_note!r}")
    if not recorded_note:
        return problems
    names = iptc_note_names(recorded_note)
    limited = re.search(r"keywords limited to (\d+)", recorded_note)
    rest = recorded_note[len(IPTC_NOTE_PREFIX):] if recorded_note.startswith(IPTC_NOTE_PREFIX) else ""
    if (not names and not limited) or not names <= set(IPTC_NOTE_DATASETS) or not rest.endswith((" full values in XMP", " full list in XMP")):
        problems.append(f"the IPTC line {recorded_note!r} is not well formed")
    counts = iim_dataset_counts(reading)
    for name in sorted(names & set(IPTC_NOTE_DATASETS)):
        dataset = IPTC_NOTE_DATASETS[name]
        if counts.get(dataset):
            problems.append(f"the IPTC line says {name} is not written, but the file's IIM has {counts[dataset]} 2:{dataset} dataset(s)")
    if limited and counts.get(25, 0) != int(limited.group(1)):
        problems.append(f"the IPTC line says keywords limited to {limited.group(1)}, the file's IIM has {counts.get(25, 0)}")
    return problems


def original_iim_omissions(original, fields, metadata):
    """The names an output's IPTC line must give for the ORIGINAL's values (fields the catalog does not
    set) that the export carries as IPTC text but that are too long for their IIM dataset (title, caption,
    the by-lines one by one, sublocation, city, state, country under All supported; the location only
    without Exclude location). A value over the export's own bound is not written at all and needs no name."""
    if metadata.get("policy") != "all":
        return set()
    names = set()
    excluded = metadata.get("excludeLocation", True)
    for field in fields:
        if field in LOCATION_FIELDS and excluded or field == "copyright":
            continue
        if field == "creator":
            entries = [nfc((item.decode("utf-8", "replace") if isinstance(item, (bytes, bytearray)) else item).strip())
                       for carrier, value in original["values"]["creator"] if carrier.startswith(IPTC_CLASS)
                       for item in (value if isinstance(value, list) else [value])]
            entries = [entry for entry in entries if entry and fits_bound("creator", entry)]
            if any(not fits_iim("creator", entry) for entry in entries):
                names.add("creator")
            continue
        value, _, determined = file_value(original, field)
        if value and determined and fits_bound(field, value) and not fits_iim(field, value):
            names.add(field)
    return names


def iim_keyword_problems(reading, fmt, expected, recorded_note):
    """Batch B1-J (ADR-096 item 3) for a JPEG or TIFF: the IIM keywords (2:25) are the longest prefix of
    the list (in the order of the file's own `dc:subject`) whose keywords fit 64 bytes each and, in a
    JPEG, whose block fits one APP13 segment; when that prefix is shorter than the list, the item's
    record (`iptcNote`) says so with the same count. Returns (problems, written count)."""
    order = next((value for carrier, value in reading["values"]["keywords"] if not is_iim(carrier) and sorted(value) == sorted(expected)), expected)
    iim = [raw for carrier, value in reading["values"]["keywords"] if is_iim(carrier) for raw in value]
    problems = []
    written = len(iim)
    if [raw for raw in iim] != [text.encode("utf-8") for text in order[:written]]:
        problems.append(f"the IIM keywords are not the first {written} of the list in its order")
    if written < len(order):
        following = order[written].encode("utf-8")
        size = sum(block["bytes"] for block in reading.get("iimBlocks", []))
        container = fmt == "jpeg" and size + 5 + len(following) > JPEG_IIM_BYTES
        if len(following) <= IIM_KEYWORD_BYTES and not container:
            problems.append(f"the IIM keyword list stops after {written} of {len(order)} although the next keyword fits "
                            f"({len(following)} bytes; block {size} bytes)")
        wanted = "keywords not written (too long)" if written == 0 and len(following) > IIM_KEYWORD_BYTES else f"keywords limited to {written}"
        if not recorded_note or wanted not in recorded_note:
            problems.append(f"the IIM keyword list is {written} of {len(order)}, and the item's record does not say {wanted!r} "
                            f"(iptcNote {recorded_note!r})")
    elif recorded_note and "keywords" in recorded_note:
        problems.append(f"the item's record says {recorded_note!r}, but IIM holds all {written} keywords")
    return problems, written


# ---- XMP -----------------------------------------------------------------------------------------

FORBIDDEN_XML = re.compile(rb"<!\s*(DOCTYPE|ENTITY)", re.IGNORECASE)


def xmp_values(packet):
    """[(field, carrier, text or [texts])] of an XMP packet. Raises ReadError on a packet that is refused."""
    if len(packet) > MAX_XMP_BYTES:
        raise ReadError("XMP packet over 1 MiB")
    if FORBIDDEN_XML.search(packet):
        raise ReadError("XMP packet with a DOCTYPE or entity declaration")
    start = packet.find(b"<x:xmpmeta")
    if start < 0:
        start = packet.find(b"<rdf:RDF")
    end = max(packet.rfind(b"</x:xmpmeta>") + len(b"</x:xmpmeta>") if b"</x:xmpmeta>" in packet else -1,
              packet.rfind(b"</rdf:RDF>") + len(b"</rdf:RDF>") if b"</rdf:RDF>" in packet else -1)
    if start < 0 or end <= start:
        raise ReadError("no RDF in the XMP packet")
    try:
        root = ElementTree.fromstring(packet[start:end])
    except ElementTree.ParseError as error:
        raise ReadError(f"XMP does not parse: {error}")
    rdf = NS["rdf"]
    found = []

    def items(element):
        return [(li.text or "", li.get(f"{{{NS['xml']}}}lang")) for li in element.findall(f"{{{rdf}}}li")]

    for description in root.iter(f"{{{rdf}}}Description"):
        for name, value in description.attrib.items():
            if name.startswith("{"):
                namespace, local = name[1:].split("}", 1)
                if (namespace, local) in XMP_PROPERTIES:
                    field, carrier = XMP_PROPERTIES[(namespace, local)]
                    found.append((field, carrier, [value] if field in LIST_FIELDS else value))
        for child in list(description):
            if not child.tag.startswith("{"):
                continue
            namespace, local = child.tag[1:].split("}", 1)
            if (namespace, local) not in XMP_PROPERTIES:
                continue
            field, carrier = XMP_PROPERTIES[(namespace, local)]
            alt = child.find(f"{{{rdf}}}Alt")
            array = child.find(f"{{{rdf}}}Seq")
            if array is None:
                array = child.find(f"{{{rdf}}}Bag")
            if alt is not None:
                entries = items(alt)
                default = [text for text, language in entries if language == "x-default"]
                texts = default[:1] or [text for text, _ in entries][:1]
            elif array is not None:
                texts = [text for text, _ in items(array)]
            else:
                texts = [child.text or ""]
            if field in LIST_FIELDS:
                found.append((field, carrier, texts))
            elif field == "creator" and local == "creator":
                found.append((field, carrier, [text for text in texts if text.strip()]))
            elif texts and texts[0].strip():
                found.append((field, carrier, texts[0]))
    return [entry for entry in found if entry[2] not in ("", [])]


# ---- containers ----------------------------------------------------------------------------------

def extended_xmp(segments, declared):
    """(the reassembled Extended XMP of a JPEG or None, problems). `segments`: [(guid, full length,
    offset, portion)] in file order; `declared`: the GUIDs the standard packet names in
    `xmpNote:HasExtendedXMP` (None when that packet could not be read)."""
    if not segments:
        if declared:
            return None, [f"the XMP packet names Extended XMP {sorted(declared)[0]}, and the file has no such segment"]
        return None, []
    guids = sorted({guid for guid, _, _, _ in segments})
    if len(guids) != 1:
        return None, [f"Extended XMP segments of {len(guids)} different GUIDs"]
    guid = guids[0]
    if len(guid) != 32 or any(c not in "0123456789ABCDEF" for c in guid):
        return None, [f"an Extended XMP GUID that is not 32 upper-case hexadecimal digits: {guid[:40]!r}"]
    lengths = {length for _, length, _, _ in segments}
    if len(lengths) != 1:
        return None, ["Extended XMP segments disagree about the full length"]
    full = lengths.pop()
    if full > MAX_XMP_BYTES:
        return None, [f"Extended XMP of {full} bytes (over 1 MiB)"]
    whole, position = bytearray(), 0
    for _, _, offset, portion in sorted(segments, key=lambda segment: segment[2]):
        if offset != position:
            return None, [f"Extended XMP portions do not cover the whole: a portion at offset {offset}, {position} expected"]
        whole += portion
        position += len(portion)
    if position != full:
        return None, [f"Extended XMP is incomplete: {position} of {full} bytes"]
    import hashlib
    if hashlib.md5(bytes(whole)).hexdigest().upper() != guid:
        return None, ["the Extended XMP does not hash (MD5) to its GUID"]
    if declared is None:
        return bytes(whole), ["Extended XMP beside a standard XMP packet that cannot be read"]
    if guid not in declared:
        return bytes(whole), [f"the standard XMP packet does not name the Extended XMP's GUID in xmpNote:HasExtendedXMP (it names {sorted(declared)})"]
    return bytes(whole), []


def has_extended_xmp(packet):
    """The GUIDs a standard XMP packet names in `xmpNote:HasExtendedXMP` (attribute or element form);
    None when the packet does not parse."""
    try:
        if len(packet) > MAX_XMP_BYTES or FORBIDDEN_XML.search(packet):
            return None
        start = packet.find(b"<x:xmpmeta")
        if start < 0:
            start = packet.find(b"<rdf:RDF")
        end = max(packet.rfind(b"</x:xmpmeta>") + len(b"</x:xmpmeta>") if b"</x:xmpmeta>" in packet else -1,
                  packet.rfind(b"</rdf:RDF>") + len(b"</rdf:RDF>") if b"</rdf:RDF>" in packet else -1)
        if start < 0 or end <= start:
            return None
        root = ElementTree.fromstring(packet[start:end])
    except ElementTree.ParseError:
        return None
    name = f"{{{XMP_NOTE_NS}}}HasExtendedXMP"
    found = set()
    for description in root.iter(f"{{{NS['rdf']}}}Description"):
        if description.get(name):
            found.add(description.get(name).strip())
        for child in description.findall(name):
            if (child.text or "").strip():
                found.add(child.text.strip())
    return found


def jpeg_carriers(data):
    out = {"xmp": [], "xmpExtended": [], "exif": [], "iim": [], "text": {}, "problems": []}
    if data[:2] != b"\xff\xd8":
        raise ReadError("not a JPEG")
    index = 2
    photoshop, extension = [], []
    while index + 4 <= len(data) and data[index] == 0xFF:
        marker = data[index + 1]
        if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:
            index += 2
            continue
        length = struct.unpack(">H", data[index + 2:index + 4])[0]
        payload = data[index + 4:index + 2 + length]
        if marker == 0xDA:
            break
        if marker == 0xE1 and payload[:6] == b"Exif\0\0":
            out["exif"].append(payload[6:])
        elif marker == 0xE1 and payload[:29] == b"http://ns.adobe.com/xap/1.0/\0":
            out["xmp"].append(payload[29:])
        elif marker == 0xE1 and payload[:35] == EXTENDED_XMP_SIGNATURE:
            if len(payload) < 35 + 32 + 8:
                out["problems"].append("an Extended XMP segment shorter than its header")
            else:
                full, offset = struct.unpack(">II", payload[67:75])
                extension.append((payload[35:67].decode("latin-1"), full, offset, payload[75:]))
        elif marker == 0xED and payload[:14] == b"Photoshop 3.0\0":
            photoshop.append(payload[14:])
        index += 2 + length
    if photoshop:
        # One Photoshop block may span several APP13 segments (each repeats the signature): the
        # resources are parsed in the joined data.
        resource, problem = photoshop_iim(b"".join(photoshop))
        if problem:
            out["problems"].append(problem + (f" ({len(photoshop)} APP13 segments)" if len(photoshop) > 1 else ""))
        if resource is not None:
            out["iim"].append(resource)
    if extension or out["xmp"]:
        declared = set()
        for packet in out["xmp"]:
            named = has_extended_xmp(packet)
            declared = None if named is None or declared is None else declared | named
        whole, problems = extended_xmp(extension, declared)
        out["problems"].extend(problems)
        if whole is not None:
            out["xmpExtended"].append(whole)
    return out


def tiff_carriers(data):
    out = {"xmp": [], "exif": [data], "iim": [], "text": {}, "problems": []}
    tags = tiff_tags(data)
    if 700 in tags:
        out["xmp"].append(tags[700][2])
    if 33723 in tags:
        out["iim"].append(tags[33723][2])
    if 34377 in tags:
        resource = photoshop_resource(tags[34377][2])
        if resource is not None:
            out["iim"].append(resource)
    return out


def png_carriers(data):
    out = {"xmp": [], "exif": [], "iim": [], "text": {}, "problems": []}
    for name, payload, crc_ok in png_reader.chunks(data):
        if not crc_ok:
            out["problems"].append(f"PNG chunk {name} fails its CRC")
        if name == "eXIf":
            out["exif"].append(payload)
        elif name in ("tEXt", "iTXt", "zTXt"):
            key, _, rest = payload.partition(b"\0")
            key = key.decode("latin-1")
            try:
                if name == "tEXt":
                    text = rest.decode("latin-1")
                    body = None
                elif name == "zTXt":
                    text = zlib.decompress(rest[1:], bufsize=1 << 16).decode("latin-1") if len(rest) <= MAX_XMP_BYTES else ""
                    body = None
                else:
                    compressed = rest[0] == 1
                    _, _, remainder = rest[2:].partition(b"\0")      # language tag
                    _, _, body = remainder.partition(b"\0")          # translated keyword
                    if compressed:
                        body = zlib.decompress(body) if len(body) <= MAX_XMP_BYTES else b""
                    text = body.decode("utf-8", "replace")
            except (zlib.error, IndexError):
                out["problems"].append(f"PNG text chunk {key!r} cannot be read")
                continue
            if name == "iTXt" and key == "XML:com.adobe.xmp":
                out["xmp"].append(body)
            elif key in PNG_TEXT_KEYS and text.strip():
                out["text"].setdefault(PNG_TEXT_KEYS[key], []).append((f"png:{name}:{key}", text.strip()))
    return out


def heif_items(buffer):
    """{item ID: (type, content type, bytes)} of the Exif and XMP items of a HEIF/AVIF file (iinf + iloc + idat)."""
    meta = None
    for kind, start, end in isobmff_boxes.iter_boxes(buffer, 0, len(buffer)):
        if kind == b"meta" and meta is None:
            meta = (start + 4, end)
    if meta is None:
        raise ReadError("no meta box")
    types, locations, idat = {}, {}, None
    for kind, start, end in isobmff_boxes.iter_boxes(buffer, meta[0], meta[1]):
        if kind == b"idat":
            idat = (start, end)
        elif kind == b"iinf":
            version = buffer[start]
            first = start + 4 + (2 if version == 0 else 4)
            for inner, s, e in isobmff_boxes.iter_boxes(buffer, first, end):
                if inner != b"infe" or buffer[s] < 2:
                    continue
                if buffer[s] == 2:
                    item_id, type_at = struct.unpack(">H", buffer[s + 4:s + 6])[0], s + 8
                else:
                    item_id, type_at = struct.unpack(">I", buffer[s + 4:s + 8])[0], s + 10
                item_type = buffer[type_at:type_at + 4].decode("latin-1")
                rest = buffer[type_at + 4:e].split(b"\0")
                types[item_id] = (item_type, rest[1].decode("latin-1", "replace") if item_type == "mime" and len(rest) > 1 else "")
        elif kind == b"iloc":
            version = buffer[start]
            sizes = buffer[start + 4], buffer[start + 5]
            offset_size, length_size, base_size = sizes[0] >> 4, sizes[0] & 0x0F, sizes[1] >> 4
            index_size = sizes[1] & 0x0F if version in (1, 2) else 0
            at = start + 6
            if version < 2:
                count = struct.unpack(">H", buffer[at:at + 2])[0]
                at += 2
            else:
                count = struct.unpack(">I", buffer[at:at + 4])[0]
                at += 4
            for _ in range(min(count, 65536)):
                if version < 2:
                    item_id = struct.unpack(">H", buffer[at:at + 2])[0]
                    at += 2
                else:
                    item_id = struct.unpack(">I", buffer[at:at + 4])[0]
                    at += 4
                method = 0
                if version in (1, 2):
                    method = struct.unpack(">H", buffer[at:at + 2])[0] & 0x0F
                    at += 2
                at += 2                                               # data reference index
                base = int.from_bytes(buffer[at:at + base_size], "big")
                at += base_size
                extents = struct.unpack(">H", buffer[at:at + 2])[0]
                at += 2
                parts = []
                for _ in range(extents):
                    at += index_size
                    offset = int.from_bytes(buffer[at:at + offset_size], "big")
                    at += offset_size
                    length = int.from_bytes(buffer[at:at + length_size], "big")
                    at += length_size
                    parts.append((offset, length))
                locations[item_id] = (method, base, parts)
    items = {}
    for item_id, (item_type, content_type) in types.items():
        if item_type not in ("Exif", "mime") or item_id not in locations:
            continue
        method, base, parts = locations[item_id]
        data = b""
        for offset, length in parts:
            if method == 0:
                begin = base + offset
            elif method == 1 and idat is not None:
                begin = idat[0] + base + offset
            else:
                raise ReadError("an item uses a construction method this verifier does not read")
            if length > MAX_METADATA_BYTES or begin + length > len(buffer):
                raise ReadError("an item's extent lies outside the file")
            data += buffer[begin:begin + length]
        items[item_id] = (item_type, content_type, data)
    return items


def heif_carriers(data):
    out = {"xmp": [], "exif": [], "iim": [], "text": {}, "problems": []}
    for item_type, content_type, payload in heif_items(data).values():
        if item_type == "Exif" and len(payload) >= 4:
            skip = 4 + struct.unpack(">I", payload[:4])[0]
            out["exif"].append(payload[skip:])
        elif item_type == "mime" and "rdf+xml" in content_type:
            out["xmp"].append(payload)
    return out


def jxl_carriers(data):
    out = {"xmp": [], "exif": [], "iim": [], "text": {}, "problems": []}
    if data[:2] == b"\xff\x0a":
        return out
    if data[:12] != isobmff_boxes.JXL_CONTAINER_SIGNATURE:
        raise ReadError("not a JPEG XL file")
    for kind, start, end in isobmff_boxes.iter_boxes(data, 0, len(data)):
        if kind == b"Exif" and end - start >= 4:
            skip = 4 + struct.unpack(">I", data[start:start + 4])[0]
            out["exif"].append(data[start + skip:end])
        elif kind == b"xml ":
            out["xmp"].append(data[start:end])
        elif kind == b"brob":
            out["problems"].append(f"a Brotli-compressed {data[start:start + 4].decode('latin-1')} box is not read by this verifier")
    return out


CR3_CANON_UUID = bytes.fromhex("85c0b687820f11e08111f4ce462b6a48")


def cr3_carriers(data):
    """IFD0 of a Canon CR3 (`moov` → Canon `uuid` → `CMT1`). XMP of a CR3 (a top-level uuid box) is read when present."""
    out = {"xmp": [], "exif": [], "iim": [], "text": {}, "problems": []}
    xmp_uuid = bytes.fromhex("be7acfcb97a942e89c71999491e3afac")
    for kind, start, end in _top_boxes(data):
        if kind == b"uuid" and data[start:start + 16] == xmp_uuid:
            out["xmp"].append(data[start + 16:end])
        elif kind == b"moov":
            try:
                for inner, s, e in isobmff_boxes.iter_boxes(data, start, end):
                    if inner == b"uuid" and data[s:s + 16] == CR3_CANON_UUID:
                        for box, bs, be in isobmff_boxes.iter_boxes(data, s + 16, e):
                            if box == b"CMT1":
                                out["exif"].append(data[bs:be])
            except isobmff_boxes.ContainerError as error:
                out["problems"].append(f"CR3 moov: {error}")
    return out


def _top_boxes(data):
    """Top-level boxes of a large file without requiring that the buffer ends on a box boundary."""
    offset = 0
    while offset + 8 <= len(data):
        size, kind = struct.unpack(">I4s", data[offset:offset + 8])
        header = 8
        if size == 1:
            size = struct.unpack(">Q", data[offset + 8:offset + 16])[0]
            header = 16
        elif size == 0:
            size = len(data) - offset
        if size < header:
            return
        yield kind, offset + header, min(offset + size, len(data))
        offset += size


READERS = {"jpeg": jpeg_carriers, "tiff": tiff_carriers, "png": png_carriers, "heic": heif_carriers, "avif": heif_carriers,
           "jxl": jxl_carriers, "cr3": cr3_carriers}


def format_of(path):
    return EXTENSION_FORMATS.get(os.path.splitext(path)[1].lstrip(".").lower())


def read_descriptive(path, fmt=None):
    """What the file says: {"values": {field: [(carrier, value)]}, "iimUTF8": bool, "problems": [...],
    "carriers": [...]}. A text field's value is a string; `creator` (dc:creator, IIM by-lines),
    `keywords` and `hierarchical` are lists. IIM values are bytes (their encoding is the file's)."""
    fmt = fmt or format_of(path)
    if fmt not in READERS:
        raise ReadError(f"no reader for {fmt!r}")
    with open(path, "rb") as handle:
        data = handle.read(MAX_METADATA_BYTES + 1) if fmt in ("jpeg", "cr3") else handle.read()
    carriers = READERS[fmt](data)
    values = {field: [] for field in FIELDS + LIST_FIELDS}
    problems = list(carriers["problems"])
    present = []
    for packet in carriers["xmp"]:
        present.append("xmp")
        try:
            for field, carrier, value in xmp_values(packet):
                values[field].append((carrier, value))
        except ReadError as error:
            problems.append(str(error))
    for packet in carriers.get("xmpExtended", []):
        # The Extended XMP is the rest of the same XMP: its properties are XMP carriers like the
        # standard packet's. A property in both parts is a contradiction of the file.
        present.append("xmp")
        try:
            standard = {carrier for entries in values.values() for carrier, _ in entries if carrier.startswith("xmp:")}
            for field, carrier, value in xmp_values(packet):
                if carrier in standard:
                    problems.append(f"{carrier} is in the standard XMP packet and in the Extended XMP")
                values[field].append((carrier, value))
        except ReadError as error:
            problems.append(f"Extended XMP: {error}")
    for stream in carriers["exif"]:
        present.append("exif")
        found, errors = exif_values(stream)
        problems.extend(errors)
        for field, carrier, value in found:
            values[field].append((carrier, value))
    utf8 = False
    iim_blocks = []
    for block in carriers["iim"]:
        present.append("iim")
        layout, layout_problems = iim_layout(block)
        iim_blocks.append({"bytes": len(block), "datasets": layout, "problems": layout_problems})
        found, declared = iim_values(block)
        utf8 = utf8 or declared
        grouped = {}
        for field, carrier, value in found:
            grouped.setdefault((field, carrier), []).append(value)
        for (field, carrier), raw in grouped.items():
            dataset = int(carrier.rsplit(":", 1)[1])
            values[field].append((carrier, raw if IIM_DATASETS[dataset][1] else raw[0]))
    for field, entries in carriers["text"].items():
        present.append("pngText")
        values[field].extend(entries)
    if len(carriers["xmp"]) > 1:
        problems.append(f"{len(carriers['xmp'])} XMP packets")
    return {"values": values, "iimUTF8": utf8, "problems": problems, "carriers": sorted(set(present)), "iimBlocks": iim_blocks}


# ---- comparing a file with an expectation --------------------------------------------------------

def is_iim(carrier):
    return carrier.startswith("iim:")


def fits_iim(field, text):
    """The value fits its field's IPTC-IIM dataset (bytes); a longer one must be carried by XMP only."""
    return len(text.encode("utf-8")) <= (IIM_KEYWORD_BYTES if field == "keywords" else IIM_BOUNDS[field])


def xmp_only_note(field):
    return f"{field}: XMP only, too long for IIM"


def iim_matches(raw, expected, dataset, utf8):
    """How an IIM value relates to the expected text: "equal", "cut" (a shorter prefix of it: a value
    is written whole or not at all, so this is a failure), "undetermined" (non-ASCII text in a block
    that does not declare UTF-8), or "different"."""
    wanted = expected.encode("utf-8")
    if raw == wanted:
        return "equal"
    if raw and len(raw) < len(wanted) and wanted.startswith(raw):
        return "cut"
    if not utf8 and not expected.isascii():
        return "undetermined"
    return "different"


def compare_text(reading, field, expected):
    """A text field against the exact expected value. Returns (ok, detail). An IPTC-IIM carrier must
    hold the value whole; a value longer than its IIM dataset bound must have no IIM carrier at all
    (XMP only); a cut IIM value fails."""
    entries = reading["values"][field]
    exact, problems, notes = [], [], []
    for carrier, value in entries:
        if is_iim(carrier):
            dataset = int(carrier.rsplit(":", 1)[1])
            raws = value if isinstance(value, list) else [value]
            states = [iim_matches(raw, expected, dataset, reading["iimUTF8"]) for raw in raws]
            if not fits_iim(field, expected):
                problems.append(f"{carrier} beside a {len(expected.encode('utf-8'))}-byte value that IPTC-IIM cannot hold "
                                f"({IIM_BOUNDS[field]} bytes): the value is XMP only")
            elif "cut" in states:
                problems.append(f"{carrier} holds a cut value {[raw.decode('utf-8', 'replace') for raw in raws]!r}")
            elif len(raws) != 1 or "different" in states:
                problems.append(f"{carrier} holds {[raw.decode('utf-8', 'replace') for raw in raws]!r}")
            elif states[0] != "equal":
                notes.append(f"{carrier} {states[0]}")
        elif isinstance(value, list):
            if value == [expected]:
                exact.append(carrier)
            else:
                problems.append(f"{carrier} holds {value!r}")
        elif value == expected:
            exact.append(carrier)
        else:
            problems.append(f"{carrier} holds {value!r}")
    if not exact:
        problems.append("no XMP, Exif or PNG text carrier holds the value")
    return not problems, {"carriers": exact, "notes": notes, "problems": problems}


def compare_list(reading, field, expected, fmt=None):
    """`keywords` or `hierarchical` against the expected list (order does not matter: rdf:Bag). The
    IPTC-IIM keyword dataset holds whole keywords of the list, each at most 64 bytes, never a cut or
    an unexpected one. A partial IIM list FAILS, except in a JPEG or TIFF (`fmt`), where batch B1-J
    (ADR-096 item 3) makes IIM best effort: there it is a note, and whether it is the longest prefix
    and recorded is ``iim_keyword_problems`` (it needs the record)."""
    entries = reading["values"][field]
    exact, problems, notes = [], [], []
    for carrier, value in entries:
        if is_iim(carrier):
            dataset = int(carrier.rsplit(":", 1)[1])
            remaining = list(expected)
            for raw in value:
                if len(raw) > IIM_KEYWORD_BYTES:
                    problems.append(f"{carrier} holds a {len(raw)}-byte keyword, over IPTC-IIM's {IIM_KEYWORD_BYTES} bytes")
                    continue
                match = next((text for text in remaining if iim_matches(raw, text, dataset, reading["iimUTF8"]) in ("equal", "undetermined")), None)
                if match is None:
                    cut = any(iim_matches(raw, text, dataset, True) == "cut" for text in remaining)
                    problems.append(f"{carrier} holds {raw.decode('utf-8', 'replace')!r}, which is "
                                    + ("a cut keyword" if cut else "not expected"))
                else:
                    remaining.remove(match)
            if remaining and fmt in IIM_PREFIX_FORMATS:
                notes.append(f"{carrier} holds {len(value)} of {len(expected)} keywords")
            elif remaining and not problems:
                problems.append(f"{carrier} lacks {remaining[:5]!r} (a partial IPTC-IIM list)")
        elif sorted(value) == sorted(expected):
            exact.append(carrier)
            if value != expected:
                notes.append(f"{carrier} in another order")
        else:
            missing = sorted(set(expected) - set(value))[:5]
            extra = sorted(set(value) - set(expected))[:5]
            problems.append(f"{carrier}: missing {missing!r}, unexpected {extra!r}, {len(value)} entries for {len(expected)}")
    if expected and not exact:
        problems.append("no XMP carrier holds the list")
    return not problems, {"carriers": exact, "notes": notes, "problems": problems}


def present_carriers(reading, field):
    return [carrier for carrier, _ in reading["values"][field]]


def plain_values(reading, field):
    """Every value a file carries for a field, as NFC text (IIM decoded leniently), for the embedded-side containment check."""
    out = []
    for carrier, value in reading["values"][field]:
        for item in (value if isinstance(value, list) else [value]):
            text = item.decode("utf-8", "replace") if isinstance(item, (bytes, bytearray)) else item
            out.append((carrier, nfc(text.strip())))
    return out


# ---- the file's own value (the embedded side) ----------------------------------------------------

IPTC_CLASS = ("iim:", "xmp:dc:", "xmp:photoshop:", "xmp:Iptc4xmpCore:")
EXIF_CLASS = ("exif:", "xmp:tiff:")


def fits_bound(field, text):
    """A value may be written for `field`: the caption up to the catalog's 2,000 characters, the others up to 1,024 UTF-8 bytes."""
    return len(text) <= CAPTION_BOUND_SCALARS if field == "caption" else len(text.encode("utf-8")) <= TEXT_BOUND_BYTES


def file_value(reading, field):
    """What "the file's value" of `field` is in an original, by the rule the Library's Metadata panel
    and the export share: the IPTC value (IIM or its XMP form) when the file has one, else the
    TIFF/Exif one. Returns (value, alternatives, determined): `value` is the chosen text (IPTC by-lines
    joined with ", "), or None when the file declares none; `alternatives` are every text the
    file carries for the field (the single by-lines included); `determined` is False when the IPTC
    carriers disagree with each other (IIM against XMP), which this verifier does not arbitrate."""
    iptc, exif, every = [], [], set()
    for carrier, value in reading["values"][field]:
        items = value if isinstance(value, list) else [value]
        texts = [nfc((item.decode("utf-8", "replace") if isinstance(item, (bytes, bytearray)) else item).strip()) for item in items]
        texts = [text for text in texts if text]
        if not texts:
            continue
        every.update(texts)
        joined = ", ".join(texts)
        every.add(joined)
        if carrier.startswith(IPTC_CLASS):
            iptc.append(joined)
        elif carrier.startswith(EXIF_CLASS):
            exif.append(joined)
    if iptc:
        return iptc[0], every, len(set(iptc)) == 1
    if exif:
        return exif[0], every, len(set(exif)) == 1
    return None, every, True


# ---- the oracle ----------------------------------------------------------------------------------

def admitted_fields(metadata):
    """The policy × field matrix (S21 brief 5.5; ADR-052 item 2), independent of the app's table."""
    policy = metadata.get("policy")
    if policy == "none":
        return set()
    if policy == "copyrightCapture":
        return {"creator", "copyright"}
    if policy == "all":
        fields = {"title", "caption", "creator", "copyright"}
        if not metadata.get("excludeLocation", True):
            fields |= set(LOCATION_FIELDS)
        return fields
    raise ValueError(f"unknown metadata policy {policy!r}")


def writes_keywords(metadata):
    return metadata.get("policy") == "all" and bool(metadata.get("keywords", False))


def removes_person_info(metadata):
    """Person keywords are left out: where keywords are written, unless the settings hold
    `"removePersonInfo": false` (an absent key, as in everything stored before the choice existed, removes them)."""
    return writes_keywords(metadata) and metadata.get("removePersonInfo", True) is not False


def person_name_hits(texts, forbidden):
    """The texts (keywords, or hierarchy paths, whose components are judged one by one) that are a
    person keyword's name or synonym by lookup key."""
    hits = []
    for text in texts:
        parts = text.split(HIERARCHY_SEPARATOR) if HIERARCHY_SEPARATOR in text else [text]
        if any(lookup_key(part) in forbidden for part in parts):
            hits.append(text)
    return hits


def text_occurrences(path, reading, text):
    """Where `text` occurs in a file: in any value of any carrier this reader finds (NFC, case-insensitive),
    and anywhere in the file's bytes as UTF-8, UTF-16 BE or UTF-16 LE. For "this name is nowhere in the file"."""
    found = []
    needle = nfc(text).casefold()
    for field, entries in reading["values"].items():
        for carrier, value in entries:
            for item in (value if isinstance(value, list) else [value]):
                plain = item.decode("utf-8", "replace") if isinstance(item, (bytes, bytearray)) else str(item)
                if needle in nfc(plain).casefold():
                    found.append(f"{carrier} ({field})")
    with open(path, "rb") as handle:
        data = handle.read()
    for encoding in ("utf-8", "utf-16-be", "utf-16-le"):
        for form in {text, nfc(text), unicodedata.normalize("NFD", text)}:
            if form.encode(encoding) in data:
                found.append(f"the file's bytes ({encoding})")
                break
    return sorted(set(found))


def valid_keyword_name(name):
    if not isinstance(name, str) or not 1 <= len(name) <= 256 or nfc(name) != name:
        return False
    if any(ord(c) < 0x20 or ord(c) == 0x7F for c in name):
        return False
    return " ".join(name.split()) == name


def xml_escaped_bytes(text):
    """UTF-8 bytes of `text` as XML element content: `&` is 5 bytes, `<` and `>` are 4."""
    return len(text.encode("utf-8")) + 4 * text.count("&") + 3 * text.count("<") + 3 * text.count(">")


def bounded_keywords(flat, paths):
    """(flat to write, paths to write, reasons) under the size bounds: 1,024 entries and 256 KiB of
    written text for the flat list, 512 paths and 512 KiB for the hierarchy. A list over a bound is
    not written at all (never a partial list); without the flat list the hierarchy is not written either."""
    flat_fits = len(flat) <= FLAT_KEYWORD_BOUND and sum(xml_escaped_bytes(name) for name in flat) <= FLAT_KEYWORD_BYTES
    paths_fit = len(paths) <= HIERARCHY_BOUND and sum(xml_escaped_bytes(path) for path in paths) <= HIERARCHY_BYTES
    reasons = []
    if not flat_fits:
        reasons.append(KEYWORDS_OVER_BOUND)
    if paths:
        if not paths_fit:
            reasons.append(HIERARCHY_OVER_BOUND)
        elif not flat_fits:
            reasons.append(HIERARCHY_WITHOUT_KEYWORDS)
    return (flat if flat_fits else []), (paths if flat_fits and paths_fit else []), reasons


def worst_case_packet():
    """This verifier's own arithmetic for the largest XMP packet the bounds allow (must stay under 1 MiB):
    both keyword lists at their byte bounds; 40 bytes of markup and indentation around each of the
    1,024 + 512 entries; a 2,000-character caption of '&' (10,000 bytes written); the seven
    1,024-byte fields of '&' (5,120 bytes written each), creator and copyright carried twice; 150
    bytes of markup around each of those ten values; 8,192 bytes for the wrapper, namespaces, capture
    fields and padding."""
    text = FLAT_KEYWORD_BYTES + HIERARCHY_BYTES + CAPTION_BOUND_SCALARS * 5 + 9 * TEXT_BOUND_BYTES * 5
    return 8192 + text + 10 * 150 + (FLAT_KEYWORD_BOUND + HIERARCHY_BOUND) * 40


def flatten_keywords(assigned, rows, remove_person=False, left_out=None):
    """(flat, hierarchical) of the keyword IDs `assigned`, by each keyword's export flags, whole
    (the size bounds are `bounded_keywords`).

    `remove_person` ("Remove person info"): a keyword marked as a person (`is_person`) counts as
    not set to export: on the photo it contributes nothing (no name, no synonym, no path, and its
    ancestors are not added because of it), and as an ancestor it is skipped like a non-exporting
    one. `left_out`, when given, is a set that receives the IDs of the person keywords that were
    left out although they are live and set to export (the item's record counts them).

    `rows`: {id: {"parent", "name", "synonyms", "include", "parents", "exportSynonyms", "deleted"}}.
    A keyword that is deleted or not set to export contributes nothing. With "export containing
    keywords" each live ancestor set to export is exported; one that is not is skipped; a deleted
    or missing parent ends the walk. Exported keywords with "export synonyms" add their synonyms.
    Flat: distinct by lookup key (the spelling first in UTF-8 byte order), ordered by key bytes.
    Hierarchical: the exported components from the root, joined with "|"; a path with a component
    that holds "|" is left out."""
    names, paths = {}, set()

    def add(name):
        key = lookup_key(name)
        if key not in names or name.encode("utf-8") < names[key].encode("utf-8"):
            names[key] = name

    def exports(identifier, row):
        if not row["include"]:
            return False
        if remove_person and row.get("person"):
            if left_out is not None:
                left_out.add(identifier)
            return False
        return True

    for keyword in assigned:
        row = rows.get(keyword)
        if row is None or row["deleted"] or not exports(keyword, row):
            continue
        exported = [row]
        if row["parents"]:
            visited, current = {keyword}, row["parent"]
            while current is not None and current in rows and not rows[current]["deleted"] and len(visited) <= MAX_DEPTH \
                    and current not in visited:
                visited.add(current)
                parent = rows[current]
                if exports(current, parent):
                    exported.append(parent)
                current = parent["parent"]
        for entry in exported:
            add(entry["name"])
            if entry["exportSynonyms"]:
                for synonym in entry["synonyms"]:
                    if valid_keyword_name(synonym):
                        add(synonym)
        components = [entry["name"] for entry in reversed(exported)]
        if not any(HIERARCHY_SEPARATOR in component for component in components):
            paths.add(HIERARCHY_SEPARATOR.join(components))
    flat = [names[key] for key in sorted(names, key=lambda key: key.encode("utf-8"))]
    ordered = sorted(paths, key=lambda path: (lookup_key(path).encode("utf-8"), path.encode("utf-8")))
    return flat, ordered


def expectation(fields, keyword_ids, keyword_rows, metadata):
    """What an output of a revision with the explicit `fields` and `keyword_ids` must carry under `metadata`.

    {field: ("value", text) | ("absent", reason) | ("embedded", None)} for the eight text fields,
    "keywords" and "hierarchical": ("list", [...]) | ("absent", reason), "catalogFields": the names
    the item's provenance must list, "notes": what it must note, and "xmpOnly": the fields whose
    value is too long for its IPTC-IIM dataset (XMP only, no IIM carrier). Bounds: the caption up to
    2,000 characters, the other fields up to 1,024 UTF-8 bytes; a longer value is absent."""
    admitted = admitted_fields(metadata)
    out, catalog = {}, []
    names = {"title": "Title", "caption": "Caption", "creator": "Creator", "copyright": "Copyright", "sublocation": "Sublocation",
             "city": "City", "state": "State", "country": "Country"}
    for field in FIELDS:
        if field not in admitted:
            out[field] = ("absent", "the policy does not write this field")
        elif field not in fields:
            out[field] = ("embedded", None)
        else:
            catalog.append(names[field])
            value = fields[field]
            if value == "":
                out[field] = ("absent", "explicitly empty in the catalog")
            elif not fits_bound(field, value):
                out[field] = ("absent", "longer than its bound")
            else:
                out[field] = ("value", value)
    # "Remove person info" (on unless the settings say `"removePersonInfo": false`; settings written
    # before the choice existed have no such key and remove person info): the lists without the people.
    every_flat, every_path = flatten_keywords(keyword_ids, keyword_rows)
    removes = removes_person_info(metadata)
    left_out = set()
    flat, hierarchical = flatten_keywords(keyword_ids, keyword_rows, remove_person=True, left_out=left_out) if removes else (every_flat, every_path)
    not_written = [f"{names[field]} (longer than {'2,000 characters' if field == 'caption' else '1,024 bytes'})"
                   for field in FIELDS if out[field] == ("absent", "longer than its bound")]
    out["computedKeywords"] = None
    out["personInfo"] = None
    out["personNames"] = set()
    # The Keywords choice applies to a photo with an exportable keyword at all (people included): the
    # item's record then says whether people were left out, even when nothing is left to write.
    if writes_keywords(metadata) and (every_flat or every_path):
        out["personInfo"] = {"removed": removes, "leftOut": len(left_out) if removes else None}
        if removes:
            # Every name a person keyword of this catalog could put into a file (its name and synonyms),
            # by lookup key, except a name an exported non-person keyword legitimately has too.
            allowed = {lookup_key(name) for name in flat}
            out["personNames"] = {lookup_key(name) for row in keyword_rows.values() if row.get("person")
                                  for name in [row["name"]] + list(row["synonyms"])} - allowed
        written_flat, written_paths, reasons = bounded_keywords(flat, hierarchical)
        over = "over the export size bound" if flat or hierarchical else "person info removed: no other keyword is exported"
        out["keywords"] = ("list", written_flat) if written_flat else ("absent", over)
        out["hierarchical"] = ("list", written_paths) if written_paths else ("absent", over if hierarchical or not flat else "no hierarchy entry")
        catalog.append("Keywords")
        not_written += reasons
        out["computedKeywords"] = (flat, hierarchical)
    else:
        reason = "the photo has no exported keyword" if writes_keywords(metadata) else "keywords are not written by these settings"
        out["keywords"] = ("absent", reason)
        out["hierarchical"] = ("absent", reason)
    out["catalogFields"] = catalog
    # What the item's record must list as not written (a value over its bound is never silently missing).
    out["notWritten"] = not_written
    # The IPTC-IIM rule (All supported only: no other policy writes IPTC text): a catalog value longer
    # than its IIM dataset bound is carried by XMP only, whole, and the item's record says so, per
    # field in panel order; a keyword list with one keyword over 64 bytes has no IIM keyword dataset.
    all_supported = metadata.get("policy") == "all"
    out["xmpOnly"] = [field for field in FIELDS if all_supported and out[field][0] == "value" and not fits_iim(field, out[field][1])]
    out["captionXMPOnly"] = "caption" in out["xmpOnly"]
    out["keywordsXMPOnly"] = out["keywords"][0] == "list" and any(not fits_iim("keywords", text) for text in out["keywords"][1])
    out["notes"] = [xmp_only_note(field) for field in out["xmpOnly"]] + ([KEYWORDS_XMP_ONLY_NOTE] if out["keywordsXMPOnly"] else [])
    return out


def keyword_rows(connection):
    """The keyword rows by ID, with `person` from `keywords.is_person` (false in a catalog without that column)."""
    rows = {}
    has_person = any(column[1] == "is_person" for column in connection.execute("PRAGMA table_info(keywords)"))
    person = "is_person" if has_person else "0"
    for keyword, parent, name, synonyms, include, parents, export_synonyms, deleted, is_person in connection.execute(
            "SELECT keyword_id, parent_id, name, synonyms, include_on_export, export_parents, export_synonyms, deleted_sequence, "
            f"{person} FROM keywords"):
        try:
            listed = json.loads(synonyms) if synonyms is not None else []
        except (ValueError, TypeError):
            listed = []
        rows[bytes(keyword)] = {"parent": bytes(parent) if parent is not None else None, "name": name,
                                "synonyms": [s for s in listed if isinstance(s, str)] if isinstance(listed, list) else [],
                                "include": include == 1, "parents": parents == 1, "exportSynonyms": export_synonyms == 1,
                                "deleted": deleted is not None, "person": is_person == 1}
    return rows


def item_catalog_fields(connection):
    """{(job ID bytes, item ID): {field: text}}: the explicit catalog values of each export item's frozen
    revision ({} for a revision without a set). Empty for a catalog without the descriptive tables.
    A revision that names a set which is not stored, does not hash to its key or does not parse
    gives None, never {}: the export must fail such an item, so "the catalog sets nothing, the
    original decides" would be the wrong expectation for it.
    For other verifiers that must know which values of an output come from the catalog (see the
    V163 note in `s21e_realuse.py`)."""
    import hashlib
    import catalog_descriptive_checks
    tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    columns = {row[1] for row in connection.execute("PRAGMA table_info(revisions)")}
    if not {"job_items", "descriptive_sets"} <= tables or "descriptive_hash" not in columns:
        return {}
    out = {}
    for job, item, digest, body in connection.execute(
            """SELECT i.job_id, i.item_id, r.descriptive_hash, s.body FROM job_items i
               LEFT JOIN revisions r ON r.revision_id = i.revision_id AND r.variant_id = i.variant_id
               LEFT JOIN descriptive_sets s ON s.descriptive_hash = r.descriptive_hash"""):
        fields = {}
        if digest is not None:
            fields = None
            if body is not None and hashlib.sha256(bytes(body)).digest() == bytes(digest):
                try:
                    fields, _ = catalog_descriptive_checks.parse_body(bytes(body), "frozen revision")
                except ValueError:
                    fields = None
        out[(bytes(job), item)] = fields
    return out


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    target = sys.argv[1]
    result = read_descriptive(target, sys.argv[2] if len(sys.argv) > 2 else None)
    printable = {field: [(carrier, [v.decode("utf-8", "replace") if isinstance(v, bytes) else v for v in value]
                          if isinstance(value, list) else (value.decode("utf-8", "replace") if isinstance(value, bytes) else value))
                         for carrier, value in entries] for field, entries in result["values"].items() if entries}
    fmt = sys.argv[2] if len(sys.argv) > 2 else format_of(target)
    iim = [{"bytes": block["bytes"], "datasets": [f"{record}:{dataset}/{length}" for record, dataset, length in block["datasets"]],
            "problems": block["problems"]} for block in result["iimBlocks"]]
    print(json.dumps({"values": printable, "carriers": result["carriers"], "iimUTF8": result["iimUTF8"], "problems": result["problems"],
                      "iim": iim, "iimBoundProblems": iim_bound_problems(result, fmt)},
                     ensure_ascii=False, indent=2, sort_keys=True))
