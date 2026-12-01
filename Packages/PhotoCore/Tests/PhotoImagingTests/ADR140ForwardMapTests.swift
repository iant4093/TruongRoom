import CoreImage
import Foundation
import PhotoDomain
import PhotoParsers
import Testing
@_spi(Testing) @testable import PhotoImaging

/// ADR-140 packet P3c: the scene stage's forward map S → O (plan §3.1, §7.3) against the geometry node's own inverse map,
/// and A-U8, the weight error from ignoring lens distortion.
@Suite("ADR-140 scene-stage forward map and the distortion bound")
struct ADR140ForwardMapTests {
    static let width = 6960, height = 4640

    /// The frame set of plan §7.3: 1:1, 16:9, 2:3 portrait off-centre, +1.5°, a turn and flip, a perspective.
    static func cases() throws -> [(name: String, crop: CropValues, perspective: PerspectiveValues)] {
        [
            ("identity", .identity, .identity),
            ("1:1", try CropValues(left: 166_667, right: 833_333), .identity),
            ("16:9", try CropValues(top: 125_000, bottom: 875_000), .identity),
            ("2:3 portrait off-centre", try CropValues(left: 100_000, right: 544_444), .identity),
            ("+1.5°", try CropValues(left: 50_000, top: 50_000, right: 950_000, bottom: 950_000, angleHundredths: 150), .identity),
            ("turn and flip", try CropValues(left: 20_000, right: 980_000, dihedral: try DihedralTransform(quarterTurns: 1, flipH: true)), .identity),
            ("perspective", try CropValues(left: 60_000, top: 60_000, right: 940_000, bottom: 940_000),
             try PerspectiveValues(vertical: -24, horizontal: 10, rotateTenths: 15)),
        ]
    }

    /// The surfaces a stage image can have: the fit surface (whole source at a scale) and a full-resolution region.
    static func frames() -> [(name: String, frame: EffectsFrame, extent: CGRect)] {
        let fitWidth = 2048, fitHeight = 1365
        return [
            ("fit", EffectsFrame.whole(imageWidth: fitWidth, imageHeight: fitHeight, sourceWidth: width, sourceHeight: height),
             CGRect(x: 0, y: 0, width: fitWidth, height: fitHeight)),
            ("full region", EffectsFrame(sourceWidth: width, sourceHeight: height, outputWidth: width, outputHeight: height, originX: 1000, originY: 700),
             CGRect(x: 0, y: 0, width: 512, height: 512)),
            ("full, offset extent", EffectsFrame.whole(imageWidth: width, imageHeight: height), CGRect(x: 40, y: -20, width: width, height: height)),
        ]
    }

    /// The Core Image destination coordinate of full-resolution source point `p` in a stage image.
    static func destination(_ p: GeometryPoint, frame: EffectsFrame, extent: CGRect) -> (x: Double, y: Double) {
        let sx = p.x * Double(frame.outputWidth) / Double(frame.sourceWidth) - Double(frame.originX)
        let sy = p.y * Double(frame.outputHeight) / Double(frame.sourceHeight) - Double(frame.originY)
        return (Double(extent.minX) + sx, Double(extent.maxY) - sy)
    }

    @Test("The forward map inverts the geometry node's map of steps 1–4: ≤ 1e-3 output pixels on every frame and surface")
    func roundTrip() throws {
        var worst = 0.0
        for c in try Self.cases() {
            let plan = GeometryPlan(crop: c.crop, perspective: c.perspective, lens: .identity, sourceWidth: Self.width, sourceHeight: Self.height)
            let W = Double(plan.outputWidth), H = Double(plan.outputHeight)
            for f in Self.frames() {
                let map = try #require(SceneForwardMap(crop: c.crop, perspective: c.perspective, frame: f.frame, extent: f.extent), "\(c.name)")
                #expect(map.outputWidth == plan.outputWidth && map.outputHeight == plan.outputHeight)
                for gx in 0...8 {
                    for gy in 0...6 {
                        let q = GeometryPoint(x: (Double(gx) + 0.5) / 9 * W, y: (Double(gy) + 0.5) / 7 * H)
                        let p = plan.sourcePoint(output: q)
                        let d = Self.destination(p, frame: f.frame, extent: f.extent)
                        let uv = map.normalized(x: d.x, y: d.y)
                        let error = max(abs((uv.u + 1) / 2 * W - q.x), abs((uv.v + 1) / 2 * H - q.y))
                        worst = max(worst, error)
                        #expect(error <= 1e-3, "\(c.name) \(f.name) (\(gx), \(gy)): \(error) px")
                    }
                }
            }
        }
        #expect(worst <= 1e-3, "worst \(worst) px")
    }

    @Test("Without a crop the map is the post-crop vignette's own coordinates (EffectsFrame.vignettePoint) at every pixel centre")
    func identityMatchesEffectsFrame() throws {
        let frame = EffectsFrame.whole(imageWidth: 300, imageHeight: 200, sourceWidth: 3000, sourceHeight: 2000)
        let extent = CGRect(x: 0, y: 0, width: 300, height: 200)
        let map = try #require(SceneForwardMap(crop: .identity, perspective: .identity, frame: frame, extent: extent))
        for (i, j) in [(0, 0), (299, 199), (150, 100), (17, 180)] {
            let expected = frame.vignettePoint(i: i, j: j)
            let uv = map.normalized(x: Double(i) + 0.5, y: 200 - Double(j) - 0.5)
            #expect(abs(uv.u - expected.u) <= 1e-12 && abs(uv.v - expected.v) <= 1e-12, "(\(i), \(j))")
        }
    }

    /// The A-U8 measurement for one lens on a `width × height` source at the used Midpoint/Feather pairs: the forward map with
    /// the displacement grid against the exact map (residual in output pixels, weight error), and the weight error when the
    /// distortion is ignored (the PLAN §5.2 simplification, for the record).
    static func distortionErrors(lens: LensCorrectionValues, width: Int, height: Int) throws -> (residualPx: Double, weight: Double, ignored: Double)? {
        let plan = GeometryPlan(crop: .identity, perspective: .identity, lens: lens, sourceWidth: width, sourceHeight: height)
        guard plan.hooks.hasLens else { return nil }
        let frame = EffectsFrame.whole(imageWidth: width, imageHeight: height)
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let map = try #require(SceneForwardMap(crop: .identity, perspective: .identity, lens: lens, frame: frame, extent: extent))
        let plain = try #require(SceneForwardMap(crop: .identity, perspective: .identity, frame: frame, extent: extent))
        let W = Double(plan.outputWidth), H = Double(plan.outputHeight)
        var residual = 0.0, weight = 0.0, ignored = 0.0
        let ops = [(42.0, 70.0), (45.0, 78.0), (43.0, 74.0), (45.0, 72.0)].map { SceneVignetteOperator(amount: -9, midpoint: $0.0, feather: $0.1) }
        for gx in 0...40 {
            for gy in 0...26 {
                let q = GeometryPoint(x: (Double(gx) + 0.5) / 41 * W, y: (Double(gy) + 0.5) / 27 * H)
                let p = plan.sourcePoint(output: q)
                guard p.x >= 0, p.y >= 0, p.x <= Double(width), p.y <= Double(height) else { continue }
                let d = destination(p, frame: frame, extent: extent)
                let uv = map.normalized(x: d.x, y: d.y), raw = plain.normalized(x: d.x, y: d.y)
                residual = max(residual, abs((uv.u + 1) / 2 * W - q.x), abs((uv.v + 1) / 2 * H - q.y))
                for op in ops {
                    let exact = op.weight(u: 2 * q.x / W - 1, v: 2 * q.y / H - 1, width: W, height: H)
                    weight = max(weight, abs(op.weight(u: uv.u, v: uv.v, width: W, height: H) - exact))
                    ignored = max(ignored, abs(op.weight(u: raw.u, v: raw.v, width: W, height: H) - exact))
                }
            }
        }
        return (residual, weight, ignored)
    }

    @Test("A-U8: with the undistortion grid w is within 0.002 on every lens fixture, and the map within 0.05 px of the exact map (manual ±100 reported)")
    func distortionBound() throws {
        let root = try S17bLensImagingTests.json("lens-fixtures.json")
        let cases = try #require(root["cases"] as? [[String: Any]])
        var report: [[String: Any]] = []
        for object in cases {
            let id = object["id"] as? String ?? "?"
            guard object["crop"] is NSNull || object["crop"] == nil else { continue }
            let width = Int(try S17bLensParams.number(object["width"])), height = Int(try S17bLensParams.number(object["height"]))
            guard let e = try Self.distortionErrors(lens: try S17bLensImagingTests.lens(object), width: width, height: height) else { continue }
            // The manual ±100 fixtures are extreme synthetic distortions, outside any real lens (orchestrator ruling,
            // 2026-11-15): their Δw is held to A-U8's 0.002 and their residual is reported separately, not asserted.
            let extreme = id.hasPrefix("manual-distortion")
            report.append(["case": id, "residualPx": e.residualPx, "weightError": e.weight, "weightErrorIgnoringDistortion": e.ignored,
                           "residualAsserted": !extreme])
            #expect(e.weight <= 0.002, "\(id): Δw \(e.weight)")
            if !extreme { #expect(e.residualPx <= 0.05, "\(id): residual \(e.residualPx) px") }
        }
        #expect(report.count >= 10)
        Self.write(["cases": report, "gridLongEdgePoints": DisplacementGrid.longEdgePoints,
                    "note": "synthetic lens-fixture profiles (Tests/Fixtures/lens); used pairs M42/F70, M45/F78, M43/F74, M45/F72"],
                   to: "a-u8-distortion-bound.json")
    }

    /// The user's own LCPs (Git-ignored, read only): `Scripts/test-unit.sh --s17b-user-lcp` sets `TR_S17B_USER_LCP_DIR`.
    static let userLCPFolder = ProcessInfo.processInfo.environment["TR_S17B_USER_LCP_DIR"]

    @Test("LOCAL ONLY, report only: the A-U8 measurement on the user's own LCPs at every calibrated focal length (R7 frame, crop 1.6)",
          .enabled(if: ADR140ForwardMapTests.userLCPFolder != nil, "needs Scripts/test-unit.sh --s17b-user-lcp (NOT RUN otherwise)"))
    func userLCPDistortion() throws {
        let folder = URL(fileURLWithPath: try #require(Self.userLCPFolder))
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).filter { $0.lowercased().hasSuffix(".lcp") }.sorted()
        var rows: [[String: Any]] = []
        for (index, name) in names.enumerated() {
            guard let profile = try? LCPReader.parse(Data(contentsOf: folder.appending(path: name))) else { continue }
            for focal in profile.focalLengths {
                guard let resolution = try? LCPEvaluator.resolve(profile, focal: focal, fNumber: nil, imageCrop: 1.6, orientation: .up),
                      resolution.distortion != nil else { continue }
                let reference = try LensProfileReference(calibAspect: 1.5, calibCrop: 1.6, key: "userLCP|local-\(index)", mountRelation: .native,
                                                         name: "local profile \(index)", source: .userLCP, sourceVersion: "local")
                let lens = LensCorrectionValues(profile: try LensProfileValues(enabled: true, profile: reference, resolved: resolution))
                guard let e = try Self.distortionErrors(lens: lens, width: 6960, height: 4640) else { continue }
                // Numbers only, by file index: no profile name or value reaches the evidence.
                rows.append(["profile": index, "focalMM": focal, "residualPx": e.residualPx, "weightError": e.weight,
                             "weightErrorIgnoringDistortion": e.ignored])
            }
        }
        #expect(!rows.isEmpty, "no user LCP with a distortion model")
        Self.write(["rows": rows, "note": "LOCAL ONLY, report only (ADR-140 A-U8 option a, orchestrator 2026-11-15)"], to: "a-u8-user-lcp-local.json")
        print("ADR-140 LOCAL user LCP A-U8: rows=\(rows.count) worstResidualPx=\(rows.compactMap { $0["residualPx"] as? Double }.max() ?? 0) worstWeightError=\(rows.compactMap { $0["weightError"] as? Double }.max() ?? 0)")
    }

    static func write(_ object: [String: Any], to name: String) {
        guard let folder = ProcessInfo.processInfo.environment["TR_ADR140_EVIDENCE"] else { return }
        let url = URL(fileURLWithPath: folder).appending(path: name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: url)
    }
}
