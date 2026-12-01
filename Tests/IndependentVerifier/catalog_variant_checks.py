"""S20c checks of the independent catalog verifier (V104–V107). Standard library only.

Imported by verify_catalog.py for schema ≥ 10 packages (S20c; dispatched as 11). Written from the S20 brief (sections 4, 5
and 7.4), ADR-051 (the user's answers U20-1…U20-7) and document 30, not from the Swift code:
everything is derived from the catalog bytes, read-only.

- V104 variants: every variant has `created_sequence` > 0 and a `baseline_revision`. A master
  (no `copy_of_variant`) has the empty label, its parentless first revision as baseline and an
  `import` first event. A virtual copy names a variant of the **same asset**, a non-empty label
  unique among the asset's variants, the baseline of the variant it was made from, and was made by
  a `variant.createCopy` command whose sequence is its `created_sequence` and its root revision's
  sequence; that command's recorded result lists the copy (source, the source revision copied,
  its revision, its first label); the root revision's recipe bytes and hash and its accepted
  artifact rows equal the copied source revision's; its first history event is `variant.create`
  with no before; the label equals a replay of every `variant.rename` and its Library undo/redo.
- V105 inheritance (U20-3): the copy's root revision has the flag unflagged and the source
  revision's rating and color label (and, when the catalog has S19c's `descriptive_hash`, the
  same descriptive set; the recorded result says whether it was copied).
- V106 stacks: known kinds; folder stacks have the empty scope key; positions are contiguous from
  0; each stack has at least two rows; a stack with fewer than two live members holds a dormant
  row (a removed photo) — otherwise it should have been dissolved; every row's photo has its
  primary location in the stack's one folder; and the rows equal a replay of every stack op,
  copy creation (a copy right after its source, or a new stack of the two) and their Library
  undo/redo, in sequence order. Collapse state is view state and is not replayed. (S23b/S23c: an imported
  Lightroom stack's photos are placed by their Lightroom folder, also once relinked; a variant re-created by a
  merge on relink joins its old variant's stack right after it, as its lightroom.relink.variant result records.)
- V107 display with stacks and copies: library_oracle.py's All Photographs list (no filter) holds
  every live photo once, except the hidden members of collapsed active stacks; each active stack
  shows its top member, and an expanded one shows its live members contiguously in stack order;
  an asset's variants are in creation order. (The app's own digest is compared with the oracle by
  the real-use hook, V94/V107 there.)
"""

import hashlib
import json
import uuid

import catalog_lightroom_checks
import library_oracle

V11_ID_COLUMNS = {
    "variants": ["variant_id", "asset_id", "head_revision", "copy_of_variant", "copy_of_revision", "baseline_revision"],
    "stacks": ["stack_id"],
    "stack_members": ["stack_id", "variant_id"],
}
STACK_KINDS = {"folder"}
REPLACE_KINDS = {"stack.group", "stack.unstack", "stack.remove", "stack.moveToTop", "stack.move"}


def hexid(value):
    return str(uuid.UUID(bytes=bytes(value))) if isinstance(value, (bytes, bytearray)) and len(value) == 16 else repr(value)


def ub(text):
    return uuid.UUID(text).bytes


def strict_json(data):
    def pairs(items):
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            raise ValueError("duplicate key")
        return dict(items)

    return json.loads(bytes(data).decode("utf-8"), object_pairs_hook=pairs)


def folder_of(path):
    return path.rsplit("/", 1)[0] if "/" in path else ""


def verify_s20c(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    scalar = lambda sql, *a: connection.execute(sql, a).fetchone()[0]
    columns = {row[1] for row in rows("PRAGMA table_info(variants)")}
    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    needed = {"created_sequence", "copy_of_variant", "copy_of_revision", "baseline_revision"}
    if not needed <= columns or not {"stacks", "stack_members"} <= tables:
        report.check("V104-variants", "schema 10 (S20c) variant columns and stack tables exist", False, sorted(needed),
                     {"columns": sorted(columns & needed), "tables": sorted(tables & {"stacks", "stack_members"})})
        return
    committed = scalar("SELECT committed_sequence FROM catalog_info")
    removed = {bytes(v) for (v,) in rows("SELECT variant_id FROM removed_variants")} if "removed_variants" in tables else set()
    revisions = {}
    revision_columns = {row[1] for row in rows("PRAGMA table_info(revisions)")}
    descriptive = "descriptive_hash" in revision_columns
    for record in rows("SELECT revision_id, variant_id, parent_revision, command_id, sequence, recipe, recipe_hash, pick, rating, color_label"
                       + (", descriptive_hash" if descriptive else "") + " FROM revisions"):
        revisions[bytes(record[0])] = {"variant": bytes(record[1]), "parent": record[2], "command": bytes(record[3]), "sequence": record[4],
                                       "recipe": bytes(record[5]), "hash": bytes(record[6]), "meta": (record[7], record[8], record[9]),
                                       "descriptive": record[10] if descriptive else None}
    artifacts = {}
    for revision, artifact, role in rows("SELECT revision_id, artifact_hash, role FROM revision_artifacts"):
        artifacts.setdefault(bytes(revision), set()).add((bytes(artifact), role))
    commands = {bytes(c): (seq, kind, result) for c, seq, kind, result in rows("SELECT command_id, sequence, kind, result FROM commands")}
    variants = {}
    for variant, asset, head, generation, label, created, copy_of, copy_rev, baseline in rows(
            "SELECT variant_id, asset_id, head_revision, generation, label, created_sequence, copy_of_variant, copy_of_revision, baseline_revision "
            "FROM variants"):
        variants[bytes(variant)] = {"asset": bytes(asset), "head": bytes(head), "generation": generation, "label": label, "created": created,
                                    "copyOf": bytes(copy_of) if copy_of is not None else None,
                                    "copyRevision": bytes(copy_rev) if copy_rev is not None else None,
                                    "baseline": bytes(baseline) if baseline is not None else None}
    roots = {}
    for revision, info in revisions.items():
        if info["parent"] is None:
            roots.setdefault(info["variant"], []).append(revision)
    first_events = {}
    for variant, action, before, after, sequence in rows(
            "SELECT variant_id, action, before_revision, after_revision, sequence FROM history_events ORDER BY sequence"):
        first_events.setdefault(bytes(variant), (action, before, bytes(after)))

    # The recorded `created` entries of every variant.createCopy chunk, by copy.
    created_entries = {}
    for command, (sequence, kind, result) in commands.items():
        if kind != "variant.createCopy":
            continue
        try:
            outcome = strict_json(result)
        except (ValueError, UnicodeDecodeError):
            continue
        for entry in outcome.get("created") or []:
            try:
                created_entries[ub(entry["variant"])] = dict(entry, command=command, sequence=sequence)
            except (KeyError, ValueError, TypeError):
                pass

    # Library ops in sequence order (for the label and stack replays).
    ops = []
    op_rows = {}
    for op, command, kind, payload, source in rows("SELECT o.op_id, o.command_id, o.kind, o.payload, o.source_op FROM library_ops o"):
        try:
            data = strict_json(payload)
        except (ValueError, UnicodeDecodeError):
            data = {}
        sequence = commands.get(bytes(command), (None,))[0]
        record = {"op": bytes(op), "command": bytes(command), "kind": kind, "payload": data, "source": bytes(source) if source else None,
                  "sequence": sequence}
        op_rows[bytes(op)] = record
        if sequence is not None:
            ops.append(record)
    ops.sort(key=lambda record: record["sequence"])

    # ---- V104 ----------------------------------------------------------------------------------
    labels = {variant: entry.get("label") for variant, entry in created_entries.items()}
    for record in ops:
        source = op_rows.get(record["source"]) if record["source"] else None
        effective = source["kind"] if source else record["kind"]
        if effective != "variant.rename":
            continue
        base = source["payload"] if source else record["payload"]
        outcome = record["payload"].get("outcome") if source else "applied"
        if outcome not in ("applied", "reverted", "reapplied"):
            continue
        try:
            target = ub(base["variant"])
        except (KeyError, ValueError, TypeError):
            continue
        labels[target] = base.get("beforeName") if record["kind"] == "undo" else base.get("name")
    variant_problems = []
    copies = 0
    # S23b: Lightroom-imported variants (masters, virtual copies, variants of an existing asset) have
    # their own baseline (Lightroom's settings, ADR-049.3) and no variant.createCopy; V-L10 checks them.
    lightroom_variants = catalog_lightroom_checks.lightroom_variants(connection)
    lightroom_stacks = catalog_lightroom_checks.lightroom_stacks(connection)
    for variant, info in variants.items():
        vid = hexid(variant)
        if variant in lightroom_variants:
            continue
        if info["baseline"] is None or not 0 < (info["created"] or 0) <= committed:
            variant_problems.append({"variant": vid, "problem": "baseline_revision unset or created_sequence out of range"})
            continue
        own_roots = roots.get(variant, [])
        if len(own_roots) != 1:
            variant_problems.append({"variant": vid, "problem": f"{len(own_roots)} parentless revisions"})
            continue
        root = own_roots[0]
        if info["copyOf"] is None:
            if info["label"] != "" or info["baseline"] != root or first_events.get(variant, ("?",))[0] != "import" \
                    or revisions[root]["sequence"] != info["created"]:
                variant_problems.append({"variant": vid, "problem": "a master has a label, another baseline, a first event other than import, "
                                                                    "or a created_sequence other than its import"})
            continue
        copies += 1
        source = variants.get(info["copyOf"])
        if source is None or source["asset"] != info["asset"]:
            variant_problems.append({"variant": vid, "problem": "the copy names no variant of its own asset"})
            continue
        if info["baseline"] != source["baseline"]:
            variant_problems.append({"variant": vid, "problem": "the copy's baseline is not its source's baseline"})
        if not info["label"]:
            variant_problems.append({"variant": vid, "problem": "a copy has an empty label"})
        command = revisions[root]["command"]
        kind = commands.get(command, (None, None))[1]
        if kind != "variant.createCopy" or commands[command][0] != info["created"] or revisions[root]["sequence"] != info["created"]:
            variant_problems.append({"variant": vid, "problem": "not made by a variant.createCopy command at its created_sequence"})
        entry = created_entries.get(variant)
        if entry is None or ub(entry.get("source", str(uuid.UUID(int=0)))) != info["copyOf"] \
                or ub(entry.get("revision", str(uuid.UUID(int=0)))) != root \
                or (info["copyRevision"] is not None and ub(entry.get("sourceRevision", str(uuid.UUID(int=0)))) != info["copyRevision"]):
            variant_problems.append({"variant": vid, "problem": "the command's recorded result does not list this copy as made"})
        copied = revisions.get(info["copyRevision"]) if info["copyRevision"] is not None else None
        if info["copyRevision"] is not None:
            if copied is None or copied["variant"] != info["copyOf"]:
                variant_problems.append({"variant": vid, "problem": "copy_of_revision is not a revision of copy_of_variant"})
            elif copied["recipe"] != revisions[root]["recipe"] or copied["hash"] != revisions[root]["hash"] \
                    or hashlib.sha256(revisions[root]["recipe"]).digest() != revisions[root]["hash"] \
                    or artifacts.get(root, set()) != artifacts.get(info["copyRevision"], set()):
                variant_problems.append({"variant": vid, "problem": "the copy's first revision is not the source revision's bytes and artifacts"})
        if first_events.get(variant, (None,))[:2] != ("variant.create", None) or first_events.get(variant, (None, None, None))[2] != root:
            variant_problems.append({"variant": vid, "problem": "the first history event is not variant.create of its root revision"})
        if variant in labels and labels[variant] != info["label"]:
            variant_problems.append({"variant": vid, "problem": "the label differs from a replay of its creation and renames",
                                     "stored": info["label"], "replayed": labels[variant]})
    by_asset = {}
    for variant, info in variants.items():
        by_asset.setdefault((info["asset"], info["label"]), []).append(variant)
    for (asset, label), group in by_asset.items():
        if len(group) > 1:
            variant_problems.append({"asset": hexid(asset), "problem": f"label {label!r} used by {len(group)} variants"})
    facts["s20cVariants"] = {"variants": len(variants), "virtualCopies": copies, "removedCopies": sum(1 for v in removed if v in variants
                                                                                                   and variants[v]["copyOf"] is not None),
                             "maxVariantsPerAsset": max((sum(1 for i in variants.values() if i["asset"] == a) for a in {i["asset"] for i in variants.values()}),
                                                        default=0)}
    report.check("V104-variants", "masters: empty label, import baseline and first event; copies: same asset, the source's baseline, a unique "
                 "label replayed from creation and renames, made by variant.createCopy at created_sequence with the source revision's "
                 "bytes and artifacts, first event variant.create", not variant_problems, [], variant_problems[:20])

    # ---- V105 ----------------------------------------------------------------------------------
    inheritance_problems = []
    for variant, info in variants.items():
        if info["copyOf"] is None or info["copyRevision"] is None or variant in lightroom_variants:
            continue
        root = roots.get(variant, [None])[0]
        copied = revisions.get(info["copyRevision"])
        if root is None or copied is None:
            continue
        pick, rating, label = revisions[root]["meta"]
        if pick != 0 or (rating, label) != copied["meta"][1:]:
            inheritance_problems.append({"variant": hexid(variant), "problem": "flag not unflagged, or rating/label not the source's",
                                         "copy": revisions[root]["meta"], "source": copied["meta"]})
        if descriptive and revisions[root]["descriptive"] != copied["descriptive"]:
            inheritance_problems.append({"variant": hexid(variant), "problem": "the descriptive set (keywords, title, caption) was not inherited"})
        entry = created_entries.get(variant)
        if entry is not None and bool(entry.get("descriptiveCopied")) != descriptive:
            inheritance_problems.append({"variant": hexid(variant), "problem": "descriptiveCopied disagrees with the catalog's descriptive column"})
    facts["s20cInheritance"] = {"descriptiveColumn": descriptive}
    report.check("V105-inheritance", "a new copy starts unflagged with its source revision's rating and color label (and descriptive set when "
                 "the catalog has one)", not inheritance_problems, [], inheritance_problems[:20])

    # ---- V106 ----------------------------------------------------------------------------------
    stored = {}
    stack_problems = []
    for stack, kind, scope, collapsed, created in rows("SELECT stack_id, kind, scope_key, collapsed, created_sequence FROM stacks"):
        stored[bytes(stack)] = {"kind": kind, "scope": bytes(scope), "collapsed": collapsed, "created": created, "members": []}
        if kind not in STACK_KINDS or (kind == "folder" and bytes(scope) != b"") or not 0 < created <= committed:
            stack_problems.append({"stack": hexid(stack), "problem": "kind, scope or created sequence"})
    for stack, scope, variant, position in rows("SELECT stack_id, scope_key, variant_id, position FROM stack_members ORDER BY stack_id, position"):
        entry = stored.get(bytes(stack))
        if entry is None:
            stack_problems.append({"stack": hexid(stack), "problem": "members of a missing stack"})
            continue
        if position != len(entry["members"]) or bytes(scope) != entry["scope"]:
            stack_problems.append({"stack": hexid(stack), "problem": "positions not contiguous from 0, or a member's scope differs"})
        entry["members"].append(bytes(variant))
    locations = {bytes(asset): (bytes(root), path) for asset, root, path in rows(
        "SELECT asset_id, root_id, relative_path FROM asset_locations WHERE is_primary = 1")}
    # S23c: variants a merge on relink re-created, new -> old (empty before schema 14).
    merged_old = {bytes(new): bytes(old) for old, new in (rows("SELECT old_variant_id, new_variant_id FROM lightroom_merged_variants")
                                                         if "lightroom_merged_variants" in {n for (n,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
                                                         else [])}
    for stack, entry in stored.items():
        live = [m for m in entry["members"] if m not in removed]
        if len(entry["members"]) < 2 or (len(live) < 2 and len(live) == len(entry["members"])):
            stack_problems.append({"stack": hexid(stack), "problem": "fewer than two rows, or fewer than two live members with no dormant row"})
        folders = {(locations.get(variants.get(m, {}).get("asset"), (None, None))[0], folder_of(locations.get(variants.get(m, {}).get("asset"), (None, ""))[1] or ""))
                   for m in entry["members"]}
        if stack in lightroom_stacks:
            # An imported folder stack of offline originals has no locations: one Lightroom folder. Batch B1-I
            # follow-up round 2: a member is placed by its Lightroom folder whenever its photo is a Lightroom
            # original (offline, or relinked later into the located folder), and a variant a merge on relink
            # re-created (orchestrator decision 2: it joins the old variant's stack) by its old variant's.
            def lightroom_folder(member):
                origin = merged_old.get(member, member)
                found = rows("SELECT o.lr_root_id, o.relative_path FROM variants v JOIN offline_originals o ON o.asset_id = v.asset_id "
                             "WHERE v.variant_id = ?", origin)
                if found:
                    return ("lightroom", bytes(found[0][0]), folder_of(found[0][1]))
                place = locations.get(variants.get(member, {}).get("asset"), (None, None))
                return (place[0], folder_of(place[1] or ""))
            if any(merged_old.get(m, m) != m or rows("SELECT 1 FROM variants v JOIN offline_originals o ON o.asset_id = v.asset_id "
                                                     "WHERE v.variant_id = ?", m) for m in entry["members"]):
                folders = {lightroom_folder(m) for m in entry["members"]}
        if len(folders) != 1 or any(m not in variants for m in entry["members"]):
            stack_problems.append({"stack": hexid(stack), "problem": "members are not all photos of one folder"})
    # Replay of stack ops, copy creations and their undo/redo.
    replay = {}
    touched = {}  # stack -> sequence of the last stack op that recorded it
    replay_problems = []
    for record in ops:
        source = op_rows.get(record["source"]) if record["source"] else None
        effective = source["kind"] if source else record["kind"]
        payload = record["payload"]
        if effective == "variant.create" and not source:
            result = commands.get(record["command"], (None, None, b"{}"))[2]
            chunk_commands = {record["command"]} | {bytes(c) for (c,) in rows("SELECT DISTINCT command_id FROM library_op_items WHERE op_id = ?",
                                                                              record["op"])}
            entries = []
            for command in sorted(chunk_commands, key=lambda c: commands.get(c, (0,))[0]):
                try:
                    entries += strict_json(commands[command][2]).get("created") or []
                except (KeyError, ValueError, UnicodeDecodeError):
                    pass
            _ = result
            for entry in entries:
                try:
                    copy, origin, stack = ub(entry["variant"]), ub(entry["source"]), ub(entry["stack"])
                except (KeyError, ValueError, TypeError):
                    replay_problems.append({"op": hexid(record["op"]), "problem": "a created entry is malformed"})
                    continue
                home = next((sid for sid, members in replay.items() if origin in members), None)
                if home is None:
                    replay[stack] = [origin, copy]
                    home = stack
                else:
                    replay[home].insert(replay[home].index(origin) + 1, copy)
                if home != stack or replay[home].index(copy) != entry.get("stackPosition"):
                    replay_problems.append({"op": hexid(record["op"]), "problem": "the recorded stack or position of a copy differs from the replay"})
            continue
        if effective not in REPLACE_KINDS:
            continue
        base = source["payload"] if source else payload
        outcome = payload.get("outcome") if source else "applied"
        if outcome not in ("applied", "reverted", "reapplied"):
            continue
        before, after = base.get("beforeStacks") or [], base.get("stacks") or []
        target = before if record["kind"] == "undo" else after
        for state in before + after:
            replay.pop(ub(state["stack"]), None)
            touched[ub(state["stack"])] = record["sequence"]
        for state in target:
            replay[ub(state["stack"])] = [ub(m) for m in state["members"]]
    # S23b: stacks a Lightroom import wrote (their recorded results), unless a later op replaced them.
    for (result,) in rows("SELECT result FROM commands WHERE kind = 'lightroom.import.stacks' ORDER BY sequence") if lightroom_stacks else []:
        try:
            for entry in strict_json(result).get("stacks") or []:
                stack = ub(entry["stack"])
                if stack in stored and stack not in replay:
                    replay[stack] = [ub(m) for m in entry["members"]]
        except (ValueError, KeyError, TypeError, UnicodeDecodeError):
            replay_problems.append({"problem": "a lightroom.import.stacks result is unreadable"})
    # S23c (batch B1-I follow-up round 2, decision 2): a merge on relink puts the re-created variant right after
    # the old one in the old one's folder stack; its lightroom.relink.variant result names the stack and the row.
    # Applied in sequence order, unless a later stack op recorded that stack (its state already holds the variant).
    for sequence, result in rows("SELECT sequence, result FROM commands WHERE kind = 'lightroom.relink.variant' ORDER BY sequence"):
        try:
            outcome = strict_json(result)
            stack = ub(outcome["stack"]) if outcome.get("stack") is not None else None
            new, old = ub(outcome["new"]), ub(outcome["old"])
        except (ValueError, KeyError, TypeError, AttributeError, UnicodeDecodeError):
            replay_problems.append({"problem": "a lightroom.relink.variant result is unreadable"})
            continue
        if stack is None or touched.get(stack, -1) > sequence:
            continue
        members = replay.get(stack)
        if members is None or old not in members or new in members or members.index(old) + 1 != outcome.get("stackPosition"):
            replay_problems.append({"stack": hexid(stack), "problem": "a merged variant's recorded stack row does not follow its old variant"})
            continue
        members.insert(members.index(old) + 1, new)
    stored_members = {stack: entry["members"] for stack, entry in stored.items()}
    if replay != stored_members:
        replay_problems.append({"problem": "stack rows differ from a replay of the stack ops and copy creations",
                                "stored": {hexid(k): len(v) for k, v in stored_members.items()}, "replayed": {hexid(k): len(v) for k, v in replay.items()}})
    facts["s20cStacks"] = {"stacks": len(stored), "rows": sum(len(e["members"]) for e in stored.values()),
                           "dormantRows": sum(1 for e in stored.values() for m in e["members"] if m in removed),
                           "collapsed": sum(1 for e in stored.values() if e["collapsed"])}
    report.check("V106-stacks", "stacks: kinds, folder scope, contiguous positions, ≥2 rows (fewer than two live only with a dormant row), one "
                 "folder per stack, and the rows equal a replay of stack ops, copy creations and their undo/redo",
                 not stack_problems and not replay_problems, [], (stack_problems + replay_problems)[:20])

    # ---- V107 ----------------------------------------------------------------------------------
    display_problems = []
    try:
        evaluated = library_oracle.evaluate(package, None, "captureTime:asc", 1 << 30, "all")
        shown = [ub(text) for text in evaluated.get("ids", [])]
    except (library_oracle.RuleError, ValueError, KeyError) as error:
        shown = []
        display_problems.append({"problem": f"the oracle could not evaluate All Photographs: {error}"})
    live = [v for v in variants if v not in removed]
    hidden = set()
    for stack, entry in stored.items():
        members = [m for m in entry["members"] if m not in removed]
        if len(members) < 2:
            continue
        if entry["collapsed"]:
            hidden.update(members[1:])
            if members[0] not in shown:
                display_problems.append({"stack": hexid(stack), "problem": "a collapsed stack's top is not shown"})
        else:
            positions = [shown.index(m) for m in members if m in shown]
            if len(positions) != len(members) or positions != list(range(positions[0], positions[0] + len(members))):
                display_problems.append({"stack": hexid(stack), "problem": "an expanded stack is not contiguous in stack order"})
    if sorted(shown) != sorted(v for v in live if v not in hidden) or len(set(shown)) != len(shown):
        display_problems.append({"problem": "All Photographs does not show every live photo once except hidden stack members",
                                 "shown": len(shown), "expected": len(live) - len(hidden)})
    stacked = {m for entry in stored.values() for m in entry["members"] if m not in removed}
    for asset in {info["asset"] for info in variants.values()}:
        ordered = [v for v in shown if variants[v]["asset"] == asset and v not in stacked]
        if [variants[v]["created"] for v in ordered] != sorted(variants[v]["created"] for v in ordered):
            display_problems.append({"asset": hexid(asset), "problem": "an asset's unstacked variants are not in creation order"})
    facts["s20cDisplay"] = {"shown": len(shown), "hiddenInCollapsedStacks": len(hidden)}
    report.check("V107-display", "All Photographs (no filter): every live photo once except hidden members of collapsed stacks; stacks shown by "
                 "their top, expanded ones contiguous in stack order; an asset's variants in creation order (the app's digest: real-use V94/V107)",
                 not display_problems, [], display_problems[:20])
