#!/usr/bin/env python3
"""Synthetic seeds of the S22c native preset document (NativePresetDocument: the stored form of a
preset made in TruongRoom). Invented UUIDs and values only. Writes the seeds and expect.json next to
this script (`accept`, or `reject:<ParseFailure kind>`), used by FuzzNativePresetDocument on Linux
and by NativePresetDocumentTests (seeded mutations) on macOS.
"""

import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
NS = "http://ns.truongroom.app/develop-preset/1.0/"
RDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
UUID = "0123456789ABCDEF0123456789ABCDEF"
VERSION = "20000000-0000-4000-8000-000000000001"


def document(attributes, elements="", root_extra="", namespace=NS):
    text = '<x:xmpmeta xmlns:x="adobe:ns:meta/"%s>\n <rdf:RDF xmlns:rdf="%s">\n  <rdf:Description rdf:about=""\n    xmlns:trp="%s"' % (
        root_extra, RDF, namespace)
    for name, value in attributes:
        text += '\n    %s="%s"' % (name, value)
    if elements:
        text += ">\n" + elements + "  </rdf:Description>\n"
    else:
        text += "/>\n"
    return (text + " </rdf:RDF>\n</x:xmpmeta>\n").encode("utf-8")


BASE = [("trp:FormatVersion", "1"), ("trp:PresetUUID", UUID), ("trp:VersionID", VERSION)]
SEQ = "   <trp:toneCurve.master>\n    <rdf:Seq>\n     <rdf:li>0, 0</rdf:li>\n     <rdf:li>255, 255</rdf:li>\n    </rdf:Seq>\n   </trp:toneCurve.master>\n"
BAG = SEQ.replace("rdf:Seq", "rdf:Bag")

SEEDS = {
    "01-exposure.xmp": (document(BASE + [("trp:exposure.ev", "+0.37")]), "accept"),
    "02-sequence.xmp": (document(BASE + [("trp:exposure.ev", "-1.50")], SEQ), "accept"),
    "03-unknown-path.xmp": (document(BASE + [("trp:exposure.ev", "0.00"), ("trp:future.setting", "7")]), "accept"),
    "04-format-2.xmp": (document([("trp:FormatVersion", "2")] + BASE[1:] + [("trp:exposure.ev", "+0.10")]), "reject:unsupported"),
    "05-foreign-namespace.xmp": (document(BASE + [("trp:exposure.ev", "+0.10")]).replace(
        b'trp:exposure.ev="+0.10"', b'trp:exposure.ev="+0.10"\n    xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"\n    crs:Exposure2012="+0.10"'),
        "reject:malformed"),
    "06-duplicate.xmp": (document(BASE + [("trp:toneCurve.master", "1")], SEQ), "reject:malformed"),
    "07-bag.xmp": (document(BASE, BAG), "reject:malformed"),
    "08-lowercase-uuid.xmp": (document([BASE[0], ("trp:PresetUUID", UUID.lower()), BASE[2], ("trp:exposure.ev", "+0.10")]), "reject:malformed"),
    "09-no-settings.xmp": (document(BASE), "reject:malformed"),
    "10-toolkit.xmp": (document(BASE + [("trp:exposure.ev", "+0.10")], root_extra=' x:xmptk="Other"'), "reject:malformed"),
}


def main():
    expect = {}
    for name, (data, verdict) in sorted(SEEDS.items()):
        with open(os.path.join(HERE, name), "wb") as handle:
            handle.write(data)
        expect[name] = verdict
    with open(os.path.join(HERE, "expect.json"), "w", encoding="utf-8") as handle:
        json.dump(expect, handle, indent=2, sort_keys=True)
        handle.write("\n")


if __name__ == "__main__":
    main()
