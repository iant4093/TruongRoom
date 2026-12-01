#!/usr/bin/env python3
"""Independent verifier of S06 export outputs (brief section 6.5: V60–V65, V67–V70, V72; V66 is
export_oracle_compare.py and V71 is verify_catalog.py's catalog_export_checks).

Standard library for the structure: a JPEG marker parser, a TIFF IFD parser and an ICC header/
`desc` reader written here; `sips` (Apple, ImageIO-based, structure only) and — when run in the
pinned S06 venv — Pillow (libjpeg-turbo) and tifffile as the second pixel decoders. It opens the
catalog read-only and never trusts an app-reported status.

  verify_exports.py --package <catalog.trcat> --root <destination folder> [--root …]
                    [--source-root NAME=PATH …] [--placed <json {name: sha256}>]
                    [--commands <commands.jsonl>] [--observations <observations.jsonl>] [--frames <app frames.jsonl>]
                    [--originals-manifest <json> --originals-root <dir>] [--job <uuid>] [--output verification.json]

Assertions:
  V60 every succeeded item's file exists with the recorded size and SHA-256; no own-pattern
      `.truongroom-export-…partial` file is left; every regular file in a destination is accounted
      for (a succeeded output or a probe-placed file)
  V61 per job: targets × configurations − skipped = succeeded + failed + cancelled (+ pending and
      promoting for a stopped or interrupted job); counts reconcile
  V62 dimensions from two decoders (Pillow/tifffile when present, sips, and this parser) equal the
      expected oriented size (exiftool on the original when installed, else the catalog's size,
      oriented by the catalog orientation read here)
  V63 exactly one ICC profile; description "sRGB IEC61966-2.1"; class `mntr`; color space `RGB `
  V64 JPEG: SOF precision 8, 3 components; TIFF: BitsPerSample 16,16,16, SamplesPerPixel 3, no
      ExtraSamples, SampleFormat uint (absent or 1), compression 1, photometric RGB, chunky
  V65 orientation absent or 1; no GPS IFD, MakerNote or IFD1 thumbnail; metadata tags ⊆ the policy
      allowlist plus structural tags
  V67 each item's recipe_hash equals the head hash recorded at Queue time (commands.jsonl and/or
      the app's `exportQueue` ledger record)
  V68 originals' SHA-256 unchanged (with --originals-manifest)
  V69 no file for cancelled/failed/pending items; no item has two files; one output hash per file
  V70 probe-placed (pre-existing collision) files byte-identical
  V72 every observed `jobItemComplete` is `succeeded` in the catalog with the same name and hash
      (acknowledged-but-lost = 0)

Exit status: 0 PASS, 1 FAIL, 2 usage error.
"""

import argparse
import hashlib
import json
import os
import shutil
import sqlite3
import struct
import subprocess
import sys
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import s16_oracle  # noqa: E402  (S16: the output frame's size of a recipe with a crop)

sys.dont_write_bytecode = True
PARTIAL_PREFIX = ".truongroom-export-"

# TIFF/Exif tags the S06 encoders may write: the metadata allowlist (S06 brief 3.5) plus the
# structural tags ImageIO writes for any image. Anything else is a V65 failure.
ALLOWED_TIFF_TAGS = {
    254, 256, 257, 258, 259, 262, 273, 274, 277, 278, 279, 282, 283, 284, 296, 305, 306, 315, 33432, 271, 272, 339, 317, 34665, 34675,
    322, 323, 324, 325,
    # FillOrder (structural, baseline TIFF; ImageIO's 16-bit TIFF writer adds it; measured in S06 phase 2 I4).
    266,
}
ALLOWED_EXIF_TAGS = {
    36864, 36867, 36868, 37521, 37522, 33434, 33437, 37386, 41989, 42035, 42036, 34855, 40960, 40961, 40962, 40963, 37510, 34864,
    36880, 36881, 36882, 37520,
}
FORBIDDEN = {34853: "GPS IFD", 37500: "MakerNote", 42033: "BodySerialNumber", 42037: "LensSerialNumber", 513: "JPEGInterchangeFormat"}


class Report:
    def __init__(self):
        self.assertions = []

    def check(self, identifier, description, passed, expected, actual):
        self.assertions.append({"id": identifier, "description": description, "result": "PASS" if passed else "FAIL",
                                "expected": expected, "actual": actual})

    @property
    def passed(self):
        return bool(self.assertions) and all(a["result"] == "PASS" for a in self.assertions)


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


# ---- JPEG ---------------------------------------------------------------------------------

def jpeg_segments(data):
    segments = []
    if data[:2] != b"\xff\xd8":
        return segments
    index = 2
    while index + 4 <= len(data) and data[index] == 0xFF:
        marker = data[index + 1]
        if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:
            index += 2
            continue
        length = struct.unpack(">H", data[index + 2:index + 4])[0]
        segments.append((marker, data[index + 4:index + 2 + length]))
        if marker == 0xDA:
            break
        index += 2 + length
    return segments


def jpeg_facts(path):
    with open(path, "rb") as handle:
        head = handle.read(1 << 20)
    segments = jpeg_segments(head)
    facts = {"iccSegments": [], "sof": None, "exif": None}
    for marker, payload in segments:
        if marker == 0xE2 and payload[:12] == b"ICC_PROFILE\0":
            facts["iccSegments"].append((payload[12], payload[13], payload[14:]))
        if marker in (0xC0, 0xC1, 0xC2) and facts["sof"] is None:
            precision, height, width, components = payload[0], struct.unpack(">H", payload[1:3])[0], struct.unpack(">H", payload[3:5])[0], payload[5]
            sampling = [payload[6 + 3 * i + 1] for i in range(components)]
            facts["sof"] = {"precision": precision, "width": width, "height": height, "components": components, "sampling": sampling}
        if marker == 0xE1 and payload[:6] == b"Exif\0\0" and facts["exif"] is None:
            facts["exif"] = payload[6:]
    icc = b"".join(chunk for _, _, chunk in sorted(facts["iccSegments"]))
    return facts, icc


# ---- TIFF ---------------------------------------------------------------------------------

def tiff_ifds(data, offset=None, base=0):
    """Returns (byte order, [IFD entries dicts], parser) for a TIFF stream (`data` from `base`)."""
    order = "<" if data[base:base + 2] == b"II" else ">"
    def u16(at): return struct.unpack(order + "H", data[base + at:base + at + 2])[0]
    def u32(at): return struct.unpack(order + "I", data[base + at:base + at + 4])[0]
    sizes = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8, 11: 4, 12: 8}

    def read_ifd(at):
        entries = {}
        if at <= 0 or base + at + 2 > len(data):
            return entries, 0
        count = u16(at)
        for i in range(count):
            e = at + 2 + 12 * i
            tag, kind, n = u16(e), u16(e + 2), u32(e + 4)
            size = sizes.get(kind, 1) * n
            value_at = e + 8 if size <= 4 else u32(e + 8)
            entries.setdefault(tag, []).append((kind, n, value_at))
        next_at = u32(at + 2 + 12 * count) if base + at + 2 + 12 * count + 4 <= len(data) else 0
        return entries, next_at

    def values(entry):
        kind, n, at = entry
        if kind == 3:
            return [u16(at + 2 * i) for i in range(n)]
        if kind == 4:
            return [u32(at + 4 * i) for i in range(n)]
        if kind == 2:
            return data[base + at:base + at + n].rstrip(b"\0").decode("latin-1")
        if kind in (5,):
            return [u32(at + 8 * i) / max(1, u32(at + 8 * i + 4)) for i in range(n)]
        return data[base + at:base + at + n * sizes.get(kind, 1)]

    first = offset if offset is not None else u32(4)
    ifd0, next_at = read_ifd(first)
    return order, ifd0, next_at, read_ifd, values


def tiff_file_facts(path):
    with open(path, "rb") as handle:
        data = handle.read()
    order, ifd0, next_at, read_ifd, values = tiff_ifds(data)
    exif = {}
    if 34665 in ifd0:
        exif, _ = read_ifd(values(ifd0[34665][0])[0])
    icc = values(ifd0[34675][0]) if 34675 in ifd0 else b""
    return {"ifd0": ifd0, "exif": exif, "next": next_at, "values": values, "iccCount": len(ifd0.get(34675, [])), "icc": icc, "size": len(data)}


def icc_facts(icc):
    if len(icc) < 132:
        return {"valid": False}
    profile_class = icc[12:16].decode("latin-1")
    space = icc[16:20].decode("latin-1")
    description = None
    count = struct.unpack(">I", icc[128:132])[0]
    for i in range(count):
        tag, offset, size = struct.unpack(">4sII", icc[132 + 12 * i:144 + 12 * i])
        if tag == b"desc":
            body = icc[offset:offset + size]
            if body[:4] == b"desc":
                n = struct.unpack(">I", body[8:12])[0]
                description = body[12:12 + n].rstrip(b"\0").decode("latin-1")
            elif body[:4] == b"mluc":
                records, record_size = struct.unpack(">II", body[8:16])
                if records:
                    length, start = struct.unpack(">II", body[20:28])
                    description = body[start:start + length].decode("utf-16-be")
    return {"valid": True, "class": profile_class, "space": space, "description": description}


def sips_size(path):
    result = subprocess.run(["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", path], capture_output=True, text=True)
    width = height = None
    for line in result.stdout.splitlines():
        if "pixelWidth" in line:
            width = int(line.split()[-1])
        if "pixelHeight" in line:
            height = int(line.split()[-1])
    return width, height


def pillow_size(path):
    try:
        if path.lower().endswith(".tif"):
            import tifffile
            with tifffile.TiffFile(path) as tif:
                page = tif.pages[0]
                return page.imagewidth, page.imagelength, "tifffile"
        from PIL import Image
        # ADR102-RU2: a 19008 × 12672 export (240.9 MP) is past Pillow's default decompression-bomb error (2 × 89.5 MP).
        # These are the app's own outputs, never larger than its import limit (268,435,456 px, ADR-102): allow that size.
        Image.MAX_IMAGE_PIXELS = max(Image.MAX_IMAGE_PIXELS or 0, 1 << 28)
        with Image.open(path) as image:
            image.load()  # a full decode: a truncated file fails here
            return image.width, image.height, "Pillow"
    except ImportError:
        return None, None, "unavailable"
    except Exception as error:  # noqa: BLE001 - a decode failure is a finding
        return None, None, f"error {type(error).__name__}"


def exiftool_size(path):
    tool = shutil.which("exiftool") or ("/opt/homebrew/bin/exiftool" if os.path.exists("/opt/homebrew/bin/exiftool") else None)
    if not tool or not path or not os.path.exists(path):
        return None
    # A RAW's rendered size is its default crop where the file declares one (DNG DefaultCropSize);
    # exiftool's ImageWidth/Height of a RAW is the full sensor read-out including masked margins
    # (measured in S06 phase 2: a NEF reads 4992×3280, its rendered image is 4928×3264), so without
    # a crop tag exiftool cannot give the rendered size and returns ("full", w, h) for the record only.
    result = subprocess.run([tool, "-j", "-n", "-ImageWidth", "-ImageHeight", "-DefaultCropSize", path], capture_output=True, text=True)
    try:
        row = json.loads(result.stdout)[0]
    except (ValueError, IndexError):
        return None
    crop = row.get("DefaultCropSize")
    if isinstance(crop, str) and len(crop.split()) == 2:
        width, height = (int(round(float(v))) for v in crop.split())
        return width, height
    if isinstance(crop, list) and len(crop) == 2:
        return int(round(float(crop[0]))), int(round(float(crop[1])))
    try:
        return ("full", int(row["ImageWidth"]), int(row["ImageHeight"]))
    except (ValueError, KeyError, TypeError):
        return None


def jsonl(path):
    if not path or not os.path.exists(path):
        return []
    rows = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                try:
                    rows.append(json.loads(line))
                except ValueError:
                    pass
    return rows


def use_second_decoder_venv():
    """V62 needs a second pixel decoder (Pillow/tifffile). When this interpreter lacks them, re-run
    this same script under the pinned test-only venv TestWork/S06/venv (C6-16) if it exists; the
    verifier itself stays standard-library code."""
    if os.environ.get("TR_VERIFY_EXPORTS_REEXEC") == "1":
        return
    try:
        import PIL  # noqa: F401
        import tifffile  # noqa: F401
        return
    except ImportError:
        pass
    here = os.path.dirname(os.path.abspath(__file__))
    for root in (os.environ.get("TR_DATA_ROOT"), os.path.join(here, "..", "..")):
        venv = os.path.join(os.path.abspath(root), "TestWork", "S06", "venv", "bin", "python3") if root else None
        if venv and os.path.exists(venv):
            os.environ["TR_VERIFY_EXPORTS_REEXEC"] = "1"
            os.execv(venv, [venv, os.path.abspath(__file__)] + sys.argv[1:])


def frozen_crop(recipe):
    """S16: the crop operation's params of a frozen recipe (defaults filled in), or None without one."""
    if recipe is None:
        return None
    try:
        operations = json.loads(recipe).get("operations", [])
    except (ValueError, AttributeError):
        return None
    for operation in operations:
        if isinstance(operation, dict) and operation.get("id") == "crop" and isinstance(operation.get("params"), dict):
            return dict(s16_oracle.default_crop(), **operation["params"])
    return None

def acknowledgement_losses(observations, frames, catalog_id, all_rows, scenario=None, exclude=()):
    """V72: (observed, lost). Every acknowledged item (the test's `jobItemComplete` observations, and the app's frame
    ledger `exportItemComplete` records of this catalog: a frame record naming another catalog is not judged here) must be
    `succeeded` in the catalog with the same name and hash. With `scenario`, only that scenario's observations are judged
    (lease 12, S06 test12: catalog L's verification read RU-1's catalog-A acknowledgements as lost); an observation
    without a scenario is always judged. `exclude`: scenarios whose observations belong to another catalog and are not
    judged here (lease 12, B1-A confirmation review finding 1: S06's catalog-A final pass judged ADR102's catalog-L acks)."""
    observed = [o for o in observations if o.get("observation") == "jobItemComplete"
                and (scenario is None or o.get("scenario") in (None, scenario))
                and not (o.get("scenario") is not None and o.get("scenario") in exclude)]
    frames_all = [f for f in frames if f.get("kind") == "exportItemComplete"]
    observed += [{"job": f.get("job"), "item": f.get("item"), "name": f.get("name"), "hash": f.get("hash")}
                 for f in frames_all if not (f.get("catalog") and f.get("catalog") != catalog_id)]
    by_key = {(str(uuid.UUID(bytes=r[0])), r[1]): r for r in all_rows}
    lost = []
    for o in observed:
        r = by_key.get((o.get("job"), o.get("item")))
        if r is None or r[2] != "succeeded" or r[3] != o.get("name") or (o.get("hash") and r[4].hex() != o.get("hash")):
            lost.append(o)
    return observed, lost

def main():
    use_second_decoder_venv()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--package", required=True)
    parser.add_argument("--root", action="append", required=True, help="a destination folder (repeatable)")
    parser.add_argument("--source-root", action="append", default=[], metavar="NAME=PATH")
    parser.add_argument("--placed", help="JSON {name: sha256} of files the probe placed in a destination")
    parser.add_argument("--commands")
    parser.add_argument("--observations")
    parser.add_argument("--frames")
    parser.add_argument("--originals-manifest")
    parser.add_argument("--originals-root")
    parser.add_argument("--job")
    parser.add_argument("--exclude-scenario", action="append", default=[],
                        help="V72 does not judge this scenario's observations (repeatable): another catalog's scenario (S06's "
                        "catalog-A final pass excludes ADR102, whose catalog-L outputs test12 verifies itself)")
    parser.add_argument("--scenario", help="V72 judges only the test's acknowledgements of this scenario (a record without a "
                        "scenario is always judged): a run whose scenarios use several catalogs (S06 test12's catalog L)")
    parser.add_argument("--output")
    parser.add_argument("--after-kill", action="store_true",
                        help="the app was just SIGKILLed and not reopened: a partial of an item whose job is still queued/running "
                             "(not reconciled yet) is crash residue the next open removes, reported, not a failure")
    args = parser.parse_args()

    report = Report()
    database = os.path.join(os.path.abspath(args.package), "catalog.sqlite")
    if not os.path.exists(database):
        print("no catalog.sqlite", file=sys.stderr)
        return 2
    connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
    rows = connection.execute(
        """SELECT i.job_id, i.item_id, i.state, i.output_name, i.output_hash, i.output_bytes, i.output_width, i.output_height,
                  i.output_bit_depth, i.recipe_hash, i.variant_id, j.intent, j.state, a.orientation, a.width, a.height,
                  l.relative_path, s.display_path, i.attempt, o.display_name, r.recipe
           FROM job_items i JOIN jobs j ON j.job_id = i.job_id
           JOIN output_roots o ON o.root_id = i.output_root_id
           LEFT JOIN revisions r ON r.revision_id = i.revision_id AND r.variant_id = i.variant_id
           JOIN variants v ON v.variant_id = i.variant_id JOIN assets a ON a.asset_id = v.asset_id
           LEFT JOIN asset_locations l ON l.asset_id = a.asset_id AND l.is_primary = 1
           LEFT JOIN source_roots s ON s.root_id = l.root_id
           WHERE j.kind = 'export' ORDER BY j.enqueue_sequence, i.item_id""").fetchall()
    jobs = connection.execute("SELECT job_id, state, intent FROM jobs WHERE kind = 'export' ORDER BY enqueue_sequence").fetchall()
    # Partial names of items whose job a crash left unreconciled (queued/running), any attempt so far.
    unreconciled_partials = set()
    for token, attempt in connection.execute(
            "SELECT i.item_token, i.attempt FROM job_items i JOIN jobs j ON j.job_id = i.job_id "
            "WHERE j.kind = 'export' AND j.state IN ('queued','running') AND i.state IN ('pending','promoting')").fetchall():
        for a in range(0, attempt + 1):
            unreconciled_partials.add(f"{PARTIAL_PREFIX}{uuid.UUID(bytes=token)}-a{a}.partial")
    catalog_id = str(uuid.UUID(bytes=connection.execute("SELECT catalog_id FROM catalog_info").fetchone()[0]))
    connection.close()
    if args.job:
        rows = [r for r in rows if str(uuid.UUID(bytes=r[0])) == args.job]
        jobs = [j for j in jobs if str(uuid.UUID(bytes=j[0])) == args.job]
    roots = [os.path.abspath(r) for r in args.root]
    sources = dict(value.partition("=")[::2] for value in args.source_root)
    placed = json.load(open(args.placed)) if args.placed and os.path.exists(args.placed) else {}
    # Scope: the items whose destination is one of the given folders (matched by the destination's
    # recorded folder name, docs/30: names only). Folders cleaned after their own verification
    # (rolling cleanup, docs/35) and other runs' destinations are therefore not "missing" here.
    root_by_name = {}
    for root in roots:
        root_by_name.setdefault(os.path.basename(root.rstrip("/")), root)
    scope_note = {"roots": sorted(root_by_name), "itemsInCatalog": len(rows)}
    all_rows = rows  # V72 checks acknowledgements against the whole catalog, not only these folders
    rows = [r for r in rows if r[19] in root_by_name]
    in_scope_jobs = {r[0] for r in rows}
    jobs = [j for j in jobs if j[0] in in_scope_jobs]
    scope_note["itemsInScope"] = len(rows)

    def locate(name, display=None):
        candidates = [root_by_name[display]] if display in root_by_name else roots
        for root in candidates:
            path = os.path.join(root, name)
            if os.path.isfile(path):
                return path
        return None

    # V60
    problems = []
    succeeded = [r for r in rows if r[2] == "succeeded"]
    accounted = set(placed)
    for r in succeeded:
        path = locate(r[3], r[19])
        accounted.add(r[3])
        if path is None:
            problems.append({"item": r[1], "name": r[3], "problem": "missing"})
            continue
        if os.path.getsize(path) != r[5] or sha256_file(path) != r[4].hex():
            problems.append({"item": r[1], "name": r[3], "problem": "size/hash differ"})
    partials = []
    crash_residue = []
    unaccounted = []
    for root in roots:
        for name in sorted(os.listdir(root)):
            path = os.path.join(root, name)
            if not os.path.isfile(path):
                continue
            if name.startswith(PARTIAL_PREFIX):
                if args.after_kill and name in unreconciled_partials:
                    crash_residue.append(name)
                else:
                    partials.append(name)
            elif not name.startswith(".") and name not in accounted:
                unaccounted.append(name)
    report.check("V60-outputs-present", "every succeeded item's file exists with its size and SHA-256; no own partials; every file accounted for",
                 not problems and not partials and not unaccounted, {"problems": [], "partials": [], "unaccounted": []},
                 {"problems": problems[:20], "partials": partials, "unaccounted": unaccounted[:20], "succeeded": len(succeeded),
                  "scope": scope_note, "crashResidue": crash_residue, "afterKill": bool(args.after_kill)})

    # V61
    count_problems = []
    for job_id, state, intent in jobs:
        items = [r for r in rows if r[0] == job_id]
        parsed = json.loads(intent)
        by = {}
        for r in items:
            by[r[2]] = by.get(r[2], 0) + 1
        expected_outputs = parsed.get("targetCount", 0) * 1 - by.get("skipped", 0)
        closed = by.get("succeeded", 0) + by.get("failed", 0) + by.get("cancelled", 0)
        open_ = by.get("pending", 0) + by.get("promoting", 0)
        ok = len(items) == parsed.get("targetCount") and expected_outputs == closed + open_
        if state in ("completed", "cancelled"):
            ok = ok and by.get("pending", 0) == 0 and (state == "cancelled" or by.get("promoting", 0) == 0)
        if not ok:
            count_problems.append({"job": str(uuid.UUID(bytes=job_id)), "state": state, "counts": by, "targetCount": parsed.get("targetCount")})
    report.check("V61-counts", "targets × configurations − skipped = succeeded + failed + cancelled (+ open items of a stopped job)",
                 not count_problems, [], count_problems)

    # V62–V65 per succeeded file
    dims, icc_problems, structure, metadata = [], [], [], []
    geometry_items = []
    decoders = set()
    for r in succeeded:
        path = locate(r[3], r[19])
        if path is None:
            continue
        orientation = r[13] or 1
        source = os.path.join(sources[r[17]], r[16]) if r[17] in sources and r[16] else None
        exif = exiftool_size(source)
        # The expected size: exiftool's default crop when the RAW declares one, else the size the
        # import recorded (independent of the export path), oriented by the catalog orientation.
        native = exif if exif and exif[0] != "full" else (r[14], r[15])
        expected = (native[1], native[0]) if orientation >= 5 else native
        # S16 (V156): a frozen recipe with a crop operation exports the output frame (the crop
        # rectangle's pixel size, exchanged for odd quarter turns), computed by the independent oracle.
        crop = frozen_crop(r[20])
        if crop is not None:
            expected = s16_oracle.output_size(crop, expected[0], expected[1])
            geometry_items.append({"item": r[1], "expected": list(expected), "geometryNode": not s16_oracle.is_render_identity(crop)})
        sw, sh = sips_size(path)
        pw, ph, decoder = pillow_size(path)
        decoders.add(decoder)
        is_tiff = path.lower().endswith(".tif")
        if is_tiff:
            facts = tiff_file_facts(path)
            values = facts["values"]
            ifd0 = facts["ifd0"]
            ow, oh = values(ifd0[256][0])[0], values(ifd0[257][0])[0]
            icc = facts["icc"]
            icc_count = facts["iccCount"]
            bits = values(ifd0[258][0]) if 258 in ifd0 else []
            checks = {
                "bits": bits == [16, 16, 16], "samples": values(ifd0[277][0]) == [3] if 277 in ifd0 else False,
                "noExtraSamples": 338 not in ifd0, "sampleFormat": 339 not in ifd0 or set(values(ifd0[339][0])) == {1},
                "uncompressed": values(ifd0[259][0]) == [1] if 259 in ifd0 else False, "rgb": values(ifd0[262][0]) == [2] if 262 in ifd0 else False,
                "chunky": 284 not in ifd0 or values(ifd0[284][0]) == [1],
                "exactSize": facts["size"] >= ow * oh * 6 and facts["size"] < ow * oh * 6 + (1 << 20),
            }
            orientation_tag = values(ifd0[274][0])[0] if 274 in ifd0 else None
            unknown = sorted(set(ifd0) - ALLOWED_TIFF_TAGS) + sorted(set(facts["exif"]) - ALLOWED_EXIF_TAGS)
            forbidden = [FORBIDDEN[t] for t in FORBIDDEN if t in ifd0 or t in facts["exif"]]
            thumbnail = facts["next"] != 0
        else:
            facts, icc = jpeg_facts(path)
            sof = facts["sof"] or {}
            ow, oh = sof.get("width"), sof.get("height")
            checks = {"precision8": sof.get("precision") == 8, "threeComponents": sof.get("components") == 3}
            orientation_tag, unknown, forbidden, thumbnail = None, [], [], False
            if facts["exif"]:
                _, ifd0, next_at, read_ifd, values = tiff_ifds(facts["exif"], base=0)
                exif_ifd = {}
                if 34665 in ifd0:
                    exif_ifd, _ = read_ifd(values(ifd0[34665][0])[0])
                orientation_tag = values(ifd0[274][0])[0] if 274 in ifd0 else None
                unknown = sorted(set(ifd0) - ALLOWED_TIFF_TAGS) + sorted(set(exif_ifd) - ALLOWED_EXIF_TAGS)
                forbidden = [FORBIDDEN[t] for t in FORBIDDEN if t in ifd0 or t in exif_ifd]
                thumbnail = next_at != 0
            # Exactly one ICC chain: sequence numbers 1…N each once, every segment declaring N (ICC.1 B.4).
            sequences = sorted(seq for seq, _, _ in facts["iccSegments"])
            totals = {total for _, total, _ in facts["iccSegments"]}
            one_chain = bool(sequences) and len(totals) == 1 and sequences == list(range(1, sequences[-1] + 1)) and sequences[-1] == totals.pop()
            icc_count = 1 if one_chain else (0 if not sequences else 2)
            checks["chroma"] = facts["sof"]["sampling"] if facts["sof"] else None
        dims.append({"item": r[1], "expected": list(expected), "parser": [ow, oh], "sips": [sw, sh], "second": [pw, ph], "decoder": decoder,
                     "catalog": [r[6], r[7]], "exiftool": list(exif) if exif else None,
                     "ok": [ow, oh] == list(expected) and [sw, sh] == list(expected) and (pw is None or [pw, ph] == list(expected))
                     and [r[6], r[7]] == list(expected) and decoder != "unavailable" and not decoder.startswith("error")})
        profile = icc_facts(icc)
        icc_ok = icc_count == 1 and profile.get("valid") and profile.get("class") == "mntr" and profile.get("space") == "RGB " \
            and profile.get("description") == "sRGB IEC61966-2.1"
        if not icc_ok:
            icc_problems.append({"item": r[1], "count": icc_count, "profile": profile})
        chroma = checks.pop("chroma", None)
        if not all(checks.values()):
            structure.append({"item": r[1], "checks": checks})
        if orientation_tag not in (None, 1) or forbidden or unknown or thumbnail:
            metadata.append({"item": r[1], "orientation": orientation_tag, "forbidden": forbidden, "unknownTags": unknown, "thumbnail": thumbnail})
        if chroma is not None:
            dims[-1]["chroma"] = chroma
    report.check("V62-dimensions", "two decoders (Pillow/tifffile and sips) and this parser equal the expected oriented size (exiftool on the "
                 "original when installed)", bool(dims) and all(d["ok"] for d in dims), "expected", {"items": dims[:40], "decoders": sorted(decoders)})
    wrong = [d for d in dims if not d["ok"] and d.get("item") in {g["item"] for g in geometry_items}]
    report.check("V156-geometry-dimensions", "S16: every exported recipe with a crop operation has the output frame's size "
                 "(independent oracle) and is written upright", not wrong, [], {"cropItems": len(geometry_items),
                                                                               "withGeometryNode": sum(g["geometryNode"] for g in geometry_items),
                                                                               "wrong": wrong[:20]})
    report.check("V63-icc", "exactly one ICC: sRGB IEC61966-2.1, class mntr, space RGB", bool(succeeded) and not icc_problems, [], icc_problems[:20])
    report.check("V64-structure", "JPEG SOF precision 8, Nf 3; TIFF 16,16,16 / SamplesPerPixel 3 / no ExtraSamples / uint / uncompressed / RGB",
                 bool(succeeded) and not structure, [], structure[:20])
    report.check("V65-metadata", "orientation absent or 1; no GPS, MakerNote, serial numbers or IFD1 thumbnail; tags within the policy allowlist",
                 bool(succeeded) and not metadata, [], metadata[:20])

    # V67: the app's own `exportQueue` ledger record names the job; the test's commands.jsonl
    # (recorded independently from the catalog just before the click) names variants only, so an
    # item's hash must be one recorded for its variant at a Queue click.
    queued = {}
    by_variant = {}
    for row in jsonl(args.commands):
        if row.get("action") == "exportQueue":
            for variant, recipe in (row.get("recipeHashes") or {}).items():
                if recipe:
                    by_variant.setdefault(variant, set()).add(recipe)
    for row in jsonl(args.frames):
        if row.get("kind") == "exportQueue":
            for entry in (row.get("targets") or "").split(","):
                parts = entry.split(":")
                if len(parts) == 3:
                    queued.setdefault(row.get("job"), {})[parts[0]] = parts[1]
    mismatched = []
    checked = 0
    for r in rows:
        job = str(uuid.UUID(bytes=r[0]))
        variant = str(uuid.UUID(bytes=r[10]))
        app_record = queued.get(job, {}).get(variant)
        test_record = by_variant.get(variant)
        if app_record is None and test_record is None:
            continue
        checked += 1
        if (app_record is not None and app_record != r[9].hex()) or (test_record is not None and r[9].hex() not in test_record):
            mismatched.append({"job": job, "item": r[1], "app": app_record, "test": sorted(test_record or [])})
    report.check("V67-frozen-recipes", "each item's recipe_hash equals the hash recorded at Queue time, even after later edits",
                 checked > 0 and not mismatched, {"checked>0": True, "mismatched": []}, {"checked": checked, "mismatched": mismatched[:20]})

    # V68
    if args.originals_manifest:
        manifest = json.load(open(args.originals_manifest))
        manifest = manifest.get("sha256", manifest)
        changed = [p for p, h in manifest.items() if sha256_file(os.path.join(args.originals_root, p)) != h]
        report.check("V68-originals", "originals' SHA-256 unchanged", not changed, [], changed[:20])

    # V69
    file_problems = []
    succeeded_names = {r[3] for r in succeeded}
    for r in rows:
        if r[2] in ("cancelled", "failed", "pending") and r[3] not in succeeded_names and r[3] not in placed and locate(r[3], r[19]):
            file_problems.append({"item": r[1], "state": r[2], "name": r[3], "problem": "a file exists for an unfinished item"})
    hashes = {}
    for r in succeeded:
        hashes.setdefault(r[4], []).append(r[3])
    same_variant_files = {}
    for r in succeeded:
        same_variant_files.setdefault((r[0], r[10]), []).append(r[3])
    for key, names in same_variant_files.items():
        if len(names) > 1:
            file_problems.append({"job": str(uuid.UUID(bytes=key[0])), "names": names, "problem": "one item, two files"})
    report.check("V69-no-stray-outputs", "no file for cancelled/failed/pending items; one file per item", not file_problems, [], file_problems[:20])

    # V70
    placed_problems = []
    for name, digest in placed.items():
        path = locate(name)
        if path is None or sha256_file(path) != digest:
            placed_problems.append({"name": name, "problem": "missing" if path is None else "changed"})
    if placed:
        report.check("V70-collisions-untouched", "pre-existing collision files are byte-identical", not placed_problems, [], placed_problems)

    # V72
    observed, lost = acknowledgement_losses(jsonl(args.observations), jsonl(args.frames), catalog_id, all_rows, args.scenario,
                                            exclude=args.exclude_scenario)
    report.check("V72-acknowledged-not-lost", "every observed jobItemComplete is succeeded in the catalog with the same name and hash",
                 not lost, {"lost": 0, "observed>0": True}, {"observed": len(observed), "lost": lost[:20]})

    result = {"tool": "verify_exports.py", "result": "PASS" if report.passed else "FAIL", "assertions": report.assertions}
    text = json.dumps(result, indent=2, sort_keys=True)
    if args.output:
        with open(args.output, "w") as handle:
            handle.write(text)
    print(text)
    return 0 if report.passed else 1


if __name__ == "__main__":
    sys.exit(main())
