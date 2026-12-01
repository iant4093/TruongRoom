"""S19c checks of the independent catalog verifier (V83–V86, V96). Standard library only.

Imported by verify_catalog.py for packages at schema 9 or later (S19c; dispatched as 10). Written from the S19 brief
(sections 2.2, 2.4, 6.4) and documents 05/17/30, not from the Swift code: everything is derived
from the catalog bytes, read-only, and nothing trusts an app status.

- V83 keywords: names NFC without control characters; `lookup` = NFC + full case folding of the
  name (the rule is first checked against the shared fixture list `Tests/Fixtures/names/
  lookup-keys.json`, whose expected keys were produced by Foundation; a disagreement is listed);
  live siblings unique by lookup; parent chains exist, are acyclic and never lead from a live
  keyword to a tombstone; synonyms a strict JSON list; and the rows equal a **replay** of every
  keyword definition the commands recorded (creates, `definition_ops` applies, undos, redos).
- V84 descriptive sets and templates: each body is strict JSON in the one canonical form,
  hashes to its key, uses known fields with text in its stored form and names keywords that exist.
- V85 the mirror: `variant_keywords` equals the keyword IDs of each variant's head set.
- V86 the extension of V46: every revision-creating step that is not a descriptive command
  copies its base's `descriptive_hash`; every descriptive step's new set is its base's set with
  the command's own patch applied (recomputed here), and the batch value names that patch; import
  baselines carry no fields.
- V96 organization-only commands (keyword definitions without photo targets, templates) created
  no revision, no history event and no batch item.
"""

import hashlib
import json
import os
import re
import unicodedata
import uuid

import catalog_history_checks
import catalog_lightroom_checks

FIELDS = ("caption", "city", "copyright", "country", "creator", "state", "sublocation", "title")
MAX_TEXT = 2000
MAX_NAME = 256
MAX_KEYWORDS = 512
LOWER_UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
V10_TABLES = {"keywords", "descriptive_sets", "variant_keywords", "metadata_templates", "definition_ops"}
V10_ID_COLUMNS = {
    "keywords": ["keyword_id", "parent_id"],
    "variant_keywords": ["variant_id", "keyword_id"],
    "metadata_templates": ["template_id"],
    "definition_ops": ["batch_id", "command_id", "subject_id"],
}
V10_HASH_COLUMNS = {
    "descriptive_sets": ["descriptive_hash"],
    "revisions": ["recipe_hash", "descriptive_hash"],
    "metadata_templates": ["body_hash"],
}
BATCH_KINDS = {"descriptive.set", "keyword.delete"}
# S19d: the metadata step of an import is a descriptive step (its intent names its patch and the
# keywords it created, like a `descriptive.set` chunk), without a batch.
IMPORT_STEP_KINDS = {"import.applyMetadata"}
STEP_KINDS = BATCH_KINDS | IMPORT_STEP_KINDS
DEFINITION_KINDS = {"keyword.create", "keyword.rename", "keyword.move", "keyword.edit", "keyword.delete"}
TEMPLATE_KINDS = {"template.save", "template.delete"}
ROLE_STATUSES = {"apply": {"applied"}, "undo": {"reverted", "skipped", "conflict"}, "redo": {"reapplied", "skipped", "conflict"}}
STATE_KEYS = {"deleted", "exportParents", "exportSynonyms", "id", "includeOnExport", "isPerson", "name", "parent", "synonyms"}
FIXTURE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Fixtures", "names", "lookup-keys.json")


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def lookup_key(name):
    """The sibling-uniqueness key: Unicode NFC, then full case folding."""
    return unicodedata.normalize("NFC", name).casefold()


def valid_name(text):
    return isinstance(text, str) and 1 <= len(text) <= MAX_NAME and all(ord(c) >= 0x20 and ord(c) != 0x7F for c in text) \
        and unicodedata.normalize("NFC", text) == text and " ".join(text.split()) == text


def valid_text(text, field):
    if not isinstance(text, str) or len(text) > MAX_TEXT or unicodedata.normalize("NFC", text) != text or text != text.strip():
        return False
    return all((c == "\n" and field == "caption") or (ord(c) >= 0x20 and ord(c) != 0x7F) for c in text)


def json_string(text):
    """The canonical writer's string: only `"`, `\\` and C0 controls are escaped (as \\u00xx)."""
    out = ['"']
    for character in text:
        if character == '"':
            out.append('\\"')
        elif character == "\\":
            out.append("\\\\")
        elif ord(character) < 0x20:
            out.append("\\u%04x" % ord(character))
        else:
            out.append(character)
    out.append('"')
    return "".join(out)


def by_bytes(values):
    return sorted(values, key=lambda value: value.encode("utf-8"))


def encode_set(fields, keywords):
    """Canonical bytes of a set or template body: keys and lists in byte order, no whitespace."""
    parts = ",".join(f'{json_string(name)}:{{"value":{json_string(fields[name])}}}' for name in by_bytes(fields))
    ids = ",".join(json_string(keyword) for keyword in by_bytes(keywords))
    return ('{"fields":{' + parts + '},"keywords":[' + ids + '],"v":1}').encode("utf-8")


def encode_patch(patch):
    def strings(values):
        return "[" + ",".join(json_string(value) for value in by_bytes(values)) + "]"
    sets = ",".join(f"{json_string(name)}:{json_string(patch['set'][name])}" for name in by_bytes(patch["set"]))
    return ('{"addKeywords":' + strings(patch["addKeywords"]) + ',"clear":' + strings(patch["clear"]) + ',"removeKeywords":'
            + strings(patch["removeKeywords"]) + ',"set":{' + sets + '},"v":1}').encode("utf-8")


def parse_body(body, what):
    """(fields, keywords) of a canonical set-shaped body, or raises ValueError with the problem."""
    try:
        parsed = catalog_history_checks.strict_json(body)
    except (catalog_history_checks.RecipeError, ValueError, UnicodeDecodeError) as error:
        raise ValueError(f"{what}: {error}")
    if not isinstance(parsed, dict) or set(parsed) != {"fields", "keywords", "v"} or parsed["v"] != 1 or type(parsed["v"]) is not int:
        raise ValueError(f"{what}: keys or version")
    fields, keywords = parsed["fields"], parsed["keywords"]
    if not isinstance(fields, dict) or not isinstance(keywords, list):
        raise ValueError(f"{what}: fields or keywords type")
    values = {}
    for name, wrapper in fields.items():
        if name not in FIELDS or not isinstance(wrapper, dict) or set(wrapper) != {"value"} or not valid_text(wrapper["value"], name):
            raise ValueError(f"{what}: field {name!r} is not a stored text")
        values[name] = wrapper["value"]
    if len(keywords) > MAX_KEYWORDS or len(set(keywords)) != len(keywords) \
            or any(not isinstance(k, str) or not LOWER_UUID.match(k) for k in keywords):
        raise ValueError(f"{what}: keyword IDs")
    if encode_set(values, keywords) != body:
        raise ValueError(f"{what}: not in canonical form")
    return values, keywords


def parse_patch(text):
    parsed = catalog_history_checks.strict_json(text.encode("utf-8"))
    if not isinstance(parsed, dict) or set(parsed) != {"addKeywords", "clear", "removeKeywords", "set", "v"} or parsed["v"] != 1:
        raise ValueError("patch keys or version")
    if not isinstance(parsed["set"], dict) or any(name not in FIELDS or not valid_text(value, name) for name, value in parsed["set"].items()):
        raise ValueError("patch set")
    for key in ("addKeywords", "removeKeywords"):
        if not isinstance(parsed[key], list) or len(set(parsed[key])) != len(parsed[key]) \
                or any(not isinstance(k, str) or not LOWER_UUID.match(k) for k in parsed[key]):
            raise ValueError(f"patch {key}")
    if not isinstance(parsed["clear"], list) or any(name not in FIELDS for name in parsed["clear"]) \
            or set(parsed["clear"]) & set(parsed["set"]) or set(parsed["addKeywords"]) & set(parsed["removeKeywords"]):
        raise ValueError("patch clear or overlap")
    if encode_patch(parsed) != text.encode("utf-8"):
        raise ValueError("patch not in canonical form")
    return parsed


def apply_patch(fields, keywords, patch):
    fields = dict(fields)
    fields.update(patch["set"])
    for name in patch["clear"]:
        fields.pop(name, None)
    keywords = (set(keywords) - set(patch["removeKeywords"])) | set(patch["addKeywords"])
    return fields, sorted(keywords)


def set_hash(fields, keywords):
    """The descriptive hash of a set (None: the empty set has no row)."""
    return None if not fields and not keywords else hashlib.sha256(encode_set(fields, keywords)).digest()


def parse_state(state):
    if not isinstance(state, dict) or set(state) != STATE_KEYS or not LOWER_UUID.match(str(state["id"])) or not valid_name(state["name"]):
        raise ValueError("keyword state")
    if state["parent"] is not None and (not isinstance(state["parent"], str) or not LOWER_UUID.match(state["parent"])):
        raise ValueError("keyword state parent")
    if not isinstance(state["synonyms"], list) or any(not valid_name(s) for s in state["synonyms"]):
        raise ValueError("keyword state synonyms")
    if any(type(state[key]) is not bool for key in ("deleted", "exportParents", "exportSynonyms", "includeOnExport", "isPerson")):
        raise ValueError("keyword state flags")
    return (state["parent"], state["name"], tuple(state["synonyms"]), state["includeOnExport"], state["exportParents"],
            state["exportSynonyms"], state["isPerson"], state["deleted"])


def parse_changes(payload):
    """[(keyword id, before state or None, after state)] of a `definition_ops.payload`."""
    parsed = catalog_history_checks.strict_json(payload)
    if not isinstance(parsed, dict) or set(parsed) != {"changes", "v"} or parsed["v"] != 1 or not isinstance(parsed["changes"], list) \
            or not parsed["changes"]:
        raise ValueError("payload keys or version")
    changes = []
    for change in parsed["changes"]:
        if not isinstance(change, dict) or set(change) != {"after", "before"}:
            raise ValueError("change keys")
        after = parse_state(change["after"])
        before = None if change["before"] is None else parse_state(change["before"])
        if change["before"] is not None and change["before"]["id"] != change["after"]["id"]:
            raise ValueError("before and after name different keywords")
        changes.append((change["after"]["id"], before, after))
    return changes


def reverted(before, after):
    """What an undo leaves: the state before, or the created row as a tombstone."""
    return before if before is not None else after[:-1] + (True,)


def keyword_paths(connection):
    """{keyword ID text: (display path "Parent > Child", deleted?)} read from the keyword rows."""
    rows = {}
    for keyword, parent, name, deleted in connection.execute("SELECT keyword_id, parent_id, name, deleted_sequence FROM keywords"):
        rows[hexid(keyword)] = (hexid(parent) if parent is not None else None, name, deleted is not None)
    paths = {}
    for keyword in rows:
        names, current, steps = [], keyword, 0
        while current is not None and current in rows and steps <= 64:
            names.append(rows[current][1])
            current, steps = rows[current][0], steps + 1
        paths[keyword] = (" > ".join(reversed(names)), rows[keyword][2])
    return paths


def head_state(connection):
    """{variant ID bytes: {"fields": explicit catalog values, "file": the values the file declared at
    import (asset metadata version 2), "keywords": sorted display paths, "keywordIDs": [...]}} for the
    probe and V49c. Read from each head's own descriptive set, never from the mirror. Catalogs
    before schema 9 have no sets: every photo has no fields and no keywords."""
    tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    columns = {row[1] for row in connection.execute("PRAGMA table_info(revisions)")}
    has_sets = "descriptive_hash" in columns and {"keywords", "descriptive_sets"} <= tables
    paths = keyword_paths(connection) if has_sets else {}
    bodies = dict(connection.execute("SELECT descriptive_hash, body FROM descriptive_sets")) if has_sets else {}
    out = {}
    select = "r.descriptive_hash" if has_sets else "NULL"
    for variant, metadata, descriptive in connection.execute(
            f"""SELECT v.variant_id, a.metadata, {select} FROM variants v JOIN assets a ON a.asset_id = v.asset_id
                JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id"""):
        fields, keywords = {}, []
        if descriptive is not None:
            fields, keywords = parse_body(bodies[descriptive], "head set")
        try:
            declared = json.loads(metadata)
        except (ValueError, TypeError):
            declared = {}
        out[variant] = {
            "fields": fields,
            "file": {name: declared[name] for name in FIELDS if isinstance(declared.get(name), str)},
            "keywords": sorted(paths[keyword][0] for keyword in keywords if keyword in paths),
            "keywordIDs": sorted(keywords),
        }
    return out


def keyword_list(connection):
    """[{id, path, deleted, direct, inclusive}] by path: `direct` counts the heads whose set names the
    keyword; `inclusive` also counts heads that name a live keyword inside it (each photo once)."""
    paths = keyword_paths(connection)
    parents = {hexid(keyword): hexid(parent) if parent is not None else None
               for keyword, parent in connection.execute("SELECT keyword_id, parent_id FROM keywords")}
    direct = {keyword: 0 for keyword in paths}
    inclusive = {keyword: 0 for keyword in paths}
    for state in head_state(connection).values():
        above = set()
        for keyword in state["keywordIDs"]:
            if keyword not in paths:
                continue
            direct[keyword] += 1
            current, steps = keyword, 0
            while current is not None and current in paths and not paths[current][1] and steps <= 64:
                above.add(current)
                current, steps = parents.get(current), steps + 1
        for keyword in above:
            inclusive[keyword] += 1
    return sorted(({"id": keyword, "path": path, "deleted": deleted, "direct": direct[keyword], "inclusive": inclusive[keyword]}
                   for keyword, (path, deleted) in paths.items()), key=lambda row: (row["path"], row["id"]))


def check_fixture_list():
    """The lookup rule against the shared fixture list (expected keys produced by Foundation)."""
    try:
        with open(FIXTURE, encoding="utf-8") as handle:
            entries = json.load(handle)["entries"]
    except (OSError, ValueError, KeyError) as error:
        return None, f"fixture list unreadable: {type(error).__name__}"
    mismatches = [{"name": entry["name"], "expected": entry["lookup"], "python": lookup_key(entry["name"])}
                  for entry in entries if lookup_key(entry["name"]) != entry["lookup"]]
    return len(entries), mismatches


def verify_s19c(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    columns = [row[1] for row in rows("PRAGMA table_info(revisions)")]
    if not V10_TABLES <= tables or "descriptive_hash" not in columns:
        report.check("V83-keywords", "schema ≥9 objects (keywords, descriptive_sets, variant_keywords, metadata_templates, "
                     "definition_ops, revisions.descriptive_hash)", False, sorted(V10_TABLES), sorted(tables & V10_TABLES))
        return

    commands = {command: (sequence, kind, intent, result)
                for command, sequence, kind, intent, result in rows("SELECT command_id, sequence, kind, intent, result FROM commands")}
    by_sequence = {sequence: (command, kind, intent, result) for command, (sequence, kind, intent, result) in commands.items()}

    # ---- V83 keywords ----------------------------------------------------------------------
    keyword_problems = []
    fixture_count, fixture_mismatches = check_fixture_list()
    if fixture_count is None:
        keyword_problems.append({"problem": fixture_mismatches})
    elif fixture_mismatches:
        keyword_problems.append({"problem": "the lookup rule disagrees with the shared fixture list", "mismatches": fixture_mismatches[:20]})
    keywords = {}
    for keyword, parent, name, lookup, synonyms, include, parents, export_synonyms, person, created, deleted in rows(
            """SELECT keyword_id, parent_id, name, lookup, synonyms, include_on_export, export_parents, export_synonyms, is_person,
                      created_sequence, deleted_sequence FROM keywords"""):
        kid = hexid(keyword)
        problems = []
        if not valid_name(name):
            problems.append("name is not NFC, 1…256 characters without control characters")
        elif lookup != lookup_key(name):
            problems.append("lookup is not NFC + case folding of the name")
        synonym_list = []
        if synonyms is not None:
            try:
                synonym_list = catalog_history_checks.strict_json(synonyms)
                if not isinstance(synonym_list, list) or not synonym_list or len(synonym_list) > 64 \
                        or any(not valid_name(s) for s in synonym_list) or len(set(synonym_list)) != len(synonym_list):
                    problems.append("synonyms are not a non-empty list of ≤64 distinct names")
                    synonym_list = []
            except (catalog_history_checks.RecipeError, ValueError, UnicodeDecodeError):
                problems.append("synonyms are not strict JSON")
        if any(flag not in (0, 1) for flag in (include, parents, export_synonyms, person)) or type(created) is not int or created < 1 \
                or (deleted is not None and (type(deleted) is not int or deleted < created)):
            problems.append("flags or sequences outside their domain")
        keywords[keyword] = {"parent": parent, "name": name, "lookup": lookup, "deleted": deleted is not None, "created": created,
                             "state": (hexid(parent) if parent is not None else None, name, tuple(synonym_list), bool(include), bool(parents),
                                       bool(export_synonyms), bool(person), deleted is not None)}
        if problems:
            keyword_problems.append({"keyword": kid, "problems": problems})
    siblings = {}
    for keyword, info in keywords.items():
        kid = hexid(keyword)
        seen = {keyword}
        current = info["parent"]
        depth = 0
        while current is not None:
            if current in seen or current not in keywords:
                keyword_problems.append({"keyword": kid, "problem": "parent chain has a cycle or a missing keyword"})
                break
            if not info["deleted"] and keywords[current]["deleted"]:
                keyword_problems.append({"keyword": kid, "problem": "a live keyword under a tombstone"})
                break
            seen.add(current)
            current = keywords[current]["parent"]
            depth += 1
            if depth > 32:
                keyword_problems.append({"keyword": kid, "problem": "hierarchy deeper than 32"})
                break
        if not info["deleted"]:
            key = (info["parent"], info["lookup"])
            if key in siblings:
                keyword_problems.append({"keyword": kid, "problem": f"shares its name with sibling {hexid(siblings[key])}"})
            siblings[key] = keyword

    # Replay of every definition the commands recorded, in sequence order.
    definition_problems = []
    batches = {batch: {"kind": kind, "role": role, "field": field, "value": value, "source": source, "targets": targets,
                       "chunks": chunks, "first": first}
               for batch, kind, role, field, value, source, targets, chunks, first in rows(
                   "SELECT batch_id, kind, role, field, value, source_batch, target_count, chunk_count, first_sequence FROM batches")}
    item_counts = dict(rows("SELECT batch_id, count(*) FROM batch_items GROUP BY batch_id"))
    events = []  # (sequence, order, description, [(keyword id text, state)])
    import_sequences = {sequence for sequence, (_, kind, _, _) in by_sequence.items() if kind == "import.registerAsset"}
    for keyword, info in keywords.items():
        if info["created"] in import_sequences:
            # A keyword a file declared: a live keyword created by its registration command. S19c's embedded keywords
            # are roots; batch B1-H: a sidecar's hierarchical keywords (S22b, lr:hierarchicalSubject) are created with
            # their parents, so a parent is accepted when it was created by the same registration or earlier.
            parent = info["parent"]
            parent_info = keywords.get(bytes(parent)) if parent is not None else None
            if parent is not None and (parent_info is None or parent_info["created"] > info["created"]):
                definition_problems.append({"keyword": hexid(keyword), "problem": "an import-created keyword's parent is not created by then"})
            state = (hexid(parent) if parent is not None else None, info["state"][1], (), True, True, True, False, False)
            events.append((info["created"], 0, "import", [(hexid(keyword), state)]))
    # S23b: keywords a Lightroom import created, in the state its start command recorded.
    for sequence, states in catalog_lightroom_checks.created_keywords(connection):
        if states:
            events.append((sequence, 0, "lightroom.import.start", states))
    for command, (sequence, kind, intent, result) in commands.items():
        if kind not in ("descriptive.set",) and kind not in IMPORT_STEP_KINDS:
            continue
        try:
            parsed = catalog_history_checks.strict_json(intent)
            created = [(draft["id"], (draft.get("parent"), draft["name"], (), True, True, True, False, False))
                       for draft in parsed.get("createKeywords", [])]
        except (catalog_history_checks.RecipeError, ValueError, KeyError, TypeError):
            definition_problems.append({"command": hexid(command), "problem": "intent createKeywords unreadable"})
            continue
        if created:
            events.append((sequence, 1, "descriptive.set createKeywords", created))
    definition_rows = 0
    for batch, command, subject_kind, subject, photo_targets, status, payload in rows(
            "SELECT batch_id, command_id, subject_kind, subject_id, photo_targets, status, payload FROM definition_ops"):
        definition_rows += 1
        bid = hexid(batch)
        info = batches.get(batch)
        recorded = commands.get(command)
        if info is None or recorded is None or subject_kind != "keyword":
            definition_problems.append({"batch": bid, "problem": "definition op without its batch, command or a keyword subject"})
            continue
        sequence, command_kind = recorded[0], recorded[1]
        expected_kind = info["kind"] if info["role"] == "apply" else {"undo": "batch.undo", "redo": "batch.redo"}[info["role"]]
        if info["kind"] not in DEFINITION_KINDS or command_kind != expected_kind or status not in ROLE_STATUSES.get(info["role"], set()) \
                or info["field"] != "keyword" or info["value"] != hexid(subject):
            definition_problems.append({"batch": bid, "problem": "kind, command, status or subject does not fit the batch"})
            continue
        if photo_targets == 0:
            if item_counts.get(batch, 0) != 0 or info["targets"] != 1 or info["chunks"] != 1:
                definition_problems.append({"batch": bid, "problem": "a definition-only batch with items or counts other than 1"})
        elif info["kind"] != "keyword.delete" or info["targets"] != photo_targets or item_counts.get(batch, 0) != photo_targets:
            definition_problems.append({"batch": bid, "problem": "photo_targets differs from the batch's targets and items"})
        try:
            changes = parse_changes(payload)
            result = catalog_history_checks.strict_json(recorded[3])
        except (catalog_history_checks.RecipeError, ValueError, KeyError, TypeError) as error:
            definition_problems.append({"batch": bid, "problem": f"payload or result: {error}"})
            continue
        if result.get("definition") != status:
            definition_problems.append({"batch": bid, "problem": "status differs from the command's recorded result"})
        if hexid(subject) not in {keyword for keyword, _, _ in changes}:
            definition_problems.append({"batch": bid, "problem": "the subject is not among the changes"})
        if info["role"] != "apply":
            source = rows("SELECT payload FROM definition_ops WHERE batch_id = ?", info["source"])
            if source != [(payload,)]:
                definition_problems.append({"batch": bid, "problem": "an undo/redo payload differs from its source's"})
        if status == "applied" or status == "reapplied":
            events.append((sequence, 2, f"{info['kind']} {status}", [(keyword, after) for keyword, _, after in changes]))
        elif status == "reverted":
            events.append((sequence, 2, f"{info['kind']} reverted", [(keyword, reverted(before, after)) for keyword, before, after in changes]))
    simulated = {}
    for _, _, _, states in sorted(events, key=lambda event: (event[0], event[1])):
        for keyword, state in states:
            simulated[keyword] = state
    stored = {hexid(keyword): info["state"] for keyword, info in keywords.items()}
    if simulated != stored:
        differing = sorted(set(simulated) ^ set(stored)) + sorted(k for k in set(simulated) & set(stored) if simulated[k] != stored[k])
        definition_problems.append({"problem": "keyword rows differ from a replay of the recorded definitions", "keywords": differing[:20]})
    facts["s19cKeywords"] = {"keywords": len(keywords), "live": sum(not info["deleted"] for info in keywords.values()),
                             "definitionOps": definition_rows, "fixtureNames": fixture_count}
    report.check("V83-keywords", "keyword names NFC; lookup = NFC + case folding (rule checked on the shared fixture list); live siblings "
                 "unique; parent chains exist, acyclic, never live under a tombstone; definition rows fit their batches and commands; "
                 "the rows equal a replay of the recorded definitions", not keyword_problems and not definition_problems, [],
                 (keyword_problems + definition_problems)[:20])

    # ---- V84 descriptive sets and templates ------------------------------------------------
    set_problems = []
    sets = {}
    for digest, body, version in rows("SELECT descriptive_hash, body, body_version FROM descriptive_sets"):
        name = digest.hex()[:12] if isinstance(digest, bytes) else repr(digest)
        if not isinstance(body, bytes) or hashlib.sha256(body).digest() != digest or version != 1:
            set_problems.append({"set": name, "problem": "hash != SHA-256(body) or version != 1"})
            continue
        try:
            fields, ids = parse_body(body, "set")
        except ValueError as error:
            set_problems.append({"set": name, "problem": str(error)})
            continue
        if not fields and not ids:
            set_problems.append({"set": name, "problem": "the empty set has a row (it is NULL on a revision)"})
        missing = [k for k in ids if uuid.UUID(k).bytes not in keywords]
        if missing:
            set_problems.append({"set": name, "problem": "names keywords that do not exist", "keywords": missing[:5]})
        sets[digest] = (fields, ids)
    unknown = rows("SELECT count(*) FROM revisions WHERE descriptive_hash IS NOT NULL AND descriptive_hash NOT IN (SELECT descriptive_hash FROM descriptive_sets)")[0][0]
    if unknown:
        set_problems.append({"problem": f"{unknown} revisions name a set that is not stored"})
    template_names = {}
    template_count = 0
    for template, name, name_key, version, body, body_hash, updated, deleted in rows(
            "SELECT template_id, name, name_key, version, body, body_hash, updated_sequence, deleted_sequence FROM metadata_templates"):
        template_count += 1
        tid = hexid(template)
        if not valid_name(name) or name_key != lookup_key(name) or type(version) is not int or version < 1:
            set_problems.append({"template": tid, "problem": "name, name key or version outside its domain"})
        if not isinstance(body, bytes) or hashlib.sha256(body).digest() != body_hash:
            set_problems.append({"template": tid, "problem": "body_hash != SHA-256(body)"})
            continue
        try:
            _, ids = parse_body(body, "template")
        except ValueError as error:
            set_problems.append({"template": tid, "problem": str(error)})
            continue
        if any(uuid.UUID(k).bytes not in keywords for k in ids):
            set_problems.append({"template": tid, "problem": "names keywords that do not exist"})
        saves = [(sequence, catalog_history_checks.strict_json(result)) for sequence, kind, _, result in commands.values()
                 if kind == "template.save" and json.loads(result).get("templateID") == tid]
        last = max(saves, key=lambda save: save[0], default=None)
        if last is None or last[0] != updated or last[1].get("version") != version or len(saves) != version:
            set_problems.append({"template": tid, "problem": "version or updated_sequence differs from its template.save commands"})
        if deleted is None:
            if name_key in template_names:
                set_problems.append({"template": tid, "problem": "shares its name with another live template"})
            template_names[name_key] = template
        elif by_sequence.get(deleted, (None, None))[1] != "template.delete":
            set_problems.append({"template": tid, "problem": "deleted_sequence is not a template.delete command"})
    facts["s19cSets"] = {"sets": len(sets), "templates": template_count}
    report.check("V84-descriptive-sets", "descriptive sets and template bodies: strict canonical JSON, hash = SHA-256(body), known fields "
                 "with stored-form text, keyword IDs that exist; template versions follow their commands; live template names unique",
                 not set_problems, [], set_problems[:20])

    # ---- V85 mirror ------------------------------------------------------------------------
    mirror = {}
    for variant, keyword in rows("SELECT variant_id, keyword_id FROM variant_keywords"):
        mirror.setdefault(variant, set()).add(keyword)
    mirror_problems = []
    carried = 0
    for variant, digest in rows("""SELECT v.variant_id, r.descriptive_hash FROM variants v
                                   JOIN revisions r ON r.revision_id = v.head_revision AND r.variant_id = v.variant_id"""):
        expected = set() if digest is None else {uuid.UUID(k).bytes for k in sets.get(digest, ({}, []))[1]}
        carried += len(expected)
        if mirror.get(variant, set()) != expected:
            mirror_problems.append({"variant": hexid(variant), "head": len(expected), "mirror": len(mirror.get(variant, set()))})
    orphans = set(mirror) - {variant for (variant,) in rows("SELECT variant_id FROM variants")}
    facts["s19cMirror"] = {"rows": sum(len(v) for v in mirror.values()), "headKeywords": carried}
    report.check("V85-keyword-mirror", "variant_keywords equals the keyword IDs of every variant's head set", not mirror_problems and not orphans,
                 [], mirror_problems[:20] + [hexid(v) for v in list(orphans)[:5]])

    # ---- V86 descriptive steps -------------------------------------------------------------
    revisions = {revision: (variant, parent, command, digest)
                 for revision, variant, parent, command, digest in rows(
                     "SELECT revision_id, variant_id, parent_revision, command_id, descriptive_hash FROM revisions")}
    step_problems = []
    descriptive_steps = 0
    sidecar_variants = set()
    if rows("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'sidecar_reads'"):
        sidecar_variants = {bytes(variant) for (variant,) in rows("SELECT variant_id FROM sidecar_reads")}
    patches = {}
    for event, action, before, after, command in rows(
            "SELECT event_id, action, before_revision, after_revision, command_id FROM history_events"):
        eid = hexid(event)
        new = revisions.get(after)
        if action == "import":
            # Batch B1-I: an import baseline carries field values only when the import read them from a source of its
            # own: a Lightroom catalog (S23b, its `lightroom.*` window command) or an XMP sidecar (S22b, B1-H decision 9:
            # title, caption, creator and copyright). A file's embedded values are never stored (S19c).
            if new is not None and new[3] is not None and sets.get(new[3], ({}, []))[0]:
                kind = commands.get(command, (None, None))[1] or ""
                from_sidecar = new[0] in sidecar_variants
                if not (kind.startswith("lightroom.") or from_sidecar):
                    step_problems.append({"event": eid, "problem": "an import baseline carries field values"})
            continue
        if action not in ("edit", "recover", "snapshot.apply", "metadata"):
            continue
        old = revisions.get(before)
        if old is None or new is None:
            continue  # V46 reports it
        kind = commands.get(command, (None, None))[1]
        if kind not in STEP_KINDS:
            if new[3] != old[3]:
                step_problems.append({"event": eid, "problem": f"{action} ({kind}) did not copy the base's descriptive set"})
            continue
        descriptive_steps += 1
        if command not in patches:
            try:
                patches[command] = parse_patch(catalog_history_checks.strict_json(commands[command][2])["patch"])
            except (catalog_history_checks.RecipeError, ValueError, KeyError, TypeError) as error:
                patches[command] = error
        patch = patches[command]
        if isinstance(patch, Exception):
            step_problems.append({"event": eid, "problem": f"the command's patch is unreadable: {patch}"})
            continue
        base_fields, base_keywords = sets.get(old[3], ({}, [])) if old[3] is not None else ({}, [])
        expected = set_hash(*apply_patch(base_fields, base_keywords, patch))
        if new[3] != expected or new[3] == old[3]:
            step_problems.append({"event": eid, "problem": "the new set is not the base's set with the command's patch applied"})
        if kind == "keyword.delete" and (patch["set"] or patch["clear"] or patch["addKeywords"]):
            step_problems.append({"event": eid, "problem": "a keyword delete changed more than keywords"})
    for batch, info in batches.items():
        if info["kind"] != "descriptive.set" or info["role"] != "apply":
            continue
        first = by_sequence.get(info["first"])
        try:
            text = catalog_history_checks.strict_json(first[2])["patch"]
            parse_patch(text)
        except (catalog_history_checks.RecipeError, ValueError, KeyError, TypeError) as error:
            step_problems.append({"batch": hexid(batch), "problem": f"first chunk patch: {error}"})
            continue
        raw = text.encode("utf-8")
        value = text if len(raw) <= 4096 else '{"sha256":"%s","v":1}' % hashlib.sha256(raw).hexdigest()
        if info["value"] != value:
            step_problems.append({"batch": hexid(batch), "problem": "the batch value does not name its patch"})
    facts["s19cDescriptiveSteps"] = descriptive_steps
    report.check("V86-descriptive-copied", "non-descriptive steps copy the base's descriptive set; a descriptive step's set is its base's "
                 "with the command's patch applied; batch values name their patch; import baselines carry no fields",
                 not step_problems, [], step_problems[:20])

    # ---- V96 organization-only commands ----------------------------------------------------
    organization_problems = []
    organization = 0
    definition_only = {batch for (batch,) in rows("SELECT batch_id FROM definition_ops WHERE photo_targets = 0")}
    definition_commands = {command for (command,) in rows("SELECT command_id FROM definition_ops WHERE photo_targets = 0")}
    for command, (sequence, kind, _, _) in commands.items():
        if kind not in TEMPLATE_KINDS and command not in definition_commands:
            continue
        organization += 1
        made = rows("SELECT (SELECT count(*) FROM revisions WHERE command_id = ?), (SELECT count(*) FROM history_events WHERE command_id = ?), "
                    "(SELECT count(*) FROM batch_items WHERE command_id = ?)", command, command, command)[0]
        if made != (0, 0, 0):
            organization_problems.append({"command": hexid(command), "kind": kind, "revisionsEventsItems": list(made)})
    for batch in definition_only:
        if item_counts.get(batch, 0):
            organization_problems.append({"batch": hexid(batch), "problem": "a definition-only batch has items"})
    facts["s19cOrganizationCommands"] = organization
    report.check("V96-organization-only", "keyword definition commands without photo targets and template commands created no revision, "
                 "no history event and no batch item (no recipe hash can change)", not organization_problems, [], organization_problems[:20])
