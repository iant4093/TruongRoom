import Foundation
import PhotoDomain

/// The perspective params of a fixture (`perspective` v1 as recipe bytes carry it: slider units,
/// rotate in degrees).
struct S16bPerspectiveParams: Decodable, Hashable {
    let aspect: Double
    let horizontal: Double
    let rotate: Double
    let scale: Double
    let vertical: Double
    let x: Double
    let y: Double
    /// ADR-099.3: the operation version the oracle modelled (absent: 1, OP-PERSPECTIVE-1).
    let version: Int?

    /// The values the app holds for these params (rotate, x and y in tenths).
    var values: PerspectiveValues {
        get throws {
            func tenths(_ value: Double) -> Int { Int((value * 10).rounded(.toNearestOrAwayFromZero)) }
            return try PerspectiveValues(vertical: Int(vertical), horizontal: Int(horizontal), rotateTenths: tenths(rotate), aspect: Int(aspect),
                                         scale: Int(scale), xTenths: tenths(x), yTenths: tenths(y), version: version ?? 1)
        }
    }
}

/// Tests/Fixtures/geometry/perspective-fixtures.json, written by make_perspective_fixtures.py from
/// the independent oracle's perspective mode (Tests/IndependentVerifier/s16_oracle.py).
struct S16bPerspectiveFixtures: Decodable {
    struct Point: Decodable {
        let output: [Double]
        /// Nil where the output is fill by the map alone (behind the camera, or beyond the far limit).
        let source: [Double]?
        let coverage: Double
    }

    struct PointCase: Decodable {
        let name: String
        let sourceWidth: Int
        let sourceHeight: Int
        let crop: S16CropParams
        let perspective: S16bPerspectiveParams
        let outputSize: [Int]
        let opaque: Bool
        let points: [Point]
    }

    struct Pair: Decodable {
        let source: [Double]
        let output: [Double]
    }

    struct RoundTrip: Decodable {
        let sourceWidth: Int
        let sourceHeight: Int
        let perspective: S16bPerspectiveParams
        let pairs: [Pair]
    }

    struct Keystone: Decodable {
        let vertical: Int
        let ratio: Double
    }

    struct Constrain: Decodable {
        let sourceWidth: Int
        let sourceHeight: Int
        let perspective: S16bPerspectiveParams
        let aspect: Double
        let halfHeight: Double
    }

    let points: [PointCase]
    let roundTrip: [RoundTrip]
    let keystone: [Keystone]
    let constrain: [Constrain]

    static func load() throws -> S16bPerspectiveFixtures {
        try JSONDecoder().decode(S16bPerspectiveFixtures.self, from: Data(contentsOf: S16GeometryFixtures.url("geometry/perspective-fixtures.json")))
    }
}

/// Tests/Fixtures/recipes/s16b-golden.json: recipes with a `perspective` v1 operation and their values.
struct S16bGoldenRecipes: Decodable {
    struct Values: Decodable {
        let vertical: Int
        let horizontal: Int
        let rotateTenths: Int
        let aspect: Int
        let scale: Int
        let xTenths: Int
        let yTenths: Int
        let hasHomography: Bool
        let version: Int

        var perspective: PerspectiveValues {
            get throws {
                try PerspectiveValues(vertical: vertical, horizontal: horizontal, rotateTenths: rotateTenths, aspect: aspect, scale: scale,
                                      xTenths: xTenths, yTenths: yTenths, version: version)
            }
        }
    }

    struct Recipe: Decodable {
        let name: String
        let bytes: String
        let perspective: Values
        let exposureHundredths: Int
        let withTone: Bool
        let withCrop: Bool
        let operation: String
    }

    let asset: String
    let recipes: [Recipe]

    static func load() throws -> S16bGoldenRecipes {
        try JSONDecoder().decode(S16bGoldenRecipes.self, from: Data(contentsOf: S16GeometryFixtures.url("recipes/s16b-golden.json")))
    }

    /// The crop of the golden "perspective-with-everything" (make_recipe_fixtures.py writes it).
    static var everythingCrop: CropValues {
        get throws { try CropValues(left: 100_000, top: 120_000, right: 850_000, bottom: 900_000, angleHundredths: 172, aspect: .free) }
    }
}
