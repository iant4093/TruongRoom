#!/usr/bin/env python3
"""S16b self-check of the independent verifier and oracle (manual perspective). Standard library only, read-only.

  - s16_oracle.py's perspective mode passes its E-PERSP analytic self-test (round trip <= 0.05 px, the
    closed-form ray map against the matrix product, monotone keystone, Rotate = crop angle, A at the
    center, fill behind the camera) and the S16 self-test still passes (S16 behaviour unchanged);
  - the verifier's independent parser (catalog_history_checks.parse_recipe / parse_perspective) accepts
    every S16b golden recipe with exactly the recorded values, and accepts each `s16b-NN` fuzz seed exactly
    when the fixture lists the parser outcome "ok";
  - V141's constrain check (catalog_perspective_checks.crop_valid_under_warp) accepts the oracle's own
    largest centered rectangles and rejects them grown by 0.1 %;
  - the committed perspective fixtures are what make_perspective_fixtures.py computes now (no drift).

Prints one JSON object and exits 0 only when every check passes.
Usage: python3 Tests/IndependentVerifier/s16b_selfcheck.py
"""
import contextlib
import io
import json
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import catalog_history_checks as checks  # noqa: E402
import catalog_perspective_checks as perspective_checks  # noqa: E402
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
        require(oracle.perspective_selftest() == 0, "the oracle's perspective self-test")
        require(oracle.selftest() == 0, "the oracle's S16 self-test")

    golden, seeds = load("recipes", "s16b-golden.json"), load("recipes", "s16b-seed-expect.json")
    asset = golden["asset"]
    for recipe in golden["recipes"]:
        try:
            content = checks.parse_recipe(recipe["bytes"].encode(), asset)
        except checks.RecipeError as error:
            require(False, f"{recipe['name']}: {error}")
            continue
        expected = {key: recipe["perspective"][key] for key in checks.PERSPECTIVE_DEFAULT}
        require(content["perspective"] == expected and content["graph"] == 3, f"{recipe['name']}: perspective {content['perspective']}")
        require(content["perspectiveVersion"] == recipe["perspective"]["version"], f"{recipe['name']}: version {content['perspectiveVersion']}")
        require(content["hundredths"] == recipe["exposureHundredths"], f"{recipe['name']}: exposure")
        require((content["crop"] is not None) == recipe["withCrop"], f"{recipe['name']}: crop")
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

    committed = load("geometry", "perspective-fixtures.json")
    for case in committed["constrain"]:
        width, height, k, a = case["sourceWidth"], case["sourceHeight"], case["halfHeight"], case["aspect"]
        p = case["perspective"]
        values = {"vertical": p["vertical"], "horizontal": p["horizontal"], "rotateTenths": round(p["rotate"] * 10), "aspect": p["aspect"],
                  "scale": p["scale"], "xTenths": round(p["x"] * 10), "yTenths": round(p["y"] * 10)}
        for factor, valid in ((1 - 1e-6, True), (1.001, False)):
            half = k * factor
            crop = dict(oracle.default_crop(), left=0.5 - a * half / width, right=0.5 + a * half / width, top=0.5 - half / height,
                        bottom=0.5 + half / height)
            require(perspective_checks.crop_valid_under_warp(crop, perspective_checks.oracle_params(values, p.get("version", 1)), width, height)
                    == valid,
                    f"V141 constrain check at {factor} for {p}")

    sys.path.insert(0, os.path.join(FIXTURES, "geometry"))
    import make_perspective_fixtures as generator  # noqa: E402
    fresh = {"points": generator.point_cases(), "roundTrip": generator.round_trip(), "keystone": generator.keystone(),
             "constrain": generator.constrain(), "resample": generator.resample()}
    for key, value in fresh.items():
        require(json.loads(json.dumps(value)) == committed[key], f"perspective fixtures '{key}' drifted")

    result = {"task": "S16b", "check": "verifier and oracle self-check", "goldens": len(golden["recipes"]), "seeds": len(seeds["seeds"]),
              "constrainCases": len(committed["constrain"]), "failures": failures, "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
