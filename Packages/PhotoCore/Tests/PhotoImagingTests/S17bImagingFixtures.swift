import Foundation
import PhotoDomain

// S17b: a copy of PhotoDomainTests' fixture converter (test targets do not share files): the
// independent oracle's `lensProfile` / `lensManual` params → Domain values.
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
        guard any is [String: Any] else { return .identity }
        throw Failure(description: "the imaging fixtures use uncropped cases only")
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

