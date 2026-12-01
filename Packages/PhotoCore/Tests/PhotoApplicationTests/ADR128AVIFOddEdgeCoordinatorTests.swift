import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoApplication

/// ADR-128 item 1 over the S06 in-memory fakes: an AVIF output with an odd final edge is refused
/// wherever the app already refuses a size, with the ADR's stated reason: the preflight row is
/// blocked (the Image Sizing section shows the reason, Queue Export is disabled), the fan-out
/// output is blocked, and an item that reaches the run anyway fails permanently with the reason,
/// renders nothing and writes no file. Nothing is resized or padded; HEIC is unchanged.
@Suite("ADR-128: odd-edged AVIF outputs are refused in the preflight, the fan-out and the item run", .serialized)
struct ADR128AVIFOddEdgeCoordinatorTests {
    typealias Harness = S06CoordinatorTests.Harness
    static let reason = "AVIF needs even width and height; choose a size with even edges or another format"

    static func longEdge(_ value: Decimal) -> ExportResizeSettings {
        ExportResizeSettings(mode: .longEdge, a: value, b: nil, unit: .px, dontEnlarge: true, ppi: 240)
    }

    @Test("Preflight: AVIF at long edge 44 on a 64 × 48 photo (44 × 33) blocks the row with the reason; HEIC at 44 and AVIF at 40 (40 × 30) are ready")
    func preflight() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let photo = try h.photo(0)
        var draft = ExportDraft()
        draft.replace(with: [photo.variant])

        let odd = ExportSettings(format: .avif).with(resize: Self.longEdge(44))
        let blocked = await h.coordinator.preflight(draft: draft, settings: odd, destination: nil, unsaved: [])
        let row = try #require(blocked.rows.first)
        #expect(row.status == .resizeRefused(Self.reason) && row.status.isBlocking)
        #expect(row.status.title == Self.reason && row.status.word == "resizeRefused")
        #expect(row.outputWidth == 64 && row.outputHeight == 48, "a refused row shows its own size, never a padded or resized one")
        #expect(blocked.issues.count == 1 && blocked.queueBlockReason(hasDestination: true)?.contains("cannot be exported") == true)

        let heic = await h.coordinator.preflight(draft: draft, settings: ExportSettings(format: .heic).with(resize: Self.longEdge(44)),
                                                 destination: nil, unsaved: [])
        #expect(heic.rows.first?.status.isBlocking == false && heic.rows.first?.outputWidth == 44 && heic.rows.first?.outputHeight == 33,
                "HEIC writes the odd size (ADR-128 item 3)")
        #expect(heic.issues.isEmpty)

        let even = await h.coordinator.preflight(draft: draft, settings: ExportSettings(format: .avif).with(resize: Self.longEdge(40)),
                                                 destination: nil, unsaved: [])
        #expect(even.rows.first?.status.isBlocking == false && even.rows.first?.outputWidth == 40 && even.rows.first?.outputHeight == 30)
        #expect(even.issues.isEmpty)
    }

    @Test("Run: an odd-edged AVIF item fails permanently with the reason, is never rendered and leaves no file; the even one of the job exports; HEIC exports both")
    func itemRun() async throws {
        let h = Harness(formats: ExportFormat.allCases)
        try await h.open()
        let odd = try h.photo(1)                              // 64 × 48 → 44 × 33
        let even = try h.photo(2, width: 64, height: 32)      // 64 × 32 → 44 × 22
        let job = try await h.queue([odd, even], settings: ExportSettings(format: .avif).with(resize: Self.longEdge(44))).jobID
        try await h.settle(job)
        let items = h.memory.items(job)
        #expect(items.count == 2)
        let refused = try #require(items.first { $0.variantID == odd.variant })
        #expect(refused.state == .failed && refused.outcomeCode == PhotoErrorCode.resourceUnavailable.rawValue)
        #expect(refused.outcomeDetail == Self.reason, "\(refused.outcomeDetail ?? "")")
        let exported = try #require(items.first { $0.variantID == even.variant })
        #expect(exported.state == .succeeded && exported.outputWidth == 44 && exported.outputHeight == 22)
        #expect(h.finals == ["IMG_2.avif"] && h.destination.temporaries.isEmpty, "no AVIF file for the refused photo")
        #expect(h.renderer.renders == 1, "the refused photo was never rendered")

        let heic = try await h.queue([odd, even], settings: ExportSettings(format: .heic).with(resize: Self.longEdge(44))).jobID
        try await h.settle(heic)
        let heicItems = h.memory.items(heic)
        #expect(heicItems.count == 2 && heicItems.allSatisfy { $0.state == .succeeded }, "\(heicItems.map(\.outcomeDetail))")
        #expect(heicItems.first { $0.variantID == odd.variant }.map { [$0.outputWidth, $0.outputHeight] } == [44, 33])
    }

    @Test("Fan-out: an AVIF configuration at long edge 2048 blocks the R7 outputs (2048 × 1365) with the reason; HEIC at 2048 and AVIF at 2400 are ready")
    func fanOut() {
        let targets = [S21dFanOutTests.target(0), S21dFanOutTests.target(1, width: 4640, height: 6960)]
        let configs = [S21dFanOutTests.config("AVIF 2048", settings: ExportSettings(format: .avif).with(resize: Self.longEdge(2048))),
                       S21dFanOutTests.config("HEIC 2048", settings: ExportSettings(format: .heic).with(resize: Self.longEdge(2048))),
                       S21dFanOutTests.config("AVIF 2400", settings: ExportSettings(format: .avif).with(resize: Self.longEdge(2400)))]
        let outputs = FanOutPlanner.plan(targets: targets, configs: configs, grants: S21dFanOutTests.grants)
        #expect(outputs.count == 6)
        for index in [0, 3] {
            #expect(outputs[index].status == .blocked(Self.reason), "\(outputs[index].status)")
        }
        #expect(outputs[1].status == .ready && outputs[1].outputWidth == 2048 && outputs[1].outputHeight == 1365)
        #expect(outputs[4].status == .ready && outputs[4].outputWidth == 1365 && outputs[4].outputHeight == 2048)
        #expect(outputs[2].status == .ready && outputs[2].outputWidth == 2400 && outputs[2].outputHeight == 1600)
        #expect(outputs[5].status == .ready && outputs[5].outputWidth == 1600 && outputs[5].outputHeight == 2400)
    }
}
