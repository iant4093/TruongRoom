#!/usr/bin/env python3
"""S08 self-check of the independent verifier's white balance rules. Standard library only, read-only.

Runs the verifier's own recipe parser (catalog_history_checks.parse_recipe) and its V120 helper
(white_balance_command_problems) over the S08 fixtures (Tests/Fixtures/recipes/s08-golden.json and
s08-seed-expect.json, and the committed seed files) and over hand-written command intents, and requires:
  - every golden recipe to parse, with exactly the white balance, exposure and tone the fixture records
    (None for As Shot), and no V76/V77 finding;
  - every seed to be the committed file, accepted exactly when the fixture's parser outcome is "ok";
  - V120 to accept the intents the app writes (a row, the picker, As Shot, a reset back to As Shot) and
    to object to each wrong one (a label of another change, a recipe that differs from the patch, a
    change besides the white balance, an Auto without its algorithm, a no-op revision);
  - the temperature track mapping of the operator sheet (mired, 2000 K left, 50000 K right) and the
    As-Shot rounding (half away from zero) computed here to agree with the fixture table below, which
    the Swift unit tests check against the app (WB-F2 and the slider mapping).

Prints one JSON object and exits 0 only when every check passes.
Usage: python3 Tests/IndependentVerifier/s08_selfcheck.py
"""
import json
import math
import os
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


def kelvin_at(position):
    """Operator sheet 1.2: m = 500 − 480·p, T = round(10⁶ / m), half away from zero, clamped."""
    mired = 500.0 - 480.0 * min(max(position, 0.0), 1.0)
    return min(max(int(math.floor(1e6 / mired + 0.5)), 2000), 50000)


def position_of(kelvin):
    return (500.0 - 1e6 / kelvin) / 480.0


def round_half_away(value):
    return int(math.floor(abs(value) + 0.5)) * (1 if value >= 0 else -1)


def recipe(white_balance=None, hundredths=0, tone=None):
    return {"pinned": True, "decoder": "9", "hundredths": hundredths, "artifacts": [], "graph": 3,
            "tone": tone or dict.fromkeys(checks.TONE_FIELDS, 0), "whiteBalance": white_balance}


def intent(change, mode, temperature=None, tint=None, **extra):
    payload = {"change": change, "mode": mode}
    if temperature is not None:
        payload.update({"temperature": temperature, "tint": tint})
    return dict({"action": "edit", "patch": {"setWhiteBalance": payload}}, **extra)


def main():
    golden, seeds = load("s08-golden.json"), load("s08-seed-expect.json")
    asset = golden["asset"]
    failures = []

    def require(condition, label):
        if not condition:
            failures.append(label)

    for fixture in golden["fixtures"]:
        data = fixture["bytes"].encode()
        content, error = strict(data, asset)
        require(content is not None, f"{fixture['name']}: {error}")
        if content is None:
            continue
        require(content["whiteBalance"] == fixture["whiteBalance"], f"{fixture['name']}: white balance {content['whiteBalance']}")
        require(content["hundredths"] == fixture["exposureHundredths"] and content["tone"] == fixture["tone"], f"{fixture['name']}: values")
        require(content["graph"] == fixture["graphVersion"], f"{fixture['name']}: graph")
        graph, names = checks.recipe_outline(data)
        require(checks.graph_slot_problems(graph, names) == [], f"{fixture['name']}: V76")
        require(all(name in checks.AVAILABLE_OPERATIONS for name in names), f"{fixture['name']}: V77")

    for name, seed in sorted(seeds["seeds"].items()):
        with open(os.path.join(FIXTURES, "fuzz-seeds", "recipe", name), "rb") as handle:
            data = handle.read()
        require(data == seed["bytes"].encode(), f"{name}: the seed file is not the fixture's bytes")
        content, error = strict(data, asset)
        require((content is not None) == (seed["parser"] == "ok"), f"{name}: strict parser said {error or 'ok'}")

    # V120 on hand-written commands.
    custom = {"mode": "custom", "temperature": 5300, "tint": 16}
    v120 = checks.white_balance_command_problems
    accepted = [
        ("row", intent("temperature", "custom", 5300, 16), "Temperature", recipe(custom), recipe()),
        ("tint row", intent("tint", "custom", 5300, 16), "Tint", recipe(custom), recipe({"mode": "custom", "temperature": 5300, "tint": 0})),
        ("picker", intent("picker", "custom", 5300, 16), "White Balance (picker)", recipe(custom), recipe()),
        ("as shot", intent("asShot", "asShot"), "White Balance: As Shot", recipe(), recipe(custom)),
        ("reset to as shot", intent("tint", "asShot"), "Tint", recipe(), recipe(custom)),
        ("auto", intent("auto", "auto", 4850, 9, autoWhiteBalanceAlgorithm=1), "Auto White Balance",
         recipe({"mode": "auto", "temperature": 4850, "tint": 9}), recipe()),
        ("with other edits kept", intent("temperature", "custom", 5300, 16), "Temperature", recipe(custom, 37), recipe(None, 37)),
    ]
    for name, command, label, after, before in accepted:
        require(v120(command, label, after, before) == [], f"V120 objects to {name}: {v120(command, label, after, before)}")
    refused = [
        ("label of another change", intent("temperature", "custom", 5300, 16), "Tint", recipe(custom), recipe()),
        ("recipe differs from the patch", intent("temperature", "custom", 5300, 16), "Temperature",
         recipe({"mode": "custom", "temperature": 5301, "tint": 16}), recipe()),
        ("something else changed", intent("temperature", "custom", 5300, 16), "Temperature", recipe(custom, 37), recipe()),
        ("no change", intent("temperature", "custom", 5300, 16), "Temperature", recipe(custom), recipe(custom)),
        ("auto without algorithm", intent("auto", "auto", 4850, 9), "Auto White Balance",
         recipe({"mode": "auto", "temperature": 4850, "tint": 9}), recipe()),
        ("algorithm on a row", intent("tint", "custom", 5300, 16, autoWhiteBalanceAlgorithm=1), "Tint", recipe(custom), recipe()),
        ("as shot with numbers", intent("asShot", "custom", 5300, 16), "White Balance: As Shot", recipe(custom), recipe()),
        ("picker stored auto", intent("picker", "auto", 5300, 16), "White Balance (picker)",
         recipe({"mode": "auto", "temperature": 5300, "tint": 16}), recipe()),
        ("unknown change", intent("preset", "custom", 5300, 16), "Daylight", recipe(custom), recipe()),
        ("not a white balance patch", {"action": "edit", "patch": {"setExposure": {"hundredths": 37}}}, "Temperature", recipe(custom), recipe()),
        ("fractional temperature", intent("temperature", "custom", 5300.5, 16), "Temperature", recipe(custom), recipe()),
        ("recipe kept As Shot", intent("temperature", "custom", 5300, 16), "Temperature", recipe(), recipe()),
    ]
    for name, command, label, after, before in refused:
        require(v120(command, label, after, before) != [], f"V120 accepts {name}")

    # The slider mapping and the As-Shot rounding (operator sheet 1.1–1.2), independently.
    table = {
        "kelvinAtPosition": {"0": kelvin_at(0), "0.25": kelvin_at(0.25), "0.5": kelvin_at(0.5), "0.75": kelvin_at(0.75), "1": kelvin_at(1)},
        "positionOfKelvin": {str(k): round(position_of(k), 9) for k in (2000, 2500, 5000, 6500, 10000, 50000)},
        "asShotRounding": {"5274.53662109375": round_half_away(5274.53662109375), "16.034523010253906": round_half_away(16.034523010253906),
                           "6543.5": round_half_away(6543.5), "-0.5": round_half_away(-0.5), "4.86": round_half_away(4.86)},
    }
    expected = {
        "kelvinAtPosition": {"0": 2000, "0.25": 2632, "0.5": 3846, "0.75": 7143, "1": 50000},
        "positionOfKelvin": {"2000": 0.0, "2500": 0.208333333, "5000": 0.625, "6500": 0.721153846, "10000": 0.833333333, "50000": 1.0},
        "asShotRounding": {"5274.53662109375": 5275, "16.034523010253906": 16, "6543.5": 6544, "-0.5": -1, "4.86": 5},
    }
    require(table == expected, f"mapping table {table}")
    for kelvin in (2000, 2001, 3200, 5000, 5275, 6500, 12000, 49999, 50000):
        require(abs(kelvin_at(position_of(kelvin)) - kelvin) <= 0, f"position round trip at {kelvin}")

    result = {"task": "S08", "check": "verifier white balance self-check", "goldens": len(golden["fixtures"]), "seeds": len(seeds["seeds"]),
              "accepted": len(accepted), "refused": len(refused), "table": table, "failures": failures,
              "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
