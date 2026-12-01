"""S20b checks of the independent catalog verifier (V102, V103). Standard library only.

Imported by verify_catalog.py for schema-3 and later packages (S20b adds no migration). Everything
is derived from the catalog bytes, read-only; nothing trusts an app status.

- V102 history moves (a click on a History-panel step; ADR-051 item 2). Each `edit.historyMove`
  command is the last row of one transaction that also wrote its k `edit.historyMove.step`
  commands, so structurally: the steps of a move are the step commands with the consecutive
  sequences directly below it, and every step command belongs to exactly one move. Per move:
  k ≥ 1; the k steps' events are k consecutive events of one variant with one action (undo or
  redo), each event's before the previous event's after; the move's recorded head is the last
  event's after and its recorded generation is the first step's generation + k − 1, which is the
  generation those events give (`events − 1`). When the move's intent is the app's (it names
  `steps`), every step's command, event, from and to equal the stored rows, and so do its
  variant, direction, from, to and expected generation.
- V102b redo replay: per variant, replaying every history event (an undo pushes its before, a
  redo pops, a revision-creating event clears) gives exactly the stored `redo_entries` in
  position order, with each entry's source event the undo that pushed it. (V36 checks the stored
  stack's shape; this checks it against the whole history, k-step moves included.)
- V103 snapshots: replaying the snapshot commands' recorded results in sequence order
  (create, rename, update = delete + create with the same name, delete) gives exactly the stored
  snapshots (ID, pinned revision and, where the results record it, name); every revision a
  snapshot ever pinned still exists and its parent chain reaches an import baseline (deleting or
  updating a snapshot never deletes history); create/rename/update/delete created no revision and
  no history event (so, with V35, they moved no head).
"""

import json
import uuid

import history_oracle


def hexid(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else repr(value)


def to_bytes(text):
    try:
        return uuid.UUID(str(text)).bytes
    except (ValueError, TypeError):
        return None


def parse(blob):
    try:
        value = json.loads(blob.decode("utf-8"))
        return value if isinstance(value, dict) else {}
    except (ValueError, UnicodeDecodeError, AttributeError):
        return {}


def verify_s20b(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    commands = rows("SELECT command_id, sequence, kind, intent, result FROM commands ORDER BY sequence")
    by_sequence = {sequence: (command, kind, intent, result) for command, sequence, kind, intent, result in commands}
    revisions = {r: (v, p) for r, v, p in rows("SELECT revision_id, variant_id, parent_revision FROM revisions")}
    events_by_command = {}
    for event, variant, command, sequence, before, after, action in rows(
            "SELECT event_id, variant_id, command_id, sequence, before_revision, after_revision, action FROM history_events"):
        events_by_command.setdefault(command, []).append((event, variant, sequence, before, after, action))
    event_index = {}
    for (variant,) in rows("SELECT variant_id FROM variants"):
        for index, (event, *_rest) in enumerate(history_oracle.variant_events(connection, variant)):
            event_index[event] = index

    # V102
    move_problems = []
    claimed = set()
    moves = 0
    longest = 0
    for command, sequence, kind, intent, result in commands:
        if kind != "edit.historyMove":
            continue
        moves += 1
        cid = hexid(command)
        steps = []
        cursor = sequence - 1
        while cursor in by_sequence and by_sequence[cursor][1] == "edit.historyMove.step":
            steps.append((cursor,) + by_sequence[cursor])
            cursor -= 1
        steps.reverse()
        longest = max(longest, len(steps))
        if not steps:
            move_problems.append({"move": cid, "problem": "no step command directly below the move"})
            continue
        outcome = parse(result)
        chain = []
        for step_sequence, step_command, _, step_intent, step_result in steps:
            claimed.add(step_command)
            step_events = events_by_command.get(step_command, [])
            if len(step_events) != 1:
                move_problems.append({"move": cid, "problem": f"a step has {len(step_events)} events"})
                continue
            event, variant, event_sequence, before, after, action = step_events[0]
            chain.append({"command": step_command, "event": event, "variant": variant, "before": before, "after": after,
                          "action": action, "sequence": event_sequence, "result": parse(step_result), "intent": parse(step_intent)})
            if event_sequence != step_sequence:
                move_problems.append({"move": cid, "problem": "a step's event sequence differs from its command's"})
        if len(chain) != len(steps):
            continue
        variants = {link["variant"] for link in chain}
        actions = {link["action"] for link in chain}
        if len(variants) != 1 or len(actions) != 1 or not actions <= {"undo", "redo"}:
            move_problems.append({"move": cid, "problem": "steps of several variants or actions", "actions": sorted(actions)})
            continue
        for previous, link in zip(chain, chain[1:]):
            if link["before"] != previous["after"]:
                move_problems.append({"move": cid, "problem": "a step's before is not the previous step's after"})
            if event_index.get(link["event"]) != event_index.get(previous["event"], -2) + 1:
                move_problems.append({"move": cid, "problem": "the steps are not consecutive events of the variant"})
        if to_bytes(outcome.get("revisionID")) != chain[-1]["after"]:
            move_problems.append({"move": cid, "problem": "the move's recorded head is not the last step's after"})
        generations = [link["result"].get("generation") for link in chain]
        indices = [event_index.get(link["event"]) for link in chain]
        if generations != indices:
            move_problems.append({"move": cid, "problem": "step generations differ from their event positions (generation = events − 1)",
                                  "generations": generations[:5], "eventIndices": indices[:5]})
        if outcome.get("generation") != indices[-1]:
            move_problems.append({"move": cid, "problem": "the move's recorded generation is not its last event's position"})
        declared = parse(intent)
        if isinstance(declared.get("steps"), list):
            listed = declared["steps"]
            stored = [{"command": hexid(l["command"]), "event": hexid(l["event"]), "from": hexid(l["before"]), "to": hexid(l["after"])}
                      for l in chain]
            if [{k: s.get(k) for k in ("command", "event", "from", "to")} for s in listed] != stored:
                move_problems.append({"move": cid, "problem": "the intent's steps differ from the stored step commands and events"})
            wanted = {"variant": hexid(next(iter(variants))), "direction": next(iter(actions)), "from": hexid(chain[0]["before"]),
                      "to": hexid(chain[-1]["after"]), "expectedGeneration": indices[0] - 1 if indices[0] is not None else None}
            wrong = {key: declared.get(key) for key, value in wanted.items() if declared.get(key) != value}
            if wrong:
                move_problems.append({"move": cid, "problem": "the intent differs from the stored move", "fields": sorted(wrong)})
            for index, link in enumerate(chain):
                if link["intent"].get("parent") not in (None, cid) or link["intent"].get("index") not in (None, index):
                    move_problems.append({"move": cid, "problem": "a step's intent names another move or index"})
    orphan_steps = [hexid(command) for command, _, kind, _, _ in commands if kind == "edit.historyMove.step" and command not in claimed]
    if orphan_steps:
        move_problems.append({"problem": "step commands that belong to no move", "steps": orphan_steps[:10], "count": len(orphan_steps)})
    facts["s20bHistoryMoves"] = {"moves": moves, "steps": len(claimed), "longest": longest}
    report.check("V102-history-moves", "every edit.historyMove is k ≥ 1 consecutive undo (or redo) events of one variant, contiguous, with "
                 "its recorded head and generation; intents match the stored steps; no step without its move", not move_problems, [],
                 move_problems[:20])

    # V102b
    replay_problems = []
    for variant, head in rows("SELECT variant_id, head_revision FROM variants"):
        events = history_oracle.variant_events(connection, variant)
        simulated_head, stack, problems = history_oracle.replay(events)
        stored = rows("SELECT target_revision, source_event FROM redo_entries WHERE variant_id = ? ORDER BY position", variant)
        vid = hexid(variant)
        for problem in problems[:3]:
            replay_problems.append({"variant": vid, "problem": problem})
        if simulated_head != head:
            replay_problems.append({"variant": vid, "problem": "the replayed head is not the stored head"})
        if [target for target, _ in stored] != stack:
            replay_problems.append({"variant": vid, "problem": "the replayed redo stack differs from redo_entries",
                                    "replayed": len(stack), "stored": len(stored)})
            continue
        # Each stored entry's source is the latest undo that left its target before the stack's state now.
        live = []
        for event, _, before, after, action in events:
            if action == "undo":
                live.append((before, event))
            elif action == "redo" and live:
                live.pop()
            elif action in history_oracle.CREATING:
                live = []
        if [source for _, source in stored] != [event for _, event in live]:
            replay_problems.append({"variant": vid, "problem": "a redo entry's source event is not the undo that pushed it"})
    report.check("V102b-redo-replay", "per variant, replaying every history event gives the stored head and exactly the stored redo stack "
                 "with its source events", not replay_problems, [], replay_problems[:20])

    # V103
    snapshot_problems = []
    live = {}
    pinned = set()
    counts = {"create": 0, "rename": 0, "update": 0, "delete": 0}
    for command, sequence, kind, intent, result in commands:
        # S23c: a merged variant's re-created snapshot (`lightroom.relink.snapshot`) is created the same way.
        lightroom = kind in ("lightroom.import.snapshot", "lightroom.relink.snapshot")
        if (not kind.startswith("snapshot.") or kind == "snapshot.apply") and not lightroom:
            continue
        outcome = parse(result)
        cid = hexid(command)
        snapshot = to_bytes(outcome.get("snapshotID"))
        if outcome.get("sequence") != sequence or snapshot is None:
            snapshot_problems.append({"command": cid, "problem": f"{kind}: result without its sequence or snapshot"})
            continue
        # S23b: an imported Lightroom snapshot pins its own revision, made by the same command (a child
        # of the photo's imported baseline) with no history event; it is created like snapshot.create.
        made = rows("SELECT count(*) FROM revisions WHERE command_id = ?", command)[0][0]
        if (made != (1 if lightroom else 0)) or events_by_command.get(command):
            snapshot_problems.append({"command": cid, "problem": f"{kind} created a revision or a history event"})
        if kind == "snapshot.create" or lightroom:
            counts["create"] += 1
            revision = to_bytes(outcome.get("revisionID"))
            pinned.add(revision)
            live[snapshot] = {"revision": revision, "name": outcome.get("name"), "command": command}
        elif kind == "snapshot.rename":
            counts["rename"] += 1
            if snapshot not in live:
                snapshot_problems.append({"command": cid, "problem": "rename of a snapshot that does not exist then"})
                continue
            if to_bytes(outcome.get("revisionID")) != live[snapshot]["revision"]:
                snapshot_problems.append({"command": cid, "problem": "a rename's recorded revision is not the snapshot's pin"})
            live[snapshot]["name"] = outcome.get("name")
        elif kind == "snapshot.update":
            counts["update"] += 1
            replaced = to_bytes(outcome.get("replacedSnapshotID"))
            revision = to_bytes(outcome.get("revisionID"))
            pinned.add(revision)
            if replaced not in live:
                snapshot_problems.append({"command": cid, "problem": "update of a snapshot that does not exist then"})
                continue
            old = live.pop(replaced)
            if old["name"] is not None and outcome.get("name") != old["name"]:
                snapshot_problems.append({"command": cid, "problem": "an update changed the snapshot's name"})
            live[snapshot] = {"revision": revision, "name": outcome.get("name"), "command": command}
        elif kind == "snapshot.delete":
            counts["delete"] += 1
            if snapshot not in live:
                snapshot_problems.append({"command": cid, "problem": "delete of a snapshot that does not exist then"})
                continue
            live.pop(snapshot)
        else:
            snapshot_problems.append({"command": cid, "problem": f"unknown snapshot command {kind}"})
    stored = {s: (r, name, c) for s, r, name, c in rows("SELECT snapshot_id, revision_id, name, command_id FROM snapshots")}
    if set(stored) != set(live):
        snapshot_problems.append({"problem": "the stored snapshots differ from a replay of the snapshot commands",
                                  "onlyStored": [hexid(s) for s in set(stored) - set(live)][:10],
                                  "onlyReplayed": [hexid(s) for s in set(live) - set(stored)][:10]})
    for snapshot, (revision, name, command) in stored.items():
        expected = live.get(snapshot)
        if expected is None:
            continue
        if expected["revision"] != revision or expected["command"] != command:
            snapshot_problems.append({"snapshot": hexid(snapshot), "problem": "pinned revision or creating command differs from the replay"})
        if expected["name"] is not None and expected["name"] != name:
            snapshot_problems.append({"snapshot": hexid(snapshot), "problem": "name differs from the replay of create/rename/update"})
        if not 1 <= len(name.encode("utf-8")) <= 256 or name != name.strip():
            snapshot_problems.append({"snapshot": hexid(snapshot), "problem": "name is not 1…256 trimmed bytes"})
    for revision in pinned:
        current = revision
        seen = set()
        while current is not None and current in revisions and current not in seen:
            seen.add(current)
            current = revisions[current][1]
        if revision not in revisions or current is not None:
            snapshot_problems.append({"revision": hexid(revision), "problem": "a revision a snapshot pinned is missing or does not reach a baseline"})
    facts["s20bSnapshots"] = dict(counts, live=len(stored), pinnedRevisions=len(pinned))
    report.check("V103-snapshots", "the stored snapshots equal a replay of the snapshot commands (create, rename, update, delete); every "
                 "revision a snapshot ever pinned still exists and reaches a baseline; no snapshot command made a revision or an event",
                 not snapshot_problems, [], snapshot_problems[:20])
