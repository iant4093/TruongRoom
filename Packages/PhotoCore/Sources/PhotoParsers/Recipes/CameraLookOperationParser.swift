/// The parameter parser of the S18a operation (S18 brief section 3.1; graph v3).
///
/// `cameraLook` version 1: `params` is exactly `{look}`, and `look` is exactly
/// `{id, sha256, version}`: `id` 1…64 bytes of `[a-z0-9.-]`, `version` a JSON integer in 1…65535,
/// `sha256` 64 lowercase hexadecimal digits. Anything else is malformed. There is no encoding of
/// "no look": Apple native is the absence of the operation.
///
/// The parser reads the reference only. Whether this copy of the app has the look's bytes is a
/// render-time dependency question (`missingProfile`): a recipe that names a look the app cannot
/// load is kept, shown as not rendered and refused by export; it is never rendered without it.
extension RecipeDecoder {
    public static let cameraLookKeys: Set<String> = ["look"]
    public static let cameraLookReferenceKeys: Set<String> = ["id", "sha256", "version"]
    public static let cameraLookVersionRange: ClosedRange<Int64> = 1...65535

    static func cameraLookOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "cameraLook params must be an object") }
        try requireKeys(params, cameraLookKeys, context: "cameraLook params")
        guard case .object(let look)? = params["look"] else { throw ParseFailure(.malformed, "cameraLook look must be an object") }
        try requireKeys(look, cameraLookReferenceKeys, context: "cameraLook look")
        guard case .string(let id)? = look["id"], CameraLookFileParser.isLookID(id) else {
            throw ParseFailure(.malformed, "cameraLook id must be 1 to 64 characters of a-z, 0-9, dot and hyphen")
        }
        guard case .number(let number)? = look["version"], let version = number.int64, cameraLookVersionRange.contains(version) else {
            throw ParseFailure(.malformed, "cameraLook version must be an integer from 1 to 65535")
        }
        guard case .string(let sha256)? = look["sha256"], CameraLookFileParser.isLowercaseSHA256(sha256) else {
            throw ParseFailure(.malformed, "cameraLook sha256 must be 64 lowercase hex digits")
        }
        return .cameraLook(id: id, version: Int(version), sha256: sha256)
    }
}
