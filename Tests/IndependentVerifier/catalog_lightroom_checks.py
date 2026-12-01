"""S23b checks of the independent catalog verifier (V-L9 … V-L14; batch B1-I: V-L19; batch B1-J: V-L20). Standard library only.

Imported by verify_catalog.py for packages whose schema has migration v13 (S23b; dispatched as v12). Written
from the S23 brief (sections 5–9), ADR-050, ADR-054.2 and document 30, not from the Swift code:
everything is derived from the catalog bytes, read-only.

- V-L9 offline originals (C23-5): every `offline_originals` row in state `offline` names an asset with
  `byte_length` 0, no `source_hash` and no location; every asset with `byte_length` 0 and no hash has such
  a row; a `relinked` row's asset has a hash and a primary location.
- V-L10 import map: every row names a variant whose first revision (its baseline, parentless) was made by
  the row's `lightroom.import.photo` command, whose first history event is `import` for a new asset and
  `variant.create` for a virtual copy or a variant of an existing asset (then `copy_of_variant` is set,
  and for a virtual copy it is the master's imported variant); the outcome is a known one; `masks_pending`
  equals the report's mask counts; the report JSON is strict, with only field names and fixed phrases
  (no `/` path); the photo command's recorded result names the variant, revision and memberships that
  exist.
- V-L11 retained bytes: each `source = 'lightroomCatalog'` row of `retained_interchange` (the one retained-interchange
  table, batch B1-I; coded as `lightroom_retained`) with role `developSettings`, `metadataPacket` or `snapshotSettings`
  inflates (one zlib stream; Lightroom's 4-byte length prefix is not stored) to exactly `decoded_length` bytes with
  SHA-256 `decoded_sha256`; its owner is an imported variant (develop settings, metadata packet) or a snapshot
  (snapshot settings); its command is a Lightroom photo or snapshot command. (`historyStepSettings` rows are V-L15's.)
- V-L12 Lightroom history (ADR-050.5): per variant, positions are contiguous from 0, the variant is
  imported, the rows were written by its photo command; names are 1…1024 characters.
- V-L13 collection origins (ADR-050.1): each row names an existing collection of a known import; a smart
  collection has a rule status and a non-smart one none; a rule that is `unsupported` or `unreadable` is
  stored as the rule that matches nothing (`{"match":"any","rules":[],"v":1}`), never a broader one.
- V-L19 import defaults (batch B1-I; ADR-083, ADR-072): every Lightroom import job has the durable fact `notNeeded`
  in `import_defaults_steps`, and no apply-role `develop.importDefaults` item made a revision on a photo whose
  import-time state came from Lightroom (the import map or a variant re-created by a merge on relink).
- V-L14 imports and jobs: each import's job has kind `lightroomImport`; phase `finished` ⇔ job `completed`;
  a completed import has no staged folder; skips name known reasons; keyword-map rows name existing
  keywords; every Lightroom command kind is one of the known kinds.
- V-L20 person keywords (batch B1-J, privacy): every Lightroom person keyword a start lists (`personKeywords`) is on a
  person keyword: created as one by that import, or matched to one that is a person keyword (unless a later keyword
  definition changed it). Person and ordinary keywords are distinct types, so "Remove person info" never meets a
  person's name on an ordinary keyword.

Batch B1-I follow-up round 2 (written from the orchestrator's items 1–4, not from the Swift code):
- V-L10 also judges the stored form of each report: at most 61,440 bytes (the column's CHECK allows 65,536); in the
  fixed list order (deferred, unsupported, substituted, applied, defaultAssumed, unverifiedMapping, notes) a list may
  end with one count line "+N more" (N ≥ 1, never a field name), at most one list keeps entries and has a count line,
  every later list holds only a count line or nothing, and no list holds more than 64 entries counted with N.
- V-L13 re-import (a later import of the same catalog identity, `lr-empty` excepted): it never created a second
  collection for a Lightroom collection (`id_local`) whose earlier collection of the same kind was live at its start;
  every collection it recorded as reused is an earlier import's of that identity and `id_local`; every membership a
  photo command recorded names a collection made by an import of the photo's own identity, not a later one.
- V-L14 re-import: it never created a second keyword for a Lightroom keyword whose earlier keyword was live at its
  start; a root bound to a folder recorded before its start is bound to an earlier import's folder of the same
  identity and Lightroom root. The root plan (item 3): when the job's intent has `rootPlan`, its count and SHA-256
  equal the sorted-key JSON of the import's `lightroom_roots` rows (`[{"decision":…,"lrRootID":…}]` by `id_local`),
  and the stored options list no roots. `pathTooLong` is a known skip reason (item 4).
- The round's fixed report lines (their exact words are the constants below; each fits one 128-scalar entry), in V-L10:
  a snapshot line ("Lightroom snapshots: …") is one of the five fixed lines (no name, no count), at most once, only on
  a photo with an imported snapshot, and its Luminance line matches the report's `offline`; a Resume line is its
  photo's first note, one at most: "offline by the user's choice" only on a new asset whose offline original lies in a
  root to read originals from (`useFolder`) and whose photo command follows a Resume of its import, "its folder was not
  connected" only on such an offline original, and such an offline original always says why (one of those or "not
  found in its folder") unless its report was cut; a virtual copy says "offline with its master by the user's choice"
  exactly when its master's report has the choice (or its master's state could not be read), and the virtual-copy
  lines (kind decided from the file format, the copy lens lines) appear on virtual copies only, the lens line "its
  master's imported state could not be read" with the kind line. In V-L14: an import's notes give at most one reason
  its Lightroom previews were not used, only when it was to keep Lightroom's media, and "not enough free space to read
  Lightroom's previews (needs X)" names at least the 1 GiB margin.

S23c (schema 14): merged relinks keep no size or hash (V-L9 exempts them), re-created variants carry copied
Lightroom history (V-L12 leaves them to V-L6 in catalog_lightroom_relink_checks.py), and the relink command kinds
are known. The helpers at the end let the other check modules recognise Lightroom-imported rows (their own
invariants assume S03 import registrations): `lightroom_variants`, `lightroom_assets`,
`lightroom_snapshot_commands`, `seed_library_replay`, `created_keywords`.

V-L21 (ADR-144 F1, D4-2): the decoder pin of every revision a `lightroom.import.photo` or `lightroom.import.snapshot`
command wrote, by catalog_sidecar_checks.pin_class (one rule with V-SC11): a camera RAW revision that holds imported
settings is pinned to exactly the pin its intent names, or unpinned when the intent says `baselinePinUnresolved` (an
offline original); a snapshot of a pinned baseline keeps that pin; rendered and settings-free revisions are unpinned;
the photo command's result records `osRawIdentity` exactly when it or one of its snapshots recorded a pin. A revision
whose intent names neither was written before F1 (legacy: pinned only with a Luminance value) and is counted in
`facts.lightroomImportPinsLegacy`.
"""

import hashlib
import json
import re
import struct
import uuid
import zlib

KINDS = {"lightroom.import.start", "lightroom.import.photo", "lightroom.import.snapshot", "lightroom.import.window",
         "lightroom.import.stacks", "lightroom.import.phase", "lightroom.import.finish", "lightroom.import.cancel",
         "lightroom.import.discard", "lightroom.import.resume", "lightroom.import.interrupt", "lightroom.import.staged"}
# S23c: relink of offline originals and the re-creation of merged variants (V-L6/V-L17 in
# catalog_lightroom_relink_checks.py check them).
RELINK_KINDS = {"lightroom.relink", "lightroom.relink.variant", "lightroom.relink.edits", "lightroom.relink.snapshot"}
KINDS = KINDS | RELINK_KINDS
OUTCOMES = {"fully", "fullyWithSubstitutions", "partial", "editsBlocked", "organizationOnly"}
SKIP_REASONS = {"alreadyImported", "duplicateGlobalID", "missingGlobalID", "rootSkipped", "noFileRecord", "notAPhoto",
                "dimensionsUnknown", "masterNotImported", "unreadableRow", "pathTooLong"}
# Follow-up round 2 (item 2): the stored report's bound and the order in which its lists keep their entries.
DETAIL_LIMIT = 61_440
STORAGE_ORDER = ("deferred", "unsupported", "substituted", "applied", "defaultAssumed", "unverifiedMapping", "notes")
MORE_LINE = re.compile(r"\+([1-9][0-9]{0,8}) more\Z")
NO_CATALOG = "lr-empty"   # an empty catalog's identity names no catalog: its imports share nothing
MATCHES_NOTHING = b'{"match":"any","rules":[],"v":1}'
REPORT_KEYS = {"outcome", "applied", "substituted", "deferred", "unsupported", "defaultAssumed", "unverifiedMapping", "masksPending",
               "offline", "notes"}
TABLES = {"lightroom_imports", "lightroom_import_map", "lightroom_import_skips", "lightroom_roots", "offline_originals",
          "lightroom_history", "retained_interchange", "collection_origins", "lightroom_keyword_map"}
RETAINED_ROLES = ("developSettings", "metadataPacket", "snapshotSettings")

# ---- Fixed report lines of batch B1-I follow-up round 2 (the exact words of the orchestrator's items 1–4) ------------
# Item 2: an imported snapshot's unapplied settings, added to its photo's notes once (no snapshot name, no count).
SNAPSHOT_PREFIX = "Lightroom snapshots: "
SNAPSHOT_LOCAL_ADJUSTMENTS = "Lightroom snapshots: local adjustments are kept with their Lightroom settings, not applied yet"
SNAPSHOT_SPOTS = "Lightroom snapshots: spot removals are kept with their Lightroom settings, not applied yet"
SNAPSHOT_LUMINANCE_UNKNOWN = ("Lightroom snapshots: Luminance noise reduction is not applied (this photo's decoder could not be determined at "
                              "import)")
SNAPSHOT_LUMINANCE_WHEN_ONLINE = "Lightroom snapshots: Luminance noise reduction is decided when the original is online (kept, not applied)"
SNAPSHOT_OTHER_DEFERRED = "Lightroom snapshots: some settings are not applied yet (deferred); kept with their Lightroom settings"
SNAPSHOT_LINES = (SNAPSHOT_LOCAL_ADJUSTMENTS, SNAPSHOT_SPOTS, SNAPSHOT_LUMINANCE_UNKNOWN, SNAPSHOT_LUMINANCE_WHEN_ONLINE, SNAPSHOT_OTHER_DEFERRED)
# Item 1: Resume with a folder to read originals from that is not connected. The first two only after the user's choice
# ("Continue and import the remaining N photos as offline"); each is the first of its photo's notes.
RESUME_OFFLINE_BY_CHOICE = "its folder was not connected at Resume: imported as offline by the user's choice (relink it later)"
RESUME_COPY_OFFLINE_BY_CHOICE = "its master's folder was not connected at Resume: offline with its master by the user's choice"
RESUME_NOT_CONNECTED = "its folder was not connected: imported as offline"
RESUME_LINES = (RESUME_OFFLINE_BY_CHOICE, RESUME_COPY_OFFLINE_BY_CHOICE, RESUME_NOT_CONNECTED)
ORIGINAL_NOT_FOUND = "the original was not found in its folder; imported as offline"
# ADR-115 area review GJ M-1: a master of a connected folder to use whose Lightroom path is not a safe relative path.
UNSAFE_PATH = "its path in the Lightroom catalog is not a safe relative path: imported as offline"
# Item 3: a virtual copy whose master's imported state could not be read, and the lens lines only a virtual copy has.
COPY_KIND_FROM_FILE_FORMAT = "its master's imported state could not be read; RAW or rendered was decided from Lightroom's file format"
LENS_COPY_ASSIGNED = ("lens profile requested by Lightroom: its master's matched profile was assigned (this copy's switch and amounts "
                      "kept)")
LENS_COPY_SWITCH_OFF = ("lens profile requested by Lightroom: none assigned, its master had the switch off at import (the switch and amounts "
                        "are stored)")
LENS_COPY_MASTER_UNREADABLE = ("lens profile requested by Lightroom: none assigned, its master's imported state could not be read (switch and "
                               "amounts stored)")
COPY_ONLY_LINES = (COPY_KIND_FROM_FILE_FORMAT, LENS_COPY_ASSIGNED, LENS_COPY_SWITCH_OFF, LENS_COPY_MASTER_UNREADABLE, RESUME_COPY_OFFLINE_BY_CHOICE)
# Item 4 (an import's own notes): why the Lightroom previews were not used; at most one reason per import.
PREVIEWS_ABSENT = "the catalog has no Lightroom previews next to it"
PREVIEWS_BUSY = "Lightroom previews were not read: Lightroom may be running"
PREVIEWS_UNREADABLE = "Lightroom previews could not be read"
# "(needs X)": X is the previews database's size plus the catalog copy's 1 GiB margin, in the app's file-size units, so
# at least 1.07 GB. A decimal comma is accepted (the formatter follows the user's locale).
PREVIEWS_NO_SPACE = re.compile(r"not enough free space to read Lightroom's previews \(needs ([0-9]+(?:[.,][0-9]+)?)[  ](bytes|KB|MB|GB|TB|PB)\)\Z")
REPORT_ENTRY_SCALARS = 128   # one report entry; every fixed line above fits (so it is never stored cut)


def previews_no_space_problem(note):
    """None when `note` is a well-formed "not enough free space" line (its size at least the 1 GiB margin), else why not."""
    match = PREVIEWS_NO_SPACE.match(note)
    if match is None:
        return "not the fixed words with a size"
    value, unit = float(match.group(1).replace(",", ".")), match.group(2)
    if unit in ("bytes", "KB", "MB") or (unit == "GB" and value < 1.07):
        return f"needs {match.group(1)} {unit}, less than the 1 GiB margin alone"
    return None


def previews_lines(notes):
    """The previews reasons among an import's notes (the fixed lines and the "not enough free space" form)."""
    return [note for note in notes if isinstance(note, str) and (note in (PREVIEWS_ABSENT, PREVIEWS_BUSY, PREVIEWS_UNREADABLE)
                                                                 or note.startswith("not enough free space to read Lightroom's previews"))]


def fixed_line_problems(parsed, placement, has_snapshots, offline_under_folder, resumed_before, master_notes):
    """What breaks the round-2 report-line rules in one photo's stored report (catalog facts only).

    `placement`: the import map's; `has_snapshots`: the variant has an imported snapshot; `offline_under_folder`: its
    asset has an offline original whose Lightroom root the user chose to read originals from (`useFolder`);
    `resumed_before`: a Resume command of its import precedes its photo command; `master_notes`: a virtual copy's
    master's stored notes (else None). A list cut to its bound ("+N more") may have left a line out: what a line's
    absence would show is then not judged."""
    problems = []
    notes = parsed.get("notes") if isinstance(parsed.get("notes"), list) else []
    kept = [note for note in notes if isinstance(note, str) and not is_more_line(note)]
    cut = report_was_cut(parsed)
    for line in SNAPSHOT_LINES + RESUME_LINES + COPY_ONLY_LINES + (ORIGINAL_NOT_FOUND, UNSAFE_PATH):
        if kept.count(line) > 1:
            problems.append(f"the line \"{line[:40]}…\" appears {kept.count(line)} times")
    # Item 2: fixed snapshot lines (never a name or a count), only with an imported snapshot, Luminance by the report's offline.
    for note in kept:
        if note.startswith(SNAPSHOT_PREFIX) and note not in SNAPSHOT_LINES:
            problems.append("a \"Lightroom snapshots:\" line that is not one of the fixed lines")
    if any(note in SNAPSHOT_LINES for note in kept) and not has_snapshots:
        problems.append("a snapshot line on a photo without an imported snapshot")
    offline = parsed.get("offline") is True
    if SNAPSHOT_LUMINANCE_UNKNOWN in kept and offline or SNAPSHOT_LUMINANCE_WHEN_ONLINE in kept and not offline:
        problems.append("the snapshots' Luminance line does not match the photo's offline state")
    # Item 1: the Resume lines; each is its photo's first note.
    resume = [line for line in RESUME_LINES if line in kept]
    if len(resume) > 1:
        problems.append("more than one Resume line")
    if resume and kept[0] != resume[0]:
        problems.append("a Resume line is not the first note")
    if RESUME_OFFLINE_BY_CHOICE in kept and not (placement == "newAsset" and offline_under_folder and resumed_before):
        problems.append("\"offline by the user's choice\" without an offline original of a folder to use, imported after a Resume")
    if RESUME_NOT_CONNECTED in kept and not (placement == "newAsset" and offline_under_folder):
        problems.append("\"its folder was not connected\" without an offline original of a folder to use")
    if placement == "newAsset" and offline_under_folder and not cut and not ({RESUME_OFFLINE_BY_CHOICE, RESUME_NOT_CONNECTED, ORIGINAL_NOT_FOUND, UNSAFE_PATH}
                                                                             & set(kept)):
        problems.append("an original of a folder to use is offline and its report does not say why")
    master_by_choice = RESUME_OFFLINE_BY_CHOICE in (master_notes or [])
    if RESUME_COPY_OFFLINE_BY_CHOICE in kept and not (placement == "virtualCopy" and master_by_choice):
        problems.append("\"offline with its master by the user's choice\" on a photo whose master does not say so")
    if placement == "virtualCopy" and master_by_choice and not cut and RESUME_COPY_OFFLINE_BY_CHOICE not in kept \
            and COPY_KIND_FROM_FILE_FORMAT not in kept:
        problems.append("a virtual copy of a master offline by the user's choice does not say so")
    # Item 3: a virtual copy's lines.
    if placement != "virtualCopy" and any(line in kept for line in COPY_ONLY_LINES):
        problems.append("a virtual copy's line on a photo that is not a virtual copy")
    if LENS_COPY_MASTER_UNREADABLE in kept and COPY_KIND_FROM_FILE_FORMAT not in kept and not cut:
        problems.append("the lens line says the master's state could not be read, the copy's kind line does not")
    return problems


def hexid(value):
    return str(uuid.UUID(bytes=bytes(value))) if isinstance(value, (bytes, bytearray)) and len(value) == 16 else repr(value)


def strict_json(data):
    def pairs(items):
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate key")
        return dict(items)

    return json.loads(bytes(data).decode("utf-8"), object_pairs_hook=pairs)


def tables(connection):
    return {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}


def present(connection):
    return TABLES <= tables(connection)


# ---- Helpers for the other check modules ---------------------------------------------------------

def merged_new_variants(connection):
    """S23c: variant IDs (bytes) a merge on relink re-created on an existing asset (empty before v14)."""
    if "lightroom_merged_variants" not in tables(connection):
        return set()
    return {bytes(v) for (v,) in connection.execute("SELECT new_variant_id FROM lightroom_merged_variants")}


def merged_relinked_assets(connection):
    """S23c: offline-original assets whose relink merged them into an existing asset (they keep no size, hash
    or location; V-L6 checks them)."""
    if "lightroom_relinks" not in tables(connection):
        return set()
    return {bytes(a) for (a,) in connection.execute("SELECT asset_id FROM lightroom_relinks WHERE outcome = 'merged'")}


def lightroom_variants(connection):
    """Variant IDs (bytes) a Lightroom import created, or an empty set before v13. S23c: also the variants a
    merge on relink re-created (their baseline carries Lightroom's settings; V-L6 checks them)."""
    if not present(connection):
        return set()
    return {bytes(v) for (v,) in connection.execute("SELECT variant_id FROM lightroom_import_map")} | merged_new_variants(connection)


def lightroom_assets(connection):
    """Asset IDs whose master was created by a Lightroom import (placement newAsset)."""
    if not present(connection):
        return set()
    return {bytes(a) for (a,) in connection.execute(
        "SELECT v.asset_id FROM lightroom_import_map m JOIN variants v ON v.variant_id = m.variant_id WHERE m.placement = 'newAsset'")}


def lightroom_snapshot_commands(connection):
    if not present(connection):
        return set()
    return {bytes(c) for (c,) in connection.execute("SELECT command_id FROM commands WHERE kind = 'lightroom.import.snapshot'")}


def lightroom_stacks(connection):
    """Stack IDs written by `lightroom.import.stacks` commands (from their recorded results)."""
    found = set()
    if not present(connection):
        return found
    for (result,) in connection.execute("SELECT result FROM commands WHERE kind = 'lightroom.import.stacks'"):
        try:
            for entry in strict_json(result).get("stacks") or []:
                found.add(uuid.UUID(entry["stack"]).bytes)
        except (ValueError, KeyError, TypeError, UnicodeDecodeError):
            continue
    return found


def seed_library_replay(connection):
    """The collections and memberships the Lightroom import commands recorded, in sequence order, as
    the S19b replay's starting point: ({collection: definition}, {collection: set(variants)})."""
    definitions, members = {}, {}
    if not present(connection):
        return definitions, members
    for kind, result in connection.execute(
            "SELECT kind, result FROM commands WHERE kind IN ('lightroom.import.start', 'lightroom.import.photo') ORDER BY sequence"):
        try:
            outcome = strict_json(result)
        except (ValueError, UnicodeDecodeError):
            continue
        if kind == "lightroom.import.start":
            for entry in outcome.get("collections") or []:
                try:
                    collection = uuid.UUID(entry["collection"]).bytes
                except (KeyError, ValueError, TypeError):
                    continue
                definitions[collection] = {"kind": entry.get("kind"), "name": entry.get("name"), "parent": entry.get("parent"), "live": True,
                                           "rule": entry.get("rule")}
        else:
            try:
                variant = uuid.UUID(outcome["variant"]).bytes
            except (KeyError, ValueError, TypeError):
                continue
            for member in outcome.get("memberships") or []:
                try:
                    members.setdefault(uuid.UUID(member["collection"]).bytes, set()).add(variant)
                except (KeyError, ValueError, TypeError):
                    continue
    return definitions, members


def created_keywords(connection):
    """[(sequence, keyword id text, state)] of the keywords Lightroom imports created, with the state
    tuple S19c's replay (V83) uses: (parent, name, synonyms, include, parents, synonyms flag, person, deleted)."""
    events = []
    if not present(connection):
        return events
    for sequence, result in connection.execute("SELECT sequence, result FROM commands WHERE kind = 'lightroom.import.start'"):
        try:
            outcome = strict_json(result)
        except (ValueError, UnicodeDecodeError):
            continue
        states = []
        for entry in outcome.get("keywords") or []:
            try:
                states.append((entry["keyword"], (entry.get("parent"), entry["name"], tuple(entry.get("synonyms") or ()),
                                                  bool(entry["includeOnExport"]), bool(entry["exportParents"]), bool(entry["exportSynonyms"]),
                                                  bool(entry["isPerson"]), False)))
            except (KeyError, TypeError):
                continue
        events.append((sequence, states))
    return events


def is_more_line(entry):
    return isinstance(entry, str) and MORE_LINE.match(entry) is not None


def report_cut_problem(parsed):
    """None when the stored report's lists follow the cut rule (follow-up round 2, item 2), else the problem."""
    cut = False
    for key in STORAGE_ORDER:
        entries = parsed.get(key) or []
        if not isinstance(entries, list):
            return f"{key} is not a list"
        lines = [index for index, entry in enumerate(entries) if is_more_line(entry)]
        if lines and lines != [len(entries) - 1]:
            return f"a count line of {key} is not its last entry"
        kept = len(entries) - len(lines)
        left_out = int(MORE_LINE.match(entries[-1]).group(1)) if lines else 0
        if kept + left_out > 64:
            return f"{key} counts more than 64 entries"
        if cut and kept:
            return f"{key} keeps entries after an earlier list was cut"
        if lines:
            cut = True
    return None


def report_was_cut(parsed):
    return any(is_more_line(entry) for key in STORAGE_ORDER for entry in (parsed.get(key) or []) if isinstance(parsed.get(key), list))


def inflate_exactly(compressed, declared):
    """The bytes of one zlib stream that must hold exactly `declared` bytes (bounded: never more is produced)."""
    if len(compressed) < 8 or declared < 1 or declared > (8 << 20):
        raise ValueError("length out of bounds")
    inflater = zlib.decompressobj()
    out = inflater.decompress(compressed, declared + 1)
    if len(out) != declared or not inflater.eof or inflater.unused_data:
        raise ValueError("length")
    return out


def unframe(blob):
    if len(blob) < 10:
        raise ValueError("short")
    declared = struct.unpack(">I", blob[:4])[0]
    if declared < 1 or declared > (8 << 20):
        raise ValueError("declared length")
    inflater = zlib.decompressobj()
    out = inflater.decompress(blob[4:], declared + 1)
    if len(out) != declared or not inflater.eof or inflater.unused_data:
        raise ValueError("length")
    return out


# ---- The checks ------------------------------------------------------------------------------------

def verify_s23b(connection, report, facts, args):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    if not present(connection):
        report.check("V-L9-schema", "schema 13 (S23b) Lightroom import tables exist", False, sorted(TABLES), sorted(tables(connection) & TABLES))
        return
    commands = {bytes(c): (seq, kind, result) for c, seq, kind, result in rows("SELECT command_id, sequence, kind, result FROM commands")}

    # V-L9 offline originals.
    offline_problems = []
    offline_assets = set()
    merged_assets = merged_relinked_assets(connection)  # S23c: a merged original keeps no hash or location (V-L6)
    for asset, state, sequence in rows("SELECT asset_id, state, relinked_sequence FROM offline_originals"):
        asset = bytes(asset)
        info = rows("SELECT byte_length, source_hash FROM assets WHERE asset_id = ?", asset)
        locations = rows("SELECT count(*) FROM asset_locations WHERE asset_id = ?", asset)[0][0]
        if not info:
            offline_problems.append({"asset": hexid(asset), "problem": "no such asset"})
            continue
        size, digest = info[0]
        if state == "offline":
            offline_assets.add(asset)
            if size != 0 or digest is not None or locations:
                offline_problems.append({"asset": hexid(asset), "problem": "an offline original's asset has a size, hash or location"})
        elif state == "relinked" and asset not in merged_assets and (digest is None or not locations or sequence is None):  # S23c: merged exempt
            offline_problems.append({"asset": hexid(asset), "problem": "a relinked original without hash, location or sequence"})
    for (asset,) in rows("SELECT asset_id FROM assets WHERE byte_length = 0 AND source_hash IS NULL"):
        if bytes(asset) not in offline_assets and bytes(asset) not in merged_assets:  # S23c: merged relinks keep 0/NULL
            offline_problems.append({"asset": hexid(asset), "problem": "an asset without size and hash has no offline original row"})
    facts["s23bOffline"] = len(offline_assets)
    report.check("V-L9-offline-originals", "offline originals: asset without size, hash or location ⇔ an offline row; relinked rows complete",
                 not offline_problems, [], offline_problems[:20])

    # V-L10 import map.
    map_problems = []
    mapped = {}
    cut_reports = 0
    # Follow-up round 2: what the fixed report lines are judged against (second pass, once every master is read).
    reports = {}
    resumes = {}
    for sequence, intent in rows("SELECT sequence, intent FROM commands WHERE kind = 'lightroom.import.resume'"):
        try:
            named = strict_json(intent).get("importID")
        except (ValueError, UnicodeDecodeError, AttributeError):
            continue
        if isinstance(named, str):
            resumes.setdefault(named.replace("-", "").lower(), []).append(sequence)
    # A snapshot the user deleted later keeps its revision: the variants with a revision of a Lightroom snapshot command.
    with_snapshots = {bytes(v) for (v,) in rows("SELECT DISTINCT r.variant_id FROM revisions r JOIN commands c ON c.command_id = r.command_id "
                                                "WHERE c.kind = 'lightroom.import.snapshot'")}
    folder_offline = {bytes(a) for (a,) in rows("SELECT o.asset_id FROM offline_originals o JOIN lightroom_roots r ON r.lr_root_id = o.lr_root_id "
                                                "WHERE r.decision = 'useFolder'")}
    for identity, global_id, importer, variant, command, lr, placement, outcome, masks, detail in rows(
            "SELECT lr_catalog_identity, lr_image_global_id, import_id, variant_id, command_id, lr_id_local, placement, outcome, masks_pending, detail "
            "FROM lightroom_import_map"):
        variant, command = bytes(variant), bytes(command)
        mapped[variant] = (global_id, identity, placement)
        vid = hexid(variant)
        recorded = commands.get(command)
        if recorded is None or recorded[1] != "lightroom.import.photo":
            map_problems.append({"variant": vid, "problem": "not made by a lightroom.import.photo command"})
            continue
        if outcome not in OUTCOMES:
            map_problems.append({"variant": vid, "problem": f"unknown outcome {outcome}"})
        try:
            parsed = strict_json(detail)
            result = strict_json(recorded[2])
        except (ValueError, UnicodeDecodeError) as error:
            map_problems.append({"variant": vid, "problem": f"report or result not strict JSON: {error}"})
            continue
        if not REPORT_KEYS <= set(parsed) or parsed.get("outcome") != outcome:
            map_problems.append({"variant": vid, "problem": "report keys or outcome differ"})
        reports[variant] = (parsed, placement, recorded[0], bytes(importer))
        # Follow-up round 2 (item 2): the stored form is bounded, whole entries in one order, then "+N more".
        if len(bytes(detail)) > DETAIL_LIMIT:
            map_problems.append({"variant": vid, "problem": f"the stored report is {len(bytes(detail))} bytes, over {DETAIL_LIMIT}"})
        cut_problem = report_cut_problem(parsed)
        if cut_problem:
            map_problems.append({"variant": vid, "problem": "the stored report's cut: " + cut_problem})
        elif report_was_cut(parsed):
            cut_reports += 1
        if sum(max(0, n) for n in (parsed.get("masksPending") or {}).values()) != masks:
            map_problems.append({"variant": vid, "problem": "masks_pending differs from the report"})
        if any("/" in str(item) for key in ("applied", "substituted", "deferred", "unsupported", "notes") for item in parsed.get(key) or []
               if str(item).startswith("/")):
            map_problems.append({"variant": vid, "problem": "the report carries a path"})
        variant_row = rows("SELECT asset_id, label, copy_of_variant, baseline_revision FROM variants WHERE variant_id = ?", variant)
        if not variant_row:
            map_problems.append({"variant": vid, "problem": "no such variant"})
            continue
        _, label, copy_of, baseline = variant_row[0]
        first = rows("SELECT action, before_revision, after_revision, command_id FROM history_events WHERE variant_id = ? ORDER BY sequence LIMIT 1", variant)
        root = rows("SELECT revision_id FROM revisions WHERE variant_id = ? AND parent_revision IS NULL AND command_id = ?", variant, command)
        expected_action = "import" if placement == "newAsset" else "variant.create"
        if not first or first[0][0] != expected_action or first[0][1] is not None or bytes(first[0][3]) != command:
            map_problems.append({"variant": vid, "problem": f"first history event is not the photo command's {expected_action}"})
        if len(root) != 1 or baseline is None or bytes(baseline) != bytes(root[0][0]):
            map_problems.append({"variant": vid, "problem": "baseline is not the photo command's parentless revision"})
        if (placement == "newAsset") != (copy_of is None) or (placement == "newAsset" and label != ""):
            map_problems.append({"variant": vid, "problem": "placement and copy_of_variant/label disagree"})
        if result.get("variant") != vid or result.get("placement") != placement or result.get("label") != label \
                or result.get("sequence") != recorded[0]:
            map_problems.append({"variant": vid, "problem": "the photo command's recorded result differs"})
        stored_members = {(hexid(c), p) for c, p in rows("SELECT collection_id, position FROM collection_members WHERE variant_id = ?", variant)}
        recorded_members = {(m.get("collection"), m.get("position")) for m in result.get("memberships") or []}
        if not recorded_members <= stored_members | set():
            # A membership removed later by a Library op is fine; one that never existed is not.
            removed = rows("SELECT count(*) FROM library_op_items i JOIN library_ops o ON o.op_id = i.op_id WHERE i.variant_id = ? "
                           "AND o.kind IN ('collection.remove', 'collection.clear')", variant)[0][0]
            if not removed:
                map_problems.append({"variant": vid, "problem": "recorded memberships are not stored"})
    lined = 0
    for variant, (parsed, placement, sequence, importer) in reports.items():
        found = rows("SELECT asset_id, copy_of_variant FROM variants WHERE variant_id = ?", variant)
        if not found or not isinstance(parsed, dict):
            continue
        asset, copy_of = bytes(found[0][0]), found[0][1]
        master = reports.get(bytes(copy_of)) if copy_of is not None else None
        master_notes = master[0].get("notes") if master is not None and isinstance(master[0], dict) else None
        line_problems = fixed_line_problems(
            parsed, placement, variant in with_snapshots, asset in folder_offline,
            any(earlier < sequence for earlier in resumes.get(importer.hex(), [])), master_notes if isinstance(master_notes, list) else None)
        lined += 1 if any(isinstance(note, str) and (note in SNAPSHOT_LINES + RESUME_LINES + COPY_ONLY_LINES)
                          for note in parsed.get("notes") or []) else 0
        for problem in line_problems:
            map_problems.append({"variant": hexid(variant), "problem": "report lines: " + problem})
    for variant, (global_id, identity, placement) in mapped.items():
        if placement != "virtualCopy":
            continue
        copy_of = rows("SELECT copy_of_variant FROM variants WHERE variant_id = ?", variant)
        if not copy_of or copy_of[0][0] is None or bytes(copy_of[0][0]) not in mapped:
            map_problems.append({"variant": hexid(variant), "problem": "a Lightroom virtual copy's source is not an imported variant"})
    facts["s23bMapped"] = {"variants": len(mapped), "byPlacement": {p: sum(1 for v in mapped.values() if v[2] == p)
                                                                 for p in ("newAsset", "existingAsset", "virtualCopy")},
                           "reportsCut": cut_reports, "reportsWithRound2Lines": lined}
    report.check("V-L10-import-map", "every imported photo: made by its lightroom.import.photo command (baseline revision, first event, "
                 "placement, recorded result and memberships), known outcome, masks_pending = report, report without paths, "
                 "its stored form within 61,440 bytes and cut only as whole entries then \"+N more\"; the round-2 fixed lines "
                 "(snapshots, Resume choice, virtual copy) only where their cause is and at most once",
                 not map_problems, [], map_problems[:20])

    # V-L11 retained bytes.
    retained_problems = []
    snapshots = {bytes(s) for (s,) in rows("SELECT snapshot_id FROM snapshots")}
    # S23c: should a merge on relink copy an old variant's retained texts onto the re-created variant (the
    # contract does not say), only a byte-identical copy of the old row, by a lightroom.relink.variant command, is accepted.
    merged_old = {bytes(n): bytes(o) for o, n in rows("SELECT old_variant_id, new_variant_id FROM lightroom_merged_variants")} \
        if "lightroom_merged_variants" in tables(connection) else {}
    for owner, role, compressed, digest, length, command in rows(
            "SELECT owner_id, role, compressed, decoded_sha256, decoded_length, command_id FROM retained_interchange "
            "WHERE source = 'lightroomCatalog' AND role IN (?, ?, ?)", *RETAINED_ROLES):
        oid = hexid(owner)
        try:
            decoded = inflate_exactly(bytes(compressed), length)
        except (ValueError, zlib.error) as error:
            retained_problems.append({"owner": oid, "role": role, "problem": f"does not decode: {error}"})
            continue
        if len(decoded) != length or hashlib.sha256(decoded).digest() != bytes(digest):
            retained_problems.append({"owner": oid, "role": role, "problem": "length or SHA-256 differs"})
        owner_ok = bytes(owner) in snapshots if role == "snapshotSettings" else bytes(owner) in mapped
        kind = commands.get(bytes(command), (None, None))[1]
        if role != "snapshotSettings" and bytes(owner) in merged_old and kind == "lightroom.relink.variant":  # S23c
            original = rows("SELECT compressed FROM retained_interchange WHERE owner_id = ? AND role = ? AND position = 0",
                            merged_old[bytes(owner)], role)
            if original and bytes(original[0][0]) == bytes(compressed):
                continue
        if not owner_ok or kind not in ("lightroom.import.photo", "lightroom.import.snapshot"):
            retained_problems.append({"owner": oid, "role": role, "problem": "owner or command is not a Lightroom import's"})
    facts["s23bRetainedRows"] = rows("SELECT count(*) FROM retained_interchange WHERE source = 'lightroomCatalog' AND role IN (?, ?, ?)",
                                     *RETAINED_ROLES)[0][0]
    report.check("V-L11-retained", "retained Lightroom texts decode to their recorded length and SHA-256; owners and commands are the import's",
                 not retained_problems, [], retained_problems[:20])

    # V-L12 history rows.
    history_problems = []
    by_variant = {}
    merged_new = merged_new_variants(connection)  # S23c: copied history on re-created variants (V-L6 compares them)
    for variant, position, name, command in rows("SELECT variant_id, position, name, command_id FROM lightroom_history ORDER BY variant_id, position"):
        by_variant.setdefault(bytes(variant), []).append((position, name, bytes(command)))
    for variant, steps in by_variant.items():
        vid = hexid(variant)
        if [s[0] for s in steps] != list(range(len(steps))):
            history_problems.append({"variant": vid, "problem": "positions are not contiguous from 0"})
        if variant in merged_new:  # S23c
            continue
        if variant not in mapped:
            history_problems.append({"variant": vid, "problem": "history of a photo that is not imported"})
            continue
        photo_command = rows("SELECT command_id FROM lightroom_import_map WHERE variant_id = ?", variant)[0][0]
        if any(s[2] != bytes(photo_command) for s in steps) or any(not 1 <= len(s[1]) <= 1024 for s in steps):
            history_problems.append({"variant": vid, "problem": "rows not written by the photo command, or a bad name"})
    facts["s23bHistoryRows"] = sum(len(s) for s in by_variant.values())
    report.check("V-L12-lightroom-history", "Lightroom history rows: contiguous positions per imported variant, written by its photo command",
                 not history_problems, [], history_problems[:20])

    # V-L13 collection origins.
    origin_problems = []
    imports = {bytes(i) for (i,) in rows("SELECT import_id FROM lightroom_imports")}
    for collection, importer, status, rule in rows(
            "SELECT o.collection_id, o.import_id, o.rule_status, c.rule FROM collection_origins o LEFT JOIN collections c ON c.collection_id = o.collection_id"):
        cid = hexid(collection)
        kind = rows("SELECT kind FROM collections WHERE collection_id = ?", collection)
        if not kind or bytes(importer) not in imports:
            origin_problems.append({"collection": cid, "problem": "no such collection or import"})
            continue
        if (kind[0][0] == "smart") != (status is not None):
            origin_problems.append({"collection": cid, "problem": "rule status on a non-smart collection, or none on a smart one"})
        if status in ("unsupported", "unreadable") and bytes(rule or b"") != MATCHES_NOTHING:
            origin_problems.append({"collection": cid, "problem": "an inexpressible Lightroom rule is not stored as the rule that matches nothing"})
    # Follow-up round 2 (item 1): a re-import of the same catalog continues the earlier imports' collection tree.
    import_facts = {bytes(i): (identity, created, bytes(start)) for i, identity, created, start in rows(
        "SELECT import_id, lr_catalog_identity, created_sequence, start_command_id FROM lightroom_imports")}
    by_lr = {}
    origin_of = {}
    for collection, importer, lr, kind, deleted in rows(
            "SELECT o.collection_id, o.import_id, o.lr_id_local, c.kind, c.deleted_sequence FROM collection_origins o "
            "JOIN collections c ON c.collection_id = o.collection_id"):
        if bytes(importer) not in import_facts:
            continue
        identity, created, _ = import_facts[bytes(importer)]
        origin_of[bytes(collection)] = (identity, created, lr, bytes(importer))
        by_lr.setdefault((identity, lr), []).append((created, kind, deleted, bytes(collection)))
    reused_count = 0
    for (identity, lr), entries in by_lr.items():
        if identity == NO_CATALOG:
            continue
        for later_created, later_kind, _, later in entries:
            for earlier_created, earlier_kind, earlier_deleted, earlier in entries:
                if earlier_created < later_created and earlier_kind == later_kind and (earlier_deleted is None or earlier_deleted > later_created):
                    origin_problems.append({"collection": hexid(later), "problem": "a re-import created a second collection for a Lightroom "
                                            "collection whose earlier one was live", "earlier": hexid(earlier)})
    for importer, (identity, created, start) in import_facts.items():
        recorded = commands.get(start)
        if recorded is None or recorded[1] != "lightroom.import.start":
            continue
        try:
            reused = (strict_json(recorded[2]).get("reused") or {}).get("collections") or []
        except (ValueError, UnicodeDecodeError, AttributeError):
            reused = []
        for entry in reused:
            reused_count += 1
            try:
                collection = uuid.UUID(entry["collection"]).bytes
            except (KeyError, ValueError, TypeError):
                origin_problems.append({"import": hexid(importer), "problem": "a reused collection entry is malformed"})
                continue
            origin = origin_of.get(collection)
            if origin is None or origin[0] != identity or identity == NO_CATALOG or origin[1] >= created or origin[2] != entry.get("lr"):
                origin_problems.append({"import": hexid(importer), "collection": hexid(collection),
                                        "problem": "a reused collection is not an earlier import's of this catalog and Lightroom collection"})
    for variant, (global_id, identity, placement) in mapped.items():
        importer = rows("SELECT m.import_id, c.result FROM lightroom_import_map m JOIN commands c ON c.command_id = m.command_id "
                        "WHERE m.variant_id = ?", variant)
        if not importer:
            continue
        own_import, result = bytes(importer[0][0]), importer[0][1]
        try:
            members = strict_json(result).get("memberships") or []
        except (ValueError, UnicodeDecodeError):
            continue
        own_created = import_facts.get(own_import, (None, 0, None))[1]
        for member in members:
            try:
                collection = uuid.UUID(member["collection"]).bytes
            except (KeyError, ValueError, TypeError):
                continue
            origin = origin_of.get(collection)
            if origin is None:
                continue  # not an imported collection: V-L10 and the library checks judge it
            if origin[0] != identity or origin[1] > own_created or (identity == NO_CATALOG and origin[3] != own_import):
                origin_problems.append({"variant": hexid(variant), "collection": hexid(collection),
                                        "problem": "a photo joined a collection another catalog's (or a later) import made"})
    facts["s23bReusedCollections"] = reused_count
    report.check("V-L13-collection-origins", "collection origins name live data; smart ⇔ rule status; an inexpressible rule matches nothing; "
                 "a re-import of the same catalog reuses its live collections and its photos join only that catalog's",
                 not origin_problems, [], origin_problems[:20])

    # V-L14 imports, jobs, skips, keyword map, command kinds.
    import_problems = []
    has_discard = "discarded" in {name for _, name, *_ in connection.execute("PRAGMA table_info(lightroom_imports)")}
    discard_commands = sum(1 for (_, kind, _) in commands.values() if kind == "lightroom.import.discard")
    discarded_count = 0
    for importer, job, phase, staged, discarded in rows(
            f"SELECT import_id, job_id, phase, staged_folder, {'discarded' if has_discard else '0'} FROM lightroom_imports"):
        job_row = rows("SELECT kind, state FROM jobs WHERE job_id = ?", job)
        iid = hexid(importer)
        if not job_row or job_row[0][0] != "lightroomImport":
            import_problems.append({"import": iid, "problem": "its job is not a lightroomImport job"})
            continue
        if (phase == "finished") != (job_row[0][1] == "completed") or (job_row[0][1] == "completed" and staged is not None):
            import_problems.append({"import": iid, "problem": "phase, job state and staged folder disagree"})
        # Batch B1-I (Discard): a discarded import is an unfinished one that ended as cancelled and names no staged copy.
        if discarded:
            discarded_count += 1
            if job_row[0][1] != "cancelled" or phase == "finished" or staged is not None:
                import_problems.append({"import": iid, "problem": "a discarded import is not cancelled, is finished, or still names a staged copy"})
    if discarded_count != discard_commands:
        import_problems.append({"problem": f"{discarded_count} discarded imports but {discard_commands} lightroom.import.discard commands"})
    facts["s23bDiscardedImports"] = discarded_count
    for (reason,) in rows("SELECT DISTINCT reason FROM lightroom_import_skips"):
        if reason not in SKIP_REASONS:
            import_problems.append({"problem": f"unknown skip reason {reason}"})
    missing = rows("SELECT count(*) FROM lightroom_keyword_map m WHERE NOT EXISTS(SELECT 1 FROM keywords k WHERE k.keyword_id = m.keyword_id)")[0][0]
    if missing:
        import_problems.append({"problem": f"{missing} keyword-map rows name no keyword"})
    # Follow-up round 2 (item 1): a re-import never creates a second keyword for a Lightroom keyword whose earlier one was
    # live at its start, and binds a root to an earlier folder only when an earlier import of the catalog bound that root to it.
    imports_by_id = {bytes(i): (identity, created) for i, identity, created in rows(
        "SELECT import_id, lr_catalog_identity, created_sequence FROM lightroom_imports")}
    keyword_rows = {}
    for importer, lr, keyword, created_flag, deleted in rows(
            "SELECT m.import_id, m.lr_id_local, m.keyword_id, m.created, k.deleted_sequence FROM lightroom_keyword_map m "
            "LEFT JOIN keywords k ON k.keyword_id = m.keyword_id"):
        identity, created = imports_by_id.get(bytes(importer), (None, 0))
        keyword_rows.setdefault((identity, lr), []).append((created, created_flag, deleted, bytes(keyword), bytes(importer)))
    for (identity, lr), entries in keyword_rows.items():
        if identity in (None, NO_CATALOG):
            continue
        for later_created, flag, _, keyword, importer in entries:
            if flag != 1:
                continue
            if any(earlier_created < later_created and (earlier_deleted is None or earlier_deleted > later_created)
                   for earlier_created, _, earlier_deleted, _, _ in entries):
                import_problems.append({"import": hexid(importer), "keyword": hexid(keyword),
                                        "problem": "a re-import created a second keyword for a Lightroom keyword whose earlier one was live"})
    root_rows = rows("SELECT r.import_id, r.lr_id_local, r.mapped_root_id, s.created_sequence FROM lightroom_roots r "
                     "LEFT JOIN source_roots s ON s.root_id = r.mapped_root_id WHERE r.mapped_root_id IS NOT NULL")
    bound = {}
    for importer, lr, root, _ in root_rows:
        identity, created = imports_by_id.get(bytes(importer), (None, 0))
        bound.setdefault((identity, lr, bytes(root)), []).append(created)
    reused_roots = 0
    for importer, lr, root, root_created in root_rows:
        identity, created = imports_by_id.get(bytes(importer), (None, 0))
        if root_created is None or root_created >= created:
            continue
        reused_roots += 1
        if identity == NO_CATALOG or not any(other < created for other in bound.get((identity, lr, bytes(root)), [])):
            import_problems.append({"import": hexid(importer), "root": lr,
                                    "problem": "a Lightroom root is bound to a folder no earlier import of this catalog bound it to"})
    facts["s23bReusedRoots"] = reused_roots
    # Follow-up round 2 (item 3): the root plan is in rows; the intent holds its seal, the options no list.
    sealed = 0
    for importer, job_intent, options in rows("SELECT l.import_id, j.intent, l.options FROM lightroom_imports l JOIN jobs j ON j.job_id = l.job_id"):
        try:
            intent = strict_json(job_intent)
        except (ValueError, UnicodeDecodeError):
            continue
        seal = intent.get("rootPlan") if isinstance(intent, dict) else None
        if seal is None:
            continue
        sealed += 1
        plan = [{"decision": decision, "lrRootID": lr} for lr, decision in rows(
            "SELECT lr_id_local, decision FROM lightroom_roots WHERE import_id = ? ORDER BY lr_id_local", importer)]
        canonical_plan = json.dumps(plan, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        if not isinstance(seal, dict) or seal.get("count") != len(plan) or seal.get("sha256") != hashlib.sha256(canonical_plan).hexdigest():
            import_problems.append({"import": hexid(importer), "problem": "the intent's root-plan seal differs from the import's lightroom_roots rows"})
        try:
            if "roots" in strict_json(options):
                import_problems.append({"import": hexid(importer), "problem": "a sealed import's options still list the roots"})
        except (ValueError, UnicodeDecodeError, TypeError):
            pass
    facts["s23bSealedRootPlans"] = sealed
    # Follow-up round 2 (item 4): an import's notes give at most one reason its Lightroom previews were not used, only
    # when it was to keep Lightroom's media; "not enough free space" says what it needs (at least the 1 GiB margin).
    no_space = 0
    for importer, options, notes in rows("SELECT import_id, options, notes FROM lightroom_imports"):
        try:
            listed, chosen = strict_json(notes), strict_json(options)
        except (ValueError, UnicodeDecodeError):
            continue
        if not isinstance(listed, list):
            continue
        reasons = previews_lines(listed)
        if len(reasons) > 1:
            import_problems.append({"import": hexid(importer), "problem": f"{len(reasons)} reasons the Lightroom previews were not used"})
        if reasons and not (isinstance(chosen, dict) and chosen.get("keepLightroomMedia") is True):
            import_problems.append({"import": hexid(importer), "problem": "a previews reason on an import that was not to keep Lightroom's media"})
        for reason in reasons:
            if reason.startswith("not enough free space"):
                no_space += 1
                problem = previews_no_space_problem(reason)
                if problem:
                    import_problems.append({"import": hexid(importer), "problem": "the previews free-space note: " + problem})
    facts["s23bPreviewsNoSpace"] = no_space
    unknown = sorted({kind for (_, kind, _) in commands.values() if kind.startswith("lightroom.") and kind not in KINDS})
    if unknown:
        import_problems.append({"problem": "unknown Lightroom command kinds", "kinds": unknown})
    facts["s23bImports"] = [{"import": hexid(i), "phase": p} for i, p in rows("SELECT import_id, phase FROM lightroom_imports")]
    report.check("V-L14-imports", "imports have lightroomImport jobs; finished ⇔ completed (no staged copy left); a discarded import is "
                 "cancelled, unfinished, names no staged copy and has its one discard command; known skip reasons; "
                 "keyword-map rows name keywords; Lightroom command kinds are known; a re-import reuses the catalog's live keywords and "
                 "its earlier folders only; a sealed root plan equals the roots' rows", not import_problems, [], import_problems[:20])

    # V-L19 (batch B1-I; ADR-083, ADR-072): Lightroom's develop state never gets the import defaults on top.
    # - Every Lightroom import job carries the durable fact `notNeeded` (written in its first transaction), whatever
    #   its state: finished, cancelled, interrupted or running (schema 11's `import_defaults_steps`).
    # - No apply-role `develop.importDefaults` batch made a revision on a variant whose import-time state came from a
    #   Lightroom import (the import map, or a variant a merge on relink re-created for one): such an item may only be
    #   `skipped` or `unchanged` (before = after), so Reset still returns to the Lightroom import state.
    defaults_problems = []
    known = tables(connection)
    if "import_defaults_steps" in known:
        facts_by_job = {bytes(job): (parts, state) for job, parts, state in rows("SELECT job_id, parts, state FROM import_defaults_steps")}
        for importer, job in rows("SELECT import_id, job_id FROM lightroom_imports"):
            fact = facts_by_job.get(bytes(job))
            if fact is None:
                defaults_problems.append({"import": hexid(importer), "problem": "a Lightroom import job without its notNeeded import-defaults fact"})
            elif fact[1] != "notNeeded":
                defaults_problems.append({"import": hexid(importer), "problem": f"the import-defaults fact of a Lightroom import job is {fact[1]}"})
    lightroom_state = set(mapped) | merged_new_variants(connection)
    touched = 0
    if {"batches", "batch_items"} <= known:
        for batch, variant, status, before, after in rows(
                "SELECT i.batch_id, i.variant_id, i.status, i.before_revision, i.after_revision FROM batch_items i "
                "JOIN batches b ON b.batch_id = i.batch_id WHERE b.kind = 'develop.importDefaults' AND b.role = 'apply'"):
            if bytes(variant) not in lightroom_state:
                continue
            touched += 1
            if status not in ("skipped", "unchanged") or bytes(before) != bytes(after):
                defaults_problems.append({"batch": hexid(batch), "variant": hexid(variant),
                                          "problem": f"an import-defaults item ({status}) changed a photo whose develop state is Lightroom's"})
    facts["s23bImportDefaultsItemsOnLightroomState"] = touched
    report.check("V-L19-no-import-defaults", "a Lightroom import job's import-defaults fact is notNeeded, and no import-defaults step changed "
                 "a photo whose import-time state came from Lightroom", not defaults_problems, [], defaults_problems[:20])

    # V-L20 (batch B1-J, privacy): a Lightroom person keyword never lands on an ordinary keyword, where Remove person info
    # would write its name. A start lists the Lightroom person keywords it matched or created by name (`personKeywords`,
    # absent in results recorded before B1-J: nothing to judge). Each listed `id_local`:
    # - has this import's keyword-map row and is not one the start placed through an earlier import's map (`reused`);
    # - a keyword the import created for it (map `created` 1) is recorded in the start's result as a person keyword;
    # - a keyword it was matched to is a person keyword now, unless a keyword definition (definition_ops) changed that
    #   keyword after the start (the user's own later edit, which the catalog keeps).
    # The independent comparison with the Lightroom catalog's own `keywordType` is the import oracle's (V-L3-keywords).
    person_problems = []
    listed_count = 0
    known_tables = tables(connection)
    later = {}
    if "definition_ops" in known_tables:
        for subject, sequence in rows("SELECT d.subject_id, c.sequence FROM definition_ops d JOIN commands c ON c.command_id = d.command_id"):
            later.setdefault(bytes(subject), []).append(sequence)
    person_now = {bytes(keyword): flag for keyword, flag in rows("SELECT keyword_id, is_person FROM keywords")}
    for importer, start_sequence, start_result in rows(
            "SELECT l.import_id, c.sequence, c.result FROM lightroom_imports l JOIN commands c ON c.command_id = l.start_command_id"):
        iid = hexid(importer)
        try:
            parsed = strict_json(start_result)
        except (ValueError, UnicodeDecodeError, TypeError):
            continue
        listed = parsed.get("personKeywords") if isinstance(parsed, dict) else None
        if listed is None:
            continue
        if not isinstance(listed, list) or not listed or any(type(lr) is not int for lr in listed) or listed != sorted(set(listed)):
            person_problems.append({"import": iid, "problem": "personKeywords is not a non-empty ascending list of distinct id_locals"})
            continue
        created = {}
        for entry in parsed.get("keywords") or []:
            if isinstance(entry, dict) and isinstance(entry.get("keyword"), str):
                created[entry["keyword"]] = entry
        reused = set((parsed.get("reused") or {}).get("keywords") or [])
        mapping = {lr: (bytes(keyword), flag) for lr, keyword, flag in rows(
            "SELECT lr_id_local, keyword_id, created FROM lightroom_keyword_map WHERE import_id = ?", importer)}
        for lr in listed:
            listed_count += 1
            if lr in reused:
                person_problems.append({"import": iid, "lr": lr, "problem": "a listed person keyword was placed through an earlier import's map"})
            entry = mapping.get(lr)
            if entry is None:
                person_problems.append({"import": iid, "lr": lr, "problem": "a listed person keyword has no keyword-map row"})
                continue
            keyword, flag = entry
            if flag == 1:
                record = created.get(hexid(keyword))
                if record is None or record.get("isPerson") is not True:
                    person_problems.append({"import": iid, "lr": lr, "keyword": hexid(keyword),
                                            "problem": "a Lightroom person keyword was created as a keyword that is not a person keyword"})
            elif person_now.get(keyword) != 1 and not any(sequence > start_sequence for sequence in later.get(keyword, [])):
                person_problems.append({"import": iid, "lr": lr, "keyword": hexid(keyword),
                                        "problem": "a Lightroom person keyword was matched to a keyword that is not a person keyword"})
    facts["s23bPersonKeywords"] = listed_count
    report.check("V-L20-person-keywords", "a Lightroom person keyword a start matched or created by name is on a person keyword "
                 "(created as one, or matched to one that is a person keyword unless a later keyword definition changed it)",
                 not person_problems, [], person_problems[:20])


def verify_lightroom_pins(connection, report, facts):
    """V-L21 (ADR-144 F1): see the module docstring."""
    import catalog_history_checks as history
    import catalog_sidecar_checks as sidecars
    if not present(connection):
        return
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    commands = {bytes(c): (kind, intent, result) for c, kind, intent, result in rows(
        "SELECT command_id, kind, intent, result FROM commands WHERE kind IN ('lightroom.import.photo', 'lightroom.import.snapshot')")}
    revisions = {bytes(r): (bytes(v), p and bytes(p), bytes(c), recipe, bytes(a)) for r, v, p, c, recipe, a in rows(
        "SELECT r.revision_id, r.variant_id, r.parent_revision, r.command_id, r.recipe, v.asset_id FROM revisions r "
        "JOIN variants v ON v.variant_id = r.variant_id")}

    def recipe_pin(recipe):
        try:
            config = json.loads(bytes(recipe).decode("utf-8")).get("providerConfig") or {}
        except (ValueError, UnicodeDecodeError, AttributeError):
            return None
        return (config.get("providerID"), config.get("decoderVersion")) if config.get("decoderSelection") == "pinned" else None

    problems, counts, pinned_photos = [], {}, set()
    photo_of = {}
    luminance_default = history.NOISE_FIELDS["luminance"][2]
    for revision, (variant, parent, command, recipe, asset) in revisions.items():
        if command not in commands:
            continue
        kind, intent_bytes, _ = commands[command]
        where = {"revision": hexid(revision), "kind": kind}
        try:
            content = history.parse_recipe(bytes(recipe), hexid(asset))
        except Exception:  # noqa: BLE001 - V33 reports recipes that do not parse
            continue
        try:
            intent = json.loads(bytes(intent_bytes).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            problems.append(dict(where, problem="the command's intent is not JSON"))
            continue
        luminance = history.detail_values(content, "noiseReduction")["luminance"] != luminance_default
        parent_pin = None
        photo_command = command
        if kind == "lightroom.import.snapshot":
            parent_row = revisions.get(parent)
            parent_pin = recipe_pin(parent_row[3]) if parent_row else None
            photo_command = parent_row[2] if parent_row else None
        problem, cls = sidecars.pin_class(recipe, content, intent, True, luminance, parent_pin=parent_pin)
        if not problem and kind == "lightroom.import.snapshot" and parent_pin is not None and cls != "legacy" and not content["pinned"]:
            # A pre-F1 parent (pinned for Luminance, no recorded pin) is legacy: V146 judges its children as before.
            try:
                parent_intent = json.loads(bytes(commands[photo_command][1]).decode("utf-8")) if photo_command in commands else {}
            except (ValueError, UnicodeDecodeError):
                parent_intent = {}
            if isinstance(parent_intent, dict) and parent_intent.get("baselinePin") is not None:
                problem = "a snapshot of a pinned baseline drops its parent's pin"
        if problem:
            problems.append(dict(where, problem=problem))
        counts[cls or "problem"] = counts.get(cls or "problem", 0) + 1
        photo_of.setdefault(photo_command, False)
        if cls == "pinned":
            pinned_photos.add(photo_command)
    for photo_command in photo_of:
        entry = commands.get(photo_command)
        if entry is None or entry[0] != "lightroom.import.photo":
            continue
        try:
            result = json.loads(bytes(entry[2]).decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            continue
        identity = result.get("osRawIdentity") if isinstance(result, dict) else None
        if photo_command in pinned_photos and (not isinstance(identity, str) or not identity):
            problems.append({"command": hexid(photo_command), "problem": "a pin recorded at import without the OS RAW identity in the photo's result"})
        elif photo_command not in pinned_photos and isinstance(result, dict) and "osRawIdentity" in result:
            problems.append({"command": hexid(photo_command), "problem": "the OS RAW identity recorded for a photo with no recorded pin"})
    # ADR-147 item 1 (relink merges, schema 14): a baseline unresolved at import is re-created pinned to the found file's
    # decoder (the relink.variant intent names it, its result the OS RAW identity) or says it is still unresolved; its
    # re-created children (edits, snapshots) keep that pin and name it; no other re-created revision records a pin.
    relink_kinds = ("lightroom.relink.variant", "lightroom.relink.edits", "lightroom.relink.snapshot")
    relink_commands = {bytes(c): (kind, intent, result) for c, kind, intent, result in rows(
        "SELECT command_id, kind, intent, result FROM commands WHERE kind IN (?, ?, ?)", *relink_kinds)}
    if relink_commands:
        baselines = {bytes(v): b and bytes(b) for v, b in rows("SELECT variant_id, baseline_revision FROM variants")}
        pinned_variants, variant_results = set(), {}

        def unresolved_at_import(revision):
            row = revisions.get(revision)
            entry = commands.get(row[2]) if row else None
            if not entry:
                return False
            try:
                return json.loads(bytes(entry[1]).decode("utf-8")).get("baselinePinUnresolved") is True
            except (ValueError, UnicodeDecodeError, AttributeError):
                return False

        for revision, (variant, parent, command, recipe, asset) in revisions.items():
            entry = relink_commands.get(command)
            if entry is None:
                continue
            kind, intent_bytes, result_bytes = entry
            where = {"revision": hexid(revision), "kind": kind}
            try:
                intent = json.loads(bytes(intent_bytes).decode("utf-8"))
                result = json.loads(bytes(result_bytes).decode("utf-8"))
            except (ValueError, UnicodeDecodeError):
                problems.append(dict(where, problem="the relink command's intent or result is not JSON"))
                continue
            marker = intent.get("baselinePin")
            pin = (marker.get("providerID"), marker.get("decoderVersion")) if isinstance(marker, dict) else None
            unresolved = intent.get("baselinePinUnresolved")
            stored = recipe_pin(recipe)
            if kind == "lightroom.relink.variant":
                variant_results[variant] = result
                try:
                    old_variant = uuid.UUID(intent.get("old")).bytes
                except (TypeError, ValueError, AttributeError):
                    old_variant = None
                old_unresolved = unresolved_at_import(baselines.get(old_variant))
                if pin is not None:
                    if not old_unresolved or stored != pin:
                        problems.append(dict(where, problem="a relink pin on a baseline that was not unresolved at import, or not the recipe's pin"))
                    pinned_variants.add(variant)
                elif unresolved is True:
                    if not old_unresolved or stored is not None:
                        problems.append(dict(where, problem="a relink says unresolved for a baseline that was not, or is pinned"))
                elif unresolved is not None:
                    problems.append(dict(where, problem="baselinePinUnresolved is not true"))
                elif old_unresolved:
                    problems.append(dict(where, problem="a baseline unresolved at import was re-created without its pin or the unresolved marker"))
            elif pin is not None:
                parent_pin = recipe_pin(revisions[parent][3]) if parent in revisions else None
                if stored != pin or parent_pin != pin:
                    problems.append(dict(where, problem="a re-created child names a pin that is not its recipe's and its re-created baseline's"))
                pinned_variants.add(variant)
        for variant, result in variant_results.items():
            identity = result.get("osRawIdentity") if isinstance(result, dict) else None
            if variant in pinned_variants and (not isinstance(identity, str) or not identity):
                problems.append({"variant": hexid(variant), "problem": "a relink pin without the OS RAW identity in the relink.variant result"})
            elif variant not in pinned_variants and isinstance(result, dict) and "osRawIdentity" in result:
                problems.append({"variant": hexid(variant), "problem": "the OS RAW identity in a relink.variant result without a relink pin"})
        counts["relinkPinned"] = len(pinned_variants)
    facts["lightroomImportPins"] = counts
    facts["lightroomImportPinsLegacy"] = counts.get("legacy", 0)
    report.check("V-L21-lightroom-import-pins", "a Lightroom-imported revision holding settings on a camera RAW is pinned at import to exactly "
                 "the pin its intent names (a snapshot of a pinned baseline keeps it), unpinned only when the intent says unresolved; "
                 "the OS RAW identity is in the photo's result exactly with a pin; pre-F1 rows follow their own rule",
                 not problems, [], {"problems": problems[:20], "counts": counts})
