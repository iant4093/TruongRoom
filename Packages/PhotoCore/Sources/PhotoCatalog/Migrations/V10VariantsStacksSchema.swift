/// Migration v10 (S20c): virtual copies and stacks (S20 brief sections 4.1 and 5.1, accepted by
/// the orchestrator with C20-1…25; ADR-051). Dispatched as v11 (v9 S19b, v10 S19c); renumbered
/// contiguously at integration: S19b is v8, S19c v9, S20c v10.
///
/// - `variants.created_sequence`: when the variant was made (the master: its import sequence; a
///   copy: its `variant.createCopy` command). The grid orders an asset's variants by it, master
///   first (C20-4), over `variants_asset_order`. Backfilled from the first revision's sequence.
/// - `variants.copy_of_variant` / `copy_of_revision`: a virtual copy names the variant and the
///   Saved head it was made from (NULL for a master; a Lightroom-imported copy has no known
///   revision, S23).
/// - `variants.baseline_revision`: the Reset / Before / "Edited" target (C20-3, C20-17). A master's
///   import baseline; a copy's is its master's baseline (a plain FK, not composite, on purpose).
///   Backfilled from each variant's parentless first revision. SQLite cannot add a NOT NULL column
///   without a default, so the application and the verifier (V104) require it to be set.
/// - `variants_label`: copy names are unique per asset (the master's is '').
/// - `stacks` / `stack_members`: folder stacks (kind 'folder', scope x''; 'collection' reserved).
///   Positions are contiguous from 0 (0 = the top), a variant is in at most one stack per scope,
///   and a member's scope must be its stack's (the composite foreign key). Rows of photos removed
///   from the catalog stay dormant, like collection memberships, so ⌘Z of the removal restores the
///   stack exactly; the display and the rules count live members only.
///
/// Left to the application and the verifier (V104–V107): baseline set on every variant and equal
/// to the source's for a copy; a copy of the same asset; labels "Copy N" or user names; ≥2 rows per
/// stack; contiguous positions; every live member's primary location in one folder; the stack
/// rows equal a replay of the stack ops.
///
/// `minimumReader: 1`, `minimumWriter: 10`: an older writer would create variants without these
/// columns and ignore stacks; an older reader shows copies as photos and stacks flat (read-only,
/// informational, as C19-17). FROZEN once shipped: `Tests/Fixtures/catalog/schema-v10.sql` must
/// keep matching.
enum V10VariantsStacksSchema {
    static let identifier = "v10"
    static let version: UInt32 = 10

    // BEGIN V10 DDL
    static let ddl = """
        ALTER TABLE variants ADD COLUMN created_sequence INTEGER NOT NULL DEFAULT 0 CHECK(created_sequence>=0);
        ALTER TABLE variants ADD COLUMN copy_of_variant BLOB REFERENCES variants(variant_id);
        ALTER TABLE variants ADD COLUMN copy_of_revision BLOB REFERENCES revisions(revision_id);
        ALTER TABLE variants ADD COLUMN baseline_revision BLOB REFERENCES revisions(revision_id);
        UPDATE variants SET
         created_sequence = (SELECT min(r.sequence) FROM revisions r WHERE r.variant_id = variants.variant_id),
         baseline_revision = (SELECT r.revision_id FROM revisions r WHERE r.variant_id = variants.variant_id AND r.parent_revision IS NULL
                              ORDER BY r.sequence LIMIT 1);
        CREATE UNIQUE INDEX variants_asset_order ON variants(asset_id, created_sequence, variant_id);
        CREATE UNIQUE INDEX variants_label ON variants(asset_id, label);
        CREATE INDEX variants_copy_of ON variants(copy_of_variant) WHERE copy_of_variant IS NOT NULL;
        CREATE TABLE stacks(
         stack_id BLOB PRIMARY KEY NOT NULL CHECK(length(stack_id)=16),
         kind TEXT NOT NULL CHECK(typeof(kind)='text' AND length(kind) BETWEEN 1 AND 32),
         scope_key BLOB NOT NULL CHECK(length(scope_key) IN (0,16)),
         collapsed INTEGER NOT NULL DEFAULT 1 CHECK(collapsed IN (0,1)),
         created_sequence INTEGER NOT NULL CHECK(created_sequence>0),
         UNIQUE(stack_id, scope_key)
        );
        CREATE TABLE stack_members(
         stack_id BLOB NOT NULL,
         scope_key BLOB NOT NULL,
         variant_id BLOB NOT NULL REFERENCES variants(variant_id),
         position INTEGER NOT NULL CHECK(position>=0),
         PRIMARY KEY(stack_id, variant_id),
         UNIQUE(stack_id, position),
         UNIQUE(scope_key, variant_id),
         FOREIGN KEY(stack_id, scope_key) REFERENCES stacks(stack_id, scope_key)
        ) WITHOUT ROWID;
        CREATE INDEX stack_members_variant ON stack_members(variant_id, stack_id);
        """
    // END V10 DDL
}
