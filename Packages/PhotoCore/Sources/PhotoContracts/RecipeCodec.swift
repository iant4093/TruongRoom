import Foundation
import PhotoDomain

/// Decodes stored recipe bytes with the strict decoder (implemented by PhotoCatalog over
/// PhotoParsers). `ownerAssetID` is the variant's asset; a recipe for another asset is
/// rejected. Errors: `invalidInput` for bytes about to be written (`.write`), and for stored
/// bytes (`.read`) `integrityFailure` (malformed) or `unsupportedOperation` (a newer
/// operation, version or feature: rendering is blocked, the bytes are kept).
public protocol RecipeCodec: Sendable {
    func decode(_ bytes: Data, ownerAssetID: AssetID, context: RecipeDecodeContext) throws(PhotoError) -> DevelopRecipe
}

public enum RecipeDecodeContext: Sendable, Hashable {
    case read
    case write
}

extension RecipeCodec {
    /// The write-time self-consistency gate (S05 brief section 2.2 step 3): encodes `recipe`,
    /// requires the strict decoder to accept the bytes and a re-encoding of the result to
    /// reproduce them exactly. Otherwise `invalidInput`, and nothing is written.
    public func encodeForWrite(_ recipe: DevelopRecipe) throws(PhotoError) -> Data {
        let bytes = try RecipeEncoder.encode(recipe)
        let decoded = try decode(bytes, ownerAssetID: recipe.sourceAssetID, context: .write)
        let again = try RecipeEncoder.encode(decoded)
        guard again == bytes, decoded == recipe else {
            throw PhotoError(.invalidInput, safeDiagnostic: "recipe bytes do not survive a strict decode and re-encode")
        }
        return bytes
    }
}
