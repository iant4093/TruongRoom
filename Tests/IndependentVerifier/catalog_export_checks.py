"""S06 catalog checks (V71) for verify_catalog.py: schema 6, export jobs and items.

Standard library only; reads the catalog read-only through the connection verify_catalog.py
opened. Independent of the app: the expectations come from the S06 brief section 2.3 and the
golden schema, never from app code. The output files themselves are verify_exports.py.
"""

import catalog_versions
import hashlib
import json
import re
import unicodedata

import catalog_versions  # the registered schema versions (8 is reserved and unused)

V6_TABLES = {"jobs", "output_roots", "job_items"}
V6_ID_COLUMNS = {
    "output_roots": ["root_id"],
    "job_items": ["job_id", "item_token", "variant_id", "revision_id", "output_root_id"],
}
V6_HASH_COLUMNS = {
    "job_items": ["recipe_hash", "source_hash", "dependency_hash", "settings_hash", "output_key"],
}
EXPORT_JOB_STATES = {"queued", "running", "interrupted", "cancelled", "completed", "failed"}
ITEM_STATES = {"pending", "promoting", "succeeded", "failed", "cancelled", "skipped"}


JOB_KIND = re.compile(r"[a-z][A-Za-z0-9.]{0,63}")


def valid_job_kind(kind):
    """The bounded text rule for jobs.kind: 1-64 ASCII characters, a lowercase letter first, then
    letters, digits or '.'."""
    return isinstance(kind, str) and JOB_KIND.fullmatch(kind) is not None


def collision_key(name):
    """NFC plus case folding (the app uses Foundation's case-insensitive folding; for ASCII and
    common Latin names both agree, which is all the real-use corpus contains)."""
    return unicodedata.normalize("NFC", name).casefold()


def verify_s06(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()
    scalar = lambda sql, *a: connection.execute(sql, a).fetchone()[0]

    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    version = rows("SELECT schema_version, min_reader, min_writer FROM catalog_info")
    migrations = sorted(identifier for (identifier,) in rows("SELECT identifier FROM grdb_migrations"))
    problems = []
    # S07: schema 7 keeps every v6 object (the expected record follows the package's own schema).
    expected_schema = catalog_versions.registered_from(version[0][0] if version else None, 6)
    if version != [(expected_schema, 1, expected_schema)]:
        problems.append({"version": version})
    if migrations != catalog_versions.migrations(expected_schema):
        problems.append({"migrations": migrations})
    if not V6_TABLES <= tables:
        problems.append({"missingTables": sorted(V6_TABLES - tables)})
    # jobs.kind is an open, bounded token from v6 (orchestrator note 2026-10-02): later slices add
    # kinds without a rebuild. Every stored kind must still follow the bounded text rule.
    kinds = sorted({kind for (kind,) in rows("SELECT DISTINCT kind FROM jobs")}, key=repr) if "jobs" in tables else []
    bad_kinds = [kind for kind in kinds if not valid_job_kind(kind)]
    if bad_kinds:
        problems.append({"kinds": [repr(kind) for kind in bad_kinds]})
    if problems or not V6_TABLES <= tables:
        report.check("V71-catalog-exports", "schema ≥6 with jobs (rebuilt), output_roots and job_items", False,
                     {"version": [expected_schema, 1, expected_schema]}, problems)
        return

    export_jobs = rows("SELECT job_id, state, generation, intent, intent_hash, error_code, retry_count FROM jobs WHERE kind = 'export' ORDER BY enqueue_sequence")
    job_facts = []
    for job_id, state, generation, intent, intent_hash, error_code, retry_count in export_jobs:
        job_problems = []
        if state not in EXPORT_JOB_STATES:
            job_problems.append(f"state {state}")
        if hashlib.sha256(intent).digest() != intent_hash:
            job_problems.append("intent_hash != SHA-256(intent)")
        try:
            parsed = json.loads(intent)
        except ValueError:
            parsed = None
            job_problems.append("intent is not JSON")
        if parsed is not None:
            canonical = json.dumps(parsed, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
            if canonical != intent:
                job_problems.append("intent is not sorted-key compact JSON")
            # S21a: schema 2 (one or more configurations with schema 2 settings); schema 1 is S06's.
            if parsed.get("schema") not in (1, 2) or parsed.get("jobID") != str_uuid(job_id):
                job_problems.append("intent schema/jobID")
            if parsed.get("schema") == 2:
                configs = parsed.get("configs")
                if not isinstance(configs, list) or not configs or any(
                        not isinstance(c, dict) or c.get("index") != i or (c.get("settings") or {}).get("schema") != 2
                        for i, c in enumerate(configs)):
                    job_problems.append("intent configs")
        if state == "failed" and error_code not in ("diskFull", "permissionDenied", "databaseFailure"):
            job_problems.append(f"failed with error_code {error_code}")
        counts = dict(rows("SELECT state, count(*) FROM job_items WHERE job_id = ? GROUP BY state", job_id))
        total = scalar("SELECT count(*) FROM job_items WHERE job_id = ?", job_id)
        if sum(counts.values()) != total or not set(counts) <= ITEM_STATES:
            job_problems.append({"counts": counts, "total": total})
        ids = [item_id for (item_id,) in rows("SELECT item_id FROM job_items WHERE job_id = ? ORDER BY item_id", job_id)]
        if ids != list(range(len(ids))):
            job_problems.append("item_id not contiguous from 0")
        if counts.get("promoting", 0) > 1:
            job_problems.append(f"{counts['promoting']} promoting items")
        if parsed is not None:
            # S21d: a fan-out job has targets × configurations items (item = target × configs + config).
            config_count = 1 if parsed.get("schema") == 1 else len(parsed.get("configs") or [None])
            if (parsed.get("targetCount") or 0) * config_count != total:
                job_problems.append({"targetCount": parsed.get("targetCount"), "configs": config_count, "items": total})
            if parsed.get("outputCount") != total - counts.get("skipped", 0):
                job_problems.append({"outputCount": parsed.get("outputCount"), "nonSkipped": total - counts.get("skipped", 0)})
        if state == "completed" and (counts.get("pending", 0) or counts.get("promoting", 0)):
            job_problems.append("completed with open items")
        if state == "cancelled" and counts.get("pending", 0):
            job_problems.append("cancelled with pending items")
        if getattr(args, "no_active_jobs", False) and state in ("queued", "running"):
            job_problems.append(f"job left {state}")
        job_facts.append({"job": job_id.hex(), "state": state, "generation": generation, "counts": counts, "retries": retry_count,
                          "problems": job_problems})

    item_problems = []
    reserved = {}
    for (job_id, item_id, state, name, key, root, hash_, size, width, height, depth, provenance, outcome_code, suffix, subpath,
         revision, variant) in rows(
            """SELECT job_id, item_id, state, output_name, output_key, output_root_id, output_hash, output_bytes, output_width,
                      output_height, output_bit_depth, provenance, outcome_code, name_suffix, output_subpath, revision_id, variant_id
               FROM job_items"""):
        where = {"job": job_id.hex(), "item": item_id}
        expected_key = hashlib.sha256(collision_key(name if not subpath else subpath + "/" + name).encode()).digest()
        if key != expected_key and name.isascii():
            item_problems.append({**where, "problem": "output_key != SHA-256(NFC+casefold(name))"})
        has_facts = hash_ is not None and size is not None and width is not None and height is not None and depth is not None and provenance is not None
        if (state in ("promoting", "succeeded")) != has_facts:
            item_problems.append({**where, "problem": f"facts presence wrong for {state}"})
        if state == "failed" and not outcome_code:
            item_problems.append({**where, "problem": "failed without outcome_code"})
        if name.startswith(".") or "/" in name or len(name.encode()) > 255 or name.startswith(".truongroom-export-"):
            item_problems.append({**where, "problem": "refused output name"})
        if suffix is not None and not name.rsplit(".", 1)[0].endswith(f"-{suffix}"):
            item_problems.append({**where, "problem": f"name_suffix {suffix} not in the name"})
        if provenance is not None:
            try:
                parsed = json.loads(provenance)
                if not isinstance(parsed, dict) or "decoderVersion" not in parsed or "encoder" not in parsed:
                    item_problems.append({**where, "problem": "provenance lacks decoderVersion/encoder"})
                if str_uuid(revision) in provenance.decode("utf-8", "replace"):
                    item_problems.append({**where, "problem": "provenance carries a revision ID"})
            except ValueError:
                item_problems.append({**where, "problem": "provenance is not JSON"})
        if state in ("pending", "promoting", "failed"):
            slot = (root, key)
            if slot in reserved:
                item_problems.append({**where, "problem": "two open items reserve one name", "other": reserved[slot]})
            reserved[slot] = where
    revisions = scalar("SELECT count(*) FROM revisions")
    events = scalar("SELECT count(*) FROM history_events")
    artifacts = scalar("SELECT count(*) FROM artifacts") if "artifacts" in tables else 0
    history_problem = None
    expected_counts = getattr(args, "expect_history_counts", None)
    if expected_counts:
        expected = json.loads(expected_counts)
        actual = {"revisions": revisions, "history_events": events, "artifacts": artifacts}
        if any(expected.get(k) is not None and expected[k] != actual[k] for k in actual):
            history_problem = {"expected": expected, "actual": actual}
    export_commands = scalar("SELECT count(*) FROM commands WHERE kind LIKE 'export.%'")
    enqueues = scalar("SELECT count(*) FROM commands WHERE kind = 'export.enqueue'")
    command_problem = None if enqueues == len(export_jobs) else {"enqueueCommands": enqueues, "exportJobs": len(export_jobs)}
    facts["exportJobs"] = job_facts
    facts["exportCommands"] = export_commands
    failed_jobs = [job for job in job_facts if job["problems"]]
    ok = not failed_jobs and not item_problems and history_problem is None and command_problem is None
    report.check("V71-catalog-exports",
                 "schema 6; export intents hashed and canonical; count identity; contiguous item IDs; ≤1 promoting per job; facts exactly on "
                 "promoting/succeeded; one open item per (root, name key); provenance without revision IDs; one export.enqueue command per "
                 "job; revisions/history/artifacts unchanged by export (when expected counts are given)",
                 ok, {"problems": []},
                 {"jobs": failed_jobs[:20], "items": item_problems[:20], "history": history_problem, "commands": command_problem})


def str_uuid(blob):
    if blob is None or len(blob) != 16:
        return ""
    hexed = blob.hex()
    return f"{hexed[0:8]}-{hexed[8:12]}-{hexed[12:16]}-{hexed[16:20]}-{hexed[20:32]}"
