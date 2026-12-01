"""S16b checks of the independent catalog verifier (V140-V142). Standard library only, read-only.

Imported by verify_catalog.py for schema-3 and later packages. S16b adds no table and no migration:
the `perspective` operation lives in recipe bytes and the Transform edits are `edit.geometry`
commands whose intent patch is `setPerspective` or `resetPerspective`. Everything here is derived
from the catalog bytes; nothing trusts an app status. The warp arithmetic comes from the oracle's
perspective mode (s16_oracle.py, written from the S16 brief section 7), not from the app's code.

  V140  every stored `perspective` operation (revisions and checkpoints) is a valid perspective v1 or
        v2 (ADR-099.3) in a graph-3 recipe, and no import baseline has one, except (ADR-129 item 6(d),
        orchestrator-approved and disclosed after the S23b result; batch B1-I imports Lightroom's Transform) a
        Lightroom-import baseline made by the photo's own `lightroom.import.photo` command or a relink merge's
        re-created baseline (`lightroom.relink.variant`): catalog_lens_checks.lightroom_import_made, the rule V170,
        V153 and V175 use
  V141  every Transform command made exactly one revision with one `edit` event labeled
        "Transform <row>" or "Reset Transform"; its perspective is the parent's with the intent's
        field set (clamped) or every field at its default; no other operation changed except the
        crop's rectangle, which changes only when Constrain is on (the crop's one per-photo flag,
        off by default as in Lightroom: ADR-067); and a crop with Constrain on is
        valid under the new warp (its four corners, through the oracle's map on the intent's source
        size, lie on source pixels): constrain-to-image holds with perspective
  V142  a perspective never changes except through a Transform command, a recovery, a snapshot
        apply or a develop batch
(V143, the export pixels of a perspective recipe against the oracle, belongs to s16b_realuse.py.)
"""

import json
import uuid

import catalog_history_checks as history
import catalog_lens_checks as lens_checks  # ADR-129 item 6(d): V170's Lightroom-import baseline rule (lightroom_baselines)
import s16_oracle as oracle

FIELD_LABELS = {"vertical": "Vertical", "horizontal": "Horizontal", "rotate": "Rotate", "aspect": "Aspect", "scale": "Scale",
                "x": "X Offset", "y": "Y Offset"}
# Stored units per field (tenths for rotate, x, y) and the stored ranges.
STORED = {"vertical": ("vertical", -100, 100), "horizontal": ("horizontal", -100, 100), "rotate": ("rotateTenths", -100, 100),
          "aspect": ("aspect", -100, 100), "scale": ("scale", 50, 150), "x": ("xTenths", -1000, 1000), "y": ("yTenths", -1000, 1000)}
# INT-2: listed, never matched by the `develop.` prefix: a preset (a Develop edit) and the absolute
# develop batches (paste, sync, reset, Auto) may change it; a Library turn or flip never does.
PERSPECTIVE_CHANGING_KINDS = {"edit.geometry", "edit.recover", "snapshot.apply"} | history.S22A_KINDS | history.S20A_KINDS
CROP_RECT_KEYS = ("left", "top", "right", "bottom")
# ADR-099.3: the perspective version new values record (an operation that starts from none).
NEW_VALUES_VERSION = 2
TOLERANCE_PX = 1e-6


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def split_operations(recipe):
    """(perspective params or None, crop params or None, the other operations as canonical text), read leniently."""
    try:
        document = json.loads(recipe.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None, None, None
    perspective, crop, others = None, None, []
    for operation in document.get("operations", []):
        if isinstance(operation, dict) and operation.get("id") == "perspective":
            perspective = operation.get("params")
        elif isinstance(operation, dict) and operation.get("id") == "crop":
            crop = operation.get("params")
        elif isinstance(operation, dict) and operation.get("id") == "caAuto":
            # S17c: any commit may store a pending caAuto's estimate (catalog_lens_checks V175 checks it).
            continue
        else:
            others.append(operation)
    return perspective, crop, json.dumps(others, sort_keys=True, separators=(",", ":"))


def operation_version(recipe, name="perspective"):
    """The version a recipe's operation recorded, or None without it (read leniently)."""
    try:
        document = json.loads(recipe.decode("utf-8"))
    except (UnicodeDecodeError, ValueError, AttributeError):
        return None
    for operation in document.get("operations", []):
        if isinstance(operation, dict) and operation.get("id") == name:
            return operation.get("version")
    return None


def stored(params):
    """Stored units of perspective params (None = every field at its default)."""
    if params is None:
        return dict(history.PERSPECTIVE_DEFAULT)
    return history.parse_perspective(params)


def oracle_params(values, version=1):
    """Stored units -> the oracle's params (slider units, rotate in degrees) at the operation's version."""
    return {"vertical": values["vertical"], "horizontal": values["horizontal"], "rotate": values["rotateTenths"] / 10,
            "aspect": values["aspect"], "scale": values["scale"], "x": values["xTenths"] / 10, "y": values["yTenths"] / 10,
            "version": version}


def angle_tenths(values, version=1):
    """The Rotate's angle in step 3 (crop-angle sense, tenths of a degree): the slider (v1) or its negation (v2)."""
    return values["rotateTenths"] if version == 1 else -values["rotateTenths"]


def crop_valid_under_warp(crop, perspective, width, height):
    """The crop rectangle's four T corners through steps 3-4 (oracle) lie on source pixels."""
    full = dict(oracle.default_crop(), angle=crop["angle"], constrain=False)
    for x in (crop["left"], crop["right"]):
        for y in (crop["top"], crop["bottom"]):
            point = oracle.source_point(full, width, height, x * width, y * height, perspective)
            if point is None or not (-TOLERANCE_PX <= point[0] <= width + TOLERANCE_PX and -TOLERANCE_PX <= point[1] <= height + TOLERANCE_PX):
                return False
    return True


def verify_s16b(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    # V140
    problems, with_perspective, with_homography, lightroom_baselines = [], 0, 0, 0
    recipes, versions = {}, {}
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    imported = lens_checks.lightroom_baselines(connection, tables)
    command_kinds = {bytes(command): kind for command, kind in rows("SELECT command_id, kind FROM commands")} if "commands" in tables else {}
    # Rehearsal (S20c merged): a virtual copy's first revision copies its source's head, so it may
    # carry a perspective; only a master's parentless revision is an import baseline.
    variant_columns = {row[1] for row in connection.execute("PRAGMA table_info(variants)")}
    copy_roots = {revision for (revision,) in rows(
        "SELECT r.revision_id FROM revisions r JOIN variants v ON v.variant_id = r.variant_id "
        "WHERE r.parent_revision IS NULL AND v.copy_of_variant IS NOT NULL")} if "copy_of_variant" in variant_columns else set()
    for revision, parent, recipe, graph, variant, command in rows(
            "SELECT revision_id, parent_revision, recipe, graph_version, variant_id, command_id FROM revisions"):
        perspective, crop, others = split_operations(recipe)
        recipes[revision] = (parent, perspective, crop, others)
        if perspective is None:
            continue
        with_perspective += 1
        versions[revision] = operation_version(recipe)
        if versions[revision] not in history.PERSPECTIVE_VERSIONS:
            problems.append({"revision": hexid(revision), "problem": f"perspective version {versions[revision]!r}"})
        try:
            values = history.parse_perspective(perspective)
        except history.RecipeError as error:
            problems.append({"revision": hexid(revision), "problem": str(error)})
            continue
        with_homography += any(values[key] != history.PERSPECTIVE_DEFAULT[key] for key in values if key != "rotateTenths")
        if graph != 3:
            problems.append({"revision": hexid(revision), "problem": f"perspective in a graph-{graph} revision"})
        if parent is None and revision not in copy_roots:
            # ADR-129 item 6(d): a Lightroom photo's Transform, in the baseline its own import (or a relink merge) made.
            command = bytes(command) if command is not None else None
            mapped = imported.get(bytes(variant)) if variant is not None else None
            if lens_checks.lightroom_import_made(command, command_kinds.get(command), mapped):
                lightroom_baselines += 1
            else:
                problems.append({"revision": hexid(revision), "problem": "an import baseline has a perspective"
                                 + (" (not made by the photo's own Lightroom import)" if mapped is not None else "")})
    for gesture, recipe in rows("SELECT gesture_id, recipe FROM recovery_checkpoints"):
        perspective, _, _ = split_operations(recipe)
        if perspective is not None:
            try:
                history.parse_perspective(perspective)
            except history.RecipeError as error:
                problems.append({"checkpoint": hexid(gesture), "problem": str(error)})
    facts["s16bPerspectives"] = {"revisionsWithPerspective": with_perspective, "withHomography": with_homography}
    facts["s16bLightroomImportBaselinePerspectives"] = lightroom_baselines
    report.check("V140-perspective-operations", "every stored perspective operation is a valid perspective v1 or v2 in a graph-3 recipe; "
                 "no import baseline has one except a Lightroom-import baseline made by the photo's own Lightroom import or a "
                 "relink merge", not problems, [], problems[:20])

    # V141
    problems, commands, refits = [], 0, 0
    for command, intent in rows("SELECT command_id, intent FROM commands WHERE kind = 'edit.geometry'"):
        try:
            patch = json.loads(intent.decode("utf-8") if isinstance(intent, bytes) else intent).get("patch", {})
        except (ValueError, AttributeError):
            continue  # V154 reports it
        if "setPerspective" not in patch and "resetPerspective" not in patch:
            continue
        commands += 1
        cid = hexid(command)
        body = patch.get("setPerspective") or patch.get("resetPerspective") or {}
        created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
        events = rows("SELECT action, label FROM history_events WHERE command_id = ?", command)
        if len(created) != 1 or len(events) != 1 or events[0][0] != "edit":
            problems.append({"command": cid, "problem": f"{len(created)} revisions, events {events}"})
            continue
        if "setPerspective" in patch:
            field = body.get("field")
            if field not in FIELD_LABELS or type(body.get("value")) is not int:
                problems.append({"command": cid, "problem": f"malformed setPerspective {body}"})
                continue
            label = "Transform " + FIELD_LABELS[field]
        else:
            label = "Reset Transform"
        if events[0][1] != label:
            problems.append({"command": cid, "problem": f"label {events[0][1]!r}, expected {label!r}"})
        parent, perspective, crop, others = recipes.get(created[0][0], (None, None, None, None))
        if parent not in recipes:
            problems.append({"command": cid, "problem": "the revision has no parent revision"})
            continue
        _, parent_perspective, parent_crop, parent_others = recipes[parent]
        if others != parent_others:
            problems.append({"command": cid, "problem": "an operation other than perspective and crop changed"})
        try:
            before, after = stored(parent_perspective), stored(perspective)
        except history.RecipeError as error:
            problems.append({"command": cid, "problem": str(error)})
            continue
        if "setPerspective" in patch:
            name, low, high = STORED[field]
            expected = dict(before, **{name: min(max(body["value"], low), high)})
        else:
            expected = dict(history.PERSPECTIVE_DEFAULT)
        if after != expected:
            problems.append({"command": cid, "problem": "the revision's perspective is not what the intent says", "expected": expected,
                             "found": after})
        # ADR-099.3 (as ADR-095.3): an edit keeps the recorded version; a perspective that starts from none records the
        # version new values record (2).
        version = versions.get(created[0][0])
        parent_version = versions.get(parent) if parent_perspective is not None else NEW_VALUES_VERSION
        if perspective is not None and version != parent_version:
            problems.append({"command": cid, "problem": f"the perspective's version changed from {parent_version} to {version}"})
        old_crop = dict(oracle.default_crop(), **(parent_crop or {}))
        new_crop = dict(oracle.default_crop(), **(crop or {}))
        if any(old_crop[key] != new_crop[key] for key in old_crop if key not in CROP_RECT_KEYS):
            problems.append({"command": cid, "problem": "a crop field other than the rectangle changed"})
        if old_crop != new_crop:
            refits += 1
            if not old_crop["constrain"]:
                problems.append({"command": cid, "problem": "the crop changed although Constrain is off"})
        source = body.get("source")
        if new_crop["constrain"]:
            if not (isinstance(source, dict) and type(source.get("w")) is int and type(source.get("h")) is int):
                problems.append({"command": cid, "problem": "Constrain is on but the intent carries no source size"})
            elif not crop_valid_under_warp(new_crop, oracle_params(after, versions.get(created[0][0]) or 1), source["w"], source["h"]):
                problems.append({"command": cid, "problem": "Constrain is on but the crop shows fill under the new warp", "crop": new_crop,
                                 "perspective": after, "source": source})
    facts["s16bTransformCommands"] = {"commands": commands, "cropRefits": refits}
    report.check("V141-transform-commands", "each Transform command made one revision with its label; the perspective is what the intent "
                 "says; only the crop rectangle may change with it (Constrain on), and then it is valid under the new warp",
                 not problems, [], problems[:20])

    # V142
    problems = []
    kinds = {revision: kind for revision, kind in rows(
        "SELECT r.revision_id, c.kind FROM revisions r JOIN commands c ON c.command_id = r.command_id")}
    for revision, (parent, perspective, _, _) in recipes.items():
        if parent is None or parent not in recipes or (recipes[parent][1] == perspective and versions.get(parent) == versions.get(revision)):
            continue
        kind = kinds.get(revision, "")
        if kind not in PERSPECTIVE_CHANGING_KINDS:
            problems.append({"revision": hexid(revision), "problem": f"the perspective changed in a {kind or 'unknown'} revision"})
    report.check("V142-perspective-changes", "a perspective changes only through edit.geometry, a recovery, a snapshot apply or a develop "
                 "batch", not problems, [], problems[:20])
