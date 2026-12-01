/// Migration v7 (S07): background preview-build job intents (S07 brief section 3; ADR-039 item 4,
/// ADR-044 item 1; C7-17: the next free version after S05b's v5 and S06's v6).
///
/// Previews are reconstructible cache data, so a job persists only its **intent**, never per-item
/// rows: the `jobs` row (kind `previewBuild`, admitted by v6's rebuilt `jobs`, so no rebuild is
/// needed) plus, here:
///
/// - `preview_build_jobs`: one row per preview job, its scope kind, the import job it follows
///   (unique: one preview job per import) or the frozen selection's size, and the user's Pause
///   (persisted: a paused job stays paused across launches).
/// - `preview_build_scope`: the frozen selection of a `selection` scope (variant IDs in order). An
///   `importJob` scope has no rows here: it is the import's `imported` items, walked by keyset.
///
/// The import scope's keyset walk uses v2's `import_items_pending(job_id,state,ordinal)` index and
/// v2's `variants_asset(asset_id,variant_id)`; no new index is needed.
///
/// Triggers keep the links typed: a `preview_build_jobs` row needs a `previewBuild` job, and its
/// `import_job_id` an `import` job. Left to the application and the verifier (V73): the intent
/// hash, `scope_count` = number of scope rows, ordinals contiguous from 0, no scope rows for an
/// import scope, `jobs.generation` only increases, a `cancelled` job is never resumed.
///
/// `minimumReader: 1`, `minimumWriter: 7`: a v6 writer would neither resume nor cancel preview jobs
/// consistently, so it must not write a v7 catalog. FROZEN once shipped:
/// `Tests/Fixtures/catalog/schema-v7.sql` must keep matching.
enum V7PreviewBuildSchema {
    static let identifier = "v7"

    // BEGIN V7 DDL
    static let ddl = """
        CREATE TABLE preview_build_jobs(
         job_id BLOB PRIMARY KEY NOT NULL REFERENCES jobs(job_id),
         scope_kind TEXT NOT NULL CHECK(scope_kind IN ('importJob','selection')),
         import_job_id BLOB UNIQUE REFERENCES jobs(job_id),
         scope_count INTEGER CHECK(scope_count IS NULL OR scope_count BETWEEN 0 AND 100000),
         user_paused INTEGER NOT NULL CHECK(user_paused IN (0,1)),
         CHECK((scope_kind='importJob') = (import_job_id IS NOT NULL)),
         CHECK((scope_kind='selection') = (scope_count IS NOT NULL)),
         CHECK(import_job_id IS NULL OR import_job_id<>job_id)
        ) WITHOUT ROWID;
        CREATE TABLE preview_build_scope(
         job_id BLOB NOT NULL REFERENCES preview_build_jobs(job_id),
         ordinal INTEGER NOT NULL CHECK(ordinal>=0),
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         PRIMARY KEY(job_id,ordinal),
         UNIQUE(job_id,variant_id)
        ) WITHOUT ROWID;
        CREATE TRIGGER preview_build_jobs_kind BEFORE INSERT ON preview_build_jobs
         WHEN (SELECT kind FROM jobs WHERE job_id=NEW.job_id) IS NOT 'previewBuild'
         BEGIN SELECT RAISE(ABORT,'preview_build_jobs needs a previewBuild job'); END;
        CREATE TRIGGER preview_build_jobs_import_kind BEFORE INSERT ON preview_build_jobs
         WHEN NEW.import_job_id IS NOT NULL AND (SELECT kind FROM jobs WHERE job_id=NEW.import_job_id) IS NOT 'import'
         BEGIN SELECT RAISE(ABORT,'preview_build_jobs.import_job_id needs an import job'); END;
        """
    // END V7 DDL
}
