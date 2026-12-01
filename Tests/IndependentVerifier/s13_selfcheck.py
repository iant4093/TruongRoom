#!/usr/bin/env python3
"""S13 self-check of the independent verifier's sharpening and noise-reduction rules. Standard library
only, read-only.

Runs the verifier's own recipe parser (catalog_history_checks.parse_recipe) and its V132 helper
(detail_command_problems) over the S13 fixtures (Tests/Fixtures/recipes/s13-golden.json and
s13-seed-expect.json, and the committed seed files) and over hand-written command intents, and requires:
  - every golden recipe to parse, with exactly the sharpening and noise-reduction values the fixture
    records (None for an operation at its defaults), and no V76/V77 finding;
  - every seed to be the committed file, accepted exactly when the fixture's parser outcome is "ok";
  - the reserved noise-reduction fields (Luminance Detail, Color Detail, Color Smoothness) to be exactly
    the goldens and seeds the fixture marks as refused by the catalog codec (V134's rule);
  - V132 to accept the intents the app writes and to object to each wrong one (another field's label, a
    recipe that differs from the patch, a second field changed, something else changed, a no-op
    revision, a reserved field, a value out of range);
  - the operator oracle's own self-check (s13_detail.py selfcheck) to pass.

Prints one JSON object and exits 0 only when every check passes.
Usage: python3 Tests/IndependentVerifier/s13_selfcheck.py
"""
import json
import os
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


def recipe(sharpen=None, noise=None, hundredths=0, white_balance=None, decoder="8"):
    return {"pinned": True, "decoder": decoder, "hundredths": hundredths, "artifacts": [], "graph": 3,
            "tone": dict.fromkeys(checks.TONE_FIELDS, 0), "whiteBalance": white_balance,
            "sharpen": None if sharpen is None else {**{f: d for f, (_, _, d) in checks.SHARPEN_FIELDS.items()}, **sharpen},
            "noiseReduction": None if noise is None else {**{f: d for f, (_, _, d) in checks.NOISE_FIELDS.items()}, **noise}}


def intent(key, field, value):
    return {"action": "edit", "patch": {key: {"field": field, "value": value}}}


def reserved_fields(content):
    values = checks.detail_values(content, "noiseReduction")
    return [field for field in checks.NOISE_RESERVED_FIELDS if values[field] != checks.NOISE_FIELDS[field][2]]


def main():
    golden, seeds = load("s13-golden.json"), load("s13-seed-expect.json")
    asset = golden["asset"]
    failures = []

    def require(condition, label):
        if not condition:
            failures.append(label)

    require(golden["sharpenDefaults"] == {f: d for f, (_, _, d) in checks.SHARPEN_FIELDS.items()}, "sharpen defaults differ")
    require(golden["noiseReductionDefaults"] == {f: d for f, (_, _, d) in checks.NOISE_FIELDS.items()}, "noise defaults differ")
    require(tuple(golden["noiseReservedFields"]) == checks.NOISE_RESERVED_FIELDS, "reserved noise fields differ")

    for fixture in golden["fixtures"]:
        data = fixture["bytes"].encode()
        content, error = strict(data, asset)
        require(content is not None, f"{fixture['name']}: {error}")
        if content is None:
            continue
        require(content["sharpen"] == fixture["sharpen"], f"{fixture['name']}: sharpen {content['sharpen']}")
        require(content["noiseReduction"] == fixture["noiseReduction"], f"{fixture['name']}: noiseReduction {content['noiseReduction']}")
        require(content["whiteBalance"] == fixture["whiteBalance"], f"{fixture['name']}: white balance")
        require(content["hundredths"] == fixture["exposureHundredths"] and content["tone"] == fixture["tone"], f"{fixture['name']}: values")
        graph, names = checks.recipe_outline(data)
        require(checks.graph_slot_problems(graph, names) == [], f"{fixture['name']}: V76")
        require(all(name in checks.AVAILABLE_OPERATIONS for name in names), f"{fixture['name']}: V77")
        # The codec refuses exactly the recipes with a reserved noise-reduction field (V134's rule).
        require(bool(reserved_fields(content)) == (fixture["codec"] == "refused"), f"{fixture['name']}: reserved fields vs codec")
        # A sharpen node exists exactly when Amount is not 0 (recipe identity is not render identity).
        amount = checks.detail_values(content, "sharpen")["amount"]
        require((amount != 0) == fixture["sharpenNode"], f"{fixture['name']}: sharpenNode")

    for name, seed in sorted(seeds["seeds"].items()):
        with open(os.path.join(FIXTURES, "fuzz-seeds", "recipe", name), "rb") as handle:
            data = handle.read()
        require(data == seed["bytes"].encode(), f"{name}: the seed file is not the fixture's bytes")
        content, error = strict(data, asset)
        require((content is not None) == (seed["parser"] == "ok"), f"{name}: strict parser said {error or 'ok'}")
        if content is not None:
            require(bool(reserved_fields(content)) == (seed["codec"] == "unsupported"), f"{name}: reserved fields vs codec outcome")

    # V132 on hand-written commands.
    v132 = checks.detail_command_problems
    accepted = [
        ("amount", "edit.detail", intent("setSharpen", "amount", 60), "Sharpening Amount", recipe({"amount": 60}), recipe()),
        ("radius", "edit.detail", intent("setSharpen", "radiusTenths", 12), "Sharpening Radius",
         recipe({"amount": 60, "radiusTenths": 12}), recipe({"amount": 60})),
        ("masking from a stored amount 0", "edit.detail", intent("setSharpen", "masking", 30), "Sharpening Masking",
         recipe({"masking": 30}), recipe()),
        ("amount back to its default", "edit.detail", intent("setSharpen", "amount", 0), "Sharpening Amount", recipe(), recipe({"amount": 60})),
        ("color", "edit.noise", intent("setNoiseReduction", "color", 60), "Color Noise Reduction", recipe(noise={"color": 60}), recipe()),
        ("luminance", "edit.noise", intent("setNoiseReduction", "luminance", 40), "Luminance Noise Reduction",
         recipe(noise={"luminance": 40}), recipe()),
        ("contrast with other edits kept", "edit.noise", intent("setNoiseReduction", "luminanceContrast", 20),
         "Luminance Noise Reduction Contrast", recipe({"amount": 40}, {"luminanceContrast": 20}, 37), recipe({"amount": 40}, None, 37)),
    ]
    for name, kind, command, label, after, before in accepted:
        require(v132(kind, command, label, after, before) == [], f"V132 objects to {name}: {v132(kind, command, label, after, before)}")
    refused = [
        ("label of another field", "edit.detail", intent("setSharpen", "amount", 60), "Sharpening Radius", recipe({"amount": 60}), recipe()),
        ("recipe differs from the patch", "edit.detail", intent("setSharpen", "amount", 60), "Sharpening Amount", recipe({"amount": 61}), recipe()),
        ("a second field changed", "edit.detail", intent("setSharpen", "amount", 60), "Sharpening Amount",
         recipe({"amount": 60, "detail": 30}), recipe()),
        ("something else changed", "edit.detail", intent("setSharpen", "amount", 60), "Sharpening Amount", recipe({"amount": 60}, None, 37), recipe()),
        ("the other operation changed", "edit.detail", intent("setSharpen", "amount", 60), "Sharpening Amount",
         recipe({"amount": 60}, {"color": 60}), recipe()),
        ("no change", "edit.detail", intent("setSharpen", "amount", 60), "Sharpening Amount", recipe({"amount": 60}), recipe({"amount": 60})),
        ("out of range", "edit.detail", intent("setSharpen", "amount", 151), "Sharpening Amount", recipe({"amount": 150}), recipe()),
        ("unknown field", "edit.detail", intent("setSharpen", "radius", 12), "Sharpening Radius", recipe({"radiusTenths": 12}), recipe()),
        ("a noise patch under edit.detail", "edit.detail", intent("setNoiseReduction", "color", 60), "Color Noise Reduction",
         recipe(noise={"color": 60}), recipe()),
        ("reserved field", "edit.noise", intent("setNoiseReduction", "colorDetail", 60), "Color Noise Reduction Detail",
         recipe(noise={"colorDetail": 60}), recipe()),
        ("fractional value", "edit.noise", intent("setNoiseReduction", "color", 60.5), "Color Noise Reduction", recipe(noise={"color": 60}), recipe()),
        ("recipe kept its default", "edit.noise", intent("setNoiseReduction", "color", 60), "Color Noise Reduction", recipe(), recipe()),
        ("not a detail patch", "edit.noise", {"action": "edit", "patch": {"setExposure": {"hundredths": 37}}}, "Color Noise Reduction",
         recipe(noise={"color": 60}), recipe()),
    ]
    for name, kind, command, label, after, before in refused:
        require(v132(kind, command, label, after, before) != [], f"V132 accepts {name}")

    oracle = subprocess.run([sys.executable, os.path.join(HERE, "s13_detail.py"), "selfcheck"], capture_output=True, text=True)
    require(oracle.returncode == 0, "s13_detail.py selfcheck failed: " + oracle.stdout[-400:])

    result = {"task": "S13", "check": "verifier sharpening and noise-reduction self-check", "goldens": len(golden["fixtures"]),
              "seeds": len(seeds["seeds"]), "accepted": len(accepted), "refused": len(refused),
              "oracleChecks": oracle.stdout.count("PASS "), "failures": failures, "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
