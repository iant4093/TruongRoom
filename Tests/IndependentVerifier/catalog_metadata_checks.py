"""S05a checks of the independent catalog verifier (V44–V48, V50a). Standard library only.

Imported by verify_catalog.py for schema-4 packages. Written from the S05a brief (sections 2.2–3)
and documents 21/30, not from the Swift code: everything is derived from the catalog bytes,
read-only, and nothing trusts an app status.

- V44 schema 4: the version records agree and the v4 objects exist (the golden comparison is V07).
- V45 metadata domains, parsed independently of the CHECK constraints (types included).
- V46 every revision-creating event that is not `metadata` keeps its base revision's flag,
  rating and label; every `metadata` event keeps recipe bytes, hash and artifacts and changes
  exactly one field; import baselines are unmarked.
- V47 batches and items, per kind: the revision-producing kind `metadata.set` (and its Library
  undo/redo) has `batch_items` with roles/sources, contiguous item indices, statuses against
  before/after, parents, history events and the recorded command results; undo/redo items match
  their source items. A kind this verifier has no checks for fails (V45) until its checks are
  added: the schema keeps `kind`, `scope` and the undo list's `entry_kind` open (C19-1(b)), so
  later kinds (with their own item tables) arrive without a table rebuild.
- V48 the generic Library undo/redo lists `(stack, position, entry_kind, entry_id)`, per entry
  kind: contiguous; a `batch` entry names an applied batch; an unknown entry kind fails; the
  lists equal a replay of every batch in sequence order (apply pushes undo and clears redo;
  undo/redo move the source).
- V50a metadata-only steps never change a recipe hash (render, preview and job keys use
  recipe/artifact hashes, document 17). V50b (preview-cache bytes) is the real-use hook's.
V49 (acknowledged batches and frozen targets against the run's ledgers) is verify_ledger.py.

S20a (no migration): `batches.kind` also holds the develop batch kinds (`develop.paste`, …; field
`settings`). Their applied batches are checked by catalog_develop_batch_checks.py (V100, V101,
V109); here they only pass the domain check, and their Library undo/redo batches are checked by
V47 like any other (the batch moves are generic over kinds). V46 covers them too: a develop item
is an `edit` revision, which must keep its base's flag, rating and label.
"""

import json
import uuid

import catalog_sidecar_checks  # S22b: baselines marked by a sidecar
import catalog_versions  # the registered schema versions (8 is reserved and unused)
import catalog_history_checks  # INT-2: the one list of develop batch kinds

PICKS = {-1, 0, 1}
SLOTS = {"none", "red", "yellow", "green", "blue", "purple"}
PICK_VALUES = {"picked": 1, "unflagged": 0, "rejected": -1}
FIELDS = {"pick", "rating", "colorLabel"}
# Batch kinds this verifier checks, and the ones that produce revisions (items in batch_items).
KINDS = {"metadata.set", "decoder.upgrade"}
REVISION_KINDS = {"metadata.set", "decoder.upgrade"}
# S04b: a decoder upgrade batch re-pins each photo to its file's current default decoder.
DECODER_UPGRADE = ("decoder.upgrade", "decoderVersion", "providerDefault")
# library_undo_entries.entry_kind values this verifier checks.
ENTRY_KINDS = {"batch", "op"}  # S19b: Library ops ("op") are checked by V87 (catalog_library_checks.py)
MAX_VALUE_BYTES = 1048576
# S20a: develop batches (their own value/field domain is V101's).
# INT-2: S16's Library turns and flips are develop batches too (one list, catalog_history_checks).
DEVELOP_KINDS = set(catalog_history_checks.DEVELOP_BATCH_KINDS)
DEVELOP_FIELD = "settings"
ROLES = {"apply", "undo", "redo"}
SCOPES = {"selection", "active"}
STATUSES = {"applied", "unchanged", "reverted", "reapplied", "skipped", "conflict"}
MOVING = {"applied", "reverted", "reapplied"}
ROLE_KIND = {"apply": "metadata.set", "undo": "batch.undo", "redo": "batch.redo"}
ROLE_STATUSES = {"apply": {"applied", "unchanged"}, "undo": {"reverted", "skipped", "conflict"},
                 "redo": {"reapplied", "skipped", "conflict"}}
V4_TABLES = {"batches", "batch_items", "library_undo_entries"}
# S19c (schema 9; dispatched as 10): descriptive batches use the same tables. `descriptive.set` and `keyword.delete`
# change photos (their items are metadata children that keep flag, rating and label); the keyword
# definition kinds without photo targets have no items (`definition_ops.photo_targets = 0`).
# Their own checks (sets, keywords, the mirror, definition rows) are catalog_descriptive_checks.py.
DESCRIPTIVE_KINDS = {"descriptive.set", "keyword.create", "keyword.rename", "keyword.move", "keyword.edit", "keyword.delete"}
DESCRIPTIVE_ITEM_KINDS = {"descriptive.set", "keyword.delete"}
DESCRIPTIVE_FIELDS = {"descriptive", "keyword"}
# Rehearsal: S05a review's REVISION_KINDS (kinds whose batches have revision items) gains S19c's item kinds;
# definition-only batches are checked before the non-revision skip below.
REVISION_KINDS = REVISION_KINDS | DESCRIPTIVE_ITEM_KINDS | DEVELOP_KINDS  # rehearsal: + S20a develop batches
# S19d: the metadata step of an import ("Import: Template …") is a descriptive step without a batch.
IMPORT_DESCRIPTIVE_KINDS = {"import.applyMetadata"}


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def field_value(field, text):
    """The stored metadata column value a batch value means, or raises ValueError."""
    if field == "pick":
        return PICK_VALUES[text]
    if field == "rating":
        if text not in {"0", "1", "2", "3", "4", "5"}:
            raise ValueError("rating value")
        return int(text)
    if field == "colorLabel":
        if text not in SLOTS:
            raise ValueError("label value")
        return text
    raise ValueError("unknown field")


COLUMN = {"pick": 0, "rating": 1, "colorLabel": 2}


def verify_s05a(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    # V44
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    columns = [row[1] for row in rows("PRAGMA table_info(revisions)")]
    version = rows("SELECT schema_version, min_reader, min_writer FROM catalog_info")
    migrations = sorted(identifier for (identifier,) in rows("SELECT identifier FROM grdb_migrations"))
    # S05b: schema 5 keeps every v4 object (the expected record follows the package's own schema).
    expected_schema = catalog_versions.registered_from(version[0][0] if version else None, 4)
    expected_migrations = catalog_versions.migrations(expected_schema)
    schema9 = expected_schema >= 9  # S19c (dispatched as schema 10; renumbered 9 at integration)
    metadata_columns = [column for column in columns if column in ("pick", "rating", "color_label")]
    report.check("V44-schema-v4", "schema ≥4 (min_reader 1, min_writer = schema; the registered grdb_migrations up to it) with "
                 "revisions.pick/rating/color_label, batches, batch_items, library_undo_entries",
                 version == [(expected_schema, 1, expected_schema)] and migrations == expected_migrations and V4_TABLES <= tables
                 and metadata_columns == ["pick", "rating", "color_label"],
                 {"version": [expected_schema, 1, expected_schema], "migrations": expected_migrations},
                 {"version": version, "migrations": migrations, "tables": sorted(tables & V4_TABLES), "lastColumns": columns[-4:]})

    # V45
    domain = []
    for revision, pick, rating, label in rows("SELECT revision_id, pick, rating, color_label FROM revisions"):
        if type(pick) is not int or pick not in PICKS or type(rating) is not int or not 0 <= rating <= 5 \
                or type(label) is not str or label not in SLOTS:
            domain.append({"revision": hexid(revision), "problem": f"metadata outside its domain: {pick!r} {rating!r} {label!r}"})
    batches = {}
    for batch, kind, role, field, value, source, scope, target_count, chunk_count, first_sequence, label in rows(
            "SELECT batch_id, kind, role, field, value, source_batch, scope, target_count, chunk_count, first_sequence, label FROM batches"):
        batches[batch] = {"kind": kind, "role": role, "field": field, "value": value, "source": source, "scope": scope,
                          "targetCount": target_count, "chunkCount": chunk_count, "firstSequence": first_sequence, "label": label}
        problems = []
        token = lambda text: isinstance(text, str) and 1 <= len(text) <= 64
        if not (token(kind) and token(field) and token(scope)) or role not in ROLES:
            problems.append("kind/field/scope not a bounded token, or role outside its domain")
        descriptive = schema9 and kind in DESCRIPTIVE_KINDS
        if kind in DEVELOP_KINDS:
            # S20a: develop batches (their own value/field domain is V101's).
            if scope not in SCOPES or field != DEVELOP_FIELD:
                problems.append("scope or field outside a develop batch's domain")
        elif descriptive:
            # S19c: descriptive and keyword batches (their own checks: catalog_descriptive_checks.py).
            expected_field = "descriptive" if kind == "descriptive.set" else "keyword"
            if scope not in SCOPES or field != expected_field:
                problems.append("scope or field outside the descriptive domain")
            elif not isinstance(value, str) or not 1 <= len(value.encode()) <= 4096:
                problems.append("value length")
        else:
            if not isinstance(value, str) or not 1 <= len(value.encode()) <= MAX_VALUE_BYTES:
                problems.append("value is not 1 B…1 MiB of text")
            if kind not in KINDS:
                problems.append(f"kind {kind!r} has no checks in this verifier (add its per-kind checks)")
            elif kind == DECODER_UPGRADE[0]:
                if scope not in SCOPES or (field, value) != DECODER_UPGRADE[1:]:
                    problems.append("decoder.upgrade scope, field or value outside its domain")
            elif scope not in SCOPES or field not in FIELDS:
                problems.append("scope or field outside the metadata.set domain")
            else:
                try:
                    field_value(field, value)
                except (KeyError, ValueError):
                    problems.append(f"value {value!r} is not a {field} value")
        if not (type(target_count) is int and target_count >= 1 and type(chunk_count) is int and chunk_count >= 1):
            problems.append("counts")
        if not isinstance(label, str) or not 1 <= len(label.encode()) <= 256:
            problems.append("label length")
        if problems:
            domain.append({"batch": hexid(batch), "problems": problems})
    for batch, index, status in rows("SELECT batch_id, item_index, status FROM batch_items"):
        if status not in STATUSES or type(index) is not int:
            domain.append({"batch": hexid(batch), "item": index, "problem": f"status {status!r}"})
    report.check("V45-metadata-domains", "pick ∈ {−1,0,1}, rating 0…5, label slot (as INTEGER/TEXT); batch kind/role/field/value/scope "
                 "and item statuses in their domains", not domain, [], domain[:20])

    # V46
    revisions = {}
    for revision, variant, parent, command, recipe, recipe_hash, pick, rating, label in rows(
            "SELECT revision_id, variant_id, parent_revision, command_id, recipe, recipe_hash, pick, rating, color_label FROM revisions"):
        revisions[revision] = {"variant": variant, "parent": parent, "command": command, "recipe": recipe, "hash": recipe_hash,
                               "meta": (pick, rating, label)}
    artifacts = {}
    for revision, artifact, role in rows("SELECT revision_id, artifact_hash, role FROM revision_artifacts"):
        artifacts.setdefault(revision, set()).add((artifact, role))
    copy_problems = []
    sidecar_marked = catalog_sidecar_checks.marked_sidecar_variants(connection)
    hash_changes = 0
    metadata_events = 0
    command_kinds = dict(rows("SELECT command_id, kind FROM commands"))
    for event, variant, action, before, after, event_command in rows(
            "SELECT event_id, variant_id, action, before_revision, after_revision, command_id FROM history_events"):
        if action == "import":
            # S22b: a sidecar's flag/rating/label are on the baseline (V-SC3 checks them against the read).
            # S23c (found while testing; an S23b gap): a Lightroom import baseline carries Lightroom's pick, rating and
            # label (S23 brief section 5, ADR-041.5), so only an S03 import baseline must be unmarked.
            if revisions.get(after, {}).get("meta") != (0, 0, "none") and bytes(variant) not in sidecar_marked \
                    and command_kinds.get(event_command) != "lightroom.import.photo":
                copy_problems.append({"event": hexid(event), "problem": "import baseline is not unmarked"})
            continue
        if action not in ("edit", "recover", "snapshot.apply", "metadata"):
            continue
        old, new = revisions.get(before), revisions.get(after)
        if old is None or new is None:
            copy_problems.append({"event": hexid(event), "problem": "before or after revision missing"})
            continue
        if action == "metadata":
            metadata_events += 1
            changed = [i for i in range(3) if old["meta"][i] != new["meta"][i]]
            if new["recipe"] != old["recipe"] or new["hash"] != old["hash"] or artifacts.get(before, set()) != artifacts.get(after, set()):
                copy_problems.append({"event": hexid(event), "problem": "a metadata step changed recipe bytes, hash or artifacts"})
                hash_changes += new["hash"] != old["hash"]
            if command_kinds.get(event_command) in DESCRIPTIVE_ITEM_KINDS | IMPORT_DESCRIPTIVE_KINDS:
                # S19c: a descriptive step changes the descriptive set only (V86 checks the set).
                if changed:
                    copy_problems.append({"event": hexid(event), "problem": "a descriptive step changed flag, rating or label"})
            elif len(changed) != 1:
                copy_problems.append({"event": hexid(event), "problem": f"a metadata step changed {len(changed)} fields"})
        elif new["meta"] != old["meta"]:
            copy_problems.append({"event": hexid(event), "problem": f"{action} did not copy the base's flag/rating/label"})
    facts["s05aMetadataEvents"] = metadata_events
    report.check("V46-metadata-copied", "non-metadata revisions keep the base's flag/rating/label; metadata steps keep recipe bytes, hash "
                 "and artifacts and change exactly one field (a descriptive step: none); import baselines unmarked",
                 not copy_problems, [], copy_problems[:20])

    # V47
    events = {}
    for variant, command, action, before, after in rows("SELECT variant_id, command_id, action, before_revision, after_revision FROM history_events"):
        events.setdefault((variant, command), []).append((action, before, after))
    commands = {}
    for command, sequence, kind, result in rows("SELECT command_id, sequence, kind, result FROM commands"):
        commands[command] = (sequence, kind, result)
    items = {}
    for batch, index, variant, command, expected, before, after, status in rows(
            "SELECT batch_id, item_index, variant_id, command_id, expected_generation, before_revision, after_revision, status FROM batch_items"):
        items.setdefault(batch, []).append({"index": index, "variant": variant, "command": command, "expected": expected,
                                            "before": before, "after": after, "status": status})
    batch_problems = []
    partial = []
    counts = {}
    for batch in items:
        if batch in batches and batches[batch]["kind"] not in REVISION_KINDS:
            batch_problems.append({"batch": hexid(batch), "problem": f"batch_items rows for {batches[batch]['kind']!r}, not a revision-producing kind"})
    definition_only = {batch for (batch,) in rows("SELECT batch_id FROM definition_ops WHERE photo_targets = 0")} \
        if "definition_ops" in tables else set()
    develop_batches = 0
    for batch, info in batches.items():
        bid = hexid(batch)
        role = info["role"]
        if batch in definition_only:
            # S19c: a keyword definition command without photo targets (target_count 1 names the keyword).
            if items.get(batch) or info["targetCount"] != 1 or info["chunkCount"] != 1:
                batch_problems.append({"batch": bid, "problem": "a definition-only batch with items or counts other than 1"})
            continue
        if info["kind"] not in REVISION_KINDS:
            continue  # no revision items; an unknown kind already fails V45
        source = batches.get(info["source"]) if info["source"] is not None else None
        if (role == "apply") != (info["source"] is None):
            batch_problems.append({"batch": bid, "problem": "role/source mismatch"})
            continue
        if role != "apply" and (source is None or source["role"] != "apply" or any(source[k] != info[k] for k in ("kind", "field", "value"))):
            batch_problems.append({"batch": bid, "problem": "the source is not a matching applied batch"})
            continue
        if role == "apply" and info["kind"] in DEVELOP_KINDS:
            # S20a: an applied develop batch (its items are `edit` revisions with reasons): V100/V101.
            develop_batches += 1
            continue
        entries = sorted(items.get(batch, []), key=lambda item: item["index"])
        if not entries:
            batch_problems.append({"batch": bid, "problem": "a batch without items"})
            continue
        if [item["index"] for item in entries] != list(range(len(entries))) or len(entries) > info["targetCount"]:
            batch_problems.append({"batch": bid, "problem": "item indices are not contiguous from 0 within the target count"})
        if len(entries) < info["targetCount"]:
            partial.append({"batch": bid, "items": len(entries), "targets": info["targetCount"]})
        chunk_commands = {item["command"] for item in entries}
        first = commands.get(min(chunk_commands, key=lambda c: commands.get(c, (1 << 62,))[0]) if chunk_commands else None)
        if first is None or first[0] != info["firstSequence"] or len(chunk_commands) > info["chunkCount"]:
            batch_problems.append({"batch": bid, "problem": "first_sequence or chunk count disagrees with the item commands"})
        source_items = {item["index"]: item for item in items.get(info["source"], [])} if source else {}
        value = field_value(info["field"], info["value"]) if info["field"] in FIELDS else None
        column = COLUMN.get(info["field"])
        for item in entries:
            counts[item["status"]] = counts.get(item["status"], 0) + 1
            problem = None
            command = commands.get(item["command"])
            item_events = events.get((item["variant"], item["command"]), [])
            before, after = revisions.get(item["before"]), revisions.get(item["after"])
            upgrade = info["kind"] == DECODER_UPGRADE[0]
            # An apply chunk of S04b's decoder upgrade or of S19c's item kinds is a command of the batch's own kind.
            expected_kind = info["kind"] if role == "apply" and (upgrade or info["kind"] in DESCRIPTIVE_ITEM_KINDS) else ROLE_KIND[role]
            if command is None or command[1] != expected_kind:
                problem = "committed by a command of another kind"
            elif item["status"] not in ROLE_STATUSES[role]:
                problem = f"status {item['status']} in a {role} batch"
            elif before is None or after is None or before["variant"] != item["variant"] or after["variant"] != item["variant"]:
                problem = "before/after revision of another photo"
            else:
                try:
                    recorded = {(entry["itemIndex"], entry["variantID"]): entry for entry in json.loads(command[2].decode())["items"]}
                except (ValueError, KeyError, AttributeError):
                    recorded = {}
                entry = recorded.get((item["index"], hexid(item["variant"])))
                if entry is None or entry.get("status") != item["status"] or entry.get("beforeRevision") != hexid(item["before"]) \
                        or entry.get("afterRevision") != hexid(item["after"]):
                    problem = "differs from its command's recorded result"
                elif upgrade and item["status"] == "applied":
                    # S04b: an `edit` child of before (V144 checks that only its pin changed).
                    if after["parent"] != item["before"] or after["command"] != item["command"] \
                            or item_events != [("edit", item["before"], item["after"])]:
                        problem = "applied decoder upgrade item is not an edit child of before"
                elif upgrade and item["status"] == "unchanged":
                    if item["before"] != item["after"] or item_events:
                        problem = "unchanged decoder upgrade item moved"
                elif item["status"] == "applied":
                    holds = after["meta"] == before["meta"] if column is None else after["meta"][column] == value
                    if after["parent"] != item["before"] or after["command"] != item["command"] \
                            or item_events != [("metadata", item["before"], item["after"])] or not holds:
                        problem = "applied item is not a metadata child of before with the value"
                elif item["status"] == "unchanged":
                    if item["before"] != item["after"] or item_events or (column is not None and before["meta"][column] != value):
                        problem = "unchanged item moved or did not already hold the value"
                elif item["status"] in ("reverted", "reapplied"):
                    action = "undo" if item["status"] == "reverted" else "redo"
                    origin = source_items.get(item["index"])
                    expected = (origin["after"], origin["before"]) if origin and action == "undo" else \
                        ((origin["before"], origin["after"]) if origin else None)
                    if item_events != [(action, item["before"], item["after"])] or origin is None or origin["status"] != "applied" \
                            or origin["variant"] != item["variant"] or (item["before"], item["after"]) != expected:
                        problem = f"{item['status']} item does not move {action} along its source item"
                else:  # skipped / conflict
                    if item["before"] != item["after"] or item_events:
                        problem = f"{item['status']} item moved a head"
            if problem:
                batch_problems.append({"batch": bid, "item": item["index"], "problem": problem})
    facts["s05aBatches"] = {"batches": len(batches), "itemStatuses": counts, "partial": partial, "developApplyBatches": develop_batches}
    report.check("V47-batches", "batches and items: roles/sources, contiguous item indices, statuses against before/after, parents, "
                 "history events and recorded command results; undo/redo items follow their source items",
                 not batch_problems, [], batch_problems[:20])

    # V48
    stacks = {"undo": [], "redo": []}
    stack_problems = []
    for stack, position, entry_kind, entry in rows(
            "SELECT stack, position, entry_kind, entry_id FROM library_undo_entries ORDER BY stack, position"):
        stacks.setdefault(stack, []).append((position, entry_kind, entry))
    # S19b (rehearsal): Library ops share the generic list (entry kind 'op'); the replay of batches
    # and ops together is V87 (catalog_library_checks.py), and V48 checks the batch entries alone.
    has_ops = any(kind == "op" for entries in stacks.values() for _, kind, _ in entries)
    actual = {}
    for stack, entries in stacks.items():
        if [p for p, _, _ in entries] != list(range(len(entries))):
            stack_problems.append({"stack": stack, "problem": "positions are not contiguous from 0"})
        for _, entry_kind, entry in entries:
            if entry_kind not in ENTRY_KINDS:
                stack_problems.append({"stack": stack, "entry": hexid(entry),
                                       "problem": f"entry kind {entry_kind!r} has no checks in this verifier (add its per-kind checks)"})
            elif entry_kind == "batch" and batches.get(entry, {}).get("role") != "apply":
                stack_problems.append({"stack": stack, "entry": hexid(entry), "problem": "a batch entry is not an applied batch"})
        actual[stack] = [hexid(e) for _, k, e in entries if k == "batch"]
    simulated = {"undo": [], "redo": []}
    for batch, info in sorted(batches.items(), key=lambda pair: pair[1]["firstSequence"]):
        if info["role"] == "apply":
            simulated["undo"].append(hexid(batch))
            simulated["redo"] = []
            continue
        origin, target = ("undo", "redo") if info["role"] == "undo" else ("redo", "undo")
        if not simulated[origin] or simulated[origin][-1] != hexid(info["source"]):
            stack_problems.append({"batch": hexid(batch), "problem": f"{info['role']} of a batch that was not on top of the {origin} list"})
            continue
        simulated[target].append(simulated[origin].pop())
    if not has_ops and simulated != {"undo": actual.get("undo", []), "redo": actual.get("redo", [])}:
        stack_problems.append({"problem": "the lists differ from a replay of the batches", "replayed": simulated, "stored": actual})
    facts["s05aLibraryLists"] = {"undo": len(actual.get("undo", [])), "redo": len(actual.get("redo", []))}
    report.check("V48-library-lists", "Library undo/redo lists contiguous, applied batches only, equal to a replay of every batch "
                 "(apply pushes undo and clears redo; undo/redo move their source)", not stack_problems, [], stack_problems[:20])

    # V50a
    report.check("V50a-recipe-hash-stable", "no metadata step changed a recipe hash (cache and job keys are recipe/artifact hashes)",
                 hash_changes == 0, 0, {"metadataSteps": metadata_events, "hashChanges": hash_changes})
