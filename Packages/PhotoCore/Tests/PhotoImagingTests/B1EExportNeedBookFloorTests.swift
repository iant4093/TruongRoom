import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// S19d-1 campaign (ADR-115 overnight campaign, b1j 4cf8e1a5): two tiny rendered files (2,048 px each) exported first peaked
/// ~119 MB above their start — mostly the export's fixed overhead — and the per-pixel need book then refused two 1536 x 1024
/// JPEGs of the same job at "about 100,116 MiB". Peaks of items below ExportNeedBook.minimumLearningPixels are spread over
/// that many pixels, for every population.
@Suite("B1-E export need book: a tiny item's fixed overhead never becomes a per-pixel need that refuses larger items")
struct B1EExportNeedBookFloorTests {
    static let budget = ExportLimits.exportMemoryBudgetBytes
    static let tinyPeak = 119_000_000
    static let tinyPixels = 2_048
    static let mediumPixels = 1536 * 1024

    @Test("A 119 MB peak at 2,048 px leaves a 1536 x 1024 rendered item well inside the budget")
    func tinyRenderedItemDoesNotPoisonTheRenderedPopulation() {
        let book = ExportNeedBook()
        book.record(peakAboveStart: Self.tinyPeak, item: .init(model: nil, precision: .fullFloat, pixels: Self.tinyPixels, rendered: true))
        let need = book.need(model: nil, precision: .fullFloat, pixels: Self.mediumPixels, seed: 1, rendered: true)
        #expect(need < Self.budget, "need \(need) for 1536 x 1024 after a tiny item")
        #expect(need < 256 << 20, "about 204 MiB (the tiny item's peak over 1 MP, x the margin): \(need >> 20) MiB")
    }

    @Test("The RAW population is learned the same way: a tiny RAW item does not refuse a 24 MP one")
    func tinyRawItemDoesNotPoisonTheRawPopulation() {
        let book = ExportNeedBook()
        book.record(peakAboveStart: Self.tinyPeak, item: .init(model: "Canon EOS R7", precision: .fullFloat, pixels: Self.tinyPixels))
        #expect(book.need(model: "Canon EOS R7", precision: .fullFloat, pixels: 24_000_000, seed: 1) < Self.budget)
    }

    @Test("The same items in reverse order give the same admissions (admit on the need, then learn the item's peak)")
    func admissionsDoNotDependOnOrder() {
        // (pixels, peak above start): two tiny rendered files and two 1536 x 1024 ones (~190 B/px measured on a real run).
        let items = [(Self.tinyPixels, Self.tinyPeak), (Self.tinyPixels, 90_000_000), (Self.mediumPixels, 300_000_000),
                     (Self.mediumPixels, 280_000_000)]
        func admissions(_ order: [(Int, Int)]) -> [Bool] {
            let book = ExportNeedBook()
            return order.map { pixels, peak in
                let admitted = book.need(model: nil, precision: .fullFloat, pixels: pixels, seed: 1, rendered: true) < Self.budget
                if admitted { book.record(peakAboveStart: peak, item: .init(model: nil, precision: .fullFloat, pixels: pixels, rendered: true)) }
                return admitted
            }
        }
        let forward = admissions(items)
        let backward = Array(admissions(items.reversed()).reversed())
        #expect(forward == backward, "forward \(forward), reverse \(backward)")
        #expect(forward.allSatisfy { $0 }, "every item fits the budget whatever came first: \(forward)")
    }
}
