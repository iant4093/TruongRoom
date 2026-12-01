#!/usr/bin/env python3
"""S17b checks of the independent catalog verifier (V170-V174). Standard library only, read-only.

Imported by verify_catalog.py for schema-3 and later packages. S17b adds no table and no migration: the
`lensProfile` v1 and `lensManual` v1 operations live in recipe bytes, a Lens Corrections edit is one
`edit.lens` command (its intent's patch is `{"lens": {"edit": ...}}`), and Apply Lens Defaults / Rules and
Update Lens Corrections are develop batches of kind `develop.lensDefaults` and `develop.lensUpdate` (schema 4
or later). Everything here is derived from the catalog bytes, written from the S17 brief section 5 and the
S17b encoding documented with the strict parser, not from the app's code; nothing trusts an app status.

  V170  every stored `lensProfile` and `lensManual` operation (revisions and checkpoints) parses under the
        documented bounds (catalog_history_checks.parse_lens_profile / parse_lens_manual: known tokens,
        exact key sets and term counts, finite bounded numbers, resolution flags sorted and unique), sits in
        a graph-3 recipe, and no import baseline has one. Batch B1-I (orchestrator decision 2026-10-17, the V86
        relaxation of B1-H decision 9): a Lightroom-import baseline may hold `lensProfile` (never `lensManual`),
        because Lightroom's switch and amounts are part of the imported state, when all of
          (a) the baseline was made by the Lightroom import: its revision's command is the variant's
              `lightroom_import_map` command (`lightroom.import.photo`), or a relink merge's re-created baseline
              (`lightroom.relink.variant`, a `lightroom_merged_variants` new variant) of such a variant;
          (b) the profile is one the app itself resolved, or none: `profile` is null (switch and amounts only,
              nothing resolved), or `profile.source` is `lensfun`, or `userLCP` with a key `userLCP|<hex>` whose
              hex is a prefix of the profile's SHA-256 `sourceVersion` (a user-imported LCP is content-addressed;
              the app's LCP store is outside the catalog, so the verifier checks the key the import recorded,
              not the store); any other source (an Adobe profile, a project calibration) fails;
          (c) the photo's import report (`lightroom_import_map.detail`; for a merge, the old variant's) records
              it: with a profile, the switch on and an "assigned" lens line in its notes; with none and the switch
              on, a "not assigned" lens line; with the switch off, a `LensProfile*` field in `applied`
        Batch B1-H decision 2 (the pre-existing spec; the verifier was
        aligned to it after the S22b result, orchestrator-approved): a sidecar import baseline may hold `lensProfile`
        (never `lensManual`), because a sidecar's lens switch and amounts are kept, when all of
          (a) the baseline's command is the registration (`import.registerAsset`) that wrote the photo's sidecar read;
          (b) that read applied the sidecar (fully, fullyWithSubstitutions, partial) and its report's `applied` names a
              `LensProfile*` field;
          (c) `profile` and `resolved` are null (the photo's own profile comes later, from the import-defaults step);
          (d) `enable` and the amounts (`scales`) equal what the retained sidecar's bytes state (the defaults when unstated),
              read by the independent preset field oracle
        The same alignment, extended (orchestrator-approved, disclosed after the S22b result: manual lens, vignette and
        auto-CA fields): the app converts a sidecar's LensManualDistortionAmount, VignetteAmount and VignetteMidpoint
        (FT-174…176) to `lensManual` and its AutoLateralCA (FT-177) to `caAuto` like a preset's fields and keeps them in
        the import baseline, so a sidecar import baseline may also hold `lensManual` here, and `caAuto` in V175, when (a)
        holds, its read's `applied` names one of those fields, and the operation equals what the retained sidecar states
        (lensManual: distortion, vignetting amount and midpoint, unstated 0, 0, 50; caAuto: on with nothing resolved,
        when the sidecar switches it on); a sidecar that states only the defaults (or AutoLateralCA 0) has no operation
  V171  every `edit.lens` command made exactly one revision with one `edit` event whose label is the
        intent's step; the revision's lens operations are the parent's with the intent applied (enable,
        an assignment, a removal, one amount clamped to 0...200, one Manual control clamped to its range);
        no other operation changed except the crop's rectangle, and that only when the crop's Constrain
        flag is on (ADR-067)
  V172  every `lensProfile` with resolved terms has its profile, and the terms were resolved for the
        photo's own orientation: `resolved.orientation` equals the asset's catalog orientation
  V173  every item of a `develop.lensDefaults` / `develop.lensUpdate` batch that made a revision changed
        only `lensProfile` (the amounts, the Manual tab and the crop are kept): Lens Defaults (also
        Apply Lens Rules and Assign Lens to the selection) turns the corrections on with a profile, and
        an update keeps the photo's own profile (key, source and selection) and its switch
        Batch B1-H (ADR-083 item 3; orchestrator rules 2026-10-11), the import-defaults step
        (`develop.importDefaults`): an applied item was made on the photo's import state: no develop-changing user
        command since import (its before revision is the import baseline, or follows it only through the import's own
        metadata and preset steps and metadata-only commands such as a rating or a keyword); a photo has at most
        one applied item over all apply-role import-defaults batches (an interrupted step goes on as the same
        batch and never reaches a photo twice); and the photos of one batch were all added by ONE import job
        (`import_items`: state `imported`, not an attached companion)
  V173b the durable fact of the step (`import_defaults_steps`, schema 11; orchestrator rule 2026-10-11): every row
        names an import job and valid parts; a `finished` fact has an import-defaults item of a photo of its job
        and no batch of that job that stopped part-way (and was not undone); a `notNeeded` fact has no such item;
        and every import-defaults batch belongs to a job that has a fact. So a completed import whose defaults
        were asked for has a finished batch, an unfinished batch plus the pending fact, or the pending fact
        alone - never nothing
  V174  no `lensProfile` names an Adobe file: `profile.source` is a source token (never a path), the key
        and name are not file paths (no leading "/" or "~", no backslash, no URL, no "/Users/" or
        "/Library/", no ".lcp" suffix), and an imported LCP is named by its SHA-256 (lowercase hex)
        A Lensfun model name may contain "f/2.8": a slash alone is not a path.
  V175  (S17c) every stored `caAuto` operation is valid v1 (catalog_history_checks.parse_ca_auto) in a graph-3 recipe,
        no import baseline has one (except a sidecar import baseline's, above, and, ADR-129 item 6c, orchestrator-approved
        and disclosed after the S23b result: a Lightroom-import baseline's, since batch B1-I imports Lightroom's
        AutoLateralCA as the switch, when it was made by the photo's own `lightroom.import.photo` command or a relink
        merge's re-created baseline, as V170 (a), and it is on and pending, nothing resolved: lightroom_import_made);
        a stored estimate is never replaced by another one; and every revision that
        turned a pending caAuto (on, nothing stored) into a stored result stored exactly the result its command
        names: the intent's `autoCAStored` (the photo's next commit, S17 brief section 6) or a setCAAuto patch's
        `estimate`. A skipped or rejected result is allowed and judged the same way (never skipped); a caAuto that
        does not parse is a V175 problem
        ADR-131 item 3 (OP-CA-AUTO-1 v2; ORACLE-V2-SPEC A, C3): caAuto op versions 1 and 2 (v2's estimate adds txB, txR,
        tyB, tyR within ±4 px; a v1 result never has them); the stored estimate is of the operation's own version (an
        intent's estimated body states its version by its keys). A revision made by a command that puts back a recorded
        recipe (snapshot.apply, edit.recover, develop.reset) stores nothing new: it is not judged as a store
  V175b (ADR-131 item 3, ADR-100.1; ORACLE-V2-SPEC C1-C4) caAuto process versions: an operation keeps its version through
        every edit (switching off a pending one removes it; a restored recipe keeps its recorded version); a new operation
        (Remove CA on, Lens Defaults, the import-defaults step, a preset, Copy/Sync, a sidecar or Lightroom import baseline)
        records version 2 once version 2 is in use in the catalog (a catalog of an earlier build keeps its v1 creations;
        facts s17cAutoCAVersions); Update to Current Process (develop.updateProcess) turns a v1 operation that is on into
        v2 pending and one that is off into no operation, leaves v2 alone, and its batch names the provider token
        process/embeddedLens2/grain4/caAuto2
S17c also extends V171 (an `edit.lens` setCAAuto patch: "Remove Chromatic Aberration"; Apply Lens Defaults turns
caAuto on for a photo without one) and V173 (Lens Defaults may turn caAuto on, pending, for a photo without one,
also when its profile part was skipped: a photo without a lens profile, a rendered or decoder-corrected file).
S17d extends V171 too (an `edit.lens` setDefringe or sampleDefringe patch: the revision's `defringe` is the parent's
with the intent applied, by catalog_defringe_checks.expected_defringe; every other `edit.lens` patch leaves `defringe`
alone) and V173 (a lens batch never changes `defringe`). Its own checks are V176 and V177 (catalog_defringe_checks.py).
(The export pixels of a lens recipe against the oracle (s17_oracle.py) belong to the S17b real-use hook.)

Self-test (synthetic in-memory SQLite, no catalog needed):
  python3 Tests/IndependentVerifier/catalog_lens_checks.py --self-test
"""

import hashlib
import json
import re
import sqlite3
import sys
import uuid
import zlib

sys.dont_write_bytecode = True

import catalog_history_checks as history  # noqa: E402
import catalog_defringe_checks as defringe_checks  # noqa: E402  (S17d: the defringe part of an edit.lens patch)
import catalog_sidecar_checks as sidecars  # noqa: E402  (batch B1-H decision 2: a sidecar baseline's lens switch and amounts)

LENS_OPERATIONS = ("lensProfile", "lensManual")
LENS_BATCH_KINDS = history.S17B_BATCH_KINDS
CROP_RECT_KEYS = ("left", "top", "right", "bottom")
SCALE_LABELS = {"distortion": "Distortion Amount", "tca": "Chromatic Aberration Amount", "vignetting": "Vignetting Amount"}
MANUAL_FIELDS = {"distortion": ("distortion", -100, 100, "Manual Distortion"),
                 "vignettingAmount": ("amount", -100, 100, "Lens Vignetting Amount"),
                 "vignettingMidpoint": ("midpoint", 0, 100, "Lens Vignetting Midpoint")}
STEP_LABELS = {"assign": "Lens Profile", "aperture": "Lens Aperture", "focal": "Lens Focal Length", "update": "Update Lens Correction",
               "defaults": "Lens Defaults", "rule": "Lens Rule", "remove": "Remove Lens Profile",
               # LensAssignStep.enable (S17b, 27423c10): Enable Profile Corrections on a photo without a profile resolves its
               # defaults and switches them on (lease 12: missing here, so V171 called such a command "malformed").
               "enable": "Enable Profile Corrections"}
ENABLING_STEPS = {"assign", "defaults", "rule", "enable"}
SELECTION_AUTO = {"mode": "auto", "ruleID": None}
SHOT_NONE = {"apertureSource": "none", "distanceM": None, "fNumber": None, "focalMM": None, "focalSource": "none"}
MANUAL_DEFAULT = {"distortion": 0, "amount": 0, "midpoint": 50}
LOWER_HEX64 = re.compile(r"^[0-9a-f]{64}$")
# Batch B1-I (orchestrator decision 2026-10-17): the fixed lens lines of a Lightroom photo's import report (S23b,
# orchestrator decision 1 of the lens-profile part; each fits one report entry). With a profile in the baseline, one of
# LR_LENS_ASSIGNED; without one (the switch and amounts only), one of LR_LENS_NOT_ASSIGNED.
LR_LENS_ASSIGNED = (
    "lens profile requested by Lightroom: this photo's own matched profile was assigned (Lightroom's switch and amounts kept)",
    "lens profile requested by Lightroom: its master's matched profile was assigned (this copy's switch and amounts kept)",
)
LR_LENS_NOT_ASSIGNED = (
    "lens profile requested by Lightroom, none available (the switch and amounts are stored)",
    "lens profile requested by Lightroom: this file's decoder already corrects its lens; no profile assigned",
    "lens profile requested by Lightroom: a rendered file is not corrected by a profile; none assigned",
    "lens profile requested by Lightroom: decided when the original is online (the switch and amounts are stored)",
    "lens profile requested by Lightroom: none assigned, its master had the switch off at import (the switch and amounts are stored)",
    "lens profile requested by Lightroom: none assigned, its master's imported state could not be read (switch and amounts stored)",
    # ADR-115 area review GJ M-4: an online RAW whose decoder lens state could not be read (not deferred).
    "lens profile requested by Lightroom: this file's decoder lens state could not be read; none assigned (switch and amounts stored)",
)
# Sources of a profile the app itself resolves for a Lightroom photo (never an Adobe profile the user did not import).
LR_BASELINE_SOURCES = {"lensfun", "userLCP"}
LCP_KEY = re.compile(r"^userLCP\|([0-9a-f]{1,64})(?:\||$)")


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def split_operations(recipe):
    """{lensProfile, lensManual, crop: params or None, others: canonical text, graph}, read leniently (V33 is the strict pass)."""
    try:
        document = json.loads(recipe.decode("utf-8") if isinstance(recipe, (bytes, bytearray)) else recipe)
    except (UnicodeDecodeError, ValueError, AttributeError):
        return None
    out = {"lensProfile": None, "lensManual": None, "crop": None, "caAuto": None, "cameraLook": None, "defringe": None,
           "caAutoVersion": None, "graph": document.get("graphVersion") if isinstance(document, dict) else None}
    others = []
    for operation in document.get("operations", []) if isinstance(document, dict) else []:
        name = operation.get("id") if isinstance(operation, dict) else None
        # Batch B1-J: `cameraLook` apart too (the camera part of the one import-defaults step; V182/V185 judge it).
        if name in ("lensProfile", "lensManual", "crop", "caAuto", "cameraLook", "defringe"):
            out[name] = operation.get("params")
            if name == "caAuto":
                # ADR-131 item 3: the op version (1 or 2) decides the result's keys; anything else does not parse.
                out["caAutoVersion"] = operation.get("version")
        else:
            others.append(operation)
    out["others"] = json.dumps(others, sort_keys=True, separators=(",", ":"))
    return out


def profile_values(params):
    """lensProfile params, or the documented defaults when the operation is absent."""
    return json.loads(json.dumps(history.LENS_PROFILE_DEFAULT if params is None else history.parse_lens_profile(params)))


def manual_values(params):
    return dict(MANUAL_DEFAULT) if params is None else history.parse_lens_manual(params)


# No operation: off, nothing stored, no version. ADR-131 item 3: a parsed caAuto also carries its op `version` (1 or 2).
CA_DEFAULT = {"enabled": False, "version": None, "resolved": None}
# The version an expectation gives an operation that an edit CREATES: either version here (V171/V173 judge the content);
# V175b judges which version a new operation records (ORACLE-V2-SPEC C2).
CA_NEW = "new"


def ca_values(params, version=1):
    """S17c: caAuto params (of op `version`, ADR-131) as parsed, or the default (off, nothing stored) when it is absent."""
    return dict(CA_DEFAULT) if params is None else history.parse_ca_auto(params, version)


def ca_of(content):
    """ca_values of a split_operations entry (its caAuto params and op version)."""
    return ca_values(content["caAuto"], content.get("caAutoVersion"))


def ca_estimate(body):
    """An estimate as an intent writes it (v1 {c1B, c1R, c3B, c3R, status}; v2 also txB, txR, tyB, tyR; or {status}) in
    parse_ca_auto's resolved form, or None."""
    named = history.ca_auto_estimate(body)
    return None if named is None else named[1]


def ca_named(body):
    """(version or None, resolved) of an intent's estimate body (catalog_history_checks.ca_auto_estimate), or None."""
    return history.ca_auto_estimate(body)


def ca_matches(expected, found):
    """True when `found` (a parsed caAuto) is `expected`, where an expected version CA_NEW matches either version."""
    if expected.get("version") == CA_NEW:
        return found["version"] in history.CA_AUTO_VERSIONS and \
            (found["enabled"], found["resolved"]) == (expected["enabled"], expected["resolved"])
    return found == expected


def _fill(expected, named):
    """ORACLE-V2-SPEC C3: a pending operation is filled only with an estimate of its own version. `named` is ca_named's
    (version, resolved); a version that cannot match makes the expectation unmatchable (it names both versions)."""
    version, resolved = named
    if version is not None and expected["version"] not in (CA_NEW, version):
        return dict(expected, resolved={"versionMismatch": [expected["version"], version]})
    if version is not None and expected["version"] == CA_NEW:
        # The new operation has the estimate's version (V175b judges that a new operation is the current version).
        return dict(expected, version=version, resolved=resolved)
    return dict(expected, resolved=resolved)


def expected_ca(before, after, edit, stored):
    """S17c: the caAuto an edit.lens patch must leave (before → expected), allowing the next-commit storage of
    `stored` (the intent's autoCAStored, as ca_named gives it) on a pending result. Returns the expected values.
    ADR-131 item 3 (ORACLE-V2-SPEC C1-C3): an existing operation keeps its version; switching off a pending one removes it;
    switching on with no operation creates one (CA_NEW); an estimate fills a pending operation only in its own version."""
    expected = dict(before)
    kind = edit.get("edit") if isinstance(edit, dict) else None
    if kind == "setCAAuto":
        on = edit.get("on") is True
        if before == CA_DEFAULT:
            expected = {"enabled": True, "version": CA_NEW, "resolved": None} if on else dict(CA_DEFAULT)
        elif not on and before["resolved"] is None:
            expected = dict(CA_DEFAULT)
        else:
            expected["enabled"] = on
        named = ca_named(edit.get("estimate"))
        if named is not None and expected["enabled"] and expected["resolved"] is None:
            expected = _fill(expected, named)
    elif kind == "assign" and edit.get("step") == "defaults" and before == CA_DEFAULT:
        expected = {"enabled": True, "version": CA_NEW, "resolved": None}
    if stored is not None and expected["enabled"] and expected["resolved"] is None:
        expected = _fill(expected, stored)
    return expected


def crop_values(params):
    return dict(history.CROP_DEFAULT) if params is None else history.parse_crop(params)


def crop_problem(before, after):
    """None when the crop is unchanged, or only its rectangle changed with Constrain on; else the problem."""
    old, new = crop_values(before), crop_values(after)
    if old == new:
        return None
    if any(old[key] != new[key] for key in old if key not in CROP_RECT_KEYS):
        return "a crop field other than the rectangle changed"
    if not old["constrain"]:
        return "the crop changed although Constrain is off"
    return None


SIDECAR_APPLYING = {"fully", "fullyWithSubstitutions", "partial"}


def sidecar_baselines(connection, tables):
    """{variant: [{command, applied, bytes}]}: the applying sidecar reads of each variant (S22b) with the registration
    command that wrote the read, the field names its report applied, and the retained sidecar bytes of that read (None
    when there are none or they do not inflate to the read's SHA-256). Retained bytes are `retained_sidecars` at schema
    12 and the `role = 'sidecar'` rows of `retained_interchange` from schema 13."""
    found = {}
    if "sidecar_reads" not in tables:
        return found
    if "retained_interchange" in tables:
        retained_rows = connection.execute("SELECT owner_id, command_id, decoded_length, CAST(compressed AS BLOB) FROM retained_interchange "
                                           "WHERE role = 'sidecar'").fetchall()
    elif "retained_sidecars" in tables:
        retained_rows = connection.execute("SELECT variant_id, command_id, decoded_length, compressed FROM retained_sidecars").fetchall()
    else:
        retained_rows = []
    retained = {}
    for variant, command, length, data in retained_rows:
        try:
            retained[(bytes(variant), bytes(command))] = sidecars.inflate(data, length)
        except (ValueError, TypeError, zlib.error):
            continue
    for variant, command, outcome, sha, detail in connection.execute(
            "SELECT variant_id, command_id, outcome, sidecar_sha256, detail FROM sidecar_reads"):
        if outcome not in SIDECAR_APPLYING or command is None:
            continue
        try:
            applied = json.loads(sidecars.as_text(detail)).get("applied") or []
        except (ValueError, UnicodeDecodeError, AttributeError, TypeError):
            applied = []
        data = retained.get((bytes(variant), bytes(command)))
        if data is not None and (sha is None or hashlib.sha256(data).digest() != bytes(sha)):
            data = None
        found.setdefault(bytes(variant), []).append({"command": bytes(command), "applied": [name for name in applied if isinstance(name, str)],
                                                     "bytes": data})
    return found


def sidecar_baseline_lens_problem(parsed, command, command_kind, reads):
    """None when a sidecar import baseline may hold this `lensProfile` (V170; batch B1-H decision 2, the pre-existing
    spec the verifier was aligned to after the S22b result), else why not: all of
      (a) the baseline was made by the registration command of the photo's sidecar read (`import.registerAsset`);
      (b) that read applied the sidecar (fully, with substitutions or partly) and its report applied a LensProfile* field;
      (c) no profile and nothing resolved (the photo's own profile is assigned later, by the import-defaults step);
      (d) the switch and the amounts are those the retained sidecar's bytes state (unstated: the defaults)."""
    if not reads:
        return "an import baseline has lensProfile"
    read = next((entry for entry in reads if entry["command"] == command), None)
    if read is None or command_kind != "import.registerAsset":
        return "an import baseline has lensProfile (not made by the registration of the photo's applying sidecar read)"
    if not any(name.startswith("LensProfile") for name in read["applied"]):
        return "a sidecar import baseline has lensProfile but its read applied no lens-profile field"
    if parsed["profile"] is not None or parsed["resolved"] is not None:
        return "a sidecar import baseline's lensProfile has a profile or resolved terms (only the switch and amounts are imported)"
    if read["bytes"] is None:
        return "a sidecar import baseline has lensProfile but no retained sidecar bytes of its read to check it against"
    stated = sidecars.sidecar_lens_values(read["bytes"])
    if stated is None:
        return "a sidecar import baseline has lensProfile but its retained sidecar does not parse"
    if parsed["enable"] != stated["enable"] or parsed["scales"] != stated["scales"]:
        return (f"a sidecar import baseline's lens switch and amounts ({parsed['enable']}, {parsed['scales']}) are not the sidecar's "
                f"({stated['enable']}, {stated['scales']})")
    return None


def sidecar_stated_operation(operation, fields, command, command_kind, reads):
    """(what the retained sidecar states for `operation`, None) when a sidecar import baseline may hold `operation`
    (`lensManual` in V170, `caAuto` in V175; the same alignment to batch B1-H decision 2, orchestrator-approved, disclosed
    after the S22b result), else (None, why not). Conditions (a) and (b) are V170's for lensProfile: the baseline was made
    by the registration (`import.registerAsset`) that wrote the photo's applying sidecar read, and that read's report
    applied one of `fields`; the stated value (None: no operation) is read from the retained bytes by the independent oracle."""
    if not reads:
        return None, f"an import baseline has {operation}"
    read = next((entry for entry in reads if entry["command"] == command), None)
    if read is None or command_kind != "import.registerAsset":
        return None, f"an import baseline has {operation} (not made by the registration of the photo's applying sidecar read)"
    if not any(name in fields for name in read["applied"]):
        return None, f"a sidecar import baseline has {operation} but its read applied none of {', '.join(fields)}"
    if read["bytes"] is None:
        return None, f"a sidecar import baseline has {operation} but no retained sidecar bytes of its read to check it against"
    stated = sidecars.sidecar_stated_lens(read["bytes"])
    if stated is None:
        return None, f"a sidecar import baseline has {operation} but its retained sidecar does not parse"
    return stated[operation], None


def sidecar_baseline_manual_problem(parsed, command, command_kind, reads):
    """None when a sidecar import baseline may hold this `lensManual` (V170): made by its applying read's registration, the
    read applied a Manual-tab field (LensManualDistortionAmount, VignetteAmount, VignetteMidpoint), and the distortion,
    vignetting amount and midpoint are exactly those the retained sidecar states (unstated: 0, 0, 50); else why not."""
    stated, problem = sidecar_stated_operation("lensManual", sidecars.LENS_MANUAL_FIELDS, command, command_kind, reads)
    if problem:
        return problem
    if parsed != stated:
        return f"a sidecar import baseline's lensManual {parsed} is not the sidecar's {stated} (None: its defaults, no operation)"
    return None


def sidecar_baseline_ca_problem(parsed, command, command_kind, reads):
    """None when a sidecar import baseline may hold this `caAuto` (V175): made by its applying read's registration, the read
    applied AutoLateralCA, and the sidecar switches it on: on and pending, nothing resolved (each photo's own estimate is
    stored at its next commit, never at import); else why not."""
    stated, problem = sidecar_stated_operation("caAuto", sidecars.CA_AUTO_FIELDS, command, command_kind, reads)
    if problem:
        return problem
    # The switch and the result only; the op version a new operation records is V175b's (ORACLE-V2-SPEC C2).
    if {"enabled": parsed["enabled"], "resolved": parsed["resolved"]} != stated:
        return f"a sidecar import baseline's caAuto {parsed} is not the sidecar's {stated} (None: off, no operation)"
    return None


def expected_lens(edit, profile, manual):
    """(expected profile values, expected manual values, label) of an `edit.lens` patch body, or a problem string."""
    kind = edit.get("edit") if isinstance(edit, dict) else None
    profile, manual = json.loads(json.dumps(profile)), dict(manual)
    if kind == "setEnabled":
        if type(edit.get("on")) is not bool:
            return "setEnabled without a boolean"
        profile["enable"] = edit["on"]
        label = "Enable Profile Corrections" if edit["on"] else "Disable Profile Corrections"
    elif kind == "setScale":
        field, value = edit.get("field"), edit.get("value")
        if field not in SCALE_LABELS or type(value) is not int:
            return f"malformed setScale {edit}"
        profile["scales"][field] = min(max(value, 0), 200)
        label = SCALE_LABELS[field]
    elif kind == "setManual":
        field, value = edit.get("field"), edit.get("value")
        if field not in MANUAL_FIELDS or type(value) is not int:
            return f"malformed setManual {edit}"
        name, low, high, label = MANUAL_FIELDS[field]
        manual[name] = min(max(value, low), high)
    elif kind == "removeProfile":
        profile.update(profile=None, resolved=None, selection=dict(SELECTION_AUTO), shot=dict(SHOT_NONE))
        label = STEP_LABELS["remove"]
    elif kind == "setCAAuto":
        # S17c: Remove Chromatic Aberration (the caAuto change is checked by expected_ca).
        if type(edit.get("on")) is not bool:
            return "setCAAuto without a boolean"
        label = "Remove Chromatic Aberration"
    elif kind in defringe_checks.EDIT_KINDS:
        # S17d: a Defringe row or the fringe eyedropper (the defringe change is checked by expected_defringe).
        label = defringe_checks.label_of(edit)
        if label is None:
            return f"malformed {kind} {str(edit)[:200]}"
    elif kind == "assign":
        assignment, step = edit.get("assignment"), edit.get("step")
        if not isinstance(assignment, dict) or set(assignment) != {"profile", "resolved", "selection", "shot"} or step not in STEP_LABELS:
            return f"malformed assign {str(edit)[:200]}"
        profile.update({key: assignment[key] for key in ("profile", "resolved", "selection", "shot")})
        if step in ENABLING_STEPS:
            profile["enable"] = True
        label = STEP_LABELS[step]
    else:
        return f"unknown lens edit {kind!r}"
    return profile, manual, label


def path_like(text):
    lowered = text.lower()
    return (text.startswith(("/", "~")) or "\\" in text or "://" in text or "/users/" in lowered or "/library/" in lowered
            or lowered.endswith(".lcp"))


def _strict_object(value):
    try:
        parsed = json.loads(value.decode("utf-8") if isinstance(value, (bytes, bytearray, memoryview)) else value)
    except (ValueError, AttributeError, UnicodeDecodeError):
        return None
    return parsed if isinstance(parsed, dict) else None


def lightroom_baselines(connection, tables):
    """{variant: (command, report)}: the command that made a Lightroom-import baseline and the photo's import report
    (None when unreadable) - a `lightroom_import_map` variant with its own command, and a relink merge's re-created
    variant (S23c) with the old variant's report and no fixed command (its baseline's command kind is checked)."""
    found = {}
    if "lightroom_import_map" not in tables:
        return found
    for variant, command, detail in connection.execute("SELECT variant_id, command_id, detail FROM lightroom_import_map"):
        found[bytes(variant)] = (bytes(command), _strict_object(detail))
    if "lightroom_merged_variants" in tables:
        for old, new in connection.execute("SELECT old_variant_id, new_variant_id FROM lightroom_merged_variants"):
            if bytes(old) in found:
                found[bytes(new)] = (None, found[bytes(old)][1])
    return found


def lightroom_import_made(command, command_kind, imported):
    """True when a parentless revision of a Lightroom-import variant was made by that import (V170 (a); ADR-129 item 6c
    for V153's crop and V175's caAuto): its command is the variant's own `lightroom_import_map` command, of kind
    `lightroom.import.photo`, or, for a relink merge's re-created variant (`imported` with no command), one of kind
    `lightroom.relink.variant`. `imported` is the variant's lightroom_baselines entry (None: not a Lightroom import)."""
    if imported is None:
        return False
    expected_command = imported[0]
    if expected_command is None:
        return command_kind == "lightroom.relink.variant"
    return command == expected_command and command_kind == "lightroom.import.photo"


def lightroom_baseline_ca_problem(parsed, command, command_kind, imported):
    """None when a Lightroom-import baseline may hold this `caAuto` (V175, ADR-129 item 6c): made by the photo's own
    Lightroom import (lightroom_import_made) and on and pending, nothing resolved (Lightroom's AutoLateralCA is imported as
    the switch; each photo's estimate is stored at its next commit, never at import); else why not."""
    if not lightroom_import_made(command, command_kind, imported):
        return "an import baseline has caAuto (not made by the Lightroom import)"
    if not parsed["enabled"] or parsed["resolved"] is not None:
        return f"a Lightroom-import baseline's caAuto {parsed} is not on and pending (Lightroom's switch only, nothing resolved)"
    return None


def lightroom_baseline_lens_problem(parsed, command, command_kind, imported):
    """None when a Lightroom-import baseline may hold this `lensProfile` (V170, batch B1-I), else why not."""
    if imported is None:
        return "an import baseline has lensProfile"
    report = imported[1]
    if not lightroom_import_made(command, command_kind, imported):
        return "an import baseline has lensProfile (not made by the Lightroom import)"
    reference = parsed["profile"]
    if reference is not None:
        source = reference.get("source")
        if source not in LR_BASELINE_SOURCES:
            return f"a Lightroom-import baseline has a {str(source)[:32]!r} profile: not one the app resolved (Lensfun or an imported LCP)"
        if source == "userLCP":
            match = LCP_KEY.match(str(reference.get("key")))
            version = reference.get("sourceVersion")
            if not (match and isinstance(version, str) and LOWER_HEX64.match(version) and version.startswith(match.group(1))):
                return "a Lightroom-import baseline's imported LCP is not named by its own SHA-256"
    if report is None:
        return "a Lightroom-import baseline has lensProfile but its import report is unreadable"
    notes = [note for note in report.get("notes") or [] if isinstance(note, str)]
    applied = [name for name in report.get("applied") or [] if isinstance(name, str)]
    if reference is not None:
        if not parsed["enable"] or not any(line in notes for line in LR_LENS_ASSIGNED):
            return "a Lightroom-import baseline has a lens profile its import report does not record as assigned"
    elif parsed["enable"]:
        if not any(line in notes for line in LR_LENS_NOT_ASSIGNED):
            return "a Lightroom-import baseline has the lens switch on but its import report has no lens line"
    elif not any(name.startswith("LensProfile") for name in applied):
        return "a Lightroom-import baseline has lensProfile but its import report applied no lens-profile field"
    return None


def verify_s17b(connection, report, facts, args=None, package=None):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}

    # V170
    problems, counts = [], {"lensProfile": 0, "lensManual": 0, "rendersProfile": 0, "sidecarLensManual": 0, "sidecarCaAuto": 0,
                            "lightroomCaAuto": 0}
    recipes = {}
    variant_columns = {row[1] for row in connection.execute("PRAGMA table_info(variants)")}
    copy_roots = {revision for (revision,) in rows(
        "SELECT r.revision_id FROM revisions r JOIN variants v ON v.variant_id = r.variant_id "
        "WHERE r.parent_revision IS NULL AND v.copy_of_variant IS NOT NULL")} if "copy_of_variant" in variant_columns else set()
    imported = lightroom_baselines(connection, tables)
    command_kinds = {bytes(command): kind for command, kind in rows("SELECT command_id, kind FROM commands")}
    sidecar_reads = sidecar_baselines(connection, tables)
    lightroom_lens_baselines = sidecar_lens_baselines = 0
    for revision, variant, parent, command, recipe, graph in rows(
            "SELECT revision_id, variant_id, parent_revision, command_id, recipe, graph_version FROM revisions"):
        content = split_operations(recipe)
        if content is None:
            continue  # V33 reports bytes that are not a recipe
        recipes[revision] = dict(content, parent=parent, variant=variant, command=command)
        for name, parse in (("lensProfile", history.parse_lens_profile), ("lensManual", history.parse_lens_manual)):
            if content[name] is None:
                continue
            counts[name] += 1
            try:
                parsed = parse(content[name])
            except history.RecipeError as error:
                problems.append({"revision": hexid(revision), "problem": str(error)})
                continue
            if name == "lensProfile" and parsed["enable"] and parsed["resolved"] is not None:
                counts["rendersProfile"] += 1
            if graph != 3 or content["graph"] != 3:
                problems.append({"revision": hexid(revision), "problem": f"{name} in a graph-{graph} revision"})
            if parent is None and revision not in copy_roots:
                if name != "lensProfile":
                    # lensManual: the sidecar's Manual tab, kept by the same alignment (sidecar_baseline_manual_problem).
                    command = bytes(command) if command is not None else None
                    problem = sidecar_baseline_manual_problem(parsed, command, command_kinds.get(command), sidecar_reads.get(bytes(variant)))
                    if problem:
                        problems.append({"revision": hexid(revision), "problem": problem})
                    else:
                        counts["sidecarLensManual"] += 1
                    continue
                command = bytes(command) if command is not None else None
                if bytes(variant) in imported:
                    problem = lightroom_baseline_lens_problem(parsed, command, command_kinds.get(command), imported.get(bytes(variant)))
                else:
                    problem = sidecar_baseline_lens_problem(parsed, command, command_kinds.get(command), sidecar_reads.get(bytes(variant)))
                if problem:
                    problems.append({"revision": hexid(revision), "problem": problem})
                elif bytes(variant) in imported:
                    lightroom_lens_baselines += 1
                else:
                    sidecar_lens_baselines += 1
    ca_problems, ca_count = [], 0
    for revision, content in recipes.items():
        if content["caAuto"] is None:
            continue
        ca_count += 1
        try:
            parsed_ca = history.parse_ca_auto(content["caAuto"], content["caAutoVersion"])
        except history.RecipeError as error:
            parsed_ca = None
            ca_problems.append({"revision": hexid(revision), "problem": str(error)})
        if content["graph"] != 3:
            ca_problems.append({"revision": hexid(revision), "problem": "caAuto in a recipe that is not graph 3"})
        if content["parent"] is None and revision not in copy_roots:
            # A sidecar's AutoLateralCA, kept by the same alignment as V170's lensProfile (sidecar_baseline_ca_problem); a
            # Lightroom photo's (ADR-129 item 6c): dispatched as V170, the Lightroom rule for a variant of the import map.
            command = bytes(content["command"]) if content["command"] is not None else None
            lightroom = bytes(content["variant"]) in imported
            if parsed_ca is None:
                problem = "an import baseline has caAuto"
            elif lightroom:
                problem = lightroom_baseline_ca_problem(parsed_ca, command, command_kinds.get(command), imported.get(bytes(content["variant"])))
            else:
                problem = sidecar_baseline_ca_problem(parsed_ca, command, command_kinds.get(command), sidecar_reads.get(bytes(content["variant"])))
            if problem:
                ca_problems.append({"revision": hexid(revision), "problem": problem})
            elif lightroom:
                counts["lightroomCaAuto"] += 1
            else:
                counts["sidecarCaAuto"] += 1
    facts["s17bSidecarBaselineManualAndCA"] = {"lensManual": counts["sidecarLensManual"], "caAuto": counts["sidecarCaAuto"]}
    facts["s17bLightroomBaselineCaAuto"] = counts["lightroomCaAuto"]
    if "recovery_checkpoints" in tables:
        for gesture, recipe in rows("SELECT gesture_id, recipe FROM recovery_checkpoints"):
            content = split_operations(recipe)
            for name, parse in (("lensProfile", history.parse_lens_profile), ("lensManual", history.parse_lens_manual),
                                ("caAuto", None)):
                if content is not None and content[name] is not None:
                    try:
                        parse(content[name]) if parse is not None else history.parse_ca_auto(content[name], content["caAutoVersion"])
                    except history.RecipeError as error:
                        (ca_problems if name == "caAuto" else problems).append({"checkpoint": hexid(gesture), "problem": str(error)})
    facts["s17bLensOperations"] = {"revisionsWithLensProfile": counts["lensProfile"], "revisionsWithLensManual": counts["lensManual"],
                                   "enabledAndResolved": counts["rendersProfile"], "lightroomImportBaselines": lightroom_lens_baselines,
                                   "sidecarImportBaselines": sidecar_lens_baselines}
    report.check("V170-lens-operations", "every stored lensProfile and lensManual operation is valid v1 (documented bounds, sorted unique "
                 "flags) in a graph-3 recipe; no import baseline has one, except a Lightroom-import baseline's lensProfile (none, Lensfun or an "
                 "imported LCP) that its import report records, and a sidecar import baseline's lensProfile (no profile, the retained "
                 "sidecar's switch and amounts) or lensManual (the retained sidecar's Manual tab) made by its applying read's "
                 "registration", not problems, [], problems[:20])

    # V171
    problems, commands, refits = [], 0, 0
    for command, intent in rows("SELECT command_id, intent FROM commands WHERE kind = 'edit.lens'"):
        commands += 1
        cid = hexid(command)
        try:
            patch = json.loads(intent.decode("utf-8") if isinstance(intent, (bytes, bytearray)) else intent).get("patch", {})
        except (ValueError, AttributeError, UnicodeDecodeError):
            problems.append({"command": cid, "problem": "intent is not JSON"})
            continue
        if not isinstance(patch, dict) or set(patch) != {"lens"}:
            problems.append({"command": cid, "problem": "the intent's patch is not a lens patch"})
            continue
        created = rows("SELECT revision_id FROM revisions WHERE command_id = ?", command)
        events = rows("SELECT action, label FROM history_events WHERE command_id = ?", command)
        if len(created) != 1 or len(events) != 1 or events[0][0] != "edit":
            problems.append({"command": cid, "problem": f"{len(created)} revisions, events {events}"})
            continue
        after = recipes.get(created[0][0])
        before = recipes.get(after["parent"]) if after else None
        if after is None or before is None:
            problems.append({"command": cid, "problem": "the revision or its parent is missing or unreadable"})
            continue
        try:
            outcome = expected_lens(patch["lens"], profile_values(before["lensProfile"]), manual_values(before["lensManual"]))
            found_profile, found_manual = profile_values(after["lensProfile"]), manual_values(after["lensManual"])
        except history.RecipeError as error:
            problems.append({"command": cid, "problem": str(error)})
            continue
        if isinstance(outcome, str):
            problems.append({"command": cid, "problem": outcome})
            continue
        profile, manual, label = outcome
        try:
            intent_document = json.loads(intent.decode("utf-8") if isinstance(intent, (bytes, bytearray)) else intent)
            want_ca = expected_ca(ca_of(before), None, patch["lens"], ca_named(intent_document.get("autoCAStored")))
            if not ca_matches(want_ca, ca_of(after)):
                problems.append({"command": cid, "problem": "the revision's caAuto is not the intent applied to the parent's (S17c)",
                                 "expected": want_ca, "found": ca_of(after)})
        except history.RecipeError as error:
            problems.append({"command": cid, "problem": str(error)})
        try:
            want_defringe = defringe_checks.expected_defringe(defringe_checks.values_of(before["defringe"]), patch["lens"])
            if defringe_checks.values_of(after["defringe"]) != want_defringe:
                problems.append({"command": cid, "problem": "the revision's defringe is not the intent applied to the parent's (S17d)",
                                 "expected": want_defringe, "found": defringe_checks.values_of(after["defringe"])})
        except history.RecipeError as error:
            problems.append({"command": cid, "problem": str(error)})
        if events[0][1] != label:
            problems.append({"command": cid, "problem": f"label {events[0][1]!r}, expected {label!r}"})
        if found_profile != profile:
            problems.append({"command": cid, "problem": "the revision's lensProfile is not the intent applied to the parent's"})
        if found_manual != manual:
            problems.append({"command": cid, "problem": "the revision's lensManual is not the intent applied to the parent's",
                             "expected": manual, "found": found_manual})
        if after["others"] != before["others"]:
            problems.append({"command": cid, "problem": "an operation other than the lens operations and the crop changed"})
        try:
            fault = crop_problem(before["crop"], after["crop"])
        except history.RecipeError as error:
            fault = str(error)
        if fault:
            problems.append({"command": cid, "problem": fault})
        elif before["crop"] != after["crop"]:
            refits += 1
    facts["s17bLensCommands"] = {"commands": commands, "cropRefits": refits}
    report.check("V171-lens-commands", "each edit.lens command made one revision with its step's label; its lens operations are the "
                 "parent's with the intent applied; nothing else changed but the crop rectangle, and that only with Constrain on",
                 not problems, [], problems[:20])

    # V172
    problems, checked = [], 0
    orientations = dict(rows("SELECT v.variant_id, a.orientation FROM variants v JOIN assets a ON a.asset_id = v.asset_id"))
    for revision, content in recipes.items():
        params = content["lensProfile"]
        if not isinstance(params, dict) or params.get("resolved") is None:
            continue
        checked += 1
        resolved = params["resolved"]
        if params.get("profile") is None:
            problems.append({"revision": hexid(revision), "problem": "resolved lens terms without their profile"})
        orientation = resolved.get("orientation") if isinstance(resolved, dict) else None
        if orientation != orientations.get(content["variant"]):
            problems.append({"revision": hexid(revision), "problem": "resolved for another orientation", "resolved": orientation,
                             "asset": orientations.get(content["variant"])})
    facts["s17bResolvedProfiles"] = checked
    report.check("V172-lens-resolution", "every resolved lensProfile has its profile and was resolved for the asset's catalog orientation",
                 not problems, [], problems[:20])

    # V173
    problems, applied, applied_by_kind = [], 0, {}
    if {"batches", "batch_items"} <= tables:
        kinds = {batch: kind for batch, kind in rows("SELECT batch_id, kind FROM batches")}
        command_kinds = dict(rows("SELECT command_id, kind FROM commands"))
        # Batch B1-H: only the APPLIED items of APPLY-role batches are a lens batch's own revisions. A Library undo or
        # redo of the batch is another batch of the same kind (role `undo`/`redo`, items `reverted`/`reapplied`) whose
        # revisions go back; an `unchanged`, `skipped` or `conflict` item made no revision (before = after). Reading
        # those as lens items reported a correct undo as a fault. A catalog without the role and status columns (this
        # module's own synthetic self-test) has apply batches and applied items only.
        batch_columns = {row[1] for row in rows("PRAGMA table_info(batches)")}
        item_columns = {row[1] for row in rows("PRAGMA table_info(batch_items)")}
        role_filter = " AND b.role = 'apply'" if "role" in batch_columns else ""
        status_filter = " AND i.status = 'applied'" if "status" in item_columns else " AND i.after_revision IS NOT NULL"
        variant_column = "i.variant_id" if "variant_id" in item_columns else "NULL"
        baselines = dict(rows("SELECT variant_id, baseline_revision FROM variants")) \
            if "baseline_revision" in {row[1] for row in rows("PRAGMA table_info(variants)")} else None
        revision_commands = dict(rows("SELECT revision_id, command_id FROM revisions"))
        import_presets = {command for (command,) in rows(
            "SELECT command_id FROM commands WHERE kind = 'develop.applyPreset' AND instr(CAST(intent AS TEXT), '\"importJob\":\"') > 0")}

        # Orchestrator correction 2026-10-12: only commands that change the develop recipe count. A revision made
        # by a metadata-only command (the registry of the history checks: flags, ratings and labels `metadata.set`;
        # the descriptive and keyword batch kinds) keeps the import state, as the import's own steps do.
        keeps_state = {"import.applyMetadata"} | history.METADATA_ONLY_KINDS

        def on_import_state(revision, baseline):
            """True when `revision` is the baseline or follows it only through revisions that keep the develop recipe as
            the import made it (import-time steps and metadata-only commands; bounded like the app's walk)."""
            for _ in range(65):
                if revision == baseline:
                    return True
                entry = recipes.get(revision)
                command = revision_commands.get(revision)
                if entry is None or not (command_kinds.get(command) in keeps_state or command in import_presets):
                    return False
                revision = entry["parent"]
            return False
        for batch, index, command, before_id, after_id, variant in rows(
                "SELECT i.batch_id, i.item_index, i.command_id, i.before_revision, i.after_revision, " + variant_column + " "
                "FROM batch_items i JOIN batches b ON b.batch_id = i.batch_id WHERE 1 = 1" + role_filter + status_filter):
            kind = kinds.get(batch)
            if kind not in LENS_BATCH_KINDS:
                continue
            applied += 1
            applied_by_kind[kind] = applied_by_kind.get(kind, 0) + 1
            defaults_kind = kind in ("develop.lensDefaults", "develop.importDefaults")
            where = {"batch": hexid(batch), "item": index}
            if command_kinds.get(command) != kind:
                problems.append(dict(where, problem=f"the item's command is {command_kinds.get(command)!r}, not {kind}"))
            before, after = recipes.get(before_id), recipes.get(after_id)
            if before is None or after is None or after["parent"] != before_id:
                problems.append(dict(where, problem="the item's revision is not a readable child of its before revision"))
                continue
            try:
                old, new = profile_values(before["lensProfile"]), profile_values(after["lensProfile"])
                same_manual = manual_values(before["lensManual"]) == manual_values(after["lensManual"])
                old_ca, new_ca = ca_of(before), ca_of(after)
            except history.RecipeError as error:
                problems.append(dict(where, problem=str(error)))
                continue
            if after["others"] != before["others"] or not same_manual or after["crop"] != before["crop"] \
                    or after["defringe"] != before["defringe"]:
                problems.append(dict(where, problem="an operation other than lensProfile (and, S17c, caAuto) changed"))
            # Batch B1-J (S18b): the camera part of the one import-defaults step selects a look for a photo without one;
            # no other lens batch touches the look (catalog_look_checks V182 judges the reference itself).
            look_selected = before["cameraLook"] is None and after["cameraLook"] is not None
            if after["cameraLook"] != before["cameraLook"] and not (kind == "develop.importDefaults" and look_selected):
                problems.append(dict(where, problem="the camera look changed other than the import-defaults step selecting one for a photo without one"))
            if old["scales"] != new["scales"]:
                problems.append(dict(where, problem="the amounts changed"))
            # S17c: Lens Defaults turns caAuto on (pending) for a photo without one; nothing else ever changes it.
            # (Either version here: V175b judges the version a new operation records.)
            ca_turned_on = old_ca == CA_DEFAULT and new_ca["enabled"] and new_ca["resolved"] is None
            if new_ca != old_ca and not (defaults_kind and ca_turned_on):
                problems.append(dict(where, problem="caAuto changed other than Lens Defaults switching it on for a photo without one"))
            # ADR-083 item 3 with orchestrator decision 4 (corrected 2026-10-12): the import-defaults step is made on the
            # photo's IMPORT STATE and nowhere else: no develop-changing user command stands since the import. Its before
            # revision is the import baseline, or is reached from it only through the import's own steps (its metadata
            # step, its preset step: a `develop.applyPreset` whose intent names an import job) and metadata-only
            # commands (flags, ratings, labels, keywords, title, caption). Read from the commands' own records.
            if kind == "develop.importDefaults" and baselines is not None and variant is not None \
                    and not on_import_state(before_id, baselines.get(variant)):
                problems.append(dict(where, problem="an import-defaults item was not made on the photo's import state"))
            if defaults_kind:
                profile_on = new["enable"] and new["profile"] is not None
                # Batch B1-J: an import-defaults item may hold the camera part alone (its lens part skipped or off).
                camera_only = kind == "develop.importDefaults" and look_selected and new == old
                if not profile_on and not (ca_turned_on and new == old) and not camera_only:
                    problems.append(dict(where, problem="Lens Defaults did neither turn the corrections on with a profile nor (S17c) "
                                                        "only switch Remove Chromatic Aberration on"))
            else:
                same = old["profile"] is not None and new["profile"] is not None \
                    and all(old["profile"][key] == new["profile"][key] for key in ("key", "source")) and old["selection"] == new["selection"]
                if not same or old["enable"] != new["enable"]:
                    problems.append(dict(where, problem="an update changed the photo's profile, selection or switch"))
        # Batch B1-H (orchestrator rules 2026-10-11): the scope of the import-defaults step, from the stored rows only.
        if "variant_id" in item_columns:
            once, batch_variants = {}, {}
            item_status = "i.status" if "status" in item_columns else "'applied'"
            for batch, variant, status in rows(
                    "SELECT i.batch_id, i.variant_id, " + item_status + " FROM batch_items i JOIN batches b ON b.batch_id = i.batch_id "
                    "WHERE b.kind = 'develop.importDefaults'" + role_filter + " ORDER BY i.batch_id, i.item_index"):
                batch_variants.setdefault(batch, []).append(variant)
                if status == "applied":
                    once.setdefault(variant, []).append(batch)
            for variant, batches in sorted(once.items()):
                if len(batches) > 1:
                    problems.append({"variant": hexid(variant), "batches": sorted(hexid(batch) for batch in batches),
                                     "problem": "a photo got its import defaults more than once"})
            # One import job per batch: every photo of the batch was added by the same import job. An attached
            # companion (S19d: `imported` with its RAW's asset and outcome detail `attachedSidecar`) adds no photo.
            if "import_items" in tables and batch_variants:
                import_columns = {row[1] for row in rows("PRAGMA table_info(import_items)")}
                companion = " AND coalesce(outcome_detail, '') <> 'attachedSidecar'" if "outcome_detail" in import_columns else ""
                asset_jobs = {}
                for asset, job in rows("SELECT asset_id, job_id FROM import_items WHERE state = 'imported' AND asset_id IS NOT NULL" + companion):
                    asset_jobs.setdefault(asset, set()).add(job)
                variant_assets = dict(rows("SELECT variant_id, asset_id FROM variants"))
                for batch, variants in sorted(batch_variants.items()):
                    jobs, unknown = set(), 0
                    for variant in variants:
                        added_by = asset_jobs.get(variant_assets.get(variant), set())
                        jobs |= added_by
                        unknown += 0 if added_by else 1
                    if unknown:
                        problems.append({"batch": hexid(batch), "problem": f"{unknown} photo(s) of an import-defaults batch were added by no "
                                                                           "import job"})
                    if len(jobs) > 1:
                        problems.append({"batch": hexid(batch), "jobs": sorted(hexid(job) for job in jobs),
                                         "problem": "an import-defaults batch holds photos of more than one import job"})
    # The hook requires evidence (an applied item) before it counts V173 as checked on a run catalog: with none
    # this check passes on nothing, and a hook reports NOT RUN, never PASS (s17b_realuse.py).
    facts["s17bLensBatchItems"] = applied
    facts["s17bLensBatchItemsByKind"] = applied_by_kind
    report.check("V173-lens-batches", "each applied item of an apply-role lens defaults/update or import-defaults batch changed only "
                 "lensProfile (amounts, the Manual tab and the crop kept); defaults turn the corrections on with a profile; an update "
                 "keeps the profile and the switch; an import-defaults item was made on the import state (no develop-changing "
                 "user command since import), at most once per photo, "
                 "and the photos of one import-defaults batch were added by one import job",
                 not problems, [], problems[:20])

    # V173b (batch B1-H): the durable fact that an import job's import-defaults step is pending.
    if "import_defaults_steps" in tables and {"batches", "batch_items", "import_items", "jobs"} <= tables:
        problems, states = [], {}
        import_columns = {row[1] for row in rows("PRAGMA table_info(import_items)")}
        companion = " AND coalesce(i.outcome_detail, '') <> 'attachedSidecar'" if "outcome_detail" in import_columns else ""
        batch_columns = {row[1] for row in rows("PRAGMA table_info(batches)")}
        job_kinds = dict(rows("SELECT job_id, kind FROM jobs"))
        # Per apply-role import-defaults batch: its items, its frozen count, whether a Library undo/redo names it, its jobs.
        batches_of_job, jobless = {}, []
        frozen = "b.target_count" if "target_count" in batch_columns else "NULL"
        undone_sql = "EXISTS(SELECT 1 FROM batches u WHERE u.source_batch = b.batch_id)" if "source_batch" in batch_columns else "0"
        for batch, target_count, undone in rows(
                "SELECT b.batch_id, " + frozen + ", " + undone_sql + " FROM batches b WHERE b.kind = 'develop.importDefaults'"
                + (" AND b.role = 'apply'" if "role" in batch_columns else "")):
            items = rows("SELECT count(*) FROM batch_items WHERE batch_id = ?", batch)[0][0]
            jobs = {job for (job,) in rows(
                "SELECT DISTINCT i.job_id FROM batch_items m JOIN variants v ON v.variant_id = m.variant_id "
                "JOIN import_items i ON i.asset_id = v.asset_id AND i.state = 'imported'" + companion + " WHERE m.batch_id = ?", batch)}
            if not jobs:
                jobless.append(hexid(batch))
            for job in jobs:
                batches_of_job.setdefault(job, []).append({"batch": hexid(batch), "items": items, "targets": target_count, "undone": bool(undone)})
        for job, parts, state in rows("SELECT job_id, parts, state FROM import_defaults_steps"):
            where = {"job": hexid(job), "state": state}
            states[state] = states.get(state, 0) + 1
            # Batch B1-I: a Lightroom import job (S23b) carries the fact `notNeeded` from its first transaction (its
            # photos take their develop state from Lightroom; V-L19 in catalog_lightroom_checks.py checks the rest).
            if job_kinds.get(job) == "lightroomImport":
                if state != "notNeeded":
                    problems.append(dict(where, problem="the fact of a Lightroom import job is not notNeeded"))
            elif job_kinds.get(job) != "import":
                problems.append(dict(where, problem="the fact does not name an import job"))
            if parts not in ("lens", "camera", "lens,camera") or state not in ("pending", "finished", "notNeeded"):
                problems.append(dict(where, problem=f"unknown parts or state: {parts!r}"))
            own = batches_of_job.get(job, [])
            partial = [b["batch"] for b in own if not b["undone"] and b["targets"] is not None and b["items"] < b["targets"]]
            if state == "finished" and (not own or partial):
                problems.append(dict(where, problem="a finished fact without an import-defaults item of its job, or with a batch that "
                                                    "stopped part-way", partial=partial))
            if state == "notNeeded" and own:
                problems.append(dict(where, problem="a notNeeded fact although the job's photos have import-defaults items"))
        with_fact = {job for (job,) in rows("SELECT job_id FROM import_defaults_steps")}
        for job, own in sorted(batches_of_job.items()):
            if job not in with_fact:
                problems.append({"job": hexid(job), "batches": [b["batch"] for b in own],
                                 "problem": "an import-defaults batch of an import job that has no fact"})
        facts["importDefaultsFacts"] = states
        report.check("V173b-import-defaults-fact", "the durable fact of each import job's import-defaults step agrees with its batches: "
                     "finished with a complete batch, pending alone or with an unfinished batch, notNeeded with none; every batch has "
                     "its job's fact", not problems, [], problems[:20])

    # V174
    problems = []
    for revision, content in recipes.items():
        params = content["lensProfile"]
        reference = params.get("profile") if isinstance(params, dict) else None
        if not isinstance(reference, dict):
            continue
        where = {"revision": hexid(revision)}
        if reference.get("source") not in history.LENS_SOURCES:
            problems.append(dict(where, problem=f"profile source {str(reference.get('source'))[:64]!r} is not a source token"))
        for key in ("key", "name"):
            if not isinstance(reference.get(key), str) or path_like(reference[key]):
                problems.append(dict(where, problem=f"profile {key} looks like a file path or names an .lcp file"))
        if reference.get("source") == "userLCP" and not (isinstance(reference.get("sourceVersion"), str)
                                                          and LOWER_HEX64.match(reference["sourceVersion"])):
            problems.append(dict(where, problem="an imported profile is not named by its SHA-256"))
    report.check("V174-lens-no-adobe-file", "no lensProfile names a file: the source is a token, the key and name are not paths or .lcp "
                 "file names, an imported profile is named by its SHA-256", not problems, [], problems[:20])

    # V175 (S17c)
    intents = {}
    for command, intent in rows("SELECT command_id, intent FROM commands"):
        try:
            intents[command] = json.loads(intent.decode("utf-8") if isinstance(intent, (bytes, bytearray)) else intent)
        except (ValueError, AttributeError, UnicodeDecodeError):
            intents[command] = {}
    revision_commands = dict(rows("SELECT revision_id, command_id FROM revisions"))
    command_kinds = {bytes(command): kind for command, kind in rows("SELECT command_id, kind FROM commands")}
    stored, stored_by_status, restored_count = 0, {}, 0
    for revision, content in recipes.items():
        parent = recipes.get(content["parent"])
        if parent is None:
            continue
        try:
            old_ca, new_ca = ca_of(parent), ca_of(content)
        except history.RecipeError as error:
            # Never a silent skip (B2-A lease 9 review of V175): a revision whose own or parent's caAuto does not parse is a
            # problem here too, so the store rules below are never vacuous for it.
            ca_problems.append({"revision": hexid(revision), "problem": f"caAuto of the revision or its parent unreadable: {error}"})
            continue
        if command_kinds.get(bytes(revision_commands.get(revision) or b"")) in CA_RESTORING_KINDS:
            # ADR-131 item 3 with ADR-100.1: a snapshot, a recovery checkpoint or Reset puts back a recorded recipe, whose
            # caAuto (version and result) is the recorded one, not a new estimate; such a revision stores nothing new.
            restored_count += 1
            continue
        if old_ca["resolved"] is not None and new_ca["resolved"] is not None and old_ca["resolved"] != new_ca["resolved"]:
            ca_problems.append({"revision": hexid(revision), "problem": "a stored estimate was replaced by another one"})
        if old_ca["resolved"] is None and new_ca["resolved"] is not None:
            # A stored result of any status (estimated, skipped:lowEdges, rejected:bounds, rejected:residual) is allowed and
            # judged the same way: the command must name exactly it.
            stored += 1
            status = new_ca["resolved"]["status"]
            stored_by_status[status] = stored_by_status.get(status, 0) + 1
            intent = intents.get(revision_commands.get(revision), {})
            patch = intent.get("patch") if isinstance(intent.get("patch"), dict) else {}
            lens = patch.get("lens") if isinstance(patch.get("lens"), dict) else {}
            try:
                named = ca_named(intent.get("autoCAStored")) or (ca_named(lens.get("estimate")) if lens.get("edit") == "setCAAuto" else None)
            except history.RecipeError as error:
                named = None
                ca_problems.append({"revision": hexid(revision), "problem": str(error)})
            if (named[1] if named else None) != new_ca["resolved"]:
                ca_problems.append({"revision": hexid(revision), "problem": "an estimate was stored that its command does not name",
                                    "stored": new_ca["resolved"], "named": named[1] if named else None})
            elif named[0] is not None and named[0] != new_ca["version"]:
                # ORACLE-V2-SPEC C3: like with like. A v1 estimate never fills a v2 operation, nor a v2 estimate a v1 one.
                ca_problems.append({"revision": hexid(revision), "problem": f"a version-{named[0]} estimate was stored on a version-"
                                    f"{new_ca['version']} caAuto operation (a pending operation is filled only by its own version)"})
    facts["s17cAutoCA"] = {"revisionsWithCaAuto": ca_count, "estimatesStored": stored, "storedByStatus": stored_by_status}
    if restored_count:
        facts["s17cAutoCA"]["restoredRecipes"] = restored_count
    report.check("V175-ca-auto", "every caAuto operation is valid v1 or v2 (ADR-131) in a graph-3 recipe (no import baseline has one, "
                 "except a sidecar import "
                 "baseline's caAuto, on and pending, that its applying read's registration took from the retained sidecar's "
                 "AutoLateralCA, and a Lightroom-import baseline's caAuto, on and pending, made by the photo's own Lightroom import "
                 "or a relink merge); a stored estimate is "
                 "never replaced; every estimate stored on a pending caAuto is the one its command names (autoCAStored or the "
                 "setCAAuto patch's estimate), of the operation's own version", not ca_problems, [], ca_problems[:20])

    verify_ca_versions(connection, report, facts, recipes, copy_roots, command_kinds, tables)


# ADR-131 item 3 / ORACLE-V2-SPEC section C: caAuto process versions (V175b).
# The commands that may create a caAuto operation where the parent has none (C2: Remove CA on, Lens Defaults and the
# import-defaults step, a preset, a sidecar or Lightroom import, Copy/Sync); a parentless baseline counts when one of
# the import kinds made it. Each new operation records the current version (2).
CA_CREATING_KINDS = {"edit.lens", "develop.lensDefaults", "develop.importDefaults", "develop.paste", "develop.pastePrevious",
                     "develop.sync", "develop.applyPreset", "import.registerAsset", "lightroom.import.photo"}
# Commands that put back a recorded recipe (a snapshot, a recovery checkpoint, Reset to the photo's baseline): the
# operation they restore keeps the version it was recorded with, so their revisions are not judged for crossing versions.
CA_RESTORING_KINDS = {"snapshot.apply", "edit.recover", "develop.reset"}


def _command_order(connection):
    """{command id: order}: the `sequence` column when the schema has one (V1 core schema), else insertion order."""
    columns = {row[1] for row in connection.execute("PRAGMA table_info(commands)")}
    order = "sequence" if "sequence" in columns else "rowid"
    return {bytes(command): position for command, position in connection.execute(f"SELECT command_id, {order} FROM commands")}


def _process_batch_providers(connection, tables):
    """{after revision: source.provider} of the applied items of develop.updateProcess batches whose `batches.value` is
    readable ({} when the schema has no value column)."""
    if not {"batches", "batch_items"} <= tables or "value" not in {row[1] for row in connection.execute("PRAGMA table_info(batches)")}:
        return {}
    found = {}
    for after, value in connection.execute(
            "SELECT i.after_revision, b.value FROM batch_items i JOIN batches b ON b.batch_id = i.batch_id "
            "WHERE b.kind = 'develop.updateProcess' AND i.after_revision IS NOT NULL"):
        try:
            source = json.loads(value.decode("utf-8") if isinstance(value, (bytes, bytearray)) else value).get("source") or {}
        except (ValueError, AttributeError, UnicodeDecodeError):
            source = {}
        found[bytes(after)] = source.get("provider") if isinstance(source, dict) else None
    return found


def verify_ca_versions(connection, report, facts, recipes, copy_roots, command_kinds, tables):
    """V175b (ADR-131 item 3, ORACLE-V2-SPEC C1-C4), from the recipes' caAuto op versions and the commands that made them:
      (a) versions never cross: a revision whose parent and own recipe both hold caAuto keeps the parent's version, except
          Update to Current Process (judged by (c)) and a command that puts back a recorded recipe (CA_RESTORING_KINDS);
      (b) a NEW operation (a creating command, CA_CREATING_KINDS, on a parent without one, or an import baseline made by one)
          records version 2 once the current process is in use: from the first command (catalog order) whose revision
          holds a version-2 caAuto on, no new operation is version 1 (a catalog made by an earlier build keeps its v1
          creations; this verifier cannot tell builds apart otherwise, so a catalog with no version-2 operation at all
          is not judged by (b): `facts["s17cAutoCAVersions"]` reports it, and a hook needs a v2 creation as evidence);
      (c) Update to Current Process (develop.updateProcess): a v1 operation on becomes version 2, on, nothing resolved; an
          off v1 operation (with its stored result) becomes no operation; a v2 operation, or none, is unchanged; a batch
          that moved a caAuto names the current process, source.provider = process/embeddedLens2/grain4/caAuto2.
    (C3, a pending operation filled only by an estimate of its own version, is V175's.)"""
    problems = []
    order = _command_order(connection)
    revision_commands = {bytes(revision): (bytes(command) if command is not None else None)
                         for revision, command in connection.execute("SELECT revision_id, command_id FROM revisions")}
    kinds = {bytes(command): kind for command, kind in command_kinds.items()} if command_kinds else {}
    providers = _process_batch_providers(connection, tables)
    counts = {"created": {"1": 0, "2": 0}, "crossedByProcessUpdate": 0, "removedByProcessUpdate": 0, "restored": 0}

    def version_of(content):
        version = content.get("caAutoVersion")
        return version if content.get("caAuto") is not None and type(version) is int and version in history.CA_AUTO_VERSIONS else None

    v2_since = min((order.get(revision_commands.get(bytes(revision)), float("inf")) for revision, content in recipes.items()
                    if version_of(content) == 2), default=None)
    for revision, content in recipes.items():
        revision = bytes(revision)
        command = revision_commands.get(revision)
        kind = kinds.get(command)
        where = {"revision": hexid(revision), "command": kind}
        parent = recipes.get(content["parent"]) if content["parent"] is not None else None
        version, parent_version = version_of(content), (version_of(parent) if parent is not None else None)
        if kind in history.PROCESS_BATCH_KINDS:
            if parent is None:
                continue
            old_doc = {"operations": [] if parent["caAuto"] is None else
                       [{"id": "caAuto", "params": parent["caAuto"], "version": parent["caAutoVersion"]}]}
            new_doc = {"operations": [] if content["caAuto"] is None else
                       [{"id": "caAuto", "params": content["caAuto"], "version": content["caAutoVersion"]}]}
            old_op, new_op, problem = history.process_ca_auto_change(old_doc, new_doc)
            if problem:
                problems.append(dict(where, problem=problem))
            elif old_op != new_op:
                counts["crossedByProcessUpdate" if new_op is not None else "removedByProcessUpdate"] += 1
                if revision in providers and providers[revision] != history.CURRENT_PROCESS_TOKEN:
                    problems.append(dict(where, problem=f"Update to Current Process moved caAuto under provider {providers[revision]!r}, "
                                                        f"not {history.CURRENT_PROCESS_TOKEN!r}"))
            continue
        if version is None:
            continue
        if parent_version is not None and parent_version != version:
            if kind in CA_RESTORING_KINDS:
                counts["restored"] += 1
            else:
                problems.append(dict(where, problem=f"caAuto version {parent_version} became version {version} (versions never cross "
                                                    "outside Update to Current Process)"))
            continue
        is_baseline = content["parent"] is None and revision not in copy_roots
        created = (parent is not None and parent["caAuto"] is None) or is_baseline
        if created and kind in CA_CREATING_KINDS:
            counts["created"][str(version)] += 1
            if version != history.CA_AUTO_CURRENT_VERSION and v2_since is not None and order.get(command, -1) >= v2_since:
                problems.append(dict(where, problem=f"a new caAuto operation recorded version {version} after the current process "
                                                    f"(version {history.CA_AUTO_CURRENT_VERSION}) was in use"))
    facts["s17cAutoCAVersions"] = dict(counts, currentProcessInUse=v2_since is not None)
    report.check("V175b-ca-auto-versions", "caAuto process versions (ADR-131, ADR-100.1): an operation keeps its recorded version "
                 "through every edit (except Update to Current Process and a restored recipe); a new operation records version 2 once "
                 "version 2 is in use; Update to Current Process moves v1 to v2 (on: re-estimated; off: removed) under the current "
                 "process token and leaves v2 alone", not problems, [], problems[:20])


# --- self-test ------------------------------------------------------------------------------

class _Report:
    def __init__(self):
        self.results = {}

    def check(self, identifier, description, passed, expected, observed):
        self.results[identifier] = (bool(passed), observed)


SELF_TEST_SCHEMA = """
CREATE TABLE assets(asset_id BLOB PRIMARY KEY, orientation INTEGER NOT NULL);
CREATE TABLE variants(variant_id BLOB PRIMARY KEY, asset_id BLOB NOT NULL, copy_of_variant BLOB, baseline_revision BLOB);
CREATE TABLE commands(command_id BLOB PRIMARY KEY, kind TEXT NOT NULL, intent BLOB NOT NULL);
CREATE TABLE revisions(revision_id BLOB PRIMARY KEY, variant_id BLOB NOT NULL, parent_revision BLOB, command_id BLOB, recipe BLOB NOT NULL,
                       graph_version INTEGER NOT NULL);
CREATE TABLE history_events(variant_id BLOB, command_id BLOB, action TEXT, label TEXT);
CREATE TABLE recovery_checkpoints(gesture_id BLOB, recipe BLOB);
CREATE TABLE batches(batch_id BLOB PRIMARY KEY, kind TEXT NOT NULL, role TEXT NOT NULL DEFAULT 'apply');
CREATE TABLE batch_items(batch_id BLOB, item_index INTEGER, command_id BLOB, before_revision BLOB, after_revision BLOB,
                         status TEXT NOT NULL DEFAULT 'applied', variant_id BLOB);
CREATE TABLE import_items(job_id BLOB, asset_id BLOB, state TEXT, outcome_detail TEXT);
CREATE TABLE jobs(job_id BLOB PRIMARY KEY, kind TEXT NOT NULL);
"""
# Batch B1-H: the fact table of schema 11 and the batch columns V173b reads, added to a self-test catalog on request
# (the other self-test catalogs stand for older schemas, where V173b does not run).
SELF_TEST_FACTS = """
CREATE TABLE import_defaults_steps(job_id BLOB PRIMARY KEY, parts TEXT NOT NULL, state TEXT NOT NULL);
ALTER TABLE batches ADD COLUMN target_count INTEGER;
ALTER TABLE batches ADD COLUMN source_batch BLOB;
"""
_ASSET = "0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"
_PROFILE = {
    "enable": True,
    "profile": {"calibAspect": 1.5, "calibCrop": 1.6, "key": "Synthetic|17-40-like ptlens", "mountRelation": "native",
                "name": "17-40-like ptlens f/1.8", "source": "lensfun", "sourceVersion": "0" * 40},
    "resolved": {"center": [0, 0], "distortion": {"model": "ptlens", "terms": [-0.003, 0.02, -0.001]}, "flags": ["focusDistanceAssumed"],
                 "imageCrop": 1.613, "orientation": 1, "realFocal": 40, "tca": None, "vignetting": {"model": "pa", "terms": [-0.8, 0.3, -0.1]}},
    "scales": {"distortion": 100, "tca": 100, "vignetting": 100}, "selection": {"mode": "auto", "ruleID": None},
    "shot": {"apertureSource": "exif", "distanceM": None, "fNumber": 5.6, "focalMM": 40, "focalSource": "exif"},
}


def _recipe(graph=3, profile=None, manual=None, exposure=None, crop=None, ca=None, look=None, defringe=None, ca_version=1):
    operations = []
    if profile is not None:
        operations.append({"id": "lensProfile", "params": profile, "version": 1})
    if look is not None:
        operations.append({"id": "cameraLook", "params": {"look": look}, "version": 1})
    if manual is not None:
        operations.append({"id": "lensManual", "params": {"distortion": manual[0], "vignetting": {"amount": manual[1], "midpoint": manual[2]}},
                           "version": 1})
    if exposure is not None:
        operations.append({"id": "exposure", "params": {"ev": exposure}, "version": 1})
    if ca is not None:
        operations.append({"id": "caAuto", "params": ca, "version": ca_version})
    if crop is not None:
        operations.append({"id": "crop", "params": crop, "version": 1})
    if defringe is not None:
        operations.append({"id": "defringe", "params": defringe, "version": 1})
    return json.dumps({"acceptedArtifacts": [], "graphVersion": graph, "maskRoots": [], "operations": operations, "profileDependencies": [],
                       "providerConfig": {"decoderSelection": "providerDefault", "kind": "cameraRaw"}, "schemaVersion": 1,
                       "sourceAssetID": _ASSET}, sort_keys=True, separators=(",", ":")).encode()


def _crop(constrain, inset=0.0):
    return {"angle": 0, "aspect": "original", "bottom": 1 - inset, "constrain": constrain, "flipH": False, "left": inset, "quarterTurns": 0,
            "right": 1 - inset, "top": inset}


class _Catalog:
    def __init__(self, orientation=1):
        self.db = sqlite3.connect(":memory:")
        self.db.executescript(SELF_TEST_SCHEMA)
        self.asset, self.variant = uuid.UUID(_ASSET).bytes, uuid.uuid4().bytes
        self.db.execute("INSERT INTO assets VALUES (?, ?)", (self.asset, orientation))
        self.db.execute("INSERT INTO variants VALUES (?, ?, NULL, NULL)", (self.variant, self.asset))
        self.head = self.revision(None, _recipe(graph=1), graph=1)
        self.baseline = self.head
        self.db.execute("UPDATE variants SET baseline_revision = ? WHERE variant_id = ?", (self.baseline, self.variant))
        # The import job that added the photo (V173's one-import-job-per-batch rule reads it).
        self.job = uuid.uuid4().bytes
        self.db.execute("INSERT INTO import_items VALUES (?, ?, 'imported', NULL)", (self.job, self.asset))
        self.db.execute("INSERT INTO jobs VALUES (?, 'import')", (self.job,))

    def with_facts(self):
        """The schema-11 fact table (and the batch columns V173b reads)."""
        self.db.executescript(SELF_TEST_FACTS)
        return self

    def fact(self, state, job=None, parts="lens"):
        self.db.execute("INSERT INTO import_defaults_steps VALUES (?, ?, ?)", (job or self.job, parts, state))

    def freeze(self, batch, targets):
        self.db.execute("UPDATE batches SET target_count = ? WHERE batch_id = ?", (targets, batch))

    def second_photo(self, job=None, detail=None):
        """Another photo with its own baseline, added by `job` (a new import job when None; no job when False)."""
        asset, variant, baseline = uuid.uuid4().bytes, uuid.uuid4().bytes, uuid.uuid4().bytes
        self.db.execute("INSERT INTO assets VALUES (?, 1)", (asset,))
        self.db.execute("INSERT INTO variants VALUES (?, ?, NULL, ?)", (variant, asset, baseline))
        self.db.execute("INSERT INTO revisions VALUES (?, ?, NULL, NULL, ?, 1)", (baseline, variant, _recipe(graph=1)))
        if job is not False:
            self.db.execute("INSERT INTO import_items VALUES (?, ?, 'imported', ?)", (job or uuid.uuid4().bytes, asset, detail))
        return variant, baseline

    def import_defaults_item(self, batch, index, variant, baseline, status="applied"):
        """An item of the apply-role import-defaults batch `batch` (made on first use) on another photo's baseline."""
        if self.db.execute("SELECT count(*) FROM batches WHERE batch_id = ?", (batch,)).fetchone()[0] == 0:
            self.db.execute("INSERT INTO batches(batch_id, kind, role) VALUES (?, 'develop.importDefaults', 'apply')", (batch,))
        command, after = uuid.uuid4().bytes, baseline
        self.db.execute("INSERT INTO commands VALUES (?, 'develop.importDefaults', ?)", (command, b"{}"))
        if status == "applied":
            after = uuid.uuid4().bytes
            self.db.execute("INSERT INTO revisions VALUES (?, ?, ?, ?, ?, 3)",
                            (after, variant, baseline, command, _recipe(profile=_PROFILE, ca={"enabled": True, "resolved": None})))
        self.db.execute("INSERT INTO batch_items VALUES (?, ?, ?, ?, ?, ?, ?)", (batch, index, command, baseline, after, status, variant))
        return after

    def lightroom_baseline(self, params, notes, applied=("LensProfileEnable",), kind="lightroom.import.photo", mapped=True, ca=None):
        """Another photo whose parentless baseline holds `params` as lensProfile (and `ca` as caAuto), made by a command of
        `kind`; with `mapped`, its `lightroom_import_map` row names that command and a report with `notes` and `applied`."""
        self.db.execute("CREATE TABLE IF NOT EXISTS lightroom_import_map(variant_id BLOB, command_id BLOB, detail BLOB)")
        asset, variant, baseline, command = uuid.uuid4().bytes, uuid.uuid4().bytes, uuid.uuid4().bytes, uuid.uuid4().bytes
        self.db.execute("INSERT INTO assets VALUES (?, 1)", (asset,))
        self.db.execute("INSERT INTO variants VALUES (?, ?, NULL, ?)", (variant, asset, baseline))
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, b"{}"))
        self.db.execute("INSERT INTO revisions VALUES (?, ?, NULL, ?, ?, 3)", (baseline, variant, command, _recipe(profile=params, ca=ca)))
        if mapped:
            report = {"applied": list(applied), "deferred": [], "notes": list(notes), "outcome": "partial"}
            self.db.execute("INSERT INTO lightroom_import_map VALUES (?, ?, ?)", (variant, command, json.dumps(report).encode()))
        return variant

    def revision(self, command, recipe, graph=3, parent="head"):
        identifier = uuid.uuid4().bytes
        base = None if command is None and parent == "head" else (self.head if parent == "head" else parent)
        self.db.execute("INSERT INTO revisions VALUES (?, ?, ?, ?, ?, ?)", (identifier, self.variant, base, command, recipe, graph))
        return identifier

    def lens_edit(self, edit, recipe, label, kind="edit.lens", stored=None):
        command = uuid.uuid4().bytes
        body = {"action": "edit", "patch": {"lens": edit} if kind == "edit.lens" else edit}
        if stored is not None:
            body["autoCAStored"] = stored
        intent = json.dumps(body, sort_keys=True).encode()
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, intent))
        self.head = self.revision(command, recipe)
        self.db.execute("INSERT INTO history_events VALUES (?, ?, 'edit', ?)", (self.variant, command, label))
        return command

    def batch_item(self, kind, recipe, command_kind=None, role="apply", status="applied"):
        batch, command = uuid.uuid4().bytes, uuid.uuid4().bytes
        self.db.execute("INSERT INTO batches(batch_id, kind, role) VALUES (?, ?, ?)", (batch, kind, role))
        self.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, command_kind or kind, b"{}"))
        before = self.head
        self.head = self.revision(command, recipe)
        self.db.execute("INSERT INTO batch_items VALUES (?, 0, ?, ?, ?, ?, ?)", (batch, command, before, self.head, status, self.variant))

    def run(self):
        report, facts = _Report(), {}
        verify_s17b(self.db, report, facts)
        return report.results, facts


def _scenario(catalog):
    """A valid history: enable, a scale, a Manual control, an assignment with a crop refit (Constrain on), a removal,
    and a lens defaults and update batch."""
    lcp = dict(_PROFILE["profile"], key="userLCP|55555555aaaaaaaa", name="Synthetic LCP", source="userLCP", mountRelation="otherMount",
               sourceVersion="5" * 8 + "a" * 56)
    off = dict(_PROFILE, enable=False)
    catalog.lens_edit({"edit": "assign", "assignment": {key: off[key] for key in ("profile", "resolved", "selection", "shot")},
                       "source": {"h": 4640, "w": 6960}, "step": "aperture"}, _recipe(profile=off), "Lens Aperture")
    catalog.lens_edit({"edit": "setEnabled", "on": True, "source": None}, _recipe(profile=_PROFILE), "Enable Profile Corrections")
    scaled = dict(_PROFILE, scales={"distortion": 200, "tca": 100, "vignetting": 100})
    catalog.lens_edit({"edit": "setScale", "field": "distortion", "source": None, "value": 250}, _recipe(profile=scaled), "Distortion Amount")
    catalog.lens_edit({"edit": "setManual", "field": "vignettingMidpoint", "source": None, "value": 30},
                      _recipe(profile=scaled, manual=(0, 0, 30)), "Lens Vignetting Midpoint")
    command = uuid.uuid4().bytes
    catalog.db.execute("INSERT INTO commands VALUES (?, 'edit.geometry', ?)", (command, b'{"patch":{"setCrop":{}}}'))
    catalog.head = catalog.revision(command, _recipe(profile=scaled, manual=(0, 0, 30), crop=_crop(True)))
    manual = dict(scaled, profile=lcp, selection={"mode": "manual", "ruleID": None},
                  resolved=dict(_PROFILE["resolved"], distortion={"focal": [1.7, 1.7], "imageCenter": [0.5, 0.5], "model": "acm",
                                                                   "terms": [-0.1, 0.1, 0, 0, 0]}, vignetting=None))
    catalog.lens_edit({"edit": "assign", "assignment": {key: manual[key] for key in ("profile", "resolved", "selection", "shot")},
                       "source": {"h": 4640, "w": 6960}, "step": "assign"},
                      _recipe(profile=manual, manual=(0, 0, 30), crop=_crop(True, 0.02)), "Lens Profile")
    removed = dict(manual, profile=None, resolved=None, selection=SELECTION_AUTO, shot=SHOT_NONE)
    catalog.lens_edit({"edit": "removeProfile", "source": None}, _recipe(profile=removed, manual=(0, 0, 30), crop=_crop(True, 0.02)),
                      "Remove Lens Profile")
    defaults = dict(_PROFILE, scales=removed["scales"])
    catalog.batch_item("develop.lensDefaults", _recipe(profile=defaults, manual=(0, 0, 30), crop=_crop(True, 0.02)))
    updated = dict(defaults, profile=dict(defaults["profile"], sourceVersion="1" * 40))
    catalog.batch_item("develop.lensUpdate", _recipe(profile=updated, manual=(0, 0, 30), crop=_crop(True, 0.02)))
    return updated


def self_test():
    outcomes = []

    def expect(name, results, failing):
        failed = sorted(identifier for identifier, (passed, _) in results.items() if not passed)
        ok = failed == sorted(failing)
        outcomes.append({"case": name, "failed": failed, "expected": sorted(failing), "result": "PASS" if ok else "FAIL"})

    catalog = _Catalog()
    head = _scenario(catalog)
    results, facts = catalog.run()
    expect("valid history", results, [])
    if facts.get("s17bLensCommands", {}).get("cropRefits") != 1 or facts.get("s17bLensBatchItems") != 2:
        outcomes.append({"case": "valid history facts", "result": "FAIL", "facts": facts})

    # Lease 12: Enable Profile Corrections on a photo without a profile (assign, step "enable") is a known step.
    catalog = _Catalog()
    catalog.lens_edit({"edit": "assign", "assignment": {key: _PROFILE[key] for key in ("profile", "resolved", "selection", "shot")},
                       "source": None, "step": "enable"}, _recipe(profile=_PROFILE), "Enable Profile Corrections")
    expect("Enable Profile Corrections resolving a profile (V171)", catalog.run()[0], [])

    catalog = _Catalog()
    _scenario(catalog)
    catalog.db.execute("INSERT INTO recovery_checkpoints VALUES (?, ?)", (uuid.uuid4().bytes, _recipe(profile=dict(
        _PROFILE, resolved=dict(_PROFILE["resolved"], flags=["noAperture", "focusDistanceAssumed"])))))
    expect("checkpoint with unsorted flags (V170)", catalog.run()[0], ["V170-lens-operations"])

    catalog = _Catalog()
    catalog.head = catalog.revision(None, _recipe(profile=_PROFILE), parent=None)
    expect("import baseline with a lens profile (V170)", catalog.run()[0], ["V170-lens-operations"])

    # Batch B1-I (orchestrator decision 2026-10-17): a Lightroom-import baseline's lensProfile, only as the app resolved it
    # and as the photo's import report records it.
    assigned, waiting = LR_LENS_ASSIGNED[0], LR_LENS_NOT_ASSIGNED[3]
    unassigned = dict(_PROFILE, profile=None, resolved=None, shot=SHOT_NONE)
    lcp = dict(_PROFILE, profile=dict(_PROFILE["profile"], key="userLCP|55555555aaaaaaaa", name="Synthetic LCP", source="userLCP",
                                      sourceVersion="5" * 8 + "a" * 56))
    for name, params, notes, applied, kind, mapped, failing in (
            ("Lensfun profile, reported as assigned", _PROFILE, [assigned], ["LensProfileEnable"], "lightroom.import.photo", True, []),
            ("imported LCP named by its SHA-256, reported as assigned", lcp, [assigned], ["LensProfileEnable"], "lightroom.import.photo", True, []),
            ("no profile (decided when the original is online), reported", unassigned, [waiting], ["LensProfileEnable"],
             "lightroom.import.photo", True, []),
            ("switch off, no profile, a lens-profile field applied",
             dict(unassigned, enable=False, scales={"distortion": 80, "tca": 100, "vignetting": 100}), [], ["LensProfileDistortionScale"],
             "lightroom.import.photo", True, []),
            ("an Adobe profile the user did not import", dict(_PROFILE, profile=dict(_PROFILE["profile"], source="adobe")), [assigned],
             ["LensProfileEnable"], "lightroom.import.photo", True, ["V170-lens-operations", "V174-lens-no-adobe-file"]),
            ("switch off, no profile, nothing reported", dict(unassigned, enable=False, scales={"distortion": 80, "tca": 100, "vignetting": 100}),
             [], ["Exposure2012"], "lightroom.import.photo", True, ["V170-lens-operations"]),
            ("a userLCP whose key is not its SHA-256", dict(lcp, profile=dict(lcp["profile"], key="userLCP|0123456789abcdef")), [assigned],
             ["LensProfileEnable"], "lightroom.import.photo", True, ["V170-lens-operations"]),
            ("a project calibration", dict(_PROFILE, profile=dict(_PROFILE["profile"], source="projectCalibration")), [assigned],
             ["LensProfileEnable"], "lightroom.import.photo", True, ["V170-lens-operations"]),
            ("Lensfun profile the report does not record", _PROFILE, [], ["LensProfileEnable"], "lightroom.import.photo", True,
             ["V170-lens-operations"]),
            ("Lensfun profile the report records as not assigned", _PROFILE, [waiting], ["LensProfileEnable"], "lightroom.import.photo", True,
             ["V170-lens-operations"]),
            ("no profile, switch on, no lens line", unassigned, [], ["LensProfileEnable"], "lightroom.import.photo", True,
             ["V170-lens-operations"]),
            ("a non-Lightroom baseline (no map row)", _PROFILE, [assigned], ["LensProfileEnable"], "import.file", False,
             ["V170-lens-operations"]),
            ("a mapped variant whose baseline another command made", _PROFILE, [assigned], ["LensProfileEnable"], "import.file", True,
             ["V170-lens-operations"])):
        catalog = _Catalog()
        catalog.lightroom_baseline(params, notes, applied, kind, mapped)
        expect(f"Lightroom-import baseline: {name} (V170)", catalog.run()[0], failing)
    catalog = _Catalog()
    variant = catalog.lightroom_baseline(_PROFILE, [assigned])
    catalog.db.execute("UPDATE revisions SET recipe = ? WHERE variant_id = ?", (_recipe(profile=_PROFILE, manual=(5, 0, 50)), variant))
    expect("Lightroom-import baseline with lensManual (V170)", catalog.run()[0], ["V170-lens-operations"])
    # A relink merge's re-created baseline (S23c) is read with its old variant's report.
    catalog = _Catalog()
    catalog.db.execute("CREATE TABLE lightroom_merged_variants(old_variant_id BLOB, new_variant_id BLOB)")
    old = catalog.lightroom_baseline(unassigned, [waiting])
    for kind, failing in (("lightroom.relink.variant", []), ("import.file", ["V170-lens-operations"])):
        merged = catalog.lightroom_baseline(unassigned, [], kind=kind, mapped=False)
        catalog.db.execute("INSERT INTO lightroom_merged_variants VALUES (?, ?)", (old, merged))
        results, facts = catalog.run()
        expect(f"a relink merge's baseline made by {kind} (V170)", results, failing)
    if facts.get("s17bLensOperations", {}).get("lightroomImportBaselines") != 2:
        outcomes.append({"case": "V170 counts the accepted Lightroom-import baselines", "found": facts.get("s17bLensOperations"),
                         "result": "FAIL"})

    # ADR-129 item 6c (V175): a Lightroom-import baseline may hold caAuto, on and pending, when the photo's own Lightroom import
    # (or a relink merge) made it; dispatched as V170 (Lightroom rule for an import-map variant, the sidecar rule otherwise).
    pending, applied_ca = {"enabled": True, "resolved": None}, ["AutoLateralCA"]
    estimate = {"enabled": True, "resolved": {"c1B": 0.001, "c1R": -0.001, "c3B": 0.0, "c3R": 0.0, "status": "estimated"}}
    for name, ca, kind, mapped, failing in (
            ("on and pending, made by its own Lightroom import", pending, "lightroom.import.photo", True, []),
            ("made by another command", pending, "import.file", True, ["V175-ca-auto"]),
            ("made by another photo's command of the right kind", pending, "lightroom.import.photo", "other", ["V175-ca-auto"]),
            ("not pending (an estimate stored at import)", estimate, "lightroom.import.photo", True, ["V175-ca-auto"]),
            ("switched off", {"enabled": False, "resolved": None}, "lightroom.import.photo", True, ["V175-ca-auto"]),
            ("a non-Lightroom import baseline (no map row, no sidecar read)", pending, "import.file", False, ["V175-ca-auto"])):
        catalog = _Catalog()
        variant = catalog.lightroom_baseline(None, [], applied_ca, kind, mapped is not False, ca=ca)
        if mapped == "other":
            catalog.db.execute("UPDATE lightroom_import_map SET command_id = ? WHERE variant_id = ?", (uuid.uuid4().bytes, variant))
        results, facts = catalog.run()
        expect(f"Lightroom-import baseline caAuto: {name} (V175)", results, failing)
        if facts.get("s17bLightroomBaselineCaAuto") != (1 if not failing else 0) or facts["s17bSidecarBaselineManualAndCA"]["caAuto"] != 0:
            outcomes.append({"case": f"V175 counts the Lightroom caAuto baseline: {name}", "result": "FAIL", "facts": facts})
    catalog = _Catalog()
    catalog.db.execute("CREATE TABLE lightroom_merged_variants(old_variant_id BLOB, new_variant_id BLOB)")
    old = catalog.lightroom_baseline(None, [], applied_ca, ca=pending)
    for kind, failing in (("lightroom.relink.variant", []), ("import.file", ["V175-ca-auto"])):
        merged = catalog.lightroom_baseline(None, [], kind=kind, mapped=False, ca=pending)
        catalog.db.execute("INSERT INTO lightroom_merged_variants VALUES (?, ?)", (old, merged))
        expect(f"a relink merge's caAuto baseline made by {kind} (V175)", catalog.run()[0], failing)

    catalog = _Catalog()
    head = _scenario(catalog)
    catalog.lens_edit({"edit": "setScale", "field": "tca", "source": None, "value": 50},
                      _recipe(profile=dict(head, scales=dict(head["scales"], tca=50)), manual=(0, 0, 30), crop=_crop(True, 0.02), exposure=0.5),
                      "Chromatic Aberration Amount")
    expect("a lens edit that also changed the exposure (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog()
    head = _scenario(catalog)
    catalog.lens_edit({"edit": "setManual", "field": "distortion", "source": None, "value": 12}, _recipe(profile=head, manual=(12, 0, 30),
                      crop=_crop(True, 0.02)), "Manual Distortion")
    catalog.lens_edit({"edit": "setEnabled", "on": False, "source": None}, _recipe(profile=dict(head, enable=False), manual=(12, 0, 30),
                      crop=_crop(True, 0.02)), "Enable Profile Corrections")
    expect("a wrong label (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog()
    catalog.head = catalog.revision(uuid.uuid4().bytes, _recipe(profile=_PROFILE))
    catalog.lens_edit({"edit": "setScale", "field": "vignetting", "source": None, "value": 0},
                      _recipe(profile=dict(_PROFILE, scales={"distortion": 100, "tca": 100, "vignetting": 0}), crop=_crop(False, 0.05)),
                      "Vignetting Amount")
    expect("a crop refit with Constrain off (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setScale", "field": "distortion", "source": None, "value": 50}, _recipe(profile=_PROFILE), "Distortion Amount")
    expect("a revision that is not the intent applied (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog(orientation=6)
    _scenario(catalog)
    expect("resolved for another orientation (V172)", catalog.run()[0], ["V172-lens-resolution"])

    catalog = _Catalog()
    head = _scenario(catalog)
    catalog.batch_item("develop.lensUpdate", _recipe(profile=head, manual=(5, 0, 30), crop=_crop(True, 0.02)))
    expect("a lens batch that changed the Manual tab (V173)", catalog.run()[0], ["V173-lens-batches"])

    catalog = _Catalog()
    head = _scenario(catalog)
    catalog.batch_item("develop.lensDefaults", _recipe(profile=head, manual=(0, 0, 30), crop=_crop(True, 0.03)))
    expect("a lens batch that moved the crop (V173)", catalog.run()[0], ["V173-lens-batches"])

    catalog = _Catalog()
    head = _scenario(catalog)
    catalog.batch_item("develop.lensUpdate", _recipe(profile=dict(head, profile=dict(head["profile"], key="Synthetic|other")), manual=(0, 0, 30),
                                                     crop=_crop(True, 0.02)))
    expect("an update that changed the profile (V173)", catalog.run()[0], ["V173-lens-batches"])

    catalog = _Catalog()
    adobe = dict(_PROFILE, profile=dict(_PROFILE["profile"], name="Canon (Canon RF 50mm F1.8 STM) - RAW.lcp"))
    catalog.lens_edit({"edit": "assign", "assignment": {key: adobe[key] for key in ("profile", "resolved", "selection", "shot")}, "source": None,
                       "step": "assign"}, _recipe(profile=adobe), "Lens Profile")
    expect("a profile named after an .lcp file (V174)", catalog.run()[0], ["V174-lens-no-adobe-file"])

    catalog = _Catalog()
    path = dict(_PROFILE, profile=dict(_PROFILE["profile"], key="/Library/Application Support/Adobe/CameraRaw/LensProfiles/x"))
    catalog.lens_edit({"edit": "assign", "assignment": {key: path[key] for key in ("profile", "resolved", "selection", "shot")}, "source": None,
                       "step": "assign"}, _recipe(profile=path), "Lens Profile")
    expect("a profile key that is a path (V174)", catalog.run()[0], ["V174-lens-no-adobe-file"])

    # S17c: Remove Chromatic Aberration (V171), Lens Defaults switching it on (V173), the estimate stored by the
    # next commit and never replaced (V175).
    estimate = {"c1B": -0.00029, "c1R": 0.00031, "c3B": -0.00021, "c3R": 0.00019, "status": "estimated"}
    pending = {"enabled": True, "resolved": None}

    def ca_history(catalog):
        catalog.batch_item("develop.lensDefaults", _recipe(ca=pending))
        catalog.lens_edit({"setExposure": {"ev": 0.5}}, _recipe(exposure=0.5, ca=dict(pending, resolved=estimate)), "Exposure",
                          kind="edit.exposure", stored=estimate)
        catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": False}, _recipe(exposure=0.5, ca={"enabled": False, "resolved": estimate}),
                          "Remove Chromatic Aberration")
        catalog.lens_edit({"edit": "setCAAuto", "estimate": estimate, "on": True}, _recipe(exposure=0.5, ca=dict(pending, resolved=estimate)),
                          "Remove Chromatic Aberration")

    catalog = _Catalog()
    ca_history(catalog)
    results, facts = catalog.run()
    expect("S17c valid caAuto history", results, [])
    if facts.get("s17cAutoCA") != {"revisionsWithCaAuto": 4, "estimatesStored": 1, "storedByStatus": {"estimated": 1}}:
        outcomes.append({"case": "S17c facts", "result": "FAIL", "facts": facts.get("s17cAutoCA")})

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": True}, _recipe(ca=dict(pending, resolved=estimate)),
                      "Remove Chromatic Aberration")
    expect("an estimate stored that the command does not name (V171, V175)", catalog.run()[0], ["V171-lens-commands", "V175-ca-auto"])

    catalog = _Catalog()
    ca_history(catalog)
    other = dict(estimate, c1R=0.0001)
    catalog.lens_edit({"setExposure": {"ev": 0.6}}, _recipe(exposure=0.6, ca=dict(pending, resolved=other)), "Exposure", kind="edit.exposure",
                      stored=other)
    expect("a stored estimate replaced (V175)", catalog.run()[0], ["V175-ca-auto"])

    catalog = _Catalog()
    ca_history(catalog)
    catalog.batch_item("develop.lensDefaults", _recipe(exposure=0.5, ca=pending))
    expect("Lens Defaults dropping a photo's own estimate (V173)", catalog.run()[0], ["V173-lens-batches"])

    catalog = _Catalog()
    catalog.head = catalog.revision(None, _recipe(ca=pending), parent=None)
    expect("an import baseline with caAuto (V175)", catalog.run()[0], ["V175-ca-auto"])

    # Batch B1-J (S18b): the camera part of the one import-defaults step, alone or with the lens part; never another lens batch.
    look = {"id": "test.synthetic.a", "sha256": "ab" * 32, "version": 1}
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(look=look))
    expect("an import-defaults item with the camera part alone (V173)", catalog.run()[0], [])
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(profile=_PROFILE, ca=pending, look=look))
    expect("an import-defaults item with both parts (V173)", catalog.run()[0], [])
    catalog = _Catalog()
    catalog.batch_item("develop.lensDefaults", _recipe(profile=_PROFILE, ca=pending, look=look))
    expect("Lens Defaults that selected a look (V173)", catalog.run()[0], ["V173-lens-batches"])

    # B2-A lease 9: a stored skipped or rejected result (S17c allows it; a mask or exposure commit stores it as the
    # photo's next commit) is judged like an estimate, never skipped: allowed when its command names exactly it,
    # flagged when the command names another result or none, and never replaced afterwards.
    for status in ("rejected:residual", "rejected:bounds", "skipped:lowEdges"):
        result = {"status": status}

        def pending_then(stored_result, named):
            catalog = _Catalog()
            catalog.batch_item("develop.lensDefaults", _recipe(ca=pending))
            catalog.lens_edit({"setExposure": {"ev": 0.5}}, _recipe(exposure=0.5, ca=dict(pending, resolved=stored_result)), "Exposure",
                              kind="edit.exposure", stored=named)
            return catalog

        catalog = pending_then(result, result)
        results, facts = catalog.run()
        expect(f"a stored {status} result that its command names (V175)", results, [])
        if facts.get("s17cAutoCA", {}).get("storedByStatus") != {status: 1}:
            outcomes.append({"case": f"V175 counts the stored {status} result", "facts": facts.get("s17cAutoCA"), "result": "FAIL"})
        expect(f"a stored {status} result whose command names an estimate (V175)", pending_then(result, estimate).run()[0], ["V175-ca-auto"])
        expect(f"an estimate stored whose command names {status} (V175)", pending_then(estimate, result).run()[0], ["V175-ca-auto"])
        expect(f"a stored {status} result no command names (V175)", pending_then(result, None).run()[0], ["V175-ca-auto"])
        catalog = pending_then(result, result)
        catalog.lens_edit({"setExposure": {"ev": 0.6}}, _recipe(exposure=0.6, ca=dict(pending, resolved=estimate)), "Exposure",
                          kind="edit.exposure", stored=estimate)
        expect(f"a stored {status} result replaced by an estimate (V175)", catalog.run()[0], ["V175-ca-auto"])
        catalog = _Catalog()
        catalog.lens_edit({"edit": "setCAAuto", "estimate": result, "on": True}, _recipe(ca=dict(pending, resolved=result)),
                          "Remove Chromatic Aberration")
        expect(f"Remove Chromatic Aberration storing the {status} result its patch names (V171, V175)", catalog.run()[0], [])
    catalog = _Catalog()
    catalog.batch_item("develop.lensDefaults", _recipe(ca=pending))
    catalog.lens_edit({"setExposure": {"ev": 0.5}}, _recipe(exposure=0.5, ca=dict(pending, resolved=dict(estimate, status="rejected:residual"))),
                      "Exposure", kind="edit.exposure", stored={"status": "rejected:residual"})
    expect("a rejected result stored with numbers (V175)", catalog.run()[0], ["V175-ca-auto"])

    # Batch B1-H (ADR-083 item 3): the import-defaults step, its Library undo, and the baseline rule.
    catalog = _Catalog()
    catalog.batch_item("develop.importDefaults", _recipe(profile=_PROFILE, ca=pending))
    results, facts = catalog.run()
    expect("an import-defaults step on the baseline: the profile on and Remove Chromatic Aberration pending", results, [])
    if facts.get("s17bLensBatchItemsByKind") != {"develop.importDefaults": 1}:
        outcomes.append({"case": "V173 counts the import-defaults item by kind", "found": facts.get("s17bLensBatchItemsByKind"), "result": "FAIL"})
    # Its Library undo is an undo-role batch of the same kind whose item goes back to the baseline: not a lens item.
    catalog.batch_item("develop.importDefaults", _recipe(graph=3), command_kind="batch.undo", role="undo", status="reverted")
    results, facts = catalog.run()
    expect("the Library undo of the import-defaults step is not read as a lens batch item (V173)", results, [])
    if facts.get("s17bLensBatchItems") != 1:
        outcomes.append({"case": "V173 does not count an undo-role item", "found": facts.get("s17bLensBatchItems"), "result": "FAIL"})

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": True}, _recipe(ca=pending), "Remove Chromatic Aberration")
    catalog.batch_item("develop.importDefaults", _recipe(profile=_PROFILE, ca=pending))
    expect("an import-defaults step made on a head that is not the import state (V173)", catalog.run()[0], ["V173-lens-batches"])
    # Correction 2026-10-12: a rating or a keyword before the step keeps the import state; a Library rotate does not.
    for kind, failing in (("metadata.set", []), ("descriptive.set", []), ("develop.rotateRight", ["V173-lens-batches"]),
                          ("decoder.upgrade", ["V173-lens-batches"])):
        catalog = _Catalog()
        command = uuid.uuid4().bytes
        catalog.db.execute("INSERT INTO commands VALUES (?, ?, ?)", (command, kind, b"{}"))
        catalog.head = catalog.revision(command, _recipe(graph=1), graph=1)
        catalog.batch_item("develop.importDefaults", _recipe(profile=_PROFILE, ca=pending))
        expect(f"an import-defaults step after a {kind} revision (V173)", catalog.run()[0], failing)
    # Decision 4: on top of the import's own preset step it is on the import state; on a Develop preset apply it is not.
    for intent, failing in ((b'{"importJob":"0E1D2C3B-4A59-4687-9786-A5B4C3D2E1F0","patch":{"applyPreset":{}}}', []),
                            (b'{"patch":{"applyPreset":{}}}', ["V173-lens-batches"])):
        catalog = _Catalog()
        command = uuid.uuid4().bytes
        catalog.db.execute("INSERT INTO commands VALUES (?, 'develop.applyPreset', ?)", (command, intent))
        catalog.head = catalog.revision(command, _recipe(exposure=0.5))
        catalog.batch_item("develop.importDefaults", _recipe(profile=_PROFILE, ca=pending, exposure=0.5))
        expect("an import-defaults step on a preset step " + ("of the import" if not failing else "the user applied") + " (V173)",
               catalog.run()[0], failing)

    # Batch B1-H (orchestrator rules 2026-10-11): at most once per photo, one import job per batch.
    def problems_of(results):
        return [problem.get("problem", "") for problem in results["V173-lens-batches"][1]]

    catalog = _Catalog()
    other, other_baseline = catalog.second_photo(job=catalog.job)
    batch = uuid.uuid4().bytes
    catalog.import_defaults_item(batch, 0, catalog.variant, catalog.baseline)
    catalog.import_defaults_item(batch, 1, other, other_baseline, status="skipped")
    # A second step of the same job (Retry Failed added a photo), for a photo the first did not reach.
    third, third_baseline = catalog.second_photo(job=catalog.job)
    catalog.import_defaults_item(uuid.uuid4().bytes, 0, third, third_baseline)
    results, facts = catalog.run()
    expect("an import-defaults step and a later one of the same job: one job, each photo once (V173)", results, [])
    if facts.get("s17bLensBatchItemsByKind") != {"develop.importDefaults": 2}:
        outcomes.append({"case": "V173 counts the applied items of both batches", "found": facts.get("s17bLensBatchItemsByKind"), "result": "FAIL"})

    # The same photo given its defaults by two batches, each on its baseline (a continuation that repeated a photo).
    catalog = _Catalog()
    catalog.import_defaults_item(uuid.uuid4().bytes, 0, catalog.variant, catalog.baseline)
    catalog.import_defaults_item(uuid.uuid4().bytes, 0, catalog.variant, catalog.baseline)
    results, _ = catalog.run()
    expect("a photo given its import defaults twice (V173)", results, ["V173-lens-batches"])
    if problems_of(results) != ["a photo got its import defaults more than once"]:
        outcomes.append({"case": "V173 names the repeated photo, and only that", "found": problems_of(results), "result": "FAIL"})

    # One batch over photos of two import jobs.
    catalog = _Catalog()
    other, other_baseline = catalog.second_photo()
    batch = uuid.uuid4().bytes
    catalog.import_defaults_item(batch, 0, catalog.variant, catalog.baseline)
    catalog.import_defaults_item(batch, 1, other, other_baseline)
    results, _ = catalog.run()
    expect("an import-defaults batch over two import jobs (V173)", results, ["V173-lens-batches"])
    if problems_of(results) != ["an import-defaults batch holds photos of more than one import job"]:
        outcomes.append({"case": "V173 names the two-job batch, and only that", "found": problems_of(results), "result": "FAIL"})

    # A photo no import job added (only a later job's attached companion names its asset) is not an import's photo.
    catalog = _Catalog()
    other, other_baseline = catalog.second_photo(detail="attachedSidecar")
    batch = uuid.uuid4().bytes
    catalog.import_defaults_item(batch, 0, catalog.variant, catalog.baseline)
    catalog.import_defaults_item(batch, 1, other, other_baseline, status="skipped")
    results, _ = catalog.run()
    expect("an import-defaults batch that reached a photo no import job added (V173)", results, ["V173-lens-batches"])
    if problems_of(results) != ["1 photo(s) of an import-defaults batch were added by no import job"]:
        outcomes.append({"case": "V173 names the photo without an import job, and only that", "found": problems_of(results), "result": "FAIL"})

    # Batch B1-H V173b: the durable fact against the batches (orchestrator rule 2026-10-11).
    def fact_problems(results):
        return [problem.get("problem", "") for problem in results["V173b-import-defaults-fact"][1]]

    def stepped(items, targets, state, undone=False):
        """A job of three photos whose batch (frozen over `targets`) holds `items` items, with its fact in `state`."""
        catalog = _Catalog().with_facts()
        photos = [(catalog.variant, catalog.baseline)] + [catalog.second_photo(job=catalog.job) for _ in range(2)]
        batch = uuid.uuid4().bytes
        for index in range(items):
            catalog.import_defaults_item(batch, index, *photos[index])
        if items:
            catalog.freeze(batch, targets)
        if undone:
            catalog.db.execute("INSERT INTO batches(batch_id, kind, role, source_batch) VALUES (?, 'develop.importDefaults', 'undo', ?)",
                               (uuid.uuid4().bytes, batch))
        if state:
            catalog.fact(state)
        return catalog.run()

    results, facts = stepped(3, 3, "finished")
    expect("a finished batch and a finished fact (V173b)", results, [])
    if facts.get("importDefaultsFacts") != {"finished": 1}:
        outcomes.append({"case": "V173b counts the facts by state", "found": facts.get("importDefaultsFacts"), "result": "FAIL"})
    expect("an unfinished batch plus the pending fact (V173b)", stepped(2, 3, "pending")[0], [])
    expect("the pending fact alone: killed before the first commit (V173b)", stepped(0, 3, "pending")[0], [])
    expect("a finished batch with the fact still pending: killed before it was settled (V173b)", stepped(3, 3, "pending")[0], [])
    expect("a job that added nothing the step may change (V173b)", stepped(0, 3, "notNeeded")[0], [])
    expect("an undone partial batch with a finished fact: not continued (V173b)", stepped(2, 3, "finished", undone=True)[0], [])
    results, _ = stepped(2, 3, "finished")
    expect("a finished fact over a batch that stopped part-way (V173b)", results, ["V173b-import-defaults-fact"])
    results, _ = stepped(0, 3, "finished")
    expect("a finished fact without any item (V173b)", results, ["V173b-import-defaults-fact"])
    results, _ = stepped(3, 3, "notNeeded")
    expect("a notNeeded fact although the photos have items (V173b)", results, ["V173b-import-defaults-fact"])
    results, _ = stepped(3, 3, None)
    expect("an import-defaults batch of a job without a fact: nothing recorded the request (V173b)", results, ["V173b-import-defaults-fact"])
    if fact_problems(results) != ["an import-defaults batch of an import job that has no fact"]:
        outcomes.append({"case": "V173b names the batch without a fact", "found": fact_problems(results), "result": "FAIL"})
    catalog = _Catalog().with_facts()
    catalog.fact("pending", job=uuid.uuid4().bytes)
    expect("a fact that names no import job (V173b)", catalog.run()[0], ["V173b-import-defaults-fact"])
    # S17d: a Defringe row and the fringe eyedropper are edit.lens commands (V171 applies the intent through
    # catalog_defringe_checks; their own checks V176 and V177 have their own self-test).
    fringe = lambda **changes: dict(history.DEFRINGE_DEFAULT, **changes)
    catalog = _Catalog()
    catalog.lens_edit({"edit": "setDefringe", "field": "purpleAmount", "value": 25}, _recipe(defringe=fringe(purpleAmount=20)), "Purple Amount")
    catalog.lens_edit({"edit": "setDefringe", "field": "purpleHueLo", "value": 90}, _recipe(defringe=fringe(purpleAmount=20, purpleHueLo=70)),
                      "Purple Hue")
    catalog.lens_edit({"amount": 5, "color": "green", "edit": "sampleDefringe", "hueHi": 56, "hueLo": 36},
                      _recipe(defringe=fringe(purpleAmount=20, purpleHueLo=70, greenAmount=5, greenHueLo=36, greenHueHi=56)), "Sample Green Fringe")
    catalog.lens_edit({"edit": "setDefringe", "field": "greenAmount", "value": 0},
                      _recipe(defringe=fringe(purpleAmount=20, purpleHueLo=70, greenHueLo=36, greenHueHi=56)), "Green Amount")
    expect("S17d valid Defringe commands (V171)", catalog.run()[0], [])

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setDefringe", "field": "purpleHueHi", "value": 60}, _recipe(defringe=fringe(purpleHueHi=60)), "Purple Hue Hi")
    expect("S17d a Defringe row with a wrong label (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setDefringe", "field": "greenHueLo", "value": 80}, _recipe(defringe=fringe(greenHueLo=80, greenHueHi=80)), "Green Hue")
    expect("S17d a low endpoint that moved the high one (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setEnabled", "on": True, "source": None},
                      _recipe(profile=dict(history.LENS_PROFILE_DEFAULT, enable=True), defringe=fringe(purpleAmount=3)), "Enable Profile Corrections")
    expect("S17d another lens edit that changed defringe (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setDefringe", "field": "purpleAmount", "value": 4}, _recipe(defringe=fringe(purpleAmount=4), exposure=0.5),
                      "Purple Amount")
    expect("S17d a Defringe row that also changed the exposure (V171)", catalog.run()[0], ["V171-lens-commands"])

    catalog = _Catalog()
    catalog.batch_item("develop.lensDefaults", _recipe(profile=_PROFILE, ca={"enabled": True, "resolved": None}, defringe=fringe(purpleAmount=3)))
    expect("S17d Lens Defaults that changed defringe (V173)", catalog.run()[0], ["V173-lens-batches"])

    # ADR-131 item 3 (ORACLE-V2-SPEC A and C): caAuto op version 2, process versions (V171, V173, V175, V175b). Synthetic
    # catalogs made here; the estimates are made-up numbers (no estimator runs).
    v2_estimate = {"c1B": -0.00029, "c1R": 0.00031, "c3B": -0.00021, "c3R": 0.00019, "status": "estimated",
                   "txB": -0.58, "txR": 0.06, "tyB": -0.33, "tyR": -0.04}
    v1_estimate = {"c1B": -0.00029, "c1R": 0.00031, "c3B": -0.00021, "c3R": 0.00019, "status": "estimated"}
    on_pending = {"enabled": True, "resolved": None}

    def v2(**keys):
        return _recipe(ca_version=2, **keys)

    def v2_history(catalog):
        """Lens Defaults creates v2 (pending); the next commit stores its v2 estimate; off keeps it; on again keeps it."""
        catalog.batch_item("develop.lensDefaults", v2(ca=on_pending))
        catalog.lens_edit({"setExposure": {"ev": 0.5}}, v2(exposure=0.5, ca=dict(on_pending, resolved=v2_estimate)), "Exposure",
                          kind="edit.exposure", stored=v2_estimate)
        catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": False}, v2(exposure=0.5, ca={"enabled": False, "resolved": v2_estimate}),
                          "Remove Chromatic Aberration")
        catalog.lens_edit({"edit": "setCAAuto", "estimate": v2_estimate, "on": True},
                          v2(exposure=0.5, ca=dict(on_pending, resolved=v2_estimate)), "Remove Chromatic Aberration")

    def v1_photo(catalog, estimate=None):
        """A photo whose caAuto was recorded by an earlier build: Lens Defaults made v1, pending; with `estimate`, the next
        commit (an exposure edit) stored that v1 estimate."""
        catalog.batch_item("develop.lensDefaults", _recipe(ca=on_pending))
        if estimate:
            catalog.lens_edit({"setExposure": {"ev": 0.25}}, _recipe(exposure=0.25, ca=dict(on_pending, resolved=estimate)), "Exposure",
                              kind="edit.exposure", stored=estimate)

    catalog = _Catalog()
    v2_history(catalog)
    results, facts = catalog.run()
    expect("ADR-131 valid v2 caAuto history (V171, V173, V175, V175b)", results, [])
    if facts.get("s17cAutoCAVersions", {}).get("created") != {"1": 0, "2": 1} or not facts["s17cAutoCAVersions"]["currentProcessInUse"]:
        outcomes.append({"case": "V175b counts the v2 creation", "facts": facts.get("s17cAutoCAVersions"), "result": "FAIL"})

    catalog = _Catalog()
    catalog.batch_item("develop.lensDefaults", v2(ca=on_pending))
    catalog.lens_edit({"setExposure": {"ev": 0.5}}, v2(exposure=0.5, ca=dict(on_pending, resolved=dict(v1_estimate, txB=0, txR=0, tyB=0, tyR=0))),
                      "Exposure", kind="edit.exposure", stored=v1_estimate)
    expect("ADR-131 a v2 pending operation filled by a v1 estimate (V175)", catalog.run()[0], ["V175-ca-auto"])

    catalog = _Catalog()
    catalog.lens_edit({"edit": "setCAAuto", "estimate": v1_estimate, "on": True}, v2(ca=dict(on_pending, resolved=dict(
        v1_estimate, txB=0, txR=0, tyB=0, tyR=0))), "Remove Chromatic Aberration")
    expect("ADR-131 Remove CA on storing a v1 estimate on a new v2 operation (V171, V175)", catalog.run()[0],
           ["V171-lens-commands", "V175-ca-auto"])

    catalog = _Catalog()
    v1_photo(catalog)
    catalog.lens_edit({"setExposure": {"ev": 0.5}}, _recipe(exposure=0.5, ca=dict(on_pending, resolved=v1_estimate)), "Exposure",
                      kind="edit.exposure", stored=v1_estimate)
    catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": False}, _recipe(exposure=0.5, ca={"enabled": False, "resolved": v1_estimate}),
                      "Remove Chromatic Aberration")
    expect("ADR-131 a recorded v1 operation filled by a v1 estimate and switched off keeps version 1", catalog.run()[0], [])

    catalog = _Catalog()
    v1_photo(catalog)
    catalog.lens_edit({"setExposure": {"ev": 0.5}}, _recipe(exposure=0.5, ca=dict(on_pending, resolved=v2_estimate)), "Exposure",
                      kind="edit.exposure", stored=v2_estimate)
    expect("ADR-131 a v1 pending operation storing a v2 estimate (malformed v1 result, V175)", catalog.run()[0], ["V175-ca-auto"])

    catalog = _Catalog()
    v1_photo(catalog)
    catalog.lens_edit({"setExposure": {"ev": 0.5}}, v2(exposure=0.5, ca=dict(on_pending, resolved=v2_estimate)), "Exposure",
                      kind="edit.exposure", stored=v2_estimate)
    expect("ADR-131 a v1 pending operation filled as version 2 by an edit (V175b)", catalog.run()[0], ["V175b-ca-auto-versions"])

    catalog = _Catalog()
    v1_photo(catalog, v1_estimate)
    catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": False}, v2(ca={"enabled": False, "resolved": dict(
        v1_estimate, txB=0, txR=0, tyB=0, tyR=0)}), "Remove Chromatic Aberration")
    expect("ADR-131 switching a v1 operation off re-recorded as version 2 (V171, V175b)", catalog.run()[0],
           ["V171-lens-commands", "V175b-ca-auto-versions"])

    catalog = _Catalog()
    v1_photo(catalog)
    catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": False}, _recipe(exposure=None), "Remove Chromatic Aberration")
    catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": True}, v2(ca=on_pending), "Remove Chromatic Aberration")
    expect("ADR-131 switching a pending v1 operation off removes it; on again creates version 2", catalog.run()[0], [])

    catalog = _Catalog()
    v1_photo(catalog)
    catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": False}, _recipe(ca={"enabled": False, "resolved": None}),
                      "Remove Chromatic Aberration")
    expect("ADR-131 switching a pending v1 operation off keeps an off pending operation (malformed, V171, V175)", catalog.run()[0],
           ["V171-lens-commands", "V175-ca-auto"])

    # The current process in use (a v2 operation exists): a later v1 creation is an error; an earlier one (an older build) is not.
    for name, legacy_first, failing in (("after", False, ["V175b-ca-auto-versions"]), ("before", True, [])):
        catalog = _Catalog()
        other, other_baseline = catalog.second_photo(job=catalog.job)
        if legacy_first:
            v1_photo(catalog)
        command = uuid.uuid4().bytes
        catalog.db.execute("INSERT INTO commands VALUES (?, 'edit.lens', ?)", (command, json.dumps(
            {"patch": {"lens": {"edit": "setCAAuto", "estimate": None, "on": True}}}).encode()))
        created = uuid.uuid4().bytes
        catalog.db.execute("INSERT INTO revisions VALUES (?, ?, ?, ?, ?, 3)", (created, other, other_baseline, command, v2(ca=on_pending)))
        catalog.db.execute("INSERT INTO history_events VALUES (?, ?, 'edit', 'Remove Chromatic Aberration')", (other, command))
        if not legacy_first:
            v1_photo(catalog)
        expect(f"ADR-131 a new v1 operation {name} the first v2 operation (V175b)", catalog.run()[0], failing)

    for name, ca, failing in (("v2 on and pending", on_pending, []), ("v2 with an estimate", dict(on_pending, resolved=v2_estimate),
                                                                      ["V175-ca-auto"])):
        catalog = _Catalog()
        catalog.lightroom_baseline(None, [], ["AutoLateralCA"], ca=ca)
        catalog.db.execute("UPDATE revisions SET recipe = ? WHERE parent_revision IS NULL AND command_id IS NOT NULL",
                           (v2(ca=ca),))
        expect(f"ADR-131 a Lightroom-import baseline's caAuto, {name} (V175)", catalog.run()[0], failing)

    # Update to Current Process (C4): one develop.updateProcess item per photo; the batch names its provider token.
    def process_update(catalog, recipe, provider=history.CURRENT_PROCESS_TOKEN):
        columns = {row[1] for row in catalog.db.execute("PRAGMA table_info(batches)")}
        if "value" not in columns:
            catalog.db.execute("ALTER TABLE batches ADD COLUMN value BLOB")
        catalog.batch_item("develop.updateProcess", recipe)
        value = json.dumps({"items": ["process"], "source": {"kind": "process", "provider": provider}}, sort_keys=True).encode()
        catalog.db.execute("UPDATE batches SET value = ? WHERE kind = 'develop.updateProcess' AND value IS NULL", (value,))

    cases = (
        ("v1 on with its estimate becomes v2 pending, then a v2 estimate fills it", v1_estimate, v2(ca=on_pending), True, None, []),
        ("v1 on pending becomes v2 pending", None, v2(ca=on_pending), False, None, []),
        ("v1 off with its estimate becomes no operation", "off", _recipe(exposure=0.25), False, None, []),
        ("v1 on keeps its v1 estimate", v1_estimate, _recipe(ca=dict(on_pending, resolved=v1_estimate)), False, None,
         ["V175b-ca-auto-versions"]),
        # (V175 too: a result appeared that no command names, and an estimate was replaced.)
        ("v1 on becomes v2 off with a result", None, v2(ca={"enabled": False, "resolved": {"status": "skipped:lowEdges"}}), False, None,
         ["V175-ca-auto", "V175b-ca-auto-versions"]),
        ("v1 off with its estimate kept as version 2", "off", v2(exposure=0.25, ca={"enabled": False, "resolved": v2_estimate}), False,
         None, ["V175-ca-auto", "V175b-ca-auto-versions"]),
        ("v1 moved under the old provider token", None, v2(ca=on_pending), False, "process/embeddedLens2/grain4",
         ["V175b-ca-auto-versions"]),
    )
    for name, start, after, fill, provider, failing in cases:
        catalog = _Catalog()
        if start == "off":
            v1_photo(catalog, v1_estimate)
            catalog.lens_edit({"edit": "setCAAuto", "estimate": None, "on": False},
                              _recipe(exposure=0.25, ca={"enabled": False, "resolved": v1_estimate}), "Remove Chromatic Aberration")
        else:
            v1_photo(catalog, start)
        process_update(catalog, after, provider or history.CURRENT_PROCESS_TOKEN)
        if fill:
            catalog.lens_edit({"setExposure": {"ev": 0.5}}, v2(exposure=0.5, ca=dict(on_pending, resolved=v2_estimate)), "Exposure",
                              kind="edit.exposure", stored=v2_estimate)
        results, facts = catalog.run()
        expect(f"ADR-131 Update to Current Process: {name} (V175b)", results, failing)
    catalog = _Catalog()
    v2_history(catalog)
    process_update(catalog, v2(exposure=0.5, ca=on_pending))
    expect("ADR-131 Update to Current Process re-estimating a v2 operation (V175b)", catalog.run()[0], ["V175b-ca-auto-versions"])
    catalog = _Catalog()
    v1_photo(catalog)
    process_update(catalog, v2(ca=on_pending))
    catalog.lens_edit({"setExposure": {"ev": 0.5}}, v2(exposure=0.5, ca=dict(on_pending, resolved=dict(v1_estimate, txB=0, txR=0, tyB=0, tyR=0))),
                      "Exposure", kind="edit.exposure", stored=v1_estimate)
    expect("ADR-131 a process-updated operation filled by a v1 estimate (V175)", catalog.run()[0], ["V175-ca-auto"])

    # A snapshot puts back a recorded v1 operation after the update: restored, not crossed.
    catalog = _Catalog()
    v1_photo(catalog, v1_estimate)
    process_update(catalog, v2(ca=on_pending))
    command = uuid.uuid4().bytes
    catalog.db.execute("INSERT INTO commands VALUES (?, 'snapshot.apply', ?)", (command, b"{}"))
    catalog.head = catalog.revision(command, _recipe(ca=dict(on_pending, resolved=v1_estimate)))
    results, facts = catalog.run()
    expect("ADR-131 a snapshot restoring a recorded v1 operation (V175b)", results, [])
    if facts.get("s17cAutoCAVersions", {}).get("restored") != 1:
        outcomes.append({"case": "V175b counts the restored operation", "facts": facts.get("s17cAutoCAVersions"), "result": "FAIL"})
    catalog = _Catalog()
    v1_photo(catalog, v1_estimate)
    process_update(catalog, v2(ca=on_pending))
    catalog.batch_item("develop.lensUpdate", _recipe(ca=on_pending))
    expect("ADR-131 a lens batch moving v2 back to version 1 (V173, V175b)", catalog.run()[0], ["V173-lens-batches", "V175b-ca-auto-versions"])

    # The verifier's parser against the committed S17c seeds and goldens.
    import os as _os
    s17c_root = _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "..", "Fixtures", "recipes")
    with open(_os.path.join(s17c_root, "s17c-seed-expect.json"), encoding="utf-8") as handle:
        s17c_seeds = json.load(handle)
    s17c_disagreements = []
    for name, seed in sorted(s17c_seeds["seeds"].items()):
        try:
            history.parse_recipe(seed["bytes"].encode(), s17c_seeds["asset"])
            observed = "ok"
        except history.RecipeError:
            observed = "rejected"
        if (observed == "ok") != (seed["parser"] == "ok"):
            s17c_disagreements.append(name)
    outcomes.append({"case": f"{len(s17c_seeds['seeds'])} S17c seeds under the verifier's parser", "disagreements": s17c_disagreements,
                     "result": "PASS" if not s17c_disagreements else "FAIL"})
    with open(_os.path.join(s17c_root, "s17c-golden.json"), encoding="utf-8") as handle:
        s17c_golden = json.load(handle)
    s17c_wrong = []
    for recipe in s17c_golden["recipes"]:
        parsed = history.parse_recipe(recipe["bytes"].encode(), s17c_golden["asset"])["caAuto"]
        want = recipe["caAuto"]
        # ADR-131 item 3: the op version, and every number the golden states (v2: the four translations too; absent = 0).
        want_resolved = None if want["resolved"] is None else \
            {key: (want["resolved"].get(key, 0) if key != "status" else want["resolved"]["status"])
             for key in ("status",) + history.CA_AUTO_COEFFICIENT_KEYS + history.CA_AUTO_TRANSLATION_KEYS}
        if parsed != {"enabled": want["enabled"], "version": want.get("version", 1), "resolved": want_resolved}:
            s17c_wrong.append(recipe["name"])
    outcomes.append({"case": f"{len(s17c_golden['recipes'])} S17c goldens", "wrong": s17c_wrong, "result": "PASS" if not s17c_wrong else "FAIL"})

    # The verifier's parser against the committed S17b seeds and goldens.
    import os
    here = os.path.dirname(os.path.abspath(__file__))
    recipes = os.path.join(here, "..", "Fixtures", "recipes")
    with open(os.path.join(recipes, "s17b-seed-expect.json"), encoding="utf-8") as handle:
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
    outcomes.append({"case": f"{len(seeds['seeds'])} S17b seeds under the verifier's parser", "disagreements": disagreements,
                     "result": "PASS" if not disagreements else "FAIL"})
    with open(os.path.join(recipes, "s17b-golden.json"), encoding="utf-8") as handle:
        golden = json.load(handle)
    wrong = [recipe["name"] for recipe in golden["recipes"]
             if history.parse_recipe(recipe["bytes"].encode(), golden["asset"])["lensProfile"] != recipe["lensProfile"]]
    outcomes.append({"case": f"{len(golden['recipes'])} S17b goldens", "wrong": wrong, "result": "PASS" if not wrong else "FAIL"})

    result = "PASS" if all(outcome["result"] == "PASS" for outcome in outcomes) else "FAIL"
    print(json.dumps({"tool": "Tests/IndependentVerifier/catalog_lens_checks.py --self-test", "cases": outcomes, "result": result},
                     indent=1, sort_keys=True))
    return 0 if result == "PASS" else 1


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    print(__doc__)
    sys.exit(2)
