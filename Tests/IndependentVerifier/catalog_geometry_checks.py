"""S16 checks of the independent catalog verifier (V153-V155). Standard library only, read-only.

Imported by verify_catalog.py for schema-3 and later packages. S16 adds no table and no migration:
the `crop` operation lives in recipe bytes and its edits are `edit.geometry` commands. Everything
here is derived from the catalog bytes; nothing trusts an app status. The dihedral arithmetic comes
from grid operations in s16_oracle.py (written from the S16 brief), not from the app's tables.

  V153  every stored `crop` operation (revisions and checkpoints) is a valid crop v1 in a graph-3
        recipe, and no import baseline has one, except (ADR-129 item 6c, orchestrator-approved and disclosed
        after the S23b result; batch B1-I imports Lightroom's crop) a Lightroom-import baseline made by the
        photo's own `lightroom.import.photo` command (its `lightroom_import_map` command) or a relink merge's
        re-created baseline (`lightroom.relink.variant`): catalog_lens_checks.lightroom_import_made, the rule
        V170 uses
  V154  every `edit.geometry` command made exactly one revision whose recipe differs from its
        parent's in the crop operation only, equal to what the command's own intent says
        (setCrop: the crop it carries; rotateQuarter, flip, resetCrop: applied to the parent's
        crop), with one `edit` history event carrying the step's label
  V155  a crop never changes except through `edit.geometry`, a recovery, a snapshot apply or a
        develop batch (never through an exposure, tone or metadata command); undo and redo move
        between existing revisions
(V156 export sizes and V157 export pixels belong to verify_exports.py and s16_realuse.py.)
S16b: an `edit.geometry` command whose intent is a Transform patch (`setPerspective`,
`resetPerspective`) is checked by V141 (catalog_perspective_checks.py), not by V154.
"""

import json
import uuid

import catalog_history_checks as history
import catalog_lens_checks as lens_checks  # ADR-129 item 6c: V170's Lightroom-import baseline rule (lightroom_baselines)
import s16_oracle as oracle

STEP_LABELS = {"crop": "Crop", "straighten": "Straighten", "aspect": "Crop Aspect", "constrain": "Constrain Crop",
               "rotateLeft": "Rotate Left", "rotateRight": "Rotate Right", "flipHorizontal": "Flip Horizontal",
               "flipVertical": "Flip Vertical", "reset": "Reset Crop"}
# Commands that may create a revision whose crop differs from its parent's: the crop tool and turns,
# a recovery, a snapshot apply, a preset (a Develop edit; S22a's field table may map crop) and every
# develop batch (paste, sync, reset and, since INT-2, the Library turns and flips). Listed, never
# matched by the `develop.` prefix.
# S17b: a Lens Corrections edit refits the crop when its Constrain flag is on (V171 checks it).
CROP_CHANGING_KINDS = {"edit.geometry", "edit.recover", "snapshot.apply"} | history.S22A_KINDS | history.S17B_KINDS | history.DEVELOP_BATCH_KINDS


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def operations_of(recipe):
    """(crop params or None, the other operations as canonical text), read leniently."""
    try:
        document = json.loads(recipe.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None, None
    crop, others = None, []
    for operation in document.get("operations", []):
        if isinstance(operation, dict) and operation.get("id") == "crop":
            crop = operation.get("params")
        elif isinstance(operation, dict) and operation.get("id") == "caAuto":
            # S17c: any commit may store a pending caAuto's estimate (catalog_lens_checks V175 checks it).
            continue
        else:
            others.append(operation)
    return crop, json.dumps(others, sort_keys=True, separators=(",", ":"))


def canonical_dihedral(grid, reference):
    """The canonical (quarterTurns, flipH) whose grid equals `grid`."""
    for flip in (False, True):
        for turns in range(4):
            if oracle.apply_dihedral(reference, turns, flip) == grid:
                return turns, flip
    return None


def turned(params, patch):
    """The crop params after a relative patch on the displayed image, from grid operations."""
    current = dict(oracle.default_crop(), **(params or {}))
    reference = [[0, 1, 2], [3, 4, 5]]
    shown = oracle.apply_dihedral(reference, current["quarterTurns"], current["flipH"])
    if "rotateQuarter" in patch:
        for _ in range(patch["rotateQuarter"]["turns"] % 4):
            shown = oracle.rotate_cw(shown)
    elif "flip" in patch:
        shown = oracle.flip_h(shown) if patch["flip"]["axis"] == "horizontal" else shown[::-1]
    element = canonical_dihedral(shown, reference)
    current["quarterTurns"], current["flipH"] = element
    return None if current == oracle.default_crop() else current


def expected_label(patch):
    if "setCrop" in patch:
        return STEP_LABELS.get(patch["setCrop"].get("step"))
    if "rotateQuarter" in patch:
        return "Rotate Right" if patch["rotateQuarter"]["turns"] >= 0 else "Rotate Left"
    if "flip" in patch:
        return "Flip Horizontal" if patch["flip"]["axis"] == "horizontal" else "Flip Vertical"
    if "resetCrop" in patch:
        return "Reset Crop"
    return None


def verify_s16(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    # V153
    problems, with_crop, render_effective, lightroom_baselines = [], 0, 0, 0
    recipes = {}
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    imported = lens_checks.lightroom_baselines(connection, tables)
    command_kinds = {bytes(command): kind for command, kind in rows("SELECT command_id, kind FROM commands")} if "commands" in tables else {}
    # Rehearsal (S20c merged): a virtual copy's first revision copies its source's head, so it may
    # carry a crop; only a master's parentless revision is an import baseline.
    variant_columns = {row[1] for row in connection.execute("PRAGMA table_info(variants)")}
    copy_roots = {revision for (revision,) in rows(
        "SELECT r.revision_id FROM revisions r JOIN variants v ON v.variant_id = r.variant_id "
        "WHERE r.parent_revision IS NULL AND v.copy_of_variant IS NOT NULL")} if "copy_of_variant" in variant_columns else set()
    for revision, parent, recipe, graph, variant, command in rows(
            "SELECT revision_id, parent_revision, recipe, graph_version, variant_id, command_id FROM revisions"):
        crop, others = operations_of(recipe)
        recipes[revision] = (parent, crop, others)
        if crop is None:
            continue
        with_crop += 1
        try:
            values = history.parse_crop(crop)
        except history.RecipeError as error:
            problems.append({"revision": hexid(revision), "problem": str(error)})
            continue
        render_effective += not (values["left"] == 0 and values["top"] == 0 and values["right"] == 1_000_000
                                 and values["bottom"] == 1_000_000 and values["angleHundredths"] == 0
                                 and values["quarterTurns"] == 0 and not values["flipH"])
        if graph != 3:
            problems.append({"revision": hexid(revision), "problem": f"crop in a graph-{graph} revision"})
        if parent is None and revision not in copy_roots:
            # ADR-129 item 6c: a Lightroom photo's crop, in the baseline its own import (or a relink merge) made.
            command = bytes(command) if command is not None else None
            mapped = imported.get(bytes(variant)) if variant is not None else None
            if lens_checks.lightroom_import_made(command, command_kinds.get(command), mapped):
                lightroom_baselines += 1
            else:
                problems.append({"revision": hexid(revision), "problem": "an import baseline has a crop"
                                 + (" (not made by the photo's own Lightroom import)" if mapped is not None else "")})
    for gesture, recipe in rows("SELECT gesture_id, recipe FROM recovery_checkpoints"):
        crop, _ = operations_of(recipe)
        if crop is not None:
            try:
                history.parse_crop(crop)
            except history.RecipeError as error:
                problems.append({"checkpoint": hexid(gesture), "problem": str(error)})
    facts["s16Crops"] = {"revisionsWithCrop": with_crop, "withGeometryNode": render_effective}
    facts["s16LightroomImportBaselineCrops"] = lightroom_baselines
    report.check("V153-crop-operations", "every stored crop operation is a valid crop v1 in a graph-3 recipe; no import baseline has one "
                 "except a Lightroom-import baseline made by the photo's own Lightroom import or a relink merge",
                 not problems, [], problems[:20])

    # V154
    problems, commands = [], 0
    for command, intent in rows("SELECT command_id, intent FROM commands WHERE kind = 'edit.geometry'"):
        cid = hexid(command)
        try:
            patch = json.loads(intent.decode("utf-8") if isinstance(intent, bytes) else intent).get("patch", {})
        except (ValueError, AttributeError):
            commands += 1
            problems.append({"command": cid, "problem": "intent is not JSON"})
            continue
        if "setPerspective" in patch or "resetPerspective" in patch:
            continue  # S16b: V141
        commands += 1
        created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
        events = rows("SELECT action, label FROM history_events WHERE command_id = ?", command)
        if len(created) != 1 or len(events) != 1 or events[0][0] != "edit":
            problems.append({"command": cid, "problem": f"{len(created)} revisions, events {events}"})
            continue
        label = expected_label(patch)
        if label is None or events[0][1] != label:
            problems.append({"command": cid, "problem": f"label {events[0][1]!r}, expected {label!r}"})
        parent, crop, others = recipes.get(created[0][0], (None, None, None))
        parent_crop, parent_others = recipes.get(parent, (None, None, None))[1:] if parent in recipes else (None, None)
        if others != parent_others:
            problems.append({"command": cid, "problem": "an operation other than crop changed"})
        if "setCrop" in patch:
            expected = patch["setCrop"].get("crop")
            expected = None if expected is not None and dict(oracle.default_crop(), **expected) == oracle.default_crop() else expected
        elif "resetCrop" in patch:
            # ADR-067: Reset Crop keeps the per-photo Constrain flag.
            kept = dict(oracle.default_crop(), constrain=dict(oracle.default_crop(), **(parent_crop or {}))["constrain"])
            expected = None if kept == oracle.default_crop() else kept
        elif "rotateQuarter" in patch or "flip" in patch:
            expected = turned(parent_crop, patch)
        else:
            problems.append({"command": cid, "problem": "unknown geometry patch"})
            continue
        if expected != crop:
            problems.append({"command": cid, "problem": "the revision's crop is not what the intent says", "expected": expected, "found": crop})
    facts["s16GeometryCommands"] = commands
    report.check("V154-geometry-commands", "each edit.geometry command made one revision that changes the crop operation only, to what its "
                 "intent says, with one edit event carrying the step's label", not problems, [], problems[:20])

    # V155
    problems = []
    kinds = {revision: kind for revision, kind in rows(
        "SELECT r.revision_id, c.kind FROM revisions r JOIN commands c ON c.command_id = r.command_id")}
    for revision, (parent, crop, _) in recipes.items():
        if parent is None or parent not in recipes or recipes[parent][1] == crop:
            continue
        kind = kinds.get(revision, "")
        if kind not in CROP_CHANGING_KINDS:
            problems.append({"revision": hexid(revision), "problem": f"the crop changed in a {kind or 'unknown'} revision"})
    report.check("V155-crop-changes", "a crop changes only through edit.geometry, edit.lens (a Constrain refit), a recovery, a snapshot "
                 "apply or a develop batch",
                 not problems, [], problems[:20])
