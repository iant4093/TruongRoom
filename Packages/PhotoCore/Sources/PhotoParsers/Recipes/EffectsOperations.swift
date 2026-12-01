/// The parameter parsers of the S15 operations (graph v3; S10–S15 operator sheets 0.10, 6.1, 6.2):
///
/// - `postCropVignette` versions 1 and 2 (ADR-140: VG-1 has version 1's parameters): `params` is exactly `{amount, feather, highlights, midpoint,
///   roundness, style}`. `amount` and `roundness` are integers in −100…100; `midpoint`,
///   `feather` and `highlights` are integers in 0…100. `style` is one of the three strings
///   `"highlightPriority"`, `"colorPriority"`, `"paintOverlay"`. Every field at its default
///   (0 / 50 / 0 / 50 / 0, Highlight Priority) is malformed: that is encoded as no operation.
///   This parser reads all three styles alike. Only Highlight Priority can be rendered (U-10):
///   whether a build renders the style is the caller's decision (the catalog's recipe codec
///   reports the other two as unsupported, after every structural check of the recipe has
///   passed), exactly as for the reserved Highlights and Shadows fields of `basicTone`.
/// - `grain` versions 1 and 4 (ADR-103: the same parameters, another operator): `params` is exactly
///   `{amount, roughness, seed, size}`. `amount`, `size` and `roughness` are integers in 0…100;
///   `seed` is an integer in 0…4294967295 (UInt32). The operation is present exactly when it has a
///   seed, so every field at its default is valid here (the seed survives a reset of the three rows).
///
/// Everything else (a missing or extra key, a fraction, a negative seed, another style string)
/// is malformed.
extension RecipeDecoder {
    public static let postCropVignetteKeys: Set<String> = ["amount", "feather", "highlights", "midpoint", "roundness", "style"]
    public static let postCropVignetteStyles: Set<String> = ["highlightPriority", "colorPriority", "paintOverlay"]
    public static let grainKeys: Set<String> = ["amount", "roughness", "seed", "size"]
    public static let grainSeedMaximum: Int64 = 4_294_967_295

    /// `postCropVignette` version 1 or 2 (the element's version is recorded by the decoder, ADR-140).
    static func postCropVignetteOperation(_ value: StrictJSONValue?) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "postCropVignette params must be an object") }
        try requireKeys(params, postCropVignetteKeys, context: "postCropVignette params")
        let amount = try rangedInteger(params["amount"], -100, 100, context: "postCropVignette amount")
        let midpoint = try rangedInteger(params["midpoint"], 0, 100, context: "postCropVignette midpoint")
        let roundness = try rangedInteger(params["roundness"], -100, 100, context: "postCropVignette roundness")
        let feather = try rangedInteger(params["feather"], 0, 100, context: "postCropVignette feather")
        let highlights = try rangedInteger(params["highlights"], 0, 100, context: "postCropVignette highlights")
        guard case .string(let style) = params["style"] else { throw ParseFailure(.malformed, "postCropVignette style must be a string") }
        guard postCropVignetteStyles.contains(style) else {
            throw ParseFailure(.malformed, "postCropVignette style is not highlightPriority, colorPriority or paintOverlay")
        }
        let allDefault = amount == 0 && midpoint == 50 && roundness == 0 && feather == 50 && highlights == 0 && style == "highlightPriority"
        guard !allDefault else {
            throw ParseFailure(.malformed, "postCropVignette with every field at its default is encoded as no operation")
        }
        return .postCropVignette(amount: amount, midpoint: midpoint, roundness: roundness, feather: feather, highlights: highlights,
                                 style: style)
    }

    /// `grain` version 1 or 4 (`version` is the element's, already checked against the table).
    static func grainOperation(_ value: StrictJSONValue?, version: Int) throws(ParseFailure) -> ParsedOperation {
        guard case .object(let params) = value else { throw ParseFailure(.malformed, "grain params must be an object") }
        try requireKeys(params, grainKeys, context: "grain params")
        let amount = try rangedInteger(params["amount"], 0, 100, context: "grain amount")
        let size = try rangedInteger(params["size"], 0, 100, context: "grain size")
        let roughness = try rangedInteger(params["roughness"], 0, 100, context: "grain roughness")
        guard case .number(let number) = params["seed"], let seed = number.int64 else {
            throw ParseFailure(.malformed, "grain seed must be an integer")
        }
        guard seed >= 0, seed <= grainSeedMaximum else { throw ParseFailure(.malformed, "grain seed is outside 0...4294967295") }
        return .grain(amount: amount, size: size, roughness: roughness, seed: UInt32(seed), version: version)
    }

    // Rehearsal: `rangedInteger(_:_:_:context:)` is S12's identical helper (ColorGradeOperation.swift);
    // S15's copy was a redeclaration once both slices were merged.
}
