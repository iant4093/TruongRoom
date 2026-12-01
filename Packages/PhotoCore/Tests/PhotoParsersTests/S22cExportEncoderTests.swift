import Foundation
import PhotoParsers
import Testing

/// S22c A16 (parser half): the export encoders are exactly the public table's `export_encoder`
/// column, each encoded value reads back through the strict import typing as itself, and nothing
/// is rounded, reformatted or written for a row without an encoder.
@Suite("S22c Camera Raw export encoders")
struct S22cExportEncoderTests {
    @Test("The encoder map equals the public CSV's export_encoder column, row for row")
    func encodersMatchPublicCSV() throws {
        let text = String(decoding: try XMPFixtures.bytes("crs-field-table.public.csv"), as: UTF8.self)
        let lines = text.split(separator: "\n").map(String.init)
        let header = try #require(lines.first).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let rowColumn = try #require(header.firstIndex(of: "row_id"))
        let encoderColumn = try #require(header.firstIndex(of: "export_encoder"))
        #expect(encoderColumn == header.count - 1, "export_encoder is the last column, so a quoted cell before it cannot shift it")
        var fromCSV: [String: String] = [:]
        for line in lines.dropFirst() {
            let cells = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let encoder = cells[cells.count - 1]
            if !encoder.isEmpty { fromCSV[cells[rowColumn]] = encoder }
        }
        #expect(fromCSV.count == 105, "INT-3 (90), batch B1-H's lens rows (crs-fields/3), S17d's FT-186…191 (batch B1-J, crs-fields/4) and ADR-130's Dehaze (FT-046): every row with a supported Beta 1 mapping that can be written")
        #expect(fromCSV == CRSFieldTable.exportEncoders.mapValues(\.rawValue))
        for rowID in CRSFieldTable.exportEncoders.keys {
            let row = try #require(CRSFieldTable.row(id: rowID))
            #expect(row.scope == .global && !row.path.contains("/"), "\(rowID) is a top-level field")
        }
    }

    @Test("decimal2: explicit sign, two invariant fraction digits; values that are not whole hundredths or out of range are refused")
    func decimal2() {
        #expect(CRSFieldTable.encode(.decimal(0.37), rowID: "FT-037") == .scalar("+0.37"))
        #expect(CRSFieldTable.encode(.decimal(0), rowID: "FT-037") == .scalar("0.00"))
        #expect(CRSFieldTable.encode(.decimal(-1.2), rowID: "FT-037") == .scalar("-1.20"))
        #expect(CRSFieldTable.encode(.decimal(-0.05), rowID: "FT-037") == .scalar("-0.05"))
        #expect(CRSFieldTable.encode(.decimal(5), rowID: "FT-037") == .scalar("+5.00"))
        #expect(CRSFieldTable.encode(.decimal(-5), rowID: "FT-037") == .scalar("-5.00"))
        #expect(CRSFieldTable.encode(.decimal(5.01), rowID: "FT-037") == nil, "outside the documented range")
        #expect(CRSFieldTable.encode(.decimal(0.355), rowID: "FT-037") == nil, "never rounded")
        #expect(CRSFieldTable.encode(.decimal(.nan), rowID: "FT-037") == nil)
        #expect(CRSFieldTable.encode(.decimal(.infinity), rowID: "FT-037") == nil)
        #expect(CRSFieldTable.encode(.integer(1), rowID: "FT-037") == nil, "the wrong kind for the row")
        for hundredths in -500...500 {
            let value = Double(hundredths) / 100
            guard case .scalar(let text) = CRSFieldTable.encode(.decimal(value), rowID: "FT-037") else {
                Issue.record("\(hundredths) was not encoded")
                continue
            }
            #expect(!text.contains(","), "invariant decimal separator")
            #expect(CRSFieldTable.decode(.scalar(text), rowID: "FT-037") == .decimal(value))
        }
    }

    @Test("signedInteger, integer, whiteBalance and curve encoders")
    func otherEncoders() {
        #expect(CRSFieldTable.encode(.integer(15), rowID: "FT-038") == .scalar("+15"))
        #expect(CRSFieldTable.encode(.integer(-20), rowID: "FT-038") == .scalar("-20"))
        #expect(CRSFieldTable.encode(.integer(0), rowID: "FT-038") == .scalar("0"))
        #expect(CRSFieldTable.encode(.integer(101), rowID: "FT-038") == nil)
        #expect(CRSFieldTable.encode(.integer(5500), rowID: "FT-030") == .scalar("5500"))
        #expect(CRSFieldTable.encode(.integer(1999), rowID: "FT-030") == nil)
        #expect(CRSFieldTable.encode(.integer(-10), rowID: "FT-031") == .scalar("-10"))
        #expect(CRSFieldTable.encode(.text("Custom"), rowID: "FT-029") == .scalar("Custom"))
        #expect(CRSFieldTable.encode(.text("As Shot"), rowID: "FT-029") == .scalar("As Shot"))
        #expect(CRSFieldTable.encode(.text("Moonlight"), rowID: "FT-029") == nil, "an unlisted enumeration value is never written")
        let curve = [CRSCurvePoint(x: 0, y: 0), CRSCurvePoint(x: 128, y: 140), CRSCurvePoint(x: 255, y: 255)]
        #expect(CRSFieldTable.encode(.curve(curve), rowID: "FT-072") == .sequence(["0, 0", "128, 140", "255, 255"]))
        #expect(CRSFieldTable.decode(.sequence(["0, 0", "128, 140", "255, 255"]), rowID: "FT-072") == .curve(curve))
        #expect(CRSFieldTable.encode(.curve([CRSCurvePoint(x: 0, y: 0), CRSCurvePoint(x: 200, y: 9)]), rowID: "FT-072") == nil, "x must end at 255")
        #expect(CRSFieldTable.encode(.curve(Array(curve.reversed())), rowID: "FT-075") == nil, "x must increase")
        // Rows without an encoder are never written, whatever the value.
        // ADR-130: Dehaze is written (Lightroom's number; the render is approximate — not matching Lightroom).
        #expect(CRSFieldTable.encode(.integer(10), rowID: "FT-046") == CRSFieldTable.encode(.integer(10), rowID: "FT-044"))
        #expect(CRSFieldTable.encode(.integer(101), rowID: "FT-046") == nil)
        #expect(CRSFieldTable.encode(.decimal(10), rowID: "FT-192") == nil, "the Transform is not written (E-PERSP)")
        #expect(CRSFieldTable.encode(.decimal(0.1), rowID: "FT-153") == nil, "the crop is not written (E-XMP-CROP)")
        #expect(CRSFieldTable.encode(.text("Normal"), rowID: "FT-002") == nil, "metadata is written by the writer itself")
        #expect(CRSFieldTable.encode(.integer(1), rowID: "FT-999") == nil)
    }

    @Test("INT-3: boolean and decimal1 encoders; the new integer rows keep Lightroom's sign convention")
    func int3Encoders() {
        #expect(CRSFieldTable.encode(.boolean(true), rowID: "FT-115") == .scalar("True"))
        #expect(CRSFieldTable.encode(.boolean(false), rowID: "FT-115") == .scalar("False"))
        #expect(CRSFieldTable.encode(.integer(1), rowID: "FT-115") == nil, "the wrong kind for the row")
        #expect(CRSFieldTable.encode(.decimal(1.0), rowID: "FT-132") == .scalar("+1.0"))
        #expect(CRSFieldTable.encode(.decimal(0.5), rowID: "FT-132") == .scalar("+0.5"))
        #expect(CRSFieldTable.encode(.decimal(3.0), rowID: "FT-132") == .scalar("+3.0"))
        #expect(CRSFieldTable.encode(.decimal(1.25), rowID: "FT-132") == nil, "never rounded to tenths")
        #expect(CRSFieldTable.encode(.decimal(3.1), rowID: "FT-132") == nil, "outside 0.5…3.0")
        for tenths in 5...30 {
            let value = Double(tenths) / 10
            guard let text = CRSFieldTable.encode(.decimal(value), rowID: "FT-132") else {
                Issue.record("radius \(tenths) was not encoded")
                continue
            }
            #expect(CRSFieldTable.decode(text, rowID: "FT-132") == .decimal(value))
        }
        #expect(CRSFieldTable.encode(.integer(12), rowID: "FT-047") == .scalar("+12"), "Vibrance is signed")
        #expect(CRSFieldTable.encode(.integer(-30), rowID: "FT-099") == .scalar("-30"), "a mixer band is signed")
        #expect(CRSFieldTable.encode(.integer(220), rowID: "FT-117") == .scalar("220"), "a grading hue is unsigned")
        #expect(CRSFieldTable.encode(.integer(360), rowID: "FT-117") == .scalar("360"), "the row's documented range (export writes 0…359)")
        #expect(CRSFieldTable.encode(.integer(10), rowID: "FT-121") == .scalar("+10"), "Balance is signed")
        #expect(CRSFieldTable.encode(.integer(40), rowID: "FT-131") == .scalar("40"), "Sharpness is unsigned")
        #expect(CRSFieldTable.encode(.integer(-1), rowID: "FT-131") == nil)
        #expect(CRSFieldTable.encode(.integer(1), rowID: "FT-146") == .scalar("1"))
        #expect(CRSFieldTable.encode(.integer(25), rowID: "FT-080") == .scalar("25"))
    }

    @Test("Seeded values: every encoded value reads back as itself inside a real packet; nothing else is encoded")
    func seededRoundTrip() throws {
        var rng = SplitMix64(seed: 0x5_22C0)
        var encoded = 0
        for _ in 0..<4_000 {
            let rowIDs = CRSFieldTable.exportEncoders.keys.sorted()
            let rowID = rowIDs[Int(rng.next() % UInt64(rowIDs.count))]
            let value: CRSTypedValue
            switch CRSFieldTable.exportEncoders[rowID] {
            case .decimal2?:
                value = rng.next() % 2 == 0 ? .decimal(Double(Int(rng.next() % 1201) - 600) / 100) : .decimal(Double(Int64(bitPattern: rng.next())) / 1e17)
            case .signedInteger?, .integer?:
                // Batch B1-G: INT-3's integer rows are bounded (most to ±100), so half of the draws fall in that range;
                // the other half still probe far outside it.
                value = .integer(rng.next() % 2 == 0 ? Int(rng.next() % 201) - 100 : Int(rng.next() % 120_000) - 60_000)
            case .whiteBalance?:
                value = .text(["As Shot", "Custom", "Auto", "Daylight", "Moon", "custom", ""][Int(rng.next() % 7)])
            case .boolean?:
                value = .boolean(rng.next() % 2 == 0)
            case .decimal1?:
                value = .decimal(Double(Int(rng.next() % 41) - 5) / 10 + (rng.next() % 7 == 0 ? 0.05 : 0))
            case .curve?:
                var points = [CRSCurvePoint(x: 0, y: Int(rng.next() % 256))]
                var x = 0
                for _ in 0..<Int(rng.next() % 6) {
                    x += 1 + Int(rng.next() % 60)
                    if x >= 255 { break }
                    points.append(CRSCurvePoint(x: x, y: Int(rng.next() % 256)))
                }
                if rng.next() % 5 != 0 { points.append(CRSCurvePoint(x: 255, y: Int(rng.next() % 256))) }
                value = .curve(points)
            case nil:
                continue
            }
            guard let result = CRSFieldTable.encode(value, rowID: rowID) else { continue }
            encoded += 1
            #expect(CRSFieldTable.decode(result, rowID: rowID) == value, "\(rowID) \(value)")
            let row = try #require(CRSFieldTable.row(id: rowID))
            let packet: [UInt8]
            switch result {
            case .scalar(let text):
                packet = XMPBuilder.preset([(row.path, text)])
            case .sequence(let items):
                let lis = items.map { "<rdf:li>\($0)</rdf:li>" }.joined()
                packet = XMPBuilder.preset(elements: "<crs:\(row.path)><rdf:Seq>\(lis)</rdf:Seq></crs:\(row.path)>")
            }
            let document = try CRSClassifierCore.classify(bytes: packet, context: .presetFile)
            #expect(document.isValid && document.field(row.path)?.value == value, "\(rowID) in a packet")
        }
        #expect(encoded > 1_000, "the seeded values exercise the encoders (\(encoded))")
    }
}
