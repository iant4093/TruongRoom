"""Independent History-panel oracle (S20b). Standard library only; read-only SQL.

Computes, from the catalog rows alone, what the History panel of a photo must list at a given
generation (S20 brief section 3.1; ADR-051 item 2):

- the variant's history events in sequence order are replayed up to event `generation`
  (`generation = events − 1`, V35): an `undo` pushes its `before` on the redo stack, a `redo`
  pops it, every revision-creating event clears it;
- the head at that generation is that event's `after`; its path is the `parent_revision` chain
  down to the import baseline (revisions are immutable, so the chain is the same at any time);
- the panel lists the undone steps newest first (the first pushed is the furthest from the
  head), then the head, then its ancestors.

Each row carries the revision, its state (`undone`, `current`, `past`), the number of ⌘Z/⇧⌘Z
presses that reach it, the kind and label of the event that created it, and the text the row's
accessibility label must start with (the label, plus the exposure value for an Exposure step).

This module shares no code with the app: the app pages the path with a recursive CTE and reads
`redo_entries`; here the redo stack is rebuilt from the events and the path walked in Python.
`verify_ledger.py` (V102p) compares the panel rows the UI test observed with it, and the probe
service serves it to the UI test (`history`).
"""

import json
import uuid

# S20c's `variant.create` (a virtual copy's first event, like `import` for a master) is
# a creating action too (S20b and S20c were built in parallel).
CREATING = ("import", "edit", "recover", "snapshot.apply", "metadata", "variant.create")
KIND = {"import": "import", "edit": "edit", "recover": "recovered", "snapshot.apply": "snapshot.apply", "metadata": "metadata",
        "variant.create": "variant.create"}
EXPOSURE_LABELS = ("Exposure", "Recovered Exposure (not saved before quit)")


def text_id(value):
    return str(uuid.UUID(bytes=value)) if isinstance(value, bytes) and len(value) == 16 else None


def exposure_text(recipe):
    """"+0.70" / "0.00" / "-1.50" from the recipe's exposure operation (document 29), or None."""
    try:
        operations = json.loads(recipe.decode("utf-8")).get("operations", [])
    except (ValueError, UnicodeDecodeError, AttributeError):
        return None
    hundredths = 0
    for operation in operations:
        if operation.get("id") == "exposure":
            hundredths = round(operation["params"]["ev"] * 100)
    magnitude = abs(hundredths)
    body = f"{magnitude // 100}.{magnitude % 100:02d}"
    return ("+" if hundredths > 0 else "-" if hundredths < 0 else "") + body


def replay(events, generation=None):
    """(head, redo stack bottom→top, problems) after event index `generation` (default: all)."""
    problems = []
    stack = []
    head = None
    last = len(events) - 1 if generation is None else generation
    for index, (_, _, before, after, action) in enumerate(events[: last + 1]):
        if index and before != head:
            problems.append(f"event {index}: before is not the previous after")
        if action == "undo":
            stack.append(before)
        elif action == "redo":
            if not stack or stack[-1] != after:
                problems.append(f"event {index}: redo of a revision that is not on top of the redo stack")
            else:
                stack.pop()
        elif action in CREATING:
            stack = []
        else:
            problems.append(f"event {index}: unknown action {action}")
        head = after
    return head, stack, problems


def variant_events(connection, variant):
    return connection.execute(
        "SELECT event_id, sequence, before_revision, after_revision, action FROM history_events WHERE variant_id = ? ORDER BY sequence",
        (variant,)).fetchall()


def panel(connection, variant, generation=None):
    """The expected panel of `variant` (16-byte ID) at `generation` (default: now).

    Returns {"variant", "generation", "head", "rows": [...], "undone": n, "problems": [...]}.
    """
    events = variant_events(connection, variant)
    if not events:
        return {"variant": text_id(variant), "generation": None, "head": None, "rows": [], "undone": 0, "problems": ["no history events"]}
    last = len(events) - 1 if generation is None else generation
    if not 0 <= last < len(events):
        return {"variant": text_id(variant), "generation": last, "head": None, "rows": [], "undone": 0,
                "problems": [f"generation {last} is outside the variant's {len(events)} events"]}
    head, stack, problems = replay(events, last)

    revisions = {}
    for revision, parent, recipe in connection.execute(
            "SELECT revision_id, parent_revision, recipe FROM revisions WHERE variant_id = ?", (variant,)):
        revisions[revision] = (parent, recipe)
    creating = {}
    for after, action, label, sequence in connection.execute(
            "SELECT after_revision, action, label, sequence FROM history_events WHERE variant_id = ? AND action IN ("
            + ", ".join("?" * len(CREATING)) + ") ORDER BY sequence",
            (variant,) + CREATING):
        creating.setdefault(after, (action, label, sequence))

    def row(revision, state, steps):
        action, label, _ = creating.get(revision, (None, None, None))
        prefix = label
        if action in ("edit", "recover") and label in EXPOSURE_LABELS and revision in revisions:
            value = exposure_text(revisions[revision][1])
            if value is not None:
                prefix = f"{label} {value}"
        return {"revision": text_id(revision), "state": state, "steps": steps, "kind": KIND.get(action, "other"), "label": label,
                "labelPrefix": prefix}

    rows = [row(revision, "undone", len(stack) - index) for index, revision in enumerate(stack)]
    current = head
    depth = 0
    seen = set()
    while current is not None:
        if current in seen or current not in revisions:
            problems.append("the head's parent chain has a cycle or a missing revision")
            break
        seen.add(current)
        rows.append(row(current, "current" if depth == 0 else "past", depth))
        current = revisions[current][0]
        depth += 1
    return {"variant": text_id(variant), "generation": last, "head": text_id(head), "rows": rows, "undone": len(stack),
            "problems": problems}


def compare(expected, observed_rows, hidden=0):
    """Differences between the expected panel and the rows a UI test read from the panel.

    The observed rows may be a prefix (the panel pages its path); with hidden undone rows the
    observed list starts `hidden` rows into the expected one.
    """
    differences = []
    expected_rows = expected["rows"][hidden:]
    if len(observed_rows) > len(expected_rows):
        differences.append(f"the panel listed {len(observed_rows)} rows, the catalog has {len(expected_rows)}")
    for index, (want, got) in enumerate(zip(expected_rows, observed_rows)):
        for key in ("revision", "state", "kind"):
            if str(got.get(key)) != str(want[key]):
                differences.append(f"row {index}: {key} {got.get(key)!r} != {want[key]!r}")
        if int(got.get("steps", -1)) != want["steps"]:
            differences.append(f"row {index}: steps {got.get('steps')!r} != {want['steps']}")
        label = got.get("label") or ""
        if want["labelPrefix"] and not label.startswith(want["labelPrefix"]):
            differences.append(f"row {index}: label {label!r} does not start with {want['labelPrefix']!r}")
    return differences
