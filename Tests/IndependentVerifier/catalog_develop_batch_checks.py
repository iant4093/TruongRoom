"""S20a checks of the independent catalog verifier (V100, V101, V109). Standard library only.

Imported by verify_catalog.py for schema-4 and later packages (S20a adds no migration: develop
batches use the S05a `batches`, `batch_items` and `library_undo_entries` tables). Written from the
S20 brief (sections 2.1–2.5) and ADR-051, not from the Swift code: everything is derived from the
catalog bytes, read-only, and nothing trusts an app status.

A develop batch is a `batches` row of kind `develop.paste`, `develop.pastePrevious`,
`develop.sync`, `develop.reset`, `develop.autoTone` or (S22b) `develop.resetToDefaults`, role `apply`, field `settings`. Its `value`
is sorted-key JSON `{"items": [row IDs, sorted], "source": {"kind": "revision" | "baseline" |
"auto" | "defaults", ...}}`. Each chunk is one command of the batch's kind whose intent names the batch, the
rows, the source and the chunk's targets `{index, variant, baseRevision, expectedGeneration,
newRevisionID}`, and whose result records each item's status, revisions, recipe hash and reason.

- V100 the merge oracle. For every item, the documented merge (brief 2.2) is re-applied here from
  the frozen source to the item's `before` recipe with the independent strict parser (V33):
    * source: the batch's source revision (paste, paste from previous, sync); the variant's own
      first revision (reset); for Auto Tone the labeled UI-test double's rule (Exposure from the
      photo's ID) when the batch names it, otherwise only the "nothing else changed" half is
      checked and the provider is listed as not replayed here;
    * `applied`: every checked row's fields equal the source's; every unchecked row's fields, the
      accepted artifacts and the asset are the `before` recipe's; the decoder pin is the `before`
      recipe's when it had one, else some pin (the photo's own inspection); the result's recipe
      hash is the after revision's `recipe_hash` = SHA-256 of its bytes, and differs from before;
    * `unchanged`: the checked rows already had the source's values;
    * `skipped` / `conflict`: the reason is a known token and is plausible where the catalog can
      tell (`decoderUnresolved` only on an unpinned photo, `noBaseline` only without a baseline,
      `changedSince` only on a photo that has more than its import baseline).
  A checked row this oracle does not know is a failure unless the result notes it as
  `<row>:unknownItem` (so a new settings row cannot pass unverified).
- V101 develop batches and chunks: kind/role/field/value domains; the value equals every chunk
  intent's rows and source; chunk indices are within the batch's chunk count and each chunk's
  items are exactly its intent's targets in order; an applied item is a child of its before
  created by the item's command through one `edit` history event with the intent's label; an
  unchanged, skipped or conflict item made no revision and no event; the command's recorded result
  equals the stored items (status, revisions, reason, recipe hash); an applied batch is on the
  Library lists per the replay (V48). Every develop batch commits chunk by chunk with the user's
  own commands between its chunks, so a batch that was stopped (a quit, a kill, a discarded save
  failure) holds a prefix of its targets; a streamed batch (`develop.autoTone`) has one target
  per chunk. A target whose settings the user changed after the command was issued is a
  `conflict` (`changedSince`): it made no revision (checked here) and its later edit is its head.
- V109 a develop batch never touches flags, ratings or labels (and, when the schema has it, the
  descriptive metadata hash), accepted-artifact rows, an existing decoder pin, or the owning asset.

INT-2 (orchestrator decision 2026-10-03, rehearsal item 8): S16's Library ⌘[ / ⌘] and Photo ▸ Flip
are develop batches of kind `develop.rotateLeft`, `develop.rotateRight`, `develop.flipHorizontal`
or `develop.flipVertical` with `source = {"kind": "relative"}` and the one row
`crop.orientation`. V100 replays them with the S16 grid oracle (catalog_geometry_checks.turned):
an applied item's crop is its before crop turned or flipped relative to itself (rectangle and angle
untouched) and every other operation is unchanged; an unchanged item is impossible (a turn always
changes the orientation). Everything else (V101, V109, conflicts, Library undo per item) is the
same as for the other develop batches. An applied item of a rendered source (S19d-1) is never
pinned: V109's pin rule exempts it.
"""

import hashlib
import json
import re
import uuid

import catalog_geometry_checks as geometry
from catalog_history_checks import INT2_TURN_KINDS, SETTINGS_BATCH_KINDS, RecipeError, derived_grain_seed, neutral_baseline, parse_crop, parse_recipe
from catalog_history_checks import FIXED_GRAIN_SEED
from catalog_history_checks import GRAIN_FIXED_SEED_VERSIONS, operation_versions, version_rule_operations

# Batch B1-H: the settings batches only (S17b's lens batches are V173's, catalog_lens_checks.py).
KINDS = SETTINGS_BATCH_KINDS
STREAMED = {"develop.autoTone"}
FIELD = "settings"
SOURCE_KINDS = {"develop.paste": "revision", "develop.pastePrevious": "revision", "develop.sync": "revision",
                "develop.reset": "baseline", "develop.autoTone": "auto", **{kind: "relative" for kind in INT2_TURN_KINDS},
                # S22b Reset to Defaults: each target's neutral recipe (ADR-049.3).
                "develop.resetToDefaults": "defaults"}
# INT-2: the relative patch of each Library turn kind, in the edit.geometry intent shape the S16 oracle reads.
TURN_PATCHES = {"develop.rotateLeft": {"rotateQuarter": {"turns": -1}}, "develop.rotateRight": {"rotateQuarter": {"turns": 1}},
                "develop.flipHorizontal": {"flip": {"axis": "horizontal"}}, "develop.flipVertical": {"flip": {"axis": "vertical"}}}
TURN_ROW = "crop.orientation"
STATUSES = {"applied", "unchanged", "skipped", "conflict"}
REASONS = {"destinationUnreadable", "destinationNeedsNewerBuild", "sourceUnreadable", "sourceNeedsNewerBuild", "notApplicable",
           "needsProcessUpdate", "decoderUnresolved", "noBaseline", "autoUnavailable", "cancelled", "changedSince", "encodingRejected"}
CONFLICT_REASONS = {"changedSince"}
TOKEN = re.compile(r"^[\x21-\x7e]{1,64}$")
# The settings rows this oracle can replay: row ID -> the parsed-recipe fields it assigns
# (catalog_history_checks.parse_recipe keys; "a.b" is member b of a, an absent operation reading as
# its defaults). A slice that adds a row adds it here (INT-3: every Beta 1 row, written from the
# S20 brief 2.1 checklist and the operator sheets, not from the Swift registry).
ITEM_FIELDS = {
    "basicTone.exposure": ["hundredths"],
    "basicTone.contrast": ["tone.contrast"], "basicTone.highlights": ["tone.highlights"], "basicTone.shadows": ["tone.shadows"],
    "basicTone.whites": ["tone.whites"], "basicTone.blacks": ["tone.blacks"],
    "whiteBalance": ["whiteBalance"],
    "treatment": ["mixer.mode"],
    "color.adjustments": ["mixer.hue", "mixer.saturation", "mixer.luminance", "mixer.gray"],
    "color.saturation": ["presence.saturation"], "color.vibrance": ["presence.vibrance"],
    "toneCurve": ["curve"],
    "clarity": ["detailBand.clarity"], "texture": ["detailBand.texture"],
    # ADR-130: Dehaze, a row of its own (the amount; None is no operation, as the recipe parser reads it).
    "dehaze": ["dehaze"],
    "colorGrading": ["grade"],
    "sharpening": ["sharpen"],
    "noiseReduction.luminance": ["noiseReduction.luminance", "noiseReduction.luminanceDetail", "noiseReduction.luminanceContrast"],
    "noiseReduction.color": ["noiseReduction.color", "noiseReduction.colorDetail", "noiseReduction.colorSmoothness"],
    "transform": ["perspective"],
    "effects.postCropVignetting": ["vignette"],
    "effects.grain": ["grain.amount", "grain.size", "grain.roughness"],
    "crop": ["crop"],
    # Batch B1-H (S17b, S17c; S17 brief section 5 "Copy/Sync: a Lens Corrections category"). The profile row's
    # switch and amounts are replayed exactly. Its assignment (profile, resolved terms, selection, shot) is NOT a
    # field of this table: a hand-chosen assignment is re-resolved for each destination by the app's lens resolver,
    # which this oracle cannot replay; LENS_ASSIGNMENT below checks what it can (the same photo takes its own
    # assignment exactly; an Auto source leaves the destination's). Remove Chromatic Aberration copies the switch
    # only (each photo keeps its own estimate).
    "lens.profileCorrections": ["lensProfile.enable", "lensProfile.scales"],
    "lens.chromaticAberration": ["caAuto.enabled"],
    "lens.manualDistortion": ["lensManual.distortion"],
    "lens.vignetting": ["lensManual.amount", "lensManual.midpoint"],
    # Batch B1-J (S18b; lease 12 — the row was missing, so every paste with the Profile row failed V100): the camera
    # look reference is copied whole ({id, sha256, version} or absent = Apple native). A destination it does not apply
    # to keeps its own profile and the item carries a `profile.cameraLook:<reason>` note (APPLICABILITY_REASONS).
    "profile.cameraLook": ["cameraLook"],
}
# The members of a lensProfile operation that are its assignment.
LENS_ASSIGNMENT = ("profile", "resolved", "selection", "shot")
# Rows whose change may refit a crop whose Constrain flag is on (S16b, ADR-067; batch B1-H: a copied or reset
# Transform or lens distortion refits it with the destination's own source size). The refitted rectangle itself is
# V157's rule (inside the frame); here a changed crop is then not "an unchecked row that changed".
CROP_REFITTING_ROWS = {"transform", "lens.profileCorrections", "lens.manualDistortion"}
# What an absent operation reads as when a row names one of its members.
FIELD_DEFAULTS = {
    "detailBand": {"clarity": 0, "texture": 0},
    "noiseReduction": {"luminance": 0, "luminanceDetail": 50, "luminanceContrast": 0, "color": 25, "colorDetail": 50, "colorSmoothness": 50},
    "sharpen": {"amount": 0, "radiusTenths": 10, "detail": 25, "masking": 0},
    "lensProfile": {"enable": False, "scales": {"distortion": 100, "tca": 100, "vignetting": 100}, "profile": None, "resolved": None,
                    "selection": {"mode": "auto", "ruleID": None}},
    "lensManual": {"distortion": 0, "amount": 0, "midpoint": 50},
    "caAuto": {"enabled": False},
}
# Notes a merge may leave on a row it did not apply (the row's fields then stay the before recipe's).
APPLICABILITY_REASONS = {"rawOnly", "luminanceDecoder", "lensProfileRawOnly",
                         # S18b (CameraLookInapplicableReason tokens; CameraDefaultDecision.lookUnavailableReason).
                         "profileRawOnly", "profileOtherCamera", "profileCameraUnknown", "profileOtherProvider",
                         "cameraLookUnavailable"}


def tone_version_item_problems(before_recipe, after_recipe):
    """ADR-140 (PLAN 6.3, ADR-140 item 10 Q5): a settings batch keeps the destination's recorded version of every
    postCropVignette / toneCurve operation the destination already has, whether its row was checked or not (the
    values' `with` path); an operation the destination did not have is new and records an allowed version (whether it
    is the current one is V-A140-1's creation rule, catalog_history_checks.tone_version_problems). ADR-144 (PLAN §4
    "Copy/Paste/Sync/presets", ruling Q5 for Auto Tone): with ProcessBump2 on, the same for presence, basicTone and
    grain; `develop.autoTone` keeps an existing basicTone's version too."""
    was, now = operation_versions(before_recipe), operation_versions(after_recipe)
    rules = version_rule_operations()
    problems = []
    for name, version in sorted(now.items()):
        if name in was and version != was[name]:
            problems.append(f"{name} version changed from {was[name]} to {version} (the destination keeps its version)")
        elif name not in was and version not in rules[name][0]:
            problems.append(f"a copied {name} records version {version}")
    return problems


def field_value(parsed, spec):
    """The value of a field spec ("hundredths", "tone.contrast", "noiseReduction.color") in a parse_recipe dict."""
    head, _, member = spec.partition(".")
    value = parsed.get(head)
    if not member:
        return value
    if value is None:
        value = FIELD_DEFAULTS.get(head, {})
    return value.get(member) if isinstance(value, dict) else None
# The labeled UI-test Auto double (never a real Auto Tone): Exposure from the photo's own ID.
TEST_AUTO_PROVIDER = "uitest-auto/1"


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def to_bytes(text):
    try:
        return uuid.UUID(str(text)).bytes
    except (ValueError, TypeError):
        return None


def parse_json(blob):
    try:
        value = json.loads(blob.decode("utf-8") if isinstance(blob, (bytes, bytearray)) else blob)
        return value if isinstance(value, dict) else {}
    except (ValueError, UnicodeDecodeError, AttributeError):
        return {}


def test_auto_hundredths(variant):
    """The UI-test Auto double's exposure for a photo: ((last ID byte mod 41) − 20) × 5 hundredths."""
    return (variant[15] % 41 - 20) * 5


def turned_crop(before_recipe, kind):
    """INT-2: the parsed crop (parse_crop form, None at identity) a Library turn of `kind` gives a recipe."""
    params, _ = geometry.operations_of(before_recipe)
    expected = geometry.turned(params, TURN_PATCHES[kind])
    return None if expected is None else parse_crop(expected)


def verify_s20a(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    batches = {}
    for batch, kind, role, field, value, source, scope, target_count, chunk_count, first_sequence, label in rows(
            "SELECT batch_id, kind, role, field, value, source_batch, scope, target_count, chunk_count, first_sequence, label FROM batches"):
        if kind in KINDS and role == "apply":
            batches[batch] = {"kind": kind, "field": field, "value": value, "source": source, "scope": scope, "targetCount": target_count,
                              "chunkCount": chunk_count, "firstSequence": first_sequence, "label": label}
    owners = {variant: hexid(asset) for variant, asset in rows("SELECT variant_id, asset_id FROM variants")}
    revision_columns = [row[1] for row in rows("PRAGMA table_info(revisions)")]
    descriptive = ", descriptive_hash" if "descriptive_hash" in revision_columns else ""
    revisions = {}
    for row in rows(f"SELECT revision_id, variant_id, parent_revision, command_id, recipe, recipe_hash, pick, rating, color_label{descriptive} FROM revisions"):
        revisions[row[0]] = {"variant": row[1], "parent": row[2], "command": row[3], "recipe": row[4], "hash": row[5], "meta": tuple(row[6:])}
    baselines = {}
    revision_counts = {}
    for revision, info in revisions.items():
        revision_counts[info["variant"]] = revision_counts.get(info["variant"], 0) + 1
        if info["parent"] is None:
            baselines.setdefault(info["variant"], []).append(revision)
    # The Reset target of a photo. With S20c's `variants.baseline_revision` (schema 10) it is that
    # revision: a master's import baseline, and for a virtual copy its master's baseline (a copy's own
    # first revision carries the settings it was copied with). Without the column it is the
    # variant's one parentless revision.
    variant_columns = [row[1] for row in rows("PRAGMA table_info(variants)")]
    if "baseline_revision" in variant_columns:
        reset_targets = {variant: [baseline] if baseline in revisions else []
                         for variant, baseline in rows("SELECT variant_id, baseline_revision FROM variants")}
    else:
        reset_targets = baselines
    # ADR-083 item 4 (batch B1-H): Reset returns to the state after the photo's recorded import-defaults step when
    # it has one that still stands, otherwise to its import baseline. Written from the ADR, not from the app's
    # query: the step of a Reset target (a baseline revision) is the after-revision of the first applied item, in
    # batch order, of an apply-role `develop.importDefaults` batch made on that baseline's import state, unless the newest Library
    # undo/redo of that batch for that photo is an undo.
    import_defaults = {}
    parents = dict(rows("SELECT revision_id, parent_revision FROM revisions"))
    reset_roots = {revision for revision, parent in parents.items() if parent is None}
    for batch, variant, before_id, after_id in rows(
            "SELECT i.batch_id, i.variant_id, i.before_revision, i.after_revision FROM batch_items i JOIN batches b ON b.batch_id = i.batch_id "
            "WHERE b.kind = 'develop.importDefaults' AND b.role = 'apply' AND i.status = 'applied' ORDER BY b.first_sequence"):
        moves = rows("SELECT m.status FROM batch_items m JOIN batches u ON u.batch_id = m.batch_id WHERE u.source_batch = ? "
                     "AND u.role IN ('undo', 'redo') AND m.variant_id = ? AND m.status IN ('reverted', 'reapplied') "
                     "ORDER BY u.first_sequence DESC LIMIT 1", batch, variant)
        # Orchestrator decision 4: the step is made on the photo's import state, which may be a revision after the
        # baseline (the import's own preset or metadata step); the Reset target it belongs to is the baseline that
        # revision descends from (followed through the parents, written from the decision).
        target = before_id
        for _ in range(8):
            if target in reset_roots:
                break
            parent = parents.get(target)
            if parent is None:
                break
            target = parent
        if (not moves or moves[0][0] == "reapplied") and target not in import_defaults:
            import_defaults[target] = after_id
    artifacts = {}
    for revision, artifact, role in rows("SELECT revision_id, artifact_hash, role FROM revision_artifacts"):
        artifacts.setdefault(revision, set()).add((artifact, role))
    events = {}
    for variant, command, action, before, after, label in rows(
            "SELECT variant_id, command_id, action, before_revision, after_revision, label FROM history_events"):
        events.setdefault((variant, command), []).append((action, before, after, label))
    commands = {}
    for command, sequence, kind, intent, result in rows("SELECT command_id, sequence, kind, intent, result FROM commands"):
        if kind in KINDS:
            commands[command] = {"sequence": sequence, "kind": kind, "intent": parse_json(intent), "result": parse_json(result)}
    items = {}
    for batch, index, variant, command, expected, before, after, status in rows(
            "SELECT batch_id, item_index, variant_id, command_id, expected_generation, before_revision, after_revision, status FROM batch_items"):
        if batch in batches:
            items.setdefault(batch, []).append({"index": index, "variant": variant, "command": command, "expected": expected, "before": before,
                                                "after": after, "status": status})
    # Rehearsal: the generic Library list (v4): batches are entry_kind 'batch'.
    undo_lists = {batch for (batch,) in rows("SELECT entry_id FROM library_undo_entries WHERE entry_kind = 'batch'")}

    parsed_cache = {}

    def parsed(revision):
        """The revision's recipe under the independent strict parser, or a RecipeError."""
        if revision not in parsed_cache:
            info = revisions.get(revision)
            try:
                if info is None:
                    raise RecipeError("revision missing")
                parsed_cache[revision] = parse_recipe(info["recipe"], owners.get(info["variant"]))
            except RecipeError as error:
                parsed_cache[revision] = error
        return parsed_cache[revision]

    oracle_problems = []      # V100
    structure_problems = []   # V101
    untouched_problems = []   # V109
    counts = {}
    unreplayed_providers = {}
    partial = []
    checked_items = 0

    # Commands of a develop kind whose batch row is missing (a chunk without its batch).
    for command, info in commands.items():
        batch = to_bytes(info["intent"].get("batchID"))
        if batch not in batches:
            structure_problems.append({"command": hexid(command), "problem": "a develop chunk command without its batch row"})

    for batch, info in sorted(batches.items(), key=lambda pair: pair[1]["firstSequence"]):
        bid = hexid(batch)
        value = parse_json(info["value"])
        row_ids = value.get("items")
        source = value.get("source") if isinstance(value.get("source"), dict) else {}
        problems = []
        if info["field"] != FIELD:
            problems.append(f"field {info['field']!r} is not 'settings'")
        if not isinstance(row_ids, list) or not row_ids or row_ids != sorted(set(row_ids)) \
                or not all(isinstance(r, str) and TOKEN.match(r) for r in row_ids):
            problems.append("value.items is not a sorted list of distinct row tokens")
            row_ids = []
        if json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False) != info["value"]:
            problems.append("value is not sorted-key compact JSON")
        if source.get("kind") != SOURCE_KINDS[info["kind"]]:
            problems.append(f"source kind {source.get('kind')!r} does not fit {info['kind']}")
        source_revision = None
        if source.get("kind") == "revision":
            source_revision = to_bytes(source.get("revision"))
            stored = revisions.get(source_revision)
            if stored is None or stored["variant"] != to_bytes(source.get("variant")) or stored["hash"].hex() != source.get("recipeHash"):
                problems.append("the source revision, its photo or its recipe hash differs from the catalog")
        if source.get("kind") == "auto" and not (isinstance(source.get("provider"), str) and TOKEN.match(source["provider"])):
            problems.append("an Auto batch does not name its provider")
        if info["kind"] in INT2_TURN_KINDS and (row_ids != [TURN_ROW] or set(source) != {"kind"}):
            problems.append("a Library turn batch is not exactly the crop.orientation row with a bare relative source")
        streamed = info["kind"] in STREAMED
        entries = sorted(items.get(batch, []), key=lambda item: item["index"])
        if not entries:
            problems.append("a develop batch without items")
        if [item["index"] for item in entries] != list(range(len(entries))) or len(entries) > info["targetCount"]:
            problems.append("item indices are not contiguous from 0 within the target count")
        if len(entries) < info["targetCount"]:
            partial.append({"batch": bid, "kind": info["kind"], "items": len(entries), "targets": info["targetCount"]})
        if streamed and info["chunkCount"] != info["targetCount"]:
            problems.append("a streamed batch does not have one chunk per target")
        if batch not in undo_lists:
            # Allowed only when a later applied batch cleared it from the redo list (V48 replays that).
            facts.setdefault("s20aBatchesOffLists", []).append(bid)
        for problem in problems:
            structure_problems.append({"batch": bid, "problem": problem})

        source_parsed = parsed(source_revision) if source_revision is not None else None
        if isinstance(source_parsed, RecipeError):
            oracle_problems.append({"batch": bid, "problem": f"the source recipe fails the strict parser: {source_parsed}"})
            source_parsed = None
        # INT-2's recorded row `crop.orientation` is known only in a Library turn batch (it is not a
        # checklist row and assigns no field: the turn branch below replays it with the S16 grid
        # oracle); INT-3's checklist row `crop` is the whole crop operation.
        relative = info["kind"] in INT2_TURN_KINDS
        known_rows = [r for r in row_ids if r in ITEM_FIELDS or (relative and r == TURN_ROW)]
        unknown_rows = [r for r in row_ids if r not in known_rows]
        all_fields = sorted({field for fields in ITEM_FIELDS.values() for field in fields})

        # Chunks: each chunk command's intent against the batch and its own items.
        by_command = {}
        for item in entries:
            by_command.setdefault(item["command"], []).append(item)
        if len(by_command) > info["chunkCount"]:
            structure_problems.append({"batch": bid, "problem": "more chunk commands than the batch's chunk count"})
        first = min(by_command, key=lambda c: commands.get(c, {"sequence": 1 << 62})["sequence"]) if by_command else None
        if first is not None and commands.get(first, {}).get("sequence") != info["firstSequence"]:
            structure_problems.append({"batch": bid, "problem": "first_sequence is not the first chunk command's"})
        seen_chunks = set()
        for command, chunk_items in by_command.items():
            recorded = commands.get(command)
            if recorded is None or recorded["kind"] != info["kind"]:
                structure_problems.append({"batch": bid, "command": hexid(command), "problem": "items committed by a command of another kind"})
                continue
            intent, result = recorded["intent"], recorded["result"]
            chunk = intent.get("chunk") if isinstance(intent.get("chunk"), dict) else {}
            chunk_problems = []
            if to_bytes(intent.get("batchID")) != batch or intent.get("action") != info["kind"]:
                chunk_problems.append("intent names another batch or kind")
            if intent.get("items") != row_ids or intent.get("source") != source or intent.get("targetCount") != info["targetCount"] \
                    or intent.get("label") != info["label"] or intent.get("scope") != info["scope"]:
                chunk_problems.append("intent rows, source, scope, label or target count differ from the batch")
            if chunk.get("count") != info["chunkCount"] or type(chunk.get("index")) is not int \
                    or not 0 <= chunk.get("index", -1) < info["chunkCount"] or chunk.get("index") in seen_chunks:
                chunk_problems.append("chunk index outside the batch, or repeated")
            seen_chunks.add(chunk.get("index"))
            targets = intent.get("targets") if isinstance(intent.get("targets"), list) else []
            stored_targets = [(item["index"], hexid(item["variant"]), hexid(item["before"]), item["expected"]) for item in chunk_items]
            intended = [(t.get("index"), t.get("variant"), t.get("baseRevision"), t.get("expectedGeneration")) for t in targets if isinstance(t, dict)]
            if stored_targets != intended:
                chunk_problems.append("the chunk's items are not its intent's targets in order (frozen targets, bases, generations)")
            if streamed and len(chunk_items) != 1:
                chunk_problems.append("a streamed chunk has more than one item")
            if result.get("sequence") != recorded["sequence"] or to_bytes(result.get("batchID")) != batch \
                    or result.get("chunkIndex") != chunk.get("index"):
                chunk_problems.append("the recorded result names another sequence, batch or chunk")
            new_ids = {t.get("index"): t.get("newRevisionID") for t in targets if isinstance(t, dict)}
            outcomes = {entry.get("itemIndex"): entry for entry in result.get("items", []) if isinstance(entry, dict)}
            created = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
            if created != sum(1 for item in chunk_items if item["status"] == "applied"):
                chunk_problems.append(f"the chunk created {created} revisions for its applied items")
            for problem in chunk_problems:
                structure_problems.append({"batch": bid, "command": hexid(command), "problem": problem})

            for item in chunk_items:
                checked_items += 1
                counts[item["status"]] = counts.get(item["status"], 0) + 1
                where = {"batch": bid, "item": item["index"], "photo": hexid(item["variant"])}
                outcome = outcomes.get(item["index"], {})
                before, after = revisions.get(item["before"]), revisions.get(item["after"])
                item_events = events.get((item["variant"], command), [])
                reason = outcome.get("reason")
                notes = outcome.get("notes") if isinstance(outcome.get("notes"), list) else []
                # V101: the item against its command's result, its revisions and its history event.
                problem = None
                if item["status"] not in STATUSES:
                    problem = f"status {item['status']} in a develop batch"
                elif before is None or after is None or before["variant"] != item["variant"] or after["variant"] != item["variant"]:
                    problem = "before/after revision of another photo"
                elif outcome.get("status") != item["status"] or outcome.get("variantID") != hexid(item["variant"]) \
                        or outcome.get("beforeRevision") != hexid(item["before"]) or outcome.get("afterRevision") != hexid(item["after"]):
                    problem = "differs from its command's recorded result"
                elif item["status"] == "applied":
                    if after["parent"] != item["before"] or after["command"] != command or new_ids.get(item["index"]) != hexid(item["after"]) \
                            or item_events != [("edit", item["before"], item["after"], intent.get("eventLabel"))]:
                        problem = "an applied item is not one `edit` child of its before with the intent's label and pre-assigned ID"
                    elif outcome.get("recipeHash") != after["hash"].hex() or reason is not None:
                        problem = "an applied item's recorded recipe hash is not its new revision's (or it carries a reason)"
                    elif outcome.get("generation") != item["expected"] + 1:
                        problem = "an applied item did not advance the generation by one"
                elif item["before"] != item["after"] or item_events:
                    problem = f"{item['status']} item moved a head or recorded an event"
                elif outcome.get("generation") != item["expected"] or outcome.get("recipeHash") is not None:
                    problem = f"{item['status']} item changed the generation or records a recipe hash"
                elif item["status"] == "unchanged" and reason is not None:
                    problem = "an unchanged item carries a reason"
                elif item["status"] == "skipped" and reason not in REASONS:
                    problem = f"skipped without a known reason ({reason!r})"
                elif item["status"] == "conflict" and reason not in CONFLICT_REASONS:
                    problem = f"conflict without a known reason ({reason!r})"
                if problem:
                    structure_problems.append(dict(where, problem=problem))
                    continue

                # V109: what a develop batch may never touch.
                if item["status"] == "applied":
                    untouched = []
                    if after["meta"] != before["meta"]:
                        untouched.append("flag, rating, label or descriptive metadata changed")
                    if artifacts.get(item["before"], set()) != artifacts.get(item["after"], set()):
                        untouched.append("accepted-artifact rows changed")
                    old, new = parsed(item["before"]), parsed(item["after"])
                    if not isinstance(old, RecipeError) and not isinstance(new, RecipeError):
                        if old["artifacts"] != new["artifacts"]:
                            untouched.append("the recipe's accepted artifacts changed")
                        if old["pinned"] and (not new["pinned"] or new["decoder"] != old["decoder"]):
                            untouched.append("an existing decoder pin changed")
                        # A rendered (JPEG/HEIC/TIFF/PNG) photo has no RAW decoder to pin (S19d-1, ADR-047).
                        if not new["pinned"] and not new["rendered"]:
                            untouched.append("an edit revision without a decoder pin (D4-2)")
                    for text in untouched:
                        untouched_problems.append(dict(where, problem=text))

                # V100: the merge oracle.
                noted_unknown = {n.split(":", 1)[0] for n in notes if isinstance(n, str) and n.endswith(":unknownItem")}
                # INT-3: a row noted as not applying to this photo (a rendered file, a decoder) keeps the before values.
                noted_rows = {n.split(":", 1)[0] for n in notes if isinstance(n, str) and n.split(":", 1)[-1] in APPLICABILITY_REASONS}
                bad_notes = [n for n in notes if isinstance(n, str) and ":" in n and n.split(":", 1)[0] not in row_ids]
                if bad_notes:
                    oracle_problems.append(dict(where, problem=f"notes name rows the batch did not check: {bad_notes}"))
                item_fields = sorted({field for r in known_rows if r not in noted_rows for field in ITEM_FIELDS.get(r, [])})
                applied_rows = {r for r in known_rows if r not in noted_rows}
                unverifiable = [r for r in unknown_rows if r not in noted_unknown]
                if unverifiable and item["status"] in ("applied", "unchanged"):
                    oracle_problems.append(dict(where, problem=f"rows this oracle cannot replay and the result does not note as unknown: {unverifiable}"))
                    continue
                old = parsed(item["before"])
                if item["status"] in ("skipped", "conflict"):
                    if reason == "decoderUnresolved" and not isinstance(old, RecipeError) and old["pinned"]:
                        oracle_problems.append(dict(where, problem="decoderUnresolved on a photo that already has a decoder pin"))
                    if reason == "noBaseline" and len(reset_targets.get(item["variant"], [])) == 1:
                        oracle_problems.append(dict(where, problem="noBaseline on a photo that has an import baseline"))
                    if reason in ("destinationUnreadable", "destinationNeedsNewerBuild") and not isinstance(old, RecipeError):
                        oracle_problems.append(dict(where, problem=f"{reason} on a recipe the strict parser accepts"))
                    if reason == "changedSince" and revision_counts.get(item["variant"], 0) <= 1:
                        oracle_problems.append(dict(where, problem="changedSince on a photo that has only its import baseline"))
                    if reason == "notApplicable" and known_rows:
                        oracle_problems.append(dict(where, problem="notApplicable although the batch has a row that applies to every photo"))
                    continue
                if isinstance(old, RecipeError):
                    oracle_problems.append(dict(where, problem=f"{item['status']} on a recipe the strict parser rejects: {old}"))
                    continue
                if relative:
                    # INT-2: the S16 grid oracle on the before recipe's own crop; nothing else may change
                    # (the graph version may be upgraded and an unpinned photo pinned, as by any edit).
                    new = parsed(item["after"])
                    if isinstance(new, RecipeError):
                        oracle_problems.append(dict(where, problem=f"the after recipe fails the strict parser: {new}"))
                        continue
                    differences = []
                    if item["status"] != "applied":
                        differences.append("a turn or flip is never unchanged")
                    else:
                        try:
                            expected_crop = turned_crop(before["recipe"], info["kind"])
                        except RecipeError as error:
                            expected_crop = error
                        if new["crop"] != expected_crop:
                            differences.append(f"crop is {new['crop']}, the turn of the before crop is {expected_crop}")
                        ignored = {"crop", "graph", "pinned", "decoder"}
                        changed = sorted(key for key in old if key not in ignored and new.get(key) != old[key])
                        if changed:
                            differences.append(f"a turn changed {changed}")
                        if hashlib.sha256(after["recipe"]).digest() != after["hash"] or after["hash"] == before["hash"]:
                            differences.append("the after recipe hash is not SHA-256 of its bytes, or equals the before hash")
                    if differences:
                        oracle_problems.append(dict(where, problem="; ".join(differences)))
                    continue
                # S22b Reset to Defaults: the whole after recipe is neutral (every operation at its default),
                # whatever rows the registry lists; only the decoder pin and graph version may differ from a
                # new photo's baseline. An unchanged item was already neutral.
                if info["kind"] == "develop.resetToDefaults":
                    if item["status"] == "applied":
                        new = parsed(item["after"])
                        if isinstance(new, RecipeError) or not neutral_baseline(dict(new, pinned=False, graph=1)):
                            oracle_problems.append(dict(where, problem="Reset to Defaults left an operation away from its default"))
                        # ADR-096 (ADR-115 area review EF finding 12): the inert Defringe is carried, never reset.
                        elif not isinstance(old, RecipeError) and new.get("defringe") != old.get("defringe"):
                            oracle_problems.append(dict(where, problem="Reset to Defaults changed the inert Defringe values"))
                    elif item["status"] == "unchanged" and not neutral_baseline(dict(old, pinned=False, graph=1)):
                        oracle_problems.append(dict(where, problem="Reset to Defaults recorded unchanged on a photo that is not neutral"))
                    continue
                # The expected values of the checked fields.
                if info["kind"] == "develop.reset":
                    roots = reset_targets.get(item["variant"], [])
                    # ADR-083 item 4: the import-defaults step made on the Reset target, when one stands.
                    expected_source = parsed(import_defaults.get(roots[0], roots[0])) if len(roots) == 1 else RecipeError("no single baseline")
                elif info["kind"] == "develop.autoTone":
                    if source.get("provider") == TEST_AUTO_PROVIDER and row_ids == ["basicTone.exposure"]:
                        expected_source = dict(old, hundredths=test_auto_hundredths(item["variant"]))
                    else:
                        expected_source = None
                        unreplayed_providers[source.get("provider")] = unreplayed_providers.get(source.get("provider"), 0) + 1
                else:
                    expected_source = source_parsed
                if isinstance(expected_source, RecipeError):
                    oracle_problems.append(dict(where, problem=f"the source recipe is not usable: {expected_source}"))
                    continue
                new = parsed(item["after"])
                if isinstance(new, RecipeError):
                    oracle_problems.append(dict(where, problem=f"the after recipe fails the strict parser: {new}"))
                    continue
                differences = []
                for field in all_fields:
                    now, was = field_value(new, field), field_value(old, field)
                    if field in item_fields and expected_source is not None:
                        wanted = field_value(expected_source, field)
                        if now != wanted:
                            differences.append(f"{field} is {now}, the source has {wanted}")
                    elif field not in item_fields and now != was:
                        # A Constrain crop may be refitted when a checked row changed the warp (CROP_REFITTING_ROWS).
                        if field == "crop" and isinstance(was, dict) and was.get("constrain") and applied_rows & CROP_REFITTING_ROWS:
                            continue
                        differences.append(f"unchecked {field} changed from {was} to {now}")
                # The lens assignment (not replayable in general, see ITEM_FIELDS).
                if "lens.profileCorrections" in applied_rows and expected_source is not None:
                    was_lens, now_lens, source_lens = (field_value(recipe_, "lensProfile") or FIELD_DEFAULTS["lensProfile"]
                                                       for recipe_ in (old, new, expected_source))
                    own = lambda lens: {key: lens.get(key) for key in LENS_ASSIGNMENT}
                    # ADR-115 area review EF finding 14: a copied assignment that could not be resolved for this photo is
                    # noted, and the photo keeps its own assignment (the switch and amounts still follow the source).
                    if "lens.profileCorrections:lensUnresolved" in [n for n in notes if isinstance(n, str)] and own(now_lens) != own(was_lens):
                        differences.append("a row noted lensUnresolved changed the photo's own lens assignment")
                    if info["kind"] == "develop.reset":
                        # The same photo: its own assignment exactly (Auto and "no profile" included).
                        if own(now_lens) != own(source_lens):
                            differences.append("Reset did not restore the photo's own lens assignment")
                    elif (source_lens.get("selection") or {}).get("mode", "auto") == "auto" and own(now_lens) != own(was_lens) \
                            and to_bytes(source.get("variant")) != item["variant"]:
                        differences.append("an Auto source's lens assignment replaced another photo's own")
                elif "lens.profileCorrections" not in applied_rows:
                    was_lens, now_lens = (field_value(recipe_, "lensProfile") or FIELD_DEFAULTS["lensProfile"] for recipe_ in (old, new))
                    if {key: now_lens.get(key) for key in LENS_ASSIGNMENT} != {key: was_lens.get(key) for key in LENS_ASSIGNMENT}:
                        differences.append("the lens assignment changed although the Lens Profile Corrections row was not applied")
                if "effects.grain" in known_rows and "effects.grain" not in noted_rows and new["grain"]["seed"] is not None:
                    # A photo with grain keeps its seed and version; on one without, the copy is a new operation with its
                    # version's seed (ADR-103: v4, the fixed seed; ADR-144: v5, the same fixed seed; before ADR-103 v1, the
                    # photo's own derived seed).
                    if old["grain"]["seed"] is not None:
                        wanted_seed = old["grain"]["seed"]
                        if new["grain"]["version"] != old["grain"]["version"]:
                            differences.append(f"grain version changed from {old['grain']['version']} to {new['grain']['version']}")
                    elif new["grain"]["version"] in GRAIN_FIXED_SEED_VERSIONS:
                        wanted_seed = FIXED_GRAIN_SEED
                    else:
                        wanted_seed = derived_grain_seed(item["variant"])
                    if new["grain"]["seed"] != wanted_seed:
                        differences.append(f"grain seed is {new['grain']['seed']}, the new-operation seed is {wanted_seed}")
                differences.extend(tone_version_item_problems(before["recipe"], after["recipe"]) if before and after else [])
                if item["status"] == "applied":
                    if hashlib.sha256(after["recipe"]).digest() != after["hash"] or after["hash"] == before["hash"]:
                        differences.append("the after recipe hash is not SHA-256 of its bytes, or equals the before hash")
                    if expected_source is not None and all(field_value(old, f) == field_value(expected_source, f) for f in item_fields):
                        differences.append("applied although every checked field already had the source's value")
                elif expected_source is not None and any(field_value(old, f) != field_value(expected_source, f) for f in item_fields):
                    differences.append("unchanged although a checked field differs from the source")
                if differences:
                    oracle_problems.append(dict(where, problem="; ".join(differences)))

    facts["s20aDevelopBatches"] = {"batches": len(batches), "items": checked_items, "itemStatuses": counts, "partial": partial,
                                   "kinds": sorted({info["kind"] for info in batches.values()}),
                                   "autoProvidersNotReplayed": unreplayed_providers}
    report.check("V100-sync-oracle", "every develop batch item equals the documented merge re-applied here from the frozen source to its "
                 "before recipe (checked rows = the source's, unchecked rows unchanged, hashes of the stored bytes); skips are plausible",
                 not oracle_problems, [], {"items": checked_items, "problems": oracle_problems[:20]})
    report.check("V101-develop-batches", "develop batches: kind/field/value domains, chunk intents against the batch and their items, "
                 "applied items are one `edit` child of their before with the intent's label, other items made nothing, recorded results",
                 not structure_problems, [], {"batches": len(batches), "problems": structure_problems[:20]})
    report.check("V109-develop-untouched", "a develop batch never changes a flag, rating, label, accepted artifact or existing decoder pin; "
                 "every applied revision is pinned",
                 not untouched_problems, [], {"appliedItems": counts.get("applied", 0), "problems": untouched_problems[:20]})
