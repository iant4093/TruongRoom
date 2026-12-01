#!/usr/bin/env python3
"""S18a/S18b checks of the independent catalog verifier (V180-V185). Standard library only, read-only.

Imported by verify_catalog.py for schema-3 and later packages. S18 adds no table and no migration: the
`cameraLook` v1 operation lives in recipe bytes (a reference to one immutable look: id, version and the
SHA-256 of the look file), the Profile menu makes one `edit.cameraLook` command, and the import-defaults
step and Apply Camera Default to Selected are develop batches of kind `develop.importDefaults` and
`develop.cameraDefaults` (schema 4 or later; ADR-083 item 3). Everything here is derived from the catalog
bytes, written from the S18 brief sections 3, 6 and 7, not from the app's code; nothing trusts an app status.

  V180  every stored `cameraLook` operation (revisions and checkpoints) is exactly
        {look: {id, sha256, version}} with a look id of [a-z0-9.-]{1,64}, a version 1...65535 and a lowercase
        64-digit SHA-256, sits in a graph-3 recipe after the lens operations and before exposure, and no
        import baseline has one (import baselines are fixed bytes; a default look is a step after them)
  V181  every `edit.cameraLook` command made exactly one revision with one `edit` event; the revision's
        look is the intent's (`look` null: no operation), the event's label is "Profile: " + the intent's
        name, and no other operation changed
  V182  every item of a `develop.importDefaults` batch that made a revision changed only `cameraLook`,
        `lensProfile` and (batch B1-J: the lens part of the batch's one step, S17c) `caAuto` switched on
        pending for a photo without one (nothing else of the recipe), and every item of a `develop.cameraDefaults`
        batch only `cameraLook`; a defaults item never removes a look. Only applied items of the batch
        itself are read: a skipped or unchanged item keeps the head (its two revisions are the same), and
        a Library undo or redo is its own batch row of the same kind (role undo/redo), whose head moves
        are V47's subject
  V183  no recipe names an Adobe or vendor profile as a look and no look id is a path: the id is a look
        id (so it has no "/", "\\", space or uppercase letter), does not contain "adobe", and does not end
        in a profile file suffix (.dcp, .icc, .icm, .xmp, .lcp)
  V184  one look id and version always carries one hash within a catalog: two revisions that name the
        same (id, version) with different SHA-256 values are reported (a look is immutable; new numbers
        are a new version). With `--looks <folder>` (a look folder with camera-looks.json) every reference
        whose id and version the folder lists must carry the folder's hash.
  V185  the import-defaults step is scoped (ADR-083 item 3; the pre-build review's decision): every applied
        item of a `develop.importDefaults` batch was made on the photo's import state (batch B1-J: the rule of
        V173, orchestrator decision 4 of batch B1-H as corrected 2026-10-12 — its before revision is the
        photo's baseline, or follows it only through the import's own steps and metadata-only commands; on a
        catalog without `variants.baseline_revision`, a revision without a parent), no photo has two such
        items, and the photos of one batch were all added by one
        import job (each asset has an `imported` item of that job). So an import that adds nothing applies
        nothing, a default the user removed is not applied again, and a kill and relaunch cannot apply it twice
(Whether a copy of the app has a look's bytes is not a catalog property: a recipe may name a look the
verifier has never seen. The pixels of a looked export against the oracle belong to the S18 real-use hook.)

Self-test (synthetic in-memory SQLite, no catalog needed):
  python3 Tests/IndependentVerifier/catalog_look_checks.py --self-test
"""

import json
import os
import re
import sqlite3
import sys
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import catalog_history_checks as history  # noqa: E402

LOOK_ID = re.compile(r"^[a-z0-9.-]{1,64}$")
LOWER_HEX64 = re.compile(r"^[0-9a-f]{64}$")
LOOK_BATCH_KINDS = {"develop.importDefaults", "develop.cameraDefaults"}
PROFILE_SUFFIXES = (".dcp", ".icc", ".icm", ".xmp", ".lcp")
# Canonical order around the look (graph v3): what may come before it and what must come after.
BEFORE_LOOK = ("whiteBalance", "noiseReduction", "lensProfile", "lensManual")
LABEL_PREFIX = "Profile: "


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def split_operations(recipe):
    """{look: params or None, lensProfile: params or None, others: canonical text, order: [ids], graph}, read
    leniently (V33 is the strict pass)."""
    try:
        document = json.loads(recipe.decode("utf-8") if isinstance(recipe, (bytes, bytearray)) else recipe)
    except (UnicodeDecodeError, ValueError, AttributeError):
        return None
    if not isinstance(document, dict):
        return None
    out = {"look": None, "hasLook": False, "lensProfile": None, "caAuto": None, "graph": document.get("graphVersion"), "order": []}
    others = []
    for operation in document.get("operations", []) if isinstance(document.get("operations"), list) else []:
        name = operation.get("id") if isinstance(operation, dict) else None
        out["order"].append(name)
        if name == "cameraLook":
            out["look"], out["hasLook"] = operation.get("params"), True
        elif name == "lensProfile":
            out["lensProfile"] = operation.get("params")
        elif name == "caAuto":
            # Batch B1-J: the lens part of the one import-defaults step switches Remove Chromatic Aberration on (S17c).
            out["caAuto"] = operation.get("params")
        else:
            others.append(operation)
    out["others"] = json.dumps(others, sort_keys=True, separators=(",", ":"))
    # Everything of the recipe that is not an operation (provider configuration, artifacts, …): a defaults
    # step may pin the decoder of a never-edited photo, so the provider configuration is compared separately.
    out["provider"] = json.dumps(document.get("providerConfig"), sort_keys=True, separators=(",", ":"))
    return out


def parse_look(params):
    """The reference {id, sha256, version} of a `cameraLook` v1 params object, or raises ValueError."""
    if not isinstance(params, dict) or set(params) != {"look"}:
        raise ValueError("cameraLook params are not exactly {look}")
    look = params["look"]
    if not isinstance(look, dict) or set(look) != {"id", "sha256", "version"}:
        raise ValueError("cameraLook look is not exactly {id, sha256, version}")
    if not isinstance(look["id"], str) or not LOOK_ID.match(look["id"]):
        raise ValueError("cameraLook id is not a look id")
    if type(look["version"]) is not int or not 1 <= look["version"] <= 65535:
        raise ValueError("cameraLook version is not an integer 1...65535")
    if not isinstance(look["sha256"], str) or not LOWER_HEX64.match(look["sha256"]):
        raise ValueError("cameraLook sha256 is not 64 lowercase hex digits")
    return {"id": look["id"], "sha256": look["sha256"], "version": look["version"]}


def reference_of(content):
    """The parsed reference of a split recipe, None for no look, or the string "invalid"."""
    if not content["hasLook"]:
        return None
    try:
        return parse_look(content["look"])
    except ValueError:
        return "invalid"


def folder_hashes(folder):
    """{(id, version): sha256} of a look folder's camera-looks.json, or {} when it cannot be read."""
    try:
        with open(os.path.join(folder, "camera-looks.json"), "rb") as handle:
            manifest = json.loads(handle.read().decode("utf-8"))
        return {(row["id"], row["version"]): row["sha256"] for row in manifest["looks"]}
    except (OSError, ValueError, KeyError, TypeError):
        return {}


def verify_s18(connection, report, facts, args=None, package=None):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}

    # V180
    problems, recipes, looked = [], {}, 0
    variant_columns = {row[1] for row in connection.execute("PRAGMA table_info(variants)")}
    copy_roots = {revision for (revision,) in rows(
        "SELECT r.revision_id FROM revisions r JOIN variants v ON v.variant_id = r.variant_id "
        "WHERE r.parent_revision IS NULL AND v.copy_of_variant IS NOT NULL")} if "copy_of_variant" in variant_columns else set()
    for revision, variant, parent, recipe, graph in rows("SELECT revision_id, variant_id, parent_revision, recipe, graph_version FROM revisions"):
        content = split_operations(recipe)
        if content is None:
            continue  # V33 reports bytes that are not a recipe
        recipes[revision] = dict(content, parent=parent, variant=variant)
        if not content["hasLook"]:
            continue
        looked += 1
        where = {"revision": hexid(revision)}
        try:
            parse_look(content["look"])
        except ValueError as error:
            problems.append(dict(where, problem=str(error)))
        if graph != 3 or content["graph"] != 3:
            problems.append(dict(where, problem=f"cameraLook in a graph-{graph} revision"))
        order = content["order"]
        position = order.index("cameraLook")
        if order.count("cameraLook") != 1 or any(name not in BEFORE_LOOK for name in order[:position]) \
                or any(name in BEFORE_LOOK for name in order[position + 1:]):
            problems.append(dict(where, problem="cameraLook is not after the lens operations and before exposure"))
        if parent is None and revision not in copy_roots:
            problems.append(dict(where, problem="an import baseline has a cameraLook"))
    if "recovery_checkpoints" in tables:
        for gesture, recipe in rows("SELECT gesture_id, recipe FROM recovery_checkpoints"):
            content = split_operations(recipe)
            if content is not None and content["hasLook"]:
                try:
                    parse_look(content["look"])
                except ValueError as error:
                    problems.append({"checkpoint": hexid(gesture), "problem": str(error)})
    facts["s18CameraLook"] = {"revisionsWithLook": looked}
    report.check("V180-look-operations", "every stored cameraLook operation is a valid v1 reference (look id, version 1...65535, lowercase "
                 "SHA-256) in a graph-3 recipe, after the lens operations and before exposure; no import baseline has one",
                 not problems, [], problems[:20])

    # V181
    problems, commands = [], 0
    for command, intent in rows("SELECT command_id, intent FROM commands WHERE kind = 'edit.cameraLook'"):
        commands += 1
        cid = hexid(command)
        try:
            patch = json.loads(intent.decode("utf-8") if isinstance(intent, (bytes, bytearray)) else intent).get("patch", {})
        except (ValueError, AttributeError, UnicodeDecodeError):
            problems.append({"command": cid, "problem": "intent is not JSON"})
            continue
        if not isinstance(patch, dict) or set(patch) != {"setCameraLook"} or not isinstance(patch["setCameraLook"], dict) \
                or set(patch["setCameraLook"]) != {"look", "name", "step"}:
            problems.append({"command": cid, "problem": "the intent's patch is not {setCameraLook: {look, name, step}}"})
            continue
        selection = patch["setCameraLook"]
        created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
        events = rows("SELECT action, label FROM history_events WHERE command_id = ?", command)
        if len(created) != 1 or len(events) != 1 or events[0][0] != "edit":
            problems.append({"command": cid, "problem": f"{len(created)} revisions, events {events}"})
            continue
        after = recipes.get(created[0][0])
        before = recipes.get(after["parent"]) if after is not None else None
        if after is None or before is None:
            problems.append({"command": cid, "problem": "the revision or its parent is not a readable recipe"})
            continue
        wanted = None
        if selection["look"] is not None:
            try:
                wanted = parse_look({"look": selection["look"]})
            except ValueError as error:
                problems.append({"command": cid, "problem": f"intent: {error}"})
                continue
        if reference_of(after) != wanted:
            problems.append({"command": cid, "problem": "the revision's look is not the intent's"})
        if selection["step"] not in ("choose", "useNative") or (selection["step"] == "useNative" and wanted is not None):
            problems.append({"command": cid, "problem": f"step {str(selection['step'])[:32]!r}"})
        if not isinstance(selection["name"], str) or events[0][1] != LABEL_PREFIX + selection["name"]:
            problems.append({"command": cid, "problem": f"label {events[0][1]!r} is not 'Profile: ' + the intent's name"})
        if reference_of(after) == reference_of(before):
            problems.append({"command": cid, "problem": "the command did not change the look"})
        if after["others"] != before["others"] or after["lensProfile"] != before["lensProfile"]:
            problems.append({"command": cid, "problem": "an operation other than cameraLook changed"})
    facts["s18CameraLook"]["commands"] = commands
    report.check("V181-look-commands", "each edit.cameraLook command made one revision and one edit event labelled 'Profile: <name>'; the "
                 "revision's look is the intent's (null: none) and nothing else changed", not problems, [], problems[:20])

    # V182 (and the items V185 reads)
    problems, applied, started = [], 0, 0
    import_items = []
    if {"batches", "batch_items"} <= tables:
        kinds = {batch: kind for batch, kind in rows("SELECT batch_id, kind FROM batches")}
        # Schema 4 and later: `role` is apply, undo or redo. An undo or redo batch has the kind of its source batch.
        batch_columns = {row[1] for row in connection.execute("PRAGMA table_info(batches)")}
        roles = dict(rows("SELECT batch_id, role FROM batches")) if "role" in batch_columns else {}
        command_kinds = dict(rows("SELECT command_id, kind FROM commands"))
        for batch, index, command, before_id, after_id in rows(
                "SELECT batch_id, item_index, command_id, before_revision, after_revision FROM batch_items "
                "WHERE after_revision IS NOT NULL AND after_revision <> before_revision"):
            kind = kinds.get(batch)
            if kind not in LOOK_BATCH_KINDS or roles.get(batch, "apply") != "apply":
                continue
            applied += 1
            where = {"batch": hexid(batch), "item": index}
            if kind == "develop.importDefaults":
                import_items.append((batch, index, before_id))
            if command_kinds.get(command) != kind:
                problems.append(dict(where, problem=f"the item's command is {command_kinds.get(command)!r}, not {kind}"))
            before, after = recipes.get(before_id), recipes.get(after_id)
            if before is None or after is None or after["parent"] != before_id:
                problems.append(dict(where, problem="the item's revision is not a readable child of its before revision"))
                continue
            if after["others"] != before["others"]:
                problems.append(dict(where, problem="an operation other than cameraLook, lensProfile or caAuto changed"))
            if kind == "develop.cameraDefaults" and (after["lensProfile"] != before["lensProfile"] or after["caAuto"] != before["caAuto"]):
                problems.append(dict(where, problem="a camera-default item changed lensProfile or caAuto"))
            # Batch B1-J: the import-defaults step's lens part turns caAuto on, estimate pending, for a photo without one only.
            if kind == "develop.importDefaults" and after["caAuto"] != before["caAuto"] \
                    and not (before["caAuto"] is None and after["caAuto"] == {"enabled": True, "resolved": None}):
                problems.append(dict(where, problem="an import-defaults item changed caAuto other than switching it on for a photo without one"))
            old, new = reference_of(before), reference_of(after)
            if new is None and old is not None:
                problems.append(dict(where, problem="a defaults item removed a look"))
            if new == "invalid":
                problems.append(dict(where, problem="a defaults item wrote an invalid look"))
            if new != old and new not in (None, "invalid"):
                started += 1
            if new == old and after["lensProfile"] == before["lensProfile"] and after["caAuto"] == before["caAuto"]:
                problems.append(dict(where, problem="the item made a revision without changing the look, the lens profile or caAuto"))
    facts["s18CameraLook"]["defaultsItems"] = applied
    facts["s18CameraLook"]["defaultsItemsWithNewLook"] = started
    report.check("V182-look-defaults", "each applied item of an import-defaults batch changed only cameraLook and/or lensProfile, each item "
                 "of a camera-default batch only cameraLook; a defaults item never removes a look", not problems, [], problems[:20])

    # V185
    problems, seen, jobs_of_batch = [], {}, {}
    imported_by = {}
    if "import_items" in tables and "asset_id" in variant_columns:
        for variant, job in rows("SELECT v.variant_id, i.job_id FROM import_items i JOIN variants v ON v.asset_id = i.asset_id "
                                 "WHERE i.state = 'imported'"):
            imported_by.setdefault(variant, set()).add(job)
    # Batch B1-J: the import state, the same rule as V173 (catalog_lens_checks): the baseline, or reached from it only
    # through the import's own steps (its metadata step, its preset step) and metadata-only commands.
    baselines = dict(rows("SELECT variant_id, baseline_revision FROM variants")) if "baseline_revision" in variant_columns else None
    revision_commands = dict(rows("SELECT revision_id, command_id FROM revisions"))
    command_kinds = dict(rows("SELECT command_id, kind FROM commands")) if "commands" in tables else {}
    command_columns = {row[1] for row in connection.execute("PRAGMA table_info(commands)")} if "commands" in tables else set()
    import_presets = {command for (command,) in rows(
        "SELECT command_id FROM commands WHERE kind = 'develop.applyPreset' AND instr(CAST(intent AS TEXT), '\"importJob\":\"') > 0")} \
        if "intent" in command_columns else set()
    keeps_state = {"import.applyMetadata"} | history.METADATA_ONLY_KINDS

    def on_import_state(revision, variant):
        if baselines is None:
            return recipes.get(revision, {}).get("parent", 0) is None
        baseline = baselines.get(variant)
        for _ in range(65):
            if revision == baseline:
                return True
            command = revision_commands.get(revision)
            if revision not in recipes or not (command_kinds.get(command) in keeps_state or command in import_presets):
                return False
            revision = recipes[revision]["parent"]
        return False
    for batch, index, before_id in import_items:
        where = {"batch": hexid(batch), "item": index}
        before = recipes.get(before_id)
        if before is None:
            continue  # V182 reports an unreadable item
        if not on_import_state(before_id, before["variant"]):
            problems.append(dict(where, problem="an import-defaults item was applied to a photo that was no longer in its import state"))
        variant = before["variant"]
        if variant in seen:
            problems.append(dict(where, problem=f"the photo already has an import-defaults item (batch {hexid(seen[variant])})"))
        seen.setdefault(variant, batch)
        if "import_items" in tables and "asset_id" in variant_columns:
            jobs = imported_by.get(variant, set())
            if len(jobs) != 1:
                problems.append(dict(where, problem=f"the photo was added by {len(jobs)} import jobs, not exactly one"))
            else:
                jobs_of_batch.setdefault(batch, set()).update(jobs)
    for batch, jobs in jobs_of_batch.items():
        if len(jobs) > 1:
            problems.append({"batch": hexid(batch), "problem": f"one import-defaults batch covers photos of {len(jobs)} import jobs"})
    facts["s18CameraLook"]["importDefaultsItems"] = len(import_items)
    report.check("V185-import-defaults-scope", "each applied import-defaults item was made on the photo's import state, once per "
                 "photo, and one batch covers the photos one import job added", not problems, [], problems[:20])

    # V183
    problems = []
    for revision, content in recipes.items():
        params = content["look"]
        identifier = params.get("look", {}).get("id") if isinstance(params, dict) and isinstance(params.get("look"), dict) else None
        if not content["hasLook"] or not isinstance(identifier, str):
            continue
        lowered = identifier.lower()
        if not LOOK_ID.match(identifier) or "adobe" in lowered or lowered.endswith(PROFILE_SUFFIXES):
            problems.append({"revision": hexid(revision), "problem": f"look id {identifier[:64]!r} is a path, a profile file or an Adobe name"})
    report.check("V183-look-no-vendor-profile", "no recipe names an Adobe or vendor profile as a look and no look id is a path or a "
                 "profile file name", not problems, [], problems[:20])

    # V184
    problems, hashes = [], {}
    listed = folder_hashes(getattr(args, "looks", None)) if getattr(args, "looks", None) else {}
    for revision, content in recipes.items():
        reference = reference_of(content)
        if reference in (None, "invalid"):
            continue
        key = (reference["id"], reference["version"])
        known = hashes.setdefault(key, reference["sha256"])
        if known != reference["sha256"]:
            problems.append({"revision": hexid(revision), "problem": f"{key[0]} v{key[1]} is named with two different hashes"})
        if key in listed and listed[key] != reference["sha256"]:
            problems.append({"revision": hexid(revision), "problem": f"{key[0]} v{key[1]} does not carry the look folder's hash"})
    facts["s18CameraLook"]["distinctLooks"] = sorted(f"{key[0]}@{key[1]}" for key in hashes)
    report.check("V184-look-identity", "one look id and version carries one SHA-256 throughout the catalog (and the look folder's hash "
                 "when one is given)", not problems, [], problems[:20])


# --- self-test ------------------------------------------------------------------------------

class _Report:
    def __init__(self):
        self.results = {}

    def check(self, identifier, description, passed, expected, observed):
        self.results[identifier] = (bool(passed), observed)


SELF_TEST_SCHEMA = """
CREATE TABLE variants(variant_id BLOB PRIMARY KEY, asset_id BLOB NOT NULL, copy_of_variant BLOB);
CREATE TABLE commands(command_id BLOB PRIMARY KEY, kind TEXT NOT NULL, intent BLOB NOT NULL);
CREATE TABLE revisions(revision_id BLOB PRIMARY KEY, variant_id BLOB NOT NULL, parent_revision BLOB, command_id BLOB, recipe BLOB NOT NULL,
                       graph_version INTEGER NOT NULL);
CREATE TABLE history_events(variant_id BLOB, command_id BLOB, action TEXT, label TEXT);
CREATE TABLE recovery_checkpoints(gesture_id BLOB, recipe BLOB);
CREATE TABLE batches(batch_id BLOB PRIMARY KEY, kind TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'apply');
CREATE TABLE batch_items(batch_id BLOB, item_index INTEGER, command_id BLOB, before_revision BLOB, after_revision BLOB);
CREATE TABLE import_items(job_id BLOB NOT NULL, asset_id BLOB, state TEXT NOT NULL);
"""
_ASSET = "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"
_LOOK = {"id": "test.synthetic.a", "sha256": "5e" * 32, "version": 1}
_LENS = {"enable": True, "profile": None}


def _recipe(look=None, graph=3, exposure=None, lens=None, order=None, ca=None):
    operations = []
    if lens is not None:
        operations.append({"id": "lensProfile", "params": lens, "version": 1})
    if look is not None:
        operations.append({"id": "cameraLook", "params": look if "look" in look or look == {} else {"look": look}, "version": 1})
    if exposure is not None:
        operations.append({"id": "exposure", "params": {"ev": exposure}, "version": 1})
    if ca is not None:
        # caAuto sits in the geometry stage, after the look and exposure (graph v3 canonical order).
        operations.append({"id": "caAuto", "params": ca, "version": 1})
    if order is not None:
        operations = [operation for name in order for operation in operations if operation["id"] == name]
    return json.dumps({"acceptedArtifacts": [], "graphVersion": graph, "maskRoots": [], "operations": operations, "profileDependencies": [],
                       "providerConfig": {"decoderSelection": "providerDefault", "kind": "cameraRaw"}, "schemaVersion": 1,
                       "sourceAssetID": _ASSET}, sort_keys=True, separators=(",", ":")).encode()


class _Catalog:
    def __init__(self):
        self.db = sqlite3.connect(":memory:")
        self.db.executescript(SELF_TEST_SCHEMA)
        self.variant = uuid.uuid4().bytes
        self.db.execute("INSERT INTO variants VALUES (?, ?, NULL)", (self.variant, uuid.UUID(_ASSET).bytes))
        self.job = uuid.uuid4().bytes
        self.db.execute("INSERT INTO import_items VALUES (?, ?, 'imported')", (self.job, uuid.UUID(_ASSET).bytes))
        self.head = self.revision(None, _recipe(graph=1), graph=1)

    def second_photo(self, job=None):
        """Another imported photo (its own asset, variant and baseline); the catalog's cursor moves to it."""
        asset = uuid.uuid4().bytes
        self.variant = uuid.uuid4().bytes
        self.db.execute("INSERT INTO variants VALUES (?, ?, NULL)", (self.variant, asset))
        self.db.execute("INSERT INTO import_items VALUES (?, ?, 'imported')", (job or self.job, asset))
        identifier = uuid.uuid4().bytes
        self.db.execute("INSERT INTO revisions VALUES (?, ?, NULL, NULL, ?, 1)", (identifier, self.variant, _recipe(graph=1)))
        self.head = identifier

    def revision(self, command, recipe, graph=3, parent="head"):
        identifier = uuid.uuid4().bytes
        base = None if command is None and parent == "head" else (self.head if parent == "head" else parent)
        self.db.execute("INSERT INTO revisions VALUES (?, ?, ?, ?, ?, ?)", (identifier, self.variant, base, command, recipe, graph))
        return identifier

    def look_edit(self, look, name, recipe, label=None, step="choose", kind="edit.cameraLook"):
        command = uuid.uuid4().bytes
        intent = json.dumps({"action": "edit", "patch": {"setCameraLook": {"look": look, "name": name, "step": step}}}, sort_keys=True).encode()
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, intent))
        self.head = self.revision(command, recipe)
        self.db.execute("INSERT INTO history_events VALUES (?, ?, 'edit', ?)", (self.variant, command, label or LABEL_PREFIX + name))

    def batch_item(self, kind, recipe, batch=None, index=0):
        command = uuid.uuid4().bytes
        if batch is None:
            batch = uuid.uuid4().bytes
            self.db.execute("INSERT INTO batches(batch_id, kind) VALUES (?, ?)", (batch, kind))
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, b"{}"))
        before = self.head
        self.head = self.revision(command, recipe)
        self.db.execute("INSERT INTO batch_items VALUES (?, ?, ?, ?, ?)", (batch, index, command, before, self.head))
        self.last_batch = batch
        return before, self.head

    def batch_kept(self, kind):
        """A skipped or unchanged item: no revision; both of its revisions are the head."""
        batch, command = uuid.uuid4().bytes, uuid.uuid4().bytes
        self.db.execute("INSERT INTO batches(batch_id, kind) VALUES (?, ?)", (batch, kind))
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, b"{}"))
        self.db.execute("INSERT INTO batch_items VALUES (?, 0, ?, ?, ?)", (batch, command, self.head, self.head))

    def batch_move(self, kind, role, before, after):
        """A Library undo or redo of an applied item: its own batch row of the same kind; the head moves, no revision."""
        batch, command = uuid.uuid4().bytes, uuid.uuid4().bytes
        self.db.execute("INSERT INTO batches(batch_id, kind, role) VALUES (?, ?, ?)", (batch, kind, role))
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, "batch." + role, b"{}"))
        self.db.execute("INSERT INTO batch_items VALUES (?, 0, ?, ?, ?)", (batch, command, before, after))
        self.head = after

    def run(self, looks=None):
        report, facts = _Report(), {}

        class Args:
            pass
        arguments = Args()
        arguments.looks = looks
        verify_s18(self.db, report, facts, arguments)
        return report.results, facts


def self_test():
    outcomes = []

    def expect(name, results, failing):
        failed = sorted(identifier for identifier, (passed, _) in results.items() if not passed)
        ok = failed == sorted(failing)
        outcomes.append({"case": name, "failed": failed, "expected": sorted(failing), "result": "PASS" if ok else "FAIL"})

    def valid():
        catalog = _Catalog()
        before, after = catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK, lens=_LENS))      # the import-defaults step
        catalog.batch_move("develop.importDefaults", "undo", after, before)                                # Library undo of it (reverted)
        catalog.batch_move("develop.importDefaults", "redo", before, after)                                # and redo (reapplied)
        catalog.batch_kept("develop.cameraDefaults")                                                       # a skipped or unchanged item
        catalog.look_edit(None, "Apple native", _recipe(lens=_LENS))                                       # Profile: Apple native
        catalog.look_edit(_LOOK, "TEST LOOK A (synthetic)", _recipe(look=_LOOK, lens=_LENS))               # Profile: TEST LOOK A
        catalog.look_edit(None, "Apple native", _recipe(lens=_LENS), step="useNative")                     # Use Apple Native
        catalog.batch_item("develop.cameraDefaults", _recipe(look=_LOOK, lens=_LENS))                      # Apply Camera Default
        return catalog

    results, facts = valid().run()
    expect("valid history", results, [])
    if facts["s18CameraLook"] != {"revisionsWithLook": 3, "commands": 3, "defaultsItems": 2, "defaultsItemsWithNewLook": 2,
                                  "importDefaultsItems": 1, "distinctLooks": ["test.synthetic.a@1"]}:
        outcomes.append({"case": "valid history facts", "result": "FAIL", "facts": facts})

    for name, look in (("uppercase hash", dict(_LOOK, sha256="5E" * 32)), ("version 0", dict(_LOOK, version=0)),
                       ("extra key", {"look": _LOOK, "amount": 50}), ("empty params", {})):
        catalog = _Catalog()
        catalog.head = catalog.revision(uuid.uuid4().bytes, _recipe(look=look))
        expect(f"V180 {name}", catalog.run()[0], ["V180-look-operations"])
    catalog = _Catalog()
    catalog.head = catalog.revision(uuid.uuid4().bytes, _recipe(look=_LOOK, exposure=0.5, order=["exposure", "cameraLook"]))
    expect("V180 look after exposure", catalog.run()[0], ["V180-look-operations"])
    catalog = _Catalog()
    catalog.db.execute("UPDATE revisions SET recipe = ?, graph_version = 3 WHERE parent_revision IS NULL", (_recipe(look=_LOOK),))
    expect("V180 baseline with a look", catalog.run()[0], ["V180-look-operations"])
    catalog = _Catalog()
    catalog.db.execute("INSERT INTO recovery_checkpoints VALUES (?, ?)", (uuid.uuid4().bytes, _recipe(look={"look": "example"})))
    expect("V180 checkpoint with a bad look", catalog.run()[0], ["V180-look-operations"])

    catalog = _Catalog()
    catalog.look_edit(_LOOK, "TEST LOOK A (synthetic)", _recipe())
    expect("V181 intent's look not written", catalog.run()[0], ["V181-look-commands"])
    catalog = _Catalog()
    catalog.look_edit(_LOOK, "TEST LOOK A (synthetic)", _recipe(look=_LOOK), label="Profile")
    expect("V181 wrong label", catalog.run()[0], ["V181-look-commands"])
    catalog = _Catalog()
    catalog.look_edit(_LOOK, "TEST LOOK A (synthetic)", _recipe(look=_LOOK, exposure=0.5))
    expect("V181 another operation changed", catalog.run()[0], ["V181-look-commands"])
    catalog = _Catalog()
    catalog.look_edit(_LOOK, "TEST LOOK A (synthetic)", _recipe(look=_LOOK), step="useNative")
    expect("V181 useNative with a look", catalog.run()[0], ["V181-look-commands"])

    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK, exposure=0.5))
    expect("V182 defaults changed exposure", catalog.run()[0], ["V182-look-defaults"])
    catalog = _Catalog()
    catalog.batch_item("develop.cameraDefaults", _recipe(look=_LOOK, lens=_LENS))
    expect("V182 camera default changed the lens", catalog.run()[0], ["V182-look-defaults"])
    catalog = valid()
    catalog.batch_item("develop.cameraDefaults", _recipe(lens=_LENS))
    expect("V182 a defaults item removed the look", catalog.run()[0], ["V182-look-defaults"])
    # A catalog without any look passes V180-V185 (they are "every … is valid" rules): its facts say so, and a
    # hook must read them before it counts the checks as evidence.
    results, facts = _Catalog().run()
    expect("no look at all (vacuous)", results, [])
    if facts["s18CameraLook"] != {"revisionsWithLook": 0, "commands": 0, "defaultsItems": 0, "defaultsItemsWithNewLook": 0,
                                  "importDefaultsItems": 0, "distinctLooks": []}:
        outcomes.append({"case": "vacuous facts", "result": "FAIL", "facts": facts})

    # V185: the import-defaults step is applied once, on the baseline, to the photos of one import job.
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK))
    batch = catalog.last_batch
    catalog.second_photo()
    catalog.batch_item("develop.importDefaults", _recipe(lens=_LENS), batch=batch, index=1)
    expect("V185 two photos of one import job in one batch", catalog.run()[0], [])
    # Batch B1-J: the batch's one step also switches Remove Chromatic Aberration on (pending) with the lens part.
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK, lens=_LENS, ca={"enabled": True, "resolved": None}))
    expect("V182 import defaults: look, lens and Remove Chromatic Aberration on", catalog.run()[0], [])
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK, ca={"enabled": False, "resolved": None}))
    expect("V182 import defaults wrote caAuto off", catalog.run()[0], ["V182-look-defaults"])
    catalog = _Catalog()
    catalog.batch_item("develop.cameraDefaults", _recipe(look=_LOOK, ca={"enabled": True, "resolved": None}))
    expect("V182 a camera default switched caAuto on", catalog.run()[0], ["V182-look-defaults"])
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK))
    catalog.look_edit(None, "Apple native", _recipe())                                                  # the user removed the default
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK))                                   # ... and it was applied again
    expect("V185 a removed default applied again", catalog.run()[0], ["V185-import-defaults-scope"])
    catalog = _Catalog()
    catalog.look_edit(_LOOK, "TEST LOOK A (synthetic)", _recipe(look=_LOOK))                            # edited before the step
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK, lens=_LENS))
    expect("V185 applied to a photo that was already edited", catalog.run()[0], ["V185-import-defaults-scope"])
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK))
    batch = catalog.last_batch
    catalog.second_photo(job=uuid.uuid4().bytes)
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK), batch=batch, index=1)
    expect("V185 one batch over two import jobs", catalog.run()[0], ["V185-import-defaults-scope"])
    catalog = _Catalog()
    catalog.db.execute("UPDATE import_items SET state = 'alreadyImported', asset_id = NULL")
    catalog.batch_item("develop.importDefaults", _recipe(look=_LOOK))
    expect("V185 a photo no import job added", catalog.run()[0], ["V185-import-defaults-scope"])

    catalog = _Catalog()
    catalog.head = catalog.revision(uuid.uuid4().bytes, _recipe(look=dict(_LOOK, id="adobe-standard")))
    expect("V183 Adobe name as a look id", catalog.run()[0], ["V183-look-no-vendor-profile"])
    catalog = _Catalog()
    catalog.head = catalog.revision(uuid.uuid4().bytes, _recipe(look=dict(_LOOK, id="canon-eos-r7.dcp")))
    expect("V183 profile file as a look id", catalog.run()[0], ["V183-look-no-vendor-profile"])
    catalog = _Catalog()
    catalog.head = catalog.revision(uuid.uuid4().bytes, _recipe(look=dict(_LOOK, id="/tmp/look")))
    expect("V183 path as a look id", catalog.run()[0], ["V180-look-operations", "V183-look-no-vendor-profile"])

    catalog = valid()
    catalog.look_edit(None, "Apple native", _recipe(lens=_LENS))
    catalog.look_edit(dict(_LOOK, sha256="6f" * 32), "TEST LOOK A (synthetic)", _recipe(look=dict(_LOOK, sha256="6f" * 32), lens=_LENS))
    expect("V184 one look with two hashes", catalog.run()[0], ["V184-look-identity"])

    failed = [outcome for outcome in outcomes if outcome["result"] != "PASS"]
    print(json.dumps({"cases": len(outcomes), "failed": failed, "result": "FAIL" if failed else "PASS"}, indent=1, sort_keys=True))
    return 1 if failed else 0


if __name__ == "__main__":
    if "--self-test" in sys.argv:
        sys.exit(self_test())
    print(__doc__)
    sys.exit(2)
