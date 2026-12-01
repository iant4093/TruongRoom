import Foundation
import Testing
import PhotoDomain

/// D2 (digest value type), D3 (sequence/generation bounds) and version wrappers.
@Suite("Digests, sequences and versions")
struct ValueTypeTests {
    // MARK: D2

    @Test("SHA-256 hex round-trips as lowercase; wrong lengths and digits are rejected")
    func digestHex() throws {
        let abc = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let digest = try SHA256Digest(hex: abc.uppercased())
        #expect(digest.hex == abc)
        #expect(digest.bytes.count == 32)
        #expect(digest.bytes.first == 0xba)
        #expect(try SHA256Digest(bytes: digest.bytes) == digest)
        #expect(caughtPhotoError { _ = try SHA256Digest(hex: String(abc.dropLast())) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try SHA256Digest(hex: "z" + abc.dropFirst()) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try SHA256Digest(bytes: [UInt8](repeating: 0, count: 31)) }?.code == .invalidInput)
        #expect(caughtPhotoError { _ = try SHA256Digest(bytes: [UInt8](repeating: 0, count: 33)) }?.code == .invalidInput)
    }

    // MARK: D3

    @Test("Command sequences are > 0; zero and negative values are rejected", arguments: [0, -1, Int64.min])
    func commandSequenceBounds(value: Int64) {
        #expect(caughtPhotoError { _ = try CommandSequence(value) }?.code == .invalidInput)
    }

    @Test("Catalog sequence starts at 0 and allocates 1, 2, …")
    func catalogSequence() throws {
        #expect(CatalogSequence.initial.rawValue == 0)
        #expect(try CatalogSequence.initial.nextCommandSequence().rawValue == 1)
        #expect(try CatalogSequence(41).nextCommandSequence().rawValue == 42)
        #expect(caughtPhotoError { _ = try CatalogSequence(-1) }?.code == .integrityFailure)
    }

    @Test("Int64.max overflow is an integrity failure, never a wrap-around")
    func overflow() throws {
        let top = try CatalogSequence(Int64.max)
        #expect(caughtPhotoError { _ = try top.nextCommandSequence() }?.code == .integrityFailure)
        let generation = try VariantGeneration(Int64.max)
        #expect(caughtPhotoError { _ = try generation.next() }?.code == .integrityFailure)
        #expect(try VariantGeneration.initial.next().rawValue == 1)
        #expect(caughtPhotoError { _ = try VariantGeneration(-1) }?.code == .integrityFailure)
    }

    // MARK: Versions

    @Test("Versions are 1…UInt32.max; stored values outside are integrity failures")
    func versions() throws {
        #expect(try CatalogSchemaVersion(1).rawValue == 1)
        #expect(caughtPhotoError { _ = try RecipeSchemaVersion(0) }?.code == .invalidInput)
        #expect(try GraphVersion(stored: Int64(UInt32.max)).rawValue == UInt32.max)
        #expect(caughtPhotoError { _ = try GraphVersion(stored: Int64(UInt32.max) + 1) }?.code == .integrityFailure)
        #expect(caughtPhotoError { _ = try ArtifactContainerVersion(stored: 0) }?.code == .integrityFailure)
        #expect(caughtPhotoError { _ = try ArtifactContainerVersion(stored: -5) }?.code == .integrityFailure)
    }

    @Test("Only registered versions are readable or writable")
    func versionSupport() throws {
        let one = try CatalogSchemaVersion(1)
        let two = try CatalogSchemaVersion(2)
        let support = VersionSupport(readable: [one], writable: [one])
        #expect(support.canRead(one) && support.canWrite(one))
        #expect(!support.canRead(two) && !support.canWrite(two))
        #expect(support.newestWritable == one)
    }

    @Test("Operation algorithm versions name their operation")
    func operationVersions() throws {
        let version = try OperationAlgorithmVersion(operation: "exposure", version: Version(1))
        #expect(version.operation == "exposure")
        #expect(caughtPhotoError { _ = try OperationAlgorithmVersion(operation: "", version: Version(1)) }?.code == .invalidInput)
    }
}
