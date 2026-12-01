"""S07 catalog checks (V73) for verify_catalog.py: schema 7, background preview-build job intents.

Standard library only; reads the catalog read-only through the connection verify_catalog.py
opened. Independent of the app: the expectations come from the S07 brief section 3, ADR-044 and
the golden schema, never from app code. Only intent is persisted (no per-item rows): progress and
the preview files themselves are checked by s07_realuse.py against the cache folder.
"""

import catalog_versions
import hashlib
import json

import catalog_versions  # the registered schema versions (8 is reserved and unused)

V7_TABLES = {"preview_build_jobs", "preview_build_scope"}
V7_ID_COLUMNS = {
    "preview_build_jobs": ["job_id", "import_job_id"],
    "preview_build_scope": ["job_id", "variant_id"],
}
V7_HASH_COLUMNS = {}
PREVIEW_JOB_STATES = {"queued", "running", "interrupted", "cancelled", "completed", "failed"}
LONG_EDGES = [1024, 256]  # ADR-044 item 1: 1024 px and 256 px only (2560 px is made on open)


def str_uuid(blob):
    if blob is None or len(blob) != 16:
        return ""
    hexed = blob.hex()
    return f"{hexed[0:8]}-{hexed[8:12]}-{hexed[12:16]}-{hexed[16:20]}-{hexed[20:32]}"


def verify_s07(connection, report, facts, args, package):
    rows = lambda sql, *a: connection.execute(sql, a).fetchall()

    tables = {name for (name,) in rows("SELECT name FROM sqlite_master WHERE type = 'table'")}
    version = rows("SELECT schema_version, min_reader, min_writer FROM catalog_info")
    migrations = sorted(identifier for (identifier,) in rows("SELECT identifier FROM grdb_migrations"))
    problems = []
    # Later schemas keep every v7 object (the expected record follows the package's own schema).
    expected_schema = catalog_versions.registered_from(version[0][0] if version else None, 7)
    if version != [catalog_versions.values(expected_schema)]:
        problems.append({"version": version})
    if migrations != catalog_versions.migrations(expected_schema):
        problems.append({"migrations": migrations})
    if not V7_TABLES <= tables:
        problems.append({"missingTables": sorted(V7_TABLES - tables)})
    if problems:
        report.check("V73-catalog-preview-jobs", "schema ≥7 with preview_build_jobs and preview_build_scope", False,
                     {"version": list(catalog_versions.values(expected_schema))}, problems)
        return

    job_facts = []
    preview_jobs = rows("SELECT job_id, state, generation, intent, intent_hash, error_code FROM jobs WHERE kind = 'previewBuild' "
                        "ORDER BY enqueue_sequence")
    linked = {job_id for (job_id,) in rows("SELECT job_id FROM preview_build_jobs")}
    if {job_id for job_id, *_ in preview_jobs} != linked:
        problems.append("preview_build_jobs rows do not match the previewBuild jobs one to one")
    for job_id, state, generation, intent, intent_hash, error_code in preview_jobs:
        job_problems = []
        if state not in PREVIEW_JOB_STATES:
            job_problems.append(f"state {state}")
        if hashlib.sha256(intent).digest() != intent_hash:
            job_problems.append("intent_hash != SHA-256(intent)")
        try:
            parsed = json.loads(intent)
        except ValueError:
            parsed = None
            job_problems.append("intent is not JSON")
        row = connection.execute("SELECT scope_kind, import_job_id, scope_count, user_paused FROM preview_build_jobs WHERE job_id = ?",
                                 (job_id,)).fetchone()
        scope_rows = rows("SELECT ordinal, variant_id FROM preview_build_scope WHERE job_id = ? ORDER BY ordinal", job_id)
        if parsed is not None and row is not None:
            scope_kind, import_job, scope_count, paused = row
            canonical = json.dumps(parsed, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
            if canonical != intent:
                job_problems.append("intent is not sorted-key compact JSON")
            if parsed.get("schema") != 1 or parsed.get("jobID") != str_uuid(job_id):
                job_problems.append("intent schema/jobID")
            if parsed.get("scope") != scope_kind:
                job_problems.append("intent scope != scope_kind")
            if parsed.get("longEdges") != LONG_EDGES:
                job_problems.append(f"longEdges {parsed.get('longEdges')} (ADR-044: [1024, 256])")
            if not isinstance(parsed.get("createdUnixMilliseconds"), int) or parsed["createdUnixMilliseconds"] <= 0:
                job_problems.append("createdUnixMilliseconds")
            if scope_kind == "importJob":
                if parsed.get("importJobID") != str_uuid(import_job):
                    job_problems.append("intent importJobID != import_job_id")
                kind = connection.execute("SELECT kind FROM jobs WHERE job_id = ?", (import_job,)).fetchone()
                if kind is None or kind[0] != "import":
                    job_problems.append("import_job_id is not an import job")
                if scope_rows:
                    job_problems.append(f"{len(scope_rows)} scope rows on an import scope")
            else:
                if scope_count != len(scope_rows):
                    job_problems.append(f"scope_count {scope_count} != {len(scope_rows)} scope rows")
                if [ordinal for ordinal, _ in scope_rows] != list(range(len(scope_rows))):
                    job_problems.append("scope ordinals not contiguous from 0")
                manifest = hashlib.sha256(b"".join(variant for _, variant in scope_rows)).hexdigest()
                if parsed.get("manifestHash") != manifest:
                    job_problems.append("manifestHash != SHA-256(variant IDs in order)")
            if paused not in (0, 1):
                job_problems.append("user_paused")
        if state == "failed" and error_code != "previewCacheFull":
            job_problems.append(f"failed with error_code {error_code}")
        if state != "failed" and error_code is not None:
            job_problems.append(f"{state} with error_code {error_code}")
        # A cancelled job is never resumed: its generation moved at cancel and it stays cancelled.
        job_facts.append({"job": job_id.hex()[:8], "state": state, "generation": generation,
                          "scope": row[0] if row else None, "selectionCount": row[2] if row else None,
                          "paused": bool(row[3]) if row else None, "problems": job_problems})
        if job_problems:
            problems.append({"job": job_id.hex()[:8], "problems": job_problems})
    facts["previewJobs"] = job_facts
    report.check("V73-catalog-preview-jobs",
                 "schema 7; one preview_build_jobs row per previewBuild job; canonical intents with longEdges [1024, 256]; import scopes "
                 "name an import job and hold no scope rows; selection scopes are contiguous and match their manifest hash; failed only "
                 "with previewCacheFull",
                 not problems, [], problems[:20])
