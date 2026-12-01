#!/usr/bin/env python3
"""G3 self-check of the independent verifier's graph-v3 rules. Standard library only, read-only.

Runs the verifier's own recipe parser and its V76/V77 helpers (catalog_history_checks.py) over the
G3 fixtures (Tests/Fixtures/recipes/g3-golden.json and g3-seed-expect.json, and the committed seed
files) and requires:
  - its hand-written operation list to equal the fixture generator's hand-written list;
  - every reserved kind's sample recipe to be refused by the strict parser as "not available", with
    no V76 fault (its order and graph are fine) and exactly one V77 finding;
  - every graph-3 golden the app may write to parse, at graph 3, with no V76/V77 finding;
  - every seed: the strict parser accepts it exactly when the fixture says the parser outcome is
    "ok"; a seed listed "malformed" has a V76 fault; a seed carrying a reserved kind has a V77 finding;
  - ADR-140: every S15 vignette and S11 tone-curve golden the parser accepts is accepted again, with the same content,
    when its operation records version 2; version 3 of either is refused;
  - ADR-144 (process bump 2, the verifier's ProcessBump2 mirror): with the switch off, presence and basicTone stay version 1
    only and grain versions 1 and 4 (presence 2, basicTone 2 and grain 5 refused, as before ADR-144); with it on, the S10
    presence and G3/S09 basicTone goldens are accepted again with the same content at version 2 and the S15 grain goldens at
    grain version 5 (content equal but for the recorded version); in both states presence 3, basicTone 3 and grain 6 are
    refused, and the current versions are the state's (2/2/5 on).

Prints one JSON object and exits 0 only when every check passes.
Usage: python3 Tests/IndependentVerifier/g3_selfcheck.py   (TR_VERIFIER_PROCESS_BUMP2=1/0 selects the switch state)
"""
import json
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


def unavailable(names):
    return [name for name in names if isinstance(name, str) and name in checks.GRAPH_ORDER and name not in checks.AVAILABLE_OPERATIONS]


def main():
    golden, seeds = load("g3-golden.json"), load("g3-seed-expect.json")
    asset = golden["asset"]
    failures = []

    def require(condition, label):
        if not condition:
            failures.append(label)

    require([(k["id"], k["since"]) for k in golden["kinds"]] == list(checks.GRAPH_OPERATIONS), "operation list differs from the fixture's")
    require({k["id"] for k in golden["kinds"] if k["available"]} == checks.AVAILABLE_OPERATIONS, "available set differs from the fixture's")
    require(len(checks.GRAPH_OPERATIONS) == 20 and checks.GRAPH_VERSIONS == (1, 2, 3), "twenty operations, graphs 1-3")

    for reserved in golden["reserved"]:
        data = reserved["bytes"].encode()
        content, error = strict(data, asset)
        graph, names = checks.recipe_outline(data)
        require(content is None and error == f"operation {reserved['kind']} is not available in this build", f"{reserved['kind']}: {error}")
        require(checks.graph_slot_problems(graph, names) == [], f"{reserved['kind']}: unexpected V76 fault")
        require(unavailable(names) == [reserved["kind"]], f"{reserved['kind']}: V77 finding")

    for recipe in golden["recipes"]:
        data = recipe["bytes"].encode()
        content, error = strict(data, asset)
        graph, names = checks.recipe_outline(data)
        require(content is not None and content["graph"] == 3, f"{recipe['name']}: {error}")
        require(checks.graph_slot_problems(graph, names) == [] and unavailable(names) == [], f"{recipe['name']}: V76/V77")

    for name, seed in sorted(seeds["seeds"].items()):
        with open(os.path.join(FIXTURES, "fuzz-seeds", "recipe", name), "rb") as handle:
            data = handle.read()
        require(data == seed["bytes"].encode(), f"{name}: the seed file is not the fixture's bytes")
        content, error = strict(data, asset)
        require((content is not None) == (seed["parser"] == "ok"), f"{name}: strict parser said {error or 'ok'}")
        graph, names = checks.recipe_outline(data)
        faults = checks.graph_slot_problems(graph, names)
        if seed["parser"] == "malformed":
            require(bool(faults), f"{name}: malformed but no V76 fault")
        if seed["parser"] == "ok":
            require(not faults and not unavailable(names), f"{name}: accepted but V76/V77 object")
        declared_reserved = [n for n in names if n in checks.GRAPH_ORDER and n not in checks.AVAILABLE_OPERATIONS]
        require(unavailable(names) == declared_reserved, f"{name}: V77 finding")

    # ADR-140: the same recipes at tone-process version 2 (the operation's parameters are unchanged at every version).
    def at_version(data, kind, version):
        document = json.loads(data)
        for operation in document["operations"]:
            if operation["id"] == kind:
                operation["version"] = version
        return json.dumps(document, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")

    adr140 = 0
    for fixture, kind in (("s15-golden.json", "postCropVignette"), ("s11-golden.json", "toneCurve")):
        sample = load(fixture)
        for recipe in sample["recipes"]:
            data = recipe["bytes"].encode()
            content, error = strict(data, sample["asset"])
            if content is None or kind not in [op["id"] for op in json.loads(data)["operations"]]:
                continue
            adr140 += 1
            for version in checks.TONE_PROCESS_VERSIONS[kind]:
                again, again_error = strict(at_version(data, kind, version), sample["asset"])
                require(again == content, f"ADR-140 {recipe['name']} at {kind} v{version}: {again_error}")
            refused, refused_error = strict(at_version(data, kind, 3), sample["asset"])
            require(refused is None and refused_error == "unknown operation or version", f"ADR-140 {recipe['name']} at {kind} v3: {refused_error}")
    require(adr140 > 0, "ADR-140 samples")

    # ADR-144: presence, basicTone and grain versions under the ProcessBump2 mirror.
    bump2 = checks.PROCESS_BUMP2_ENABLED
    adr144 = {"presence": 0, "basicTone": 0, "grain": 0}
    samples = [("s10-golden.json", "presence", None), ("s09-golden.json", "basicTone", None), ("g3-golden.json", "basicTone", golden),
               ("s15-golden.json", "grain", None)]
    new_version = {"presence": 2, "basicTone": 2, "grain": 5}
    for fixture, kind, sample in samples:
        sample = sample or load(fixture)
        for recipe in sample.get("recipes", sample.get("fixtures", [])):
            data = recipe["bytes"].encode()
            content, error = strict(data, sample["asset"])
            if content is None or kind not in [op["id"] for op in json.loads(data)["operations"]]:
                continue
            adr144[kind] += 1
            again, again_error = strict(at_version(data, kind, new_version[kind]), sample["asset"])
            label = f"ADR-144 {fixture} {recipe['name']} at {kind} v{new_version[kind]}"
            if bump2:
                wanted = dict(content, grain=dict(content["grain"], version=5)) if kind == "grain" else content
                require(again == wanted, f"{label}: {again_error or 'content differs'}")
            else:
                require(again is None and again_error == "unknown operation or version", f"{label} (switch off): {again_error or 'accepted'}")
            later = {"presence": 3, "basicTone": 3, "grain": 6}[kind]
            refused, refused_error = strict(at_version(data, kind, later), sample["asset"])
            require(refused is None and refused_error == "unknown operation or version", f"ADR-144 {recipe['name']} at {kind} v{later}: {refused_error}")
            if kind == "grain":
                for undeclared in (2, 3):
                    refused, refused_error = strict(at_version(data, kind, undeclared), sample["asset"])
                    require(refused is None and refused_error == "unknown operation or version", f"ADR-144 {recipe['name']} at grain v{undeclared}")
    require(all(adr144.values()), f"ADR-144 samples {adr144}")
    current = {"postCropVignette": 2, "toneCurve": 2, **({"presence": 2, "basicTone": 2} if bump2 else {})}
    require(checks.TONE_PROCESS_CURRENT == current and checks.GRAIN_CURRENT_VERSION == (5 if bump2 else 4)
            and checks.GRAIN_VERSIONS == ((1, 4, 5) if bump2 else (1, 4)), "ADR-140/ADR-144 current versions")
    require(checks.CURRENT_PROCESS_TOKEN == ("process/embeddedLens2/grain5/caAuto2/vignette2/toneCurve2/presence2/basicTone2" if bump2
                                             else "process/embeddedLens2/grain4/caAuto2/vignette2/toneCurve2"), "current-process token")

    result = {"task": "G3", "check": "verifier graph-v3 self-check", "reserved": len(golden["reserved"]), "recipes": len(golden["recipes"]),
              "seeds": len(seeds["seeds"]), "adr140Recipes": adr140, "adr144Recipes": adr144, "processBump2": bump2,
              "failures": failures, "result": "PASS" if not failures else "FAIL"}
    print(json.dumps(result, indent=1, sort_keys=True))
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
