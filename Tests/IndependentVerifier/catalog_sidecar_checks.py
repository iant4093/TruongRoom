"""S22b checks of the independent catalog verifier (V-SC1…V-SC6, the catalog part; provisional numbers,
renumbered by the orchestrator at integration). Standard library only.

Imported by verify_catalog.py for packages at schema 12 or later (S22b, migration v12). Written from the S22
brief section 9, ADR-049.3/054.1/073 and document 30, not from the Swift code: everything is derived from the
catalog bytes, read-only; nothing trusts an app status. The checks that need the files on disk (the sidecars
unchanged, the CSV equal to these rows, the pairing walk of the source folder) are in verify_sidecars.py.

- V-SC1 rows: every `sidecar_reads` row has its domains (outcome, reason, typed error, counts, label slot),
  belongs to an imported RAW item whose asset is its variant's asset, was written by that item's
  `import.registerAsset` command, names a file name (never a path), a companion item (when set) of the same job
  that is an XMP with that file name, and a `detail` report whose bounded lists agree with the counts.
- V-SC2 baseline: the variant's parentless revision is labeled "Imported settings from sidecar" exactly when the
  outcome applies develop settings (fully, fullyWithSubstitutions, partial), else "Import"; its decoder pin is
  V-SC11's; one that applies nothing is neutral. Oracle: Exposure2012 read with Python's own XML parser from
  the retained bytes (or 0 when it is not in the applied list) equals the recipe's exposure, rounded half away
  from zero to 0.01 EV in binary64 as the operator quantizes; every other operation is at its default (the base field map converts Exposure only;
  a later map widens this oracle with it).
- V-SC3 metadata: the baseline's flag, rating and label follow the row: rating −1 → Rejected with 0 stars,
  0…5 → stars, the matched label slot → label; a file that is not the photo's own (a preset, rendered output,
  another file's sidecar, another application's, ambiguous, unreadable) sets nothing.
- V-SC4 retained: the retained sidecar rows (`retained_sidecars` at schema 12; the `role = 'sidecar'` rows of
  `retained_interchange` from schema 13, batch B1-I) inflate (zlib) to exactly `decoded_length` bytes whose SHA-256 is the
  row's and the read's; they exist exactly for the photo's own sidecars that were read.
- V-SC5 intent: the registration's intent records `sidecarHash` exactly when the sidecar's bytes were read.
- V-SC6 lens (ADR-073): `lens_settings` is 1 exactly when the retained sidecar states a lens-correction field
  (FT-165…FT-191), recomputed here from the bytes.
- V-SC11 decoder pin (ADR-144 F1, D4-2; V-SC7…V-SC10 are verify_sidecars.py's): a sidecar baseline that holds settings
  (its recipe has an operation) is an edit revision. A registration whose intent names `baselinePin` wrote it pinned to
  exactly that provider and decoder, on a camera RAW, and its command result records `osRawIdentity` (the provenance an
  edit records). One whose intent says `baselinePinUnresolved: true` wrote it unpinned (the decoder could not be
  resolved at import; the first edit pins) and applied no Luminance (which needs a known decoder). A baseline with
  no operation or a rendered one names neither and is unpinned. An intent with neither on an applied camera-RAW
  baseline that holds settings was written before F1 (legacy): it is judged by the rule it was written under (ADR-075
  item 3 and decision 10: pinned only when it applied Luminance) and counted in `sidecarBaselinesLegacy`; how
  such rows are treated later is the F1 legacy proposal, not this check.
"""

import hashlib
import json
import math
import uuid
import xml.etree.ElementTree as ET
import zlib

OUTCOMES = {"fully", "fullyWithSubstitutions", "partial", "notApplied", "metadataOnly", "unreadable"}
APPLYING = {"fully", "fullyWithSubstitutions", "partial"}
REASONS = {"presetFile", "alreadyApplied", "namesAnotherFile", "processVersionUnsupported", "invalidSettings",
           "otherApplicationSidecar", "ambiguousPair", "ambiguousSidecar", "notAvailable"}
KEEPS_METADATA = {"processVersionUnsupported", "invalidSettings", "notAvailable"}
ERRORS = {"parse.malformed", "parse.limitExceeded", "parse.unsupported", "parse.integrity",
          "file.tooLarge", "file.notRegularFile", "file.unreadable", "file.changedDuringRead"}
SLOTS = {"red", "yellow", "green", "blue", "purple"}
LIST_LIMIT = 64
CRS = "http://ns.adobe.com/camera-raw-settings/1.0/"
RDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
# Field-table rows FT-165…FT-191 (lens profile, manual lens corrections, lateral CA, match keys, defringe).
LENS_FIELDS = {
    "LensProfileEnable", "LensProfileSetup", "LensProfileName", "LensProfileFilename", "LensProfileDigest", "LensProfileIsEmbedded",
    "LensProfileDistortionScale", "LensProfileVignettingScale", "LensProfileChromaticAberrationScale", "LensManualDistortionAmount",
    "VignetteAmount", "VignetteMidpoint", "AutoLateralCA", "LensProfileMatchKeyExifMake", "LensProfileMatchKeyExifModel",
    "LensProfileMatchKeyCameraModelName", "LensProfileMatchKeyLensInfo", "LensProfileMatchKeyLensID", "LensProfileMatchKeyLensName",
    "LensProfileMatchKeyIsRaw", "LensProfileMatchKeySensorFormatFactor", "DefringePurpleAmount", "DefringePurpleHueLo",
    "DefringePurpleHueHi", "DefringeGreenAmount", "DefringeGreenHueLo", "DefringeGreenHueHi",
}
# Schema 12 keeps a sidecar's bytes in `retained_sidecars`; from schema 13 (batch B1-I, ADR-075 item 1) they are the
# `source = 'xmpSidecar'`, `role = 'sidecar'` rows of the one retained-interchange table, which migration v13 moves
# them to (and drops the v12 table). `id_columns(schema)` / `hash_columns(schema)` name the right one.
ID_COLUMNS = {"sidecar_reads": ["job_id", "variant_id", "command_id"], "retained_sidecars": ["variant_id", "command_id"]}
HASH_COLUMNS = {"sidecar_reads": ["sidecar_sha256"], "retained_sidecars": ["sidecar_sha256"]}
RETAINED_INTERCHANGE = "retained_interchange"
INTERCHANGE_ID_COLUMNS = {"sidecar_reads": ["job_id", "variant_id", "command_id"], RETAINED_INTERCHANGE: ["owner_id", "command_id"]}
INTERCHANGE_HASH_COLUMNS = {"sidecar_reads": ["sidecar_sha256"], RETAINED_INTERCHANGE: ["decoded_sha256"]}
RETAINED_SOURCES = {"xmpSidecar": {"sidecar"}, "lightroomCatalog": {"developSettings", "metadataPacket", "snapshotSettings", "historyStepSettings"}}


def id_columns(schema_version):
    return INTERCHANGE_ID_COLUMNS if schema_version >= 13 else ID_COLUMNS


def hash_columns(schema_version):
    return INTERCHANGE_HASH_COLUMNS if schema_version >= 13 else HASH_COLUMNS


def table_names(connection):
    return {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type='table'")}


def retained_table(connection):
    """The table that holds retained sidecar bytes in this catalog (None: neither exists)."""
    names = table_names(connection)
    if RETAINED_INTERCHANGE in names:
        return RETAINED_INTERCHANGE
    return "retained_sidecars" if "retained_sidecars" in names else None


def retained_sidecar_rows(connection):
    """[(variant_id, sha256, decoded_length, compressed, command_id)] of the retained sidecars, from whichever table has them."""
    table = retained_table(connection)
    if table == RETAINED_INTERCHANGE:
        # CAST: a TEXT value where the BLOB belongs is read as its bytes (V-RI1 reports the type), never a crash.
        return connection.execute("SELECT owner_id, decoded_sha256, decoded_length, CAST(compressed AS BLOB), command_id FROM retained_interchange "
                                  "WHERE role = 'sidecar'").fetchall()
    if table is None:
        return []
    return connection.execute("SELECT variant_id, sidecar_sha256, decoded_length, compressed, command_id FROM retained_sidecars").fetchall()


def hexid(value):
    return str(uuid.UUID(bytes=bytes(value))) if value is not None and len(bytes(value)) == 16 else repr(value)


def as_text(value):
    """A BLOB or TEXT column as text (a TEXT where a BLOB belongs is reported by the JSON checks, never a crash)."""
    return value if isinstance(value, str) else bytes(value).decode("utf-8")


def has_tables(connection):
    return "sidecar_reads" in table_names(connection) and retained_table(connection) is not None


def applied_sidecar_variants(connection):
    """Variants whose import baseline holds a sidecar's develop settings (V33 leaves their values to V-SC2)."""
    if not has_tables(connection):
        return set()
    return {bytes(v) for (v,) in connection.execute(
        "SELECT variant_id FROM sidecar_reads WHERE outcome IN ('fully','fullyWithSubstitutions','partial')")}


def marked_sidecar_variants(connection):
    """Variants whose import baseline may carry a sidecar's flag, rating or label (V46 leaves them to V-SC3)."""
    if not has_tables(connection):
        return set()
    return {bytes(v) for (v,) in connection.execute("SELECT variant_id FROM sidecar_reads WHERE rating IS NOT NULL OR label_slot IS NOT NULL")}


def inflate(data, length):
    decoder = zlib.decompressobj()
    out = decoder.decompress(bytes(data), length + 1)
    if len(out) != length or not decoder.eof or decoder.unused_data or decoder.unconsumed_tail:
        raise ValueError("does not inflate to its declared length")
    return out


def crs_fields(xml_bytes):
    """Top-level Camera Raw properties of the packet's rdf:Description elements: name -> text (attribute or
    simple element form). Python's own parser, independent of the app's."""
    root = ET.fromstring(xml_bytes)
    fields = {}
    for description in root.iter(f"{{{RDF}}}Description"):
        parent_is_rdf = any(child is description for rdf in root.iter(f"{{{RDF}}}RDF") for child in rdf)
        if not parent_is_rdf:
            continue
        for name, value in description.attrib.items():
            if name.startswith(f"{{{CRS}}}"):
                fields[name[len(CRS) + 2:]] = value
        for child in description:
            if child.tag.startswith(f"{{{CRS}}}"):
                fields[child.tag[len(CRS) + 2:]] = (child.text or "") if len(child) == 0 else None
    return fields


def hundredths(text):
    """The binary64 product with 100, rounded half away from zero (the operator's quantization, document 29)."""
    product = float(text.lstrip("+")) * 100
    magnitude = math.floor(abs(product) + 0.5)
    return int(-magnitude if product < 0 else magnitude)


# Batch B1-H decision 2 (pre-existing spec; aligned after the S22b result, orchestrator-approved): a sidecar's lens
# switch and amounts are kept in its import baseline as a `lensProfile` with no profile and nothing resolved (the
# photo's own profile is assigned later, by the import-defaults step). The oracle's lens paths, from the public field
# table (FT-165 enable, FT-171…173 the amounts); LensProfileSetup sets nothing.
LENS_SCALE_KEYS = ("distortion", "tca", "vignetting")


def sidecar_lens_profile(settings):
    """The `lensProfile` (parse_lens_profile form) an import baseline holds for the oracle's classified sidecar
    `settings`: the documented default with the sidecar's switch and amounts; None when that is the default (no
    operation is stored)."""
    from catalog_history_checks import LENS_PROFILE_DEFAULT
    values = json.loads(json.dumps(LENS_PROFILE_DEFAULT))
    if "lensProfile.enable" in settings:
        values["enable"] = bool(settings["lensProfile.enable"])
    for key in LENS_SCALE_KEYS:
        if "lensProfile.scales." + key in settings:
            values["scales"][key] = settings["lensProfile.scales." + key]
    return None if values == LENS_PROFILE_DEFAULT else values


def sidecar_lens_values(sidecar_bytes):
    """{"enable", "scales"} a sidecar's bytes state (unstated: the defaults), through the independent preset oracle;
    None when the oracle cannot read the sidecar."""
    import preset_field_oracle as oracle
    try:
        settings = oracle.classify(oracle.read_preset(sidecar_bytes), destination={"rendered": False, "decoder": None})["settings"]
    except Exception:  # noqa: BLE001 - a sidecar the oracle cannot read states nothing it can judge
        return None
    values = sidecar_lens_profile(settings)
    if values is None:
        from catalog_history_checks import LENS_PROFILE_DEFAULT
        values = LENS_PROFILE_DEFAULT
    return {"enable": values["enable"], "scales": dict(values["scales"])}


# The same alignment for the Manual tab and Remove Chromatic Aberration (orchestrator-approved, disclosed after the
# S22b result): a sidecar's FT-174 LensManualDistortionAmount, FT-175 VignetteAmount and FT-176 VignetteMidpoint are
# kept as `lensManual` (stored whenever a field is not its default 0, 0, 50) and FT-177 AutoLateralCA as `caAuto` (the
# switch only: on with no estimate, which the photo's next commit stores; off is no operation). The oracle's paths are
# the public field table's native columns.
LENS_MANUAL_PATHS = (("distortion", "lensManual.distortion"), ("amount", "lensManual.vignetting.amount"),
                     ("midpoint", "lensManual.vignetting.midpoint"))
LENS_MANUAL_IDENTITY = {"distortion": 0, "amount": 0, "midpoint": 50}
LENS_MANUAL_FIELDS = ("LensManualDistortionAmount", "VignetteAmount", "VignetteMidpoint")
CA_AUTO_FIELDS = ("AutoLateralCA",)


def sidecar_lens_manual(settings):
    """The `lensManual` (parse_lens_manual form: distortion, amount, midpoint) an import baseline holds for the oracle's
    classified sidecar `settings`; None when every field is at its default (no operation is stored)."""
    values = dict(LENS_MANUAL_IDENTITY)
    for key, path in LENS_MANUAL_PATHS:
        if path in settings:
            values[key] = settings[path]
    return None if values == LENS_MANUAL_IDENTITY else values


def sidecar_ca_auto(settings):
    """The `caAuto` (parse_ca_auto form) an import baseline holds for the oracle's classified sidecar `settings`: on and
    pending (nothing resolved) when the sidecar switches it on; None when it is off or not stated (no operation)."""
    return {"enabled": True, "resolved": None} if settings.get("caAuto.enabled") == 1 else None


def sidecar_stated_lens(sidecar_bytes):
    """{"lensProfile": {"enable", "scales"}, "lensManual": ... | None, "caAuto": ... | None} a sidecar's bytes state,
    through the independent preset oracle; None when the oracle cannot read the sidecar."""
    import preset_field_oracle as oracle
    try:
        settings = oracle.classify(oracle.read_preset(sidecar_bytes), destination={"rendered": False, "decoder": None})["settings"]
    except Exception:  # noqa: BLE001 - a sidecar the oracle cannot read states nothing it can judge
        return None
    from catalog_history_checks import LENS_PROFILE_DEFAULT
    profile = sidecar_lens_profile(settings) or LENS_PROFILE_DEFAULT
    return {"lensProfile": {"enable": profile["enable"], "scales": dict(profile["scales"])}, "lensManual": sidecar_lens_manual(settings),
            "caAuto": sidecar_ca_auto(settings)}


def bounded_matches(entries, count):
    if count <= LIST_LIMIT:
        return len(entries) == count
    return len(entries) == LIST_LIMIT and entries[-1] == f"+{count - LIST_LIMIT + 1} more"


def verify_retained_interchange(connection, report, facts):
    """V-RI1 (schema 13 and later; batch B1-I, ADR-075 item 1): the one retained-interchange table.

    v12's `retained_sidecars` is gone (its rows were moved); every row has a known (source, role) pair, position 0
    unless it is a history step's settings, a zlib stream that inflates to exactly `decoded_length` bytes with SHA-256
    `decoded_sha256` (bounded: never more than the declared length is produced), an owner that exists (a snapshot for
    `snapshotSettings`, else a variant) and a recorded command; the table is append-only (its update, delete and owner
    triggers exist). What each source's rows mean is checked by V-SC4 (sidecars), V-L11 (Lightroom settings, metadata,
    snapshots) and V-L15 (kept history settings)."""
    names = table_names(connection)
    problems = []
    if RETAINED_INTERCHANGE not in names:
        report.check("V-RI1-retained-interchange", "the one retained-interchange table exists (schema 13)", False, RETAINED_INTERCHANGE, "missing")
        return
    if "retained_sidecars" in names:
        problems.append({"problem": "v12's retained_sidecars still exists beside retained_interchange"})
    triggers = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = ?",
                                                       (RETAINED_INTERCHANGE,))}
    missing = sorted({"retained_interchange_owner", "retained_interchange_immutable", "retained_interchange_permanent"} - triggers)
    if missing:
        problems.append({"problem": f"missing triggers {missing}"})
    variants = {bytes(v) for (v,) in connection.execute("SELECT variant_id FROM variants")}
    snapshots = {bytes(s) for (s,) in connection.execute("SELECT snapshot_id FROM snapshots")}
    commands = {bytes(c) for (c,) in connection.execute("SELECT command_id FROM commands")}
    counts = {}
    for owner, role, position, source, compressed, stored_as, digest, length, command in connection.execute(
            "SELECT owner_id, role, position, source, CAST(compressed AS BLOB), typeof(compressed), decoded_sha256, decoded_length, command_id "
            "FROM retained_interchange"):
        where = {"owner": hexid(owner), "role": role, "position": position}
        if stored_as != "blob":
            problems.append(dict(where, problem=f"compressed is stored as {stored_as}, not a BLOB"))
            continue
        counts[f"{source}/{role}"] = counts.get(f"{source}/{role}", 0) + 1
        if role not in RETAINED_SOURCES.get(source, ()):
            problems.append(dict(where, problem=f"source {source!r} with role {role!r}"))
        if position != 0 and role != "historyStepSettings":
            problems.append(dict(where, problem="a position on a row that is not a history step's"))
        if bytes(owner) not in (snapshots if role == "snapshotSettings" else variants):
            problems.append(dict(where, problem="the owner does not exist"))
        if bytes(command) not in commands:
            problems.append(dict(where, problem="the command does not exist"))
        if not isinstance(length, int) or not 1 <= length <= (8 << 20) or not 8 <= len(bytes(compressed)) <= (16 << 20):
            problems.append(dict(where, problem="length out of bounds"))
            continue
        try:
            inflater = zlib.decompressobj()
            decoded = inflater.decompress(bytes(compressed), length + 1)
            if len(decoded) != length or not inflater.eof or inflater.unused_data:
                raise ValueError("length")
        except (ValueError, zlib.error) as error:
            problems.append(dict(where, problem=f"does not inflate to its declared length: {error}"))
            continue
        if hashlib.sha256(decoded).digest() != bytes(digest):
            problems.append(dict(where, problem="SHA-256 differs"))
    facts["retainedInterchangeRows"] = counts
    report.check("V-RI1-retained-interchange", "the one retained-interchange table: known source and role, bounded zlib streams that inflate to "
                 "their recorded length and SHA-256, existing owners and commands, append-only; v12's retained_sidecars is gone",
                 not problems, [], problems[:20])


def judge_sidecar_fields(sidecar_bytes, content, applied_names, variant, owner, parse_recipe):
    """Batch B1-H V-SC2b: (differences, unjudged names). The sidecar's fields are classified and converted by the
    independent preset oracle (public field table); the expected baseline is the neutral recipe with those settings.
    A field the app applied that the oracle does not convert (or a crop it cannot replay) is unjudged."""
    import preset_field_oracle as oracle
    import catalog_history_checks as history
    from catalog_history_checks import FIXED_GRAIN_SEED, derived_grain_seed
    try:
        classified = oracle.classify(oracle.read_preset(sidecar_bytes), destination={"rendered": False, "decoder": content.get("decoder")})
        neutral_bytes = json.dumps({"acceptedArtifacts": [], "graphVersion": 1, "maskRoots": [], "operations": [], "profileDependencies": [],
                                    "providerConfig": {"decoderSelection": "providerDefault", "kind": "cameraRaw"}, "schemaVersion": 1,
                                    "sourceAssetID": owner}, sort_keys=True, separators=(",", ":")).encode()
        # The new grain operation's version and seed (ADR-103: v4 with the fixed seed; ADR-144 with ProcessBump2 on: v5, the
        # same fixed seed; before ADR-103 v1 with the photo's derived seed).
        grain_version = (content.get("grain") or {}).get("version") or history.GRAIN_CURRENT_VERSION
        grain_seed = FIXED_GRAIN_SEED if grain_version in history.GRAIN_FIXED_SEED_VERSIONS else derived_grain_seed(bytes(variant))
        expected, unreplayed = oracle.apply_settings(parse_recipe(neutral_bytes, owner), classified["settings"], grain_seed,
                                                     grain_version=grain_version)
    except Exception:  # noqa: BLE001 - a sidecar the oracle cannot read is not judged
        return {}, set(applied_names)
    unjudged = {name for name in applied_names if classified["fields"].get(name) not in ("supported", "substituted")}
    if unreplayed:
        unjudged |= {name for name in applied_names if name.startswith("Crop") or name == "HasCrop"}
    manual = sidecar_lens_manual(classified["settings"])
    if manual is not None and manual["distortion"] != 0 and (expected.get("crop") or {}).get("constrain"):
        # Manual Distortion changes the warp, so the app refits a crop whose Constrain is on to the photo's corrected frame
        # (its size is known at import); this oracle does not replay that solver: the crop and the distortion are unjudged.
        unjudged |= {name for name in applied_names if name.startswith("Crop") or name in ("HasCrop", "LensManualDistortionAmount")}
    if unjudged:
        return {}, unjudged
    # Batch B1-H decision 2: apply_settings has no lens branch (a preset never stores one), so the sidecar's lens switch
    # and amounts are replayed here: the baseline's lensProfile must be exactly the default with them (no profile, nothing
    # resolved, selection auto, no shot values), and absent only when the sidecar states the defaults or nothing.
    expected["lensProfile"] = sidecar_lens_profile(classified["settings"])
    # The same for the Manual tab (lensManual: the stated distortion, vignetting amount and midpoint) and Remove Chromatic
    # Aberration (caAuto: on and pending when stated on); each absent only when the sidecar states its defaults or nothing.
    expected["lensManual"] = manual
    expected["caAuto"] = sidecar_ca_auto(classified["settings"])
    # ADR-101: the recorded built-in lens correction is the import's policy decision, not a sidecar field (checked on its own).
    keys = [key for key in expected if key not in ("pinned", "decoder", "rendered", "artifacts", "graph", "builtInLens")]
    found = dict(content)
    if isinstance(found.get("caAuto"), dict):
        # ADR-131 item 3: the parsed caAuto carries its op version; the sidecar states the switch only (catalog_lens_checks
        # V175b judges the version a new operation records).
        found["caAuto"] = {k: v for k, v in found["caAuto"].items() if k != "version"}
    return {key: {"expected": expected[key], "recipe": found.get(key)} for key in keys if expected[key] != found.get(key)}, set()


def pin_class(recipe_bytes, content, intent, applies, luminance, parent_pin=None):
    """ADR-144 F1: (problem or None, class) for one revision an import wrote (a sidecar baseline, a Lightroom baseline or
    snapshot), from its recipe and its command's intent. `applies`: the import applied settings to it; `luminance`: it
    applied Luminance (pre-F1, the one reason to pin); `parent_pin`: the (provider, version) of its parent revision when
    that is pinned (a snapshot keeps it even without settings). Class: 'pinned', 'unresolved', 'noEdit' (rendered or no
    settings: nothing to pin), 'legacy' (written before F1). The provenance in the result is the caller's check."""
    try:
        document = json.loads(bytes(recipe_bytes).decode("utf-8"))
        provider = document.get("providerConfig") or {}
        holds_settings = bool(document.get("operations"))
    except (ValueError, UnicodeDecodeError, AttributeError, TypeError):
        return "the recipe is not JSON", None
    if not isinstance(intent, dict):
        return "the command's intent is not an object", None
    recorded = intent.get("baselinePin")
    unresolved = intent.get("baselinePinUnresolved")
    recipe_pin = (provider.get("providerID"), provider.get("decoderVersion")) if content["pinned"] else None
    if unresolved is not None and unresolved is not True:
        return f"baselinePinUnresolved is {unresolved!r} (only true is written)", None
    if recorded is not None and unresolved:
        return "the intent names a pin and says the decoder was unresolved", None
    edit = applies and holds_settings and not content["rendered"]
    if recorded is not None:
        if not isinstance(recorded, dict) or set(recorded) != {"providerID", "decoderVersion"} \
                or not all(isinstance(recorded[k], str) and recorded[k] for k in recorded):
            return f"baselinePin {recorded!r} is not {{providerID, decoderVersion}}", None
        pin = (recorded["providerID"], recorded["decoderVersion"])
        if content["rendered"] or not (edit or parent_pin == pin):
            return "a pin recorded for a revision that holds no imported settings (and whose parent is not pinned to it) or a rendered file", None
        if recipe_pin != pin:
            return f"the intent names pin {recorded} but the recipe is pinned to {recipe_pin}", None
        return None, "pinned"
    if unresolved:
        if not edit:
            return "an unresolved decoder recorded for a revision that needs no pin", None
        if content["pinned"]:
            return "the intent says the decoder was unresolved but the recipe is pinned", None
        if luminance:
            return "Luminance applied without a resolved decoder", None
        return None, "unresolved"
    if not edit:
        return ("a revision without imported settings is pinned without a recorded pin", None) if content["pinned"] else (None, "noEdit")
    # Written before F1: the rule of its time (ADR-075 item 3; batch B1-H decision 10).
    if content["pinned"] and not luminance:
        return "a pre-F1 import revision is pinned without Luminance", "legacy"
    return None, "legacy"


def judge_baseline_pin(recipe_bytes, content, outcome, detail, registration):
    """V-SC11 (ADR-144 F1): (problem or None, class) for one sidecar baseline; `registration` is the (kind, intent, result)
    row of its command. Adds the provenance rule: a recorded pin has the OS RAW identity in the result, and only then."""
    try:
        intent = json.loads(as_text(registration[1])) if registration else {}
        result = json.loads(as_text(registration[2])) if registration and registration[2] is not None else {}
    except (ValueError, UnicodeDecodeError, AttributeError, TypeError):
        return "the registration's intent or result is not JSON", None
    if not isinstance(result, dict):
        return "the registration's result is not an object", None
    try:
        applied = set(json.loads(as_text(detail)).get("applied", []))
    except (ValueError, UnicodeDecodeError, AttributeError, TypeError):
        applied = set()
    problem, cls = pin_class(recipe_bytes, content, intent, outcome in APPLYING, "LuminanceSmoothing" in applied)
    if problem:
        return problem, cls
    identity = result.get("osRawIdentity")
    if cls == "pinned" and (not isinstance(identity, str) or not identity):
        return "a pinned sidecar baseline without the OS RAW identity in its command result", None
    if cls != "pinned" and "osRawIdentity" in result:
        return "the OS RAW identity recorded for a baseline that the intent does not pin", None
    return None, cls

def verify_s22b(connection, report, facts, args, package, parse_recipe, neutral):
    """`parse_recipe(bytes, owner)` and `neutral(content)` come from catalog_history_checks (one recipe parser)."""
    if not has_tables(connection):
        report.check("V-SC1-sidecar-rows", "the sidecar tables exist (sidecar_reads and retained_sidecars at schema 12, "
                     "retained_interchange from schema 13)", False, ["sidecar_reads", "retained_sidecars | retained_interchange"], "missing")
        return

    def rows(sql, *parameters):
        return connection.execute(sql, parameters).fetchall()

    reads = rows("""SELECT job_id, ordinal, variant_id, command_id, sidecar_ordinal, sidecar_file_name, sidecar_sha256, sidecar_size,
                           process_version, outcome, reason, error, applied, substituted, deferred, unsupported, unknown, default_assumed,
                           unverified_mapping, local_corrections, lens_settings, rating, label, label_slot, detail, table_version
                    FROM sidecar_reads""")
    retained = {bytes(v): (bytes(sha), length, bytes(data), bytes(command)) for v, sha, length, data, command in
                retained_sidecar_rows(connection)}
    facts["s22bSidecarReads"] = len(reads)
    facts["s22bRetainedSidecars"] = len(retained)
    facts["s22bOutcomes"] = {}
    row_problems, baseline_problems, metadata_problems, retained_problems, intent_problems, lens_problems = [], [], [], [], [], []
    pin_problems, pin_counts = [], {}
    field_problems, fields_unjudged, fields_judged = [], {}, 0
    seen_variants = set()
    for (job, ordinal, variant, command, sidecar_ordinal, file_name, sha, size, pv, outcome, reason, error, applied, substituted, deferred,
         unsupported, unknown, default_assumed, unverified, local, lens, rating, label, slot, detail, table_version) in reads:
        variant = bytes(variant)
        where = {"variant": hexid(variant), "ordinal": ordinal}
        facts["s22bOutcomes"][outcome] = facts["s22bOutcomes"].get(outcome, 0) + 1
        seen_variants.add(variant)

        # ---- V-SC1 ---------------------------------------------------------------------------------
        if outcome not in OUTCOMES:
            row_problems.append(dict(where, problem=f"outcome {outcome!r}"))
        if (outcome == "notApplied") != (reason is not None) or (reason is not None and reason not in REASONS):
            row_problems.append(dict(where, problem=f"reason {reason!r} with outcome {outcome}"))
        if (outcome == "unreadable") != (error is not None) or (error is not None and error not in ERRORS):
            row_problems.append(dict(where, problem=f"error {error!r} with outcome {outcome}"))
        if "/" in file_name or not 1 <= len(file_name) <= 255 or not file_name.lower().endswith(".xmp"):
            row_problems.append(dict(where, problem="sidecar_file_name is not an .xmp file name"))
        if slot is not None and slot not in SLOTS:
            row_problems.append(dict(where, problem=f"label slot {slot!r}"))
        if rating is not None and not -1 <= rating <= 5:
            row_problems.append(dict(where, problem=f"rating {rating}"))
        item = rows("SELECT file_class, state, asset_id, relative_path FROM import_items WHERE job_id = ? AND ordinal = ?", job, ordinal)
        owner = rows("SELECT asset_id FROM variants WHERE variant_id = ?", variant)
        registration = rows("SELECT kind, intent, result FROM commands WHERE command_id = ?", command)
        if len(item) != 1 or item[0][0] != "raw" or item[0][1] != "imported" or not owner or bytes(item[0][2] or b"") != bytes(owner[0][0]):
            row_problems.append(dict(where, problem="not an imported RAW item of the variant's asset"))
        if len(registration) != 1 or registration[0][0] != "import.registerAsset":
            row_problems.append(dict(where, problem="not written by an import.registerAsset command"))
        if sidecar_ordinal is not None:
            companion = rows("SELECT file_class, relative_path FROM import_items WHERE job_id = ? AND ordinal = ?", job, sidecar_ordinal)
            if len(companion) != 1 or companion[0][0] != "sidecar" or companion[0][1].split("/")[-1] != file_name:
                row_problems.append(dict(where, problem="sidecar_ordinal does not name this sidecar's own item"))
        try:
            parsed = json.loads(as_text(detail))
            lists = {"applied": applied, "substituted": substituted, "deferred": deferred, "unsupported": unsupported, "unknown": unknown,
                     "defaultAssumed": default_assumed, "unverifiedMapping": unverified}
            for key, count in lists.items():
                if count < 0 or not bounded_matches(parsed.get(key, []), count):
                    row_problems.append(dict(where, problem=f"detail.{key} does not match the count {count}"))
            if parsed.get("outcome") != outcome or parsed.get("sidecarFileName") != file_name or parsed.get("tableVersion") != table_version:
                row_problems.append(dict(where, problem="detail disagrees with the row"))
        except (ValueError, UnicodeDecodeError, AttributeError, TypeError):
            row_problems.append(dict(where, problem="detail is not JSON"))

        # ---- V-SC2 ---------------------------------------------------------------------------------
        base = rows("""SELECT r.revision_id, r.recipe, r.pick, r.rating, r.color_label, h.label FROM revisions r
                       JOIN history_events h ON h.after_revision = r.revision_id AND h.variant_id = r.variant_id
                       WHERE r.variant_id = ? AND r.parent_revision IS NULL AND h.action = 'import'""", variant)
        if len(base) != 1:
            baseline_problems.append(dict(where, problem=f"{len(base)} import baselines"))
            continue
        _, recipe, pick, stars, color, history_label = base[0]
        expected_label = "Imported settings from sidecar" if outcome in APPLYING else "Import"
        if history_label != expected_label:
            baseline_problems.append(dict(where, problem=f"history label {history_label!r}, expected {expected_label!r}"))
        try:
            content = parse_recipe(bytes(recipe), hexid(owner[0][0]) if owner else None)
        except Exception as error_:  # noqa: BLE001 - V33 reports parser failures; here it is a baseline problem
            baseline_problems.append(dict(where, problem=f"baseline recipe does not parse: {error_}"))
            content = None
        sidecar_bytes = None
        if variant in retained:
            r_sha, r_length, r_data, _ = retained[variant]
            try:
                sidecar_bytes = inflate(r_data, r_length)
            except (ValueError, zlib.error):
                sidecar_bytes = None
        if content is not None:
            # ---- V-SC11 (ADR-144 F1) -------------------------------------------------------------------
            pin_problem, legacy = judge_baseline_pin(recipe, content, outcome, detail, registration[0] if len(registration) == 1 else None)
            if pin_problem:
                pin_problems.append(dict(where, problem=pin_problem))
            pin_counts[legacy or "other"] = pin_counts.get(legacy or "other", 0) + 1
            if outcome not in APPLYING and not neutral(content):
                baseline_problems.append(dict(where, problem="settings not applied, but the baseline is not neutral"))
            if outcome in APPLYING:
                try:
                    applied_names = set(json.loads(as_text(detail)).get("applied", []))
                except (ValueError, UnicodeDecodeError, AttributeError, TypeError):
                    applied_names = set()
                expected = 0
                if "Exposure2012" in applied_names:
                    if sidecar_bytes is None:
                        baseline_problems.append(dict(where, problem="Exposure2012 applied but no retained bytes to check it"))
                    else:
                        try:
                            text = crs_fields(sidecar_bytes).get("Exposure2012")
                            expected = hundredths(text) if text is not None else None
                        except (ET.ParseError, ArithmeticError, ValueError, OverflowError):
                            expected = None
                if expected is None or content["hundredths"] != expected:
                    baseline_problems.append(dict(where, problem=f"exposure {content['hundredths']} hundredths, oracle {expected}"))
                others = dict(content, hundredths=0, pinned=False, graph=1)
                if not neutral(others) and applied_names <= {"Exposure2012"}:
                    baseline_problems.append(dict(where, problem="an operation other than the applied fields is not at its default"))
                # Batch B1-H: every field the sidecar applied, not Exposure alone (V-SC2b below).
                if sidecar_bytes is not None and applied_names:
                    wrong, unjudged = judge_sidecar_fields(sidecar_bytes, content, applied_names, variant, hexid(owner[0][0]) if owner else None,
                                                           parse_recipe)
                    if unjudged:
                        fields_unjudged[file_name] = sorted(unjudged)
                    elif wrong:
                        field_problems.append(dict(where, problem="the baseline is not the neutral recipe with the sidecar's applied fields",
                                                   differences=wrong))
                    else:
                        fields_judged += len(applied_names)

        # ---- V-SC3 ---------------------------------------------------------------------------------
        keeps = outcome in APPLYING or outcome == "metadataOnly" or (outcome == "notApplied" and reason in KEEPS_METADATA)
        if keeps and rating == -1:
            expected_meta = (-1, 0)
        elif keeps and rating is not None:
            expected_meta = (0, rating)
        else:
            expected_meta = (0, 0)
        expected_color = slot if keeps and slot is not None else "none"
        if (pick, stars, color) != (expected_meta[0], expected_meta[1], expected_color):
            metadata_problems.append(dict(where, problem=f"baseline marks {(pick, stars, color)}, expected {expected_meta + (expected_color,)}"))

        # ---- V-SC4 ---------------------------------------------------------------------------------
        own_read = sha is not None and (outcome in APPLYING or outcome == "metadataOnly" or (outcome == "notApplied" and reason in KEEPS_METADATA))
        if variant in retained:
            r_sha, r_length, _, r_command = retained[variant]
            if sidecar_bytes is None or hashlib.sha256(sidecar_bytes).digest() != r_sha or r_sha != bytes(sha or b"") or r_command != bytes(command):
                retained_problems.append(dict(where, problem="retained bytes do not inflate to the read's bytes, or name another command"))
            elif size is not None and size != r_length:
                retained_problems.append(dict(where, problem="retained length differs from the size read"))
        if own_read != (variant in retained):
            # The adapter may decline to keep bytes it cannot compress; that is reported in the detail notes.
            notes = json.loads(as_text(detail)).get("notes", []) if detail else []
            if not (own_read and any("could not be kept" in note for note in notes)):
                retained_problems.append(dict(where, problem=f"retained={variant in retained}, expected {own_read}"))

        # ---- V-SC5 ---------------------------------------------------------------------------------
        if registration:
            try:
                intent = json.loads(as_text(registration[0][1]))
                recorded = intent.get("sidecarHash")
                expected_hash = bytes(sha).hex() if sha is not None else None
                if recorded != expected_hash:
                    intent_problems.append(dict(where, problem=f"intent sidecarHash {recorded!r}, read {expected_hash!r}"))
            except (ValueError, UnicodeDecodeError, AttributeError, TypeError):
                intent_problems.append(dict(where, problem="registration intent is not JSON"))

        # ---- V-SC6 ---------------------------------------------------------------------------------
        if sidecar_bytes is not None and outcome in APPLYING:
            try:
                stated = bool(LENS_FIELDS & set(crs_fields(sidecar_bytes)))
                if stated != (lens == 1):
                    lens_problems.append(dict(where, problem=f"lens_settings {lens}, the sidecar states a lens field: {stated}"))
            except ET.ParseError:
                lens_problems.append(dict(where, problem="retained sidecar does not parse"))
        elif lens not in (0, 1) or (lens == 1 and outcome not in APPLYING):
            lens_problems.append(dict(where, problem=f"lens_settings {lens} with outcome {outcome}"))

    for variant in set(retained) - seen_variants:
        retained_problems.append({"variant": hexid(variant), "problem": "retained bytes without a sidecar read"})

    report.check("V-SC1-sidecar-rows", "sidecar reads: domains, an imported RAW of the variant, its registration command, file names only, "
                 "the companion item, detail lists matching the counts", not row_problems, [], row_problems[:20])
    # V-SC2b (batch B1-H): the baseline of every applying sidecar equals the neutral recipe with the sidecar's applied
    # fields, per field, from the public field table through the independent preset oracle (never the Swift mapping).
    # A sidecar with a field this oracle cannot judge is NOT RUN, never a pass on Exposure alone.
    if field_problems:
        report.check("V-SC2b-sidecar-fields", "each sidecar baseline holds exactly the fields its sidecar applied (independent oracle)",
                     False, [], field_problems[:20])
    elif fields_unjudged:
        not_run = getattr(report, "not_run", None)
        if not_run is not None:
            not_run("V-SC2b-sidecar-fields", "each sidecar baseline holds exactly the fields its sidecar applied (independent oracle)",
                    {"notJudged": dict(list(fields_unjudged.items())[:20])})
        facts["sidecarFieldsNotJudged"] = len(fields_unjudged)
    elif fields_judged:
        report.check("V-SC2b-sidecar-fields", "each sidecar baseline holds exactly the fields its sidecar applied (independent oracle)",
                     True, [], {"fieldsJudged": fields_judged})
    facts["sidecarFieldsJudged"] = fields_judged
    report.check("V-SC2-sidecar-baseline", "the import baseline is labeled by the outcome, neutral when nothing applied, and "
                 "its exposure equals the sidecar's Exposure2012 (independent XML oracle)", not baseline_problems, [], baseline_problems[:20])
    facts["sidecarBaselinePins"] = pin_counts
    facts["sidecarBaselinesLegacy"] = pin_counts.get("legacy", 0)
    report.check("V-SC11-sidecar-baseline-pin", "a sidecar baseline holding settings is pinned at import to exactly the decoder its "
                 "registration intent names, with the OS RAW identity in its result; unpinned only when the intent says the decoder was "
                 "unresolved; a rendered or settings-free baseline is unpinned; a pre-F1 (legacy) one follows its own rule",
                 not pin_problems, [], {"problems": pin_problems[:20], "counts": pin_counts})
    report.check("V-SC3-sidecar-metadata", "the baseline's flag/rating/label follow the sidecar (−1 → Rejected) only for the photo's own sidecar",
                 not metadata_problems, [], metadata_problems[:20])
    report.check("V-SC4-sidecar-retained", "retained sidecar bytes inflate to the bytes read (SHA-256), exactly for the photo's own sidecars",
                 not retained_problems, [], retained_problems[:20])
    report.check("V-SC5-sidecar-intent", "the registration intent records sidecarHash exactly when the sidecar was read",
                 not intent_problems, [], intent_problems[:20])
    report.check("V-SC6-sidecar-lens", "lens_settings is 1 exactly when the sidecar states a lens-correction field (ADR-073)",
                 not lens_problems, [], lens_problems[:20])
