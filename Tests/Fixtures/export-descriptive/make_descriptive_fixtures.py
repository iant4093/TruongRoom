#!/usr/bin/env python3
"""Synthetic JPEG originals with embedded descriptive metadata for S21e (catalog metadata in exports).

Standard library only. The pixels come from `Tests/Fixtures/rendered/make_rendered_fixtures.py`
(the project's own baseline JPEG writer and test picture); this script adds the metadata
segments, written here from the public specifications: an Exif stream (Artist, Copyright), an
IPTC-IIM block in a Photoshop resource (title, caption, by-line, copyright notice, keywords,
city, state, country, sublocation; declared UTF-8) and an XMP packet with the same values. The
files are project-made and contain no private data.

  make_descriptive_fixtures.py [--out <folder>] [--check]
        writes the committed tiny fixtures (64x32) and expected.json next to this script, or with
        --check verifies that the committed files equal what this script generates
  make_descriptive_fixtures.py --large <folder> [--width 1536 --height 1024]
        writes the same three files at a size worth looking at, for the real-use run (never committed)

The three files:
  embedded-iptc.jpg       Exif Artist and Copyright; IIM and XMP title, caption, creator, copyright,
                          two keywords and location text: the "embedded side" of every field
  embedded-exif-only.jpg  Exif Artist and Copyright only (what a camera writes)
  embedded-none.jpg       no descriptive metadata at all

Two more files exist only for the independent verifier's reader (they are not originals of the
real-use run and `--large` does not write them):
  extended-xmp.jpg        a standard XMP packet (title) that names an Extended XMP by GUID, and that
                          Extended XMP in four APP1 `http://ns.adobe.com/xmp/extension/` segments
                          (XMP specification part 3, 1.1.3.1): 24 keywords and 12 hierarchy paths
  multi-app13.jpg         one Photoshop resource block with IPTC-IIM (title, 12 keywords) split over
                          two APP13 segments in the middle of a dataset

expected.json lists, per file, the values an importer should find (`declared`) and the values
each carrier holds, for the Swift tests and the independent verifier's self-check
(`readerFixtures` for the two reader files).
"""

import argparse
import hashlib
import json
import os
import struct
import sys
from xml.sax.saxutils import escape

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "rendered"))
import make_rendered_fixtures as rendered  # noqa: E402

WIDTH, HEIGHT = 64, 32
VALUES = {
    "title": "Embedded title — 京都",
    "caption": "Embedded caption\nsecond line",
    "creator": "Fixture Author",
    "copyright": "© Fixture Rights",
    "keywords": ["fixture-keyword", "桜"],
    "city": "Fixture City",
    "state": "Fixture State",
    "country": "Fixtureland",
    "sublocation": "Fixture Quarter",
}


def exif_segment(artist, copyright_text):
    """Little-endian Exif: IFD0 with Orientation (274) = 1 and Artist (315) and Copyright (33432) as UTF-8 text.

    Lease 12: an IFD0 holding only Artist and Copyright is read by ImageIO (macOS 27.0.1) without the Artist, so the
    app never saw the file's creator (S21e V193); a camera's IFD0 always has more tags. Orientation 1 changes no pixel
    and is no capture field, and with it ImageIO returns both."""
    values = [(0x0112, 3, 1, struct.pack("<H", 1)), (0x013B, 2, None, artist.encode("utf-8") + b"\0"),
              (0x8298, 2, None, copyright_text.encode("utf-8") + b"\0")]
    data_at = 8 + 2 + 12 * len(values) + 4
    directory, extra = struct.pack("<H", len(values)), b""
    for tag, kind, count, payload in values:
        count = len(payload) if count is None else count
        if len(payload) <= 4:
            directory += struct.pack("<HHI", tag, kind, count) + payload.ljust(4, b"\0")
        else:
            directory += struct.pack("<HHII", tag, kind, count, data_at + len(extra))
            extra += payload + (b"\0" if len(payload) % 2 else b"")
    return (0xE1, b"Exif\0\0" + b"II*\0" + struct.pack("<I", 8) + directory + struct.pack("<I", 0) + extra)


def iim_segment(values):
    """APP13: a Photoshop 3.0 image resource 0x0404 holding IIM record 2 (1:90 declares UTF-8)."""
    datasets = [(5, values["title"]), (120, values["caption"]), (80, values["creator"]), (116, values["copyright"]),
                (90, values["city"]), (92, values["sublocation"]), (95, values["state"]), (101, values["country"])]
    datasets += [(25, keyword) for keyword in values["keywords"]]
    block = b"\x1c\x01\x5a\x00\x03\x1b%G"
    for dataset, text in datasets:
        raw = text.encode("utf-8")
        block += b"\x1c\x02" + bytes([dataset]) + struct.pack(">H", len(raw)) + raw
    resource = b"8BIM" + struct.pack(">H", 0x0404) + b"\0\0" + struct.pack(">I", len(block)) + block + (b"\0" if len(block) % 2 else b"")
    return (0xED, b"Photoshop 3.0\0" + resource)


def xmp_segment(values):
    def alt(tag, text):
        return f'<{tag}><rdf:Alt><rdf:li xml:lang="x-default">{escape(text)}</rdf:li></rdf:Alt></{tag}>'

    def array(tag, kind, items):
        return f"<{tag}><rdf:{kind}>" + "".join(f"<rdf:li>{escape(item)}</rdf:li>" for item in items) + f"</rdf:{kind}></{tag}>"

    body = ('<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="TruongRoom fixture"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
            '<rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/" '
            'xmlns:Iptc4xmpCore="http://iptc.org/std/Iptc4xmpCore/1.0/xmlns/">'
            + alt("dc:title", values["title"]) + alt("dc:description", values["caption"]) + alt("dc:rights", values["copyright"])
            + array("dc:creator", "Seq", [values["creator"]]) + array("dc:subject", "Bag", values["keywords"])
            + f"<photoshop:City>{escape(values['city'])}</photoshop:City><photoshop:State>{escape(values['state'])}</photoshop:State>"
            + f"<photoshop:Country>{escape(values['country'])}</photoshop:Country>"
            + f"<Iptc4xmpCore:Location>{escape(values['sublocation'])}</Iptc4xmpCore:Location>"
            + "</rdf:Description></rdf:RDF></x:xmpmeta>")
    packet = '<?xpacket begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"?>' + body + '<?xpacket end="w"?>'
    return (0xE1, b"http://ns.adobe.com/xap/1.0/\0" + packet.encode("utf-8"))


READER_VALUES = {
    "title": "Extended XMP title",
    "keywords": [f"extended-keyword-{index:02d}-京都" for index in range(24)],
    "hierarchical": [f"Fixture|Group {index % 3}|extended-keyword-{index:02d}-京都" for index in range(12)],
    "iimTitle": "Split IIM title",
    "iimKeywords": [f"split-keyword-{index:02d}" for index in range(12)],
}
EXTENDED_SIGNATURE = b"http://ns.adobe.com/xmp/extension/\0"


def extended_xmp_segments(title, keywords, paths, portion=700):
    """The standard packet and the Extended XMP segments of one XMP that is split in two (XMP part 3,
    1.1.3.1): the extended part is its own serialized x:xmpmeta without a packet wrapper; its MD5,
    as 32 upper-case hexadecimal digits, is the GUID the standard packet names in
    xmpNote:HasExtendedXMP; each segment carries the GUID, the full length and the portion's offset."""
    def array(tag, items):
        return f"<{tag}><rdf:Bag>" + "".join(f"<rdf:li>{escape(item)}</rdf:li>" for item in items) + f"</rdf:Bag></{tag}>"

    extended = ('<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="TruongRoom fixture"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
                '<rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:lr="http://ns.adobe.com/lightroom/1.0/">'
                + array("dc:subject", keywords) + array("lr:hierarchicalSubject", paths)
                + "</rdf:Description></rdf:RDF></x:xmpmeta>").encode("utf-8")
    guid = hashlib.md5(extended).hexdigest().upper()
    body = ('<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="TruongRoom fixture"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
            '<rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:xmpNote="http://ns.adobe.com/xmp/note/" '
            f'xmpNote:HasExtendedXMP="{guid}">'
            f'<dc:title><rdf:Alt><rdf:li xml:lang="x-default">{escape(title)}</rdf:li></rdf:Alt></dc:title>'
            "</rdf:Description></rdf:RDF></x:xmpmeta>")
    packet = '<?xpacket begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"?>' + body + '<?xpacket end="w"?>'
    segments = [(0xE1, b"http://ns.adobe.com/xap/1.0/\0" + packet.encode("utf-8"))]
    for offset in range(0, len(extended), portion):
        segments.append((0xE1, EXTENDED_SIGNATURE + guid.encode("ascii") + struct.pack(">II", len(extended), offset)
                         + extended[offset:offset + portion]))
    return segments, guid, len(extended)


def split_iim_segments(title, keywords, first=150):
    """One Photoshop block (resource 0x0404 with IIM, declared UTF-8) over two APP13 segments; each
    repeats the `Photoshop 3.0` signature and the block continues where the first ended."""
    block = b"\x1c\x01\x5a\x00\x03\x1b%G"
    for dataset, text in [(5, title)] + [(25, keyword) for keyword in keywords]:
        raw = text.encode("utf-8")
        block += b"\x1c\x02" + bytes([dataset]) + struct.pack(">H", len(raw)) + raw
    resource = b"8BIM" + struct.pack(">H", 0x0404) + b"\0\0" + struct.pack(">I", len(block)) + block + (b"\0" if len(block) % 2 else b"")
    return [(0xED, b"Photoshop 3.0\0" + resource[:first]), (0xED, b"Photoshop 3.0\0" + resource[first:])]


def reader_files(width, height):
    image = rendered.picture(width, height)
    planes = rendered.ycbcr_planes(image)
    icc = rendered.icc_markers(rendered.icc_profile("TR Test sRGB", rendered.SRGB))
    extended, _, _ = extended_xmp_segments(READER_VALUES["title"], READER_VALUES["keywords"], READER_VALUES["hierarchical"])
    return {
        "extended-xmp.jpg": rendered.jpeg(planes, width, height, [rendered.JFIF] + extended + icc),
        "multi-app13.jpg": rendered.jpeg(planes, width, height, [rendered.JFIF] + split_iim_segments(
            READER_VALUES["iimTitle"], READER_VALUES["iimKeywords"]) + icc),
    }


def files(width, height):
    image = rendered.picture(width, height)
    planes = rendered.ycbcr_planes(image)
    icc = rendered.icc_markers(rendered.icc_profile("TR Test sRGB", rendered.SRGB))
    exif = exif_segment(VALUES["creator"], VALUES["copyright"])
    return {
        "embedded-iptc.jpg": rendered.jpeg(planes, width, height, [rendered.JFIF, exif, xmp_segment(VALUES), iim_segment(VALUES)] + icc),
        "embedded-exif-only.jpg": rendered.jpeg(planes, width, height, [rendered.JFIF, exif] + icc),
        "embedded-none.jpg": rendered.jpeg(planes, width, height, [rendered.JFIF] + icc),
    }


def expected(built, reader=False):
    text_fields = {key: value for key, value in VALUES.items() if key != "keywords"}
    segments, guid, extended_bytes = extended_xmp_segments(READER_VALUES["title"], READER_VALUES["keywords"], READER_VALUES["hierarchical"])
    reader_part = {"readerFixtures": {
        "extended-xmp.jpg": {"title": READER_VALUES["title"], "keywords": READER_VALUES["keywords"], "hierarchical": READER_VALUES["hierarchical"],
                             "guid": guid, "extendedBytes": extended_bytes, "portions": len(segments) - 1},
        "multi-app13.jpg": {"title": READER_VALUES["iimTitle"], "keywords": READER_VALUES["iimKeywords"], "segments": 2},
    }} if reader else {}
    return {
        **reader_part,
        "generator": "Tests/Fixtures/export-descriptive/make_descriptive_fixtures.py",
        "values": VALUES,
        "files": {
            "embedded-iptc.jpg": {"declared": dict(text_fields, keywords=VALUES["keywords"]),
                                  "carriers": {"exif": ["creator", "copyright"], "iim": sorted(VALUES), "xmp": sorted(VALUES)}},
            "embedded-exif-only.jpg": {"declared": {"creator": VALUES["creator"], "copyright": VALUES["copyright"]},
                                       "carriers": {"exif": ["creator", "copyright"], "iim": [], "xmp": []}},
            "embedded-none.jpg": {"declared": {}, "carriers": {"exif": [], "iim": [], "xmp": []}},
        },
        "sha256": {name: hashlib.sha256(data).hexdigest() for name, data in built.items()},
        "bytes": {name: len(data) for name, data in built.items()},
    }


def write(folder, built, document=None):
    os.makedirs(folder, exist_ok=True)
    for name, data in built.items():
        with open(os.path.join(folder, name), "wb") as handle:
            handle.write(data)
    if document is not None:
        with open(os.path.join(folder, "expected.json"), "w", encoding="utf-8") as handle:
            json.dump(document, handle, indent=1, sort_keys=True, ensure_ascii=False)
            handle.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", default=HERE)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--large")
    parser.add_argument("--width", type=int, default=1536)
    parser.add_argument("--height", type=int, default=1024)
    args = parser.parse_args()
    if args.large:
        if args.width % 16 or args.height % 16:
            raise SystemExit("--width and --height must be multiples of 16")
        built = files(args.width, args.height)
        write(args.large, built, dict(expected(built), width=args.width, height=args.height))
        print(json.dumps({name: len(data) for name, data in built.items()}, sort_keys=True))
        return 0
    built = dict(files(WIDTH, HEIGHT), **reader_files(WIDTH, HEIGHT))
    document = dict(expected(built, reader=True), width=WIDTH, height=HEIGHT)
    if args.check:
        problems = []
        for name, data in built.items():
            path = os.path.join(args.out, name)
            if not os.path.exists(path) or open(path, "rb").read() != data:
                problems.append(name)
        path = os.path.join(args.out, "expected.json")
        if not os.path.exists(path) or json.load(open(path, encoding="utf-8")) != document:
            problems.append("expected.json")
        print("identical" if not problems else "DIFFERENT: " + ", ".join(problems))
        return 1 if problems else 0
    write(args.out, built, document)
    print(f"wrote {len(built)} fixtures and expected.json to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
