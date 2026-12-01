"""S19d checks of the independent catalog verifier (V88–V91, the catalog part). Standard library only.

Imported by verify_catalog.py for packages at schema 11 or later (S19d). Written from the S19 brief
(sections 2.5, 5.1, 5.3–5.6, 6.4) and documents 15 (WF-18/19/20) and 30, not from the Swift code:
everything is derived from the catalog bytes, read-only; nothing trusts an app status. The checks
that need the files on disk (hashes of sidecars, second copies and files copied alongside; the
folder-sync set equality; rename re-rendering) are in verify_import_options.py.

- V88 sidecars: kinds rendered/xmp/thm; owner asset and root exist; a sidecar is never also an asset
  location (key or path); its folder and stem equal its owner's primary location's (NFC + case
  fold); one `import.attachSidecar` command records it, and one `imported` item with
  `attachedSidecar`, the owner's asset and the same hash names it.
- V89 second copies: state domain; verified ⇔ hash; failed ⇒ an error code; the item and its job
  exist, the job's frozen intent names this output root and the "Imported on …" folder, the path is
  that folder plus the item's destination path (or a " (n)" candidate); a verified copy's hash is the
  item's source hash; reservation keys are the NFC + case-folded path (ASCII paths compared).
- V89b import steps: every `import.applyMetadata` and every `develop.applyPreset` naming an import
  job is one step of an item that job imported, labeled "Import: …", based on the variant's baseline
  (the preset) or its head after the preset (the metadata step), and its job froze that option.
- V90 files copied alongside: `unsupported` + `copiedAlongside` only in Copy jobs that chose it, with
  the destination and the source hash recorded, a non-photo class, and no asset at that path.
- V91 Synchronize Folder (catalog part): a sync job is an Add of an existing root restricted to its
  folder; items marked `exportedByTruongRoom` hash to a succeeded export output (D8); every
  `folder.syncMark` mark names a file of its item's photo, is never on the Library undo list and
  made no revision.
"""

import json
import os
import unicodedata
import uuid

V11_ID_COLUMNS = {
    "asset_sidecars": ["sidecar_id", "asset_id", "root_id", "command_id"],
    "import_second_copies": ["job_id", "output_root_id"],
}
V11_HASH_COLUMNS = {"asset_sidecars": ["location_key", "verified_hash"], "import_second_copies": ["verified_hash"]}
SIDECAR_KINDS = {"rendered", "xmp", "thm"}
COPY_STATES = {"pending", "verified", "failed", "cancelled"}
AVAILABILITY = {"available", "offline", "missing", "changed"}


def hexid(value):
    return str(uuid.UUID(bytes=bytes(value))) if value is not None and len(bytes(value)) == 16 else repr(value)


def strict_json(data):
    def pairs(items):
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate key")
        return dict(items)
    text = bytes(data).decode("utf-8") if isinstance(data, (bytes, bytearray, memoryview)) else data
    return json.loads(text, object_pairs_hook=pairs)


def key(path):
    """NFC + case fold, as the app's destination key (ASCII paths compare exactly with Foundation's folding)."""
    return unicodedata.normalize("NFC", path).casefold()


def pair_key(path):
    folder, name = os.path.split(path)
    stem, ext = os.path.splitext(name)
    if not stem or not ext:
        return None
    return key(folder) + "/" + key(stem)


def candidates(path, limit=999):
    """The app's collision candidates of `path`: itself, then `name (2).ext`, … (S03's policy)."""
    folder, name = os.path.split(path)
    stem, ext = os.path.splitext(name)
    yield path
    for n in range(2, limit + 1):
        suffixed = f"{stem} ({n}){ext}"
        yield f"{folder}/{suffixed}" if folder else suffixed


def verify_s19d(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    item_columns = {row[1] for row in rows("PRAGMA table_info(import_items)")}
    if not {"asset_sidecars", "import_second_copies"} <= tables or not {"pair_key", "phase", "options_note"} <= item_columns:
        report.check("V88-sidecars", "schema 11 (S19d) tables and columns exist", False, ["asset_sidecars", "import_second_copies"],
                     {"tables": sorted(tables & {"asset_sidecars", "import_second_copies"}), "columns": sorted(item_columns)})
        return
    commands = {bytes(c): (seq, kind, bytes(intent), bytes(result)) for c, seq, kind, intent, result in
                rows("SELECT command_id, sequence, kind, intent, result FROM commands")}
    jobs = {}
    for job, kind, intent in rows("SELECT job_id, kind, intent FROM jobs"):
        try:
            jobs[bytes(job)] = (kind, strict_json(bytes(intent)))
        except (ValueError, UnicodeDecodeError):
            jobs[bytes(job)] = (kind, {})
    primary = {}
    location_keys = set()
    location_paths = set()
    for asset, root, path, location_key, is_primary in rows("SELECT asset_id, root_id, relative_path, location_key, is_primary FROM asset_locations"):
        location_keys.add(bytes(location_key))
        location_paths.add((bytes(root), key(path)))
        if is_primary:
            primary[bytes(asset)] = (bytes(root), path)
    items = {}
    for job, ordinal, path, file_class, state, asset, source_hash, destination_root, destination, detail, phase, pair, note in rows(
            "SELECT job_id, ordinal, relative_path, file_class, state, asset_id, source_hash, destination_root_id, destination_relpath, "
            "outcome_detail, phase, pair_key, options_note FROM import_items"):
        items[(bytes(job), ordinal)] = {
            "path": path, "class": file_class, "state": state, "asset": bytes(asset) if asset else None,
            "hash": bytes(source_hash) if source_hash else None, "destinationRoot": bytes(destination_root) if destination_root else None,
            "destination": destination, "detail": detail, "phase": phase, "pair": pair, "note": note,
        }

    # ---- V88 sidecars -----------------------------------------------------------------------
    problems = []
    sidecars = rows("SELECT sidecar_id, asset_id, kind, root_id, relative_path, location_key, verified_hash, availability, command_id FROM asset_sidecars")
    attached_items = {}
    for (job, ordinal), item in items.items():
        if item["detail"] == "attachedSidecar":
            if item["state"] != "imported" or item["asset"] is None:
                problems.append({"item": [hexid(job), ordinal], "problem": "attachedSidecar item is not imported with an asset"})
            attached_items.setdefault((item["asset"], item["hash"]), []).append((job, ordinal))
    seen_keys = set()
    for sidecar, asset, kind, root, path, location_key, verified_hash, availability, command in sidecars:
        sid = hexid(sidecar)
        asset, root, location_key, verified_hash, command = bytes(asset), bytes(root), bytes(location_key), bytes(verified_hash), bytes(command)
        if kind not in SIDECAR_KINDS or availability not in AVAILABILITY:
            problems.append({"sidecar": sid, "problem": f"kind {kind!r} or availability {availability!r}"})
        if location_key in location_keys or location_key in seen_keys:
            problems.append({"sidecar": sid, "problem": "its location key is also an asset location's or another sidecar's"})
        seen_keys.add(location_key)
        if (root, key(path)) in location_paths:
            problems.append({"sidecar": sid, "problem": "its path is also an asset location"})
        owner = primary.get(asset)
        if owner is None:
            problems.append({"sidecar": sid, "problem": "its asset has no primary location"})
        elif owner[0] != root or pair_key(owner[1]) != pair_key(path):
            problems.append({"sidecar": sid, "problem": "folder and stem differ from the owner's primary location"})
        recorded = commands.get(command)
        if recorded is None or recorded[1] != "import.attachSidecar":
            problems.append({"sidecar": sid, "problem": "not recorded by an import.attachSidecar command"})
        else:
            try:
                result = strict_json(recorded[3])
                if result.get("sidecarID") != sid or result.get("assetID") != hexid(asset):
                    problems.append({"sidecar": sid, "problem": "the command's result names another sidecar or asset"})
            except (ValueError, UnicodeDecodeError):
                problems.append({"sidecar": sid, "problem": "command result is not strict JSON"})
        if not attached_items.get((asset, verified_hash)):
            problems.append({"sidecar": sid, "problem": "no attachedSidecar item of its asset with its hash"})
    attach_commands = sum(1 for (_, kind, _, _) in commands.values() if kind == "import.attachSidecar")
    attached_count = sum(len(v) for v in attached_items.values())
    if attach_commands != len(sidecars) or attached_count != len(sidecars):
        problems.append({"problem": "counts differ", "commands": attach_commands, "sidecars": len(sidecars), "items": attached_count})
    facts["s19dSidecars"] = {"rows": len(sidecars), "byKind": {k: sum(1 for s in sidecars if s[2] == k) for k in sorted(SIDECAR_KINDS)}}
    report.check("V88-sidecars", "sidecars: known kinds, never an asset location, the owner's folder and stem, one attach command and one "
                 "attachedSidecar item each", not problems, [], problems[:20])

    # ---- V89 second copies --------------------------------------------------------------------
    problems = []
    copies = rows("SELECT job_id, ordinal, output_root_id, relative_path, path_key, state, verified_hash, error_code FROM import_second_copies")
    counts = {}
    for job, ordinal, output_root, path, path_key, state, verified_hash, error in copies:
        tag = [hexid(job), ordinal]
        counts[state] = counts.get(state, 0) + 1
        if state not in COPY_STATES or (state == "verified") != (verified_hash is not None) or (state == "failed" and not error):
            problems.append({"copy": tag, "problem": "state, hash and error code disagree"})
        item = items.get((bytes(job), ordinal))
        intent = jobs.get(bytes(job), (None, {}))[1]
        spec = intent.get("secondCopy") if isinstance(intent, dict) else None
        if item is None or not isinstance(spec, dict):
            problems.append({"copy": tag, "problem": "no item, or its job froze no second copy"})
            continue
        if spec.get("outputRootID") != hexid(output_root):
            problems.append({"copy": tag, "problem": "another output root than the job's"})
        folder = spec.get("folder", "")
        if not path.startswith(folder + "/"):
            problems.append({"copy": tag, "problem": "not inside the job's “Imported on …” folder"})
        elif item["destination"] and path[len(folder) + 1:] not in set(candidates(item["destination"], 50)):
            problems.append({"copy": tag, "problem": "the path is not the item's destination path below the folder"})
        if path.isascii() and path_key != key(path):
            problems.append({"copy": tag, "problem": "path_key is not the NFC + case-folded path"})
        if state == "verified" and bytes(verified_hash) != item["hash"]:
            problems.append({"copy": tag, "problem": "the verified hash is not the item's source hash"})
        if state == "verified" and not (item["state"] == "imported" or item["detail"] == "copiedAlongside"):
            problems.append({"copy": tag, "problem": "a verified second copy of an item that was neither imported nor copied alongside"})
    facts["s19dSecondCopies"] = counts
    report.check("V89-second-copies", "second copies: state domain, the job's frozen folder and root, the item's destination path, verified "
                 "hash = the original's", not problems, [], problems[:20])

    # ---- V89b import steps ----------------------------------------------------------------------
    problems = []
    events = {}
    for variant, command, action, before, after, label in rows(
            "SELECT variant_id, command_id, action, before_revision, after_revision, label FROM history_events"):
        events[bytes(command)] = (bytes(variant), action, bytes(before) if before else None, bytes(after), label)
    variant_assets = {bytes(v): bytes(a) for v, a in rows("SELECT variant_id, asset_id FROM variants")}
    baselines = {}
    if "baseline_revision" in {row[1] for row in rows("PRAGMA table_info(variants)")}:
        baselines = {bytes(v): bytes(b) for v, b in rows("SELECT variant_id, baseline_revision FROM variants") if b is not None}
    steps = {"metadata": 0, "preset": 0}
    for command, (sequence, kind, intent_bytes, _) in commands.items():
        if kind not in ("import.applyMetadata", "develop.applyPreset"):
            continue
        try:
            intent = strict_json(intent_bytes)
        except (ValueError, UnicodeDecodeError):
            continue  # V39 reports it
        job_text = intent.get("job") if kind == "import.applyMetadata" else intent.get("importJob")
        if job_text is None:
            continue  # a Develop preset apply (verify_presets V-P3)
        tag = {"command": hexid(command), "kind": kind}
        try:
            job = uuid.UUID(job_text).bytes
        except (ValueError, TypeError, AttributeError):
            problems.append(dict(tag, problem="the job is not a UUID"))
            continue
        frozen = jobs.get(job, (None, {}))[1]
        event = events.get(command)
        if event is None:
            problems.append(dict(tag, problem="no history event"))
            continue
        variant, action, before, after, label = event
        imported = [i for (j, _), i in items.items() if j == job and i["state"] == "imported" and i["asset"] == variant_assets.get(variant)
                    and i["detail"] != "attachedSidecar"]
        if len(imported) != 1:
            problems.append(dict(tag, problem="not a step of exactly one photo that job imported"))
        if kind == "import.applyMetadata":
            steps["metadata"] += 1
            if action != "metadata" or not label.startswith("Import: ") or not isinstance(frozen.get("metadata"), dict):
                problems.append(dict(tag, problem="action, label or the job's frozen metadata"))
        else:
            steps["preset"] += 1
            spec = frozen.get("preset")
            if action != "edit" or not isinstance(spec, dict) or not label.startswith("Import: Preset "):
                problems.append(dict(tag, problem="action, label or the job's frozen preset"))
            elif before is not None and baselines and baselines.get(variant) != before:
                problems.append(dict(tag, problem="the preset step is not based on the import baseline"))
    facts["s19dImportSteps"] = steps
    report.check("V89b-import-steps", "metadata and preset steps at import: one step of one imported photo, labeled “Import: …”, on the "
                 "baseline (preset) and named by the job's frozen intent", not problems, [], problems[:20])

    # ---- V90 files copied alongside ---------------------------------------------------------------
    problems = []
    alongside = 0
    for (job, ordinal), item in items.items():
        if item["detail"] != "copiedAlongside":
            continue
        alongside += 1
        tag = [hexid(job), ordinal]
        intent = jobs.get(job, (None, {}))[1]
        if item["state"] != "unsupported" or item["destinationRoot"] is None or not item["destination"] or item["hash"] is None:
            problems.append({"item": tag, "problem": "not unsupported with a destination and a source hash"})
        if item["class"] not in ("other", "sidecar"):
            problems.append({"item": tag, "problem": f"class {item['class']} is a photo class"})
        if intent.get("mode") != "copy" or intent.get("copyOtherFiles") is not True:
            problems.append({"item": tag, "problem": "its job did not choose to copy other files alongside"})
        if item["destinationRoot"] and item["destination"] and (item["destinationRoot"], key(item["destination"])) in location_paths:
            problems.append({"item": tag, "problem": "an asset location names the copied file"})
    facts["s19dCopiedAlongside"] = alongside
    report.check("V90-copied-alongside", "files copied alongside: Copy jobs that chose it, destination and hash recorded, never catalogued",
                 not problems, [], problems[:20])

    # ---- V91 Synchronize Folder (catalog part) ------------------------------------------------------
    problems = []
    sync_jobs = 0
    export_hashes = set()
    if "job_items" in tables:
        export_hashes = {bytes(h) for (h,) in rows("SELECT output_hash FROM job_items WHERE state = 'succeeded' AND output_hash IS NOT NULL")}
    roots = {bytes(r) for (r,) in rows("SELECT root_id FROM source_roots")}
    for job, (kind, intent) in jobs.items():
        if kind != "import" or intent.get("origin") != "folderSync":
            continue
        sync_jobs += 1
        tag = hexid(job)
        folder = intent.get("syncFolder", "")
        try:
            root = uuid.UUID(intent.get("sourceRootID", "")).bytes
        except (ValueError, TypeError, AttributeError):
            root = None
        if intent.get("mode") != "add" or intent.get("destinationRootID") is not None or root not in roots:
            problems.append({"job": tag, "problem": "a sync job is not an Add of an existing root"})
        for (item_job, ordinal), item in items.items():
            if item_job != job:
                continue
            if folder and not item["path"].startswith(folder + "/"):
                problems.append({"job": tag, "item": ordinal, "problem": "an item outside the synchronized folder"})
            if item["detail"] == "exportedByTruongRoom" and (item["state"] != "unsupported" or item["hash"] not in export_hashes):
                problems.append({"job": tag, "item": ordinal, "problem": "marked exported but not a succeeded export output's bytes"})
            if item["state"] == "imported" and item["hash"] in export_hashes:
                problems.append({"job": tag, "item": ordinal, "problem": "an export of this catalog was imported as a photo (D8)"})
    undo_ops = set()
    if "library_undo_entries" in tables:
        undo_ops = {bytes(e) for (k, e) in rows("SELECT entry_kind, entry_id FROM library_undo_entries") if k == "op"}
    sidecar_assets = {bytes(s[0]): bytes(s[1]) for s in sidecars}
    location_assets = {bytes(l): bytes(a) for l, a in rows("SELECT location_id, asset_id FROM asset_locations")}
    marks = 0
    for op, command in rows("SELECT op_id, command_id FROM library_ops WHERE kind = 'folder.syncMark'"):
        if bytes(op) in undo_ops:
            problems.append({"op": hexid(op), "problem": "a sync-mark op is on the Library undo list"})
    for command, (sequence, kind, intent_bytes, _) in commands.items():
        if kind != "folder.syncMark":
            continue
        try:
            intent = strict_json(intent_bytes)
            targets = {entry["index"]: uuid.UUID(entry["variant"]).bytes for entry in intent.get("items", [])}
            entries = intent["marks"]
        except (ValueError, KeyError, TypeError, UnicodeDecodeError, AttributeError):
            problems.append({"command": hexid(command), "problem": "the intent does not name its items and marks"})
            continue
        for mark in entries:
            marks += 1
            try:
                ident = uuid.UUID(mark["id"]).bytes
            except (ValueError, KeyError, TypeError, AttributeError):
                problems.append({"command": hexid(command), "problem": "a mark without a UUID"})
                continue
            owner = (location_assets if mark.get("kind") == "location" else sidecar_assets).get(ident)
            variant = targets.get(mark.get("item"))
            if mark.get("kind") not in ("location", "sidecar") or mark.get("after") not in AVAILABILITY or mark.get("before") not in AVAILABILITY:
                problems.append({"command": hexid(command), "problem": "a mark's kind or availability is outside its domain"})
            elif owner is None or variant is None or variant_assets.get(variant) != owner:
                problems.append({"command": hexid(command), "problem": "a mark names a file of another photo"})
        if connection.execute("SELECT count(*) FROM revisions WHERE command_id = ?", (command,)).fetchone()[0]:
            problems.append({"command": hexid(command), "problem": "a sync mark made a revision"})
    facts["s19dSync"] = {"jobs": sync_jobs, "marks": marks}
    report.check("V91-folder-sync", "Synchronize Folder: Add jobs of existing roots inside their folder, exports never imported (D8), marks "
                 "name files of their photos, availability only, never an undo step", not problems, [], problems[:20])
