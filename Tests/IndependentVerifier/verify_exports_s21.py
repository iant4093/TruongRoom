#!/usr/bin/env python3
"""Independent verifier of S21 export outputs: every format, depth and color space (S21 brief
section 6.5, V158–V167, plus the format-independent S06 assertions V61, V67, V69, V70, V72).
S21b: output sizes after resize (V159), the output-stage provenance and the resolution (V167).

Standard library only for the structure and the tags: the JPEG and TIFF readers of
verify_exports.py, png_reader.py (PNG), isobmff_boxes.py (HEIC, AVIF, JPEG XL container and
codestream header, ICC) and the color math written here. Two outside readers are used when they
are installed and their absence is reported, never passed over: `exiftool` (not Apple; metadata
and dimensions) and `sips` (ImageIO in a separate process; dimensions). Pixel agreement (V162) is
export_pixels_s21.py, which needs the pinned test-only venv. The catalog is opened read-only and
no app-reported status is trusted.

  verify_exports_s21.py --package <catalog.trcat> --root <destination folder> [--root …]
                        [--source-root NAME=PATH …] [--placed <json>] [--commands <jsonl>]
                        [--observations <jsonl>] [--frames <app frames.jsonl>] [--job <uuid>]
                        [--originals-manifest <json> --originals-root <dir>] [--counts-before <json>]
                        [--print-counts] [--output verification.json]

Assertions (each PASS, FAIL, or NOT RUN with the reason; an empty set is never a pass):
  V158 every succeeded item's file exists with the recorded size and SHA-256; no own-pattern
       `.truongroom-export-…` file and no other hidden file (an ImageIO temporary) is left in a
       destination; every regular file there is accounted for
  V159 dimensions from this parser, exiftool and sips equal the expected output size: the
       original's oriented size put through the resize rule of brief 3.2, computed here from the
       frozen intent by export_output_size.py (written separately from the app's rule); a
       succeeded item whose size the rule refuses is a FAIL. The original's size is exiftool's
       DefaultCropSize, or exiftool's image size for a non-RAW original; a RAW without a crop tag
       (the R7 CR3) has only the app's own recorded import size, so its output is NOT RUN here
       (`deferred` to the hook, which takes the size from the oracle render; ADR-115 D-10), a
       mismatch with that record still a FAIL
       INT-1: when the item's frozen recipe has a geometry node (crop, angle, quarter turns, flip), the rule applies to its
       output frame O from s16_oracle.py (Lightroom: the dimensions refer to the cropped image)
  V159-output-stage-provenance  each item's provenance names exactly the output-stage operators
       its frozen settings and its size imply (OP-RESIZE-1/V1 when the size changed,
       OP-OUTPUT-SHARPEN-1 when a sharpening medium was chosen, OP-WATERMARK-1 with a watermark,
       S21c), with the rendered size (INT-1: the frame after geometry)
  V160 the color tag is exactly the one of brief 2.3 for the item's format and space, once:
       JPEG/TIFF and non-sRGB HEIC and AVIF: one ICC profile (class mntr, RGB) whose colorants and
       transfer curve are the space's (PCS D50, Bradford; tolerance 0.003 and 0.01);
       PNG: `iCCP` with such a profile (an `sRGB` chunk is accepted for sRGB), and a `cICP` chunk,
       when present, must name the same space (an ICC-tagged Rec.2020 PNG carries no `cICP` at all:
       no H.273 code names its pure gamma 2.4, ADR-115 D-9); a pure-gamma space (gamma 2.4, 2.2 or 1.8)
       needs a `para` type 0 or one-entry `curv` TRC (no toe, no sRGB shape; ADR-115 D-5);
       sRGB AVIF and sRGB HEIC (ADR-089): `colr nclx 2/2/6` and no ICC profile;
       JPEG XL: enumerated sRGB, P3 + sRGB curve, BT.2100 primaries + sRGB curve (never BT.709), or
       for Adobe RGB and ProPhoto an ICC profile or the space's primaries and gamma
  V161 stream depth: JPEG 8; TIFF and PNG 8 or 16; `av1C`/`hvcC` and `pixi` 8 or 10; JPEG XL
       bits per sample 8 or 16; three channels, no alpha; AVIF 4:2:0 (recorded for the others)
  V163 metadata by policy (exiftool on the output and on the original): the capture allowlist is
       present exactly where the original has it; `none` carries none of it; GPS, body and lens
       serial numbers and IPTC location text appear only with `all` (and location only when
       "Exclude location" is off); never a MakerNote or an embedded thumbnail; Software present;
       JPEG XL has an uncompressed `Exif` box, never `brob`, and at most one `xml ` box: exactly one
       when the policy admits at least one value that exists and that the packet carries (Make,
       Model, creator, copyright or DateTimeOriginal; with `all` also a title, a caption or
       location text; the catalog's value or the original's), none under `none`, and none that
       is empty; with nothing to write, no box is correct.
       IPTC location text is judged per field (sublocation, city, state, country): each is
       present exactly where its effective value exists; the country code follows the original
       unless the catalog decides the country (then it is absent).
       S21e (C19-16): for creator, copyright and IPTC location text, "where the original has it"
       is "where the EFFECTIVE value has it": a field the item's frozen revision sets in the
       catalog (and the policy admits) must be present when the catalog's value is non-empty and
       within its bound, and absent when it is explicitly empty or over the bound; a field the
       catalog does not set follows the original as before, whose creator and copyright are the
       IPTC by-line and copyright notice or, without them, TIFF Artist and Copyright. Everything
       a policy forbids stays forbidden whatever the catalog holds. An item whose frozen
       descriptive set cannot be read (not stored, wrong hash, not canonical) fails: the export
       must fail such an item, so an output of it is never judged by the original's values.
       An output whose original could not be read (path missing, root not given, exiftool unreadable)
       is NOT RUN under every policy but `none` (ADR-115 D-6), never PASS; `withoutSourceRead` counts them
  V164 orientation absent or 1; HEIC/AVIF `irot` absent or 0 and no `imir`; JPEG XL orientation 1
  V165 originals' SHA-256 unchanged (with --originals-manifest); catalog row counts of recipes,
       revisions, history and artifacts unchanged by exporting (with --counts-before)
  V166 every JPEG XL item's settings and provenance carry an effort of 1…7
  V167 the resolution written into the file equals the frozen settings' ppi, in every place the
       file states one: JFIF density, TIFF/Exif XResolution and YResolution with their unit, PNG
       `pHYs` (an integer per metre, so within 0.02 ppi), XMP; at least one statement must exist
  V61  targets × configurations − skipped = succeeded + failed + cancelled (+ open items)
  V67  each item's recipe_hash equals the hash recorded at Queue time
  V69  no file for cancelled/failed/pending items; one file per item
  V70  probe-placed files byte-identical
  V72  every observed jobItemComplete is succeeded with the same name and hash

Exit status: 0 PASS, 1 FAIL, 2 usage error.
"""

import argparse
import json
import math
import os
import shutil
import sqlite3
import struct
import subprocess
import sys
import uuid

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_descriptive  # noqa: E402  (S21e: which values of an output come from the catalog)
import export_intent  # noqa: E402
import export_output_size  # noqa: E402
import isobmff_boxes  # noqa: E402
import png_reader  # noqa: E402
import verify_exports as s06  # noqa: E402
import s16_oracle  # noqa: E402  (INT-1: the output frame after a crop; standard library only)

PARTIAL_PREFIX = ".truongroom-export-"
IGNORED_HIDDEN = {".DS_Store"}
COUNT_TABLES = ["assets", "variants", "revisions", "revision_artifacts", "artifacts", "history_events", "snapshots", "batches",
                "batch_items", "library_undo_entries", "redo_entries"]

D65 = (0.3127, 0.3290)
D50 = (0.3457, 0.3585)
# ICC PCS illuminant (the D50 an ICC profile's colorants are adapted to).
PCS_D50_XYZ = (0.9642, 1.0, 0.8249)
SPACES = {
    "srgb": {"primaries": [(0.640, 0.330), (0.300, 0.600), (0.150, 0.060)], "white": D65, "curve": "srgb"},
    "displayP3": {"primaries": [(0.680, 0.320), (0.265, 0.690), (0.150, 0.060)], "white": D65, "curve": "srgb"},
    "adobeRGB1998": {"primaries": [(0.640, 0.330), (0.210, 0.710), (0.150, 0.060)], "white": D65, "curve": "gamma2.2"},
    # ADR-110: the ICC formats' Rec.2020 is tagged with TruongRoom's gamma 2.4 profile (the raw value keeps its name).
    "rec2020-bt709": {"primaries": [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)], "white": D65, "curve": "gamma2.4"},
    "rec2020-srgb": {"primaries": [(0.708, 0.292), (0.170, 0.797), (0.131, 0.046)], "white": D65, "curve": "srgb"},
    "prophoto": {"primaries": [(0.7347, 0.2653), (0.1596, 0.8404), (0.0366, 0.0001)], "white": D50, "curve": "gamma1.8"},
}
CURVE_GAMMA = {"srgb": 2.4, "bt709": 1 / 0.45, "gamma2.4": 2.4, "gamma2.2": 563 / 256, "gamma1.8": 1.8}
# cICP code points (ITU-T H.273): primaries, transfer.
# ADR-115 D-9: no entry for the ICC formats' Rec.2020 ("rec2020-bt709", tagged with the gamma 2.4 profile, ADR-110): no
# H.273 transfer code is a pure 2.4 gamma, and cICP-aware readers give cICP precedence over the ICC, so any cICP chunk on
# such a PNG is a problem (color_tag_problems). The app writes none; ImageIO writes 12/13 only for the Display P3 PNG.
CICP = {"srgb": (1, 13), "displayP3": (12, 13), "rec2020-srgb": (9, 13)}
CICP_FORBIDDEN = ("rec2020-bt709",)
# ADR-115 D-5: the curve names that are a pure power law; their TRC must be `para` type 0 or a one-entry `curv` (a gamma
# value alone does not tell an sRGB-shaped type 3 curve with g 2.4, or Apple's ROMM type 3 curve with its d = 1/512 toe,
# from the pure curve).
PIECEWISE_CURVES = ("srgb", "bt709")
JXL_ENUM = {"srgb": ("srgb", "srgb"), "displayP3": ("p3", "srgb"), "rec2020-srgb": ("bt2100", "srgb")}
COLORANT_TOLERANCE = 0.003
GAMMA_TOLERANCE = 0.01
# Lease 12: a sampled (`curv` table) channel curve is the space's curve when every entry is within this of the analytic
# EOTF at its input (the HP sRGB profile Apple embeds for .sRGB differs by 7.6e-6; a pure 2.2 gamma by about 0.01).
CURVE_TABLE_TOLERANCE = 0.001


def observed_for_job(observed, job):
    """V72's acknowledgements: with --job only that job's rows are read, so only its acknowledgements are compared
    (lease 12: the 2026-10-24 run reported RU-1's completions as "lost" while verifying RU-2's job)."""
    return [o for o in observed if o.get("job") == job] if job else list(observed)


def analytic_eotf(curve, value):
    """The decoding curve of SPACES' curve name at `value` in [0, 1]."""
    if curve == "srgb":
        return value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4
    if curve == "bt709":
        return value / 4.5 if value < 0.081 else ((value + 0.099) / 1.099) ** (1 / 0.45)
    return value ** CURVE_GAMMA[curve]

CAPTURE_FIELDS = {  # canonical name → exiftool tag names that carry it
    # S21e (C19-16): the file's creator and copyright are the IPTC by-line and copyright notice when it
    # has them, else TIFF Artist and Copyright, so the IPTC tag names count as carriers too.
    "Make": ["Make"], "Model": ["Model"], "Artist": ["Artist", "Creator", "By-line"], "Copyright": ["Copyright", "Rights", "CopyrightNotice"],
    "DateTimeOriginal": ["DateTimeOriginal"], "ExposureTime": ["ExposureTime"], "FNumber": ["FNumber"],
    "FocalLength": ["FocalLength"], "LensModel": ["LensModel"], "ISO": ["ISO"],
}
# Lease 12 (S21d RU-8): capture tags whose 0 means "not recorded" (a manual lens; document 11) and whose maker-note
# copies are not the capture value; carries() counts only a positive number outside the maker notes.
POSITIVE_NUMERIC_CAPTURE_TAGS = {"FNumber", "FocalLength"}
SERIAL_TAGS = {"SerialNumber", "BodySerialNumber", "LensSerialNumber", "InternalSerialNumber", "CameraSerialNumber"}
LOCATION_TEXT_TAGS = {"City", "State", "Province-State", "Country", "Country-PrimaryLocationName", "Country-PrimaryLocationCode",
                      "CountryCode", "Sub-location", "Location", "LocationShownCity", "LocationShownCountryName",
                      "LocationCreatedCity", "LocationCreatedCountryName"}
# S21e: the four location fields (and the country code) by the exiftool tag names that carry them (IPTC-IIM and
# its XMP forms); any other location tag is one the export never writes.
LOCATION_FIELD_TAGS = {
    "sublocation": ("Sub-location", "Location"), "city": ("City",), "state": ("State", "Province-State"),
    "country": ("Country", "Country-PrimaryLocationName"), "countryCode": ("Country-PrimaryLocationCode", "CountryCode"),
}
TITLE_TAGS = ("Title", "ObjectName")
CAPTION_TAGS = ("Description", "Caption-Abstract", "ImageDescription")
# What the JPEG XL packet carries of the capture allowlist (the rest is in the Exif box only).
XMP_CAPTURE_FIELDS = ("Make", "Model", "Artist", "Copyright", "DateTimeOriginal")
THUMBNAIL_TAGS = {"ThumbnailImage", "ThumbnailOffset", "ThumbnailLength", "PreviewImage", "JpgFromRaw"}


# ---- small linear algebra and color definitions ----------------------------------------------

def mat_mul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]


def mat_vec(a, v):
    return [sum(a[i][k] * v[k] for k in range(3)) for i in range(3)]


def mat_inv(m):
    (a, b, c), (d, e, f), (g, h, i) = m
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return [[(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
            [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
            [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det]]


def xy_to_xyz(xy):
    x, y = xy
    return [x / y, 1.0, (1 - x - y) / y]


def rgb_to_xyz(primaries, white):
    """RGB → XYZ (columns are the primaries scaled so RGB (1,1,1) is the white)."""
    columns = [xy_to_xyz(p) for p in primaries]
    m = [[columns[j][i] for j in range(3)] for i in range(3)]
    scale = mat_vec(mat_inv(m), xy_to_xyz(white))
    return [[m[i][j] * scale[j] for j in range(3)] for i in range(3)]


BRADFORD = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]


def bradford(source_white_xyz, target_white_xyz):
    source = mat_vec(BRADFORD, source_white_xyz)
    target = mat_vec(BRADFORD, target_white_xyz)
    scale = [[target[i] / source[i] if i == j else 0.0 for j in range(3)] for i in range(3)]
    return mat_mul(mat_inv(BRADFORD), mat_mul(scale, BRADFORD))


def expected_colorants(encoding):
    """The rXYZ/gXYZ/bXYZ an ICC profile of the space must carry (PCS D50)."""
    space = SPACES[encoding]
    to_xyz = rgb_to_xyz(space["primaries"], space["white"])
    adapt = bradford(xy_to_xyz(space["white"]), list(PCS_D50_XYZ))
    adapted = mat_mul(adapt, to_xyz)
    return {name: [adapted[row][column] for row in range(3)] for column, name in enumerate(("rXYZ", "gXYZ", "bXYZ"))}


def check_icc(icc, encoding):
    """Problems of an ICC profile as the tag of `encoding` (empty list: it is that space)."""
    problems = []
    if not icc or not icc.get("valid"):
        return ["not a readable ICC profile"]
    if icc.get("class") != "mntr" or icc.get("space") != "RGB ":
        problems.append(f"class {icc.get('class')!r} space {icc.get('space')!r}")
    wanted = expected_colorants(encoding)
    for name, values in wanted.items():
        got = icc.get("colorants", {}).get(name)
        if got is None or any(abs(got[i] - values[i]) > COLORANT_TOLERANCE for i in range(3)):
            problems.append(f"{name} {got} != {[round(v, 4) for v in values]}")
    curve_name = SPACES[encoding]["curve"]
    gamma = CURVE_GAMMA[curve_name]
    pure_gamma = curve_name not in PIECEWISE_CURVES
    for name in ("rTRC", "gTRC", "bTRC"):
        curve = icc.get("trc", {}).get(name)
        if curve is None:
            problems.append(f"{name} missing")
            continue
        if pure_gamma and curve.get("type") == "curv" and curve.get("table"):
            # ADR-115 D-5: a sampled table is not the declared pure curve (a toe within the table tolerance would pass).
            problems.append(f"{name} is a {curve.get('entries')}-entry curv table, not a pure {curve_name} curve "
                            f"(para type 0 or a one-entry curv)")
            continue
        if pure_gamma and curve.get("type") == "para" and curve.get("function") != 0:
            problems.append(f"{name} is para type {curve.get('function')}, not a pure {curve_name} curve (para type 0 or a one-entry curv)")
        if curve.get("type") == "curv" and curve.get("table"):
            table = curve["table"]
            last = len(table) - 1
            worst = max(abs(table[i] - analytic_eotf(SPACES[encoding]["curve"], i / last)) for i in range(len(table))) if last > 0 else 1.0
            if worst > CURVE_TABLE_TOLERANCE:
                problems.append(f"{name} table differs from the {SPACES[encoding]['curve']} curve by {round(worst, 6)} > {CURVE_TABLE_TOLERANCE}")
            continue
        found = curve["parameters"][0] if curve.get("type") == "para" and curve.get("parameters") else curve.get("gamma")
        if found is None or abs(found - gamma) > GAMMA_TOLERANCE:
            problems.append(f"{name} gamma {found} != {round(gamma, 4)} ({SPACES[encoding]['curve']})")
        if SPACES[encoding]["curve"] in ("srgb", "bt709") and not (curve.get("type") == "para" and curve.get("function") in (3, 4)):
            problems.append(f"{name} is not a piecewise parametric curve")
    return problems


# ---- per-format structure ------------------------------------------------------------------------

def file_structure(path, fmt):
    """What this parser reads from the file: size, depth, channels, color tag, orientation, container facts."""
    out = {"format": fmt, "width": None, "height": None, "bitDepth": None, "channels": None, "alpha": None, "icc": None,
           "iccCount": 0, "tag": None, "orientation": None, "rotation": 0, "chroma": None, "boxes": None, "extra": {}}
    if fmt == "jpeg":
        facts, icc = s06.jpeg_facts(path)
        sof = facts["sof"] or {}
        out.update({"width": sof.get("width"), "height": sof.get("height"), "bitDepth": sof.get("precision"),
                    "channels": sof.get("components"), "alpha": False})
        sequences = sorted(seq for seq, _, _ in facts["iccSegments"])
        totals = {total for _, total, _ in facts["iccSegments"]}
        one_chain = bool(sequences) and len(totals) == 1 and sequences == list(range(1, sequences[-1] + 1)) and sequences[-1] == next(iter(totals))
        out["iccCount"] = 1 if one_chain else (0 if not sequences else 2)
        out["icc"] = isobmff_boxes.icc_facts(icc) if icc else None
        out["chroma"] = sof.get("sampling")
        if facts["exif"]:
            _, ifd0, _, _, values = s06.tiff_ifds(facts["exif"], base=0)
            out["orientation"] = values(ifd0[274][0])[0] if 274 in ifd0 else None
    elif fmt == "tiff":
        facts = s06.tiff_file_facts(path)
        values, ifd0 = facts["values"], facts["ifd0"]
        bits = values(ifd0[258][0]) if 258 in ifd0 else []
        out.update({"width": values(ifd0[256][0])[0], "height": values(ifd0[257][0])[0],
                    "bitDepth": bits[0] if bits and len(set(bits)) == 1 else None,
                    "channels": values(ifd0[277][0])[0] if 277 in ifd0 else None, "alpha": 338 in ifd0,
                    "iccCount": facts["iccCount"], "icc": isobmff_boxes.icc_facts(facts["icc"]) if facts["icc"] else None,
                    "orientation": values(ifd0[274][0])[0] if 274 in ifd0 else None})
        out["extra"] = {"compression": values(ifd0[259][0])[0] if 259 in ifd0 else None,
                        "photometric": values(ifd0[262][0])[0] if 262 in ifd0 else None,
                        "planar": values(ifd0[284][0])[0] if 284 in ifd0 else 1,
                        "sampleFormat": sorted(set(values(ifd0[339][0]))) if 339 in ifd0 else [1],
                        "ifd1": facts["next"] != 0, "bytes": facts["size"]}
    elif fmt == "png":
        facts = png_reader.facts(path)
        out.update({"width": facts["width"], "height": facts["height"], "bitDepth": facts["bitDepth"],
                    "channels": {2: 3, 6: 4, 0: 1, 4: 2, 3: 1}.get(facts["colorType"]), "alpha": facts["colorType"] in (4, 6) or facts["transparency"],
                    "iccCount": facts["chunks"].count("iCCP"), "icc": isobmff_boxes.icc_facts(facts["icc"]) if facts["icc"] else None})
        out["extra"] = {"colorType": facts["colorType"], "interlace": facts["interlace"], "srgbChunk": facts["srgbIntent"] is not None,
                        "cicp": facts["cicp"], "crcFailures": facts["crcFailures"], "palette": facts["palette"],
                        "exifChunk": facts["exifBytes"] is not None, "xmp": facts["xmpBytes"] is not None, "phys": facts["phys"]}
        if facts.get("exif"):
            _, ifd0, _, _, values = s06.tiff_ifds(facts["exif"], base=0)
            out["orientation"] = values(ifd0[274][0])[0] if 274 in ifd0 else None
    elif fmt in ("heic", "avif"):
        with open(path, "rb") as handle:
            facts = isobmff_boxes.heif_facts(handle.read())
        primary = facts["primary"]
        size = primary["ispe"] or {}
        depths = facts["codec"]["bitDepths"]
        pixi = primary["pixi"] or []
        consistent = len(depths) == 1 and all(bits == depths[0] for bits in pixi)
        icc_boxes = [c for c in primary["colr"] if c.get("colour") in ("prof", "rICC")]
        nclx = [c for c in primary["colr"] if c.get("colour") == "nclx"]
        out.update({"width": size.get("width"), "height": size.get("height"), "bitDepth": depths[0] if consistent else None,
                    "channels": len(pixi) if pixi else None, "alpha": False, "iccCount": len(icc_boxes),
                    "icc": icc_boxes[0]["icc"] if icc_boxes else None,
                    "chroma": facts["codec"]["chroma"][0] if len(facts["codec"]["chroma"]) == 1 else facts["codec"]["chroma"],
                    "rotation": next((a for a in facts["allIrot"] if a != 0), 0) or (1 if primary["imir"] else 0)})
        out["extra"] = {"brand": facts["brands"][0] if facts["brands"] else None, "codec": facts["codec"]["type"],
                        "colrCount": len(primary["colr"]),
                        "nclx": [[c["primaries"], c["transfer"], c["matrix"], c["fullRange"]] for c in nclx],
                        "primaryType": primary["type"], "exifItems": facts["exifItems"], "xmpItems": facts["xmpItems"],
                        "auxiliaryAlpha": any(item["type"] == "auxl" for item in facts["items"].values())}
    elif fmt == "jxl":
        with open(path, "rb") as handle:
            facts = isobmff_boxes.jxl_facts(handle.read())
        stream = facts["codestream"]
        out.update({"width": stream["width"], "height": stream["height"], "bitDepth": stream["bitsPerSample"],
                    "channels": 3 if stream.get("color") and stream["color"]["colorSpace"] == "rgb" else None,
                    "alpha": stream["extraChannels"] > 0, "orientation": stream["orientation"],
                    "rotation": 0 if stream["orientation"] == 1 else 1, "boxes": facts["boxes"]})
        out["extra"] = {"color": stream.get("color"), "xyb": stream.get("xybEncoded"), "float": stream.get("floatSamples"),
                        "exifBoxes": facts["exifBoxes"], "xmlBoxes": facts["xmlBoxes"], "brotliBoxes": facts["brotliBoxes"]}
    else:
        raise ValueError(f"unknown format {fmt}")
    return out


def color_tag_problems(structure, settings):
    """V160 for one file."""
    fmt = settings["format"]
    encoding = export_intent.color_encoding(settings)
    problems = []
    extra = structure["extra"]
    if fmt in ("jpeg", "tiff"):
        if structure["iccCount"] != 1:
            problems.append(f"{structure['iccCount']} ICC profiles, expected exactly 1")
        else:
            problems += check_icc(structure["icc"], encoding)
    elif fmt == "png":
        if structure["iccCount"] == 1:
            problems += check_icc(structure["icc"], encoding)
            if extra["srgbChunk"]:
                problems.append("both iCCP and sRGB chunks")
        elif structure["iccCount"] == 0 and encoding == "srgb" and extra["srgbChunk"]:
            pass  # the PNG-native exact tag for sRGB
        else:
            problems.append(f"{structure['iccCount']} iCCP chunks and sRGB chunk {extra['srgbChunk']}")
        if extra["cicp"] is not None and encoding in CICP_FORBIDDEN:
            problems.append(f"cICP {extra['cicp']} on an ICC-tagged {encoding} PNG (no H.273 code names its curve; cICP-aware "
                            f"readers would override the ICC)")
        elif extra["cicp"] is not None and encoding in CICP:
            primaries, transfer = CICP[encoding]
            transfers = transfer if isinstance(transfer, tuple) else (transfer,)
            if extra["cicp"]["primaries"] != primaries or extra["cicp"]["transfer"] not in transfers:
                problems.append(f"cICP {extra['cicp']} does not name {encoding}")
    elif fmt in ("heic", "avif"):
        # ADR-038 item 1 (AVIF) and ADR-089 item 1 (HEIC): sRGB is "unspecified" colour, exactly one colr nclx 2/2/6 and no ICC.
        if encoding == "srgb":
            if structure["iccCount"] != 0 or [n[:3] for n in extra["nclx"]] != [[2, 2, 6]] or extra["colrCount"] != 1:
                problems.append(f"sRGB {fmt.upper()} must be nclx 2/2/6 with no ICC; found ICC {structure['iccCount']}, nclx {extra['nclx']}")
        elif extra["colrCount"] != 1 or structure["iccCount"] != 1:
            problems.append(f"{extra['colrCount']} colr boxes, {structure['iccCount']} ICC, expected one ICC colr")
        else:
            problems += check_icc(structure["icc"], encoding)
    elif fmt == "jxl":
        color = extra["color"] or {}
        if encoding in JXL_ENUM:
            primaries, transfer = JXL_ENUM[encoding]
            if color.get("wantICC") or color.get("primaries") != primaries or color.get("transfer") != transfer or color.get("whitePoint") != "d65":
                problems.append(f"JPEG XL color {color} is not enumerated {primaries}/{transfer}")
        elif not color.get("wantICC"):
            # libjxl may turn a matrix/gamma ICC profile into custom primaries and a gamma.
            space = SPACES[encoding]
            got = color.get("primariesXY")
            wanted = [[round(v * 1_000_000) for v in xy] for xy in space["primaries"]]
            close = got is not None and all(abs(got[i][j] - wanted[i][j]) <= 1000 for i in range(3) for j in range(2))
            gamma = color.get("gamma")
            if not close or gamma is None or abs(gamma - 1 / CURVE_GAMMA[space["curve"]]) > 0.002:
                problems.append(f"JPEG XL color {color} is neither an ICC profile nor {encoding}'s primaries and gamma")
    return problems


def depth_problems(structure, settings):
    """V161 for one file."""
    problems = []
    if structure["bitDepth"] != settings["bitDepth"]:
        problems.append(f"stream depth {structure['bitDepth']}, expected {settings['bitDepth']}")
    if structure["channels"] != 3 or structure["alpha"]:
        problems.append(f"channels {structure['channels']}, alpha {structure['alpha']}")
    extra = structure["extra"]
    fmt = settings["format"]
    if fmt == "tiff":
        if extra["compression"] != {"none": 1, "lzw": 5, "deflate": 8}.get(settings.get("tiffCompression")):
            problems.append(f"TIFF compression {extra['compression']}")
        if extra["photometric"] != 2 or extra["planar"] != 1 or extra["sampleFormat"] != [1]:
            problems.append(f"TIFF layout {extra}")
        expected_bytes = structure["width"] * structure["height"] * 3 * (settings["bitDepth"] // 8)
        if settings.get("tiffCompression") == "none" and not (expected_bytes <= extra["bytes"] < expected_bytes + (1 << 20)):
            problems.append("uncompressed TIFF size is not w × h × 3 × bytes + header")
    if fmt == "png":
        if extra["colorType"] != 2 or extra["interlace"] != 0 or extra["palette"] or extra["crcFailures"]:
            problems.append(f"PNG layout {extra}")
    if fmt == "avif" and structure["chroma"] != "4:2:0":
        problems.append(f"AVIF chroma {structure['chroma']}")
    if fmt in ("heic", "avif") and extra["auxiliaryAlpha"]:
        problems.append("auxiliary (alpha) item present")
    if fmt == "jxl":
        if extra["float"]:
            problems.append("JPEG XL float samples")
        if bool(settings.get("lossless")) == bool(extra["xyb"]):
            problems.append(f"JPEG XL xyb_encoded {extra['xyb']} with lossless {settings.get('lossless')}")
    return problems


# ---- outside readers ---------------------------------------------------------------------------

def exiftool_path():
    return shutil.which("exiftool") or ("/opt/homebrew/bin/exiftool" if os.path.exists("/opt/homebrew/bin/exiftool") else None)


def exiftool_tags(path):
    """{tag name: [(group0, group1, value)]} from exiftool, or None when it is not installed."""
    tool = exiftool_path()
    if not tool or not path or not os.path.exists(path):
        return None
    result = subprocess.run([tool, "-j", "-n", "-a", "-G0:1", "-s", path], capture_output=True, text=True)
    try:
        row = json.loads(result.stdout)[0]
    except (ValueError, IndexError):
        return None
    tags = {}
    for key, value in row.items():
        if ":" not in key:
            continue
        *groups, name = key.split(":")
        tags.setdefault(name, []).append((groups[0], groups[-1], value))
    return tags


def metadata_summary(tags):
    """Policy-relevant facts of an exiftool tag map."""
    def has(name):
        return name in tags

    def carries(name):
        """A capture field is carried when one of its tags holds a value: an empty or blank text (a camera's empty Artist or
        Copyright) carries nothing, so an output may omit it (batch B1-D, I21-4: R7 files hold empty Artist/Copyright).
        Lease 12 (S21d RU-8, proposal): FNumber and FocalLength are carried only by a positive number outside the maker
        notes. A lens without electronic contacts records 0 (document 11: such files carry no focal length or aperture;
        the app reads 0 as absent, SourceImageMetadata.positiveFinite), and the Canon maker notes then hold values
        derived from nothing (0.022, 50 mm); an output that omits them is right, one that writes a positive value fails."""
        def holds(group0, value):
            if name in POSITIVE_NUMERIC_CAPTURE_TAGS:
                return group0 != "MakerNotes" and isinstance(value, (int, float)) and value > 0
            return not (isinstance(value, str) and not value.strip(" \t\r\n\x00")) and value is not None
        return any(holds(group0, value) for group0, _, value in tags.get(name, []))

    gps = sorted(name for name, entries in tags.items() if any(g0 == "GPS" or g1 == "GPS" for g0, g1, _ in entries)
                 or (name.startswith("GPS") and any(g1.startswith("XMP") for _, g1, _ in entries)))
    # A GPS IFD that holds only its version (a camera's empty GPS block: the R7 writes GPSVersionID 2.3.0.0 without a
    # position) carries no location (lease 12, S21a RU-2: "GPS: original True, output False" on such a source).
    gps = [name for name in gps if name != "GPSVersionID"]
    maker = sorted(name for name, entries in tags.items() if any(g0 == "MakerNotes" for g0, _, _ in entries))
    thumbnail = sorted(name for name in tags if name in THUMBNAIL_TAGS) + sorted(
        name for name, entries in tags.items() if any(g1 == "IFD1" for _, g1, _ in entries))
    return {
        "capture": {field: any(carries(name) for name in names) for field, names in CAPTURE_FIELDS.items()},
        "software": has("Software") or has("CreatorTool"),
        "gps": gps, "serial": sorted(name for name in tags if name in SERIAL_TAGS),
        "locationText": sorted(name for name in tags if name in LOCATION_TEXT_TAGS),
        "location": dict({field: sorted(name for name in names if has(name)) for field, names in LOCATION_FIELD_TAGS.items()},
                         other=sorted(name for name in tags if name in LOCATION_TEXT_TAGS
                                      and not any(name in names for names in LOCATION_FIELD_TAGS.values()))),
        "title": any(has(name) for name in TITLE_TAGS), "caption": any(has(name) for name in CAPTION_TAGS),
        "xmpValues": sorted(name for name, entries in tags.items() if name != "XMPToolkit" and any(g0 == "XMP" for g0, _, _ in entries)),
        "makerNotes": maker[:10], "thumbnail": thumbnail[:10],
        "rating": has("Rating"), "label": has("Label"),
        "orientation": next((value for _, _, value in tags.get("Orientation", [])), None),
        "width": next((value for _, _, value in tags.get("ImageWidth", [])), None),
        "height": next((value for _, _, value in tags.get("ImageHeight", [])), None),
    }


def catalog_presence(catalog, field, source_has):
    """S21e: whether `field` ("creator", "copyright" or a location field) must be present, given the
    oracle's expectation for the item (None: no catalog knowledge, the original decides)."""
    if not catalog or field not in catalog:
        return source_has
    kind, reason = catalog[field]
    if kind == "value":
        return True
    if kind == "absent" and reason != "the policy does not write this field":
        return False
    return source_has


def location_problems(output, source, catalog):
    """S21e, V163 with All supported and location included: each of the four location fields on its
    own. A field is expected exactly where its effective value exists (the catalog's value, else the
    original's); the country code is the original's unless the catalog decides the country."""
    problems = []
    for field in export_descriptive.LOCATION_FIELDS:
        there = bool(source["location"][field])
        wanted = catalog_presence(catalog, field, there)
        if wanted != bool(output["location"][field]):
            origin = "expected" if wanted != there else "original"
            problems.append(f"IPTC location {field}: {origin} {'has' if wanted else 'lacks'} it, output "
                            f"{'has ' + str(output['location'][field]) if output['location'][field] else 'lacks it'}")
    country_from_catalog = bool(catalog) and catalog.get("country", ("embedded", None))[0] != "embedded"
    code_wanted = bool(source["location"]["countryCode"]) and not country_from_catalog
    if code_wanted != bool(output["location"]["countryCode"]):
        problems.append(f"IPTC location country code: {'expected' if code_wanted else 'not expected'}"
                        f"{' (the catalog sets the country)' if country_from_catalog else ''}, output {output['location']['countryCode'] or 'lacks it'}")
    if output["location"]["other"]:
        problems.append(f"IPTC location: tags the export never writes: {output['location']['other']}")
    return problems


def xml_box_expected(output, source, settings, catalog):
    """S21e: whether a JPEG XL output must have its `xml ` box. True: the policy admits at least one
    value that exists and that the packet carries; False: nothing this rule knows of is to be written;
    None: it cannot be decided (the original was not read)."""
    policy = settings["metadata"]["policy"]
    if policy == "none":
        return False
    if source is None:
        return None
    for field in XMP_CAPTURE_FIELDS:
        if catalog_presence(catalog, {"Artist": "creator", "Copyright": "copyright"}.get(field), source["capture"][field]):
            return True
    if policy != "all":
        return False
    if catalog_presence(catalog, "title", source["title"]) or catalog_presence(catalog, "caption", source["caption"]):
        return True
    if not settings["metadata"].get("excludeLocation", True):
        if any(catalog_presence(catalog, field, bool(source["location"][field])) for field in export_descriptive.LOCATION_FIELDS):
            return True
    return False


def xml_box_problems(output, source, settings, structure, catalog):
    extra = structure["extra"]
    count = extra["xmlBoxes"]
    if count > 1:
        return [f"JPEG XL xml boxes: {count}"]
    expected = xml_box_expected(output, source, settings, catalog)
    if settings["metadata"]["policy"] == "none":
        return [f"JPEG XL xml boxes: {count} under policy none"] if count else []
    if expected and count != 1:
        return ["JPEG XL xml boxes: 0, although the policy admits a value that exists (the packet is its XMP carrier)"]
    if expected is False and count == 1 and not output["xmpValues"]:
        # (A box that carries a value this rule does not know of, such as a rating or keywords, is not empty.)
        return ["JPEG XL xml boxes: 1 with nothing in it (with nothing to write, no box is correct)"]
    return []


def metadata_problems(output, source, settings, structure, catalog=None):
    """V163 for one file: `output` and `source` are metadata_summary() results (source may be None).
    S21e: `catalog` is the oracle's expectation for the item (export_descriptive.expectation): a
    field the item's frozen revision sets is expected by the catalog's value, not by the original."""
    policy = settings["metadata"]["policy"]
    exclude_location = settings["metadata"].get("excludeLocation", True)
    problems = []
    if output["makerNotes"]:
        problems.append(f"MakerNotes present: {output['makerNotes']}")
    if output["thumbnail"]:
        problems.append(f"embedded thumbnail: {output['thumbnail']}")
    if not output["software"]:
        problems.append("Software missing")
    if policy == "none":
        present = [field for field, there in output["capture"].items() if there]
        if present:
            problems.append(f"policy none carries {present}")
    elif source is not None:
        for field, there in source["capture"].items():
            wanted = catalog_presence(catalog, {"Artist": "creator", "Copyright": "copyright"}.get(field), there)
            if wanted != output["capture"][field]:
                origin = "expected" if wanted != there else "original"
                problems.append(f"{field}: {origin} {'has' if wanted else 'lacks'} it, output {'has' if output['capture'][field] else 'lacks'} it")
    if policy != "all":
        for name in ("gps", "serial", "locationText"):
            if output[name]:
                problems.append(f"policy {policy} carries {name}: {output[name]}")
        if output["rating"] or output["label"]:
            problems.append(f"policy {policy} carries a rating or label")
    else:
        if exclude_location and (output["gps"] or output["locationText"]):
            problems.append(f"Exclude location left {output['gps'] + output['locationText']}")
        if source is not None:
            if not exclude_location and bool(source["gps"]) != bool(output["gps"]):
                problems.append(f"GPS: original {bool(source['gps'])}, output {bool(output['gps'])}")
            if bool(source["serial"]) != bool(output["serial"]):
                problems.append(f"serial numbers: original {source['serial']}, output {output['serial']}")
            if not exclude_location:
                problems.extend(location_problems(output, source, catalog))
        if not settings["metadata"].get("ratingLabel", False) and (output["rating"] or output["label"]):
            problems.append("rating or label written without the ratings choice")
    if settings["format"] == "jxl":
        extra = structure["extra"]
        if extra["exifBoxes"] != 1 or extra["brotliBoxes"]:
            problems.append(f"JPEG XL boxes: Exif {extra['exifBoxes']}, brob {extra['brotliBoxes']}")
        problems.extend(xml_box_problems(output, source, settings, structure, catalog))
    return problems


def resolution_statements(tags, structure):
    """Every resolution a file states, as [(where, axis, ppi)] (exiftool tags and our PNG reader)."""
    found = []
    tags = tags or {}

    def unit_of(group0, group1):
        return next((value for g0, g1, value in tags.get("ResolutionUnit", []) if (g0, g1) == (group0, group1)), None)

    for axis, name in (("x", "XResolution"), ("y", "YResolution")):
        for group0, group1, value in tags.get(name, []):
            try:
                number = float(value)
            except (TypeError, ValueError):
                continue
            unit = unit_of(group0, group1)
            if group0 == "JFIF":
                # JFIF density units: 0 = aspect ratio only, 1 = per inch, 2 = per centimetre.
                ppi = number if unit == 1 else number * 2.54 if unit == 2 else None
            else:
                # TIFF/Exif/XMP ResolutionUnit: 2 = inch (the default), 3 = centimetre.
                ppi = number * 2.54 if unit == 3 else number
            found.append((f"{group0}:{group1}", axis, ppi))
    for axis, name in (("x", "PixelsPerUnitX"), ("y", "PixelsPerUnitY")):
        for group0, group1, value in tags.get(name, []):
            units = next((u for g0, g1, u in tags.get("PixelUnits", []) if (g0, g1) == (group0, group1)), None)
            found.append((f"{group0}:{group1}", axis, float(value) * 0.0254 if units == 1 else None))
    phys = (structure.get("extra") or {}).get("phys") if structure else None
    if phys:
        metre = phys.get("unit") == 1
        found.append(("png_reader:pHYs", "x", phys["x"] * 0.0254 if metre else None))
        found.append(("png_reader:pHYs", "y", phys["y"] * 0.0254 if metre else None))
    return found


def resolution_problems(statements, ppi):
    """V167 for one file."""
    problems = []
    for axis in ("x", "y"):
        if not any(a == axis for _, a, _ in statements):
            problems.append(f"no {axis} resolution in the file")
    for where, axis, value in statements:
        tolerance = 0.02 if "PNG" in where or "pHYs" in where else 0.001 * ppi
        if value is None:
            problems.append(f"{where} {axis}: a density without a unit")
        elif abs(value - ppi) > tolerance:
            problems.append(f"{where} {axis}: {round(value, 4)} ppi, expected {ppi}")
    return problems


def expected_operators(settings, resized):
    """The output-stage operators the frozen settings and the size imply, in order (S21c: a
    watermark adds OP-WATERMARK-1 last)."""
    names = []
    if resized:
        names.append("OP-RESIZE-1/V1")
    if (settings.get("sharpening") or {}).get("medium", "none") != "none":
        names.append("OP-OUTPUT-SHARPEN-1")
    if settings.get("watermark"):
        names.append("OP-WATERMARK-1")
    return names


# ADR-115 D-10: originals whose exiftool image size is the rendered size (no RAW read-out margins).
NON_RAW_EXTENSIONS = (".jpg", ".jpeg", ".png", ".tif", ".tiff", ".heic", ".heif", ".avif", ".jxl", ".webp")
APP_RECORDED_SIZE = "app-recorded (not independent)"


def expected_native_size(source, exif, recorded):
    """V159's unoriented original size: ([w, h], where it came from, independent of the app?) (ADR-115 D-10).
    `exif` is verify_exports.exiftool_size(source); `recorded` the import size the app recorded."""
    if exif and exif[0] != "full":
        return [exif[0], exif[1]], "exiftool DefaultCropSize", True
    if exif and source and os.path.splitext(source)[1].lower() in NON_RAW_EXTENSIONS:
        return [exif[1], exif[2]], "exiftool image size (not a RAW)", True
    return [recorded[0], recorded[1]], APP_RECORDED_SIZE, False


def v163_not_run_reason(settings, source_read):
    """ADR-115 D-6: V163 compares the output with its original under every policy but `none`; without the original it
    checked only half the rule, so that output is NOT RUN (a found problem still FAILs)."""
    if source_read or settings["metadata"]["policy"] == "none":
        return None
    return "the original could not be read (path missing, root not given, or exiftool could not read it)"


def rows_verdict(rows):
    """PASS, FAIL or NOT RUN over per-output rows ({"ok": bool, "notRun": reason or None}): any failed row (or no row)
    FAILs; else any row NOT RUN makes the assertion NOT RUN; never PASS with a row that was not judged."""
    if not rows or any(not row.get("ok") for row in rows):
        return "FAIL"
    if any(row.get("notRun") for row in rows):
        return "NOT RUN"
    return "PASS"


def add_rows_assertion(report, identifier, description, rows, expected, actual, deferred):
    """One assertion from per-output rows (rows_verdict). A NOT RUN names the hook row that judges it (`deferred`)."""
    verdict = rows_verdict(rows)
    if verdict == "NOT RUN":
        report.assertions.append({"id": identifier, "description": description, "result": "NOT RUN", "expected": expected,
                                  "actual": actual, "deferred": deferred})
    else:
        report.check(identifier, description, verdict == "PASS", expected, actual)


def catalog_counts(connection):
    names = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    return {table: connection.execute(f"SELECT count(*) FROM {table}").fetchone()[0] for table in COUNT_TABLES if table in names}



def geometry_frame(recipe_blob, oriented):
    """INT-1: the output frame O of the frozen recipe's geometry node (s16_oracle.output_size), or
    the oriented size without one. A perspective alone keeps the frame's size (the frame is the
    crop's); an unreadable recipe gives the oriented size (V159 then fails on a cropped file)."""
    try:
        operations = json.loads(recipe_blob).get("operations", []) if recipe_blob else []
    except (ValueError, TypeError, AttributeError):
        return list(oriented)
    crop = next((op.get("params") for op in operations if op.get("id") == "crop"), None)
    if not crop:
        return list(oriented)
    full = dict(s16_oracle.default_crop(), **crop)
    if s16_oracle.is_render_identity(full):
        return list(oriented)
    return list(s16_oracle.output_size(full, oriented[0], oriented[1]))

def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--package", required=True)
    parser.add_argument("--root", action="append", default=[], help="a destination folder (repeatable)")
    parser.add_argument("--source-root", action="append", default=[], metavar="NAME=PATH")
    parser.add_argument("--placed")
    parser.add_argument("--commands")
    parser.add_argument("--observations")
    parser.add_argument("--frames")
    parser.add_argument("--originals-manifest")
    parser.add_argument("--originals-root")
    parser.add_argument("--counts-before")
    parser.add_argument("--print-counts", action="store_true", help="print the catalog row counts (for --counts-before) and exit")
    parser.add_argument("--job")
    parser.add_argument("--output")
    args = parser.parse_args()

    database = os.path.join(os.path.abspath(args.package), "catalog.sqlite")
    if not os.path.exists(database):
        print("no catalog.sqlite", file=sys.stderr)
        return 2
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    if args.print_counts:
        print(json.dumps(catalog_counts(connection), sort_keys=True))
        connection.close()
        return 0
    if not args.root:
        print("--root is required", file=sys.stderr)
        return 2
    rows = connection.execute(
        """SELECT i.job_id, i.item_id, i.state, i.output_name, i.output_hash, i.output_bytes, i.output_width, i.output_height,
                  i.output_bit_depth, i.recipe_hash, i.variant_id, j.intent, j.state, a.orientation, a.width, a.height,
                  l.relative_path, s.display_path, i.attempt, i.config_index, i.provenance, r.recipe
           FROM job_items i JOIN jobs j ON j.job_id = i.job_id
           JOIN variants v ON v.variant_id = i.variant_id JOIN assets a ON a.asset_id = v.asset_id
           LEFT JOIN asset_locations l ON l.asset_id = a.asset_id AND l.is_primary = 1
           LEFT JOIN source_roots s ON s.root_id = l.root_id
           LEFT JOIN revisions r ON r.revision_id = i.revision_id AND r.variant_id = i.variant_id
           WHERE j.kind = 'export' ORDER BY j.enqueue_sequence, i.item_id""").fetchall()
    jobs = connection.execute("SELECT job_id, state, intent FROM jobs WHERE kind = 'export' ORDER BY enqueue_sequence").fetchall()
    counts_now = catalog_counts(connection)
    catalog_fields = export_descriptive.item_catalog_fields(connection)  # S21e: each item's frozen catalog values
    connection.close()
    if args.job:
        rows = [r for r in rows if str(uuid.UUID(bytes=r[0])) == args.job]
        jobs = [j for j in jobs if str(uuid.UUID(bytes=j[0])) == args.job]
    roots = [os.path.abspath(r) for r in args.root]
    sources = dict(value.partition("=")[::2] for value in args.source_root)
    placed = json.load(open(args.placed)) if args.placed and os.path.exists(args.placed) else {}
    report = s06.Report()

    def not_run(identifier, description, reason):
        report.assertions.append({"id": identifier, "description": description, "result": "NOT RUN", "expected": None, "actual": reason})

    def locate(name):
        for root in roots:
            path = os.path.join(root, name)
            if os.path.isfile(path):
                return path
        return None

    def settings_of(row):
        return export_intent.settings(row[11], row[19] or 0)

    succeeded = [r for r in rows if r[2] == "succeeded"]

    # V158
    problems, partials, hidden, unaccounted = [], [], [], []
    accounted = set(placed)
    for r in succeeded:
        path = locate(r[3])
        accounted.add(r[3])
        if path is None:
            problems.append({"item": r[1], "name": r[3], "problem": "missing"})
        elif os.path.getsize(path) != r[5] or s06.sha256_file(path) != r[4].hex():
            problems.append({"item": r[1], "name": r[3], "problem": "size/hash differ"})
        else:
            extension = export_intent.EXTENSIONS[settings_of(r)["format"]]
            if not r[3].endswith("." + extension):
                problems.append({"item": r[1], "name": r[3], "problem": f"extension is not .{extension}"})
    for root in roots:
        for name in sorted(os.listdir(root)):
            path = os.path.join(root, name)
            if os.path.isdir(path):
                continue
            if name.startswith(PARTIAL_PREFIX):
                partials.append(name)
            elif name.startswith("."):
                if name not in IGNORED_HIDDEN:
                    hidden.append(name)
            elif name not in accounted:
                unaccounted.append(name)
    report.check("V158-outputs-present", "every succeeded item's file exists with its size, SHA-256 and extension; no own partial, no "
                 "hidden temporary; every file accounted for", bool(succeeded) and not (problems or partials or hidden or unaccounted),
                 {"problems": [], "partials": [], "hidden": [], "unaccounted": []},
                 {"problems": problems[:20], "partials": partials, "hidden": hidden[:20], "unaccounted": unaccounted[:20],
                  "succeeded": len(succeeded)})

    # V61
    count_problems = []
    for job_id, state, intent in jobs:
        items = [r for r in rows if r[0] == job_id]
        parsed = json.loads(intent)
        by = {}
        for r in items:
            by[r[2]] = by.get(r[2], 0) + 1
        configs = export_intent.config_count(parsed)
        expected_outputs = parsed.get("targetCount", 0) * configs - by.get("skipped", 0)
        closed = by.get("succeeded", 0) + by.get("failed", 0) + by.get("cancelled", 0)
        open_ = by.get("pending", 0) + by.get("promoting", 0)
        ok = len(items) == parsed.get("targetCount", 0) * configs and expected_outputs == closed + open_
        if state in ("completed", "cancelled"):
            ok = ok and by.get("pending", 0) == 0 and (state == "cancelled" or by.get("promoting", 0) == 0)
        if not ok:
            count_problems.append({"job": str(uuid.UUID(bytes=job_id)), "state": state, "counts": by, "targetCount": parsed.get("targetCount")})
    report.check("V61-counts", "targets × configurations − skipped = succeeded + failed + cancelled (+ open items of a stopped job)",
                 bool(jobs) and not count_problems, [], count_problems)

    # V159–V161, V163, V164, V166 per succeeded file
    have_exiftool = exiftool_path() is not None
    dimension_rows, tag_problems, depth_rows, metadata_rows, orientation_rows, effort_rows = [], [], [], [], [], []
    resolution_rows, stage_rows = [], []
    coverage = {}
    source_cache = {}
    for r in succeeded:
        path = locate(r[3])
        if path is None:
            continue
        where = {"item": r[1], "name": r[3]}
        try:
            settings = settings_of(r)
            structure = file_structure(path, settings["format"])
        except Exception as error:  # noqa: BLE001 - an unreadable output is a finding on every structural assertion
            for bucket in (dimension_rows, tag_problems, depth_rows, orientation_rows):
                bucket.append({**where, "ok": False, "problems": [f"{type(error).__name__}: {error}"]})
            continue
        key = f"{settings['format']}/{settings['bitDepth']}/{settings['colorSpace']}/{'lossless' if settings.get('lossless') and settings['format'] == 'jxl' else 'default'}"
        coverage[key] = coverage.get(key, 0) + 1
        orientation = r[13] or 1
        source = os.path.join(sources[r[17]], r[16]) if r[17] in sources and r[16] else None
        # As S06's verifier (V62): exiftool's default crop when the RAW declares one. Since S06 phase 2 exiftool_size returns
        # ("full", w, h) for a file without a crop tag (a RAW's full sensor read-out, not the rendered size); batch B1-D: this
        # line took that tuple as the size. ADR-115 D-10: a non-RAW original's image size is its rendered size; a RAW without
        # a crop tag has only the app's recorded import size, which is not independent (that output is NOT RUN here).
        exif = s06.exiftool_size(source)
        native, size_source, size_independent = expected_native_size(source, exif, (r[14], r[15]))
        oriented = [native[1], native[0]] if orientation >= 5 else [native[0], native[1]]
        # INT-1: the frame after the frozen recipe's crop, turns and flip (the oriented size without one).
        frame = geometry_frame(r[21], oriented)
        # S21b: the output size is the frame put through the frozen resize settings.
        resize = settings.get("resize") or {"mode": "none"}
        refused = None
        try:
            expected = list(export_output_size.target_size(frame[0], frame[1], resize))
        except export_output_size.ResizeRefused as refusal:
            expected, refused = None, str(refusal)
        tags = exiftool_tags(path) if have_exiftool else None
        summary = metadata_summary(tags) if tags is not None else None
        sips = list(s06.sips_size(path))
        exif_size = [summary["width"], summary["height"]] if summary else None
        ok = (expected is not None and [structure["width"], structure["height"]] == expected and sips == expected
              and [r[6], r[7]] == expected and exif_size == expected)
        dimension_rows.append({**where, "job": str(uuid.UUID(bytes=r[0])), "source": f"{r[17]}/{r[16]}", "oriented": oriented, "frame": frame,
                               "expectedSizeSource": size_source, "resize": resize, "expected": expected, "refusedByTheRule": refused,
                               "parser": [structure["width"], structure["height"]], "exiftool": exif_size,
                               "sips": sips, "catalog": [r[6], r[7]], "ok": ok,
                               "notRun": None if size_independent else f"expected size {APP_RECORDED_SIZE}"})
        try:
            item_provenance = json.loads(r[20]) if r[20] else {}
        except ValueError:
            item_provenance = {}
        operators = expected_operators(settings, expected is not None and expected != frame)
        stage_ok = ((item_provenance.get("outputOperators") or []) == operators
                    and (item_provenance.get("sourceSize") == frame if operators else item_provenance.get("sourceSize") is None))
        stage_rows.append({**where, "expectedOperators": operators, "operators": item_provenance.get("outputOperators"),
                           "sourceSize": item_provenance.get("sourceSize"), "oriented": oriented, "frame": frame, "ok": stage_ok})
        ppi = int(resize.get("ppi", 240))
        statements = resolution_statements(tags, structure)
        found_resolution = resolution_problems(statements, ppi)
        if item_provenance.get("ppi") != ppi:
            found_resolution.append(f"provenance ppi {item_provenance.get('ppi')}, settings {ppi}")
        resolution_rows.append({**where, "format": settings["format"], "ppi": ppi, "problems": found_resolution, "ok": not found_resolution,
                                "statements": [[w, a, None if v is None else round(v, 4)] for w, a, v in statements]})
        color = color_tag_problems(structure, settings)
        if color:
            tag_problems.append({**where, "format": settings["format"], "space": export_intent.color_encoding(settings), "problems": color})
        depth = depth_problems(structure, settings)
        if depth or r[8] != settings["bitDepth"]:
            depth_rows.append({**where, "problems": depth, "catalogDepth": r[8], "settingsDepth": settings["bitDepth"]})
        if summary is not None:
            if source not in source_cache:
                source_tags = exiftool_tags(source)
                source_cache[source] = metadata_summary(source_tags) if source_tags is not None else None
            frozen_fields = catalog_fields.get((bytes(r[0]), r[1]), {})
            expected_catalog = export_descriptive.expectation(frozen_fields or {}, [], {}, settings["metadata"])
            found = metadata_problems(summary, source_cache[source], settings, structure, catalog=expected_catalog)
            if frozen_fields is None:
                # S21e: an item whose frozen descriptive set cannot be read must fail; an output written
                # for it is never judged as "the catalog sets nothing, the original decides".
                found.append("the item's frozen descriptive set cannot be read (not stored, wrong hash or not canonical): "
                             "no output may be written for it")
            source_read = source_cache[source] is not None
            metadata_rows.append({**where, "policy": settings["metadata"]["policy"], "problems": found, "sourceRead": source_read,
                                  "ok": not found, "notRun": v163_not_run_reason(settings, source_read)})
        tag_orientation = structure["orientation"] if structure["orientation"] is not None else (summary or {}).get("orientation")
        if tag_orientation not in (None, 1) or structure["rotation"] != 0:
            orientation_rows.append({**where, "orientation": tag_orientation, "rotation": structure["rotation"]})
        if settings["format"] == "jxl":
            try:
                provenance = json.loads(r[20]) if r[20] else {}
            except ValueError:
                provenance = {}
            effort_ok = isinstance(settings.get("effort"), int) and 1 <= settings["effort"] <= 7 and provenance.get("effort") == settings["effort"]
            effort_rows.append({**where, "settingsEffort": settings.get("effort"), "provenanceEffort": provenance.get("effort"),
                                "threads": provenance.get("workerThreads"), "ok": effort_ok})

    if have_exiftool:
        # ADR-115 D-10: an output whose expected size rests on the app's own record is NOT RUN here; the hook judges it
        # against the oracle render's size of the same original (`deferred`, `appRecorded`).
        add_rows_assertion(report, "V159-dimensions", "this parser, exiftool and sips equal the expected oriented size and the catalog's record",
                           dimension_rows, "expected",
                           {"items": [d for d in dimension_rows if not d["ok"]][:20], "checked": len(dimension_rows),
                            "expectedSizeSources": sorted({d.get("expectedSizeSource") or "unread output" for d in dimension_rows}),
                            "appRecorded": [{key: d[key] for key in ("job", "item", "name", "source", "oriented")}
                                            for d in dimension_rows if d.get("notRun")]},
                           "V159-expected-size-independent")
    else:
        not_run("V159-dimensions", "dimensions from two decoders", "exiftool is not installed (the second, non-Apple reader)")
    report.check("V159-output-stage-provenance", "each item's provenance names exactly the output-stage operators its settings and size "
                 "imply, with the rendered size", bool(stage_rows) and all(s["ok"] for s in stage_rows), [],
                 {"problems": [s for s in stage_rows if not s["ok"]][:20], "checked": len(stage_rows),
                  "resized": sum(1 for s in stage_rows if "OP-RESIZE-1/V1" in s["expectedOperators"]),
                  "sharpened": sum(1 for s in stage_rows if "OP-OUTPUT-SHARPEN-1" in s["expectedOperators"])})
    if have_exiftool:
        report.check("V167-resolution", "the resolution written into the file equals the settings' ppi wherever the file states one",
                     bool(resolution_rows) and all(row["ok"] for row in resolution_rows), [],
                     {"problems": [row for row in resolution_rows if not row["ok"]][:30], "checked": len(resolution_rows),
                      "ppiValues": sorted({row["ppi"] for row in resolution_rows}),
                      "formats": sorted({row["format"] for row in resolution_rows})})
    else:
        png_rows = [row for row in resolution_rows if row["format"] == "png"]
        if png_rows:
            report.check("V167-resolution", "PNG pHYs equals the settings' ppi (the other formats need exiftool: NOT RUN)",
                         all(row["ok"] for row in png_rows), [], {"problems": [row for row in png_rows if not row["ok"]][:30],
                                                                    "checked": len(png_rows), "notRunFormats": "all but PNG"})
        else:
            not_run("V167-resolution", "resolution tags equal the settings' ppi", "exiftool is not installed")
    report.check("V160-color-tag", "the color tag is exactly the one of brief 2.3 for the format and space, once",
                 bool(succeeded) and not tag_problems, [], {"problems": tag_problems[:30], "coverage": coverage})
    report.check("V161-stream-depth", "stream depth, three channels, no alpha, layout per format",
                 bool(succeeded) and not depth_rows, [], depth_rows[:30])
    if have_exiftool:
        # ADR-115 D-6: an output whose original could not be read is NOT RUN (policy `none` excepted); the hook requires
        # withoutSourceRead == 0 (`deferred`).
        add_rows_assertion(report, "V163-metadata", "metadata presence and removal by policy; no MakerNote or thumbnail; JPEG XL boxes uncompressed",
                           metadata_rows, [],
                           {"problems": [m for m in metadata_rows if not m["ok"]][:30], "checked": len(metadata_rows),
                            "policies": sorted({m["policy"] for m in metadata_rows}),
                            "withoutSourceRead": sum(1 for m in metadata_rows if not m["sourceRead"]),
                            "notRunRows": [m for m in metadata_rows if m["ok"] and m.get("notRun")][:30]},
                           "V163-sources-read")
    else:
        not_run("V163-metadata", "metadata by policy", "exiftool is not installed")
    report.check("V164-orientation", "orientation absent or 1; no rotation or mirror box", bool(succeeded) and not orientation_rows, [],
                 orientation_rows[:20])
    if effort_rows:
        report.check("V166-jxl-effort", "every JPEG XL item's settings and provenance effort is 1…7",
                     all(e["ok"] for e in effort_rows), [], [e for e in effort_rows if not e["ok"]][:20] or {"checked": len(effort_rows)})
    else:
        not_run("V166-jxl-effort", "JPEG XL effort ≤ 7", "no JPEG XL item in this run")

    # V165
    if args.originals_manifest:
        manifest = json.load(open(args.originals_manifest))
        manifest = manifest.get("sha256", manifest)
        changed = [p for p, h in manifest.items() if s06.sha256_file(os.path.join(args.originals_root, p)) != h]
        report.check("V165-originals", "originals' SHA-256 unchanged", not changed, [], changed[:20])
    if args.counts_before:
        before = json.load(open(args.counts_before))
        differing = {table: [before.get(table), counts_now.get(table)] for table in before if before.get(table) != counts_now.get(table)}
        report.check("V165-catalog-counts", "exporting changed no recipe, revision, history or artifact row count",
                     not differing, {}, differing)

    # V67
    queued, by_variant = {}, {}
    for row in s06.jsonl(args.commands):
        if row.get("action") == "exportQueue":
            for variant, recipe in (row.get("recipeHashes") or {}).items():
                if recipe:
                    by_variant.setdefault(variant, set()).add(recipe)
    for row in s06.jsonl(args.frames):
        if row.get("kind") == "exportQueue":
            for entry in (row.get("targets") or "").split(","):
                parts = entry.split(":")
                if len(parts) == 3:
                    queued.setdefault(row.get("job"), {})[parts[0]] = parts[1]
    mismatched, checked = [], 0
    for r in rows:
        job, variant = str(uuid.UUID(bytes=r[0])), str(uuid.UUID(bytes=r[10]))
        app_record, test_record = queued.get(job, {}).get(variant), by_variant.get(variant)
        if app_record is None and test_record is None:
            continue
        checked += 1
        if (app_record is not None and app_record != r[9].hex()) or (test_record is not None and r[9].hex() not in test_record):
            mismatched.append({"job": job, "item": r[1]})
    if args.commands or args.frames:
        report.check("V67-frozen-recipes", "each item's recipe_hash equals the hash recorded at Queue time", checked > 0 and not mismatched,
                     {"checked>0": True, "mismatched": []}, {"checked": checked, "mismatched": mismatched[:20]})

    # V69
    file_problems = []
    succeeded_names = {r[3] for r in succeeded}
    for r in rows:
        if r[2] in ("cancelled", "failed", "pending") and r[3] not in succeeded_names and r[3] not in placed and locate(r[3]):
            file_problems.append({"item": r[1], "state": r[2], "name": r[3]})
    per_item = {}
    for r in succeeded:
        per_item.setdefault((r[0], r[10], r[19] or 0), []).append(r[3])
    file_problems += [{"names": names, "problem": "one item, two files"} for names in per_item.values() if len(names) > 1]
    report.check("V69-no-stray-outputs", "no file for cancelled/failed/pending items; one file per item", not file_problems, [], file_problems[:20])

    # V70
    if placed:
        placed_problems = [name for name, digest in placed.items() if locate(name) is None or s06.sha256_file(locate(name)) != digest]
        report.check("V70-collisions-untouched", "probe-placed files are byte-identical", not placed_problems, [], placed_problems)

    # V72
    observed = [o for o in s06.jsonl(args.observations) if o.get("observation") == "jobItemComplete"]
    observed += [{"job": f.get("job"), "item": f.get("item"), "name": f.get("name"), "hash": f.get("hash")}
                 for f in s06.jsonl(args.frames) if f.get("kind") == "exportItemComplete"]
    observed = observed_for_job(observed, args.job)
    if args.observations or args.frames:
        by_key = {(str(uuid.UUID(bytes=r[0])), r[1]): r for r in rows}
        lost = []
        for o in observed:
            r = by_key.get((o.get("job"), o.get("item")))
            if r is None or r[2] != "succeeded" or r[3] != o.get("name") or (o.get("hash") and r[4].hex() != o.get("hash")):
                lost.append(o)
        report.check("V72-acknowledged-not-lost", "every observed jobItemComplete is succeeded with the same name and hash",
                     not lost, {"lost": 0}, {"observed": len(observed), "lost": lost[:20]})

    failed = [a for a in report.assertions if a["result"] == "FAIL"]
    result = {"tool": "verify_exports_s21.py", "result": "FAIL" if failed or not report.assertions else "PASS",
              "assertions": report.assertions, "coverage": coverage,
              "readers": {"exiftool": exiftool_path() is not None, "sips": os.path.exists("/usr/bin/sips")},
              "notRun": [a["id"] for a in report.assertions if a["result"] == "NOT RUN"]}
    text = json.dumps(result, indent=2, sort_keys=True, default=str)
    if args.output:
        with open(args.output, "w") as handle:
            handle.write(text)
    print(text)
    return 1 if result["result"] == "FAIL" else 0


if __name__ == "__main__":
    sys.exit(main())
