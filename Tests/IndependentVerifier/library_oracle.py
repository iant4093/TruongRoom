#!/usr/bin/env python3
"""V94: the independent oracle of the Library filter and sort (S19a; S19 brief sections 2.6, 4, 6.4).

It reads a catalog read-only with python's sqlite3, evaluates a filter rule (format version 1)
and a sort order **in Python**, and prints the ordered variant IDs' count and digest. The app
shows the same facts as accessibility values (`library.photoCount`, `library.totalCount`,
`library.displayedDigest`); the real-use scenarios compare the two after every filter or sort
change. Nothing here is shared with the app: the SQL below only fetches columns (no WHERE on
rule values, no ORDER BY), and the rule and order semantics are written from the brief:

  rule    {"match":"all"|"any"|"none","rules":[...],"v":1}; a rule is {"field","op","value"} or
          {"group":{"match","rules"}}; depth <= 4, <= 64 rules, <= 64 KiB
  fields  pick ==; rating ==,>=,<=; colorLabel in; edited ==; availability in; fileType in;
          camera/lens ==,in,empty; iso/focalLength/captureTime between;
          text contains/startsWith over scope of camera, filename, lens, title, caption, keywords;
          keyword anyOf,allOf,noneOf (a list of keyword IDs), empty (a boolean; notEmpty true = empty false)
  keyword a photo has a keyword when its head's descriptive set names that keyword or a keyword
          inside it, through live keywords only (S19c; read from the head sets, never from the
          app's `variant_keywords` mirror); a tombstoned keyword is had by no photo
  title   (and caption) the head's descriptive set value when the set names the field (an explicitly
          empty value included), else the value the file declared at import (assets.metadata); the
          text scope `keywords` matches the names of the keywords the photo has (S19c)
          text contains/startsWith over scope of camera, filename, lens; virtualCopy == (S20c)
  edited  the head recipe hash differs from the baseline's: variants.baseline_revision when that
          column exists (S20c), else the variant's first revision (lowest sequence)
  text    ASCII letters fold, everything else is exact (the app documents SQLite's lower()), up to
          canonical equivalence: a value matches when it matches the NFC or the NFD form of the user
          text (camera/lens names likewise); names in one `in` list are distinct up to equivalence
  type    by the ImageIO type identifier recorded at import: com.adobe.raw-image DNG, public.jpeg
          JPEG, public.heic/heif HEIF, public.tiff TIFF, public.png PNG, anything else RAW
  order   the sort key, then capture time (unknown first), asset ID bytes, creation order
          (variants.created_sequence when it exists), variant ID bytes; descending is the exact
          reverse. File names: ASCII case-insensitive, then exact bytes. Labels: none, red,
          yellow, green, blue, purple. Flags: rejected, unflagged, picked.
  copies  (S20c) virtualCopy == true: the variant names the variant it was copied from
          (variants.copy_of_variant); false: a master
  stacks  (S20c) in `all` and `folder:` sources with no rule, the live members of a stack with at
          least two live members appear together, in stack order (position), at the place of the
          member with the lowest position present (its anchor); a collapsed stack shows only that
          member. Everywhere else (a rule, a collection, the quick collection, the previous
          import) every member shows by itself. `total` stays the source's photo count.
  digest  SHA-256 over the displayed variant IDs, 16 bytes each, in displayed order
  source  (S19b; the app's `library.source` value) `all`; `quick` (the members of the one quick
          collection); `previousImport` (the photos of the newest import job that imported at
          least one); `collection:<uuid>` (a live manual or quick collection's members; a live
          smart collection: whatever its stored rule matches, nothing when the rule is not a
          version 1 rule this oracle evaluates; a live collection set: the distinct photos of
          every live collection and smart collection inside it, at any depth; a deleted
          collection: nothing);
          `folder:<root uuid>:recursive|direct:<relative path>` (primary locations inside the
          folder, by UTF-8 bytes; `direct` only those without a further `/`; an empty path is the
          root folder). Photos removed from the catalog (`removed_variants`) are in no source.
          `total` is the number of photos in the source before the filter.

  library_oracle.py evaluate --package P [--rule JSON|@FILE] [--sort key:asc|desc] [--ids N] [--source S]
  library_oracle.py selftest [--schema Tests/Fixtures/catalog/schema-v11.sql]
Exit status: 0 ok (selftest: PASS), 1 FAIL, 2 usage or an invalid rule.
"""

import argparse
import hashlib
import json
import os
import sqlite3
import sys
import unicodedata
import uuid
from urllib.parse import quote

HERE = os.path.dirname(os.path.abspath(__file__))
# Batch B1-H: a job's photos are the photos it added; a companion it attached to a photo (S19d: also `imported`, with
# that photo's asset and outcome detail `attachedSidecar`) adds none.
NOT_COMPANION = " AND (outcome_detail IS NULL OR outcome_detail <> 'attachedSidecar')"
SORT_KEYS = ("captureTime", "addedOrder", "editOrder", "fileName", "fileType", "rating", "pick", "colorLabel")
LABELS = ("none", "red", "yellow", "green", "blue", "purple")
PICKS = {"rejected": -1, "unflagged": 0, "picked": 1}
AVAILABILITIES = ("available", "offline", "missing", "changed")
FILE_TYPES = ("RAW", "DNG", "JPEG", "HEIF", "TIFF", "PNG")
TYPE_BY_IDENTIFIER = {"com.adobe.raw-image": "DNG", "public.jpeg": "JPEG", "public.heic": "HEIF", "public.heif": "HEIF",
                      "public.tiff": "TIFF", "public.png": "PNG"}
SCOPES = ("camera", "filename", "lens", "title", "caption", "keywords")
RESERVED_FIELDS = ("collection", "folder")
KEYWORD_LIST_OPERATORS = ("anyOf", "allOf", "noneOf")
MAX_BYTES, MAX_DEPTH, MAX_RULES, MAX_TEXT, MAX_LIST = 64 * 1024, 4, 64, 256, 64
CAPTURE_MIN, CAPTURE_MAX = -62_135_596_800_000, 253_402_300_799_999


class RuleError(Exception):
    """kind: malformed, limitExceeded or unsupported (what the app's strict decoder reports)."""

    def __init__(self, kind, reason):
        super().__init__(f"{kind}: {reason}")
        self.kind = kind


# ---- Rule parsing (written from the format's description; independent of the app's decoder) ----

def _no_duplicates(pairs):
    seen = {}
    for key, value in pairs:
        if key in seen:
            raise RuleError("malformed", "duplicate object key")
        seen[key] = value
    return seen


def _reject_constant(name):
    raise RuleError("malformed", "NaN and Infinity are not JSON")


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _is_number(value):
    return (isinstance(value, (int, float)) and not isinstance(value, bool)) and value == value and abs(value) != float("inf")


def _valid_text(value):
    return isinstance(value, str) and 1 <= len(value) <= MAX_TEXT and all(ord(c) >= 0x20 and ord(c) != 0x7F for c in value)


def _tokens(value, allowed, what):
    if not isinstance(value, list) or not 1 <= len(value) <= MAX_LIST:
        raise RuleError("malformed", f"{what} must be a list of 1..{MAX_LIST} values")
    for item in value:
        if not isinstance(item, str) or item not in allowed:
            raise RuleError("malformed", f"{what} holds an unknown value")
    if len(set(value)) != len(value):
        raise RuleError("malformed", f"{what} holds a duplicate")
    return list(value)


def _keys(obj, expected, what):
    if set(obj) != set(expected):
        raise RuleError("malformed", f"{what} has missing or unknown keys")


def _condition(node):
    field, op, value = node["field"], node["op"], node["value"]
    if not isinstance(field, str) or not isinstance(op, str):
        raise RuleError("malformed", "field and op must be strings")

    def operator(allowed):
        if op not in allowed:
            raise RuleError("unsupported", f"unknown operator for {field}")

    if field == "pick":
        operator(("==",))
        if not isinstance(value, str) or value not in PICKS:
            raise RuleError("malformed", "pick value")
    elif field == "rating":
        operator(("==", ">=", "<="))
        if not _is_int(value) or not 0 <= value <= 5:
            raise RuleError("malformed", "rating value")
    elif field == "colorLabel":
        operator(("in",))
        _tokens(value, LABELS, "colorLabel")
    elif field == "edited":
        operator(("==",))
        if not isinstance(value, bool):
            raise RuleError("malformed", "edited value")
    elif field == "virtualCopy":
        operator(("==",))
        if not isinstance(value, bool):
            raise RuleError("malformed", "virtualCopy value")
    elif field == "availability":
        operator(("in",))
        _tokens(value, AVAILABILITIES, "availability")
    elif field == "fileType":
        operator(("in",))
        _tokens(value, FILE_TYPES, "fileType")
    elif field in ("camera", "lens"):
        operator(("==", "in", "empty"))
        if op == "==":
            if not _valid_text(value):
                raise RuleError("malformed", "name text")
        elif op == "in":
            if not isinstance(value, list) or not 1 <= len(value) <= MAX_LIST or not all(_valid_text(v) for v in value) \
                    or len({unicodedata.normalize("NFC", v) for v in value}) != len(value):
                raise RuleError("malformed", "name list")
        elif not isinstance(value, bool):
            raise RuleError("malformed", "empty value")
    elif field in ("iso", "focalLength", "captureTime"):
        if field == "captureTime" and op == "inLast":
            raise RuleError("unsupported", "captureTime inLast is reserved")
        operator(("between",))
        if not isinstance(value, list) or len(value) != 2 or not all(_is_number(v) for v in value):
            raise RuleError("malformed", f"{field} bounds")
        lower, upper = value
        if field == "iso" and not (_is_int(lower) and _is_int(upper) and 0 <= lower <= upper <= 100_000_000):
            raise RuleError("malformed", "iso bounds")
        if field == "focalLength" and not 0 <= lower <= upper <= 100_000:
            raise RuleError("malformed", "focalLength bounds")
        if field == "captureTime" and not (_is_int(lower) and _is_int(upper) and CAPTURE_MIN <= lower <= upper <= CAPTURE_MAX):
            raise RuleError("malformed", "captureTime bounds")
    elif field == "text":
        operator(("contains", "startsWith"))
        if not isinstance(value, dict):
            raise RuleError("malformed", "text value")
        _keys(value, ("scope", "text"), "text value")
        if not _valid_text(value["text"]):
            raise RuleError("malformed", "text")
        scope = value["scope"]
        if not isinstance(scope, list) or not 1 <= len(scope) <= MAX_LIST or not all(isinstance(s, str) for s in scope):
            raise RuleError("malformed", "text scope")
        seen = []
        for name in scope:
            if name not in SCOPES:
                raise RuleError("unsupported", "text scope")
            if name in seen:
                raise RuleError("malformed", "duplicate text scope")
            seen.append(name)
    elif field == "keyword":
        operator(KEYWORD_LIST_OPERATORS + ("empty", "notEmpty"))
        if op in ("empty", "notEmpty"):
            if not isinstance(value, bool) or (op == "notEmpty" and value is not True):
                raise RuleError("malformed", "keyword empty value")
            # `notEmpty true` asks the same question the other way round.
            return {"field": field, "op": "empty", "value": value if op == "empty" else False}
        if not isinstance(value, list) or not 1 <= len(value) <= MAX_LIST or len(set(map(str, value))) != len(value) \
                or not all(isinstance(v, str) and _is_lower_uuid(v) for v in value):
            raise RuleError("malformed", "keyword IDs")
    else:
        raise RuleError("unsupported", "rule field")
    return {"field": field, "op": op, "value": value}


def _is_lower_uuid(text):
    if len(text) != 36:
        return False
    return all((c == "-") if i in (8, 13, 18, 23) else (c in "0123456789abcdef") for i, c in enumerate(text))


def _group(obj, depth, counter):
    if depth > MAX_DEPTH:
        raise RuleError("limitExceeded", f"nested deeper than {MAX_DEPTH}")
    if not isinstance(obj.get("match"), str) or obj["match"] not in ("all", "any", "none"):
        raise RuleError("malformed", "match")
    if not isinstance(obj.get("rules"), list):
        raise RuleError("malformed", "rules")
    rules = []
    for node in obj["rules"]:
        counter[0] += 1
        if counter[0] > MAX_RULES:
            raise RuleError("limitExceeded", f"more than {MAX_RULES} rules")
        if not isinstance(node, dict):
            raise RuleError("malformed", "a rule must be an object")
        if "group" in node:
            _keys(node, ("group",), "group rule")
            if not isinstance(node["group"], dict):
                raise RuleError("malformed", "group")
            _keys(node["group"], ("match", "rules"), "group")
            rules.append({"group": _group(node["group"], depth + 1, counter)})
        elif "unsupported" in node:
            raise RuleError("unsupported", "a criterion this build cannot evaluate")
        else:
            _keys(node, ("field", "op", "value"), "rule")
            rules.append(_condition(node))
    return {"match": obj["match"], "rules": rules}


def parse_rule(data):
    """bytes or str -> the validated rule tree. Raises RuleError."""
    raw = data.encode("utf-8") if isinstance(data, str) else data
    if len(raw) > MAX_BYTES:
        raise RuleError("limitExceeded", "more than 64 KiB")
    try:
        text = raw.decode("utf-8")
        if text.startswith("﻿"):
            raise RuleError("malformed", "byte order mark")
        document = json.loads(text, object_pairs_hook=_no_duplicates, parse_constant=_reject_constant)
    except RuleError:
        raise
    except RecursionError:
        raise RuleError("limitExceeded", "nesting")
    except (ValueError, UnicodeDecodeError):
        raise RuleError("malformed", "not strict JSON")
    if not isinstance(document, dict):
        raise RuleError("malformed", "a rule must be an object")
    version = document.get("v")
    if not _is_int(version) or version < 1:
        raise RuleError("malformed", "version")
    if version != 1:
        raise RuleError("unsupported", f"version {version}")
    _keys(document, ("match", "rules", "v"), "rule")
    return _group(document, 1, [0])


# ---- Catalog facts (columns only) ------------------------------------------------------------

def open_catalog(package):
    database = os.path.join(package, "catalog.sqlite")
    return sqlite3.connect("file:" + quote(database) + "?mode=ro", uri=True)


def load_rows(connection):
    """One dict per variant with the facts rules and sorts read. No rule logic in SQL."""
    variant_columns = {row[1] for row in connection.execute("PRAGMA table_info(variants)")}
    revision_columns = {row[1] for row in connection.execute("PRAGMA table_info(revisions)")}
    has_metadata = {"pick", "rating", "color_label"} <= revision_columns
    revisions = {}
    first = {}
    had = _keywords_had(connection, revision_columns)
    fields_at, keyword_names = _descriptive_fields(connection, revision_columns)
    select = "SELECT revision_id, variant_id, sequence, recipe_hash" + (", pick, rating, color_label" if has_metadata else "") + " FROM revisions"
    for record in connection.execute(select):
        revision, variant, sequence, recipe_hash = record[:4]
        state = record[4:] if has_metadata else (0, 0, "none")
        revisions[revision] = (variant, sequence, recipe_hash, state)
        if variant not in first or sequence < first[variant][0]:
            first[variant] = (sequence, recipe_hash)
    assets = {asset: (capture, metadata) for asset, capture, metadata in connection.execute("SELECT asset_id, capture_time, metadata FROM assets")}
    locations = {asset: (path, availability, root) for asset, path, availability, root in
                 connection.execute("SELECT asset_id, relative_path, availability, root_id FROM asset_locations WHERE is_primary = 1")}
    tables = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    # S19b: photos removed from the catalog (tombstones) are in no source.
    removed = {bytes(variant) for (variant,) in connection.execute("SELECT variant_id FROM removed_variants")} if "removed_variants" in tables else set()
    extra = (", baseline_revision" if "baseline_revision" in variant_columns else ", NULL") + \
            (", created_sequence" if "created_sequence" in variant_columns else ", NULL") + \
            (", copy_of_variant" if "copy_of_variant" in variant_columns else ", NULL")
    rows = []
    for variant, asset, head, baseline, created, copy_of in connection.execute("SELECT variant_id, asset_id, head_revision" + extra + " FROM variants"):
        capture, metadata_blob = assets[asset]
        try:
            metadata = json.loads(metadata_blob)
            if not isinstance(metadata, dict):
                metadata = {}
        except (ValueError, TypeError):
            metadata = {}
        path, availability, root = locations.get(asset, (None, None, None))
        if bytes(variant) in removed:
            continue
        head_variant, head_sequence, head_hash, (pick, rating, label) = revisions[head]
        if "baseline_revision" in variant_columns and baseline is not None:
            baseline_hash = revisions[baseline][2]
        else:
            baseline_hash = first[variant][1]
        model, make = metadata.get("model"), metadata.get("make")
        rows.append({
            "variant": bytes(variant), "asset": bytes(asset), "captureTime": capture,
            "camera": model if isinstance(model, str) else (make if isinstance(make, str) else None),
            "lens": metadata.get("lensModel") if isinstance(metadata.get("lensModel"), str) else None,
            "iso": metadata.get("iso") if _is_number(metadata.get("iso")) else None,
            "focalLength": metadata.get("focalLength") if _is_number(metadata.get("focalLength")) else None,
            "fileType": TYPE_BY_IDENTIFIER.get(metadata.get("typeIdentifier"), "RAW"),
            "fileName": path.rsplit("/", 1)[-1] if path is not None else None,
            "availability": availability, "pick": pick, "rating": rating, "label": label,
            "edited": bytes(head_hash) != bytes(baseline_hash), "headSequence": head_sequence,
            "addedSequence": created if "created_sequence" in variant_columns and created is not None else first[variant][0],
            "created": created if "created_sequence" in variant_columns else None,
            "root": bytes(root) if root is not None else None, "path": path,
            "keywords": had.get(bytes(head), frozenset()),
            "title": _effective(fields_at.get(bytes(head), {}), metadata, "title"),
            "caption": _effective(fields_at.get(bytes(head), {}), metadata, "caption"),
            "keywordNames": sorted(keyword_names[k] for k in had.get(bytes(head), frozenset()) if k in keyword_names),
            "virtualCopy": copy_of is not None,
        })
    return rows


# ---- Sources (S19b) ------------------------------------------------------------------------

def source_rows(connection, rows, source):
    """The rows of a source before any filter (written from the brief, section 2.3 and 3.2)."""
    source = source or "all"
    if source == "all":
        return rows
    tables = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}

    def members(collection):
        return {bytes(v) for (v,) in connection.execute("SELECT variant_id FROM collection_members WHERE collection_id = ?", (collection,))}

    if source == "quick":
        if "collections" not in tables:
            return []
        found = connection.execute("SELECT collection_id FROM collections WHERE kind = 'quick'").fetchone()
        if found is None:
            return []
        inside = members(found[0])
        return [row for row in rows if row["variant"] in inside]
    if source == "previousImport":
        job = None
        for job_id, in connection.execute("SELECT job_id FROM jobs WHERE kind = 'import' ORDER BY enqueue_sequence DESC"):
            if connection.execute("SELECT count(*) FROM import_items WHERE job_id = ? AND state = 'imported'" + NOT_COMPANION,
                                  (job_id,)).fetchone()[0]:
                job = job_id
                break
        if job is None:
            return []
        assets = {bytes(a) for (a,) in connection.execute(
            "SELECT asset_id FROM import_items WHERE job_id = ? AND state = 'imported'" + NOT_COMPANION, (job,))}
        return [row for row in rows if row["asset"] in assets]
    if source.startswith("collection:"):
        if "collections" not in tables:
            return []
        try:
            collection = uuid.UUID(source[len("collection:"):]).bytes
        except ValueError:
            raise ValueError("collection source needs a UUID")
        found = connection.execute("SELECT kind, rule, deleted_sequence FROM collections WHERE collection_id = ?", (collection,)).fetchone()
        if found is None or found[2] is not None:
            return []
        if found[0] == "set":
            # A collection set shows the union of everything live inside it, at any depth.
            inside, rules, seen, waiting = set(), [], {collection}, [collection]
            while waiting:
                parent = waiting.pop()
                for child, kind, rule in connection.execute(
                        "SELECT collection_id, kind, rule FROM collections WHERE parent_id = ? AND deleted_sequence IS NULL", (parent,)).fetchall():
                    child = bytes(child)
                    if child in seen:
                        continue
                    seen.add(child)
                    if kind == "set":
                        waiting.append(child)
                    elif kind == "manual":
                        inside |= members(child)
                    elif kind == "smart":
                        try:
                            rules.append(parse_rule(bytes(rule)))
                        except RuleError:
                            pass
            return [row for row in rows if row["variant"] in inside or any(matches(rule, row) for rule in rules)]
        if found[0] == "smart":
            try:
                smart = parse_rule(bytes(found[1]))
            except RuleError:
                return []
            return [row for row in rows if matches(smart, row)]
        inside = members(collection)
        return [row for row in rows if row["variant"] in inside]
    if source.startswith("folder:"):
        parts = source.split(":", 3)
        if len(parts) != 4 or parts[2] not in ("recursive", "direct"):
            raise ValueError("folder source is folder:<root uuid>:recursive|direct:<relative path>")
        root = uuid.UUID(parts[1]).bytes
        folder = parts[3].encode("utf-8")
        prefix = folder + b"/" if folder else b""
        kept = []
        for row in rows:
            if row["root"] != root or row["path"] is None:
                continue
            path = row["path"].encode("utf-8")
            if not path.startswith(prefix):
                continue
            if parts[2] == "direct" and b"/" in path[len(prefix):]:
                continue
            kept.append(row)
        return kept
    raise ValueError("unknown source")


def _keywords_had(connection, revision_columns):
    """{revision: the keyword IDs (text) a photo at that revision has}: the IDs its descriptive set names
    that are live, and every keyword above them while the chain stays live. Empty before schema 9."""
    tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "descriptive_hash" not in revision_columns or not {"keywords", "descriptive_sets"} <= tables:
        return {}
    parents = {}
    for keyword, parent, deleted in connection.execute("SELECT keyword_id, parent_id, deleted_sequence FROM keywords"):
        if deleted is None:
            parents[str(uuid.UUID(bytes=keyword))] = str(uuid.UUID(bytes=parent)) if parent is not None else None
    sets = {}
    for digest, body in connection.execute("SELECT descriptive_hash, body FROM descriptive_sets"):
        try:
            named = json.loads(body).get("keywords", [])
        except (ValueError, AttributeError):
            named = []
        had = set()
        for keyword in named:
            current, steps = keyword, 0
            # Up through live keywords only; a tombstone ends the chain (and is itself not had).
            while current in parents and current not in had and steps <= 64:
                had.add(current)
                current, steps = parents[current], steps + 1
        sets[bytes(digest)] = frozenset(had)
    return {bytes(revision): sets.get(bytes(digest), frozenset())
            for revision, digest in connection.execute("SELECT revision_id, descriptive_hash FROM revisions WHERE descriptive_hash IS NOT NULL")}


def _descriptive_fields(connection, revision_columns):
    """({revision: {field: value}} of the descriptive sets heads name, {keyword ID text: name} of the live
    keywords). Empty before schema 9."""
    tables = {row[0] for row in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "descriptive_hash" not in revision_columns or not {"keywords", "descriptive_sets"} <= tables:
        return {}, {}
    names = {str(uuid.UUID(bytes=keyword)): name
             for keyword, name in connection.execute("SELECT keyword_id, name FROM keywords WHERE deleted_sequence IS NULL")}
    sets = {}
    for digest, body in connection.execute("SELECT descriptive_hash, body FROM descriptive_sets"):
        try:
            fields = json.loads(body).get("fields", {})
        except (ValueError, AttributeError):
            fields = {}
        sets[bytes(digest)] = {name: entry["value"] for name, entry in fields.items()
                               if isinstance(entry, dict) and isinstance(entry.get("value"), str)} if isinstance(fields, dict) else {}
    fields_at = {bytes(revision): sets.get(bytes(digest), {})
                 for revision, digest in connection.execute("SELECT revision_id, descriptive_hash FROM revisions WHERE descriptive_hash IS NOT NULL")}
    return fields_at, names


def _effective(fields, metadata, name):
    """What the Metadata panel shows: the catalog's value (possibly explicitly empty), else the file's."""
    if name in fields:
        return fields[name]
    value = metadata.get(name)
    return value if isinstance(value, str) else None


# ---- Evaluation --------------------------------------------------------------------------------

def forms(text):
    """The NFC and the NFD form of a user text (canonically equivalent spellings match)."""
    return [unicodedata.normalize("NFC", text), unicodedata.normalize("NFD", text)]


def ascii_lower(text):
    return bytes(b + 32 if 0x41 <= b <= 0x5A else b for b in text.encode("utf-8"))


def _matches_condition(rule, row):
    field, op, value = rule["field"], rule["op"], rule["value"]
    if field == "pick":
        return row["pick"] == PICKS[value]
    if field == "rating":
        return {"==": row["rating"] == value, ">=": row["rating"] >= value, "<=": row["rating"] <= value}[op]
    if field == "colorLabel":
        return row["label"] in value
    if field == "edited":
        return row["edited"] == value
    if field == "virtualCopy":
        return row["virtualCopy"] == value
    if field == "availability":
        return row["availability"] in value
    if field == "fileType":
        return row["fileType"] in value
    if field in ("camera", "lens"):
        actual = row[field]
        if op == "empty":
            return (actual is None) == value
        if actual is None:
            return False
        candidates = [form for candidate in ([value] if op == "==" else value) for form in forms(candidate)]
        return any(actual.encode("utf-8") == candidate.encode("utf-8") for candidate in candidates)
    if field in ("iso", "focalLength", "captureTime"):
        actual = row[field]
        return actual is not None and value[0] <= actual <= value[1]
    if field == "text":
        needles = [ascii_lower(form) for form in forms(value["text"])]
        for scope in value["scope"]:
            if scope == "keywords":
                candidates = row["keywordNames"]
            else:
                actual = row["fileName"] if scope == "filename" else row[scope]
                candidates = [] if actual is None else [actual]
            for actual in candidates:
                for needle in needles:
                    position = ascii_lower(actual).find(needle)
                    if position == 0 or (op == "contains" and position > 0):
                        return True
        return False
    if field == "keyword":
        had = row["keywords"]
        if op == "empty":
            return (not had) == value
        if op == "anyOf":
            return any(keyword in had for keyword in value)
        if op == "allOf":
            return all(keyword in had for keyword in value)
        return not any(keyword in had for keyword in value)
    raise RuleError("unsupported", field)


def matches(rule, row):
    results = [matches(node["group"], row) if "group" in node else _matches_condition(node, row) for node in rule["rules"]]
    if rule["match"] == "all":
        return all(results)
    if rule["match"] == "any":
        return any(results)
    return not any(results)


def _nullable(value):
    """Unknown (None) sorts before every value."""
    return (0, 0) if value is None else (1, value)


def sort_key(key):
    def tie(row):
        created = (row["created"],) if row["created"] is not None else ()
        return (_nullable(row["captureTime"]), row["asset"]) + created + (row["variant"],)

    def leading(row):
        if key == "captureTime":
            return ()
        if key == "addedOrder":
            return (row["addedSequence"],)
        if key == "editOrder":
            return (row["headSequence"],)
        if key == "fileName":
            name = row["fileName"]
            return (_nullable(None if name is None else ascii_lower(name)), _nullable(None if name is None else name.encode("utf-8")))
        if key == "fileType":
            return (row["fileType"].encode("utf-8"),)
        if key == "rating":
            return (row["rating"],)
        if key == "pick":
            return (row["pick"],)
        if key == "colorLabel":
            return (LABELS.index(row["label"]),)
        raise ValueError(key)

    return lambda row: leading(row) + tie(row)


def parse_sort(text):
    key, _, direction = (text or "captureTime:asc").partition(":")
    if key not in SORT_KEYS or direction not in ("asc", "desc"):
        raise ValueError("sort must be <key>:asc|desc with key in " + ",".join(SORT_KEYS))
    return key, direction == "asc"


def displayed(rows, rule, sort):
    """The ordered variant IDs (bytes) a request displays."""
    key, ascending = parse_sort(sort) if isinstance(sort, str) or sort is None else sort
    kept = [row for row in rows if rule is None or matches(rule, row)]
    kept.sort(key=sort_key(key))
    ids = [row["variant"] for row in kept]
    return ids if ascending else ids[::-1]


def digest(ids):
    return hashlib.sha256(b"".join(ids)).hexdigest()


def stack_members(connection):
    """{variant: (stack, position, collapsed)} for the live members of stacks with ≥2 live members."""
    tables = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "stack_members" not in tables:
        return {}
    removed = {bytes(v) for (v,) in connection.execute("SELECT variant_id FROM removed_variants")} if "removed_variants" in tables else set()
    collapsed = {bytes(s): c == 1 for s, c in connection.execute("SELECT stack_id, collapsed FROM stacks")}
    by_stack = {}
    for stack, variant, position in connection.execute("SELECT stack_id, variant_id, position FROM stack_members"):
        if bytes(variant) not in removed:
            by_stack.setdefault(bytes(stack), []).append((bytes(variant), position))
    members = {}
    for stack, entries in by_stack.items():
        if len(entries) >= 2:
            for variant, position in entries:
                members[variant] = (stack, position, collapsed.get(stack, True))
    return members


def arrange(ids, members):
    """The stack display rule: each stack at its anchor (lowest position present), in stack order;
    a collapsed stack by its anchor alone."""
    groups = {}
    for variant in ids:
        if variant in members:
            stack, position, _ = members[variant]
            groups.setdefault(stack, []).append((position, variant))
    for stack in groups:
        groups[stack].sort()
    out = []
    for variant in ids:
        if variant not in members:
            out.append(variant)
            continue
        stack, _, collapsed = members[variant]
        group = groups[stack]
        if group[0][1] != variant:
            continue
        out.extend([group[0][1]] if collapsed else [member for _, member in group])
    return out


def evaluate(package, rule_text, sort, ids_limit=0, source="all"):
    rule = parse_rule(rule_text) if rule_text else None
    connection = open_catalog(package)
    try:
        rows = source_rows(connection, load_rows(connection), source)
        groups = stack_members(connection) if rule is None and ((source or "all") == "all" or (source or "").startswith("folder:")) else {}
    finally:
        connection.close()
    ids = arrange(displayed(rows, rule, sort), groups)
    result = {"count": len(ids), "total": len(rows), "digest": digest(ids), "sort": sort or "captureTime:asc", "filtered": rule is not None,
              "source": source or "all"}
    if ids_limit:
        result["ids"] = [str(uuid.UUID(bytes=value)) for value in ids[:ids_limit]]
    return result


# ---- Self-test: hand-computed expectations on a tiny catalog built from the golden schema -------

def _selftest_database(schema_path):
    connection = sqlite3.connect(":memory:")
    statements, current = [], []
    with open(schema_path, encoding="utf-8") as handle:
        for line in handle:
            if line.startswith("-- object:"):
                if current:
                    statements.append("".join(current))
                current = [line]
            elif not line.startswith("--"):
                current.append(line)
    if current:
        statements.append("".join(current))
    for kind in ("table", "index", "trigger"):
        for statement in statements:
            header, _, body = statement.partition("\n")
            if header.startswith("-- object: " + kind) and body.strip():
                connection.executescript(body)
    root = bytes([9] * 16)
    connection.execute("INSERT INTO source_roots VALUES(?,?,?,?,?,?,?)", (root, "addSource", b"b", 1, None, "source", 1))
    # (name, capture, model, make, lens, iso, focal, type, availability, [(pick, rating, label, edited)] head state)
    photos = [
        ("b/IMG_0002.CR3", 2000, "Canon EOS R7", "Canon", "RF100", 100, 100, "com.canon.cr3-raw-image", "available", (1, 3, "red", False)),
        ("a/img_0001.cr3", 2000, "Canon EOS R7", "Canon", None, 3200, 35.5, "com.canon.cr3-raw-image", "offline", (0, 5, "none", True)),
        ("a/DSC0003.NEF", None, None, "NIKON", "Z 24-70", None, None, "com.nikon.raw-image", "available", (-1, 0, "blue", False)),
        ("c/Photo 4.dng", 1000, None, None, None, 400, 18, "com.adobe.raw-image", "missing", (0, 0, "none", False)),
    ]
    sequence = 0
    ids = []
    for index, (path, capture, model, make, lens, iso, focal, kind, availability, state) in enumerate(photos):
        asset, variant = bytes([index + 1] * 16), bytes([0x10 * (4 - index)] * 16)
        metadata = {k: v for k, v in {"v": 1, "model": model, "make": make, "lensModel": lens, "iso": iso, "focalLength": focal,
                                      "typeIdentifier": kind}.items() if v is not None}
        # S19c: photo 2 declares a title, photo 3 a caption its catalog value hides (explicitly empty).
        metadata.update({1: {"v": 2, "title": "File Title"}, 2: {"v": 2, "caption": "Harbor at dusk"}}.get(index, {}))
        connection.execute("INSERT INTO assets VALUES(?,?,?,?,?,?,?,?)",
                           (asset, None, 10, 10, 10, 1, capture, json.dumps(metadata, sort_keys=True).encode()))
        baseline = bytes([0xA0 + index] * 16)
        connection.execute("INSERT INTO variants(variant_id, asset_id, head_revision, generation, label) VALUES(?,?,?,?,?)",
                           (variant, asset, baseline, 0, "Master"))
        sequence += 1
        command = bytes([0xC0 + sequence] * 16)
        connection.execute("INSERT INTO commands VALUES(?,?,?,?,?)", (command, sequence, "import.register", b"{}", b"{}"))
        base_hash = hashlib.sha256(b"baseline %d" % index).digest()
        connection.execute("INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, "
                           "recipe, recipe_hash, pick, rating, color_label) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                           (baseline, variant, None, command, sequence, 1, 1, b"{}", base_hash, 0, 0, "none"))
        connection.execute("INSERT INTO asset_locations VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                           (bytes([0xE0 + index] * 16), asset, root, path, hashlib.sha256(path.encode()).digest(), None, 10, 1,
                            hashlib.sha256(b"content %d" % index).digest(), sequence, availability, 1))
        ids.append(variant)
    # S19c (schema 9; dispatched as 10): Places > Japan > Kyoto, Travel and a tombstone; photo 1 carries Kyoto, photo 2
    # Travel, photo 3 Kyoto, Travel and the tombstone, photo 4 nothing.
    descriptive = "descriptive_hash" in {row[1] for row in connection.execute("PRAGMA table_info(revisions)")}
    set_of = {}
    if descriptive:
        for keyword, parent, name, deleted in ((SELFTEST_KEYWORDS["places"], None, "Places", None),
                                               (SELFTEST_KEYWORDS["japan"], SELFTEST_KEYWORDS["places"], "Japan", None),
                                               (SELFTEST_KEYWORDS["kyoto"], SELFTEST_KEYWORDS["japan"], "Kyoto", None),
                                               (SELFTEST_KEYWORDS["travel"], None, "Travel", None),
                                               (SELFTEST_KEYWORDS["dead"], None, "Dead", 9)):
            connection.execute("INSERT INTO keywords(keyword_id, parent_id, name, lookup, created_sequence, deleted_sequence) VALUES(?,?,?,?,1,?)",
                               (uuid.UUID(keyword).bytes, uuid.UUID(parent).bytes if parent else None, name, name.lower(), deleted))
        fields_of = {0: {"title": {"value": "Kyoto trip"}}, 2: {"caption": {"value": ""}}}
        for index, names in ((0, ["kyoto"]), (1, ["travel"]), (2, ["kyoto", "travel", "dead"])):
            body = json.dumps({"fields": fields_of.get(index, {}), "keywords": sorted(SELFTEST_KEYWORDS[name] for name in names), "v": 1},
                              sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
            set_of[index] = hashlib.sha256(body).digest()
            connection.execute("INSERT INTO descriptive_sets VALUES(?,?,1)", (set_of[index], body))
    # Heads, in this order: photo 3 (index 2), photo 1 (index 0), photo 2 (index 1); photo 4 keeps its baseline.
    for index in (2, 0, 1):
        pick, rating, label, edited = photos[index][9]
        sequence += 1
        command, head = bytes([0xC0 + sequence] * 16), bytes([0xB0 + index] * 16)
        connection.execute("INSERT INTO commands VALUES(?,?,?,?,?)", (command, sequence, "metadata.set", b"{}", b"{}"))
        recipe_hash = hashlib.sha256((b"edited %d" if edited else b"baseline %d") % index).digest()
        connection.execute("INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, "
                           "recipe, recipe_hash, pick, rating, color_label" + (", descriptive_hash" if descriptive else "") + ") "
                           "VALUES(?,?,?,?,?,?,?,?,?,?,?,?" + (",?" if descriptive else "") + ")",
                           (head, ids[index], bytes([0xA0 + index] * 16), command, sequence, 1, 1, b"{}", recipe_hash, pick, rating, label)
                           + ((set_of[index],) if descriptive else ()))
        connection.execute("UPDATE variants SET head_revision = ?, generation = 1 WHERE variant_id = ?", (head, ids[index]))
    if "created_sequence" in {row[1] for row in connection.execute("PRAGMA table_info(variants)")}:
        # Schema 11: what the v11 migration's backfill (and import) records for masters.
        connection.execute("UPDATE variants SET created_sequence = (SELECT min(r.sequence) FROM revisions r WHERE r.variant_id = variants.variant_id), "
                           "baseline_revision = (SELECT r.revision_id FROM revisions r WHERE r.variant_id = variants.variant_id "
                           "AND r.parent_revision IS NULL)")
    connection.commit()
    return connection, ids


def _selftest_add_photo(connection, index, path, capture, lens):
    """One more photo (head = its baseline) in a self-test catalog; returns its variant ID."""
    root = bytes([9] * 16)
    asset, variant = bytes([0x60 + index] * 16), bytes([0x70 + index] * 16)
    metadata = {"v": 1, "model": "Canon EOS R7", "lensModel": lens, "typeIdentifier": "com.canon.cr3-raw-image"}
    connection.execute("INSERT INTO assets VALUES(?,?,?,?,?,?,?,?)",
                       (asset, None, 10, 10, 10, 1, capture, json.dumps(metadata, sort_keys=True, ensure_ascii=False).encode()))
    baseline = bytes([0x80 + index] * 16)
    # Rehearsal: named columns (S20c adds variants columns with defaults).
    connection.execute("INSERT INTO variants(variant_id, asset_id, head_revision, generation, label) VALUES(?,?,?,?,?)",
                       (variant, asset, baseline, 0, "Master"))
    sequence = connection.execute("SELECT max(sequence) FROM commands").fetchone()[0] + 1
    command = bytes([0x90 + index] * 16)
    connection.execute("INSERT INTO commands VALUES(?,?,?,?,?)", (command, sequence, "import.register", b"{}", b"{}"))
    connection.execute("INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, "
                       "recipe, recipe_hash, pick, rating, color_label) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                       (baseline, variant, None, command, sequence, 1, 1, b"{}", hashlib.sha256(b"extra %d" % index).digest(), 0, 0, "none"))
    connection.execute("INSERT INTO asset_locations VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                       (bytes([0xD0 + index] * 16), asset, root, path, hashlib.sha256(path.encode()).digest(), None, 10, 1,
                        hashlib.sha256(b"extra content %d" % index).digest(), sequence, "available", 1))
    connection.commit()
    return variant


def _selftest_variants(connection, ids):
    """S20c copies and stacks on the same four photos, with hand-computed expectations. Skipped on a
    schema without stacks (before v10, S20c). Runs before the source checks and removes what it adds."""
    tables = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "stack_members" not in tables:
        return []
    one, two, three, four = ids  # all photographs, captureTime:asc: three, four, one, two
    failures = []
    for sequence, variant in enumerate(ids, start=1):
        connection.execute("UPDATE variants SET created_sequence = ? WHERE variant_id = ?", (sequence, variant))
    copy, command, revision = bytes([0x05] * 16), bytes([0xCE] * 16), bytes([0xA9] * 16)
    connection.execute("INSERT INTO commands VALUES(?,?,?,?,?)", (command, 50, "variant.createCopy", b"{}", b"{}"))
    connection.execute("INSERT INTO variants(variant_id, asset_id, head_revision, generation, label, created_sequence, copy_of_variant) "
                       "VALUES(?,?,?,?,?,?,?)", (copy, bytes([1] * 16), revision, 0, "Copy 1", 50, one))
    connection.execute("INSERT INTO revisions(revision_id, variant_id, parent_revision, command_id, sequence, graph_version, recipe_version, "
                       "recipe, recipe_hash, pick, rating, color_label) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                       (revision, copy, None, command, 50, 1, 1, b"{}", hashlib.sha256(b"copy").digest(), 0, 3, "red"))
    stack = bytes([0x5A] * 16)
    connection.execute("INSERT INTO stacks VALUES(?,?,?,?,?)", (stack, "folder", b"", 1, 51))
    connection.execute("INSERT INTO stack_members VALUES(?,?,?,?)", (stack, b"", two, 0))
    connection.execute("INSERT INTO stack_members VALUES(?,?,?,?)", (stack, b"", three, 1))
    connection.commit()

    def expect(name, expected, rule=None, source="all"):
        package_rows = source_rows(connection, load_rows(connection), source)
        groups = stack_members(connection) if rule is None and (source == "all" or source.startswith("folder:")) else {}
        actual = arrange(displayed(package_rows, parse_rule(json.dumps(rule)) if rule else None, "captureTime:asc"), groups)
        if actual != expected:
            failures.append("variants " + name)

    everything = {"v": 1, "match": "all", "rules": [{"field": "rating", "op": ">=", "value": 0}]}
    expect("a collapsed stack shows its top at its place; the copy follows its master", [four, one, copy, two])
    expect("a filter shows stacks flat", [three, four, one, copy, two], everything)
    expect("virtual copies only", [copy], {"v": 1, "match": "all", "rules": [{"field": "virtualCopy", "op": "==", "value": True}]})
    expect("masters only", [three, four, one, two], {"v": 1, "match": "all", "rules": [{"field": "virtualCopy", "op": "==", "value": False}]})
    connection.execute("UPDATE stacks SET collapsed = 0")
    connection.commit()
    expect("an expanded stack shows its members together at the top's place", [four, one, copy, two, three])
    # Leave the four photos as the source checks expect them.
    for sql, values in (("DELETE FROM stack_members", ()), ("DELETE FROM stacks", ()), ("DELETE FROM revisions WHERE revision_id = ?", (revision,)),
                        ("DELETE FROM variants WHERE variant_id = ?", (copy,)), ("DELETE FROM commands WHERE command_id = ?", (command,))):
        connection.execute(sql, values)
    connection.commit()
    return failures


def _selftest_sources(connection, ids):
    """S19b sources on the same four photos, with hand-computed expectations. Skipped on a schema
    without collections (the v7 golden)."""
    tables = {name for (name,) in connection.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "collections" not in tables:
        return []
    one, two, three, four = ids  # paths b/IMG_0002.CR3, a/img_0001.cr3, a/DSC0003.NEF, c/Photo 4.dng
    failures = []
    root = bytes([9] * 16)
    best, smart, quick, a_set, gone = (bytes([0xD0 + n] * 16) for n in range(5))
    inner_set, inner_smart, empty_set, deleted = (bytes([0xD5 + n] * 16) for n in range(4))
    smart_rule = b'{"match":"all","rules":[{"field":"rating","op":">=","value":3}],"v":1}'
    # Rehearsal: S19b used a keyword rule as "newer"; S19c makes keywords evaluable, so a format
    # version 2 rule stands in (still unreadable by this build).
    newer_rule = b'{"match":"all","rules":[{"field":"rating","op":">=","value":3}],"v":2}'
    insert = ("INSERT INTO collections(collection_id, kind, parent_id, name, name_key, rule, rule_version, rule_hash, created_sequence, "
              "deleted_sequence) VALUES(?,?,?,?,?,?,?,?,?,?)")
    connection.execute(insert, (a_set, "set", None, "Trips", "trips", None, None, None, 1, None))
    connection.execute(insert, (best, "manual", a_set, "Best", "best", None, None, None, 1, None))
    connection.execute(insert, (smart, "smart", None, "Three", "three", smart_rule, 1, hashlib.sha256(smart_rule).digest(), 1, None))
    connection.execute(insert, (quick, "quick", None, "Quick Collection", "quick collection", None, None, None, 1, None))
    connection.execute(insert, (gone, "smart", None, "Newer", "newer", newer_rule, 1, hashlib.sha256(newer_rule).digest(), 1, None))
    # Inside the set "Trips": the collection Best, a deleted collection (holding photo two), and a
    # set holding a smart collection (rating >= 3) and a smart collection this oracle cannot read.
    connection.execute(insert, (inner_set, "set", a_set, "Inner", "inner", None, None, None, 1, None))
    connection.execute(insert, (inner_smart, "smart", inner_set, "Inner Three", "inner three", smart_rule, 1, hashlib.sha256(smart_rule).digest(), 1, None))
    connection.execute(insert, (bytes([0xDA] * 16), "smart", inner_set, "Inner Newer", "inner newer", newer_rule, 1,
                                hashlib.sha256(newer_rule).digest(), 1, None))
    connection.execute(insert, (deleted, "manual", a_set, "Deleted", "deleted", None, None, None, 1, 2))
    connection.execute("INSERT INTO collection_members VALUES(?,?,?,?)", (deleted, two, 0, 1))
    connection.execute(insert, (empty_set, "set", None, "Empty", "empty", None, None, None, 1, None))
    for position, variant in enumerate((four, one, three)):
        connection.execute("INSERT INTO collection_members VALUES(?,?,?,?)", (best, variant, position, 1))
    connection.execute("INSERT INTO collection_members VALUES(?,?,?,?)", (quick, two, 0, 1))
    command = bytes([0xCF] * 16)
    connection.execute("INSERT INTO commands VALUES(?,?,?,?,?)", (command, 90, "import.start", b"{}", b"{}"))
    job = bytes([0x77] * 16)
    connection.execute("INSERT INTO jobs(job_id, kind, state, generation, intent, intent_hash, priority, enqueue_sequence, start_command_id, "
                       "error_code, retry_count, discovery_complete) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
                       (job, "import", "completed", 0, b"{}", hashlib.sha256(b"{}").digest(), 0, 90, command, None, 0, 1))
    for ordinal, asset in enumerate((bytes([1] * 16), bytes([2] * 16))):
        connection.execute("INSERT INTO import_items(job_id, ordinal, relative_path, discovered_size, file_class, state, attempt, command_id, "
                           "asset_id) VALUES(?,?,?,?,?,?,?,?,?)", (job, ordinal, f"p{ordinal}", 1, "raw", "imported", 1, bytes([0x60 + ordinal] * 16), asset))
    connection.commit()

    def expect(name, source, expected, rule=None):
        rows = source_rows(connection, load_rows(connection), source)
        actual = displayed(rows, parse_rule(json.dumps(rule)) if rule else None, "captureTime:asc")
        if actual != expected:
            failures.append("source " + name)

    best_text = "collection:" + str(uuid.UUID(bytes=best))
    expect("all", "all", [three, four, one, two])
    expect("manual collection", best_text, [three, four, one])
    expect("manual collection with a filter", best_text, [one], {"v": 1, "match": "all", "rules": [{"field": "rating", "op": ">=", "value": 1}]})
    expect("smart collection", "collection:" + str(uuid.UUID(bytes=smart)), [one, two])
    expect("a smart rule from a newer build shows nothing", "collection:" + str(uuid.UUID(bytes=gone)), [])
    set_text = "collection:" + str(uuid.UUID(bytes=a_set))
    expect("a set shows the distinct union of what is inside it, at any depth", set_text, [three, four, one, two])
    expect("a set with a filter", set_text, [three, four], {"v": 1, "match": "none", "rules": [{"field": "rating", "op": ">=", "value": 3}]})
    expect("an inner set: its smart collection only", "collection:" + str(uuid.UUID(bytes=inner_set)), [one, two])
    expect("an empty set shows nothing", "collection:" + str(uuid.UUID(bytes=empty_set)), [])
    expect("a deleted collection shows nothing", "collection:" + str(uuid.UUID(bytes=deleted)), [])
    expect("quick collection", "quick", [two])
    expect("previous import", "previousImport", [one, two])
    root_text = str(uuid.UUID(bytes=root))
    expect("root folder, recursive", f"folder:{root_text}:recursive:", [three, four, one, two])
    expect("root folder, direct children only", f"folder:{root_text}:direct:", [])
    expect("folder a", f"folder:{root_text}:recursive:a", [three, two])
    expect("folder a is not folder ab", f"folder:{root_text}:direct:b", [one])
    # Remove from Catalog: a tombstone takes the photo out of every source.
    op = bytes([0x0F] * 16)
    connection.execute("INSERT INTO library_ops VALUES(?,?,?,?,?,?,?,?)", (op, command, "catalog.remove", None, b"{}", 1, None, "Remove"))
    connection.execute("INSERT INTO removed_variants VALUES(?,?)", (one, op))
    connection.commit()
    expect("removed from all", "all", [three, four, two])
    expect("removed from its collection", best_text, [three, four])
    expect("removed from a smart collection", "collection:" + str(uuid.UUID(bytes=smart)), [two])
    expect("removed from a set", set_text, [three, four, two])
    expect("removed from its folder", f"folder:{root_text}:recursive:b", [])
    expect("removed from the previous import", "previousImport", [two])
    return failures


SELFTEST_KEYWORDS = {name: f"c0000000-0000-4000-8000-00000000000{n}" for n, name in enumerate(("places", "japan", "kyoto", "travel", "dead"), 1)}


def selftest(schema_path):
    connection, ids = _selftest_database(schema_path)
    rows = load_rows(connection)
    one, two, three, four = ids  # "IMG_0002.CR3", "img_0001.cr3", "DSC0003.NEF", "Photo 4.dng"
    failures = []

    def expect(name, rule, sort, expected):
        try:
            parsed = parse_rule(json.dumps(rule)) if rule is not None else None
            actual = displayed(rows, parsed, sort)
        except RuleError as error:
            actual = str(error)
        if actual != expected:
            failures.append(name)

    def rule(*conditions, match="all"):
        return {"v": 1, "match": match, "rules": list(conditions)}

    def condition(field, op, value):
        return {"field": field, "op": op, "value": value}

    # Order: unknown capture time first; the tie at 2000 is broken by asset ID bytes (asset 1 < 2).
    expect("default order", None, "captureTime:asc", [three, four, one, two])
    expect("descending is the reverse", None, "captureTime:desc", [two, one, four, three])
    expect("added order", None, "addedOrder:asc", [one, two, three, four])
    expect("edit order", None, "editOrder:asc", [four, three, one, two])
    expect("file name, ASCII case-insensitive", None, "fileName:asc", [three, two, one, four])
    expect("file type", None, "fileType:asc", [four, three, one, two])
    expect("rating", None, "rating:desc", [two, one, four, three])
    expect("pick", None, "pick:asc", [three, four, two, one])
    expect("label rank", None, "colorLabel:asc", [four, two, one, three])
    expect("rating >= 3", rule(condition("rating", ">=", 3)), "captureTime:asc", [one, two])
    expect("picked", rule(condition("pick", "==", "picked")), "captureTime:asc", [one])
    expect("red or blue", rule(condition("colorLabel", "in", ["red", "blue"])), "captureTime:asc", [three, one])
    expect("edited", rule(condition("edited", "==", True)), "captureTime:asc", [two])
    expect("unedited", rule(condition("edited", "==", False)), "captureTime:asc", [three, four, one])
    expect("not available", rule(condition("availability", "in", ["offline", "missing", "changed"])), "captureTime:asc", [four, two])
    expect("DNG", rule(condition("fileType", "in", ["DNG"])), "captureTime:asc", [four])
    expect("camera is the make without a model", rule(condition("camera", "==", "NIKON")), "captureTime:asc", [three])
    expect("no camera", rule(condition("camera", "empty", True)), "captureTime:asc", [four])
    expect("lens in", rule(condition("lens", "in", ["RF100", "Z 24-70"])), "captureTime:asc", [three, one])
    expect("iso", rule(condition("iso", "between", [100, 400])), "captureTime:asc", [four, one])
    expect("focal length", rule(condition("focalLength", "between", [35.5, 100])), "captureTime:asc", [one, two])
    expect("capture time", rule(condition("captureTime", "between", [1000, 1999])), "captureTime:asc", [four])
    expect("text folds ASCII", rule(condition("text", "contains", {"scope": ["filename"], "text": "img_"})), "captureTime:asc", [one, two])
    expect("text startsWith", rule(condition("text", "startsWith", {"scope": ["camera", "filename", "lens"], "text": "rf"})), "captureTime:asc", [one])
    expect("none of (lens == RF100) includes photos without a lens", rule(condition("lens", "==", "RF100"), match="none"), "captureTime:asc",
           [three, four, two])
    expect("combined with a nested any", rule(condition("rating", ">=", 3), {"group": {"match": "any", "rules": [
        condition("pick", "==", "picked"), condition("edited", "==", True)]}}), "fileName:desc", [one, two])
    expect("empty any matches nothing", rule(match="any"), "captureTime:asc", [])
    # Canonical equivalence: a precomposed (NFC) and a decomposed (NFD) spelling of one name.
    nfc_name, nfd_name = "Caf\u00e9 1.CR3", "Cafe\u0301 2.CR3"
    nfc_lens, nfd_lens = "Objectif Lumi\u00e8re", "Objectif Lumie\u0300re"
    extra_connection, _ = _selftest_database(schema_path)
    five = _selftest_add_photo(extra_connection, 5, "e/" + nfc_name, 4000, nfd_lens)
    six = _selftest_add_photo(extra_connection, 6, "e/" + nfd_name, 5000, nfc_lens)
    extra_rows = load_rows(extra_connection)
    extra_connection.close()

    def expect_extra(name, rule, expected):
        try:
            actual = displayed(extra_rows, parse_rule(json.dumps(rule)), "captureTime:asc")
        except RuleError as error:
            actual = str(error)
        if actual != expected:
            failures.append(name)

    text = lambda value, op="contains", scope=("filename",): condition("text", op, {"scope": list(scope), "text": value})
    expect_extra("NFC text finds the NFC and the NFD file name", rule(text("caf\u00e9")), [five, six])
    expect_extra("NFD text finds both too", rule(text("cafe\u0301")), [five, six])
    expect_extra("startsWith in either form, ASCII letters folded", rule(text("CAF\u00e9", "startsWith")), [five, six])
    # \u00c9 itself never folds (only ASCII letters do), but its NFD form is "E" + U+0301 and that "E"
    # folds: so "CAF\u00c9" finds the decomposed name only. The app's SQL binds the same two forms.
    expect_extra("a non-ASCII capital folds only through its decomposed form", rule(text("CAF\u00c9", "startsWith")), [six])
    expect_extra("plain 'cafe' never matches a decomposed name's combining mark away", rule(text("cafe 2")), [])
    expect_extra("lens == NFC finds the NFD lens", rule(condition("lens", "==", nfc_lens)), [five, six])
    expect_extra("lens in [NFD] finds both", rule(condition("lens", "in", [nfd_lens])), [five, six])
    expect_extra("none(lens == NFC) excludes both", rule(condition("lens", "==", nfc_lens), match="none"), [three, four, one, two])
    try:
        parse_rule(json.dumps(rule(condition("lens", "in", [nfc_lens, nfd_lens]))))
        failures.append("two spellings of one name in a list were accepted")
    except RuleError as error:
        if error.kind != "malformed":
            failures.append("equivalent duplicate: " + error.kind)
    if any(row["keywords"] for row in rows):
        k = SELFTEST_KEYWORDS
        expect("keyword anyOf a parent has its descendants' photos", rule(condition("keyword", "anyOf", [k["places"]])), "captureTime:asc", [three, one])
        expect("keyword anyOf ignores a tombstone", rule(condition("keyword", "anyOf", [k["travel"], k["dead"]])), "captureTime:asc", [three, two])
        expect("keyword anyOf a tombstone alone", rule(condition("keyword", "anyOf", [k["dead"]])), "captureTime:asc", [])
        expect("keyword allOf", rule(condition("keyword", "allOf", [k["japan"], k["travel"]])), "captureTime:asc", [three])
        expect("keyword noneOf", rule(condition("keyword", "noneOf", [k["places"]])), "captureTime:asc", [four, two])
        expect("keyword empty", rule(condition("keyword", "empty", True)), "captureTime:asc", [four])
        expect("keyword notEmpty", rule(condition("keyword", "notEmpty", True)), "captureTime:asc", [three, one, two])
        # S19c text scopes: a catalog title, a file title, a caption hidden by an explicitly empty one, keyword names.
        def text(op, scope, needle):
            return rule(condition("text", op, {"scope": scope, "text": needle}))
        expect("text title from the catalog", text("contains", ["title"], "KYOTO"), "captureTime:asc", [one])
        expect("text title from the file", text("startsWith", ["title"], "file"), "captureTime:asc", [two])
        expect("text caption hidden by an explicitly empty value", text("contains", ["caption"], "harbor"), "captureTime:asc", [])
        expect("text keywords: a parent's name matches its descendants' photos", text("contains", ["keywords"], "apa"), "captureTime:asc",
               [three, one])
        expect("text keywords startsWith; a tombstone matches nothing", text("startsWith", ["keywords"], "tra"), "captureTime:asc", [three, two])
        expect("text keywords: a tombstone's name", text("contains", ["keywords"], "dead"), "captureTime:asc", [])
        expect("text over every scope", text("contains", ["camera", "filename", "lens", "title", "caption", "keywords"], "kyoto"),
               "captureTime:asc", [three, one])
    else:
        failures.append("the self-test schema has no descriptive sets (pass the current golden schema)")
    if digest([]) != "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855":
        failures.append("digest of nothing")
    failures += _selftest_variants(connection, ids)
    failures += _selftest_sources(connection, ids)
    if digest([one, two]) != hashlib.sha256(one + two).hexdigest():
        failures.append("digest")
    # Rejections (the strict decoder's kinds).
    rejections = {
        '{"match":"all","rules":[],"v":2}': "unsupported",
        '{"match":"all","rules":[{"field":"collection","op":"in","value":["0e1d2c3b-4a59-4687-9786-a5b4c3d2e1f0"]}],"v":1}': "unsupported",
        '{"match":"all","rules":[{"field":"keyword","op":"anyOf","value":[]}],"v":1}': "malformed",
        '{"match":"all","rules":[{"field":"rating","op":">=","value":6}],"v":1}': "malformed",
        '{"match":"all","match":"any","rules":[],"v":1}': "malformed",
        '{"match":"all","rules":[{"field":"rating","op":">=","value":NaN}],"v":1}': "malformed",
    }
    for text, kind in rejections.items():
        try:
            parse_rule(text)
            failures.append("accepted " + text)
        except RuleError as error:
            if error.kind != kind:
                failures.append(f"{text}: {error.kind}")
    seeds = os.path.join(HERE, "..", "Fixtures", "fuzz-seeds", "library-rule")
    checked = 0
    if os.path.isdir(seeds):
        with open(os.path.join(seeds, "expect.json"), encoding="utf-8") as handle:
            expectations = json.load(handle)
        for name, expected in sorted(expectations.items()):
            with open(os.path.join(seeds, name), "rb") as handle:
                data = handle.read()
            try:
                parse_rule(data)
                outcome = "accept"
            except RuleError as error:
                outcome = "reject:" + error.kind
            checked += 1
            if outcome != expected:
                failures.append(f"seed {name}: {outcome} (expected {expected})")
    connection.close()
    print(json.dumps({"result": "FAIL" if failures else "PASS", "failures": failures, "seedsChecked": checked}, indent=2))
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["evaluate", "selftest"])
    parser.add_argument("--package")
    parser.add_argument("--rule", help="rule JSON, or @file; omit for no filter")
    parser.add_argument("--sort", default="captureTime:asc")
    parser.add_argument("--ids", type=int, default=0, help="also print the first N variant IDs")
    parser.add_argument("--source", default="all", help="all | quick | previousImport | collection:<uuid> | "
                        "folder:<root uuid>:recursive|direct:<relative path>")
    parser.add_argument("--schema", default=os.path.join(HERE, "..", "Fixtures", "catalog", "schema-v11.sql"))
    args = parser.parse_args()
    if args.command == "selftest":
        return selftest(args.schema)
    if not args.package:
        parser.error("--package is required")
    rule_text = args.rule
    if rule_text and rule_text.startswith("@"):
        with open(rule_text[1:], "rb") as handle:
            rule_text = handle.read()
    try:
        parse_sort(args.sort)
        print(json.dumps(evaluate(args.package, rule_text, args.sort, args.ids, args.source), sort_keys=True))
    except (RuleError, ValueError) as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.dont_write_bytecode = True
    sys.exit(main())
