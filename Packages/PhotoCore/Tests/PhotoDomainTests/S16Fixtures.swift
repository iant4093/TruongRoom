import Foundation
import PhotoDomain

/// The crop params of a fixture (`crop` v1 as recipe bytes carry it: fractions and degrees).
struct S16CropParams: Decodable {
    let left: Double
    let top: Double
    let right: Double
    let bottom: Double
    let angle: Double
    let aspect: CropAspect
    let quarterTurns: Int
    let flipH: Bool
    let constrain: Bool

    enum CodingKeys: String, CodingKey {
        case left, top, right, bottom, angle, aspect, quarterTurns, flipH, constrain
    }

    struct Ratio: Decodable {
        let w: Int
        let h: Int
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        left = try container.decode(Double.self, forKey: .left)
        top = try container.decode(Double.self, forKey: .top)
        right = try container.decode(Double.self, forKey: .right)
        bottom = try container.decode(Double.self, forKey: .bottom)
        angle = try container.decode(Double.self, forKey: .angle)
        quarterTurns = try container.decode(Int.self, forKey: .quarterTurns)
        flipH = try container.decode(Bool.self, forKey: .flipH)
        constrain = try container.decode(Bool.self, forKey: .constrain)
        if let text = try? container.decode(String.self, forKey: .aspect) {
            aspect = text == "free" ? .free : .original
        } else {
            let ratio = try container.decode(Ratio.self, forKey: .aspect)
            aspect = .ratio(width: ratio.w, height: ratio.h)
        }
    }

    /// The values the app holds for these params (edges in millionths, the angle in hundredths).
    var values: CropValues {
        get throws {
            func units(_ fraction: Double) -> Int { Int((fraction * 1_000_000).rounded(.toNearestOrAwayFromZero)) }
            return try CropValues(
                left: units(left), top: units(top), right: units(right), bottom: units(bottom),
                angleHundredths: Int((angle * 100).rounded(.toNearestOrAwayFromZero)), aspect: aspect,
                dihedral: DihedralTransform(quarterTurns: quarterTurns, flipH: flipH), constrain: constrain
            )
        }
    }
}

/// Tests/Fixtures/geometry/geometry-fixtures.json, written by make_geometry_fixtures.py from the
/// independent oracle (Tests/IndependentVerifier/s16_oracle.py).
struct S16GeometryFixtures: Decodable {
    struct Analytic: Decodable {
        struct Rotation: Decodable {
            let crop: S16CropParams
            let width: Int
            let height: Int
            let output: [Double]
            let source: [Double]
        }

        struct Straighten: Decodable {
            let line: [Double]
            let degrees: Double
            let hundredths: Int
        }

        struct Inscribed: Decodable {
            let aspect: Double
            let angle: Double
            let sourceWidth: Int
            let sourceHeight: Int
            let width: Double
            let height: Double
            let left: Double
            let top: Double
        }

        struct Size: Decodable {
            let crop: S16CropParams
            let sourceWidth: Int
            let sourceHeight: Int
            let cropSize: [Int]
            let outputSize: [Int]
        }

        let frot: Rotation
        let straighten: [Straighten]
        let inscribed: [Inscribed]
        let sizes: [Size]
    }

    struct Weights: Decodable {
        let f: Double
        let weights: [Double]
    }

    struct Grid: Decodable {
        /// Present for the compositions only.
        let exif: Int?
        let quarterTurns: Int
        let flipH: Bool
        let width: Int
        let height: Int
        let cells: [Int]
    }

    struct Resample: Decodable {
        let name: String
        let crop: S16CropParams
        let sourceWidth: Int
        let sourceHeight: Int
        let source: [Double]
        let width: Int
        let height: Int
        let opaque: Bool
        let color: [Double]
        let alpha: [Double]
        let composed: [Double]
    }

    let analytic: Analytic
    let weights: [Weights]
    let dihedral: [Grid]
    let compositions: [Grid]
    let resample: [Resample]

    static func url(_ name: String, filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/\(name)")
    }

    static func load() throws -> S16GeometryFixtures {
        try JSONDecoder().decode(S16GeometryFixtures.self, from: Data(contentsOf: url("geometry/geometry-fixtures.json")))
    }
}

/// Tests/Fixtures/recipes/s16-golden.json: recipes with a `crop` v1 operation and their values.
struct S16GoldenRecipes: Decodable {
    struct Values: Decodable {
        let left: Int
        let top: Int
        let right: Int
        let bottom: Int
        let angleHundredths: Int
        /// "free", "original" or "WxH".
        let aspect: String
        let quarterTurns: Int
        let flipH: Bool
        let constrain: Bool
        let renderIdentity: Bool

        var crop: CropValues {
            get throws {
                let parsed: CropAspect
                switch aspect {
                case "free": parsed = .free
                case "original": parsed = .original
                default:
                    let parts = aspect.split(separator: "x").compactMap { Int($0) }
                    parsed = .ratio(width: parts[0], height: parts[1])
                }
                return try CropValues(left: left, top: top, right: right, bottom: bottom, angleHundredths: angleHundredths, aspect: parsed,
                                      dihedral: DihedralTransform(quarterTurns: quarterTurns, flipH: flipH), constrain: constrain)
            }
        }
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let crop: Values
        let exposureHundredths: Int
        let withTone: Bool
        let operation: String
    }

    let asset: String
    let recipes: [Recipe]

    static func load() throws -> S16GoldenRecipes {
        try JSONDecoder().decode(S16GoldenRecipes.self, from: Data(contentsOf: S16GeometryFixtures.url("recipes/s16-golden.json")))
    }
}
