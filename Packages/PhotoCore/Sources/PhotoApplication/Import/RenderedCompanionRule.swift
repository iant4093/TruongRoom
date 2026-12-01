import Foundation
import PhotoDomain

/// S19d-1's interim RAW+JPEG/HEIF rule (ADR-037 item 4; ADR-048 item 2), **replaced by S19d's
/// pairing** (``ImportPairing``: a companion attaches to its one RAW as a sidecar; two RAWs with
/// one stem are never guessed). The interim rule now applies only to a store without the v11
/// tables (a test double or an older store that cannot record sidecars): a rendered file with a
/// camera RAW of the same name in the same folder is **reported and not imported**, as before.
enum RenderedCompanionRule {
    /// The relative paths a RAW sibling of `relativePath` could have (``ImportPairing/rawSiblingCandidates(of:)``).
    static func rawSiblingCandidates(ofRendered relativePath: String) -> [String] {
        ImportPairing.rawSiblingCandidates(of: relativePath)
    }

    /// The stored outcome detail of a companion: `rawCompanion:<JPEG|HEIF|image>:<RAW file name>`
    /// (a file name, never a path), so the report can say whose companion the file is.
    static func outcomeDetail(rendered relativePath: String, rawSibling: String) -> String {
        ImportCoordinator.interimCompanionDetail(rendered: relativePath, rawSibling: rawSibling)
    }
}
