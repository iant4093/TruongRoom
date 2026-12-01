"""S19b checks of the independent catalog verifier (V80–V82, V87, V92, V93). Standard library only.

Imported by verify_catalog.py for schema ≥ 8 packages (S19b's v9, renumbered v8 at integration). Written from the S19 brief (sections 2.3,
4, 5.2 and 6.4), ADR-048 and document 30, not from the Swift code: everything is derived from the
catalog bytes (and, for V92 with --root, the folders on disk), read-only.

- V80 schema 8: the v8 objects exist; `library_undo_entries` is the generic list (stack, position,
  entry_kind, entry_id) whose entries name an existing batch or Library op (the golden comparison
  is V07, the version records V12/V13).
- V81 collections: kinds; a parent is a set; sets are acyclic; at most one quick collection, at
  the top level; a smart collection (and only a smart one) stores a rule whose SHA-256 is its
  hash, at format version 1, that this verifier's own strict parser reads (a rule using a name
  reserved for a newer build is listed, not failed); names are NFC without control characters and
  unique among live siblings by their stored key; the target is a live collection or none; and
  each collection's name, parent, rule hash and deleted/live state equal a replay of every
  Library op in sequence order.
- V82 membership: members only in manual and quick collections; every member is a variant; the
  rows equal a replay of every add, remove, clear, create and their Library undo/redo. Members of
  photos removed from the catalog stay (dormant, so an undo restores them); they are counted.
- V87 Library ops: known kinds; each op's first command has the op's command kind; payloads are
  strict JSON; exactly the undo/redo ops name a source, an applied undoable op; item indices are
  contiguous from 0; statuses fit the kind; every item is in the recorded result of the chunk
  command that wrote it; chunk indices are contiguous; and the generic Library undo/redo lists
  equal a replay of every batch (S05a) and op in sequence order: an applied one pushes the undo
  list and clears the redo list, an undo or redo moves its source from the top of one list to the
  other.
- V92 folder journal: every row's begin command has the folder kind of the row; a final row has
  exactly one finish command naming it with the same state; a completed rename or move rewrote as
  many locations as the row counted; no row is left `pending` (unless --allow-pending-folder-ops);
  no location lies under the old path of the newest completed operation of its root. With
  --root NAME=PATH: every in-app folder exists, and the location key of every location under a
  completed operation's new path equals SHA-256(volume UUID, 0x00, NFC(on-disk path)) recomputed
  here from the file itself (F_GETPATH); V27 hashes the files at their catalogued paths.
- V93 tombstones: every removed variant exists and names a `catalog.remove` op; the rows equal a
  replay of every Remove from Catalog and its Library undo/redo. (That removed photos are in no
  displayed source is V94: the oracle excludes them and the app's digest must agree.)
"""

import base64
import fcntl
import hashlib
import json
import os
import unicodedata
import uuid

import catalog_lightroom_checks
import catalog_versions
import library_oracle

V9_TABLES = {"collections", "collection_members", "library_settings", "library_ops", "library_op_items", "removed_variants", "folder_ops",
             "catalog_folders", "library_undo_entries"}
V9_ID_COLUMNS = {
    "collections": ["collection_id", "parent_id"],
    "collection_members": ["collection_id", "variant_id"],
    "library_settings": ["target_collection_id"],
    "library_ops": ["op_id", "command_id", "subject_id", "source_op"],
    "library_op_items": ["op_id", "variant_id", "command_id"],
    "removed_variants": ["variant_id", "op_id"],
    "folder_ops": ["folder_op_id", "command_id", "root_id"],
    "catalog_folders": ["root_id"],
}
V9_HASH_COLUMNS = {"collections": ["rule_hash"]}
KINDS = {"set", "manual", "smart", "quick"}
UNDOABLE = {"collection.create", "collection.rename", "collection.move", "collection.delete", "collection.setRule", "collection.add",
            "collection.remove", "collection.clear", "catalog.remove"}
# S20c (schema 10, dispatched as 11; ADR-051): virtual copies and stacks are Library ops on the same list (V104–V107
# in catalog_variant_checks.py check their rows; here they join the generic op and list checks).
S20C_UNDOABLE = {"variant.create", "variant.rename", "stack.group", "stack.unstack", "stack.remove", "stack.moveToTop", "stack.move"}
UNDOABLE = UNDOABLE | S20C_UNDOABLE
# S19d (schema 11): Synchronize Folder's availability marks, one item per photo, never an undo step (V91).
OP_KINDS = UNDOABLE | {"collection.setTarget", "stack.setCollapsed", "folder.syncMark", "undo", "redo"}
ITEM_KINDS = {"collection.create", "collection.add", "collection.remove", "collection.clear", "catalog.remove", "variant.create",
              "folder.syncMark"}
# S23c (schema 14): a merge on relink tombstones the offline original's variants in one Library op of kind
# `lightroom.relinkMerge`, written by the `lightroom.relink` command (whose result is the relink's, not a chunk
# result). It has items and tombstones, is never undoable (not on the lists, never a source); its payload shape
# is not documented, so only strict JSON is required. V-L6 (catalog_lightroom_relink_checks.py) checks the rest.
RELINK_MERGE = "lightroom.relinkMerge"
OP_KINDS = OP_KINDS | {RELINK_MERGE}
ITEM_KINDS = ITEM_KINDS | {RELINK_MERGE}
APPLY_STATUSES = {"applied", "unchanged"}
MOVE_STATUSES = {"undo": {"reverted", "skipped", "conflict"}, "redo": {"reapplied", "skipped", "conflict"}}
FOLDER_KINDS = {"folder.rename": "rename", "folder.move": "move", "folder.create": "create"}
FOLDER_STATES = {"pending", "completed", "rolledBack", "conflict"}
F_GETPATH = 50  # <sys/fcntl.h> on macOS


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def command_kind(kind):
    return {"undo": "library.undo", "redo": "library.redo", "variant.create": "variant.createCopy",
            RELINK_MERGE: "lightroom.relink"}.get(kind, kind)  # S23c


def strict_json(data):
    def pairs(items):
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate key")
        return dict(items)

    def bad_constant(name):
        raise ValueError("non-finite number")

    return json.loads(bytes(data).decode("utf-8"), object_pairs_hook=pairs, parse_constant=bad_constant)


def safe_relative(path, allow_empty=False):
    if path == "":
        return allow_empty
    if path.startswith("/") or "\0" in path or "\\" in path or len(path.encode("utf-8")) > 4096:
        return False
    return all(segment not in ("", ".", "..") for segment in path.split("/"))


def inside(path, folder):
    """Byte-wise: `path` is `folder` or lies inside it (an empty folder contains everything)."""
    a, b = path.encode("utf-8"), folder.encode("utf-8")
    return b == b"" or a == b or a.startswith(b + b"/")


def on_disk_path(path):
    """The path the volume reports for an open file (what the app's location key hashes)."""
    descriptor = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        # F_GETPATH fills a MAXPATHLEN (1024-byte) buffer; Python's fcntl refuses a bytes argument longer than 1024
        # ("fcntl string arg too long"; batch B1-E: every --root verification of a folder op crashed with 1025).
        raw = fcntl.fcntl(descriptor, F_GETPATH, b"\0" * 1024)
    finally:
        os.close(descriptor)
    return raw.split(b"\0", 1)[0].decode("utf-8")


def location_key(volume_uuid, disk_path):
    return hashlib.sha256((volume_uuid or "").encode("utf-8") + b"\0" + unicodedata.normalize("NFC", disk_path).encode("utf-8")).digest()


def verify_s19b(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    scalar = lambda sql, *a: connection.execute(sql, a).fetchone()[0]

    # ---- V80 ------------------------------------------------------------------------------
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    version = rows("SELECT schema_version, min_reader, min_writer FROM catalog_info")
    migrations = sorted(identifier for (identifier,) in rows("SELECT identifier FROM grdb_migrations"))
    expected_schema = version[0][0] if version and catalog_versions.is_registered(version[0][0]) and version[0][0] >= 8 else 8
    list_columns = [row[1] for row in rows("PRAGMA table_info(library_undo_entries)")] if "library_undo_entries" in tables else []
    schema_problems = []
    if version != [(expected_schema, 1, expected_schema)]:
        schema_problems.append({"version": version})
    if migrations != catalog_versions.identifiers(expected_schema):
        schema_problems.append({"migrations": migrations})
    if not V9_TABLES <= tables:
        schema_problems.append({"missingTables": sorted(V9_TABLES - tables)})
    if list_columns != ["stack", "position", "entry_kind", "entry_id"]:
        schema_problems.append({"libraryUndoEntriesColumns": list_columns})
    if schema_problems:
        report.check("V80-schema-v8", "schema ≥8 with collections, Library ops, tombstones, the folder journal and the generic Library "
                     "undo list", False, {"version": [expected_schema, 1, expected_schema]}, schema_problems)
        return
    committed = scalar("SELECT committed_sequence FROM catalog_info")
    commands = {command: (sequence, kind, intent, result) for command, sequence, kind, intent, result in
                rows("SELECT command_id, sequence, kind, intent, result FROM commands")}
    batches = {batch: (role, source, first) for batch, role, source, first in
               rows("SELECT batch_id, role, source_batch, first_sequence FROM batches")} if "batches" in tables else {}
    ops = {}
    for op, command, kind, subject, payload, target_count, source, label in rows(
            "SELECT op_id, command_id, kind, subject_id, payload, target_count, source_op, label FROM library_ops"):
        ops[op] = {"command": command, "kind": kind, "subject": subject, "payloadBytes": payload, "targets": target_count, "source": source,
                   "label": label, "sequence": commands.get(command, (None,))[0], "items": []}
    for op, index, variant, command, status, position in rows(
            "SELECT op_id, item_index, variant_id, command_id, status, position FROM library_op_items ORDER BY op_id, item_index"):
        if op in ops:
            ops[op]["items"].append({"index": index, "variant": variant, "command": command, "status": status, "position": position})
    entries = rows("SELECT stack, position, entry_kind, entry_id FROM library_undo_entries ORDER BY stack, position")
    entry_problems = [{"stack": stack, "position": position, "kind": kind} for stack, position, kind, entry in entries
                      if (kind == "batch" and entry not in batches) or (kind == "op" and entry not in ops) or kind not in ("batch", "op")]
    report.check("V80-schema-v8", "schema ≥8 with collections, Library ops, tombstones, the folder journal and the generic Library undo "
                 "list, whose entries name an existing batch or op", not entry_problems, [], entry_problems[:20])

    # ---- V87: ops, items, commands ----------------------------------------------------------
    op_problems = []
    partial = []
    statuses = {}
    # The recorded results of every Library op chunk command, by op.
    chunk_results = {}
    for command, (sequence, kind, intent, result) in commands.items():
        if kind not in {command_kind(k) for k in OP_KINDS - {RELINK_MERGE}}:  # S23c: a relink result is no chunk result
            continue
        try:
            outcome = strict_json(result)
            strict_json(intent)
        except (ValueError, UnicodeDecodeError) as error:
            op_problems.append({"command": hexid(command), "problem": f"intent/result not strict JSON: {error}"})
            continue
        if outcome.get("sequence") != sequence:
            op_problems.append({"command": hexid(command), "problem": "result sequence differs from the command row"})
        try:
            op = uuid.UUID(outcome.get("opID", "")).bytes
        except (ValueError, AttributeError, TypeError):
            op_problems.append({"command": hexid(command), "problem": "result names no op"})
            continue
        chunk_results.setdefault(op, []).append({"command": command, "sequence": sequence, "kind": kind, "chunk": outcome.get("chunkIndex"),
                                                 "items": outcome.get("items", []), "outcome": outcome.get("outcome")})
    for op, info in ops.items():
        oid = hexid(op)
        kind = info["kind"]
        if kind not in OP_KINDS:
            op_problems.append({"op": oid, "problem": f"unknown kind {kind}"})
            continue
        if info["sequence"] is None or commands[info["command"]][1] != command_kind(kind):
            op_problems.append({"op": oid, "problem": "the op's command is missing or has another kind"})
            continue
        try:
            payload = strict_json(info["payloadBytes"])
        except (ValueError, UnicodeDecodeError) as error:
            op_problems.append({"op": oid, "problem": f"payload not strict JSON: {error}"})
            continue
        info["payload"] = payload
        if kind == RELINK_MERGE:  # S23c: no chunk results, no documented payload shape; items and status below
            for item in info["items"]:
                statuses[item["status"]] = statuses.get(item["status"], 0) + 1
                if item["status"] != "applied":
                    op_problems.append({"op": oid, "item": item["index"], "problem": f"status {item['status']} does not fit {kind}"})
            if info["source"] is not None or [item["index"] for item in info["items"]] != list(range(len(info["items"]))) \
                    or len(info["items"]) > info["targets"]:
                op_problems.append({"op": oid, "problem": "a relink merge op names a source, or its items are not contiguous within its targets"})
            continue
        if payload.get("v") != 1 or not isinstance(payload.get("chunks"), int) or payload["chunks"] < 1:
            op_problems.append({"op": oid, "problem": "payload version or chunk count"})
        if not 1 <= len(info["label"]) <= 256:
            op_problems.append({"op": oid, "problem": "label length"})
        is_move = kind in ("undo", "redo")
        if is_move != (info["source"] is not None):
            op_problems.append({"op": oid, "problem": "exactly the undo and redo ops name a source"})
        if is_move and (info["source"] not in ops or ops[info["source"]]["kind"] not in UNDOABLE):
            op_problems.append({"op": oid, "problem": "the source is not an applied, undoable op"})
        indices = [item["index"] for item in info["items"]]
        if indices != list(range(len(indices))):
            op_problems.append({"op": oid, "problem": "item indices are not contiguous from 0"})
        if len(indices) > info["targets"]:
            op_problems.append({"op": oid, "problem": "more items than targets"})
        if len(indices) < info["targets"]:
            partial.append(oid)
        has_photos = kind in ITEM_KINDS or (is_move and info["source"] in ops and ops[info["source"]]["kind"] in ITEM_KINDS - {"collection.create"})
        if not has_photos and (info["targets"] or indices):
            op_problems.append({"op": oid, "problem": "a collection definition op has photos"})
        allowed = MOVE_STATUSES.get(kind, APPLY_STATUSES)
        for item in info["items"]:
            statuses[item["status"]] = statuses.get(item["status"], 0) + 1
            if item["status"] not in allowed:
                op_problems.append({"op": oid, "item": item["index"], "problem": f"status {item['status']} does not fit {kind}"})
        chunks = sorted(chunk_results.get(op, []), key=lambda chunk: chunk["sequence"])
        if not chunks or chunks[0]["command"] != info["command"]:
            op_problems.append({"op": oid, "problem": "the op's first chunk command is not its command"})
        if [chunk["chunk"] for chunk in chunks] != list(range(len(chunks))) or len(chunks) > payload.get("chunks", 0):
            op_problems.append({"op": oid, "problem": "chunk indices are not contiguous from 0 within the op's chunk count"})
        if any(chunk["kind"] != command_kind(kind) for chunk in chunks):
            op_problems.append({"op": oid, "problem": "a chunk command has another kind"})
        recorded = {}
        for chunk in chunks:
            for item in chunk["items"]:
                recorded[item.get("itemIndex")] = (chunk["command"], item.get("variantID"), item.get("status"))
        for item in info["items"]:
            if recorded.get(item["index"]) != (item["command"], hexid(item["variant"]), item["status"]):
                op_problems.append({"op": oid, "item": item["index"], "problem": "the item differs from its chunk command's recorded result"})
        if len(recorded) != len(info["items"]):
            op_problems.append({"op": oid, "problem": "recorded results name items the op does not hold"})
        info["outcome"] = chunks[0]["outcome"] if chunks else None
    for op in chunk_results:
        if op not in ops:
            op_problems.append({"op": hexid(op), "problem": "a chunk command names an op that does not exist"})

    # The generic Library lists: a replay of every batch and op in sequence order.
    events = [(first, "batch", batch, role, source) for batch, (role, source, first) in batches.items()]
    for op, info in ops.items():
        if info["sequence"] is None:
            continue
        role = info["kind"] if info["kind"] in ("undo", "redo") else ("apply" if info["kind"] in UNDOABLE else None)
        if role is not None:
            events.append((info["sequence"], "op", op, role, info["source"]))
    simulated = {"undo": [], "redo": []}
    list_problems = []
    for sequence, kind, identifier, role, source in sorted(events, key=lambda event: event[0]):
        if role == "apply":
            simulated["undo"].append((kind, identifier))
            simulated["redo"] = []
            continue
        origin, target = ("undo", "redo") if role == "undo" else ("redo", "undo")
        if not simulated[origin] or simulated[origin][-1] != (kind, source):
            list_problems.append({"entry": hexid(identifier), "problem": f"{role} of something that was not on top of the {origin} list"})
            continue
        simulated[target].append(simulated[origin].pop())
    stored = {"undo": [], "redo": []}
    for stack, position, kind, entry in entries:
        if position != len(stored.setdefault(stack, [])):
            list_problems.append({"stack": stack, "problem": "positions are not contiguous from 0"})
        stored[stack].append((kind, entry))
    if stored != simulated:
        list_problems.append({"problem": "the lists differ from a replay of the batches and ops",
                              "replayed": {stack: [hexid(e) for _, e in items] for stack, items in simulated.items()},
                              "stored": {stack: [hexid(e) for _, e in items] for stack, items in stored.items()}})
    facts["s19bLibraryOps"] = {"ops": len(ops), "itemStatuses": statuses, "partial": partial,
                               "lists": {stack: len(items) for stack, items in stored.items()}}
    report.check("V87-library-ops", "Library ops: kinds, commands, payloads, sources, contiguous items, statuses, recorded chunk results; "
                 "the generic undo/redo lists equal a replay of every batch and op", not op_problems and not list_problems, [],
                 (op_problems + list_problems)[:20])

    # ---- Replay of membership, tombstones and collection definitions ------------------------
    # S23b: collections and memberships a Lightroom import created (their commands' recorded
    # results) are the replay's starting point; later Library ops apply on top of them.
    definitions, members = catalog_lightroom_checks.seed_library_replay(connection)
    removed = {}
    target = None
    for op, info in sorted(((op, info) for op, info in ops.items() if info["sequence"] is not None and "payload" in info),
                           key=lambda pair: pair[1]["sequence"]):
        kind, payload = info["kind"], info["payload"]
        source = ops.get(info["source"]) if info["source"] else None
        effective = source["kind"] if source and "payload" in source else kind
        base = source["payload"] if source and "payload" in source else payload
        collection = uuid.UUID(base["collection"]).bytes if base.get("collection") else None
        moved = {"undo": "reverted", "redo": "reapplied"}.get(kind, "applied")
        changed = [item["variant"] for item in info["items"] if item["status"] == moved]
        forward = kind != "undo"
        if effective in ("collection.add", "collection.create"):
            if forward:
                members.setdefault(collection, set()).update(changed)
            else:
                members.setdefault(collection, set()).difference_update(changed)
        elif effective in ("collection.remove", "collection.clear"):
            if forward:
                members.setdefault(collection, set()).difference_update(changed)
            else:
                members.setdefault(collection, set()).update(changed)
        elif effective == RELINK_MERGE:  # S23c: never undone; its applied items are tombstoned by it
            for variant in changed:
                removed[variant] = op
        elif effective == "catalog.remove":
            original = info["source"] if source else op
            for variant in changed:
                if forward:
                    removed[variant] = original
                else:
                    removed.pop(variant, None)
        elif effective == "variant.create":
            # S20c: new copies join the op's collection; the undo of a create is a tombstone naming
            # the create op (the copy's memberships stay dormant), its redo deletes it.
            if kind == "variant.create":
                if collection is not None:
                    members.setdefault(collection, set()).update(changed)
            else:
                for variant in changed:
                    if kind == "undo":
                        removed[variant] = info["source"]
                    else:
                        removed.pop(variant, None)
        outcome = payload.get("outcome") if kind in ("undo", "redo") else "applied"
        acted = outcome in ("applied", "reverted", "reapplied")
        if effective == "collection.add" and kind == "collection.add" and base.get("kind") == "quick":
            definitions[collection] = {"kind": "quick", "name": "Quick Collection", "parent": None, "live": True, "rule": None}
        if not acted:
            continue
        if effective == "collection.create":
            if kind == "collection.create":
                rule = payload.get("rule")
                definitions[collection] = {"kind": payload.get("kind"), "name": payload.get("name"), "parent": payload.get("parent"),
                                           "live": True, "rule": rule}
            elif collection in definitions:
                definitions[collection]["live"] = forward
                if not forward and payload.get("clearedTarget"):
                    target = None
        elif effective == "collection.rename" and collection in definitions:
            definitions[collection]["name"] = base.get("name") if forward else base.get("beforeName")
        elif effective == "collection.move" and collection in definitions:
            definitions[collection]["parent"] = base.get("parent") if forward else base.get("beforeParent")
        elif effective == "collection.setRule" and collection in definitions:
            definitions[collection]["rule"] = base.get("rule") if forward else base.get("beforeRule")
        elif effective == "collection.delete":
            for deleted in base.get("deleted", []):
                identifier = uuid.UUID(deleted).bytes
                if identifier in definitions:
                    definitions[identifier]["live"] = not forward
            if forward and (payload if kind != "collection.delete" else base).get("clearedTarget"):
                target = None
            if not forward and payload.get("target"):
                target = uuid.UUID(payload["target"]).bytes
        elif effective == "collection.setTarget":
            target = uuid.UUID(base["target"]).bytes if base.get("target") else None

    # ---- V81 ------------------------------------------------------------------------------
    collections = {}
    for collection, kind, parent, name, key, rule, rule_version, rule_hash, created, deleted in rows(
            "SELECT collection_id, kind, parent_id, name, name_key, rule, rule_version, rule_hash, created_sequence, deleted_sequence "
            "FROM collections"):
        collections[collection] = {"kind": kind, "parent": parent, "name": name, "key": key, "rule": rule, "ruleVersion": rule_version,
                                   "ruleHash": rule_hash, "created": created, "deleted": deleted}
    collection_problems = []
    key_mismatches = []
    newer_rules = []
    for collection, info in collections.items():
        cid = hexid(collection)
        if info["kind"] not in KINDS:
            collection_problems.append({"collection": cid, "problem": "kind"})
        parent = info["parent"]
        if parent is not None and (parent not in collections or collections[parent]["kind"] != "set"):
            collection_problems.append({"collection": cid, "problem": "the parent is not a collection set"})
        seen, current = set(), parent
        while current is not None and current in collections:
            if current in seen or current == collection:
                collection_problems.append({"collection": cid, "problem": "sets form a cycle"})
                break
            seen.add(current)
            current = collections[current]["parent"]
        if info["kind"] == "quick" and parent is not None:
            collection_problems.append({"collection": cid, "problem": "the quick collection is inside a set"})
        if (info["kind"] == "smart") != (info["rule"] is not None):
            collection_problems.append({"collection": cid, "problem": "exactly a smart collection stores a rule"})
        if info["rule"] is not None:
            if hashlib.sha256(info["rule"]).digest() != info["ruleHash"] or info["ruleVersion"] != 1:
                collection_problems.append({"collection": cid, "problem": "rule hash or version"})
            try:
                library_oracle.parse_rule(bytes(info["rule"]))
            except library_oracle.RuleError as error:
                if error.kind == "unsupported":
                    newer_rules.append(cid)
                else:
                    collection_problems.append({"collection": cid, "problem": f"the stored rule is not a strict rule: {error.kind}"})
        name = info["name"]
        if unicodedata.normalize("NFC", name) != name or not 1 <= len(name) <= 256 or any(ord(c) < 0x20 or ord(c) == 0x7F for c in name):
            collection_problems.append({"collection": cid, "problem": "name is not NFC, 1..256 characters without control characters"})
        if info["key"] != unicodedata.normalize("NFC", name).casefold() and info["key"] != unicodedata.normalize("NFC", name).lower():
            key_mismatches.append(cid)
        if not 0 < info["created"] <= committed or (info["deleted"] is not None and not info["created"] <= info["deleted"] <= committed):
            collection_problems.append({"collection": cid, "problem": "created or deleted sequence out of range"})
        replayed = definitions.get(collection)
        if replayed is None:
            collection_problems.append({"collection": cid, "problem": "no Library op created this collection"})
            continue
        stored_rule = hashlib.sha256(info["rule"]).hexdigest() if info["rule"] is not None else None
        replayed_rule = hashlib.sha256(base64.b64decode(replayed["rule"])).hexdigest() if replayed.get("rule") else None
        actual = (info["kind"], info["name"], hexid(parent) if parent else None, info["deleted"] is None, stored_rule)
        expected = (replayed["kind"], replayed["name"], replayed["parent"], replayed["live"], replayed_rule)
        if actual != expected:
            collection_problems.append({"collection": cid, "problem": "kind, name, parent, live state or rule differ from a replay of the ops"})
    for collection in definitions:
        if collection not in collections:
            collection_problems.append({"collection": hexid(collection), "problem": "an op created a collection that does not exist"})
    live_keys = {}
    for collection, info in collections.items():
        if info["deleted"] is None:
            live_keys.setdefault((info["parent"], info["key"]), []).append(collection)
    for (_, _), group in live_keys.items():
        if len(group) > 1:
            collection_problems.append({"collection": hexid(group[0]), "problem": "live siblings share a name key"})
    if sum(1 for info in collections.values() if info["kind"] == "quick") > 1:
        collection_problems.append({"problem": "more than one quick collection"})
    settings = rows("SELECT singleton, target_collection_id FROM library_settings")
    stored_target = settings[0][1] if settings else None
    if len(settings) > 1 or (settings and settings[0][0] != 1):
        collection_problems.append({"problem": "library_settings is not a singleton"})
    if stored_target is not None and (stored_target not in collections or collections[stored_target]["kind"] != "manual"
                                      or collections[stored_target]["deleted"] is not None):
        collection_problems.append({"problem": "the target is not a live collection"})
    if stored_target != target:
        collection_problems.append({"problem": "the target differs from a replay of the ops", "stored": hexid(stored_target) if stored_target else None,
                                    "replayed": hexid(target) if target else None})
    facts["s19bCollections"] = {"collections": len(collections), "live": sum(1 for i in collections.values() if i["deleted"] is None),
                                "byKind": {kind: sum(1 for i in collections.values() if i["kind"] == kind) for kind in sorted(KINDS)},
                                "rulesForNewerBuild": newer_rules, "nameKeyRuleMismatches": key_mismatches}
    report.check("V81-collections", "collections: kinds, set parents, acyclic sets, one quick collection, smart rules (hash, version, "
                 "strict parse), names, sibling-unique keys, the target, and name/parent/rule/live state equal to a replay of the ops",
                 not collection_problems, [], collection_problems[:20])

    # ---- V82 ------------------------------------------------------------------------------
    member_problems = []
    stored_members = {}
    variants = {variant for (variant,) in rows("SELECT variant_id FROM variants")}
    removed_rows = {variant: op for variant, op in rows("SELECT variant_id, op_id FROM removed_variants")}
    dormant = 0
    for collection, variant, position, added in rows("SELECT collection_id, variant_id, position, added_sequence FROM collection_members"):
        stored_members.setdefault(collection, set()).add(variant)
        if collection not in collections or collections[collection]["kind"] not in ("manual", "quick"):
            member_problems.append({"collection": hexid(collection), "problem": "members outside a manual or quick collection"})
        if variant not in variants:
            member_problems.append({"collection": hexid(collection), "problem": "a member is not a variant"})
        if position < 0 or not 0 < added <= committed:
            member_problems.append({"collection": hexid(collection), "problem": "position or added sequence out of range"})
        dormant += variant in removed_rows
    # S23c: the contract does not say whether a merge on relink copies the old variant's memberships onto the
    # re-created variant; a membership of a re-created variant is accepted where its old variant is a member.
    merged_pairs = [(old, new) for old, new in rows("SELECT old_variant_id, new_variant_id FROM lightroom_merged_variants")] \
        if "lightroom_merged_variants" in tables else []
    for collection in set(stored_members) | set(members):
        replayed = members.get(collection, set())
        copied = {new for old, new in merged_pairs if old in replayed and new in stored_members.get(collection, set())}
        if stored_members.get(collection, set()) != replayed | copied:
            member_problems.append({"collection": hexid(collection), "problem": "members differ from a replay of the ops",
                                    "stored": len(stored_members.get(collection, ())), "replayed": len(members.get(collection, ()))})
    facts["s19bMembers"] = {"rows": sum(len(group) for group in stored_members.values()), "dormantOfRemovedPhotos": dormant}
    report.check("V82-membership", "members only in manual and quick collections, each a variant, equal to a replay of every add, remove, "
                 "clear, create and their Library undo/redo", not member_problems, [], member_problems[:20])

    # ---- V93 ------------------------------------------------------------------------------
    tombstone_problems = []
    for variant, op in removed_rows.items():
        if variant not in variants or op not in ops or ops[op]["kind"] not in ("catalog.remove", "variant.create", RELINK_MERGE):  # S23c
            tombstone_problems.append({"variant": hexid(variant), "problem": "not a variant, or not removed by a catalog.remove op (or the undo "
                                       "of a variant.create)"})
    if removed_rows != removed:
        tombstone_problems.append({"problem": "tombstones differ from a replay of Remove from Catalog and its undo/redo",
                                   "stored": len(removed_rows), "replayed": len(removed)})
    facts["s19bRemoved"] = len(removed_rows)
    report.check("V93-tombstones", "removed variants name a catalog.remove op and equal a replay of every Remove from Catalog and its "
                 "Library undo/redo", not tombstone_problems, [], tombstone_problems[:20])

    # ---- V92 ------------------------------------------------------------------------------
    journal_problems = []
    finishes = {}
    for command, (sequence, kind, intent, result) in commands.items():
        if kind not in ("folder.finish", "folder.relocate"):
            continue
        try:
            parsed_intent, outcome = strict_json(intent), strict_json(result)
        except (ValueError, UnicodeDecodeError) as error:
            journal_problems.append({"command": hexid(command), "problem": f"intent/result not strict JSON: {error}"})
            continue
        if outcome.get("sequence") != sequence:
            journal_problems.append({"command": hexid(command), "problem": "result sequence differs from the command row"})
        if kind == "folder.finish":
            finishes.setdefault(parsed_intent.get("folderOp"), []).append({"sequence": sequence, "state": outcome.get("state"),
                                                                           "rewritten": outcome.get("rewritten")})
    journal = []
    for op, command, root, from_path, to_path, state, affected in rows(
            "SELECT folder_op_id, command_id, root_id, from_path, to_path, state, affected_count FROM folder_ops"):
        fid = hexid(op)
        begin = commands.get(command)
        kind = FOLDER_KINDS.get(begin[1]) if begin else None
        if kind is None:
            journal_problems.append({"folderOp": fid, "problem": "the begin command is missing or is not a folder command"})
            continue
        journal.append({"op": op, "root": root, "from": from_path, "to": to_path, "state": state, "kind": kind, "sequence": begin[0]})
        if state not in FOLDER_STATES or (kind == "create") != (from_path == "") or not safe_relative(to_path) \
                or not safe_relative(from_path, allow_empty=True):
            journal_problems.append({"folderOp": fid, "problem": "state or paths outside their domain"})
        if kind != "create" and (inside(to_path, from_path) or (kind == "rename") != (from_path.rpartition("/")[0] == to_path.rpartition("/")[0])):
            journal_problems.append({"folderOp": fid, "problem": "a rename keeps the parent, a move changes it, and neither moves into itself"})
        finished = finishes.get(fid, [])
        if state == "pending":
            if finished or not getattr(args, "allow_pending_folder_ops", False):
                journal_problems.append({"folderOp": fid, "problem": "the journal row is still pending"})
            continue
        if len(finished) != 1 or finished[0]["state"] != state or finished[0]["sequence"] <= begin[0]:
            journal_problems.append({"folderOp": fid, "problem": "not exactly one later finish command with the row's state"})
            continue
        expected_rewrites = affected if state == "completed" and kind != "create" else 0
        if finished[0]["rewritten"] != expected_rewrites:
            journal_problems.append({"folderOp": fid, "problem": f"rewrote {finished[0]['rewritten']} locations, the row counted {expected_rewrites}"})
    # The newest completed rename/move of each root left nothing under its old path.
    newest = {}
    for entry in journal:
        if entry["state"] == "completed" and entry["kind"] != "create":
            if entry["root"] not in newest or entry["sequence"] > newest[entry["root"]]["sequence"]:
                newest[entry["root"]] = entry
    for root, entry in newest.items():
        left = [path for (path,) in rows("SELECT relative_path FROM asset_locations WHERE root_id = ?", root) if inside(path, entry["from"])]
        if left:
            journal_problems.append({"folderOp": hexid(entry["op"]), "problem": f"{len(left)} locations still under the old path"})
    for root, path in rows("SELECT root_id, relative_path FROM catalog_folders"):
        if not safe_relative(path):
            journal_problems.append({"problem": "an in-app folder path is not a safe relative path"})
    key_checked = 0
    other_key_mismatches = 0
    root_paths = {}
    for value in getattr(args, "root", None) or []:
        name, _, path = value.partition("=")
        if name and path:
            root_paths[name] = os.path.abspath(path)
    if root_paths:
        names = {root: name for root, name in rows("SELECT root_id, display_path FROM source_roots")}
        for root, path in rows("SELECT root_id, relative_path FROM catalog_folders"):
            base = root_paths.get(names.get(root))
            if base is not None and not os.path.isdir(os.path.join(base, path)):
                journal_problems.append({"problem": "an in-app folder is not on disk"})
        completed = [entry for entry in journal if entry["state"] == "completed" and entry["kind"] != "create"]
        for root, relative, stored_key, volume in rows("SELECT root_id, relative_path, location_key, volume_uuid FROM asset_locations"):
            base = root_paths.get(names.get(root))
            if base is None or not os.path.isfile(os.path.join(base, relative)):
                continue
            try:
                recomputed = location_key(volume, on_disk_path(os.path.join(base, relative)))
            except OSError:
                continue
            key_checked += 1
            if recomputed == stored_key:
                continue
            if any(entry["root"] == root and inside(relative, entry["to"]) for entry in completed):
                journal_problems.append({"problem": "a location under a renamed folder has a key that is not SHA-256(volume, 0, NFC(on-disk path))"})
            else:
                other_key_mismatches += 1
    facts["s19bFolderJournal"] = {"rows": len(journal), "byState": {state: sum(1 for e in journal if e["state"] == state) for state in sorted(FOLDER_STATES)},
                                  "locationKeysRecomputed": key_checked, "keyMismatchesOutsideFolderOps": other_key_mismatches,
                                  "inAppFolders": scalar("SELECT count(*) FROM catalog_folders")}
    report.check("V92-folder-journal", "folder journal: begin commands, exactly one finish per final row with its state and rewrite count, "
                 "nothing pending, nothing left under an old path; with --root: in-app folders exist and renamed locations' keys are "
                 "recomputed from the files", not journal_problems, [], journal_problems[:20])
