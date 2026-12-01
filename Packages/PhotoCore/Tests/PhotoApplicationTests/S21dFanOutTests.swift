import Foundation
import os
import PhotoContracts
import PhotoDomain
import Testing
@testable import PhotoApplication

/// S21d application tests (S21 brief 6.2 T21-12, T21-13; D2–D5): the destination and fan-out
/// planners (pure), the fan-out report's counts and bottom bar, and the preset library's rules
/// (unique names, compare-and-swap, unreadable files untouched) over an in-memory folder.
@Suite("S21d fan-out, destinations and the preset library")
struct S21dFanOutTests {
    static let rootA = OutputRootID()
    static let grantRoot = OutputRootID()
    static let sourceRoot = SourceRootID()
    static let lockedRoot = SourceRootID()

    static func target(_ index: Int, root: SourceRootID? = S21dFanOutTests.sourceRoot, folder: String = "2026/Trip", status: ExportRowStatus = .ready,
                       removed: Bool = false, width: Int = 6960, height: Int = 4640) -> ExportPlanTarget {
        ExportPlanTarget(variantID: VariantID(), sourceRootID: root, relativePath: "\(folder)/IMG_\(index).CR3", captureTime: nil, camera: "Canon EOS R7",
                         orientedWidth: width, orientedHeight: height, status: status, removed: removed)
    }

    static func config(_ name: String?, settings: ExportSettings = .jpegDefault, mode: ExportDestinationMode = .specific, subfolder: String? = nil,
                       naming: ExportNamingSpec = .standard, folder: Bool = true) -> ExportPlanConfig {
        let destination = ExportDestination(rootID: rootA, bookmark: Data([1]), displayName: "A")
        return ExportPlanConfig(
            preset: name.map { ExportJobPresetReference(id: UUID().uuidString.lowercased(), name: $0) }, settings: settings,
            destination: ExportDestinationSpec(mode: mode, folder: mode == .specific && folder ? ExportFolderReference(bookmark: Data([1]), displayName: "A") : nil,
                                               subfolder: subfolder),
            naming: naming, folder: folder ? destination : nil
        )
    }

    static let grants: [SourceRootID: SourceFolderAccess] = [sourceRoot: .granted(grantRoot), lockedRoot: .needsGrant]

    // MARK: T21-13 / D4 counts and order

    @Test("D4: targets × presets in frozen target order (item = target × configs + config); skipped and blocked are excluded from the count")
    func fanOutCount() {
        let targets = [Self.target(0), Self.target(1, removed: true), Self.target(2, status: .offline), Self.target(3)]
        let configs = [Self.config("JPEG 2048", settings: ExportSettings.jpegDefault.with(resize: ExportResizeSettings(mode: .longEdge, a: 2048))),
                       Self.config("AVIF beside", settings: ExportSettings(format: .avif), mode: .sameAsOriginal),
                       Self.config("TIFF later", settings: .tiff16Default, mode: .chooseLater, subfolder: "Masters", folder: false)]
        let outputs = FanOutPlanner.plan(targets: targets, configs: configs, grants: Self.grants)
        #expect(outputs.count == 12 && outputs.map(\.itemIndex) == Array(0..<12))
        #expect(outputs.map(\.configIndex) == [0, 1, 2, 0, 1, 2, 0, 1, 2, 0, 1, 2])
        #expect(outputs[3...5].allSatisfy { $0.status == .skipped }, "a removed target is skipped in every configuration")
        #expect(outputs[6...8].allSatisfy { $0.status.isBlocking }, "an offline target blocks every configuration")
        #expect(outputs[0].status == .ready && outputs[0].outputWidth == 2048 && outputs[0].location == ExportOutputLocation(rootID: Self.rootA, subpath: nil))
        #expect(outputs[1].location == ExportOutputLocation(rootID: Self.grantRoot, subpath: "2026/Trip"), "beside the original")
        #expect(outputs[2].status == .waitingForFolder && outputs[2].location == nil, "choose later: no folder until Queue Export")
        let report = ExportFanOutReport(rows: .empty, configs: configs.enumerated().map {
            ExportFanOutReport.Config(index: $0.offset, title: $0.element.title, folderText: "", problem: nil)
        }, outputs: outputs, grantsNeeded: [], volumes: [])
        #expect(report.outputCount == 6 && report.skippedCount == 3 && report.blockedOutputs.count == 3)
        #expect(report.configCount == 3 && outputs.count == report.outputCount + report.skippedCount + report.blockedOutputs.count,
                "targets × presets = counted + skipped + blocked")
        // {seq}/{total} count exported targets only: the 4th draft row is number 3 of 3.
        let numbered = Self.config("Numbered", naming: ExportNamingSpec(template: FilenameTemplate.builtIns[4].template, custom: "Trip"))
        let names = FanOutPlanner.plan(targets: targets, configs: [numbered], grants: [:]).map(\.stem)
        #expect(names == ["Trip (1 of 3)", nil, nil, "Trip (3 of 3)"])
    }

    @Test("D3: same folder as original needs the root's grant; refused per photo with the reason, never another folder")
    func grantsPerPhoto() {
        let targets = [Self.target(0), Self.target(1, root: Self.lockedRoot), Self.target(2, root: nil)]
        let outputs = FanOutPlanner.plan(targets: targets, configs: [Self.config(nil, mode: .sameAsOriginal, subfolder: "Web")], grants: Self.grants)
        #expect(outputs[0].location == ExportOutputLocation(rootID: Self.grantRoot, subpath: "2026/Trip/Web"))
        #expect(outputs[1].status == .needsGrant(Self.lockedRoot) && outputs[1].location == nil)
        #expect(outputs[2].status.isBlocking && outputs[2].location == nil)
        #expect(DestinationPlanner.resolve(config: Self.config(nil, mode: .sameAsOriginal), target: Self.target(5, root: Self.sourceRoot),
                                           grants: [Self.sourceRoot: .unavailable]) == .refused("The original's folder is offline"))
        #expect(DestinationPlanner.resolve(config: Self.config(nil, subfolder: "a/b"), target: Self.target(0), grants: [:])
                == .refused(ExportSubfolderProblem.forbiddenCharacter.message))
        #expect(DestinationPlanner.resolve(config: Self.config(nil, folder: false), target: Self.target(0), grants: [:])
                == .refused("Choose a destination folder"))
    }

    @Test("D5: cross-configuration collisions in one folder get -2 in item order and are flagged; listings and reservations take suffixes")
    func collisions() {
        let targets = [Self.target(0), Self.target(1)]
        let configs = [Self.config("JPEG"), Self.config("JPEG small", settings: ExportSettings.jpegDefault.with(resize: ExportResizeSettings(mode: .longEdge, a: 1024))),
                       Self.config("Sub", subfolder: "Web")]
        let planned = FanOutPlanner.plan(targets: targets, configs: configs, grants: [:])
        let root = ExportOutputLocation(rootID: Self.rootA, subpath: nil)
        let allocated = FanOutPlanner.allocate(
            planned,
            occupied: { $0 == root ? [OutputNaming.collisionKey("img_1.JPG")] : [] },
            reserved: { $0 == ExportOutputLocation(rootID: Self.rootA, subpath: "Web") ? [OutputNaming.collisionKey("IMG_0.jpg", subpath: "Web")] : [] }
        )
        #expect(allocated.map(\.predictedName) == ["IMG_0.jpg", "IMG_0-2.jpg", "IMG_0-2.jpg", "IMG_1-2.jpg", "IMG_1-3.jpg", "IMG_1.jpg"])
        #expect(allocated.map(\.crossConfigCollision) == [false, true, false, false, true, false])
        let report = ExportFanOutReport(rows: .empty, configs: configs.enumerated().map {
            ExportFanOutReport.Config(index: $0.offset, title: $0.element.title, folderText: "", problem: nil)
        }, outputs: allocated, grantsNeeded: [], volumes: [])
        #expect(report.crossConfigCollisions == 2 && report.notes.first?.contains("{preset}") == true)
    }

    @Test("D2: an empty rendered name and a refused size block only their outputs; the bottom bar and the panel-only wording")
    func blockedOutputsAndSummary() {
        let targets = [Self.target(0), Self.target(1, width: 100, height: 80)]
        let titled = ExportNamingSpec(template: (try? FilenameTemplate(version: 2, segments: [.token(.title)])) ?? .defaultExport)
        let enlarge = ExportSettings.jpegDefault.with(resize: ExportResizeSettings(mode: .percent, a: 400, dontEnlarge: false))
        let outputs = FanOutPlanner.plan(targets: targets, configs: [Self.config("Titled", naming: titled), Self.config("4×", settings: enlarge)], grants: [:])
        #expect(outputs[0].status == .blocked(FilenameTemplate.RenderProblem.emptyStem.message))
        #expect(outputs[1].status.isBlocking, "6960 px × 4 is over the 16,384 px side limit: refused, never reduced")
        #expect(outputs[3].status == .ready && outputs[3].outputWidth == 400, "a small photo can be enlarged 4×")
        let configs = [ExportFanOutReport.Config(index: 0, title: "Titled", folderText: "A", problem: nil),
                       ExportFanOutReport.Config(index: 1, title: "4×", folderText: "A", problem: nil)]
        let report = ExportFanOutReport(rows: .empty, configs: configs, outputs: outputs, grantsNeeded: [], volumes: [])
        #expect(report.summaryText.hasPrefix("0 targets · 2 presets · 1 output · ≈") && report.summaryText.hasSuffix(" est. · 3 issues"))
        let panel = ExportFanOutReport(rows: .empty, configs: [ExportFanOutReport.Config(index: 0, title: "Current settings", folderText: "A", problem: nil)],
                                       outputs: [], grantsNeeded: [], volumes: [])
        #expect(panel.isPanelOnly && panel.summaryText.hasPrefix("0 targets · 0 outputs · ≈"), "S06's wording when no preset is checked")
        let grant = ExportFanOutReport(rows: .empty, configs: configs, outputs: [],
                                       grantsNeeded: [ExportFanOutReport.GrantRequest(sourceRootID: Self.lockedRoot, displayName: "Card", outputs: 2)],
                                       volumes: [])
        #expect(grant.queueBlockReason == "Nothing to export", "no rows yet")
    }

    // MARK: Preset library

    final class MemoryStorage: ExportPresetStorage, @unchecked Sendable {
        let lock = OSAllocatedUnfairLock(initialState: [String: Data]())
        var folderURL: URL { URL(fileURLWithPath: "/nonexistent/Presets", isDirectory: true) }
        func list() throws(PhotoError) -> [ExportPresetFileRecord] {
            lock.withLock { files in
                files.keys.sorted().map { name in
                    let bytes = files[name]!
                    return ExportPresetFileRecord(fileName: name, bytes: bytes, contentHash: Self.hash(bytes), problem: nil)
                }
            }
        }
        func create(fileName: String, bytes: Data) throws(PhotoError) {
            let created = lock.withLock { files -> Bool in
                guard files[fileName] == nil else { return false }
                files[fileName] = bytes
                return true
            }
            if !created { throw PhotoError(.invalidInput, detail: .targetExists, safeDiagnostic: "exists") }
        }
        func replace(fileName: String, bytes: Data, expecting: SHA256Digest) throws(PhotoError) {
            let replaced = lock.withLock { files -> Bool in
                guard let current = files[fileName], Self.hash(current) == expecting else { return false }
                files[fileName] = bytes
                return true
            }
            if !replaced { throw PhotoError(.staleGeneration, safeDiagnostic: "changed") }
        }
        func remove(fileName: String, expecting: SHA256Digest) throws(PhotoError) {
            let removed = lock.withLock { files -> Bool in
                guard let current = files[fileName], Self.hash(current) == expecting else { return false }
                files[fileName] = nil
                return true
            }
            if !removed { throw PhotoError(.staleGeneration, safeDiagnostic: "changed") }
        }
        func fileURL(_ fileName: String) -> URL { folderURL.appending(path: fileName) }
        func set(_ name: String, _ bytes: Data) { lock.withLock { $0[name] = bytes } }
        func bytes(_ name: String) -> Data? { lock.withLock { $0[name] } }

        /// A stand-in content hash (not SHA-256; only equality matters here).
        static func hash(_ bytes: Data) -> SHA256Digest {
            var value = [UInt8](repeating: 0, count: 32)
            for (index, byte) in bytes.enumerated() { value[index % 32] = value[index % 32] &+ byte &* UInt8(truncatingIfNeeded: index | 1) }
            value[0] = UInt8(truncatingIfNeeded: bytes.count)
            return (try? SHA256Digest(bytes: value))!
        }
    }

    /// Encodes with the model's canonical bytes; decodes what it encoded (the strict codec is
    /// PhotoCatalog's and is tested there). Anything else is "damaged".
    final class MemoryCodec: ExportPresetCodec, @unchecked Sendable {
        let known = OSAllocatedUnfairLock(initialState: [Data: ExportPreset]())
        func decode(_ bytes: Data) throws(PhotoError) -> ExportPreset {
            if bytes == Data("newer".utf8) { throw PhotoError(.unsupportedOperation, safeDiagnostic: "newer") }
            guard let preset = known.withLock({ $0[bytes] }) else { throw PhotoError(.integrityFailure, safeDiagnostic: "damaged") }
            return preset
        }
        func encode(_ preset: ExportPreset) throws(PhotoError) -> Data {
            let bytes = try preset.canonicalBytes()
            known.withLock { $0[bytes] = preset }
            return bytes
        }
        func template(_ text: String, version: Int) throws(PhotoError) -> FilenameTemplate { .defaultExport }
    }

    @Test("D1: Save as, unique names after NFC and case folding, rename, duplicate, update (compare-and-swap), delete; unreadable files untouched")
    func library() async throws {
        let storage = MemoryStorage()
        let library = ExportPresetLibrary(storage: storage, codec: MemoryCodec())
        storage.set("00000009-0000-4000-8000-000000000009.trexport.json", Data("{damaged".utf8))
        storage.set("00000008-0000-4000-8000-000000000008.trexport.json", Data("newer".utf8))
        let web = try await library.saveNew(name: "Café", group: "Delivery", settings: .jpegDefault, destination: .unchosen, naming: .standard)
        let duplicateName = await caughtPhotoErrorAsync {
            _ = try await library.saveNew(name: "CAFE\u{301}", group: nil, settings: .jpegDefault, destination: .unchosen, naming: .standard)
        }
        #expect(duplicateName?.code == .invalidInput, "names are unique after NFC and case folding")
        let crafted = ExportSettings(format: .jxl, bitDepth: 8, colorSpace: .srgb, qualityPercent: 90, lossless: false, effort: 9, tiffCompression: nil)
        let refused = await caughtPhotoErrorAsync {
            _ = try await library.saveNew(name: "Effort 9", group: nil, settings: crafted, destination: .unchosen, naming: .standard)
        }
        #expect(refused?.code == .invalidInput, "settings are validated before a preset is written")
        let copy = try await library.duplicate(id: web.id)
        #expect(copy.name == "Café copy" && copy.id != web.id)
        let renamed = try await library.rename(id: copy.id, to: "Web small")
        #expect(renamed.name == "Web small")
        let updated = try await library.update(id: web.id, settings: ExportSettings(format: .avif), destination: .unchosen, naming: .standard)
        #expect(updated.settings.format == .avif && updated.name == "Café")
        // Changed on disk since read: the update is refused and the other bytes stay.
        let outside = Data("edited elsewhere".utf8)
        storage.set(web.fileName, outside)
        let stale = await caughtPhotoErrorAsync {
            _ = try await library.update(id: web.id, settings: .jpegDefault, destination: .unchosen, naming: .standard)
        }
        #expect(stale?.code == .staleGeneration && storage.bytes(web.fileName) == outside)
        let entries = try await library.reload()
        let unreadable = entries.filter { $0.preset == nil }
        #expect(unreadable.count == 3, "damaged, newer, and the file edited elsewhere")
        #expect(unreadable.contains { if case .unreadable(_, let reason, let newer) = $0 { newer && reason == "needs a newer TruongRoom" } else { false } })
        let notChangeable = await caughtPhotoErrorAsync { try await library.delete(id: web.id) }
        #expect(notChangeable?.code == .invalidInput && storage.bytes(web.fileName) == outside, "an unreadable file is never deleted or rewritten")
        try await library.delete(id: renamed.id)
        #expect(storage.bytes(renamed.fileName) == nil)
        #expect(storage.bytes("00000009-0000-4000-8000-000000000009.trexport.json") == Data("{damaged".utf8))
    }
}
