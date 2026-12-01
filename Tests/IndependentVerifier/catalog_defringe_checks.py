#!/usr/bin/env python3
"""S17d checks of the independent catalog verifier (V176, V177). Standard library only, read-only.

Imported by verify_catalog.py for schema-3 and later packages. S17d adds no table and no migration: the
`defringe` v1 operation (OP-DEFRINGE-1, a candidate until experiment E-DF) lives in recipe bytes, and a Defringe
edit is one `edit.lens` command whose intent patch is `{"lens": {"edit": "setDefringe", "field": ..., "value": ...}}`
(a slider row) or `{"lens": {"amount": ..., "color": ..., "edit": "sampleDefringe", "hueHi": ..., "hueLo": ...}}`
(the fringe eyedropper). Everything here is derived from the catalog bytes and written from the S17 brief
sections 5 and 11, not from the app's code; nothing trusts an app status.

  V176  every stored `defringe` operation (revisions and checkpoints) is valid v1
        (catalog_history_checks.parse_defringe: exactly the six integers, amounts 0...20, hue endpoints 0...100,
        each colour's HueLo not above its HueHi, never all at their defaults), sits in a graph-3 recipe after
        `crop` and before `postCropVignette` (the canonical order), and no import baseline has one
  V177  a `defringe` never changes except in a revision made by one of the command kinds that can carry
        defringe values (DEFRINGE_CHANGING_KINDS below, each with the code that makes it so): an `edit.lens`
        command whose patch is setDefringe or sampleDefringe, a recovery, a snapshot apply, Paste / Paste from
        Previous / Sync / Reset, or a preset. Every other kind (develop.autoTone, the lens defaults and lens
        update batches, every other edit.* kind, an unknown kind) fails. And every sampleDefringe patch is one
        the eyedropper can make: a window no wider than 20 (the sampled hue +/- 10, cut at 0 and 100) with
        HueLo <= HueHi and an amount of at least 1 (5 when it was 0, else unchanged)

(V171 in catalog_lens_checks.py checks that each such command made one revision with the row's label and that its
`defringe` is the parent's with the intent applied: `expected_defringe` and `label_of` below.)

Self-test (synthetic in-memory SQLite, no catalog needed):
  python3 Tests/IndependentVerifier/catalog_defringe_checks.py --self-test
"""

import json
import sqlite3
import sys
import uuid

sys.dont_write_bytecode = True

import catalog_history_checks as history  # noqa: E402

EDIT_KINDS = ("setDefringe", "sampleDefringe")
COLORS = {"purple": ("purpleAmount", "purpleHueLo", "purpleHueHi", "Purple"), "green": ("greenAmount", "greenHueLo", "greenHueHi", "Green")}
# The history labels (S17 brief section 5: "Purple Amount", "Green Hue"): both endpoints of a colour share one label.
FIELD_LABELS = {"purpleAmount": "Purple Amount", "purpleHueLo": "Purple Hue", "purpleHueHi": "Purple Hue",
                "greenAmount": "Green Amount", "greenHueLo": "Green Hue", "greenHueHi": "Green Hue"}
SAMPLE_HALF_WIDTH = 10
SAMPLE_AMOUNT_WHEN_ZERO = 5
# The command kinds whose new revision may hold other defringe values than its parent, with the code (on the S17d
# base) that lets each carry them. A kind that is not here cannot change defringe: V177 fails for it.
#   edit.lens             only with a setDefringe or sampleDefringe patch: `LensEdit.applied(to:)`
#                         (PhotoDomain/Develop/LensEdits.swift); every other lens patch leaves defringe alone (V171)
#   edit.recover          the relaunch commits an interrupted gesture's checkpointed recipe as it was
#                         (EditCommandKind.recover, PhotoDomain/Develop/EditHistory.swift; a recovered Defringe drag)
#   snapshot.apply        the snapshot's whole recipe becomes the head (EditCommandKind.snapshotApply, EditHistory.swift)
#   develop.paste, develop.pastePrevious, develop.sync, develop.reset
#                         `SettingsMerge.merge` assigns the checked rows of `SettingsRegistry.current`, which holds the
#                         "Defringe" row (PhotoDomain/Develop/SettingsMerge.swift, SettingsGroups.swift,
#                         DefringeSettingsRows.swift; the kinds: DevelopBatchKind, SettingsClipboard.swift)
#   develop.applyPreset   `PresetRecipeDelta.applied(to:)`: the six `defringe.*` fields of INT-3's table, windows set
#                         whole through `DefringePresetDelta` (batch B1-J; PresetFieldTable.swift, DefringeXMPMapping.swift)
#   develop.resetToDefaults  (S22b; batch B1-J) the neutral recipe: Defringe back to its defaults (SettingsClipboard.swift)
# Not here, on purpose:
#   develop.autoTone      merges the Auto Tone provider's own rows only (PhotoApplication/Develop/AutoToneBatchJob.swift)
#   develop.lensDefaults, develop.lensUpdate, develop.importDefaults (the one import-defaults step, batch B1-H/B1-J)
#                         their items are the profile row and the Chromatic Aberration row; the plan changes lensProfile
#                         and caAuto only (PhotoApplication/Library/LensRulesBatch.swift; V173 checks the same)
#   edit.undo, edit.redo, edit.historyMove, batch.undo, batch.redo   move the head; they make no revision
#   variant.createCopy    a copy's first revision has no parent revision (nothing to compare)
#   every other edit.* kind, edit.artifacts, metadata.set   their patches hold no defringe field
DEFRINGE_CHANGING_KINDS = frozenset({"edit.lens", "edit.recover", "snapshot.apply", "develop.paste", "develop.pastePrevious",
                                     "develop.sync", "develop.reset", "develop.applyPreset", "develop.resetToDefaults"})


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def values_of(params):
    """defringe params as parsed, or the defaults (no operation) when the operation is absent."""
    return dict(history.DEFRINGE_DEFAULT) if params is None else history.parse_defringe(params)


def label_of(edit):
    """The history label of a Defringe `edit.lens` patch body, or None when the body is malformed."""
    kind = edit.get("edit") if isinstance(edit, dict) else None
    if kind == "setDefringe":
        return FIELD_LABELS.get(edit.get("field")) if type(edit.get("value")) is int else None
    if kind == "sampleDefringe":
        color = COLORS.get(edit.get("color"))
        if color is None or any(type(edit.get(key)) is not int for key in ("amount", "hueLo", "hueHi")):
            return None
        return f"Sample {color[3]} Fringe"
    return None


def expected_defringe(before, edit):
    """The defringe values an `edit.lens` patch body must leave (before -> expected). A patch of another kind
    leaves them as they were. Raises RecipeError for a malformed Defringe patch."""
    kind = edit.get("edit") if isinstance(edit, dict) else None
    expected = dict(before)
    if kind == "setDefringe":
        field, value = edit.get("field"), edit.get("value")
        if field not in history.DEFRINGE_FIELDS or type(value) is not int:
            raise history.RecipeError(f"malformed setDefringe {str(edit)[:200]}")
        low, high, _ = history.DEFRINGE_FIELDS[field]
        value = min(max(value, low), high)
        # A hue endpoint never passes the colour's other endpoint.
        if field.endswith("HueLo"):
            value = min(value, before[field[:-2] + "Hi"])
        elif field.endswith("HueHi"):
            value = max(value, before[field[:-2] + "Lo"])
        expected[field] = value
    elif kind == "sampleDefringe":
        color = COLORS.get(edit.get("color"))
        if color is None or any(type(edit.get(key)) is not int for key in ("amount", "hueLo", "hueHi")):
            raise history.RecipeError(f"malformed sampleDefringe {str(edit)[:200]}")
        amount, low, high = edit["amount"], edit["hueLo"], edit["hueHi"]
        valid = 0 <= amount <= 20 and 0 <= low <= high <= 100
        if valid:  # an invalid window changes nothing (the app never builds one; V177 reports it)
            expected[color[0]], expected[color[1]], expected[color[2]] = amount, low, high
    return expected


def operation_names(recipe):
    """The operation ids of recipe bytes in stored order, the defringe params (or None) and the graph, read leniently."""
    try:
        document = json.loads(recipe.decode("utf-8") if isinstance(recipe, (bytes, bytearray)) else recipe)
    except (UnicodeDecodeError, ValueError, AttributeError):
        return None
    if not isinstance(document, dict):
        return None
    names, params = [], None
    for operation in document.get("operations", []):
        name = operation.get("id") if isinstance(operation, dict) else None
        names.append(name)
        if name == "defringe":
            params = operation.get("params")
    return {"names": names, "defringe": params, "graph": document.get("graphVersion")}


def verify_s17d(connection, report, facts, args=None, package=None):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    variant_columns = {row[1] for row in connection.execute("PRAGMA table_info(variants)")}
    copy_roots = {revision for (revision,) in rows(
        "SELECT r.revision_id FROM revisions r JOIN variants v ON v.variant_id = r.variant_id "
        "WHERE r.parent_revision IS NULL AND v.copy_of_variant IS NOT NULL")} if "copy_of_variant" in variant_columns else set()

    # V176
    problems, stored, rendering = [], 0, 0
    recipes = {}
    for revision, parent, recipe, graph in rows("SELECT revision_id, parent_revision, recipe, graph_version FROM revisions"):
        content = operation_names(recipe)
        if content is None:
            continue  # V33 reports bytes that are not a recipe
        recipes[revision] = dict(content, parent=parent)
        if content["defringe"] is None:
            continue
        stored += 1
        where = {"revision": hexid(revision)}
        try:
            values = history.parse_defringe(content["defringe"])
            if values["purpleAmount"] or values["greenAmount"]:
                rendering += 1
        except history.RecipeError as error:
            problems.append(dict(where, problem=str(error)))
        if graph != 3 or content["graph"] != 3:
            problems.append(dict(where, problem=f"defringe in a graph-{graph} revision"))
        names = content["names"]
        index = names.index("defringe")
        if any(name in names[index + 1:] for name in ("crop", "perspective", "caAuto", "sharpen")) \
                or any(name in names[:index] for name in ("postCropVignette", "grain")):
            problems.append(dict(where, problem="defringe is not between crop and postCropVignette"))
        if parent is None and revision not in copy_roots:
            problems.append(dict(where, problem="an import baseline has defringe"))
    if "recovery_checkpoints" in tables:
        for gesture, recipe in rows("SELECT gesture_id, recipe FROM recovery_checkpoints"):
            content = operation_names(recipe)
            if content is not None and content["defringe"] is not None:
                try:
                    history.parse_defringe(content["defringe"])
                except history.RecipeError as error:
                    problems.append({"checkpoint": hexid(gesture), "problem": str(error)})
    facts["s17dDefringe"] = {"revisionsWithDefringe": stored, "revisionsRenderingDefringe": rendering}
    report.check("V176-defringe-operations", "every stored defringe operation is valid v1 (six integers in range, HueLo <= HueHi, not all "
                 "defaults) in a graph-3 recipe between crop and postCropVignette; no import baseline has one", not problems, [], problems[:20])

    # V177
    problems, changes, samples = [], 0, 0
    creators = {revision: (kind, intent) for revision, kind, intent in rows(
        "SELECT r.revision_id, c.kind, c.intent FROM revisions r JOIN commands c ON c.command_id = r.command_id")}
    for revision, content in recipes.items():
        parent = recipes.get(content["parent"])
        if parent is None:
            continue
        try:
            old, new = values_of(parent["defringe"]), values_of(content["defringe"])
        except history.RecipeError:
            continue  # reported by V176
        kind, intent = creators.get(revision, ("", None))
        edit = None
        if kind == "edit.lens":
            try:
                patch = json.loads(intent.decode("utf-8") if isinstance(intent, (bytes, bytearray)) else intent).get("patch", {})
                edit = patch.get("lens") if isinstance(patch, dict) else None
            except (ValueError, AttributeError, UnicodeDecodeError):
                edit = None
        edit_kind = edit.get("edit") if isinstance(edit, dict) else None
        if edit_kind == "sampleDefringe":
            samples += 1
            color = COLORS.get(edit.get("color"))
            numbers = [edit.get(key) for key in ("amount", "hueLo", "hueHi")]
            if color is None or any(type(number) is not int for number in numbers):
                problems.append({"revision": hexid(revision), "problem": "a malformed sampleDefringe patch"})
            else:
                amount, low, high = numbers
                was = old[color[0]]
                if not (0 <= low <= high <= 100) or high - low > 2 * SAMPLE_HALF_WIDTH:
                    problems.append({"revision": hexid(revision), "problem": f"a sampled window {low}-{high} the eyedropper cannot make"})
                if high - low < 2 * SAMPLE_HALF_WIDTH and low != 0 and high != 100:
                    problems.append({"revision": hexid(revision), "problem": f"a sampled window {low}-{high} narrower than +/-10 away from the range ends"})
                if amount != (SAMPLE_AMOUNT_WHEN_ZERO if was == 0 else was):
                    problems.append({"revision": hexid(revision), "problem": f"a sample set amount {amount} on a colour whose amount was {was}"})
        if old == new:
            continue
        changes += 1
        allowed = kind in DEFRINGE_CHANGING_KINDS
        if kind == "edit.lens" and edit_kind not in EDIT_KINDS:
            allowed = False
        if not allowed:
            problems.append({"revision": hexid(revision), "problem": f"the defringe changed in a {kind or 'unknown'} revision"
                             + (f" ({edit_kind})" if kind == "edit.lens" else "")})
    facts["s17dDefringeChanges"] = {"revisionsChangingDefringe": changes, "samples": samples}
    report.check("V177-defringe-changes", "a defringe changes only through an edit.lens setDefringe or sampleDefringe patch, a recovery, a "
                 "snapshot apply, Paste / Paste from Previous / Sync / Reset or a preset (never Auto Tone, a lens batch or any other "
                 "kind); every sampled window is one the eyedropper can make (at most +/-10 wide, amount 5 when it was 0, else "
                 "unchanged)", not problems, [], problems[:20])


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
CREATE TABLE recovery_checkpoints(gesture_id BLOB, recipe BLOB);
"""
_ASSET = "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"


def _params(**changes):
    return dict(history.DEFRINGE_DEFAULT, **changes)


def _recipe(defringe=None, graph=3, exposure=None, crop=False, vignette=False, order=None):
    operations = []
    if exposure is not None:
        operations.append({"id": "exposure", "params": {"ev": exposure}, "version": 1})
    if crop:
        operations.append({"id": "crop", "params": {"angle": 0, "aspect": "original", "bottom": 0.9, "constrain": False, "flipH": False,
                                                    "left": 0.1, "quarterTurns": 0, "right": 0.9, "top": 0.1}, "version": 1})
    if defringe is not None:
        operations.append({"id": "defringe", "params": defringe, "version": 1})
    if vignette:
        operations.append({"id": "postCropVignette", "params": {"amount": -20, "feather": 50, "highlights": 0, "midpoint": 50, "roundness": 0,
                                                                "style": "highlightPriority"}, "version": 1})
    if order is not None:
        operations = [next(op for op in operations if op["id"] == name) for name in order]
    return json.dumps({"acceptedArtifacts": [], "graphVersion": graph, "maskRoots": [], "operations": operations, "profileDependencies": [],
                       "providerConfig": {"decoderSelection": "providerDefault", "kind": "cameraRaw"}, "schemaVersion": 1,
                       "sourceAssetID": _ASSET}, sort_keys=True, separators=(",", ":")).encode()


class _Catalog:
    def __init__(self):
        self.db = sqlite3.connect(":memory:")
        self.db.executescript(SELF_TEST_SCHEMA)
        self.variant = uuid.uuid4().bytes
        self.db.execute("INSERT INTO variants VALUES (?, ?, NULL)", (self.variant, uuid.UUID(_ASSET).bytes))
        self.head = self.revision(None, _recipe(graph=1), graph=1, parent=None)

    def revision(self, command, recipe, graph=3, parent="head"):
        identifier = uuid.uuid4().bytes
        self.db.execute("INSERT INTO revisions VALUES (?, ?, ?, ?, ?, ?)",
                        (identifier, self.variant, self.head if parent == "head" else parent, command, recipe, graph))
        return identifier

    def command(self, kind, patch, recipe, graph=3):
        command = uuid.uuid4().bytes
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, json.dumps({"patch": patch}, sort_keys=True).encode()))
        self.head = self.revision(command, recipe, graph=graph)

    def run(self):
        report, facts = _Report(), {}
        verify_s17d(self.db, report, facts)
        return report.results, facts


def _scenario(catalog):
    """A valid history: an amount, a hue endpoint, a sample (amount was 0), a sample at the range end, a paste, a recovery."""
    catalog.command("edit.lens", {"lens": {"edit": "setDefringe", "field": "purpleAmount", "value": 7}}, _recipe(_params(purpleAmount=7)))
    catalog.command("edit.lens", {"lens": {"edit": "setDefringe", "field": "purpleHueLo", "value": 20}},
                    _recipe(_params(purpleAmount=7, purpleHueLo=20)))
    catalog.command("edit.lens", {"lens": {"amount": 5, "color": "green", "edit": "sampleDefringe", "hueHi": 56, "hueLo": 36}},
                    _recipe(_params(purpleAmount=7, purpleHueLo=20, greenAmount=5, greenHueLo=36, greenHueHi=56)))
    catalog.command("edit.lens", {"lens": {"amount": 7, "color": "purple", "edit": "sampleDefringe", "hueHi": 100, "hueLo": 87}},
                    _recipe(_params(purpleAmount=7, purpleHueLo=87, purpleHueHi=100, greenAmount=5, greenHueLo=36, greenHueHi=56)))
    catalog.command("edit.exposure", {"setExposure": {"ev": 0.5}},
                    _recipe(_params(purpleAmount=7, purpleHueLo=87, purpleHueHi=100, greenAmount=5, greenHueLo=36, greenHueHi=56), exposure=0.5,
                            crop=True, vignette=True))
    catalog.command("develop.paste", {}, _recipe(_params(greenAmount=2), exposure=0.5, crop=True, vignette=True))
    catalog.command("edit.recover", {}, _recipe(exposure=0.5, crop=True, vignette=True))


def self_test():
    outcomes = []

    def expect(name, results, failing):
        failed = sorted(identifier for identifier, (passed, _) in results.items() if not passed)
        ok = failed == sorted(failing)
        outcomes.append({"case": name, "failed": failed, "expected": sorted(failing), "result": "PASS" if ok else "FAIL"})

    def check(name, ok, detail=None):
        outcomes.append({"case": name, "result": "PASS" if ok else "FAIL", "detail": detail})

    catalog = _Catalog()
    _scenario(catalog)
    results, facts = catalog.run()
    expect("valid history", results, [])
    check("valid history facts", facts.get("s17dDefringe") == {"revisionsWithDefringe": 6, "revisionsRenderingDefringe": 6}
          and facts.get("s17dDefringeChanges") == {"revisionsChangingDefringe": 6, "samples": 2}, facts)

    for name, params in (("an amount of 21", _params(purpleAmount=21)), ("a hue endpoint of 101", _params(greenHueHi=101)),
                         ("an inverted window", _params(purpleHueLo=71)), ("every field at its default", _params()),
                         ("a fraction", _params(greenAmount=2.5)), ("a boolean", _params(purpleAmount=True)),
                         ("a missing key", {key: value for key, value in _params(purpleAmount=3).items() if key != "greenHueLo"}),
                         ("an extra key", dict(_params(purpleAmount=3), radius=3))):
        catalog = _Catalog()
        catalog.command("develop.paste", {}, _recipe(params))
        expect(f"{name} (V176)", catalog.run()[0], ["V176-defringe-operations"])

    catalog = _Catalog()
    catalog.command("develop.paste", {}, _recipe(_params(purpleAmount=3), graph=2), graph=2)
    expect("defringe in a graph-2 recipe (V176)", catalog.run()[0], ["V176-defringe-operations"])

    catalog = _Catalog()
    catalog.command("develop.paste", {}, _recipe(_params(purpleAmount=3), crop=True, order=["defringe", "crop"]))
    expect("defringe before crop (V176)", catalog.run()[0], ["V176-defringe-operations"])

    catalog = _Catalog()
    catalog.command("develop.paste", {}, _recipe(_params(purpleAmount=3), vignette=True, order=["postCropVignette", "defringe"]))
    expect("defringe after postCropVignette (V176)", catalog.run()[0], ["V176-defringe-operations"])

    catalog = _Catalog()
    catalog.head = catalog.revision(None, _recipe(_params(purpleAmount=3)), parent=None)
    expect("an import baseline with defringe (V176)", catalog.run()[0], ["V176-defringe-operations"])

    catalog = _Catalog()
    catalog.db.execute("INSERT INTO recovery_checkpoints VALUES (?, ?)", (uuid.uuid4().bytes, _recipe(_params(greenHueLo=61))))
    expect("a checkpoint with an inverted window (V176)", catalog.run()[0], ["V176-defringe-operations"])

    catalog = _Catalog()
    catalog.command("edit.exposure", {"setExposure": {"ev": 0.5}}, _recipe(_params(purpleAmount=3), exposure=0.5))
    expect("an exposure edit that changed defringe (V177)", catalog.run()[0], ["V177-defringe-changes"])

    # Every kind that can carry defringe values may change them (one catalog per kind).
    for kind in sorted(DEFRINGE_CHANGING_KINDS - {"edit.lens"}):
        catalog = _Catalog()
        catalog.command(kind, {}, _recipe(_params(purpleAmount=3, greenHueLo=20)))
        catalog.command(kind, {}, _recipe())
        expect(f"{kind} may change defringe (V177)", catalog.run()[0], [])
    check("the allowed kinds are exactly the nine that can carry defringe values",
          sorted(DEFRINGE_CHANGING_KINDS) == ["develop.applyPreset", "develop.paste", "develop.pastePrevious", "develop.reset",
                                              "develop.resetToDefaults", "develop.sync", "edit.lens", "edit.recover", "snapshot.apply"])
    # A kind that cannot carry them fails: Auto Tone, the lens batches, another edit, an unknown kind.
    for kind in ("develop.autoTone", "develop.lensDefaults", "develop.lensUpdate", "develop.importDefaults", "edit.tone", "edit.artifacts", "metadata.set",
                 "develop.somethingNew", ""):
        catalog = _Catalog()
        catalog.command(kind, {}, _recipe(_params(purpleAmount=3)))
        expect(f"{kind or 'an empty kind'} changing defringe fails (V177)", catalog.run()[0], ["V177-defringe-changes"])
    # … and the same kinds pass when they leave defringe as it was.
    catalog = _Catalog()
    catalog.command("develop.paste", {}, _recipe(_params(purpleAmount=3)))
    catalog.command("develop.autoTone", {}, _recipe(_params(purpleAmount=3), exposure=0.25))
    catalog.command("develop.lensDefaults", {}, _recipe(_params(purpleAmount=3), exposure=0.25, crop=True))
    expect("Auto Tone and Lens Defaults that leave defringe alone pass (V177)", catalog.run()[0], [])

    catalog = _Catalog()
    catalog.command("edit.lens", {"lens": {"edit": "setManual", "field": "distortion", "source": None, "value": 5}}, _recipe(_params(purpleAmount=3)))
    expect("a Manual-tab lens edit that changed defringe (V177)", catalog.run()[0], ["V177-defringe-changes"])

    catalog = _Catalog()
    catalog.command("edit.lens", {"lens": {"amount": 5, "color": "purple", "edit": "sampleDefringe", "hueHi": 80, "hueLo": 40}},
                    _recipe(_params(purpleAmount=5, purpleHueLo=40, purpleHueHi=80)))
    expect("a sampled window 40 wide (V177)", catalog.run()[0], ["V177-defringe-changes"])

    catalog = _Catalog()
    catalog.command("edit.lens", {"lens": {"amount": 5, "color": "purple", "edit": "sampleDefringe", "hueHi": 55, "hueLo": 45}},
                    _recipe(_params(purpleAmount=5, purpleHueLo=45, purpleHueHi=55)))
    expect("a sampled window narrower than +/-10 away from the ends (V177)", catalog.run()[0], ["V177-defringe-changes"])

    catalog = _Catalog()
    catalog.command("edit.lens", {"lens": {"amount": 9, "color": "green", "edit": "sampleDefringe", "hueHi": 60, "hueLo": 40}},
                    _recipe(_params(greenAmount=9)))
    expect("a sample that set an amount other than 5 on a colour at 0 (V177)", catalog.run()[0], ["V177-defringe-changes"])

    # expected_defringe and label_of (what V171 applies).
    base = _params(purpleAmount=4)
    check("setDefringe clamps to the range", expected_defringe(base, {"edit": "setDefringe", "field": "greenAmount", "value": 99})["greenAmount"] == 20)
    check("a low endpoint stops at the high one", expected_defringe(base, {"edit": "setDefringe", "field": "purpleHueLo", "value": 90})["purpleHueLo"] == 70)
    check("a high endpoint stops at the low one", expected_defringe(base, {"edit": "setDefringe", "field": "greenHueHi", "value": 10})["greenHueHi"] == 40)
    check("a sample sets one colour's three numbers",
          expected_defringe(base, {"edit": "sampleDefringe", "color": "green", "amount": 5, "hueLo": 12, "hueHi": 32})
          == _params(purpleAmount=4, greenAmount=5, greenHueLo=12, greenHueHi=32))
    check("an invalid sampled window changes nothing",
          expected_defringe(base, {"edit": "sampleDefringe", "color": "green", "amount": 5, "hueLo": 50, "hueHi": 32}) == base)
    check("another lens edit leaves defringe alone", expected_defringe(base, {"edit": "setEnabled", "on": True}) == base)
    check("labels", [label_of({"edit": "setDefringe", "field": field, "value": 1}) for field in
                     ("purpleAmount", "purpleHueLo", "purpleHueHi", "greenAmount", "greenHueLo", "greenHueHi")]
          == ["Purple Amount", "Purple Hue", "Purple Hue", "Green Amount", "Green Hue", "Green Hue"]
          and label_of({"edit": "sampleDefringe", "color": "purple", "amount": 5, "hueLo": 1, "hueHi": 2}) == "Sample Purple Fringe"
          and label_of({"edit": "sampleDefringe", "color": "blue", "amount": 5, "hueLo": 1, "hueHi": 2}) is None
          and label_of({"edit": "setDefringe", "field": "radius", "value": 1}) is None)
    try:
        expected_defringe(base, {"edit": "setDefringe", "field": "purpleAmount", "value": "5"})
        check("a malformed setDefringe raises", False)
    except history.RecipeError:
        check("a malformed setDefringe raises", True)

    # The verifier's parser against the committed S17d seeds and goldens (when they exist).
    import os
    root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Fixtures", "recipes")
    seeds_path, golden_path = os.path.join(root, "s17d-seed-expect.json"), os.path.join(root, "s17d-golden.json")
    if os.path.exists(seeds_path):
        with open(seeds_path, encoding="utf-8") as handle:
            seeds = json.load(handle)
        disagreements = []
        for name, seed in sorted(seeds["seeds"].items()):
            try:
                history.parse_recipe(seed["bytes"].encode(), seeds["asset"])
                observed = "ok"
            except history.RecipeError:
                observed = "rejected"
            if (observed == "ok") != (seed["parser"] == "ok"):
                disagreements.append(name)
        outcomes.append({"case": f"{len(seeds['seeds'])} S17d seeds under the verifier's parser", "disagreements": disagreements,
                         "result": "PASS" if not disagreements else "FAIL"})
    else:
        outcomes.append({"case": "S17d seeds under the verifier's parser", "result": "FAIL", "detail": "s17d-seed-expect.json is missing"})
    if os.path.exists(golden_path):
        with open(golden_path, encoding="utf-8") as handle:
            golden = json.load(handle)
        wrong = [recipe["name"] for recipe in golden["recipes"]
                 if history.parse_recipe(recipe["bytes"].encode(), golden["asset"])["defringe"] != recipe["defringe"]]
        outcomes.append({"case": f"{len(golden['recipes'])} S17d goldens parse to their stated values", "wrong": wrong,
                         "result": "PASS" if not wrong else "FAIL"})
    else:
        outcomes.append({"case": "S17d goldens", "result": "FAIL", "detail": "s17d-golden.json is missing"})

    failed = [outcome for outcome in outcomes if outcome["result"] != "PASS"]
    print(json.dumps({"tool": "catalog_defringe_checks self-test", "cases": len(outcomes), "failed": failed,
                      "result": "PASS" if not failed else "FAIL"}, indent=2, sort_keys=True))
    return 0 if not failed else 1


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    print(__doc__)
    sys.exit(2)
