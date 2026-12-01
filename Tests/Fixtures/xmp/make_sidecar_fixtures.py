#!/usr/bin/env python3
"""Synthetic XMP photo sidecars for S22b (sidecar read on import; S22 brief sections 9 and 11).

  make_sidecar_fixtures.py           (re)writes Tests/Fixtures/xmp/sidecars/*.xmp, sidecars/MANIFEST.json and
                                     the fuzz seeds Tests/Fixtures/fuzz-seeds/xmp-sidecar/ (all committed)
  make_sidecar_fixtures.py --check   exits 1 when a committed file differs from what this script writes

Everything here is made by the project from public Camera Raw / XMP property names (the Exiv2 tag list,
document 32) with invented values. These are **test vectors with no creative intent**. No byte comes from
a real Lightroom-written sidecar (ADR-049.5: none will be supplied) or from the user's private files; the
real-sidecar case (lab SC-09) stays NOT RUN.

MANIFEST.json states, by hand, what the production reader and adapter must produce for each file when it is
paired with a RAW named `IMG_0001.CR3` whose EXIF orientation is 1: the outcome, the not-applied reason or
the typed error, the flag/rating/label the baseline gets, keywords, lens settings, local corrections, and
(for the build's capability set of crs-map/1, Exposure only) the applied/deferred counts. A later field map
(INT-3, crs-map/2) changes the counts and outcomes of the "partial" vectors; the Swift tests compare those
only under crs-map/1 and check the structural facts under any map.

Standard library only; deterministic.
"""

import hashlib
import json
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "sidecars")
SEEDS = os.path.abspath(os.path.join(HERE, "..", "fuzz-seeds", "xmp-sidecar"))

X = "adobe:ns:meta/"
RDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
CRS = "http://ns.adobe.com/camera-raw-settings/1.0/"
XMP = "http://ns.adobe.com/xap/1.0/"
DC = "http://purl.org/dc/elements/1.1/"
LR = "http://ns.adobe.com/lightroom/1.0/"
TIFF = "http://ns.adobe.com/tiff/1.0/"
TOOLKIT = "TruongRoom synthetic sidecar test vector"


def escape(text):
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def bag(prefix, name, items):
    body = "".join(f"<rdf:li>{escape(item)}</rdf:li>" for item in items)
    return f"   <{prefix}:{name}><rdf:Bag>{body}</rdf:Bag></{prefix}:{name}>\n"


def sidecar(crs=(), xmp=(), tiff=(), elements="", doctype=False):
    """One photo sidecar: crs/xmp/tiff attributes on one rdf:Description, optional element children."""
    attributes = [("crs", k, v) for k, v in crs] + [("xmp", k, v) for k, v in xmp] + [("tiff", k, v) for k, v in tiff]
    lines = "".join(f'\n    {prefix}:{key}="{escape(value)}"' for prefix, key, value in attributes)
    head = '<?xpacket begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"?>\n'
    if doctype:
        head += '<!DOCTYPE x:xmpmeta [<!ENTITY e "entity">]>\n'
    text = (f'{head}<x:xmpmeta xmlns:x="{X}" x:xmptk="{TOOLKIT}">\n <rdf:RDF xmlns:rdf="{RDF}">\n'
            f'  <rdf:Description rdf:about=""\n    xmlns:crs="{CRS}" xmlns:xmp="{XMP}" xmlns:dc="{DC}" xmlns:lr="{LR}"\n'
            f'    xmlns:tiff="{TIFF}"{lines}>\n{elements}  </rdf:Description>\n </rdf:RDF>\n</x:xmpmeta>\n<?xpacket end="w"?>\n')
    return text.encode("utf-8")


def local_corrections(count):
    items = ""
    for index in range(count):
        items += (f'<rdf:li><rdf:Description crs:What="Correction" crs:CorrectionAmount="1" crs:CorrectionActive="true" '
                  f'crs:LocalExposure2012="0.{index + 2}"><crs:CorrectionMasks><rdf:Seq><rdf:li><rdf:Description '
                  f'crs:What="Mask/CircularGradient" crs:MaskValue="1" crs:Top="0.2" crs:Left="0.2" crs:Bottom="0.8" '
                  f'crs:Right="0.8" crs:Angle="0" crs:Midpoint="50" crs:Roundness="0" crs:Feather="50" crs:Flipped="false" '
                  f'crs:Version="2"/></rdf:li></rdf:Seq></crs:CorrectionMasks></rdf:Description></rdf:li>')
    return f"   <crs:MaskGroupBasedCorrections><rdf:Seq>{items}</rdf:Seq></crs:MaskGroupBasedCorrections>\n"


PV = ("ProcessVersion", "15.4")


def expect(outcome, reason=None, error=None, pick=0, rating=None, read_rating=None, label=None, slot=None, keywords=0, lens=False,
           local=0, applied=0, deferred=0, notes=()):
    """`rating`: the baseline's stars; `read_rating`: xmp:Rating as read (the CSV column)."""
    return {"outcome": outcome, "reason": reason, "error": error, "pick": pick, "rating": rating if rating is not None else 0,
            "readRating": read_rating, "label": label, "labelSlot": slot, "keywords": keywords, "lensSettings": lens,
            "localCorrections": local, "exposureOnly": {"applied": applied, "deferred": deferred}, "notes": list(notes)}


def vectors():
    yield "sc-01-as-shot-exposure.xmp", sidecar(
        crs=[PV, ("WhiteBalance", "As Shot"), ("Temperature", "5200"), ("Tint", "+3"), ("Exposure2012", "+0.50")],
        xmp=[("Rating", "3"), ("Label", "Red")]), expect("partial", rating=3, read_rating=3, label="Red", slot="red", applied=1, deferred=1)
    yield "sc-02-exposure-only.xmp", sidecar(crs=[PV, ("Exposure2012", "-1.25")]), expect("fully", applied=1)
    yield "sc-03-custom-white-balance.xmp", sidecar(
        crs=[PV, ("WhiteBalance", "Custom"), ("Temperature", "4800"), ("Tint", "-5")]), expect("partial", deferred=3)
    yield "sc-04-sparse-contrast.xmp", sidecar(crs=[PV, ("Contrast2012", "+10")]), expect("partial", deferred=1)
    yield "sc-05-rating-reject.xmp", sidecar(xmp=[("Rating", "-1")]), expect(
        "metadataOnly", pick=-1, rating=0, read_rating=-1, notes=["xmp:Rating -1 (reject) read as the Rejected flag with no rating"])
    yield "sc-06-label-bridge.xmp", sidecar(crs=[PV, ("Exposure2012", "0.30")], xmp=[("Label", "Approved")]), expect(
        "fully", label="Approved", slot="green", applied=1)
    yield "sc-07-label-review-status.xmp", sidecar(xmp=[("Label", "To Print"), ("Rating", "5")]), expect(
        "metadataOnly", rating=5, read_rating=5, label="To Print", slot="purple")
    yield "sc-08-label-unmatched.xmp", sidecar(xmp=[("Label", "Client pick")]), expect(
        "metadataOnly", label="Client pick", notes=["the label text matches none of the three known label sets; no label was set"])
    yield "sc-09-raw-file-name-mismatch.xmp", sidecar(crs=[PV, ("RawFileName", "OTHER_9999.CR3"), ("Exposure2012", "1.00")],
                                                       xmp=[("Rating", "2")]), expect("notApplied", reason="namesAnotherFile")
    yield "sc-10-already-applied.xmp", sidecar(crs=[PV, ("AlreadyApplied", "True"), ("Exposure2012", "1.00")]), expect(
        "notApplied", reason="alreadyApplied")
    yield "sc-11-preset-next-to-photo.xmp", sidecar(crs=[("PresetType", "Normal"), PV, ("UUID", "0" * 31 + "1"), ("Exposure2012", "1.00")]), expect(
        "notApplied", reason="presetFile")
    yield "sc-12-process-11.xmp", sidecar(crs=[("ProcessVersion", "11.0"), ("Exposure2012", "0.75")]), expect(
        "fully", applied=1, notes=["Made for an older Lightroom process version; the look may differ."])
    yield "sc-13-process-5-7.xmp", sidecar(crs=[("ProcessVersion", "5.7"), ("Exposure", "0.50")], xmp=[("Rating", "4")]), expect(
        "notApplied", reason="processVersionUnsupported", rating=4, read_rating=4)
    yield "sc-14-doctype.xmp", sidecar(crs=[PV, ("Exposure2012", "0.50")], doctype=True), expect("unreadable", error="parse.unsupported")
    yield "sc-15-utf16.xmp", "﻿".encode("utf-16-le") + sidecar(crs=[PV]).decode("utf-8").encode("utf-16-le"), expect(
        "unreadable", error="parse.unsupported")
    yield "sc-16-local-corrections.xmp", sidecar(crs=[PV, ("Exposure2012", "0.20")], elements=local_corrections(2)), expect(
        "partial", local=2, applied=1)
    yield "sc-17-lens-settings.xmp", sidecar(crs=[PV, ("Exposure2012", "0.10"), ("LensProfileEnable", "1")]), expect(
        "partial", lens=True, applied=1, deferred=1)
    yield "sc-18-invalid-value.xmp", sidecar(crs=[PV, ("Exposure2012", "+9.00")], xmp=[("Rating", "4")]), expect(
        "notApplied", reason="invalidSettings", rating=4, read_rating=4)
    yield "sc-19-keywords.xmp", sidecar(elements=bag("dc", "subject", ["France", "Birds"]) + bag(
        "lr", "hierarchicalSubject", ["Places|Europe|France", "Animals|Birds"])), expect("metadataOnly", keywords=2)
    yield "sc-20-orientation.xmp", sidecar(tiff=[("Orientation", "6")], crs=[PV, ("Exposure2012", "0.40")]), expect(
        "fully", applied=1, notes=["rotation in sidecar not applied (unverified)"])
    yield "sc-21-truncated.xmp", sidecar(crs=[PV, ("Exposure2012", "0.50")])[:300], expect("unreadable", error="parse.malformed")
    yield "sc-22-element-form.xmp", (
        f'<x:xmpmeta xmlns:x="{X}"><rdf:RDF xmlns:rdf="{RDF}"><rdf:Description rdf:about="" xmlns:crs="{CRS}" xmlns:xmp="{XMP}">'
        f'<crs:ProcessVersion>15.4</crs:ProcessVersion><crs:Exposure2012>+0.65</crs:Exposure2012><xmp:Rating>1</xmp:Rating>'
        f'</rdf:Description></rdf:RDF></x:xmpmeta>').encode("utf-8"), expect("fully", rating=1, read_rating=1, applied=1)
    yield "sc-23-rating-invalid.xmp", sidecar(xmp=[("Rating", "7")]), expect(
        "metadataOnly", notes=["xmp:Rating not applied: outside the documented range"])


def write_all(check):
    produced = {}
    manifest = {"rawFileName": "IMG_0001.CR3", "exifOrientation": 1, "capabilityMap": "crs-map/1", "vectors": {}}
    for name, data, expected in vectors():
        produced[os.path.join(OUT, name)] = data
        produced[os.path.join(SEEDS, name)] = data
        entry = dict(expected)
        entry["byteLength"] = len(data)
        entry["sha256"] = hashlib.sha256(data).hexdigest()
        manifest["vectors"][name] = entry
    seeds_expect = {name: ("reject:" + entry["error"].split(".", 1)[1] if entry["outcome"] == "unreadable" else "accept")
                    for name, entry in manifest["vectors"].items()}
    produced[os.path.join(OUT, "MANIFEST.json")] = (json.dumps(manifest, indent=1, sort_keys=True) + "\n").encode("utf-8")
    produced[os.path.join(SEEDS, "expect.json")] = (json.dumps(seeds_expect, indent=2, sort_keys=True) + "\n").encode("utf-8")
    problems = []
    for path, data in sorted(produced.items()):
        if check:
            try:
                with open(path, "rb") as handle:
                    if handle.read() != data:
                        problems.append(path)
            except FileNotFoundError:
                problems.append(path)
        else:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as handle:
                handle.write(data)
    if check:
        for folder in (OUT, SEEDS):
            for name in os.listdir(folder) if os.path.isdir(folder) else []:
                if os.path.join(folder, name) not in produced:
                    problems.append(os.path.join(folder, name) + " (not produced)")
    return problems


def main():
    check = "--check" in sys.argv[1:]
    problems = write_all(check)
    if problems:
        print("make_sidecar_fixtures: out of date:\n  " + "\n  ".join(os.path.relpath(p, HERE) for p in problems))
        return 1
    print("make_sidecar_fixtures: " + ("up to date" if check else "written"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
