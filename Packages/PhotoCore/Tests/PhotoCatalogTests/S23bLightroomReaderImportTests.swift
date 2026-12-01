import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import PhotoParsers
import Testing
@testable import PhotoCatalog

/// S23b: the import reads of the hardened read-only Lightroom reader (S23 brief sections 4 and 5)
/// on the synthetic catalogs of Tests/Fixtures/lrcat/make_synthetic_lrcat.py (staged by the test,
/// as S23a's reader tests do): the catalog identity, structure (roots, folders, collections by
/// role with their smart rules, the keyword tree without its root tag, synonyms), pages of masters
/// then virtual copies with everything a photo commits, collection ranks, history and snapshots,
/// the byte budget, stacks by `id_global`, and that a catalog without the identity variable falls
/// back to its first photo.
@Suite("S23b Lightroom reader: import reads", .serialized)
struct S23bLightroomReaderImportTests {
    static let standard = "standard-1504001/Synthetic.lrcat"

    static func open(_ relative: String, _ workspace: TestWorkspace) throws -> any LightroomCatalogImportSource {
        let staged = try LightroomFixtures.stage(try LightroomFixtures.catalog(relative), in: workspace)
        return try GRDBLightroomCatalogSourceFactory().openForImport(staged)
    }

    static func allPages(_ source: any LightroomCatalogImportSource, pass: LightroomPhotoPass, budget: Int = 48 << 20) throws -> [[LightroomPhotoImportRecord]] {
        var pages: [[LightroomPhotoImportRecord]] = []
        var after = Int64.min
        while true {
            let page = try source.importPage(pass: pass, after: after, limit: 32, byteBudget: budget)
            guard let last = page.last else { break }
            #expect(page.count <= 32)
            pages.append(page)
            after = last.id
        }
        return pages
    }

    @Test("structure: identity, roots, folders, collections by role, keywords without the root tag")
    func structure() throws {
        let workspace = try TestWorkspace("s23b-reader-structure")
        defer { workspace.remove() }
        let source = try Self.open(Self.standard, workspace)
        defer { source.close() }
        let structure = try source.catalogStructure()
        #expect(structure.identity == LightroomCatalogIdentity(value: "lr:SYNTHETIC-STORE-1504001-0001", source: .storeProvider))
        #expect(structure.roots.map(\.id) == [1, 2])
        #expect(structure.folders.map(\.id) == [10, 11, 20])
        #expect(structure.photoCount == 15 && structure.masterCount == 12 && structure.stackCount == 2, "ADR-129 item 6: copy 115 of 110")
        let roles = Dictionary(uniqueKeysWithValues: structure.collections.map { ($0.id, $0.role) })
        #expect(roles[300] == .set && roles[301] == .regular && roles[302] == .smart && roles[303] == .smart && roles[304] == .otherModule
                && roles[305] == .otherModule && roles[306] == .internalSystem && roles[307] == .quick && roles[308] == .regular)
        #expect(structure.collections.first { $0.id == 304 }?.origin == "Book")
        let publish = try #require(structure.collections.first { $0.id >= LightroomCollectionRecord.publishOffset })
        #expect(publish.role == .otherModule && publish.origin == "Publish" && publish.name == "Synthetic Publish")
        let smart = try #require(structure.collections.first { $0.id == 302 })
        #expect(smart.smartRule.map { String(decoding: $0, as: UTF8.self).contains("labelColor") } == true && !smart.smartRuleUnreadable)
        #expect(structure.collections.first { $0.id == 301 }?.memberCount == 3 && structure.collections.first { $0.id == 307 }?.memberCount == 2)
        let keywords = Dictionary(uniqueKeysWithValues: structure.keywords.map { ($0.id, $0) })
        #expect(keywords[200] == nil, "the root tag is not a keyword")
        #expect(keywords[201]?.parentID == nil && keywords[202]?.parentID == 201 && keywords[203]?.parentID == 202)
        #expect(keywords[203]?.synonyms == ["Miyako"] && keywords[202]?.synonyms == ["Nippon"])
        #expect(keywords[204]?.isPerson == true && keywords[204]?.parentID == nil)
        #expect(keywords[205]?.parentID == 206 && keywords[206]?.parentID == 205, "a parent cycle is reported as stored; the planner breaks it")
    }

    @Test("pages: masters then virtual copies, each with file, develop text, keywords, memberships, metadata, snapshots and history")
    func pages() throws {
        let workspace = try TestWorkspace("s23b-reader-pages")
        defer { workspace.remove() }
        let source = try Self.open(Self.standard, workspace)
        defer { source.close() }
        let masters = try Self.allPages(source, pass: .masters).flatMap { $0 }
        let copies = try Self.allPages(source, pass: .copies).flatMap { $0 }
        #expect(masters.map(\.id) == Array(101...112))
        #expect(copies.map(\.id) == [113, 114, 115])
        #expect(copies.map(\.masterGlobalID) == ["00000000-0000-4000-8000-000000000101", "00000000-0000-4000-8000-000000000102",
                                                  "00000000-0000-4000-8000-000000000110"])
        // ADR-129 item 6: copy 115's row repeats its master's Lightroom orientation (BC) and size.
        #expect(copies.last.map { $0.orientation == "BC" && $0.width == 6960 && $0.height == 4640 } == true)
        #expect(copies.allSatisfy { $0.file == nil && $0.isVirtualCopy })
        let first = try #require(masters.first)
        #expect(first.globalID == "00000000-0000-4000-8000-000000000101")
        #expect(first.file == LightroomPhotoFile(rootID: 1, folderID: 10, relativePath: "2026/SYN_0001.CR3", fileName: "SYN_0001.CR3", md5: nil))
        #expect(first.fileFormat == "RAW" && first.orientation == "AB" && first.width == 6960 && first.height == 4640)
        #expect(first.captureTime == "2026-01-02T03:04:05.67" && first.rating == 5 && first.pick == 1 && first.colorLabel == "Red")
        #expect(first.develop.bytes.map { String(decoding: $0, as: UTF8.self).hasPrefix("s = {") } == true)
        #expect(Set(first.keywordIDs) == [203, 204])
        #expect(first.memberships.map(\.collectionID) == [301])
        #expect(first.caption == "A synthetic caption" && first.copyright == "© Synthetic" && first.hasGPS)
        #expect(first.metadataPacket.bytes.map { String(decoding: $0, as: UTF8.self).contains("Synthetic City") } == true)
        #expect(first.snapshots.map(\.name) == ["Before"] && first.snapshots.first?.settings.bytes != nil)
        #expect(first.history.map(\.name) == ["Import", "Exposure", "Corrupt"])
        #expect(first.history.map { $0.settingsSHA256 != nil } == [true, true, false])
        let byID = Dictionary(uniqueKeysWithValues: masters.map { ($0.id, $0) })
        #expect(byID[107]?.develop.bytes.map { String(decoding: $0, as: UTF8.self).hasPrefix("s = {") } == true, "a framed BLOB is decoded")
        #expect(byID[112]?.develop == .absent && byID[112]?.file == nil, "a NULL text is absent; no file record")
        #expect(byID[106]?.develop == .absent)
        #expect(byID[103]?.colorLabel == "Approved")
    }

    @Test("membership ranks follow positionInCollection over the whole collection; the byte budget shrinks pages but never empties them")
    func ranksAndBudget() throws {
        let workspace = try TestWorkspace("s23b-reader-ranks")
        defer { workspace.remove() }
        let source = try Self.open(Self.standard, workspace)
        defer { source.close() }
        let ranks = try source.membershipRanks(images: [101, 102, 113, 105, 106])
        #expect(ranks[102]?[301] == 0 && ranks[101]?[301] == 1 && ranks[113]?[301] == 2)
        #expect(ranks[105]?[307] == 0 && ranks[106]?[307] == 1)
        let tight = try Self.allPages(source, pass: .masters, budget: 1)
        #expect(tight.allSatisfy { $0.count == 1 }, "a 1-byte budget holds one photo per page")
        #expect(tight.flatMap { $0 }.map(\.id) == Array(101...112))
    }

    // Follow-up round 2 (item 1): N of Resume's folder choice.
    @Test("remaining photos under roots: masters after the cursor whose file is under them, plus every copy of such a master")
    func remainingPhotoCount() throws {
        let workspace = try TestWorkspace("s23b-reader-remaining")
        defer { workspace.remove() }
        let source = try Self.open(Self.standard, workspace)
        defer { source.close() }
        // Root 1 (folders 10, 11): masters 101…107 and the copies 113 (of 101) and 114 (of 102). Root 2 (folder 20):
        // masters 108…111 (112 has no file record) and the copy 115 (of 110; ADR-129 item 6).
        #expect(try source.remainingPhotoCount(underRoots: [1], mastersAfter: .min) == 9)
        #expect(try source.remainingPhotoCount(underRoots: [2], mastersAfter: .min) == 5)
        #expect(try source.remainingPhotoCount(underRoots: [1, 2], mastersAfter: .min) == 14)
        // After 103: masters 104…107 remain under root 1; the copies' masters were already read. Under root 2 all of
        // 108…111 remain, with 110's copy.
        #expect(try source.remainingPhotoCount(underRoots: [1], mastersAfter: 103) == 4)
        #expect(try source.remainingPhotoCount(underRoots: [2], mastersAfter: 103) == 5)
        #expect(try source.remainingPhotoCount(underRoots: [1, 2], mastersAfter: 112) == 0)
        #expect(try source.remainingPhotoCount(underRoots: [], mastersAfter: .min) == 0)
        #expect(try source.remainingPhotoCount(underRoots: [99], mastersAfter: .min) == 0)
    }

    @Test("stacks: members by id_global in position order")
    func stacks() throws {
        let workspace = try TestWorkspace("s23b-reader-stacks")
        defer { workspace.remove() }
        let source = try Self.open(Self.standard, workspace)
        defer { source.close() }
        let page = try source.stackPage(after: .min, limit: 32)
        #expect(page.map(\.id) == [400, 401])
        #expect(page[0].memberGlobalIDs == [101, 102, 105].map { "00000000-0000-4000-8000-000000000\($0)" })
        #expect(page[0].collapsed)
        #expect(try source.stackPage(after: 401, limit: 32).isEmpty)
    }

    @Test("a catalog without the identity variable is identified by its first photo; one without stack tables reads no stacks")
    func fallbacks() throws {
        let workspace = try TestWorkspace("s23b-reader-fallbacks")
        defer { workspace.remove() }
        let many = try Self.open("many/Many.lrcat", workspace)
        defer { many.close() }
        let identity = try many.catalogStructure().identity
        #expect(identity.source == .firstImage && identity.value.hasPrefix("lr-first:"))
        let missing = try GRDBLightroomCatalogSourceFactory().openForImport(
            try LightroomFixtures.stage(try LightroomFixtures.catalog("missing-column/MissingColumn.lrcat"), in: workspace, name: "missing")
        )
        defer { missing.close() }
        #expect(try missing.stackPage(after: .min, limit: 32).isEmpty)
        #expect(try missing.catalogStructure().keywords.isEmpty, "the keywords family is skipped when a required column is missing")
    }
}
