#!/usr/bin/env python3
"""S23c checks of the independent catalog verifier (V-L6, V-L15, V-L16, V-L16b, V-L17, V-L18). Standard library only.

Imported by verify_catalog.py for packages whose schema has migration v14 (S23c; v13 is S22b's), and runnable
alone on a package (`--package`), read-only, for the real-use probe. Written from the S23 brief (sections 5, 6,
10, 11, 13), C23-5/C23-12/C23-13, ADR-050.3/050.5, ADR-054.2, ADR-072, document 30 and the v14 DDL with its
doc comment (`V14LightroomRelinkSchema.swift`), not from the S23c Swift code: everything is derived from the
catalog bytes and the package's artifact files.

- V-L6 relink and merge (ADR-050.3, C23-13): a `relinked` original's asset has the relink's size and hash and
  its one primary location (available, verified with that hash, size and the relink command's sequence, under
  a read-only `addSource` root); a `merged` original keeps no size, hash or location, its file equals the
  asset it was merged into, every variant of it is tombstoned, and the variants the merge tombstoned (one
  non-undoable `lightroom.relinkMerge` Library op of the relink command, never on the undo list) are exactly
  its `lightroom_merged_variants` rows. Each merged variant was re-created on that asset by a
  `lightroom.relink.variant` command: a parentless baseline whose recipe is the old baseline's with the new
  `sourceAssetID` (same operations; hash = SHA-256 of its bytes) and the old metadata, first event
  `variant.create` "Imported from Lightroom (merged on relink)"; the old edits (if the old head was not the
  baseline) as one `lightroom.relink.edits` child "Edits made before relink (merged)"; each old snapshot as a
  `lightroom.relink.snapshot` child of the new baseline with the same name and re-encoded recipe; a superset of
  the old keywords; the old manual-collection and Quick Collection memberships (as many as the relink.variant
  result's `collections`, each copied row in a collection of the old one) and its folder stack (the result's
  `stack` is the old one's, unless recorded `stackNotKept`; V106 replays the row); and the old Lightroom
  history (and full settings) copied. Nothing is overwritten: the
  import map still names the old variant, which gained no revision or history event after the merge.
- V-L15 full Lightroom history: each kept settings row (`role = 'historyStepSettings'` in `retained_interchange`, the
  one retained-interchange table of migration v13; batch B1-I, coded as `lightroom_history_settings`) belongs to a
  `lightroom_history` row, inflates (one zlib stream) to exactly `decoded_length` bytes whose SHA-256 is
  `decoded_sha256` = the history row's `settings_sha256`, has the history row's command, and exists only
  for imports whose options say `"historyMode":"full"` (or as the copy on a merged variant); import options
  are strict JSON with a known history mode and a boolean `keepLightroomMedia` when present.
- V-L16 kept Lightroom previews and Smart Previews (ADR-054.2, C23-12): only for offline originals of an
  import with `keepLightroomMedia: true`, written by the photo's (resp. the asset master's)
  `lightroom.import.photo` command; their artifacts have the right format (`lr-preview-jpeg` /
  `lr-smart-preview-dng`, v1), a promoted file with that size and SHA-256, the right magic (JPEG `FF D8 FF`;
  TIFF/DNG `II*\\0` or `MM\\0*`) and at most 4 MiB / 32 MiB; `long_dimension` = max(width, height);
  `lr_file_uuid` is a UUID; a Lightroom preview is never a revision artifact (never an editing source).
- V-L16b media dimensions: the stored width and height equal the JPEG frame header's (SOF) or the DNG primary
  image's (ImageWidth/ImageLength or DefaultCropSize), either orientation. Files whose dimensions this reader
  cannot find are counted as unverified (a fact), not failed.
- V-L17 relink command kinds and recorded results: `lightroom.relink` (no revision, no event; its items match
  the relink rows, its `mergeOp` the merge op, its `root` the relinked locations' root; batch B1-I follow-up
  round 2: each item's `identity` record says how the binding was decided — each fact recomputed from the
  catalog, the intent's found facts and the rule (name, pixel size, capture time equal to the second, camera
  model where both sides have one); `automatic` exactly when every fact is proven, `user` only with the
  intent's tick and then `confirmed_mismatch = 1`, `notConfirmed` only on a skipped item; each merged item's
  `merge` record: the history steps collapsed, whether an edit was kept, stacks not kept),
  `lightroom.relink.variant` (one revision, one `variant.create` event), `lightroom.relink.edits` (one
  revision, one `edit` event), `lightroom.relink.snapshot` (one revision, no event); results are strict JSON
  with exactly the documented keys and their own sequence; no unknown `lightroom.relink*` kind.
- V-L18 state machine: `offline_originals` in state `relinked` ⇔ a `lightroom_relinks` row, with
  `relinked_sequence` = the sequence of the row's `lightroom.relink` command; every v14 trigger exists.

Facts: relink, merge, history-settings and media counts, and per Lightroom import how many of its variants are
live and how many are tombstoned (for Remove Imported Photos real-use checks).

CLI: python3 -B catalog_lightroom_relink_checks.py --package <Name.trcat> [--out result.json]
Exit status 0 when every S23c assertion passes, 1 when one fails, 2 on usage errors.
"""

import argparse
import hashlib
import json
import os
import re
import sqlite3
import struct
import sys
import unicodedata
import uuid
import zlib
from urllib.parse import quote

sys.dont_write_bytecode = True

V14_TABLES = {"lightroom_previews", "lightroom_smart_previews", "lightroom_relinks", "lightroom_merged_variants"}
# Every trigger of the v14 DDL, by name (V-L18).
V14_TRIGGERS = {
    "retained_interchange_history_step",  # batch B1-I: kept history settings are rows of the one retained-interchange table
    "lightroom_previews_offline", "lightroom_previews_immutable", "lightroom_previews_permanent",
    "lightroom_smart_previews_offline", "lightroom_smart_previews_immutable", "lightroom_smart_previews_permanent",
    "lightroom_relinks_need_offline", "lightroom_relinks_immutable", "lightroom_relinks_permanent",
    "lightroom_merged_variants_immutable", "lightroom_merged_variants_permanent",
    "offline_originals_relink_once", "offline_originals_permanent",
}
# The v14 tables' 16-byte ID and 32-byte hash columns (V15 in verify_catalog.py).
V14_ID_COLUMNS = {
    "lightroom_previews": ["variant_id", "command_id"],
    "lightroom_smart_previews": ["asset_id", "command_id"],
    "lightroom_relinks": ["asset_id", "command_id", "location_id", "merged_into"],
    "lightroom_merged_variants": ["old_variant_id", "new_variant_id", "asset_id", "command_id"],
}
V14_HASH_COLUMNS = {
    "lightroom_previews": ["artifact_hash"],
    "lightroom_smart_previews": ["artifact_hash"],
    "lightroom_relinks": ["source_hash"],
}
RELINK_KINDS = {"lightroom.relink", "lightroom.relink.variant", "lightroom.relink.edits", "lightroom.relink.snapshot"}
MERGE_OP_KIND = "lightroom.relinkMerge"
MERGED_LABEL = "Imported from Lightroom (merged on relink)"
EDITS_LABEL = "Edits made before relink (merged)"
PREVIEW_FORMAT = ("lr-preview-jpeg", 1)
SMART_FORMAT = ("lr-smart-preview-dng", 1)
LIGHTROOM_MEDIA_FORMATS = {PREVIEW_FORMAT[0], SMART_FORMAT[0]}
PREVIEW_MAX = 4 << 20
SMART_MAX = 32 << 20
HISTORY_MODES = {"full", "namesAndDates"}
RESULT_KEYS = {
    "lightroom.relink": {"items", "mergeOp", "root", "sequence"},
    "lightroom.relink.variant": {"asset", "baseline", "collections", "label", "new", "old", "sequence", "stack", "stackNotKept", "stackPosition"},
    "lightroom.relink.edits": {"old", "revisionID", "sequence", "variant"},
    "lightroom.relink.snapshot": {"name", "revisionID", "sequence", "snapshotID"},
}
ITEM_KEYS = {"asset", "identity", "location", "merge", "mergedInto", "result"}
# Batch B1-I follow-up round 2 (orchestrator decision 1): how each binding was decided.
IDENTITY_KEYS = {"camera", "captureTime", "catalogCapture", "decidedBy", "dimensions", "fileCapture", "name"}
IDENTITY_VALUES = {"name": {"match", "differs"}, "dimensions": {"match", "differs", "unknown"},
                   "captureTime": {"match", "differs", "missingInCatalog", "missingInFile", "missingInBoth"},
                   "camera": {"match", "differs", "notCompared"}, "decidedBy": {"automatic", "user", "notConfirmed"}}
MERGE_KEYS = {"editsKept", "historySteps", "stackNotKept"}
# (revisions made, history events made, the action of those events)
EXPECTED_MADE = {"lightroom.relink": (0, 0, None), "lightroom.relink.variant": (1, 1, "variant.create"),
                 "lightroom.relink.edits": (1, 1, "edit"), "lightroom.relink.snapshot": (1, 0, None)}
ANY_UUID = re.compile(r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
LIMIT = 20


# ---- Small helpers ----------------------------------------------------------------------------------

def hexid(value):
    return str(uuid.UUID(bytes=bytes(value))) if isinstance(value, (bytes, bytearray)) and len(value) == 16 else repr(value)


def as_bytes(value):
    return bytes(value) if isinstance(value, (bytes, bytearray)) else value


def uuid_bytes(text):
    """16 bytes of a lowercase hyphenated UUID string, else None (the documented JSON form)."""
    if not isinstance(text, str):
        return None
    try:
        parsed = uuid.UUID(text)
    except ValueError:
        return None
    return parsed.bytes if str(parsed) == text else None


def strict_json(data):
    def pairs(items):
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate key")
        return dict(items)

    def bad_constant(name):
        raise ValueError(f"non-finite number {name}")

    return json.loads(bytes(data).decode("utf-8"), object_pairs_hook=pairs, parse_constant=bad_constant)


def inflate_exactly(compressed, declared):
    """One zlib stream that must hold exactly `declared` bytes, with nothing after it (never more is produced)."""
    compressed = bytes(compressed)
    if len(compressed) < 8 or not isinstance(declared, int) or declared < 1 or declared > (8 << 20):
        raise ValueError("length out of bounds")
    inflater = zlib.decompressobj()
    out = inflater.decompress(compressed, declared + 1)
    if len(out) != declared or not inflater.eof or inflater.unused_data:
        raise ValueError("decoded length differs from the declared length")
    return out


def unframe(blob):
    """Lightroom's framing: 4-byte big-endian decoded length, then one zlib stream with nothing after it."""
    blob = bytes(blob)
    if len(blob) < 10:
        raise ValueError("shorter than the framing")
    declared = struct.unpack(">I", blob[:4])[0]
    if declared < 1 or declared > (8 << 20):
        raise ValueError("declared length out of bounds")
    inflater = zlib.decompressobj()
    out = inflater.decompress(blob[4:], declared + 1)
    if len(out) != declared or not inflater.eof or inflater.unused_data:
        raise ValueError("decoded length differs from the declared length")
    return out


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(1 << 20)
            if not chunk:
                break
            digest.update(chunk)
    return digest.digest()


def tables(connection):
    return {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}


def present(connection):
    return V14_TABLES <= tables(connection)


def merged_new_variants(connection):
    """Variant IDs (bytes) an S23c merge on relink re-created on an existing asset, or an empty set before v14."""
    if "lightroom_merged_variants" not in tables(connection):
        return set()
    return {bytes(v) for (v,) in connection.execute("SELECT new_variant_id FROM lightroom_merged_variants")}


def recipe_modulo_source(data, source_text=None):
    """The recipe JSON as a dict with `sourceAssetID` taken out (or None when it is not a JSON object). When
    `source_text` is given, also whether the recipe named exactly that asset."""
    try:
        document = strict_json(data)
    except (ValueError, UnicodeDecodeError):
        return None, False
    if not isinstance(document, dict) or "sourceAssetID" not in document:
        return None, False
    named = document.pop("sourceAssetID")
    return document, (source_text is None or named == source_text)


def pin_of_intent(intent_bytes):
    """ADR-147 item 1: the (providerID, decoderVersion) a relink command's intent names as `baselinePin`, or None."""
    try:
        intent = strict_json(intent_bytes)
    except (ValueError, UnicodeDecodeError):
        return None
    pin = intent.get("baselinePin") if isinstance(intent, dict) else None
    if isinstance(pin, dict) and set(pin) == {"providerID", "decoderVersion"}:
        return (pin["providerID"], pin["decoderVersion"])
    return None


def without_added_pin(document, pin):
    """ADR-147 item 1: `document` (a recipe dict) with the pin a relink added taken back out (its provider configuration
    returned to providerDefault, the built-in lens correction kept), when it is pinned to exactly `pin`; else unchanged.
    V-L6 then compares the re-created recipe with the old one modulo that pin; V-L21 judges the pin itself."""
    if pin is None or not isinstance(document, dict):
        return document
    config = document.get("providerConfig")
    if not isinstance(config, dict) or config.get("decoderSelection") != "pinned" or (config.get("providerID"), config.get("decoderVersion")) != pin:
        return document
    restored = {key: value for key, value in config.items() if key not in ("providerID", "decoderVersion")}
    restored["decoderSelection"] = "providerDefault"
    return dict(document, providerConfig=restored)


def whole_seconds(milliseconds):
    """Floating-local milliseconds rounded down to the whole second (Python's // floors, as the rule says)."""
    return milliseconds // 1000


def capture_fact(catalog, found):
    """The identity rule's capture-time fact, written from its statement: equal to the second, or which side lacks one."""
    if catalog is None and found is None:
        return "missingInBoth"
    if catalog is None:
        return "missingInCatalog"
    if found is None:
        return "missingInFile"
    return "match" if whole_seconds(catalog) == whole_seconds(found) else "differs"


def name_key(name):
    return unicodedata.normalize("NFC", name).lower()


def import_options(raw):
    """(historyMode, keepLightroomMedia, problem) of a `lightroom_imports.options` value. Defaults: a missing
    `historyMode` is "namesAndDates"; a missing `keepLightroomMedia` (an S23b-era import) is false."""
    try:
        options = strict_json(raw)
    except (ValueError, UnicodeDecodeError) as error:
        return "namesAndDates", False, f"options are not strict JSON: {error}"
    if not isinstance(options, dict):
        return "namesAndDates", False, "options are not a JSON object"
    problem = None
    canonical = json.dumps(options, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if canonical != bytes(raw):
        problem = "options are not sorted-key compact JSON"
    mode = options.get("historyMode", "namesAndDates")
    if mode not in HISTORY_MODES:
        problem = f"unknown historyMode {mode!r}"
        mode = "namesAndDates"
    keep = options.get("keepLightroomMedia", False)
    if type(keep) is not bool:
        problem = "keepLightroomMedia is not a boolean"
        keep = False
    return mode, keep, problem


# ---- Media headers ------------------------------------------------------------------------------------

SOF_MARKERS = {0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF}


def jpeg_dimensions(data):
    """(width, height) from the first SOF frame header, or None when it cannot be found safely."""
    if data[:2] != b"\xff\xd8":
        return None
    index = 2
    while index + 4 <= len(data):
        if data[index] != 0xFF:
            return None
        marker = data[index + 1]
        if marker == 0xFF:  # fill byte
            index += 1
            continue
        if marker in (0x01,) or 0xD0 <= marker <= 0xD7:
            index += 2
            continue
        if marker in (0xD9, 0xDA):  # end of image or start of scan before any frame header
            return None
        length = struct.unpack(">H", data[index + 2:index + 4])[0]
        if length < 2 or index + 2 + length > len(data):
            return None
        if marker in SOF_MARKERS:
            if length < 7:
                return None
            height, width = struct.unpack(">HH", data[index + 5:index + 9])
            return (width, height) if width and height else None
        index += 2 + length
    return None


TIFF_TYPES = {3: ("H", 2), 4: ("I", 4), 5: ("II", 8)}


def tiff_candidate_dimensions(data):
    """Every (width, height) the primary image(s) of a TIFF/DNG declare (ImageWidth/ImageLength and
    DefaultCropSize of each IFD whose NewSubFileType is 0), following IFD0's chain and SubIFDs. Bounded."""
    if data[:4] == b"II*\x00":
        endian = "<"
    elif data[:4] == b"MM\x00*":
        endian = ">"
    else:
        return set()
    found = set()
    pending = [struct.unpack(endian + "I", data[4:8])[0]]
    seen = set()

    def values(entry_type, count, field):
        kind = TIFF_TYPES.get(entry_type)
        if kind is None or count < 1 or count > 16:
            return None
        code, size = kind
        total = size * count
        if total <= 4:
            raw = field
        else:
            offset = struct.unpack(endian + "I", field)[0]
            if offset + total > len(data):
                return None
            raw = data[offset:offset + total]
        if entry_type == 5:
            out = []
            for n in range(count):
                numerator, denominator = struct.unpack(endian + "II", raw[8 * n:8 * n + 8])
                if denominator == 0:
                    return None
                out.append(numerator / denominator)
            return out
        return list(struct.unpack(endian + code * count, raw[:size * count]))

    while pending and len(seen) < 64:
        offset = pending.pop(0)
        if offset in seen or offset < 8 or offset + 2 > len(data):
            continue
        seen.add(offset)
        count = struct.unpack(endian + "H", data[offset:offset + 2])[0]
        if count > 4096 or offset + 2 + 12 * count + 4 > len(data):
            continue
        entries = {}
        for n in range(count):
            base = offset + 2 + 12 * n
            tag, entry_type, number = struct.unpack(endian + "HHI", data[base:base + 8])
            entries[tag] = (entry_type, number, data[base + 8:base + 12])
        subfile = values(*entries[254]) if 254 in entries else [0]
        if subfile and subfile[0] == 0:
            width = values(*entries[256]) if 256 in entries else None
            height = values(*entries[257]) if 257 in entries else None
            if width and height:
                found.add((int(width[0]), int(height[0])))
            crop = values(*entries[50719]) if 50719 in entries else None
            if crop and len(crop) == 2 and float(crop[0]).is_integer() and float(crop[1]).is_integer():
                found.add((int(crop[0]), int(crop[1])))
        if 330 in entries:
            entry_type, number, field = entries[330]
            if entry_type in (4, 13) and 1 <= number <= 16:
                if number == 1:
                    pending.append(struct.unpack(endian + "I", field)[0])
                else:
                    pointer = struct.unpack(endian + "I", field)[0]
                    if pointer + 4 * number <= len(data):
                        pending.extend(struct.unpack(endian + "I" * number, data[pointer:pointer + 4 * number]))
        pending.append(struct.unpack(endian + "I", data[offset + 2 + 12 * count:offset + 6 + 12 * count])[0])
    found.discard((0, 0))
    return found


# ---- Relink identity and merge records (batch B1-I follow-up round 2) ---------------------------------------

def identity_problems(item, intent, asset, assets, offline, relink, any_relink):
    """Problems of one relink item's `identity` record. `relink` is this command's lightroom_relinks row, if any;
    `any_relink` the asset's row whichever command wrote it.
    The rule (orchestrator decision 1): bound without asking only when name, pixel size and capture time (to the
    second, floating local) match, and the camera model where both sides have one; otherwise only with the
    user's tick, recorded as `user` (lightroom_relinks.confirmed_mismatch = 1); unticked → `notConfirmed`, skipped."""
    identity = item["identity"]
    if identity is None:
        if item["result"] != "skipped" or asset in offline:
            return ["an item without an identity record that is not a skipped non-Lightroom asset"]
        return []
    if not isinstance(identity, dict) or set(identity) != IDENTITY_KEYS:
        return [f"the identity record does not have exactly {sorted(IDENTITY_KEYS)}"]
    if any(identity[key] not in values for key, values in IDENTITY_VALUES.items()):
        return ["an identity fact or decidedBy has an unknown value"]
    catalog, found = identity["catalogCapture"], identity["fileCapture"]
    if any(value is not None and type(value) is not int for value in (catalog, found)):
        return ["a recorded capture time is not an integer or null"]
    problems = []
    if not isinstance(intent, dict):
        return ["the command's intent does not list this item"]
    own = assets.get(asset) or {}
    if catalog != own.get("capture"):
        problems.append("catalogCapture is not the asset's capture_time")
    if found != intent.get("capture"):
        problems.append("fileCapture is not the intent's found capture time")
    if identity["captureTime"] != capture_fact(catalog, found):
        problems.append("the captureTime fact disagrees with the two recorded times (equal to the second, or which is missing)")
    path, file_name = intent.get("path"), (offline.get(asset) or {}).get("fileName")
    if isinstance(path, str) and isinstance(file_name, str):
        if identity["name"] != ("match" if name_key(path.rsplit("/", 1)[-1]) == name_key(file_name) else "differs"):
            problems.append("the name fact disagrees with the intent's path and the original's file name")
    else:
        problems.append("no path in the intent or no file name of the original")
    width, height = intent.get("width"), intent.get("height")
    if not (type(width) is int and type(height) is int and width > 0 and height > 0):
        expected = "unknown"
    else:
        expected = "match" if (width, height) in ((own.get("width"), own.get("height")), (own.get("height"), own.get("width"))) else "differs"
    if identity["dimensions"] != expected:
        # A confirmed size mismatch that was relinked (by this or a later window) took the file's size, so the catalog
        # now matches the file.
        if not (identity["dimensions"] == "differs" and any_relink is not None and any_relink["confirmed"] == 1
                and any_relink["outcome"] == "relinked" and (own.get("width"), own.get("height")) == (width, height)):
            problems.append("the dimensions fact disagrees with the intent's found size and the asset's")
    if intent.get("model") is None and identity["camera"] != "notCompared":
        problems.append("a camera fact although the found file has no camera model")
    proven = identity["name"] == "match" and identity["dimensions"] == "match" and identity["captureTime"] == "match" \
        and identity["camera"] != "differs"
    decided = identity["decidedBy"]
    if (decided == "automatic") != proven:
        problems.append("decidedBy automatic is not exactly 'every fact proven'")
    if decided == "user" and intent.get("confirmed") is not True:
        problems.append("decidedBy user without the user's tick in the intent")
    if decided == "notConfirmed" and (intent.get("confirmed") is not False or item["result"] != "skipped"):
        problems.append("an unconfirmed, unproven file was ticked or bound")
    if item["result"] in ("relinked", "merged"):
        if decided not in ("automatic", "user"):
            problems.append("bound without being proven or confirmed")
        if relink is not None and relink["confirmed"] != (1 if decided == "user" else 0):
            problems.append("lightroom_relinks.confirmed_mismatch disagrees with decidedBy")
    return problems


def merge_record_problems(item, asset, variants, merged_rows, events_by_variant, variant_commands, results):
    """Problems of one relink item's `merge` record (decision 2): null unless merged; for a merge, the history steps of
    the old variants after each one's first event, whether any head was edited, and how many stacks were not kept."""
    merge = item["merge"]
    if item["result"] != "merged":
        return [] if merge is None else ["a merge record on an item that was not merged"]
    if not isinstance(merge, dict) or set(merge) != MERGE_KEYS or type(merge["historySteps"]) is not int \
            or type(merge["editsKept"]) is not bool or type(merge["stackNotKept"]) is not int:
        return [f"the merge record does not have exactly {sorted(MERGE_KEYS)} with integer/boolean values"]
    olds = [old for old, row in merged_rows.items() if row["asset"] == asset]
    steps = sum(max(0, len(events_by_variant.get(old, [])) - 1) for old in olds)
    edited = any(variants.get(old, {}).get("head") != variants.get(old, {}).get("baseline") for old in olds)
    not_kept = 0
    for old in olds:
        for command in variant_commands.get(merged_rows[old]["new"], []):
            not_kept += (results.get(command) or {}).get("stackNotKept") is True
    problems = []
    if merge["historySteps"] != steps:
        problems.append("historySteps is not the old variants' history events after their first one")
    if merge["editsKept"] != edited:
        problems.append("editsKept disagrees with whether an old head differs from its baseline")
    if merge["stackNotKept"] != not_kept:
        problems.append("stackNotKept disagrees with the relink.variant results")
    return problems


# ---- The checks -------------------------------------------------------------------------------------------

def verify_s23c(connection, report, facts, args=None, package=None):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    known_tables = tables(connection)
    if not present(connection):
        report.check("V-L18-relink-state", "schema 14 (S23c) tables exist", False, sorted(V14_TABLES), sorted(known_tables & V14_TABLES))
        return

    commands = {bytes(c): {"sequence": s, "kind": k, "intent": i, "result": r} for c, s, k, i, r in
                rows("SELECT command_id, sequence, kind, intent, result FROM commands")}
    results = {}
    for command, info in commands.items():
        if info["kind"] in RELINK_KINDS:
            try:
                results[command] = strict_json(info["result"])
            except (ValueError, UnicodeDecodeError):
                results[command] = None
    variants = {}
    for variant, asset, head, generation, label, created, copy_of, baseline in rows(
            "SELECT variant_id, asset_id, head_revision, generation, label, created_sequence, copy_of_variant, baseline_revision FROM variants"):
        variants[bytes(variant)] = {"asset": bytes(asset), "head": as_bytes(head), "generation": generation, "label": label,
                                    "created": created, "copyOf": as_bytes(copy_of), "baseline": as_bytes(baseline)}
    revisions = {}
    for revision, variant, parent, command, sequence, recipe, recipe_hash, pick, rating, color, descriptive in rows(
            "SELECT revision_id, variant_id, parent_revision, command_id, sequence, recipe, recipe_hash, pick, rating, color_label, descriptive_hash "
            "FROM revisions"):
        revisions[bytes(revision)] = {"variant": bytes(variant), "parent": as_bytes(parent), "command": bytes(command), "sequence": sequence,
                                      "recipe": bytes(recipe), "hash": bytes(recipe_hash), "meta": (pick, rating, color, as_bytes(descriptive))}
    made_revisions = {}
    for revision, info in revisions.items():
        made_revisions.setdefault(info["command"], []).append(revision)
    events_by_command = {}
    events_by_variant = {}
    for event, variant, command, sequence, before, after, action, label in rows(
            "SELECT event_id, variant_id, command_id, sequence, before_revision, after_revision, action, label FROM history_events ORDER BY sequence"):
        record = {"variant": bytes(variant), "command": bytes(command), "sequence": sequence, "before": as_bytes(before), "after": bytes(after),
                  "action": action, "label": label}
        events_by_command.setdefault(bytes(command), []).append(record)
        events_by_variant.setdefault(bytes(variant), []).append(record)
    assets = {bytes(a): {"hash": as_bytes(h), "length": n, "capture": c, "width": w, "height": ht} for a, h, n, c, w, ht in
              rows("SELECT asset_id, source_hash, byte_length, capture_time, width, height FROM assets")}
    offline = {bytes(a): {"state": s, "sequence": q, "fileName": f} for a, s, q, f in
               rows("SELECT asset_id, state, relinked_sequence, file_name FROM offline_originals")}
    relinks = {}
    for asset, command, outcome, source_hash, length, location, merged_into, confirmed in rows(
            "SELECT asset_id, command_id, outcome, source_hash, byte_length, location_id, merged_into, confirmed_mismatch FROM lightroom_relinks"):
        relinks[bytes(asset)] = {"command": bytes(command), "outcome": outcome, "hash": bytes(source_hash), "length": length,
                                 "location": as_bytes(location), "mergedInto": as_bytes(merged_into), "confirmed": confirmed}
    merged_rows = {}
    for old, new, asset, command in rows("SELECT old_variant_id, new_variant_id, asset_id, command_id FROM lightroom_merged_variants"):
        merged_rows[bytes(old)] = {"new": bytes(new), "asset": bytes(asset), "command": bytes(command)}
    new_to_old = {info["new"]: old for old, info in merged_rows.items()}
    import_map = {}
    for variant, importer, command, placement in rows("SELECT variant_id, import_id, command_id, placement FROM lightroom_import_map"):
        import_map[bytes(variant)] = {"import": bytes(importer), "command": bytes(command), "placement": placement}
    imports = {}
    option_problems = []
    for importer, raw in rows("SELECT import_id, options FROM lightroom_imports"):
        mode, keep, problem = import_options(raw)
        imports[bytes(importer)] = {"historyMode": mode, "keep": keep}
        if problem:
            option_problems.append({"import": hexid(importer), "problem": problem})
    removed = {bytes(v): bytes(o) for v, o in rows("SELECT variant_id, op_id FROM removed_variants")}
    ops = {}
    for op, command, kind, source in rows("SELECT op_id, command_id, kind, source_op FROM library_ops"):
        ops[bytes(op)] = {"command": bytes(command), "kind": kind, "source": as_bytes(source), "items": []}
    for op, index, variant, command, status in rows("SELECT op_id, item_index, variant_id, command_id, status FROM library_op_items"):
        if bytes(op) in ops:
            ops[bytes(op)]["items"].append({"variant": bytes(variant), "command": bytes(command), "status": status})
    undo_entries = {bytes(entry) for (entry,) in rows("SELECT entry_id FROM library_undo_entries")}
    sources_of_moves = {info["source"] for info in ops.values() if info["source"] is not None}
    renamed = set()
    for kind, payload in rows("SELECT kind, payload FROM library_ops WHERE kind = 'variant.rename'"):
        try:
            target = uuid_bytes(strict_json(payload).get("variant"))
        except (ValueError, UnicodeDecodeError, AttributeError):
            target = None
        if target:
            renamed.add(target)
    keywords = {}
    for variant, keyword in rows("SELECT variant_id, keyword_id FROM variant_keywords"):
        keywords.setdefault(bytes(variant), set()).add(bytes(keyword))
    history = {}
    for variant, position, name, date, settings_hash, command in rows(
            "SELECT variant_id, position, name, step_date, settings_sha256, command_id FROM lightroom_history ORDER BY variant_id, position"):
        history.setdefault(bytes(variant), []).append({"position": position, "name": name, "date": date, "hash": as_bytes(settings_hash),
                                                       "command": bytes(command)})
    settings = {}
    # Batch B1-I: the kept settings are the `historyStepSettings` rows of the one retained-interchange table ("framed"
    # here holds the stored zlib stream; Lightroom's length prefix is not stored, `decoded_length` is).
    for variant, position, framed, digest, length, command in rows(
            "SELECT owner_id, position, compressed, decoded_sha256, decoded_length, command_id FROM retained_interchange "
            "WHERE role = 'historyStepSettings' ORDER BY owner_id, position"):
        settings.setdefault(bytes(variant), []).append({"position": position, "framed": bytes(framed), "digest": bytes(digest),
                                                        "length": length, "command": bytes(command)})
    # Collection memberships (variant -> {collection: added_sequence}), collection kinds and folder stacks (decision 2).
    members_of = {}
    for collection, variant, added in rows("SELECT collection_id, variant_id, added_sequence FROM collection_members"):
        members_of.setdefault(bytes(variant), {})[bytes(collection)] = added
    collection_kinds = {bytes(c): (k, d) for c, k, d in rows("SELECT collection_id, kind, deleted_sequence FROM collections")}
    stack_of = {bytes(v): bytes(st) for v, st in rows("SELECT variant_id, stack_id FROM stack_members WHERE scope_key = x''")} \
        if "stack_members" in known_tables else {}
    snapshots_by_variant = {}
    snapshot_rows = {}
    for snapshot, variant, revision, command, name in rows("SELECT snapshot_id, variant_id, revision_id, command_id, name FROM snapshots"):
        snapshot_rows[bytes(snapshot)] = {"variant": bytes(variant), "revision": bytes(revision), "command": bytes(command), "name": name}
        snapshots_by_variant.setdefault(bytes(variant), []).append(bytes(snapshot))
    by_asset = {}
    for variant, info in variants.items():
        by_asset.setdefault(info["asset"], []).append(variant)
    # relink.variant / relink.edits / relink.snapshot commands, by the new variant their result names.
    variant_commands, edits_commands, snapshot_commands = {}, {}, {}
    for command, outcome in results.items():
        if not isinstance(outcome, dict):
            continue
        kind = commands[command]["kind"]
        if kind == "lightroom.relink.variant":
            variant_commands.setdefault(uuid_bytes(outcome.get("new")), []).append(command)
        elif kind == "lightroom.relink.edits":
            edits_commands.setdefault(uuid_bytes(outcome.get("variant")), []).append(command)
        elif kind == "lightroom.relink.snapshot":
            made = made_revisions.get(command, [])
            if len(made) == 1:
                snapshot_commands.setdefault(revisions[made[0]]["variant"], []).append(command)
    deleted_snapshots = set()
    for command, info in commands.items():
        if info["kind"] in ("snapshot.delete", "snapshot.update"):
            try:
                outcome = strict_json(info["result"])
            except (ValueError, UnicodeDecodeError):
                continue
            for key in ("snapshotID", "replacedSnapshotID"):
                if isinstance(outcome, dict) and uuid_bytes(outcome.get(key)):
                    if info["kind"] == "snapshot.delete" or key == "replacedSnapshotID":
                        deleted_snapshots.add(uuid_bytes(outcome.get(key)))

    # ---- V-L18 state machine and triggers ------------------------------------------------------------------
    state_problems = []
    triggers = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'trigger'")}
    missing_triggers = sorted(V14_TRIGGERS - triggers)
    if missing_triggers:
        state_problems.append({"problem": "v14 triggers missing", "triggers": missing_triggers})
    for asset, info in offline.items():
        aid = hexid(asset)
        relink = relinks.get(asset)
        if (info["state"] == "relinked") != (relink is not None):
            state_problems.append({"asset": aid, "problem": f"state {info['state']} but {'a' if relink else 'no'} relink row"})
            continue
        if relink is None:
            continue
        recorded = commands.get(relink["command"])
        if recorded is None or recorded["kind"] != "lightroom.relink":
            state_problems.append({"asset": aid, "problem": "the relink row's command is not a lightroom.relink command"})
        elif info["sequence"] != recorded["sequence"]:
            state_problems.append({"asset": aid, "problem": "relinked_sequence is not the relink command's sequence",
                                   "stored": info["sequence"], "command": recorded["sequence"]})
    for asset in relinks:
        if asset not in offline:
            state_problems.append({"asset": hexid(asset), "problem": "a relink row without an offline original"})
    facts["s23cRelinkStates"] = {state: sum(1 for i in offline.values() if i["state"] == state) for state in ("offline", "relinked", "missing")}
    report.check("V-L18-relink-state", "offline originals: state relinked ⇔ one lightroom_relinks row; relinked_sequence = its lightroom.relink "
                 "command's sequence; every v14 trigger exists", not state_problems, [], state_problems[:LIMIT])

    # ---- V-L6 relink and merge ------------------------------------------------------------------------------
    relink_problems = []
    merge_ops_by_command = {}
    for op, info in ops.items():
        if info["kind"] == MERGE_OP_KIND:
            merge_ops_by_command.setdefault(info["command"], []).append(op)
    merged_by_command = {}
    for asset, relink in relinks.items():
        aid = hexid(asset)
        command_sequence = commands.get(relink["command"], {}).get("sequence")
        own = assets.get(asset)
        if own is None:
            relink_problems.append({"asset": aid, "problem": "no such asset"})
            continue
        own_locations = rows("SELECT location_id, root_id, verified_hash, verified_size, verified_sequence, availability, is_primary "
                             "FROM asset_locations WHERE asset_id = ?", asset)
        if relink["outcome"] == "relinked":
            if own["hash"] != relink["hash"] or own["length"] != relink["length"] or not relink["length"] > 0:
                relink_problems.append({"asset": aid, "problem": "the relinked asset's size or hash is not the relink's"})
            primary = [r for r in own_locations if r[6] == 1]
            if len(primary) != 1 or bytes(primary[0][0]) != relink["location"]:
                relink_problems.append({"asset": aid, "problem": "the relink's location is not the asset's one primary location"})
            else:
                _, root, verified_hash, verified_size, verified_sequence, availability, _ = primary[0]
                if bytes(verified_hash) != relink["hash"] or verified_size != relink["length"] or verified_sequence != command_sequence \
                        or availability != "available":
                    relink_problems.append({"asset": aid, "problem": "the location is not available with the relink's hash, size and sequence"})
                root_row = rows("SELECT role, read_only FROM source_roots WHERE root_id = ?", root)
                if root_row != [("addSource", 1)]:
                    relink_problems.append({"asset": aid, "problem": "the location's root is not a read-only addSource root"})
            if any(m["asset"] == asset for m in merged_rows.values()):
                relink_problems.append({"asset": aid, "problem": "merged-variant rows for a relinked (not merged) original"})
            continue
        # outcome merged
        merged_by_command.setdefault(relink["command"], set())
        if own["length"] != 0 or own["hash"] is not None or own_locations:
            relink_problems.append({"asset": aid, "problem": "a merged original's asset has a size, hash or location"})
        target = assets.get(relink["mergedInto"])
        if target is None or target["hash"] != relink["hash"] or target["length"] != relink["length"]:
            relink_problems.append({"asset": aid, "problem": "the asset merged into does not have the relinked file's hash and size"})
        own_variants = set(by_asset.get(asset, []))
        if not own_variants <= set(removed):
            relink_problems.append({"asset": aid, "problem": "a variant of the merged original is not tombstoned",
                                    "live": [hexid(v) for v in sorted(own_variants - set(removed))][:5]})
        merge_ops = merge_ops_by_command.get(relink["command"], [])
        if len(merge_ops) != 1:
            relink_problems.append({"asset": aid, "problem": f"{len(merge_ops)} lightroom.relinkMerge ops for the relink command"})
            continue
        merge_op = merge_ops[0]
        tombstoned_by_merge = {v for v in own_variants if removed.get(v) == merge_op}
        recorded_old = {old for old, info in merged_rows.items() if info["asset"] == asset}
        merged_by_command[relink["command"]] |= recorded_old
        if tombstoned_by_merge != recorded_old:
            relink_problems.append({"asset": aid, "problem": "the variants the merge tombstoned are not exactly its merged-variant rows",
                                    "tombstoned": len(tombstoned_by_merge), "recorded": len(recorded_old)})
    for command, olds in merged_by_command.items():
        for op in merge_ops_by_command.get(command, []):
            info = ops[op]
            oid = hexid(op)
            items = {item["variant"] for item in info["items"]}
            if items != olds or any(item["status"] != "applied" for item in info["items"]) or len(items) != len(info["items"]):
                relink_problems.append({"op": oid, "problem": "the merge op's items are not exactly its merged variants, all applied"})
            if info["source"] is not None or op in undo_entries or op in sources_of_moves:
                relink_problems.append({"op": oid, "problem": "the merge op names a source, is on the Library undo/redo list, or was undone"})
    for command, op_list in merge_ops_by_command.items():
        if command not in merged_by_command:
            for op in op_list:
                relink_problems.append({"op": hexid(op), "problem": "a lightroom.relinkMerge op whose command merged nothing"})
    for variant, op in removed.items():
        if op in ops and ops[op]["kind"] == MERGE_OP_KIND and variant not in merged_rows:
            relink_problems.append({"variant": hexid(variant), "problem": "tombstoned by a merge op without a merged-variant row"})

    keyword_superset = 0
    for old, row in merged_rows.items():
        vid = hexid(old)
        new = row["new"]
        relink = relinks.get(row["asset"])
        old_info, new_info = variants.get(old), variants.get(new)
        if relink is None or relink["outcome"] != "merged":
            relink_problems.append({"variant": vid, "problem": "a merged-variant row whose original was not merged"})
            continue
        if old_info is None or new_info is None:
            relink_problems.append({"variant": vid, "problem": "the old or new variant does not exist"})
            continue
        if old_info["asset"] != row["asset"]:
            relink_problems.append({"variant": vid, "problem": "the old variant is not a variant of the merged original"})
        target = relink["mergedInto"]
        target_text = hexid(target)
        if new_info["asset"] != target:
            relink_problems.append({"variant": vid, "problem": "the new variant is not on the asset merged into"})
        if new_info["copyOf"] is None or new_info["copyOf"] == new or variants.get(new_info["copyOf"], {}).get("asset") != new_info["asset"]:
            relink_problems.append({"variant": vid, "problem": "the new variant's copy_of_variant is not another variant of its asset"})
        siblings = [v for v in by_asset.get(new_info["asset"], []) if v != new and variants[v]["label"] == new_info["label"]]
        if siblings or not new_info["label"]:
            relink_problems.append({"variant": vid, "problem": "the new variant's label is empty or not unique among its asset's variants"})
        creators = variant_commands.get(new, [])
        if len(creators) != 1:
            relink_problems.append({"variant": vid, "problem": f"{len(creators)} lightroom.relink.variant commands made the new variant"})
            continue
        creator = creators[0]
        if row["command"] not in (creator, relink["command"]):
            relink_problems.append({"variant": vid, "problem": "the merged-variant row's command is neither the relink nor the relink.variant command"})
        # Baseline: the parentless revision the relink.variant command made.
        roots = [r for r, info in revisions.items() if info["variant"] == new and info["parent"] is None]
        old_baseline = revisions.get(old_info["baseline"])
        if len(roots) != 1 or new_info["baseline"] != roots[0] or revisions[roots[0]]["command"] != creator or old_baseline is None:
            relink_problems.append({"variant": vid, "problem": "the new baseline is not the one parentless revision of the relink.variant command"})
            continue
        new_baseline = revisions[roots[0]]
        first = events_by_variant.get(new, [None])[0]
        if first is None or first["action"] != "variant.create" or first["before"] is not None or first["after"] != roots[0] \
                or first["command"] != creator or first["label"] != MERGED_LABEL:
            relink_problems.append({"variant": vid, "problem": f"the first history event is not variant.create “{MERGED_LABEL}” of the baseline"})
        old_doc, _ = recipe_modulo_source(old_baseline["recipe"])
        new_doc, names_target = recipe_modulo_source(new_baseline["recipe"], target_text)
        new_doc = without_added_pin(new_doc, pin_of_intent(commands.get(creator, {}).get("intent")))
        if old_doc is None or new_doc != old_doc or not names_target or hashlib.sha256(new_baseline["recipe"]).digest() != new_baseline["hash"]:
            relink_problems.append({"variant": vid, "problem": "the new baseline recipe is not the old one re-encoded with the new sourceAssetID"})
        if new_baseline["meta"] != old_baseline["meta"]:
            relink_problems.append({"variant": vid, "problem": "the new baseline's flag, rating, label or descriptive set differs from the old"})
        # Edits made before the relink.
        old_head = revisions.get(old_info["head"])
        edits = edits_commands.get(new, [])
        if old_head is None:
            relink_problems.append({"variant": vid, "problem": "the old head does not exist"})
        elif old_info["head"] != old_info["baseline"]:
            made = made_revisions.get(edits[0], []) if len(edits) == 1 else []
            if len(edits) != 1 or len(made) != 1:
                relink_problems.append({"variant": vid, "problem": "the old variant had edits but not one lightroom.relink.edits revision re-creates them"})
            else:
                edit = revisions[made[0]]
                edit_doc, edit_names = recipe_modulo_source(edit["recipe"], target_text)
                edit_doc = without_added_pin(edit_doc, pin_of_intent(commands.get(edits[0], {}).get("intent")))
                head_doc, _ = recipe_modulo_source(old_head["recipe"])
                if edit["variant"] != new or edit["parent"] != roots[0] or edit_doc != head_doc or head_doc is None or not edit_names \
                        or hashlib.sha256(edit["recipe"]).digest() != edit["hash"] or edit["meta"] != old_head["meta"]:
                    relink_problems.append({"variant": vid, "problem": "the edits revision is not the old head re-encoded, as a child of the new baseline"})
                outcome = results.get(edits[0]) or {}
                if uuid_bytes(outcome.get("old")) != old_info["head"]:
                    relink_problems.append({"variant": vid, "problem": "the edits command's result does not name the old head"})
                edit_events = events_by_command.get(edits[0], [])
                if len(edit_events) != 1 or edit_events[0]["action"] != "edit" or edit_events[0]["label"] != EDITS_LABEL \
                        or edit_events[0]["before"] != roots[0] or edit_events[0]["after"] != made[0] or edit_events[0]["variant"] != new:
                    relink_problems.append({"variant": vid, "problem": f"the edits are not one edit event “{EDITS_LABEL}” from the new baseline"})
        elif edits:
            relink_problems.append({"variant": vid, "problem": "an edits command although the old head was its baseline"})
        # Snapshots: each old snapshot once, re-encoded, as a child of the new baseline.
        expected_snapshots = []
        for snapshot in snapshots_by_variant.get(old, []):
            info = snapshot_rows[snapshot]
            doc, _ = recipe_modulo_source(revisions.get(info["revision"], {}).get("recipe", b"null"))
            expected_snapshots.append((info["name"], json.dumps(doc, sort_keys=True)))
        actual_snapshots = []
        for command in snapshot_commands.get(new, []):
            outcome = results.get(command) or {}
            revision = made_revisions[command][0]
            info = revisions[revision]
            doc, names = recipe_modulo_source(info["recipe"], target_text)
            doc = without_added_pin(doc, pin_of_intent(commands.get(command, {}).get("intent")))
            if info["parent"] != roots[0] or not names or uuid_bytes(outcome.get("revisionID")) != revision:
                relink_problems.append({"variant": vid, "problem": "a re-created snapshot's revision is not a re-encoded child of the new baseline"})
            actual_snapshots.append((outcome.get("name"), json.dumps(doc, sort_keys=True)))
            snapshot = uuid_bytes(outcome.get("snapshotID"))
            stored = snapshot_rows.get(snapshot)
            if stored is None:
                if snapshot not in deleted_snapshots:
                    relink_problems.append({"variant": vid, "problem": "a re-created snapshot row is missing (and no snapshot command removed it)"})
            elif stored["variant"] != new or stored["revision"] != revision or stored["command"] != command:
                relink_problems.append({"variant": vid, "problem": "a re-created snapshot row does not pin its command's revision on the new variant"})
        if sorted(expected_snapshots) != sorted(actual_snapshots):
            relink_problems.append({"variant": vid, "problem": "the re-created snapshots (names and re-encoded recipes) differ from the old ones",
                                    "old": len(expected_snapshots), "new": len(actual_snapshots)})
        # Keywords, Lightroom history and full settings copied.
        if not keywords.get(old, set()) <= keywords.get(new, set()):
            relink_problems.append({"variant": vid, "problem": "the new variant lacks keywords of the old one"})
        else:
            keyword_superset += 1
        # Orchestrator decision 2 (batch B1-I follow-up round 2): the manual-collection and Quick Collection
        # memberships and the folder stack of the old variant are kept.
        variant_outcome = results.get(creator) or {}
        creator_sequence = commands[creator]["sequence"]
        expected_collections = {c for c in members_of.get(old, {}) if c in collection_kinds and collection_kinds[c][0] in ("manual", "quick")
                                and (collection_kinds[c][1] is None or collection_kinds[c][1] > creator_sequence)}
        copied_collections = {c for c, added in members_of.get(new, {}).items() if added == creator_sequence}
        if variant_outcome.get("collections") != len(expected_collections) or not copied_collections <= expected_collections:
            relink_problems.append({"variant": vid, "problem": "the old variant's manual and Quick Collection memberships were not kept",
                                    "expected": len(expected_collections), "recorded": variant_outcome.get("collections"),
                                    "copied": len(copied_collections)})
        old_stack = stack_of.get(old)
        recorded_stack = uuid_bytes(variant_outcome.get("stack")) if variant_outcome.get("stack") is not None else None
        if old_stack is not None and recorded_stack is None and variant_outcome.get("stackNotKept") is not True:
            relink_problems.append({"variant": vid, "problem": "the old variant's folder stack was not kept (and is not recorded as full)"})
        if recorded_stack is not None and (recorded_stack != old_stack or variant_outcome.get("stackNotKept") is not False):
            relink_problems.append({"variant": vid, "problem": "the recorded stack is not the old variant's, or is also recorded as not kept"})
        old_steps = [(s["position"], s["name"], s["date"], s["hash"]) for s in history.get(old, [])]
        new_steps = [(s["position"], s["name"], s["date"], s["hash"]) for s in history.get(new, [])]
        if old_steps != new_steps or any(s["command"] != creator for s in history.get(new, [])):
            relink_problems.append({"variant": vid, "problem": "the Lightroom history was not copied exactly by the relink.variant command"})
        old_settings = [(s["position"], s["framed"], s["digest"], s["length"]) for s in settings.get(old, [])]
        new_settings = [(s["position"], s["framed"], s["digest"], s["length"]) for s in settings.get(new, [])]
        if old_settings != new_settings or any(s["command"] != creator for s in settings.get(new, [])):
            relink_problems.append({"variant": vid, "problem": "the full Lightroom history settings were not copied exactly by the relink.variant command"})
        # Nothing overwritten.
        relink_sequence = commands.get(relink["command"], {}).get("sequence") or 0
        if old not in import_map or new in import_map:
            relink_problems.append({"variant": vid, "problem": "the import map does not still name the old variant (only)"})
        if any(info["variant"] == old and info["sequence"] >= relink_sequence for info in revisions.values()) \
                or any(e["sequence"] >= relink_sequence for e in events_by_variant.get(old, [])):
            relink_problems.append({"variant": vid, "problem": "the old variant gained a revision or history event at or after the merge"})
    facts["s23cRelinks"] = {"relinked": sum(1 for r in relinks.values() if r["outcome"] == "relinked"),
                            "merged": sum(1 for r in relinks.values() if r["outcome"] == "merged"),
                            "confirmedMismatch": sum(1 for r in relinks.values() if r["confirmed"] == 1),
                            "mergedVariants": len(merged_rows), "keywordSupersets": keyword_superset,
                            "mergeOps": sum(len(v) for v in merge_ops_by_command.values())}
    report.check("V-L6-relink-merge", "relinked originals got the relink's size, hash and primary location; merged originals keep none, equal the "
                 "asset merged into, and are fully tombstoned by one non-undoable lightroom.relinkMerge op; each merged variant is re-created "
                 "with re-encoded recipes (baseline, edits, snapshots), its metadata, keywords and Lightroom history; nothing overwritten",
                 not relink_problems, [], relink_problems[:LIMIT])

    # ---- V-L15 full Lightroom history settings --------------------------------------------------------------
    history_problems = list(option_problems)
    settings_rows = 0
    missing_settings = 0
    history_index = {(variant, step["position"]): step for variant, steps in history.items() for step in steps}
    for variant, entries in settings.items():
        vid = hexid(variant)
        if variant in import_map:
            mode = imports.get(import_map[variant]["import"], {}).get("historyMode")
            if mode != "full":
                history_problems.append({"variant": vid, "problem": "full history settings for an import without historyMode full"})
        elif variant in new_to_old and new_to_old[variant] in import_map:
            if imports.get(import_map[new_to_old[variant]]["import"], {}).get("historyMode") != "full":
                history_problems.append({"variant": vid, "problem": "copied full history settings of an import without historyMode full"})
        else:
            history_problems.append({"variant": vid, "problem": "full history settings of a variant no Lightroom import or merge made"})
        for entry in entries:
            settings_rows += 1
            step = history_index.get((variant, entry["position"]))
            if step is None:
                history_problems.append({"variant": vid, "position": entry["position"], "problem": "no lightroom_history row"})
                continue
            if entry["command"] != step["command"]:
                history_problems.append({"variant": vid, "position": entry["position"], "problem": "command differs from the history row's"})
            try:
                decoded = inflate_exactly(entry["framed"], entry["length"])
            except (ValueError, zlib.error) as error:
                history_problems.append({"variant": vid, "position": entry["position"], "problem": f"does not decode: {error}"})
                continue
            digest = hashlib.sha256(decoded).digest()
            if len(decoded) != entry["length"] or digest != entry["digest"] or digest != step["hash"]:
                history_problems.append({"variant": vid, "position": entry["position"],
                                         "problem": "decoded length or SHA-256 differs from the row or the history row's settings_sha256"})
    for variant, steps in history.items():
        mapped = import_map.get(variant)
        if mapped and imports.get(mapped["import"], {}).get("historyMode") == "full":
            have = {entry["position"] for entry in settings.get(variant, [])}
            missing_settings += sum(1 for step in steps if step["hash"] is not None and step["position"] not in have)
    facts["s23cHistorySettings"] = {"rows": settings_rows, "variants": len(settings),
                                    "fullImportStepsWithHashButNoSettings": missing_settings,
                                    "importsByMode": {mode: sum(1 for i in imports.values() if i["historyMode"] == mode) for mode in sorted(HISTORY_MODES)}}
    report.check("V-L15-full-history", "full Lightroom history settings: each row decodes to its length and SHA-256 = its history row's "
                 "settings_sha256, has that row's command, and exists only for historyMode full imports (or their merged copies); import "
                 "options are strict JSON with known values", not history_problems, [], history_problems[:LIMIT])

    # ---- V-L16 kept Lightroom previews and Smart Previews ---------------------------------------------------
    media_problems = []
    dimension_problems = []
    unverified = []
    artifacts = {bytes(h): {"length": n, "format": f, "version": v} for h, n, f, v in
                 rows("SELECT artifact_hash, byte_length, format_id, format_version FROM artifacts")}
    masters = {}
    for variant, mapped in import_map.items():
        if mapped["placement"] == "newAsset" and variant in variants:
            masters[variants[variant]["asset"]] = (variant, mapped)

    def check_artifact(label, owner, artifact_hash, expected_format, maximum, magic_ok, width, height):
        record = artifacts.get(artifact_hash)
        if record is None or (record["format"], record["version"]) != expected_format:
            media_problems.append({label: owner, "problem": f"artifact is not a {expected_format[0]} v{expected_format[1]} row"})
            return None
        hexhash = artifact_hash.hex()
        if package is None:
            return None
        path = os.path.join(package, "artifacts", hexhash[:2], hexhash)
        if not os.path.isfile(path) or os.path.islink(path):
            media_problems.append({label: owner, "problem": "the promoted artifact file is missing"})
            return None
        size = os.path.getsize(path)
        if size != record["length"] or size > maximum or sha256_file(path) != artifact_hash:
            media_problems.append({label: owner, "problem": f"file size, SHA-256 or the {maximum >> 20} MiB limit"})
            return None
        with open(path, "rb") as handle:
            data = handle.read()
        if not magic_ok(data):
            media_problems.append({label: owner, "problem": "wrong magic bytes"})
            return None
        return data

    preview_count = 0
    for variant, artifact_hash, width, height, long_dimension, command in rows(
            "SELECT variant_id, artifact_hash, width, height, long_dimension, command_id FROM lightroom_previews"):
        preview_count += 1
        variant, command = bytes(variant), bytes(command)
        vid = hexid(variant)
        info = variants.get(variant)
        mapped = import_map.get(variant)
        if info is None or info["asset"] not in offline:
            media_problems.append({"variant": vid, "problem": "a Lightroom preview of a photo that is not an offline original"})
        if mapped is None or not imports.get(mapped["import"], {}).get("keep"):
            media_problems.append({"variant": vid, "problem": "a Lightroom preview without its import's keepLightroomMedia option"})
        elif command != mapped["command"] or commands.get(command, {}).get("kind") != "lightroom.import.photo":
            media_problems.append({"variant": vid, "problem": "not written by the photo's lightroom.import.photo command"})
        if long_dimension != max(width, height) or min(width, height) < 1:
            media_problems.append({"variant": vid, "problem": "long_dimension is not max(width, height)"})
        data = check_artifact("variant", vid, bytes(artifact_hash), PREVIEW_FORMAT, PREVIEW_MAX, lambda d: d[:3] == b"\xff\xd8\xff", width, height)
        if data is not None:
            frame = jpeg_dimensions(data)
            if frame is None:
                unverified.append(vid)
            elif (width, height) not in (frame, frame[::-1]):
                dimension_problems.append({"variant": vid, "stored": [width, height], "jpeg": list(frame)})
    smart_count = 0
    for asset, artifact_hash, width, height, file_uuid, command in rows(
            "SELECT asset_id, artifact_hash, width, height, lr_file_uuid, command_id FROM lightroom_smart_previews"):
        smart_count += 1
        asset, command = bytes(asset), bytes(command)
        aid = hexid(asset)
        if asset not in offline:
            media_problems.append({"asset": aid, "problem": "a Smart Preview of an asset that is not an offline original"})
        master = masters.get(asset)
        if master is None or not imports.get(master[1]["import"], {}).get("keep"):
            media_problems.append({"asset": aid, "problem": "a Smart Preview without its import's keepLightroomMedia option"})
        elif command != master[1]["command"] or commands.get(command, {}).get("kind") != "lightroom.import.photo":
            media_problems.append({"asset": aid, "problem": "not written by the asset master's lightroom.import.photo command"})
        if not isinstance(file_uuid, str) or not ANY_UUID.match(file_uuid):
            media_problems.append({"asset": aid, "problem": "lr_file_uuid is not a UUID"})
        data = check_artifact("asset", aid, bytes(artifact_hash), SMART_FORMAT, SMART_MAX, lambda d: d[:4] in (b"II*\x00", b"MM\x00*"), width, height)
        if data is not None:
            candidates = tiff_candidate_dimensions(data)
            if not candidates:
                unverified.append(aid)
            elif (width, height) not in candidates and (height, width) not in candidates:
                dimension_problems.append({"asset": aid, "stored": [width, height], "dng": sorted(candidates)[:4]})
    editing_sources = rows("SELECT count(*) FROM revision_artifacts ra JOIN artifacts a ON a.artifact_hash = ra.artifact_hash WHERE a.format_id = ?",
                           PREVIEW_FORMAT[0])[0][0]
    if editing_sources:
        media_problems.append({"problem": f"{editing_sources} revision artifacts are Lightroom previews (never an editing source)"})
    facts["s23cMedia"] = {"previews": preview_count, "smartPreviews": smart_count, "dimensionsUnverified": len(unverified),
                          "artifactFilesChecked": package is not None}
    report.check("V-L16-lightroom-media", "kept Lightroom previews and Smart Previews: offline originals of a keepLightroomMedia import only, "
                 "written by the photo command; artifacts of the right format with their size, SHA-256, magic and size limit; long_dimension = "
                 "max(width, height); lr_file_uuid a UUID; previews never revision artifacts", not media_problems, [], media_problems[:LIMIT])
    report.check("V-L16b-media-dimensions", "stored preview / Smart Preview dimensions equal the JPEG frame header's or the DNG primary image's "
                 "(either orientation; files without readable dimensions are counted, not failed)", not dimension_problems, [],
                 {"problems": dimension_problems[:LIMIT], "unverified": unverified[:LIMIT]})

    # ---- V-L17 relink command kinds and recorded results ----------------------------------------------------
    command_problems = []
    counts = {}
    decisions = {"automatic": 0, "user": 0, "notConfirmed": 0}
    for command, info in commands.items():
        kind = info["kind"]
        if kind.startswith("lightroom.relink") and kind not in RELINK_KINDS:
            command_problems.append({"command": hexid(command), "problem": f"unknown kind {kind}"})
            continue
        if kind not in RELINK_KINDS:
            continue
        counts[kind] = counts.get(kind, 0) + 1
        cid = hexid(command)
        outcome = results.get(command)
        try:
            strict_json(info["intent"])
        except (ValueError, UnicodeDecodeError):
            command_problems.append({"command": cid, "problem": f"{kind}: intent is not strict JSON"})
        # ADR-147 item 1: a relink.variant result may also name the OS RAW identity of a pin (V-L21 judges when).
        keys = set(outcome) - ({"osRawIdentity"} if kind == "lightroom.relink.variant" and isinstance(outcome, dict) else set()) \
            if isinstance(outcome, dict) else None
        if not isinstance(outcome, dict) or keys != RESULT_KEYS[kind] or outcome.get("sequence") != info["sequence"] \
                or type(outcome.get("sequence")) is not int:
            command_problems.append({"command": cid, "problem": f"{kind}: result is not strict JSON with exactly {sorted(RESULT_KEYS[kind])} "
                                                                "and its own sequence"})
            continue
        canonical = json.dumps(outcome, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        if canonical != bytes(info["result"]):
            command_problems.append({"command": cid, "problem": f"{kind}: result is not sorted-key compact JSON"})
        made = made_revisions.get(command, [])
        events = events_by_command.get(command, [])
        want_revisions, want_events, want_action = EXPECTED_MADE[kind]
        if len(made) != want_revisions or len(events) != want_events or any(e["action"] != want_action for e in events):
            command_problems.append({"command": cid, "problem": f"{kind} made {len(made)} revisions / {len(events)} events"})
            continue
        if kind == "lightroom.relink":
            items = outcome["items"]
            if not isinstance(items, list) or not items:
                command_problems.append({"command": cid, "problem": "items is not a non-empty list"})
                continue
            listed = {}
            relinked_roots = set()
            merged_items = 0
            try:
                intent_items = {uuid_bytes(entry.get("asset")): entry for entry in strict_json(info["intent"]).get("items") or []
                                if isinstance(entry, dict)}
            except (ValueError, UnicodeDecodeError, AttributeError):
                intent_items = {}
            for item in items:
                if not isinstance(item, dict) or set(item) != ITEM_KEYS or item.get("result") not in ("relinked", "merged", "skipped"):
                    command_problems.append({"command": cid, "problem": f"an item does not have exactly {sorted(ITEM_KEYS)}"})
                    continue
                asset = uuid_bytes(item["asset"])
                if asset is None or asset in listed:
                    command_problems.append({"command": cid, "problem": "an item's asset is not a UUID or is listed twice"})
                    continue
                listed[asset] = item
                relink = relinks.get(asset)
                ours = relink is not None and relink["command"] == command
                # Batch B1-I follow-up round 2 (decision 1): how the binding was decided, checked against the catalog,
                # the intent's found facts and the rule's own statement.
                if isinstance(item.get("identity"), dict) and item["identity"].get("decidedBy") in IDENTITY_VALUES["decidedBy"]:
                    decisions[item["identity"]["decidedBy"]] += 1
                for problem in identity_problems(item, intent_items.get(asset), asset, assets, offline, relink if ours else None, relink):
                    command_problems.append({"command": cid, "asset": item["asset"], "problem": problem})
                # Decision 2: a merge records the history steps that collapsed and the stacks not kept.
                for problem in merge_record_problems(item, asset, variants, merged_rows, events_by_variant, variant_commands, results):
                    command_problems.append({"command": cid, "asset": item["asset"], "problem": problem})
                if item["result"] == "skipped":
                    if ours or item["location"] is not None or item["mergedInto"] is not None:
                        command_problems.append({"command": cid, "asset": item["asset"], "problem": "a skipped item has a relink row or a target"})
                    continue
                if not ours or relink["outcome"] != item["result"]:
                    command_problems.append({"command": cid, "asset": item["asset"], "problem": "the item's result is not this command's relink row"})
                    continue
                if item["result"] == "relinked":
                    if uuid_bytes(item["location"]) != relink["location"] or item["mergedInto"] is not None:
                        command_problems.append({"command": cid, "asset": item["asset"], "problem": "location differs from the relink row"})
                    location_root = rows("SELECT root_id FROM asset_locations WHERE location_id = ?", relink["location"])
                    if location_root:
                        relinked_roots.add(bytes(location_root[0][0]))
                else:
                    merged_items += 1
                    if uuid_bytes(item["mergedInto"]) != relink["mergedInto"] or item["location"] is not None:
                        command_problems.append({"command": cid, "asset": item["asset"], "problem": "mergedInto differs from the relink row"})
            for asset, relink in relinks.items():
                if relink["command"] == command and asset not in listed:
                    command_problems.append({"command": cid, "asset": hexid(asset), "problem": "a relink row of this command is not in its items"})
            merge_ops = merge_ops_by_command.get(command, [])
            if (outcome["mergeOp"] is None) != (merged_items == 0) or \
                    (merged_items and (len(merge_ops) != 1 or uuid_bytes(outcome["mergeOp"]) != merge_ops[0])):
                command_problems.append({"command": cid, "problem": "mergeOp does not name this command's lightroom.relinkMerge op (or null without merges)"})
            root = uuid_bytes(outcome["root"]) if outcome["root"] is not None else None
            if outcome["root"] is not None and (root is None or not rows("SELECT 1 FROM source_roots WHERE root_id = ?", root)):
                command_problems.append({"command": cid, "problem": "root is not a source root"})
            elif relinked_roots and relinked_roots != {root}:
                command_problems.append({"command": cid, "problem": "the relinked locations are not under the recorded root"})
        elif kind == "lightroom.relink.variant":
            new, old = uuid_bytes(outcome["new"]), uuid_bytes(outcome["old"])
            if type(outcome["collections"]) is not int or outcome["collections"] < 0 or type(outcome["stackNotKept"]) is not bool \
                    or (outcome["stack"] is None) != (outcome["stackPosition"] is None) \
                    or (outcome["stack"] is not None and (uuid_bytes(outcome["stack"]) is None or type(outcome["stackPosition"]) is not int
                                                          or outcome["stackPosition"] < 1 or outcome["stackNotKept"])):
                command_problems.append({"command": cid, "problem": "collections, stack, stackPosition or stackNotKept are malformed"})
            row = merged_rows.get(old)
            if row is None or row["new"] != new:
                command_problems.append({"command": cid, "problem": "old/new are not a lightroom_merged_variants row"})
                continue
            info = variants.get(new, {})
            if uuid_bytes(outcome["asset"]) != info.get("asset") or uuid_bytes(outcome["baseline"]) != made[0] \
                    or info.get("baseline") != made[0] or revisions[made[0]]["variant"] != new:
                command_problems.append({"command": cid, "problem": "asset or baseline differ from the new variant's"})
            if not isinstance(outcome["label"], str) or not outcome["label"] or (new not in renamed and outcome["label"] != info.get("label")):
                command_problems.append({"command": cid, "problem": "label differs from the new variant's (no rename since)"})
        elif kind == "lightroom.relink.edits":
            variant = uuid_bytes(outcome["variant"])
            if uuid_bytes(outcome["revisionID"]) != made[0] or revisions[made[0]]["variant"] != variant or variant not in new_to_old \
                    or events[0]["variant"] != variant or events[0]["after"] != made[0] or uuid_bytes(outcome["old"]) not in revisions:
                command_problems.append({"command": cid, "problem": "revisionID/variant/old do not name its revision on a merged variant"})
        else:  # lightroom.relink.snapshot
            if uuid_bytes(outcome["revisionID"]) != made[0] or revisions[made[0]]["variant"] not in new_to_old \
                    or uuid_bytes(outcome["snapshotID"]) is None or not isinstance(outcome["name"], str) or not outcome["name"]:
                command_problems.append({"command": cid, "problem": "revisionID/snapshotID/name do not name its revision on a merged variant"})
    for op, info in ops.items():
        if info["kind"] == MERGE_OP_KIND and commands.get(info["command"], {}).get("kind") != "lightroom.relink":
            command_problems.append({"op": hexid(op), "problem": "a lightroom.relinkMerge op whose command is not lightroom.relink"})
    for new in new_to_old:
        if len(variant_commands.get(new, [])) != 1:
            command_problems.append({"variant": hexid(new), "problem": "a merged variant without exactly one relink.variant command"})
    facts["s23cCommands"] = counts
    facts["s23cRelinkDecisions"] = decisions  # items of lightroom.relink results, by how their binding was decided
    report.check("V-L17-relink-commands", "relink commands: known kinds; strict sorted-key results with exactly the documented keys and their "
                 "own sequence; relink 0 revisions/events with items = relink rows, mergeOp and root; relink.variant 1 revision + variant.create; "
                 "relink.edits 1 revision + edit; relink.snapshot 1 revision, no event", not command_problems, [], command_problems[:LIMIT])

    # ---- Facts: live and tombstoned variants per Lightroom import (Remove Imported Photos) ------------------
    per_import = {}
    for variant, mapped in import_map.items():
        entry = per_import.setdefault(mapped["import"], {"variants": 0, "live": 0, "tombstoned": 0, "tombstonedByMerge": 0})
        entry["variants"] += 1
        if variant in removed:
            entry["tombstoned"] += 1
            entry["tombstonedByMerge"] += ops.get(removed[variant], {}).get("kind") == MERGE_OP_KIND
        else:
            entry["live"] += 1
    facts["s23cImports"] = [dict(per_import.get(importer, {"variants": 0, "live": 0, "tombstoned": 0, "tombstonedByMerge": 0}),
                                 **{"import": hexid(importer), "historyMode": imports[importer]["historyMode"],
                                    "keepLightroomMedia": imports[importer]["keep"]}) for importer in sorted(imports)]


# ---- CLI --------------------------------------------------------------------------------------------------

class Report:
    def __init__(self):
        self.assertions = []

    def check(self, identifier, description, passed, expected=None, actual=None):
        self.assertions.append({"id": identifier, "description": description, "result": "PASS" if passed else "FAIL",
                                "expected": expected, "actual": actual})
        return passed

    @property
    def passed(self):
        return bool(self.assertions) and all(a["result"] == "PASS" for a in self.assertions)


def open_read_only(database):
    """`mode=ro` (plus `immutable=1` when no -wal content exists, so no -wal/-shm siblings appear) and query_only."""
    absolute = os.path.abspath(database)
    wal = absolute + "-wal"
    immutable = not os.path.exists(wal) or os.path.getsize(wal) == 0
    uri = "file:" + quote(absolute) + "?mode=ro" + ("&immutable=1" if immutable else "")
    connection = sqlite3.connect(uri, uri=True)
    connection.execute("PRAGMA query_only = ON")
    return connection


def main(argv=None):
    parser = argparse.ArgumentParser(description="S23c checks (V-L6, V-L15–V-L18) on one TruongRoom catalog package, read-only.")
    parser.add_argument("--package", required=True)
    parser.add_argument("--out", help="also write the JSON result to this file")
    args = parser.parse_args(argv)
    package = os.path.abspath(args.package)
    database = os.path.join(package, "catalog.sqlite")
    if not os.path.isfile(database):
        parser.error("no catalog.sqlite in the package")
    report, facts = Report(), {}
    connection = open_read_only(database)
    try:
        verify_s23c(connection, report, facts, args, package)
    finally:
        connection.close()
    result = {"schemaVersion": 1, "tool": "Tests/IndependentVerifier/catalog_lightroom_relink_checks.py", "package": os.path.basename(package),
              "facts": facts, "assertions": report.assertions, "result": "PASS" if report.passed else "FAIL"}
    text = json.dumps(result, indent=2, sort_keys=True, default=str)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as handle:
            handle.write(text + "\n")
    print(text)
    return 0 if report.passed else 1


if __name__ == "__main__":
    sys.exit(main())
