import Foundation
import PhotoContracts
import PhotoDomain

/// A bounded writer of the Exif/TIFF stream that goes into a JPEG XL `Exif` box (S21 brief 2.4;
/// ISO/IEC 18181-2: the box holds a 4-byte TIFF-header offset, then this stream). ImageIO writes
/// Exif for its own formats; libjxl takes the bytes from us.
///
/// Only allowlisted tags are ever written: the S06 capture allowlist, Orientation 1, Software and
/// the output's pixel dimensions; and, only when ``OutputMetadata/extended`` is present (the user
/// chose All supported metadata), the extended capture fields, the body and lens serial numbers
/// and a GPS IFD. There is no MakerNote, no thumbnail IFD and no source offset. Big-endian, tags
/// ascending in each IFD, values word-aligned, at most 64 KiB and 1 KiB per text value.
enum ExifTIFFWriter {
    static let maximumBytes = 65_536
    static let maximumTextBytes = 1_024

    enum Value {
        case ascii(String)
        case bytes([UInt8])
        case shorts([UInt16])
        case longs([UInt32])
        case rationals([(UInt32, UInt32)])
        case signedRationals([(Int32, Int32)])
        case undefined([UInt8])

        var type: UInt16 {
            switch self {
            case .bytes: 1
            case .ascii: 2
            case .shorts: 3
            case .longs: 4
            case .rationals: 5
            case .undefined: 7
            case .signedRationals: 10
            }
        }

        /// Component count and big-endian payload.
        var encoded: (count: Int, payload: [UInt8]) {
            switch self {
            case .ascii(let text):
                let bytes = Array(text.utf8) + [0]
                return (bytes.count, bytes)
            case .bytes(let values), .undefined(let values):
                return (values.count, values)
            case .shorts(let values):
                return (values.count, values.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
            case .longs(let values):
                return (values.count, values.flatMap(ExifTIFFWriter.bigEndian))
            case .rationals(let values):
                return (values.count, values.flatMap { ExifTIFFWriter.bigEndian($0.0) + ExifTIFFWriter.bigEndian($0.1) })
            case .signedRationals(let values):
                return (values.count, values.flatMap {
                    ExifTIFFWriter.bigEndian(UInt32(bitPattern: $0.0)) + ExifTIFFWriter.bigEndian(UInt32(bitPattern: $0.1))
                })
            }
        }
    }

    struct Entry {
        let tag: UInt16
        let value: Value
    }

    static func bigEndian(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    /// The TIFF stream for `metadata` and an upright output of `pixelWidth` × `pixelHeight`.
    /// S21b: with `ppi`, IFD0 also carries XResolution, YResolution (ppi/1) and ResolutionUnit 2
    /// (inches).
    static func encode(_ metadata: OutputMetadata, pixelWidth: Int, pixelHeight: Int, ppi: Int? = nil) throws(PhotoError) -> Data {
        guard pixelWidth > 0, pixelHeight > 0, pixelWidth <= Int(UInt32.max), pixelHeight <= Int(UInt32.max) else {
            throw PhotoError(.invalidInput, safeDiagnostic: "Exif pixel dimensions \(pixelWidth)x\(pixelHeight) are not valid")
        }
        var ifd0: [Entry] = [Entry(tag: 0x0112, value: .shorts([1]))]
        if let ppi, ppi > 0, ppi <= 65_535 {
            ifd0.append(Entry(tag: 0x011A, value: .rationals([(UInt32(ppi), 1)])))
            ifd0.append(Entry(tag: 0x011B, value: .rationals([(UInt32(ppi), 1)])))
            ifd0.append(Entry(tag: 0x0128, value: .shorts([2])))
        }
        func text(_ tag: UInt16, _ value: String?, into entries: inout [Entry]) {
            guard let value, !value.isEmpty, value.utf8.count <= maximumTextBytes, !value.utf8.contains(0) else { return }
            entries.append(Entry(tag: tag, value: .ascii(value)))
        }
        text(0x010F, metadata.make, into: &ifd0)
        text(0x0110, metadata.model, into: &ifd0)
        text(0x0131, metadata.software, into: &ifd0)
        text(0x013B, metadata.artist, into: &ifd0)
        text(0x8298, metadata.copyright, into: &ifd0)

        var exif: [Entry] = [
            Entry(tag: 0x9000, value: .undefined(Array("0232".utf8))),
            Entry(tag: 0xA002, value: .longs([UInt32(pixelWidth)])),
            Entry(tag: 0xA003, value: .longs([UInt32(pixelHeight)])),
        ]
        if let value = metadata.exposureTime { exif.append(Entry(tag: 0x829A, value: .rationals([rational(value)]))) }
        if let value = metadata.fNumber { exif.append(Entry(tag: 0x829D, value: .rationals([rational(value)]))) }
        if let value = metadata.iso { exif.append(Entry(tag: 0x8827, value: .shorts([UInt16(clamping: value)]))) }
        text(0x9003, metadata.dateTimeOriginal, into: &exif)
        text(0x9291, metadata.subsecTimeOriginal, into: &exif)
        if let value = metadata.focalLength { exif.append(Entry(tag: 0x920A, value: .rationals([rational(value)]))) }
        if let value = metadata.focalLengthIn35mmFilm { exif.append(Entry(tag: 0xA405, value: .shorts([UInt16(clamping: value)]))) }
        text(0xA433, metadata.lensMake, into: &exif)
        text(0xA434, metadata.lensModel, into: &exif)

        var gps: [Entry] = []
        if let extended = metadata.extended {
            if let value = extended.exposureProgram { exif.append(Entry(tag: 0x8822, value: .shorts([UInt16(clamping: value)]))) }
            if let value = extended.exposureBias, value.isFinite { exif.append(Entry(tag: 0x9204, value: .signedRationals([signedRational(value)]))) }
            if let value = extended.meteringMode { exif.append(Entry(tag: 0x9207, value: .shorts([UInt16(clamping: value)]))) }
            if let value = extended.flash { exif.append(Entry(tag: 0x9209, value: .shorts([UInt16(clamping: value)]))) }
            if let value = extended.whiteBalance { exif.append(Entry(tag: 0xA403, value: .shorts([UInt16(clamping: value)]))) }
            text(0xA431, extended.bodySerialNumber, into: &exif)
            if let values = extended.lensSpecification, values.count == 4, values.allSatisfy({ $0.isFinite && $0 >= 0 }) {
                exif.append(Entry(tag: 0xA432, value: .rationals(values.map(rational))))
            }
            text(0xA435, extended.lensSerialNumber, into: &exif)
            if let location = extended.location { gps = gpsEntries(location) }
        }

        // Layout: header (8) | IFD0 | Exif IFD | GPS IFD | out-of-line values.
        let ifd0Count = ifd0.count + 1 + (gps.isEmpty ? 0 : 1)
        let ifd0Offset = 8
        let exifOffset = ifd0Offset + 2 + 12 * ifd0Count + 4
        let gpsOffset = exifOffset + 2 + 12 * exif.count + 4
        let dataOffset = gps.isEmpty ? gpsOffset : gpsOffset + 2 + 12 * gps.count + 4
        ifd0.append(Entry(tag: 0x8769, value: .longs([UInt32(exifOffset)])))
        if !gps.isEmpty { ifd0.append(Entry(tag: 0x8825, value: .longs([UInt32(gpsOffset)]))) }

        var outOfLine: [UInt8] = []
        func directory(_ entries: [Entry]) -> [UInt8] {
            let sorted = entries.sorted { $0.tag < $1.tag }
            var bytes: [UInt8] = [UInt8(sorted.count >> 8), UInt8(sorted.count & 0xFF)]
            for entry in sorted {
                let encoded = entry.value.encoded
                bytes += [UInt8(entry.tag >> 8), UInt8(entry.tag & 0xFF), UInt8(entry.value.type >> 8), UInt8(entry.value.type & 0xFF)]
                bytes += bigEndian(UInt32(encoded.count))
                if encoded.payload.count <= 4 {
                    bytes += encoded.payload + [UInt8](repeating: 0, count: 4 - encoded.payload.count)
                } else {
                    bytes += bigEndian(UInt32(dataOffset + outOfLine.count))
                    outOfLine += encoded.payload
                    if outOfLine.count % 2 == 1 { outOfLine.append(0) }
                }
            }
            return bytes + [0, 0, 0, 0] // no next IFD (never a thumbnail IFD1)
        }
        var stream: [UInt8] = [0x4D, 0x4D, 0x00, 0x2A] + bigEndian(UInt32(ifd0Offset))
        stream += directory(ifd0)
        stream += directory(exif)
        if !gps.isEmpty { stream += directory(gps) }
        stream += outOfLine
        guard stream.count <= maximumBytes else {
            throw PhotoError(.invalidInput, safeDiagnostic: "the Exif block is \(stream.count) bytes, over the 64 KiB limit")
        }
        return Data(stream)
    }

    /// GPS IFD entries of a location (version 2.3; WGS-84 assumed, as the source records).
    static func gpsEntries(_ location: OutputLocation) -> [Entry] {
        guard location.latitude.isFinite, location.longitude.isFinite, abs(location.latitude) <= 90, abs(location.longitude) <= 180 else {
            return []
        }
        var entries: [Entry] = [
            Entry(tag: 0x0000, value: .bytes([2, 3, 0, 0])),
            Entry(tag: 0x0001, value: .ascii(location.latitude < 0 ? "S" : "N")),
            Entry(tag: 0x0002, value: .rationals(degreesMinutesSeconds(abs(location.latitude)))),
            Entry(tag: 0x0003, value: .ascii(location.longitude < 0 ? "W" : "E")),
            Entry(tag: 0x0004, value: .rationals(degreesMinutesSeconds(abs(location.longitude)))),
        ]
        if let altitude = location.altitude, altitude.isFinite {
            entries.append(Entry(tag: 0x0005, value: .bytes([altitude < 0 ? 1 : 0])))
            entries.append(Entry(tag: 0x0006, value: .rationals([rational(abs(altitude))])))
        }
        if let time = location.timeStamp, let parts = timeParts(time) {
            entries.append(Entry(tag: 0x0007, value: .rationals(parts)))
        }
        if let direction = location.imageDirection, direction.isFinite, direction >= 0, direction < 360 {
            entries.append(Entry(tag: 0x0010, value: .ascii(location.imageDirectionReference == "M" ? "M" : "T")))
            entries.append(Entry(tag: 0x0011, value: .rationals([rational(direction)])))
        }
        if let date = location.dateStamp, date.utf8.count == 10 {
            entries.append(Entry(tag: 0x001D, value: .ascii(date)))
        }
        return entries
    }

    static func degreesMinutesSeconds(_ degrees: Double) -> [(UInt32, UInt32)] {
        let whole = degrees.rounded(.down)
        let minutesFull = (degrees - whole) * 60
        let minutes = minutesFull.rounded(.down)
        let seconds = (minutesFull - minutes) * 60
        return [(UInt32(whole), 1), (UInt32(minutes), 1), (UInt32((seconds * 10_000).rounded()), 10_000)]
    }

    /// "HH:mm:ss" or "HH:mm:ss.ss" as three rationals; nil when it is not a time of day.
    static func timeParts(_ text: String) -> [(UInt32, UInt32)]? {
        let parts = text.split(separator: ":")
        guard parts.count == 3, let hours = UInt32(parts[0]), let minutes = UInt32(parts[1]), let seconds = Double(parts[2]),
              hours < 24, minutes < 60, seconds >= 0, seconds < 61
        else { return nil }
        return [(hours, 1), (minutes, 1), (UInt32((seconds * 100).rounded()), 100)]
    }

    /// The closest fraction with a denominator ≤ 1,000,000 (continued fractions): 0.004 → 1/250,
    /// 5.6 → 28/5, 100 → 100/1. Non-positive or non-finite values give 0/1.
    static func rational(_ value: Double) -> (UInt32, UInt32) {
        guard value.isFinite, value > 0 else { return (0, 1) }
        guard value < Double(UInt32.max) else { return (UInt32.max, 1) }
        var x = value
        var a = x.rounded(.down)
        var previousNumerator = 1.0, previousDenominator = 0.0
        var numerator = a, denominator = 1.0
        var steps = 0
        while abs(value - numerator / denominator) > value * 1e-9, steps < 32 {
            steps += 1
            let fraction = x - a
            guard fraction > 1e-12 else { break }
            x = 1 / fraction
            a = x.rounded(.down)
            let nextNumerator = previousNumerator + a * numerator
            let nextDenominator = previousDenominator + a * denominator
            guard nextDenominator <= 1_000_000, nextNumerator < Double(UInt32.max) else { break }
            previousNumerator = numerator
            previousDenominator = denominator
            numerator = nextNumerator
            denominator = nextDenominator
        }
        return (UInt32(numerator), UInt32(denominator))
    }

    static func signedRational(_ value: Double) -> (Int32, Int32) {
        let magnitude = rational(abs(value))
        let numerator = Int32(clamping: Int64(magnitude.0))
        return (value < 0 ? -numerator : numerator, Int32(clamping: Int64(magnitude.1)))
    }
}
