#!/usr/bin/env python3
"""S14 self-check of the independent verifier's Clarity/Texture and Dehaze rules. Standard library only,
read-only (the synthetic database is in memory).

Runs the verifier's own recipe parser (catalog_history_checks.parse_recipe), its V136 helper
(detail_band_command_problems) and its V136-V138 checks (verify_detail_band, on a synthetic in-memory
database) over the S14 fixtures (Tests/Fixtures/recipes/s14-golden.json and s14-seed-expect.json, and the
committed seed files) and over hand-written command intents, and requires:
  - every golden recipe without Dehaze to parse, with exactly the Clarity and Texture the fixture records
    (None for both 0), and no V76/V77 finding; every golden with a later Dehaze version (2) to be refused;
  - every seed to be the committed file, accepted exactly when the fixture's parser outcome is "ok";
  - V136 to accept the intents the app writes and to object to each wrong one (the other field's label, a
    recipe that differs from the patch, the other field changed, something else changed, a no-op revision,
    a value out of range, an unknown field, a fraction);
  - V138 (ADR-130) to pass on a clean database and on one with a dehaze v1 recipe, checkpoint and edit.dehaze command,
    and to fail on one with a later dehaze version, a zero or out-of-range amount, or another Dehaze command kind;
  - the operator oracle's own self-check (s14_detailband.py selfcheck) to pass.

Prints one JSON object and exits 0 only when every check passes.
Usage: python3 Tests/IndependentVerifier/s14_selfcheck.py
"""
import json
import os
import sqlite3
import subprocess
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import catalog_history_checks as checks  # noqa: E402

FIXTURES = os.path.abspath(os.path.join(HERE, "..", "Fixtures"))


def load(name):
    with open(os.path.join(FIXTURES, "recipes", name), encoding="utf-8") as handle:
        return json.load(handle)


def strict(data, asset):
    try:
        return checks.parse_recipe(data, asset), None
    except checks.RecipeError as error:
        return None, str(error)


def recipe(band=None, hundredths=0, sharpen=None):
    return {"pinned": True, "decoder": "8", "hundredths": hundredths, "artifacts": [], "graph": 3,
            "tone": dict.fromkeys(checks.TONE_FIELDS, 0), "whiteBalance": None, "sharpen": sharpen, "noiseReduction": None,
            "detailBand": None if band is None else {"clarity": 0, "texture": 0, **band}}


def intent(field, value):
    return {"action": "edit", "patch": {"setDetailBand": {"field": field, "value": value}}}


class Report:
    def __init__(self):
        self.results = {}

    def check(self, identifier, description, passed, expected, actual):
        self.results[identifier] = bool(passed)


def synthetic_database(dehaze_revision=False, dehaze_checkpoint=False, dehaze_command=False, haze=None, command_kind="edit.dehaze"):
    """A minimal in-memory database with the tables V136-V138 read."""
    connection = sqlite3.connect(":memory:")
    connection.executescript("""
        CREATE TABLE commands(command_id BLOB PRIMARY KEY, kind TEXT, intent BLOB);
        CREATE TABLE revisions(revision_id BLOB PRIMARY KEY, command_id BLOB, recipe BLOB);
        CREATE TABLE history_events(command_id BLOB, label TEXT);
        CREATE TABLE recovery_checkpoints(gesture_id BLOB PRIMARY KEY, recipe BLOB);
    """)
    clean = b'{"operations":[{"id":"detailBand","params":{"clarity":0,"texture":50},"version":1}]}'
    haze = haze or b'{"operations":[{"id":"dehaze","params":{"amount":16},"version":1}]}'
    connection.execute("INSERT INTO commands VALUES (?, ?, ?)", (b"c1", "edit.exposure", b"{}"))
    connection.execute("INSERT INTO revisions VALUES (?, ?, ?)", (b"r1", b"c1", haze if dehaze_revision else clean))
    connection.execute("INSERT INTO recovery_checkpoints VALUES (?, ?)", (b"g1", haze if dehaze_checkpoint else clean))
    if dehaze_command:
        connection.execute("INSERT INTO commands VALUES (?, ?, ?)", (b"c2", command_kind, b"{}"))
    return connection


def v138(connection):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    report = Report()
    facts = {}
    checks.verify_detail_band(connection, rows, report, facts, {}, {})
    return report.results


def main():
    golden, seeds = load("s14-golden.json"), load("s14-seed-expect.json")
    asset = golden["asset"]
    failures = []

    def require(condition, label):
        if not condition:
            failures.append(label)

    require(golden["detailBandDefaults"] == {f: d for f, (_, _, d) in checks.DETAIL_BAND_FIELDS.items()}, "detailBand defaults differ")
    require("detailBand" in checks.AVAILABLE_OPERATIONS and "dehaze" in checks.AVAILABLE_OPERATIONS, "available operations")

    for fixture in golden["fixtures"]:
        data = fixture["bytes"].encode()
        content, error = strict(data, asset)
        if fixture["parser"] != "ok":
            # The later-version Dehaze goldens, and the version-2 detailBand goldens while the app's DetailBandV2Switch is off.
            require(content is None and error is not None, f"{fixture['name']}: a recipe the fixture says is {fixture['parser']} parsed")
            continue
        require(content is not None, f"{fixture['name']}: {error}")
        if content is None:
            continue
        require(content["detailBand"] == fixture["detailBand"], f"{fixture['name']}: detailBand {content['detailBand']}")
        require(content["detailBandVersion"] == fixture["detailBandVersion"],
                f"{fixture['name']}: detailBand version {content['detailBandVersion']} (ADR-095.3)")
        require(content["hundredths"] == fixture["exposureHundredths"] and content["tone"] == fixture["tone"], f"{fixture['name']}: values")
        graph, names = checks.recipe_outline(data)
        require(checks.graph_slot_problems(graph, names) == [], f"{fixture['name']}: V76")
        require(all(name in checks.AVAILABLE_OPERATIONS for name in names), f"{fixture['name']}: V77")
        require((content["detailBand"] is not None) == fixture["detailBandNode"], f"{fixture['name']}: detailBandNode")

    for name, seed in sorted(seeds["seeds"].items()):
        with open(os.path.join(FIXTURES, "fuzz-seeds", "recipe", name), "rb") as handle:
            data = handle.read()
        require(data == seed["bytes"].encode(), f"{name}: the seed file is not the fixture's bytes")
        content, error = strict(data, asset)
        require((content is not None) == (seed["parser"] == "ok"), f"{name}: strict parser said {error or 'ok'}")

    v136 = checks.detail_band_command_problems
    accepted = [
        ("texture", intent("texture", 50), "Texture", recipe({"texture": 50}), recipe()),
        ("clarity with texture kept", intent("clarity", -20), "Clarity", recipe({"texture": 50, "clarity": -20}), recipe({"texture": 50})),
        ("back to 0", intent("texture", 0), "Texture", recipe(), recipe({"texture": 50})),
        ("with other edits kept", intent("clarity", 100), "Clarity", recipe({"clarity": 100}, 37, {"amount": 40}),
         recipe(None, 37, {"amount": 40})),
    ]
    for name, command, label, after, before in accepted:
        require(v136(command, label, after, before) == [], f"V136 objects to {name}: {v136(command, label, after, before)}")
    refused = [
        ("label of the other field", intent("texture", 50), "Clarity", recipe({"texture": 50}), recipe()),
        ("recipe differs from the patch", intent("texture", 50), "Texture", recipe({"texture": 51}), recipe()),
        ("the other field changed", intent("texture", 50), "Texture", recipe({"texture": 50, "clarity": 5}), recipe()),
        ("something else changed", intent("texture", 50), "Texture", recipe({"texture": 50}, 37), recipe()),
        ("sharpening changed", intent("texture", 50), "Texture", recipe({"texture": 50}, 0, {"amount": 40}), recipe()),
        ("no change", intent("texture", 50), "Texture", recipe({"texture": 50}), recipe({"texture": 50})),
        ("out of range", intent("clarity", -101), "Clarity", recipe({"clarity": -100}), recipe()),
        ("unknown field", intent("dehaze", 16), "Dehaze", recipe(), recipe()),
        ("fractional value", intent("texture", 12.5), "Texture", recipe({"texture": 12}), recipe()),
        ("not a detailBand patch", {"action": "edit", "patch": {"setSharpen": {"field": "amount", "value": 40}}}, "Texture",
         recipe({"texture": 50}), recipe()),
    ]
    for name, command, label, after, before in refused:
        require(v136(command, label, after, before) != [], f"V136 accepts {name}")

    require(v138(synthetic_database()).get("V138-dehaze-v1") is True, "V138 fails on a clean database")
    require(v138(synthetic_database(True, True, True)).get("V138-dehaze-v1") is True, "V138 fails on dehaze v1 and edit.dehaze")
    for haze in (b'{"operations":[{"id":"dehaze","params":{"amount":16},"version":2}]}',
                 b'{"operations":[{"id":"dehaze","params":{"amount":0},"version":1}]}',
                 b'{"operations":[{"id":"dehaze","params":{"amount":101},"version":1}]}',
                 b'{"operations":[{"id":"dehaze","params":{"amount":16,"x":1},"version":1}]}'):
        for variant in ("dehaze_revision", "dehaze_checkpoint"):
            require(v138(synthetic_database(**{variant: True}, haze=haze)).get("V138-dehaze-v1") is False, f"V138 passes {variant} {haze}")
    require(v138(synthetic_database(dehaze_command=True, command_kind="edit.dehazeOther")).get("V138-dehaze-v1") is False,
            "V138 passes another Dehaze command kind")

    oracle = subprocess.run([sys.executable, "-B", os.path.join(HERE, "s14_detailband.py"), "selfcheck"], capture_output=True, text=True)
    require(oracle.returncode == 0, "s14_detailband.py selfcheck failed: " + oracle.stdout[-400:])

    result = {"task": "S14", "check": "verifier Clarity/Texture and Dehaze self-check", "goldens": len(golden["fixtures"]),
              "seeds": len(seeds["seeds"]), "accepted": len(accepted), "refused": len(refused), "failures": failures,
              "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
