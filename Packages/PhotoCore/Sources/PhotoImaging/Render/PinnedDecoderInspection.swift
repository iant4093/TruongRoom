import Foundation
import PhotoContracts
import PhotoDomain

/// S04b: how the engine turns a source's default inspection and its handle's decoder pin into the
/// inspection that renders it (``DecoderSelection``). Pure apart from the provider call, so the
/// rule is unit-tested with a fake provider that offers or withdraws a pin.
///
/// - unpinned, or pinned to the provider's default: the default inspection, unchanged (every
///   configuration, hash and cached surface from before S04b stays valid);
/// - pinned to an offered version that is not the default: the provider's inspection with that
///   version selected first (its controls read back with it), configuration `decoderSelection`
///   "pinned" with that `decoderVersion`, its own hash (so its own fit surfaces and keys);
/// - pinned to a version that is not offered (or whose read-back differed, or that does not
///   decode the file): an inspection **without** a configuration that names the version
///   (`unavailableDecoder`), so nothing can decode it and Develop shows the upgrade command.
enum PinnedDecoderInspection {
    enum Resolution: Equatable {
        /// This inspection renders the source.
        case ready(SourceInspection)
        /// The pinned decoder's own inspection is needed (heavy lane).
        case needsPinned(version: String)
    }

    /// The cache key of a pinned decoder's inspection.
    struct Key: Hashable {
        let sourceHash: SHA256Digest
        let orientation: Int
        let providerID: String
        let version: String
    }

    static func key(_ source: RawSourceHandle, version: String) -> Key {
        Key(sourceHash: source.sourceHash, orientation: source.orientation.rawValue, providerID: source.decoderPin?.providerID ?? "",
            version: version)
    }

    static func resolve(base: SourceInspection, pin: DecoderPin?) -> Resolution {
        // A source the provider cannot decode at all reports that (Tier C), pinned or not.
        guard base.inspection.decodability.isDecodable, base.config != nil else { return .ready(base) }
        switch DecoderSelection.resolve(pinnedProviderID: pin?.providerID, pinnedVersion: pin?.decoderVersion, inspection: base.inspection) {
        case .providerDefault: return .ready(base)
        case .pinned(let version): return .needsPinned(version: version)
        case .unavailable(let version): return .ready(unavailable(base: base, version: version))
        }
    }

    /// The inspection of a pinned decoder that cannot render the file: the default inspection's
    /// facts (offered versions, default, sizes) without any configuration.
    static func unavailable(base: SourceInspection, version: String) -> SourceInspection {
        SourceInspection(
            inspection: base.inspection, config: nil, configHash: nil, declaredSizeMismatch: base.declaredSizeMismatch,
            orientationMismatch: base.orientationMismatch, unavailableDecoder: version
        )
    }

    /// The provider's inspection of the pinned version (heavy-lane job body), built into a source
    /// inspection by `make`; the unavailable inspection when the provider refuses the version or
    /// its read-back differs from it.
    static func inspectPinned(
        provider: any RawProvider, source: RawSourceHandle, version: String, base: SourceInspection,
        make: (RawInspection) throws -> SourceInspection
    ) rethrows -> SourceInspection {
        try sourceInspection(provider.inspect(source, decoderVersion: version), version: version, base: base, make: make)
    }

    /// The provider's answer for the pinned version (nil: refused) checked and built: a refused
    /// version, a read-back other than the pin, another provider or an undecodable result is the
    /// unavailable inspection.
    static func sourceInspection(
        _ raw: RawInspection?, version: String, base: SourceInspection, make: (RawInspection) throws -> SourceInspection
    ) rethrows -> SourceInspection {
        guard let raw, raw.decodability.isDecodable, raw.readBackDecoderVersion == version, raw.providerID == base.inspection.providerID
        else { return unavailable(base: base, version: version) }
        return try make(raw)
    }
}
