import Foundation
import PhotoDomain

/// `lensProfile` / `lensManual` params (recipe JSON, as the independent oracle writes them) → Domain
/// values. The test's own small converter (the production mapping is the catalog codec's).
enum S17bLensParams {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func profile(_ any: Any?) throws -> LensProfileValues {
        guard let params = any as? [String: Any] else { return .identity }
        let enable = params["enable"] as? Bool ?? false
        var reference: LensProfileReference?
        if let p = params["profile"] as? [String: Any] {
            reference = try LensProfileReference(
                calibAspect: number(p["calibAspect"]), calibCrop: number(p["calibCrop"]), key: string(p["key"]),
                mountRelation: try token(p["mountRelation"], LensMountRelation.self), name: string(p["name"]),
                source: try token(p["source"], LensProfileSourceID.self), sourceVersion: string(p["sourceVersion"])
            )
        }
        var resolution: LensProfileResolution?
        if let r = params["resolved"] as? [String: Any] {
            let center = try numbers(r["center"])
            func acm(_ object: [String: Any], count: Int) throws -> LensACMModel {
                let focal = try numbers(object["focal"]), imageCenter = try numbers(object["imageCenter"])
                return try LensACMModel(focalX: focal[0], focalY: focal[1], centerX: imageCenter[0], centerY: imageCenter[1],
                                        terms: try numbers(object["terms"]), termCount: count)
            }
            var distortion: LensDistortionTerms?
            if let d = r["distortion"] as? [String: Any] {
                let model = try string(d["model"])
                switch model {
                case "poly3": distortion = .poly3(k1: try numbers(d["terms"])[0])
                case "poly5": let t = try numbers(d["terms"]); distortion = .poly5(k1: t[0], k2: t[1])
                case "ptlens": let t = try numbers(d["terms"]); distortion = .ptlens(a: t[0], b: t[1], c: t[2])
                case "acm": distortion = .acm(try acm(d, count: 5))
                default: throw Failure(description: "distortion model \(model)")
                }
            }
            var tca: LensTCATerms?
            if let t = r["tca"] as? [String: Any] {
                switch try string(t["model"]) {
                case "linear": let n = try numbers(t["terms"]); tca = .linear(red: n[0], blue: n[1])
                case "poly3": tca = .poly3(try numbers(t["terms"]))
                default:
                    guard let red = t["red"] as? [String: Any], let blue = t["blue"] as? [String: Any] else { throw Failure(description: "acm tca") }
                    tca = .acm(red: try LensACMChromatic(model: try acm(red, count: 5), scale: number(red["scale"])),
                               blue: try LensACMChromatic(model: try acm(blue, count: 5), scale: number(blue["scale"])))
                }
            }
            var vignetting: LensVignettingTerms?
            if let v = r["vignetting"] as? [String: Any] {
                if try string(v["model"]) == "pa" {
                    let n = try numbers(v["terms"])
                    vignetting = .pa(k1: n[0], k2: n[1], k3: n[2])
                } else {
                    vignetting = .acm(try acm(v, count: 3))
                }
            }
            let flags = try ((r["flags"] as? [String]) ?? []).map { try token($0, LensResolutionFlag.self) }
            guard let orientation = ExifOrientation(rawValue: Int(try number(r["orientation"]))) else { throw Failure(description: "orientation") }
            resolution = try LensProfileResolution(
                centerX: center[0], centerY: center[1], distortion: distortion, tca: tca, vignetting: vignetting, flags: flags,
                imageCrop: number(r["imageCrop"]), orientation: orientation, realFocal: number(r["realFocal"])
            )
        }
        let scales = params["scales"] as? [String: Any] ?? [:]
        let selection = params["selection"] as? [String: Any] ?? [:]
        let shot = params["shot"] as? [String: Any] ?? [:]
        return try LensProfileValues(
            enabled: enable, profile: reference, resolved: resolution,
            scales: try LensComponentScales(distortion: Int(number(scales["distortion"] ?? 100)), tca: Int(number(scales["tca"] ?? 100)),
                                            vignetting: Int(number(scales["vignetting"] ?? 100))),
            selection: try LensSelection(mode: try token(selection["mode"] ?? "auto", LensSelectionMode.self), ruleID: selection["ruleID"] as? String),
            shot: try LensShotParameters(
                focalMM: shot["focalMM"] as? Double, focalSource: try token(shot["focalSource"] ?? "none", LensValueSource.self),
                fNumber: shot["fNumber"] as? Double, apertureSource: try token(shot["apertureSource"] ?? "none", LensValueSource.self),
                distanceM: shot["distanceM"] as? Double
            )
        )
    }

    static func manual(_ any: Any?) throws -> LensManualValues {
        guard let params = any as? [String: Any] else { return .identity }
        let vignetting = params["vignetting"] as? [String: Any] ?? [:]
        return try LensManualValues(distortion: Int(number(params["distortion"] ?? 0)), vignettingAmount: Int(number(vignetting["amount"] ?? 0)),
                                    vignettingMidpoint: Int(number(vignetting["midpoint"] ?? 50)))
    }

    static func crop(_ any: Any?) throws -> CropValues {
        guard let given = any as? [String: Any] else { return .identity }
        // The oracle completes a fixture's crop with s16_oracle.default_crop() (batch B1-H: S16's params decoder
        // requires every key, the lens fixtures state only the ones they change).
        let defaults: [String: Any] = ["angle": 0, "aspect": "original", "bottom": 1, "constrain": false, "flipH": false, "left": 0,
                                       "quarterTurns": 0, "right": 1, "top": 0]
        let params = defaults.merging(given) { _, stated in stated }
        let data = try JSONSerialization.data(withJSONObject: params)
        return try JSONDecoder().decode(S16CropParams.self, from: data).values
    }

    static func number(_ any: Any?) throws -> Double {
        if let value = any as? Double { return value }
        if let value = any as? Int { return Double(value) }
        if let value = any as? NSNumber { return value.doubleValue }
        throw Failure(description: "not a number: \(String(describing: any))")
    }

    static func numbers(_ any: Any?) throws -> [Double] {
        guard let list = any as? [Any] else { throw Failure(description: "not a list") }
        return try list.map(number)
    }

    static func string(_ any: Any?) throws -> String {
        guard let text = any as? String else { throw Failure(description: "not a string") }
        return text
    }

    static func token<T: RawRepresentable>(_ any: Any?, _ type: T.Type) throws -> T where T.RawValue == String {
        guard let text = any as? String, let value = T(rawValue: text) else { throw Failure(description: "token \(String(describing: any))") }
        return value
    }
}

/// Tests/Fixtures/lens/lens-fixtures.json (written by make_lens_fixtures.py from the independent
/// oracle `Tests/IndependentVerifier/s17_oracle.py`, which is written from the Lensfun
/// documentation and Adobe's camera-model report, not from the Swift).
struct S17bLensFixtures {
    struct Point {
        let p: GeometryPoint
        let red: GeometryPoint
        let green: GeometryPoint
        let blue: GeometryPoint
        let gainAtGreen: Double
        let alpha: Double
    }

    struct Case {
        let id: String
        let width: Int
        let height: Int
        let lens: LensCorrectionValues
        let crop: CropValues
        let outputWidth: Int
        let outputHeight: Int
        let opaque: Bool
        let points: [Point]
    }

    struct RoundTrip {
        let caseID: String
        let source: GeometryPoint
        let output: GeometryPoint
    }

    struct GainMap {
        let caseID: String
        let grid: [(p: GeometryPoint, total: Double)]
    }

    struct Raster {
        let id: String
        let width: Int
        let height: Int
        let lens: LensCorrectionValues
        let crop: CropValues
        let outputWidth: Int
        let outputHeight: Int
        let pixels: [[Double]]
    }

    let cases: [Case]
    let roundTrips: [RoundTrip]
    let gainMaps: [GainMap]
    let rasters: [Raster]

    static func url(_ name: String, filePath: String = #filePath) -> URL {
        URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/\(name)")
    }

    static func point(_ any: Any?) throws -> GeometryPoint {
        let list = try S17bLensParams.numbers(any)
        return GeometryPoint(x: list[0], y: list[1])
    }

    static func load() throws -> S17bLensFixtures {
        let data = try Data(contentsOf: url("lens/lens-fixtures.json"))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw S17bLensParams.Failure(description: "root") }
        func lens(_ object: [String: Any]) throws -> LensCorrectionValues {
            LensCorrectionValues(profile: try S17bLensParams.profile(object["profile"]), manual: try S17bLensParams.manual(object["manual"]))
        }
        let cases = try ((root["cases"] as? [[String: Any]]) ?? []).map { object -> Case in
            let size = try S17bLensParams.numbers(object["outputSize"])
            let points = try ((object["points"] as? [[String: Any]]) ?? []).map { p in
                Point(p: try point(p["p"]), red: try point(p["red"]), green: try point(p["green"]), blue: try point(p["blue"]),
                      gainAtGreen: try S17bLensParams.number(p["gainAtGreen"]), alpha: try S17bLensParams.number(p["alpha"]))
            }
            return Case(
                id: try S17bLensParams.string(object["id"]), width: Int(try S17bLensParams.number(object["width"])),
                height: Int(try S17bLensParams.number(object["height"])), lens: try lens(object), crop: try S17bLensParams.crop(object["crop"]),
                outputWidth: Int(size[0]), outputHeight: Int(size[1]), opaque: object["opaque"] as? Bool ?? false, points: points
            )
        }
        let trips = try ((root["roundTrip"] as? [[String: Any]]) ?? []).map { object in
            RoundTrip(caseID: try S17bLensParams.string(object["case"]), source: try point(object["source"]), output: try point(object["output"]))
        }
        let gains = try ((root["gainMaps"] as? [[String: Any]]) ?? []).map { object in
            GainMap(caseID: try S17bLensParams.string(object["case"]), grid: try ((object["grid"] as? [[String: Any]]) ?? []).map { g in
                (p: try point(g["p"]), total: try S17bLensParams.number(g["total"]))
            })
        }
        let rasters = try ((root["raster"] as? [[String: Any]]) ?? []).map { object -> Raster in
            let size = try S17bLensParams.numbers(object["outputSize"])
            return Raster(
                id: try S17bLensParams.string(object["id"]), width: Int(try S17bLensParams.number(object["width"])),
                height: Int(try S17bLensParams.number(object["height"])), lens: try lens(object), crop: try S17bLensParams.crop(object["crop"]),
                outputWidth: Int(size[0]), outputHeight: Int(size[1]),
                pixels: try ((object["pixels"] as? [Any]) ?? []).map { try S17bLensParams.numbers($0) }
            )
        }
        return S17bLensFixtures(cases: cases, roundTrips: trips, gainMaps: gains, rasters: rasters)
    }
}
