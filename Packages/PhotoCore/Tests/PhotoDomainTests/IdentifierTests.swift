import Foundation
import Testing
import PhotoDomain

/// D1 (brief section 6): fixed ID/byte fixtures in RFC 4122 network order.
@Suite("Entity IDs: 16-byte network-order fixtures")
struct IdentifierTests {
    /// (lowercase string, expected network-order bytes)
    static let fixtures: [(String, [UInt8])] = [
        ("00112233-4455-6677-8899-aabbccddeeff",
         [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]),
        ("01020304-0506-0708-090a-0b0c0d0e0f10",
         [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10]),
        ("ffffffff-ffff-ffff-ffff-ffffffffffff", Array(repeating: 0xff, count: 16)),
    ]

    @Test("String → bytes → string round-trips the fixed fixtures", arguments: 0..<3)
    func roundTrip(index: Int) throws {
        let (text, bytes) = Self.fixtures[index]
        let id = try AssetID(string: text)
        #expect(id.networkOrderBytes == bytes)
        #expect(id.description == text)
        let decoded = try AssetID(networkOrderBytes: bytes)
        #expect(decoded == id)
        #expect(decoded.description == text)
    }

    @Test("Mixed-endian trap: bytes are not a native/GUID little-endian layout")
    func mixedEndianTrap() throws {
        let id = try VariantID(string: "01020304-0506-0708-090a-0b0c0d0e0f10")
        // A mixed-endian (Microsoft GUID) encoder would produce 04 03 02 01 06 05 08 07 …
        let mixedEndian: [UInt8] = [0x04, 0x03, 0x02, 0x01, 0x06, 0x05, 0x08, 0x07,
                                    0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10]
        #expect(id.networkOrderBytes != mixedEndian)
        #expect(id.networkOrderBytes.prefix(4) == [0x01, 0x02, 0x03, 0x04])
        // Decoding the mixed-endian bytes yields a different ID, never the same one.
        #expect(try VariantID(networkOrderBytes: mixedEndian) != id)
    }

    @Test("Display form is lowercase even though UUID.uuidString is uppercase")
    func lowercaseDescription() throws {
        let id = try CommandID(string: "AABBCCDD-EEFF-0011-2233-445566778899")
        #expect(id.uuid.uuidString == "AABBCCDD-EEFF-0011-2233-445566778899")
        #expect(id.description == "aabbccdd-eeff-0011-2233-445566778899")
        let random = CatalogID()
        #expect(random.description == random.description.lowercased())
    }

    @Test("Wrong byte lengths are invalidInput", arguments: [0, 1, 15, 17, 32])
    func wrongLengths(count: Int) {
        let error = caughtPhotoError { _ = try AssetID(networkOrderBytes: [UInt8](repeating: 1, count: count)) }
        #expect(error?.code == .invalidInput)
    }

    @Test("Malformed strings are rejected", arguments: [
        "", "00112233445566778899aabbccddeeff", "00112233-4455-6677-8899-aabbccddeef",
        "00112233-4455-6677-8899-aabbccddeeffa", "0011223g-4455-6677-8899-aabbccddeeff",
        "{00112233-4455-6677-8899-aabbccddeeff}",
    ])
    func malformedStrings(text: String) {
        #expect(throws: PhotoError.self) { _ = try RevisionID(string: text) }
    }

    @Test("Codable uses the lowercase string form")
    func codable() throws {
        let id = try HistoryEventID(string: "00112233-4455-6677-8899-AABBCCDDEEFF")
        let data = try JSONEncoder().encode([id])
        #expect(String(decoding: data, as: UTF8.self) == #"["00112233-4455-6677-8899-aabbccddeeff"]"#)
        #expect(try JSONDecoder().decode([HistoryEventID].self, from: data) == [id])
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode([HistoryEventID].self, from: Data(#"["not-an-id"]"#.utf8))
        }
    }

    @Test("New IDs are random version-4 UUIDs")
    func newIDsAreRandom() {
        let ids = (0..<1000).map { _ in OperationID() }
        #expect(Set(ids).count == 1000)
        for id in ids.prefix(20) {
            #expect(id.networkOrderBytes[6] >> 4 == 4, "version nibble")
            #expect(id.networkOrderBytes[8] >> 6 == 0b10, "RFC 4122 variant")
        }
    }
}
