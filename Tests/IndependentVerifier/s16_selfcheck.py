#!/usr/bin/env python3
"""S16 self-check of the independent verifier and oracle. Standard library only, read-only.

  - s16_oracle.py reproduces the brief's printed numbers (its own selftest);
  - the verifier's independent recipe parser (catalog_history_checks.parse_recipe / parse_crop) accepts
    every S16 golden recipe with exactly the recorded crop values, and accepts each crop fuzz seed exactly
    when the fixture lists the parser outcome "ok";
  - V154's relative patches (rotateQuarter, flip) from grid operations: four right turns, two flips of one
    axis and a left turn after a right turn return to the start from every one of the eight elements, and a
    vertical flip equals two quarter turns and a horizontal flip;
  - the committed geometry fixtures are what make_geometry_fixtures.py writes now (no drift).

Prints one JSON object and exits 0 only when every check passes.
Usage: python3 Tests/IndependentVerifier/s16_selfcheck.py
"""
import contextlib
import io
import json
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import catalog_geometry_checks as geometry  # noqa: E402
import catalog_history_checks as checks  # noqa: E402
import s16_oracle as oracle  # noqa: E402

FIXTURES = os.path.abspath(os.path.join(HERE, "..", "Fixtures"))


def load(*parts):
    with open(os.path.join(FIXTURES, *parts), encoding="utf-8") as handle:
        return json.load(handle)


def main():
    failures = []

    def require(condition, label):
        if not condition:
            failures.append(label)

    with contextlib.redirect_stdout(io.StringIO()):
        require(oracle.selftest() == 0, "the oracle's selftest")

    golden, seeds = load("recipes", "s16-golden.json"), load("recipes", "s16-seed-expect.json")
    asset = golden["asset"]
    for recipe in golden["recipes"]:
        try:
            content = checks.parse_recipe(recipe["bytes"].encode(), asset)
        except checks.RecipeError as error:
            require(False, f"{recipe['name']}: {error}")
            continue
        expected = {key: recipe["crop"][key] for key in checks.CROP_DEFAULT}
        require(content["crop"] == expected and content["graph"] == 3, f"{recipe['name']}: crop {content['crop']}")
        require(content["hundredths"] == recipe["exposureHundredths"], f"{recipe['name']}: exposure")
        graph, names = checks.recipe_outline(recipe["bytes"].encode())
        require(checks.graph_slot_problems(graph, names) == [], f"{recipe['name']}: V76")
    for name, seed in sorted(seeds["seeds"].items()):
        with open(os.path.join(FIXTURES, "fuzz-seeds", "recipe", name), "rb") as handle:
            data = handle.read()
        require(data == seed["bytes"].encode(), f"{name}: the seed file is not the fixture's bytes")
        try:
            checks.parse_recipe(data, asset)
            accepted = True
        except checks.RecipeError:
            accepted = False
        require(accepted == (seed["parser"] == "ok"), f"{name}: accepted {accepted}, listed {seed['parser']}")

    def element(params):
        params = params or {}
        return params.get("quarterTurns", 0), params.get("flipH", False)

    for flip in (False, True):
        for turns in range(4):
            start = dict(oracle.default_crop(), quarterTurns=turns, flipH=flip)
            current = start
            for _ in range(4):
                current = geometry.turned(current, {"rotateQuarter": {"turns": 1}})
            require(element(current) == (turns, flip), f"four right turns from {turns},{flip}")
            right_left = geometry.turned(geometry.turned(start, {"rotateQuarter": {"turns": 1}}), {"rotateQuarter": {"turns": -1}})
            require(element(right_left) == (turns, flip), f"right then left from {turns},{flip}")
            for axis in ("horizontal", "vertical"):
                twice = geometry.turned(geometry.turned(start, {"flip": {"axis": axis}}), {"flip": {"axis": axis}})
                require(element(twice) == (turns, flip), f"two {axis} flips from {turns},{flip}")
            vertical = geometry.turned(start, {"flip": {"axis": "vertical"}})
            composed = geometry.turned(geometry.turned(geometry.turned(start, {"rotateQuarter": {"turns": 1}}),
                                                       {"rotateQuarter": {"turns": 1}}), {"flip": {"axis": "horizontal"}})
            require(element(vertical) == element(composed), f"vertical flip from {turns},{flip}")
    require(element(geometry.turned(None, {"flip": {"axis": "vertical"}})) == (2, True), "a vertical flip is stored as 2 turns and a flip")
    require(element(geometry.turned(None, {"rotateQuarter": {"turns": -1}})) == (3, False), "a left turn is 3 clockwise turns")

    # No drift between the committed geometry fixtures and the oracle.
    sys.path.insert(0, os.path.join(FIXTURES, "geometry"))
    import make_geometry_fixtures as generator  # noqa: E402
    committed = load("geometry", "geometry-fixtures.json")
    for case in committed["resample"]:
        w_o, h_o, color, alpha = oracle.resample(case["source"], case["sourceWidth"], case["sourceHeight"], 3, case["crop"])
        require([w_o, h_o] == [case["width"], case["height"]] and color == case["color"] and alpha == case["alpha"],
                f"geometry fixture {case['name']} drifted")
    require(generator.raster(2, 2) == committed_first_raster(), "the fixture raster generator changed")

    result = {"task": "S16", "check": "verifier and oracle self-check", "goldens": len(golden["recipes"]), "seeds": len(seeds["seeds"]),
              "resampleCases": len(committed["resample"]), "failures": failures, "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


def committed_first_raster():
    """The 2 x 2 raster of the generator's formula, written out by hand."""
    values = []
    for y in range(2):
        for x in range(2):
            for c in range(3):
                values.append(round(((x * 37 + y * 101 + c * 53) % 211) / 150 - 0.2 + 0.013 * x * (c + 1) - 0.007 * y, 6))
    return values


if __name__ == "__main__":
    sys.exit(main())
