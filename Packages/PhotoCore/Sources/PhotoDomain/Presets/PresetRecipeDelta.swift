import Foundation

/// The supported settings of a preset as native values: a delta onto a recipe (S22a; INT-3). A
/// path that is absent leaves that parameter untouched (document 32: "absent: leave the
/// destination untouched"); a present value is set exactly, a default value included (0 is an
/// explicit value, not "untouched"). Only settings of operations this build renders can appear
/// (``PresetFieldTable``).
///
/// `grainSeed` is not a preset setting: it is the seed grain takes on the destination photo when
/// that photo has none (S15 seed rule), filled per destination by ``seeded(_:)`` before an apply
/// and recorded in the command intent as provenance.
public struct PresetRecipeDelta: Sendable, Hashable, Encodable {
    /// Native field path → value (``PresetFieldTable``).
    public let settings: [String: PresetSettingValue]
    public let grainSeed: UInt32?

    public init(settings: [String: PresetSettingValue], grainSeed: UInt32? = nil) {
        self.settings = settings
        self.grainSeed = grainSeed
    }

    /// An Exposure-only delta (S22a's form).
    public init(exposure: ExposureValue? = nil) {
        settings = exposure.map { [PresetFieldTable.exposurePath: .integer($0.hundredths)] } ?? [:]
        grainSeed = nil
    }

    public static let empty = PresetRecipeDelta()

    public var isEmpty: Bool { settings.isEmpty }

    /// The Exposure the delta sets, when it sets one.
    public var exposure: ExposureValue? {
        guard case .integer(let hundredths)? = settings[PresetFieldTable.exposurePath] else { return nil }
        return try? ExposureValue(hundredths: hundredths)
    }

    /// The paths in application (table) order; a path this build does not know is last, by name.
    public var orderedPaths: [String] {
        let known = PresetFieldTable.all.map(\.path).filter { settings[$0] != nil }
        let unknown = settings.keys.filter { PresetFieldTable.field($0) == nil }.sorted()
        return known + unknown
    }

    /// The operations the delta touches.
    public var operations: Set<String> {
        Set(settings.keys.compactMap { PresetFieldTable.field($0)?.operation })
    }

    /// Every setting is a known path with a value its field accepts.
    public var isValid: Bool {
        settings.allSatisfy { path, value in PresetFieldTable.field(path)?.accepts(value) ?? false }
    }

    /// The deltas merged in order; a later value of the same path wins.
    public static func merged(_ deltas: [PresetRecipeDelta]) -> PresetRecipeDelta {
        var settings: [String: PresetSettingValue] = [:]
        var seed: UInt32?
        for delta in deltas {
            settings.merge(delta.settings) { _, later in later }
            seed = delta.grainSeed ?? seed
        }
        return PresetRecipeDelta(settings: settings, grainSeed: seed)
    }

    /// The same delta with the seed a new grain operation on the destination stores when it sets a
    /// grain field (``GrainSeed/newOperation(for:)``; ADR-103: the fixed seed); otherwise unchanged.
    public func seeded(_ seed: UInt32?) -> PresetRecipeDelta {
        guard settings.keys.contains(where: { $0.hasPrefix(GrainValues.operationID + ".") }) else { return self }
        return PresetRecipeDelta(settings: settings, grainSeed: seed)
    }

    /// The operation values after the delta. Settings are applied in table order; a Transform
    /// (or, S17b, a lens distortion) that changed refits a crop whose Constrain is on when the
    /// source size is known.
    public func applied(to values: DevelopValues, geometrySource: GeometrySourceSize? = nil) -> DevelopValues {
        var result = values
        let context = PresetApplyContext(grainSeed: grainSeed, geometrySource: geometrySource)
        for field in PresetFieldTable.all {
            guard let value = settings[field.path], field.accepts(value) else { continue }
            field.apply(value, &result, context)
        }
        // S17d (batch B1-J): the Defringe numbers set each colour's window as a whole (S17 brief section
        // 10): both endpoints given are taken together, one is clamped to the photo's other endpoint.
        var defringe = DefringePresetDelta()
        for field in DefringeField.allCases {
            if case .integer(let number)? = settings[PresetFieldTable.defringePath(field)], field.range.contains(number) { defringe[field] = number }
        }
        if !defringe.isEmpty { result.defringe = defringe.applied(to: values.defringe) }
        // E-LRP batch 2 (F3, crs-map/7): Lightroom's Transform numbers are in the photo's unrotated sensor frame.
        // With the orientation known, the photo's Transform is taken into that frame, the delta's fields are set
        // there, and the result is taken back into S (an exact exchange of values; PerspectiveXMPMapping).
        if let orientation = geometrySource?.sensorOrientation, orientation != .up {
            let transform = PresetFieldTable.all.filter { $0.operation == PerspectiveValues.operationID }
            if transform.contains(where: { field in settings[field.path].map(field.accepts) == true }) {
                var sensor = values
                sensor.perspective = PerspectiveXMPMapping.sensor(values.perspective, orientation: orientation)
                for field in transform {
                    guard let value = settings[field.path], field.accepts(value) else { continue }
                    field.apply(value, &sensor, context)
                }
                result.perspective = PerspectiveXMPMapping.displayed(sensor.perspective, orientation: orientation)
            }
        }
        // S17b (batch B1-H): a lens setting that changes the warp (Enable, the Distortion amount,
        // Manual Distortion) refits a Constrain crop too, as a Lens Corrections edit does.
        if result.perspective != values.perspective || LensGeometryRefit.warpChanged(from: values.lens, to: result.lens) {
            result.crop = LensGeometryRefit.resolvedCrop(result.crop, values: result, source: geometrySource)
        }
        return result
    }

    /// The recipe after the delta (provider configuration, artifacts and graph version kept; the
    /// edit path writes the result at the current graph).
    /// With `geometrySource` (the photo's size and orientation) Lightroom's crop and Transform numbers are
    /// applied in its sensor frame (crs-map/7); without it as before.
    public func applied(to recipe: DevelopRecipe, geometrySource: GeometrySourceSize? = nil) -> DevelopRecipe {
        guard !isEmpty else { return recipe }
        let values = recipe.values
        let after = applied(to: values, geometrySource: geometrySource)
        return after == values ? recipe : recipe.with(values: after)
    }

    // MARK: Encoding

    private struct DynamicKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private struct ExposurePayload: Encodable {
        let hundredths: Int
    }

    private struct WhiteBalancePayload: Encodable {
        let mode: String
        let temperature: Int?
        let tint: Int?

        enum CodingKeys: String, CodingKey { case mode, temperature, tint }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(mode, forKey: .mode)
            try container.encodeIfPresent(temperature, forKey: .temperature)
            try container.encodeIfPresent(tint, forKey: .tint)
        }
    }

    private struct Setting: Encodable {
        let value: PresetSettingValue

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch value {
            case .integer(let number): try container.encode(number)
            case .knots(let knots): try container.encode(ToneCurveOperationElement.pairs(knots))
            case .splits(let splits): try container.encode(splits)
            case .token(let token): try container.encode(token)
            case .whiteBalance(let setting):
                try container.encode(WhiteBalancePayload(mode: setting.mode?.rawValue ?? "asShot", temperature: setting.temperature, tint: setting.tint))
            case .crop(let crop): try container.encode(CropOperationElement.Parameters(crop: crop))
            }
        }
    }

    /// `{"exposure":{"hundredths":37}}` (S22a's form), and for every other setting
    /// `{"<operation>":{"<rest of the path>":<value>}}`: `{"basicTone":{"contrast":10}}`,
    /// `{"colorMixer":{"hue.red":5,"mode":"grayscale"}}`, `{"toneCurve":{"master":[[0,0],[255,255]]}}`,
    /// `{"whiteBalance":{"setting":{"mode":"custom","temperature":5300,"tint":16}}}`; the grain seed
    /// as `{"grain":{"seed":n}}`. `{}` when nothing is applied.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: DynamicKey.self)
        var byOperation: [String: [(String, PresetSettingValue)]] = [:]
        for (path, value) in settings {
            guard let dot = path.firstIndex(of: ".") else { continue }
            byOperation[String(path[..<dot]), default: []].append((String(path[path.index(after: dot)...]), value))
        }
        if grainSeed != nil, byOperation[GrainValues.operationID] == nil { byOperation[GrainValues.operationID] = [] }
        for operation in byOperation.keys.sorted() {
            var nested = container.nestedContainer(keyedBy: DynamicKey.self, forKey: DynamicKey(operation))
            for (key, value) in (byOperation[operation] ?? []).sorted(by: { $0.0 < $1.0 }) {
                if operation == ExposureValue.operationID, key == "ev", case .integer(let hundredths) = value {
                    try nested.encode(hundredths, forKey: DynamicKey("hundredths"))
                } else {
                    try nested.encode(Setting(value: value), forKey: DynamicKey(key))
                }
            }
            if operation == GrainValues.operationID, let grainSeed {
                try nested.encode(grainSeed, forKey: DynamicKey("seed"))
            }
        }
    }
}
