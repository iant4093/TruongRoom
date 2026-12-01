"""S04b catalog checks V144–V146 (the pinned RAW decoder and the explicit decoder upgrade; D4-2, WF-05).

Standard library only; read-only on the connection verify_catalog.py opened. Written from the S04b
specification, not from the app's code:

- V144 every revision a `decoder.upgrade` command created is the child of its base revision, keeps the
  base's flag, rating and label, and its recipe equals the base's recipe in everything but
  `providerConfig`; both are pinned, the pins differ, and the history event (action `edit`) is labeled
  "Update to Apple RAW decoder <new> (from <old>)".
- V145 every `decoder.upgrade` command belongs to an applied batch of kind `decoder.upgrade` (field
  `decoderVersion`, value `providerDefault`) whose items it recorded; it created exactly one revision per
  applied item and none for an unchanged item.
- V146 no silent decoder change: a revision whose pin differs from its parent's pin (another version or
  provider, or a pin dropped) was created by a `decoder.upgrade` command or a snapshot apply (which copies a
  snapshot's recipe); every other command keeps the parent's pin (a first edit pins an unpinned parent).
"""

import json
import uuid

UPGRADE_KIND = "decoder.upgrade"
BATCH_FIELD = "decoderVersion"
BATCH_VALUE = "providerDefault"


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def document(data):
    try:
        parsed = json.loads(bytes(data).decode("utf-8"))
    except (ValueError, UnicodeDecodeError, TypeError):
        return None
    return parsed if isinstance(parsed, dict) else None


def pin_of(doc):
    """(providerID, decoderVersion) of a pinned recipe document; None when unpinned or malformed."""
    config = doc.get("providerConfig") if isinstance(doc, dict) else None
    if not isinstance(config, dict) or config.get("decoderSelection") != "pinned":
        return None
    return (config.get("providerID"), config.get("decoderVersion"))


def without_provider(doc):
    return {key: value for key, value in doc.items() if key != "providerConfig"}


def verify_s04b(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    revisions = {}
    for revision, variant, parent, command, recipe, pick, rating, label in rows(
            "SELECT revision_id, variant_id, parent_revision, command_id, recipe, pick, rating, color_label FROM revisions"):
        revisions[revision] = {"variant": variant, "parent": parent, "command": command, "doc": document(recipe),
                               "meta": (pick, rating, label)}
    kinds = dict(rows("SELECT command_id, kind FROM commands"))
    events = {}
    for command, before, after, action, label in rows(
            "SELECT command_id, before_revision, after_revision, action, label FROM history_events"):
        events.setdefault((command, after), []).append((before, action, label))

    # V144
    problems = []
    upgraded = 0
    for revision, info in revisions.items():
        if kinds.get(info["command"]) != UPGRADE_KIND:
            continue
        upgraded += 1
        rid = hexid(revision)
        parent = revisions.get(info["parent"])
        if parent is None or parent["variant"] != info["variant"]:
            problems.append({"revision": rid, "problem": "no parent revision of the same photo"})
            continue
        new, old = info["doc"], parent["doc"]
        if new is None or old is None:
            problems.append({"revision": rid, "problem": "a recipe is not JSON"})
            continue
        new_pin, old_pin = pin_of(new), pin_of(old)
        if new_pin is None or old_pin is None or new_pin == old_pin:
            problems.append({"revision": rid, "problem": f"pins {old_pin} -> {new_pin}: both must be pinned and differ"})
        if without_provider(new) != without_provider(old):
            problems.append({"revision": rid, "problem": "the recipe changed outside providerConfig"})
        # ADR-101: a decoder upgrade keeps the recorded built-in lens correction.
        if (new.get("providerConfig") or {}).get("builtInLensCorrection") != (old.get("providerConfig") or {}).get("builtInLensCorrection"):
            problems.append({"revision": rid, "problem": "a decoder upgrade changed the built-in lens correction"})
        if info["meta"] != parent["meta"]:
            problems.append({"revision": rid, "problem": "flag, rating or label changed"})
        recorded = events.get((info["command"], revision), [])
        expected_label = f"Update to Apple RAW decoder {new_pin[1] if new_pin else '?'} (from {old_pin[1] if old_pin else '?'})"
        if recorded != [(info["parent"], "edit", expected_label)]:
            problems.append({"revision": rid, "problem": "not one 'edit' history event with the upgrade label",
                             "events": [(hexid(b), a, l) for b, a, l in recorded], "expected": expected_label})
    facts["s04bDecoderUpgrades"] = {"revisions": upgraded,
                                    "commands": sum(1 for kind in kinds.values() if kind == UPGRADE_KIND)}
    report.check("V144-decoder-upgrade-only-pin", "every decoder.upgrade revision is its base's child, keeps its flag/rating/label, "
                 "differs from it only in providerConfig (pinned to another decoder) and has one 'edit' event with the upgrade label",
                 not problems, [], problems[:20])

    # V145
    batch_problems = []
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "batch_items" not in tables:
        if any(kind == UPGRADE_KIND for kind in kinds.values()):
            batch_problems.append({"problem": "decoder.upgrade commands in a catalog without batches"})
    else:
        batches = {batch: (kind, role, field, value) for batch, kind, role, field, value in
                   rows("SELECT batch_id, kind, role, field, value FROM batches")}
        items = {}
        for batch, index, command, status, before, after in rows(
                "SELECT batch_id, item_index, command_id, status, before_revision, after_revision FROM batch_items"):
            items.setdefault(command, []).append((batch, index, status, before, after))
        for command, kind in kinds.items():
            if kind != UPGRADE_KIND:
                continue
            cid = hexid(command)
            mine = items.get(command, [])
            owners = {batch for batch, *_ in mine}
            if len(owners) != 1:
                batch_problems.append({"command": cid, "problem": f"belongs to {len(owners)} batches"})
                continue
            owner = next(iter(owners))
            if batches.get(owner) != (UPGRADE_KIND, "apply", BATCH_FIELD, BATCH_VALUE):
                batch_problems.append({"command": cid, "problem": f"its batch is {batches.get(owner)}"})
            created = {revision for revision, info in revisions.items() if info["command"] == command}
            applied = {after for _, _, status, _, after in mine if status == "applied"}
            if any(status not in ("applied", "unchanged") for _, _, status, _, _ in mine):
                batch_problems.append({"command": cid, "problem": "an item status other than applied/unchanged"})
            if created != applied:
                batch_problems.append({"command": cid, "problem": f"{len(created)} revisions for {len(applied)} applied items"})
            if any(status == "unchanged" and before != after for _, _, status, before, after in mine):
                batch_problems.append({"command": cid, "problem": "an unchanged item moved"})
        for batch, (kind, role, field, value) in batches.items():
            if kind == UPGRADE_KIND and (field, value) != (BATCH_FIELD, BATCH_VALUE):
                batch_problems.append({"batch": hexid(batch), "problem": f"field/value {field}/{value}"})
    report.check("V145-decoder-upgrade-batches", "every decoder.upgrade command belongs to one applied decoder.upgrade batch "
                 "(decoderVersion/providerDefault) and created exactly one revision per applied item, none for an unchanged one",
                 not batch_problems, [], batch_problems[:20])

    # V146
    silent = []
    for revision, info in revisions.items():
        parent = revisions.get(info["parent"])
        if parent is None or info["doc"] is None or parent["doc"] is None:
            continue
        old_pin, new_pin = pin_of(parent["doc"]), pin_of(info["doc"])
        if old_pin is None or old_pin == new_pin:
            continue  # unpinned parent (a first edit may pin), or the same pin
        kind = kinds.get(info["command"])
        if kind not in (UPGRADE_KIND, "snapshot.apply"):
            silent.append({"revision": hexid(revision), "kind": kind, "from": old_pin, "to": new_pin})
    report.check("V146-no-silent-decoder-change", "a revision's pinned decoder differs from its parent's only when a decoder.upgrade "
                 "command (or a snapshot apply) created it; no other command changes or drops a pin",
                 not silent, [], silent[:20])
