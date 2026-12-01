import Foundation
import GRDB
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoCatalog

/// Batch B1-G, decided work C (batch B1-E decision 5), the catalog half: a pending "same folder as
/// original" item of a running job is moved to the grant folder its original is in now, with a
/// free name there, in one transaction; the same compare-and-set as the other item mutations of a
/// running job; never out of or into a chosen folder, never into a revoked grant.
@Suite("Batch B1-G export store: a same-folder item follows its original", .serialized)
struct B1GCatalogTests {
    typealias S21d = S21dExportStoreTests

    static func sameFolderJob(_ catalog: S05.Catalog, grant: OutputRootRecord, subpath: String?) async throws -> (job: JobID, generation: Int64) {
        let plans = (0..<2).map { S21d.plan(catalog, photo: $0, config: 0, stem: "IMG_\($0)", root: grant.rootID, subpath: subpath) }
        let result = try await S21d.enqueue(catalog, plans: plans, configs: [S21d.config(0, mode: .sameAsOriginal, root: nil)], targets: 2,
                                            primary: grant.rootID, newRoots: [])
        let job = result.summary.jobID
        return (job, try await catalog.store.beginExportJob(job))
    }

    @Test("A pending item moves to its original's present folder with a free name there; its old reservation is released; nothing else of it changes")
    func relocates() async throws {
        let catalog = try await S05.catalog("b1g-relocate", photos: 2)
        defer { catalog.workspace.remove() }
        let grant = try await S21d.grant(catalog)
        let (job, generation) = try await Self.sameFolderJob(catalog, grant: grant, subpath: "day1")
        let old = ExportOutputLocation(rootID: grant.rootID, subpath: "day1")
        let now = ExportOutputLocation(rootID: grant.rootID, subpath: "Lisbon")
        let before = try await S06.items(catalog, job)
        #expect(before.map(\.outputSubpath) == ["day1", "day1"] && before.map(\.outputName) == ["IMG_0.jpg", "IMG_1.jpg"])

        // The renamed folder already holds a file called img_0.JPG: the item takes the next suffix there.
        let occupied = ExportOccupiedNames([now: [OutputNaming.collisionKey("img_0.JPG")]])
        let first = try await catalog.store.relocateExportItem(job: job, generation: generation, itemID: 0, attempt: before[0].attempt,
                                                               location: now, occupied: occupied)
        #expect(first.location == now && first.outputName == "IMG_0-2.jpg" && first.nameSuffix == 2 && first.state == .pending)
        #expect(first.itemToken == before[0].itemToken && first.variantID == before[0].variantID && first.revisionID == before[0].revisionID
            && first.recipeHash == before[0].recipeHash && first.settingsHash == before[0].settingsHash && first.attempt == before[0].attempt,
                "only the folder and the name change")
        let second = try await catalog.store.relocateExportItem(job: job, generation: generation, itemID: 1, attempt: before[1].attempt,
                                                                location: now, occupied: occupied)
        #expect(second.location == now && second.outputName == "IMG_1.jpg" && second.nameSuffix == nil)
        // Reservations follow the items: the old folder's names are free again.
        let reservedOld = try await catalog.store.reservedOutputKeys(location: old, names: ["IMG_0.jpg", "IMG_1.jpg"])
        #expect(reservedOld.isEmpty)
        let reservedNow = try await catalog.store.reservedOutputKeys(location: now, names: ["IMG_0-2.jpg", "IMG_1.jpg", "IMG_0.jpg"])
        #expect(reservedNow == [OutputNaming.collisionKey("IMG_0-2.jpg", subpath: "Lisbon"), OutputNaming.collisionKey("IMG_1.jpg", subpath: "Lisbon")])
        let locations = try await catalog.store.exportLocations(job: job)
        #expect(locations == [now])
        // Asking again for the folder the item is in changes nothing.
        let again = try await catalog.store.relocateExportItem(job: job, generation: generation, itemID: 0, attempt: before[0].attempt,
                                                               location: now, occupied: ExportOccupiedNames())
        #expect(again == first)
        // The root's own folder is a location too (no subpath).
        let top = try await catalog.store.relocateExportItem(job: job, generation: generation, itemID: 1, attempt: before[1].attempt,
                                                             location: ExportOutputLocation(rootID: grant.rootID, subpath: nil),
                                                             occupied: ExportOccupiedNames())
        #expect(top.outputSubpath == nil && top.outputName == "IMG_1.jpg")
        let commands = try await S05.count(catalog.store, "commands", where: "kind LIKE 'export.relocate%'")
        #expect(commands == 0, "an item mutation, not a ledger command")
    }

    @Test("Refused: another generation or attempt, a chosen folder on either side, an unsafe folder name, a revoked grant; the item stays as it was")
    func refusals() async throws {
        let catalog = try await S05.catalog("b1g-relocate-refusals", photos: 2)
        defer { catalog.workspace.remove() }
        let grant = try await S21d.grant(catalog)
        let (job, generation) = try await Self.sameFolderJob(catalog, grant: grant, subpath: "day1")
        let now = ExportOutputLocation(rootID: grant.rootID, subpath: "Lisbon")
        let before = try await S06.items(catalog, job)
        func attempt(generation: Int64, attempt: Int, location: ExportOutputLocation) async -> PhotoError? {
            await caughtPhotoErrorAsync {
                _ = try await catalog.store.relocateExportItem(job: job, generation: generation, itemID: 0, attempt: attempt, location: location,
                                                               occupied: ExportOccupiedNames())
            }
        }
        let otherGeneration = await attempt(generation: generation + 1, attempt: before[0].attempt, location: now)
        #expect(otherGeneration?.code == .cancelled)
        let otherAttempt = await attempt(generation: generation, attempt: before[0].attempt + 1, location: now)
        #expect(otherAttempt?.code == .invalidInput)
        let unsafe = await attempt(generation: generation, attempt: before[0].attempt, location: ExportOutputLocation(rootID: grant.rootID, subpath: "../up"))
        #expect(unsafe?.code == .invalidInput)
        // A chosen folder is never entered (and an item in one never leaves it).
        _ = try await S21d.enqueue(
            catalog, plans: [S21d.plan(catalog, photo: 0, config: 0, stem: "A", root: S21d.rootA, subpath: nil)],
            configs: [S21d.config(0, mode: .specific, root: S21d.rootA)], targets: 1, primary: S21d.rootA, newRoots: [S06.newRoot(S21d.rootA, name: "A")]
        )
        let intoChosen = await attempt(generation: generation, attempt: before[0].attempt, location: ExportOutputLocation(rootID: S21d.rootA, subpath: nil))
        #expect(intoChosen?.code == .invalidInput)
        // A revoked grant is never written into.
        let revoked = try await catalog.store.revokeSourceFolderGrant(sourceRoot: catalog.photos[0].locationRootID)
        #expect(revoked)
        let intoRevoked = await attempt(generation: generation, attempt: before[0].attempt, location: now)
        #expect(intoRevoked?.code == .permissionDenied)
        let after = try await S06.items(catalog, job)
        #expect(after == before, "a refused move changes nothing")
    }
}
