import CoreGraphics
import Foundation
import PhotoDomain
import PhotoParsers

/// ADR-110: TruongRoom's Rec.2020 (gamma 2.4) ICC profile, project-made (MIT), embedded in every
/// Rec.2020 export except JPEG XL (which keeps `itur_2020_sRGBGamma`, ADR-038 item 3).
///
/// Why: Core Image encodes `CGColorSpace.itur_2020` with a pure 1/2.4 power (linear 0.18 → code
/// 125), while the profile that space serializes ("Rec. ITU-R BT.2020-1") declares the BT.709
/// curve. Apple's ColorSync decodes that curve as gamma 2.4, so the files looked right on macOS,
/// but literal ICC readers (Adobe's engine, lcms, the verifier) decoded code 125 as 0.250 (S21a
/// V162). This profile states the curve the pixels actually carry, so both kinds of reader decode
/// them identically. The pixels are unchanged: Core Image still renders into `itur_2020`.
///
/// Generation parameters (no Apple bytes are copied; the numbers are colorimetry):
/// - ICC v4.3 display (`mntr`) RGB profile, PCS XYZ, perceptual intent, D50 PCS illuminant,
///   creation date fixed at 2026-10-31 00:00:00, profile ID zero (not computed, ICC.1 7.2.18), so
///   the bytes — and their SHA-256 (``sha256Hex``) — are the same in every build;
/// - media white `wtpt` = D50 (0.9642, 1.0, 0.8249), as Apple's v4 Rec.2020 profile;
/// - colorants `rXYZ gXYZ bXYZ`: the BT.2020 primaries (x, y) (0.708, 0.292), (0.170, 0.797),
///   (0.131, 0.046) with the D65 white (0.3127, 0.3290), Bradford-adapted to D50, in s15Fixed16 —
///   the same encoded values as Apple's `itur_2020` profile (checked against a recomputation in
///   the tests);
/// - `chad`: the Bradford D65 → D50 matrix, the same encoded values as Apple's;
/// - `rTRC gTRC bTRC`: one `para` function type 0, g = 2.4 (s15Fixed16 0x00026666);
/// - `desc` "TruongRoom Rec.2020 (gamma 2.4)", `cprt` "TruongRoom project, MIT License".
enum Rec2020Gamma24Profile {
    static let description = "TruongRoom Rec.2020 (gamma 2.4)"
    static let copyright = "TruongRoom project, MIT License"
    /// s15Fixed16 values.
    static let mediaWhite: [Int32] = [63190, 65536, 54061]
    static let red: [Int32] = [44137, 18287, -127]
    static let green: [Int32] = [10857, 44259, 1965]
    static let blue: [Int32] = [8195, 2989, 52222]
    static let adaptation: [Int32] = [68674, 1502, -3290, 1939, 64912, -1118, -605, 988, 49262]
    /// 2.4 in s15Fixed16 (2.399994).
    static let gamma: Int32 = 0x0002_6666

    /// The profile's bytes.
    static let data: Data = build()

    /// SHA-256 (lowercase hex) of ``data``, recorded in provenance and pinned by the tests.
    static let sha256Hex: String = (try? SHA256Digest(bytes: ParserSHA256.digest([UInt8](data))))?.hex ?? ""

    /// The Core Graphics space over ``data``: the tag of every non-JPEG-XL Rec.2020 output image.
    static let colorSpace: CGColorSpace = CGColorSpace(iccData: data as CFData)!

    private static func build() -> Data {
        ProjectICCProfile.build(description: description, copyright: copyright, date: (2026, 10, 31), mediaWhite: mediaWhite,
                                red: red, green: green, blue: blue, adaptation: adaptation, gamma: gamma)
    }
}

/// The byte layout of TruongRoom's project-made matrix/TRC display profiles (ADR-110, ADR-113): ICC
/// v4.3 `mntr` RGB, PCS XYZ, perceptual intent, D50 PCS illuminant, a fixed creation date, profile
/// ID zero (not computed, ICC.1 7.2.18), tags desc, cprt, wtpt, rXYZ, gXYZ, bXYZ, rTRC, chad, with
/// gTRC and bTRC sharing rTRC's element: one `para` function type 0 (Y = X^g), g in s15Fixed16.
enum ProjectICCProfile {
    static func build(description: String, copyright: String, date: (Int, Int, Int), mediaWhite: [Int32], red: [Int32], green: [Int32],
                      blue: [Int32], adaptation: [Int32], gamma: Int32) -> Data {
        func be32(_ value: UInt32) -> [UInt8] { [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)] }
        func be16(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }
        func s15(_ values: [Int32]) -> [UInt8] { values.flatMap { be32(UInt32(bitPattern: $0)) } }
        func ascii(_ text: String) -> [UInt8] { Array(text.utf8) }
        func padded(_ bytes: [UInt8]) -> [UInt8] { bytes + [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4) }
        func mluc(_ text: String) -> [UInt8] {
            let utf16 = text.utf16.flatMap { be16($0) }
            return ascii("mluc") + be32(0) + be32(1) + be32(12) + ascii("enUS") + be32(UInt32(utf16.count)) + be32(28) + utf16
        }
        func xyz(_ values: [Int32]) -> [UInt8] { ascii("XYZ ") + be32(0) + s15(values) }
        let trc = ascii("para") + be32(0) + be16(0) + be16(0) + s15([gamma])
        // Tag table order; the three TRCs share one element.
        let elements: [(signature: String, bytes: [UInt8])] = [
            ("desc", mluc(description)), ("cprt", mluc(copyright)), ("wtpt", xyz(mediaWhite)), ("rXYZ", xyz(red)),
            ("gXYZ", xyz(green)), ("bXYZ", xyz(blue)), ("rTRC", trc), ("chad", ascii("sf32") + be32(0) + s15(adaptation)),
        ]
        let tags = elements.map(\.signature) + ["gTRC", "bTRC"]
        let tableBytes = 4 + 12 * tags.count
        var body: [UInt8] = []
        var entries: [(String, UInt32, UInt32)] = []
        var trcEntry: (UInt32, UInt32) = (0, 0)
        for element in elements {
            let offset = UInt32(128 + tableBytes + body.count)
            entries.append((element.signature, offset, UInt32(element.bytes.count)))
            if element.signature == "rTRC" { trcEntry = (offset, UInt32(element.bytes.count)) }
            body += padded(element.bytes)
        }
        entries.append(("gTRC", trcEntry.0, trcEntry.1))
        entries.append(("bTRC", trcEntry.0, trcEntry.1))
        let size = UInt32(128 + tableBytes + body.count)
        var header: [UInt8] = be32(size) + be32(0) + be32(0x0430_0000) + ascii("mntr") + ascii("RGB ") + ascii("XYZ ")
        header += be16(UInt16(date.0)) + be16(UInt16(date.1)) + be16(UInt16(date.2)) + be16(0) + be16(0) + be16(0)
        header += ascii("acsp") + be32(0) + be32(0) + be32(0) + be32(0) + be32(0) + be32(0) + be32(0)
        header += s15([63190, 65536, 54061]) + be32(0) + [UInt8](repeating: 0, count: 16) + [UInt8](repeating: 0, count: 28)
        precondition(header.count == 128)
        var table = be32(UInt32(entries.count))
        for (signature, offset, length) in entries { table += ascii(signature) + be32(offset) + be32(length) }
        return Data(header + table + body)
    }

    /// `value` in s15Fixed16 (round to nearest).
    static func s15Fixed16(_ value: Double) -> Int32 { Int32((value * 65536).rounded()) }
}
