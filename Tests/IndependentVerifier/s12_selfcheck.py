#!/usr/bin/env python3
"""S12 self-check of the independent verifier's colorGrade rules. Standard library only, read-only.

Runs the verifier's own recipe parser (catalog_history_checks.py) and its V126-V128 checks over the
S12 fixtures (Tests/Fixtures/recipes/s12-golden.json and s12-seed-expect.json, and the committed
seed files), and over small in-memory catalogs built here, and requires:
  - every golden recipe to parse to exactly the values the fixture lists, with no V76/V77 finding,
    and the verifier's render-identity rule to agree with the fixture's `gradeNode`;
  - every seed: the strict parser accepts it exactly when the fixture says the parser outcome is "ok";
    the committed seed file is the fixture's bytes;
  - V126/V127/V128 to PASS on a history of well-formed edit.grade commands (a hue stored at
    saturation 0, each component, Balance, Blending, a field returned to its default);
  - V126 to FAIL when a command changed more than its patch says or carries the wrong kind, and V127
    to FAIL on a wrong label;
  - the pure oracle s12_grade.py to agree with the verifier's parser on recipe and render identity.

Prints one JSON object and exits 0 only when every check passes.
Usage: python3 Tests/IndependentVerifier/s12_selfcheck.py
"""
import json
import os
import sqlite3
import sys
import uuid

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import catalog_history_checks as checks  # noqa: E402
import s12_grade as oracle  # noqa: E402

FIXTURES = os.path.abspath(os.path.join(HERE, "..", "Fixtures"))
ASSET = "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"
PINNED = {"decoderSelection": "pinned", "decoderVersion": "9", "kind": "cameraRaw", "providerID": "apple.cirawfilter"}
RANGES = ("shadows", "midtones", "highlights", "global")


def load(name):
    with open(os.path.join(FIXTURES, "recipes", name), encoding="utf-8") as handle:
        return json.load(handle)


class Report:
    def __init__(self):
        self.results = {}

    def check(self, identifier, description, passed, expected, found):
        self.results[identifier] = {"pass": bool(passed), "found": found}


def grade(balance=0, blending=50, **ranges):
    """grade(shadows=(220, 20, 0), balance=20) -> the verifier's parsed form."""
    out = checks.default_grade()
    for name, (hue, sat, lum) in ranges.items():
        out[name] = {"hue": hue, "sat": sat, "lum": lum}
    out["balance"], out["blending"] = balance, blending
    return out


def recipe(values=None, presence=None, graph=3):
    operations = []
    if presence and any(presence.values()):
        operations.append({"id": "presence", "params": presence, "version": 1})
    if values is not None and values != checks.default_grade():
        operations.append({"id": "colorGrade", "params": values, "version": 1})
    document = {"acceptedArtifacts": [], "graphVersion": graph, "maskRoots": [], "operations": operations, "profileDependencies": [],
                "providerConfig": PINNED, "schemaVersion": 1, "sourceAssetID": ASSET}
    return json.dumps(document, sort_keys=True, separators=(",", ":")).encode()


def catalog(steps):
    """An in-memory catalog with only the tables V126-V128 read. `steps`: (kind, patch, label, grade, presence)."""
    connection = sqlite3.connect(":memory:")
    connection.executescript(
        """CREATE TABLE revisions(revision_id BLOB PRIMARY KEY, parent_revision BLOB, command_id BLOB, recipe BLOB);
           CREATE TABLE commands(command_id BLOB PRIMARY KEY, kind TEXT, intent BLOB);
           CREATE TABLE history_events(command_id BLOB, label TEXT);""")
    parsed = {}
    base = uuid.uuid4().bytes
    data = recipe()
    connection.execute("INSERT INTO revisions VALUES (?, NULL, NULL, ?)", (base, data))
    parsed[base] = checks.parse_recipe(data, ASSET)
    parent = base
    for kind, patch, label, values, presence in steps:
        revision, command = uuid.uuid4().bytes, uuid.uuid4().bytes
        data = recipe(values, presence)
        connection.execute("INSERT INTO revisions VALUES (?, ?, ?, ?)", (revision, parent, command, data))
        # "__non-object-intent__": an intent that is valid JSON but not an object (a reported problem, never a crash).
        intent = b'["edit"]' if patch == "__non-object-intent__" else \
            json.dumps({"action": "edit", "patch": patch}, sort_keys=True, separators=(",", ":")).encode()
        connection.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, intent))
        connection.execute("INSERT INTO history_events VALUES (?, ?)", (command, label))
        parsed[revision] = checks.parse_recipe(data, ASSET)
        parent = revision
    return connection, parsed


def run_checks(steps):
    connection, parsed = catalog(steps)
    report, facts = Report(), {}
    checks.verify_s12(connection, report, facts, parsed)
    connection.close()
    return report.results, facts


def step(field, value, label, values, kind="edit.grade", presence=None):
    return (kind, {"setGrade": {"field": field, "value": value}}, label, values, presence)


def oracle_form(parsed_grade):
    values = {name: [parsed_grade[name]["hue"], parsed_grade[name]["sat"], parsed_grade[name]["lum"]] for name in RANGES}
    values["balance"], values["blending"] = parsed_grade["balance"], parsed_grade["blending"]
    return values


def main():
    golden, seeds = load("s12-golden.json"), load("s12-seed-expect.json")
    failures = []

    def require(condition, label):
        if not condition:
            failures.append(label)

    for item in golden["recipes"]:
        data = item["bytes"].encode()
        try:
            content = checks.parse_recipe(data, golden["asset"])
        except checks.RecipeError as error:
            require(False, f"{item['name']}: {error}")
            continue
        graph, names = checks.recipe_outline(data)
        require(content["graph"] == 3 and content["hundredths"] == item["exposureHundredths"], f"{item['name']}: graph or exposure")
        require(content["tone"] == item["tone"] and content["presence"] == item["presence"], f"{item['name']}: tone or presence")
        require(content["mixer"] == {key: item["mixer"][key] for key in ("mode", "hue", "saturation", "luminance", "gray")},
                f"{item['name']}: mixer")
        require(content["grade"] == item["grade"], f"{item['name']}: grade")
        require(checks.grade_renders(content["grade"]) == item["gradeNode"], f"{item['name']}: render identity")
        require(oracle.is_render_identity(oracle_form(content["grade"])) == (not item["gradeNode"]), f"{item['name']}: oracle render identity")
        require(oracle.is_recipe_identity(oracle_form(content["grade"])) == ("colorGrade" not in item["kinds"]),
                f"{item['name']}: oracle recipe identity")
        require(names == item["kinds"] and checks.graph_slot_problems(graph, names) == [], f"{item['name']}: V76")
        require(all(name in checks.AVAILABLE_OPERATIONS for name in names), f"{item['name']}: V77")
        require(data == json.dumps(json.loads(data), sort_keys=True, separators=(",", ":")).encode(), f"{item['name']}: not canonical bytes")

    for name, seed in sorted(seeds["seeds"].items()):
        with open(os.path.join(FIXTURES, "fuzz-seeds", "recipe", name), "rb") as handle:
            data = handle.read()
        require(data == seed["bytes"].encode(), f"{name}: the seed file is not the fixture's bytes")
        try:
            checks.parse_recipe(data, seeds["asset"])
            accepted = True
        except checks.RecipeError:
            accepted = False
        require(accepted == (seed["parser"] == "ok"), f"{name}: strict parser {'accepted' if accepted else 'rejected'} it")

    # A well-formed history: a hue stored before any saturation, each component, Balance, Blending, and a
    # field returned to its default (the operation stays while another value is stored).
    good = [
        step("shadows.hue", 220, "Shadows Hue", grade(shadows=(220, 0, 0))),
        step("shadows.sat", 20, "Shadows Saturation", grade(shadows=(220, 20, 0))),
        step("highlights.hue", 40, "Highlights Hue", grade(shadows=(220, 20, 0), highlights=(40, 0, 0))),
        step("highlights.sat", 25, "Highlights Saturation", grade(shadows=(220, 20, 0), highlights=(40, 25, 0))),
        step("balance", 20, "Color Grading Balance", grade(20, shadows=(220, 20, 0), highlights=(40, 25, 0))),
        step("blending", 30, "Color Grading Blending", grade(20, 30, shadows=(220, 20, 0), highlights=(40, 25, 0))),
        step("global.lum", -10, "Global Luminance", grade(20, 30, shadows=(220, 20, 0), highlights=(40, 25, 0), **{"global": (0, 0, -10)})),
        step("midtones.lum", 4, "Midtones Luminance",
             grade(20, 30, shadows=(220, 20, 0), midtones=(0, 0, 4), highlights=(40, 25, 0), **{"global": (0, 0, -10)})),
        step("shadows.sat", 0, "Shadows Saturation",
             grade(20, 30, shadows=(220, 0, 0), midtones=(0, 0, 4), highlights=(40, 25, 0), **{"global": (0, 0, -10)})),
    ]
    results, facts = run_checks(good)
    for identifier in ("V126-grade-edit-patches", "V127-grade-edit-labels", "V128-grade-recipe-identity"):
        require(results.get(identifier, {}).get("pass") is True, f"{identifier} on a well-formed history: {results.get(identifier)}")
    # Only the first step (a hue at saturation 0) is stored without a render node.
    require(facts.get("s12Recipes") == {"withColorGrade": 9, "gradeStoredWithoutNode": 1, "commands": {"edit.grade": 9}}, f"facts: {facts}")

    # Back to every default: the operation leaves the recipe (the revision's recipe has no colorGrade).
    back = [step("blending", 100, "Color Grading Blending", grade(blending=100)), step("blending", 50, "Color Grading Blending", grade())]
    results, facts = run_checks(back)
    require(results["V126-grade-edit-patches"]["pass"] is True and facts["s12Recipes"]["withColorGrade"] == 1,
            f"a field returned to its default removes the operation: {results} {facts}")

    faults = {
        # ADR-140 rebase (orchestrator 2026-11-22): an intent without a patch, or not an object, is reported, never a crash.
        "a command whose intent has no patch": ([("edit.grade", None, "Shadows Hue", grade(shadows=(220, 0, 0)), None)], "V126-grade-edit-patches"),
        "a command whose intent is not an object": ([("edit.grade", "__non-object-intent__", "Shadows Hue", grade(shadows=(220, 0, 0)), None)], "V126-grade-edit-patches"),
        "a hue patch that also changed the saturation": ([step("shadows.hue", 220, "Shadows Hue", grade(shadows=(220, 1, 0)))],
                                                         "V126-grade-edit-patches"),
        "a patch whose value is not in the recipe": ([step("balance", 20, "Color Grading Balance", grade(19))], "V126-grade-edit-patches"),
        "a patch that changed another range": ([step("shadows.sat", 20, "Shadows Saturation", grade(highlights=(0, 20, 0)))],
                                               "V126-grade-edit-patches"),
        "a grade patch that also changed presence": (
            [step("blending", 100, "Color Grading Blending", grade(blending=100), presence={"saturation": 0, "vibrance": 5})],
            "V126-grade-edit-patches"),
        "an unknown field": ([step("shadows.tint", 5, "Shadows Tint", grade(shadows=(5, 0, 0)))], "V126-grade-edit-patches"),
        "a setGrade patch under another command kind": (
            [step("balance", 20, "Color Grading Balance", grade(20), kind="edit.tone")], "V126-grade-edit-patches"),
        "a patch that is not setGrade under edit.grade": (
            [("edit.grade", {"setPresence": {"field": "vibrance", "value": 5}}, "Vibrance", None, {"saturation": 0, "vibrance": 5})],
            "V126-grade-edit-patches"),
        "a wrong history label": ([step("shadows.hue", 220, "Shadows Saturation", grade(shadows=(220, 0, 0)))], "V127-grade-edit-labels"),
        "the short label of Balance": ([step("balance", 20, "Balance", grade(20))], "V127-grade-edit-labels"),
    }
    for name, (steps, identifier) in faults.items():
        results, _ = run_checks(steps)
        require(results.get(identifier, {}).get("pass") is False, f"{identifier} did not find: {name}")

    # V128: a colorGrade in a graph-2 recipe cannot be built through the parser (it rejects it), so the rule is
    # exercised on a hand-made parsed entry.
    connection, parsed = catalog([])
    forged = dict(next(iter(parsed.values())), graph=2, grade=grade(shadows=(220, 20, 0)))
    parsed[uuid.uuid4().bytes] = forged
    report, facts = Report(), {}
    checks.verify_s12(connection, report, facts, parsed)
    connection.close()
    require(report.results["V128-grade-recipe-identity"]["pass"] is False, "V128 did not find a colorGrade outside graph 3")

    result = {"task": "S12", "check": "verifier colorGrade self-check", "recipes": len(golden["recipes"]), "seeds": len(seeds["seeds"]),
              "faultCases": len(faults) + 1, "failures": failures, "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
