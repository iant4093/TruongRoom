import Foundation
import Testing
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging

/// Batch B1-E integration: S19d-1 rendered sources with the export need book (S06 review F1, ADR-079).
@Suite("Batch B1-E imaging: what a rendered file needed never lowers the need of a RAW of the same camera")
struct B1EIntegrationTests {
    @Test("The need book keeps rendered-file items apart: a JPEG exported first leaves the RAW of that camera unobserved, and the reverse")
    func renderedItemsAreTheirOwnPopulation() {
        let book = ExportNeedBook()
        let pixels = 32_000_000
        let unseenRaw = book.need(model: "Canon EOS R7", precision: .halfFloat, pixels: pixels, seed: 7)
        // A JPEG of the same body, exported first: 20 B/px observed for rendered files of this model.
        book.record(peakAboveStart: 640_000_000, item: .init(model: "Canon EOS R7", precision: .halfFloat, pixels: pixels, rendered: true))
        #expect(book.observedBytesPerPixel(model: "Canon EOS R7", precision: .halfFloat, rendered: true) == 20)
        #expect(book.observedBytesPerPixel(model: "Canon EOS R7", precision: .halfFloat) == nil, "the RAW population has seen nothing")
        #expect(book.need(model: "Canon EOS R7", precision: .halfFloat, pixels: pixels, seed: 7) == unseenRaw,
                "the first RAW item is still admitted on its first-item need, not on what the JPEG needed")
        #expect(book.need(model: "Canon EOS R7", precision: .halfFloat, pixels: pixels, seed: 7, rendered: true) == 640_000_000 * 115 / 100)
        // And a RAW's larger need is not charged to later JPEGs of that body.
        book.record(peakAboveStart: 3_200_000_000, item: .init(model: "Canon EOS R7", precision: .halfFloat, pixels: pixels))
        #expect(book.observedBytesPerPixel(model: "Canon EOS R7", precision: .halfFloat, rendered: true) == 20)
        // An unobserved rendered item is admitted on the same first-item need as a RAW (nothing smaller is measured).
        #expect(book.need(model: "Canon EOS R50", precision: .fullFloat, pixels: 24_000_000, seed: 7, rendered: true)
                == ExportNeedBook().need(model: "Canon EOS R50", precision: .fullFloat, pixels: 24_000_000, seed: 7))
        // Staged rendered items are a population of their own as well, and never go below their seed.
        book.record(peakAboveStart: 320_000_000, item: .init(model: "Canon EOS R7", precision: .halfFloat, pixels: pixels, stage: true, rendered: true))
        #expect(book.observedBytesPerPixel(model: "Canon EOS R7", precision: .halfFloat, stage: true) == nil)
        #expect(book.need(model: "Canon EOS R7", precision: .halfFloat, pixels: pixels, seed: 900_000_000, stage: true, rendered: true) == 900_000_000)
    }
}
