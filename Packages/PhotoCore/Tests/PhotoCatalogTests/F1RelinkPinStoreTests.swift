import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// ADR-147 item 1 (orchestrator ruling 2026-11-24): a relink merge brings a Lightroom baseline that was unresolved at import
/// (an offline original, `baselinePinUnresolved`) online, so its re-created baseline is pinned to the found file's decoder,
/// and its re-created head (edits made on the Smart Preview proxy) and snapshots keep that pin; the relink.variant intent
/// names the pin and its result the OS RAW identity. Older revisions are never rewritten. Without a resolved pin the
/// re-created baseline stays unresolved and says so; a pre-F1 import (no marker) is re-created exactly as before. Each
/// scenario ends with the independent verifier (V-L6, V-L17, V-L21, V146).
@Suite("ADR-147: a relink merge pins a Lightroom baseline unresolved at import", .serialized)
struct F1RelinkPinStoreTests {
    typealias B = S23bLightroomImportStoreTests
    typealias C = S23cLightroomRelinkStoreTests
    static let pin = ImportBaselinePin(providerID: "apple.cirawfilter", decoderVersion: "8")

    struct Merged {
        let f: B.Fixture
        let oldVariant: VariantID
        let oldBaselineBytes: Data
        let new: VariantID
    }

    /// Imports one offline master (baseline +0.20, a neutral snapshot; `marked`: its intent says unresolved), edits it on its
    /// proxy (+0.55, unpinned), then relinks it to a file byte-identical to the catalog's first photo (a merge) with `pin`.
    static func merged(_ name: String, marked: Bool, pin: ImportBaselinePin?) async throws -> Merged {
        let f = try await B.started(name)
        let store = f.catalog.store
        let summary = try #require(try await store.lightroomImportSummary(importID: f.importID))
        var photo = try B.masterCommit(f, lr: 201, global: "G-201", hundredths: 20, snapshot: true)
        photo.baselinePinUnresolved = marked
        _ = try await store.commitLightroomWindow(LightroomImportWindow(
            importID: f.importID, jobID: f.jobID, generation: summary.generation, commandID: CommandID(), pass: .masters, photos: [photo], skipped: [],
            lastIDLocal: 201
        ))
        let offlineAsset = try await B.asset(of: photo.variantID, store)
        let edited = try S05.recipe(asset: offlineAsset, hundredths: 55, pinned: false)
        let editBytes = try RecipeEncoder.encode(edited)
        _ = try await store.commitRevision(RevisionCommit(
            commandID: CommandID(), kind: EditCommandKind.exposure, intent: Data(#"{"proxy":true}"#.utf8), variantID: photo.variantID,
            baseRevisionID: photo.revisionID, expectedGeneration: try VariantGeneration(0), newRevisionID: RevisionID(), historyEventID: HistoryEventID(),
            action: .edit, label: "Exposure", recipe: editBytes, recipeHash: try B.digest([UInt8](editBytes)), completesGesture: nil,
            provenance: CommandProvenance(osRawIdentity: nil)
        ))
        let existing = f.catalog.photos[0]
        let root = C.root()
        var item = C.item(offlineAsset, try C.file(root, path: "2026/G-201.CR3", hash: existing.sourceHash, key: "another place",
                                                   size: existing.locationFacts.byteLength))
        item.pin = pin
        item.osRawIdentity = pin == nil ? nil : "26A-F1-TEST"
        let ack = try await store.commitLightroomRelink(LightroomRelinkWindow(commandID: CommandID(), root: root, items: [item]))
        #expect(ack.results[offlineAsset] == .merged)
        return Merged(f: f, oldVariant: photo.variantID, oldBaselineBytes: photo.recipe, new: try #require(ack.mergedVariants[photo.variantID]))
    }

    /// (kind, intent text, result text, recipe pinned) of every revision the relink re-created on `variant`.
    static func recreated(_ m: Merged) async throws -> [(kind: String, intent: String, result: String, pinned: Bool)] {
        try await m.f.catalog.store.pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT c.kind, c.intent, c.result, r.recipe FROM revisions r JOIN commands c ON c.command_id = r.command_id
                WHERE r.variant_id = ? ORDER BY r.sequence
                """, arguments: [StoredValues.blob(m.new)]).map { row in
                let recipe = String(decoding: Data.fromDatabaseValue(row[3])!, as: UTF8.self)
                return (String.fromDatabaseValue(row[0])!, String(decoding: Data.fromDatabaseValue(row[1])!, as: UTF8.self),
                        String(decoding: Data.fromDatabaseValue(row[2])!, as: UTF8.self), recipe.contains(#""decoderSelection":"pinned""#))
            }
        }
    }

    @Test("Unresolved at import, pin resolved at relink: the re-created baseline, head and snapshot are pinned and name it; the old rows are untouched")
    func pinnedAtRelink() async throws {
        let m = try await Self.merged("adr147-relink-pin", marked: true, pin: Self.pin)
        defer { m.f.catalog.workspace.remove() }
        let rows = try await Self.recreated(m)
        #expect(rows.map(\.kind).sorted() == ["lightroom.relink.edits", "lightroom.relink.snapshot", "lightroom.relink.variant"])
        #expect(rows.allSatisfy { $0.pinned }, "baseline, head and snapshot are pinned (a child keeps its parent's pin)")
        #expect(rows.allSatisfy { $0.intent.contains(#""baselinePin":{"decoderVersion":"8","providerID":"apple.cirawfilter"}"#) })
        #expect(rows.first { $0.kind == "lightroom.relink.variant" }?.result.contains(#""osRawIdentity":"26A-F1-TEST""#) == true)
        let oldBaseline = try await m.f.catalog.store.pool.read { db in
            try Data.fetchOne(db, sql: "SELECT r.recipe FROM revisions r JOIN variants v ON v.baseline_revision = r.revision_id WHERE v.variant_id = ?",
                              arguments: [StoredValues.blob(m.oldVariant)])
        }
        #expect(oldBaseline == m.oldBaselineBytes, "the import's baseline is never rewritten")
        try await S20cVariantStoreTests.expectVerified(m.f.catalog)
    }

    @Test("Unresolved at import and still unresolved (no pin): the re-created baseline is unpinned and says so")
    func stillUnresolved() async throws {
        let m = try await Self.merged("adr147-relink-unresolved", marked: true, pin: nil)
        defer { m.f.catalog.workspace.remove() }
        let rows = try await Self.recreated(m)
        #expect(rows.allSatisfy { !$0.pinned })
        #expect(rows.first { $0.kind == "lightroom.relink.variant" }?.intent.contains(#""baselinePinUnresolved":true"#) == true)
        #expect(!rows.contains { $0.result.contains("osRawIdentity") })
        try await S20cVariantStoreTests.expectVerified(m.f.catalog)
    }

    @Test("A pre-F1 import (no marker) is re-created exactly as before, even with a pin at hand")
    func legacyUnchanged() async throws {
        let m = try await Self.merged("adr147-relink-legacy", marked: false, pin: Self.pin)
        defer { m.f.catalog.workspace.remove() }
        let rows = try await Self.recreated(m)
        #expect(rows.allSatisfy { !$0.pinned && !$0.intent.contains("baselinePin") && !$0.result.contains("osRawIdentity") })
        try await S20cVariantStoreTests.expectVerified(m.f.catalog)
    }
}
