import Foundation
import PhotoContracts
import PhotoDomain
@testable import PhotoImaging
import PhotoParsers
import Testing

/// S17b: correction application on the imaging side — the CPU reference of the geometry node with
/// hook 5 against the independent oracle's rasters, the float32 statements of the kernel and of the
/// vignetting kernel against the Float64 maps (G-5 precision argument), the graph's nodes, the
/// double-correction guard, LCP resolution against the oracle and the recipe-driven status matrix.
@Suite("S17b lens corrections: reference, kernels, graph, guard, LCP and status")
struct S17bLensImagingTests {
    static func fixtureRoot() -> URL { repositoryRoot.appending(path: "Tests/Fixtures/lens", directoryHint: .isDirectory) }

    static func json(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: fixtureRoot().appending(path: name))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func lens(_ object: [String: Any]) throws -> LensCorrectionValues {
        LensCorrectionValues(profile: try S17bLensParams.profile(object["profile"]), manual: try S17bLensParams.manual(object["manual"]))
    }

    // MARK: CPU reference

    @Test("The node on the oracle's rasters (vignetting gain at source pixel centres, then per-channel Catmull-Rom): within 2e-9")
    func rasters() throws {
        let root = try Self.json("lens-fixtures.json")
        let rasters = try #require(root["raster"] as? [[String: Any]])
        #expect(rasters.count >= 2)
        for raster in rasters {
            let width = Int(try S17bLensParams.number(raster["width"])), height = Int(try S17bLensParams.number(raster["height"]))
            let lens = try Self.lens(raster)
            let map = lens.opticalMap(sourceWidth: width, sourceHeight: height)
            var source = GeometryRaster(width: width, height: height, channels: 3)
            for y in 0..<height {
                for x in 0..<width {
                    let gain = map?.vignetteGain(at: GeometryPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) ?? 1
                    for c in 0..<3 { source.samples[(y * width + x) * 3 + c] = Double((7 * x + 3 * y + 11 * c) % 17) / 16 * gain }
                }
            }
            let plan = GeometryPlan(crop: .identity, lens: lens, sourceWidth: width, sourceHeight: height)
            let output = GeometryReference.resample(source, plan: plan)
            let expected = try ((raster["pixels"] as? [Any]) ?? []).map { try S17bLensParams.numbers($0) }
            #expect(expected.count == output.color.width * output.color.height, "\(raster["id"] ?? "")")
            var worst = 0.0
            for (index, pixel) in expected.enumerated() {
                for c in 0..<3 { worst = max(worst, abs(output.color.samples[index * 3 + c] - pixel[c])) }
                worst = max(worst, abs(output.alpha[index] - pixel[3]))
            }
            #expect(worst <= 2e-9, "\(raster["id"] ?? ""): worst \(worst)")
        }
    }

    // MARK: Float32 kernel statements (C-2 precision argument)

    @Test("Hook 5 in float32 (relative to the anchor) stays within 2e-3 px of the Float64 map over an R7 frame, every channel")
    func kernelPrecision() throws {
        let root = try Self.json("lens-fixtures.json")
        let cases = try #require(root["cases"] as? [[String: Any]])
        for id in ["ptlens-40mm-r7", "tca-poly3", "acm-r7-k", "acm-r7-o6", "manual-distortion+100", "orientation-6-center"] {
            let object = try #require(cases.first { $0["id"] as? String == id })
            let width = Int(try S17bLensParams.number(object["width"])), height = Int(try S17bLensParams.number(object["height"]))
            let lens = try Self.lens(object)
            let plan = GeometryPlan(crop: .identity, lens: lens, sourceWidth: width, sourceHeight: height)
            let affine = plan.affine(surfaceWidth: width, surfaceHeight: height)
            for anchor in [GeometryPoint(x: Double(width / 2), y: Double(height / 2)), GeometryPoint(x: 256, y: 256)] {
                let uniforms = GeometryKernelUniforms(
                    affine: affine, anchor: anchor, outputHeight: height, surfaceWidth: width, surfaceHeight: height, imageOriginX: 0, imageOriginY: 0,
                    imageHeight: height, opaque: false
                ).withLens(plan: plan, surfaceWidth: width, surfaceHeight: height)
                var worst = 0.0
                for (qx, qy) in [(0.5, 0.5), (Double(width) - 0.5, 0.5), (anchor.x + 0.5, anchor.y + 0.5), (Double(width) / 3 + 0.5, Double(height) - 0.5),
                                 (anchor.x + 200.5, anchor.y - 150.5)] {
                    let sample = uniforms.kernelSample(outputX: Float(qx), outputY: Float(qy))
                    let u = (x: Float(sample.tapX - uniforms.anchor[2]) + sample.fx, y: Float(sample.tapY - uniforms.anchor[3]) + sample.fy)
                    let offsets = uniforms.lensOffsets(u: u)
                    let green = plan.sourcePoint(output: GeometryPoint(x: qx, y: qy))
                    let channels = plan.hooks.channelPoints(green: green)
                    func position(_ o: (x: Float, y: Float)) -> GeometryPoint {
                        GeometryPoint(x: Double(uniforms.anchor[2]) + Double(o.x) + 0.5, y: Double(uniforms.anchor[3]) + Double(o.y) + 0.5)
                    }
                    for (mine, truth) in [(position(offsets.green), channels.green), (position(offsets.red), channels.red), (position(offsets.blue), channels.blue)] {
                        worst = max(worst, max(abs(mine.x - truth.x), abs(mine.y - truth.y)))
                    }
                }
                #expect(worst <= 2e-3, "\(id) anchor \(anchor): worst \(worst) px")
            }
        }
    }

    @Test("Without a lens map the uniforms are mode 0 (S16/S16b statements unchanged) and extra keeps S16's edge scales")
    func identityUniforms() throws {
        let plan = GeometryPlan(crop: .identity, sourceWidth: 600, sourceHeight: 400)
        let uniforms = GeometryKernelUniforms(
            affine: plan.affine, anchor: GeometryPoint(x: 300, y: 200), outputHeight: 400, surfaceWidth: 600, surfaceHeight: 400, imageOriginX: 0,
            imageOriginY: 0, imageHeight: 400, opaque: true
        ).withLens(plan: plan, surfaceWidth: 600, surfaceHeight: 400)
        #expect(uniforms.lens.allSatisfy { $0 == 0 } && uniforms.effectiveExtra == uniforms.extra && uniforms.lensVectors.count == 10)
        // Lens-df: the nine low-part vectors are zero too.
        #expect(uniforms.lensLow.allSatisfy { $0 == 0 } && uniforms.lensLowVectors.count == 9)
        let offsets = uniforms.lensOffsets(u: (x: 1.25, y: -3.5))
        #expect(offsets.green.x == 1.25 && offsets.red.y == -3.5)
    }

    @Test("The vignetting kernel's float32 gain stays within 1e-5 relative of the Float64 model, on a fit surface and a 100 % region")
    func vignettePrecision() throws {
        let root = try Self.json("lens-fixtures.json")
        let cases = try #require(root["cases"] as? [[String: Any]])
        for id in ["pa-vignetting", "pa-clamp-center", "acm-r7-k", "manual-vignetting+100-m0", "manual-vignetting-100-m100", "orientation-8-center"] {
            let object = try #require(cases.first { $0["id"] as? String == id })
            let width = Int(try S17bLensParams.number(object["width"])), height = Int(try S17bLensParams.number(object["height"]))
            guard let map = try Self.lens(object).opticalMap(sourceWidth: width, sourceHeight: height), !map.vignette.isIdentity else { continue }
            // A fit surface (the whole source at about a third of its size) and a full-resolution region.
            let fitW = max(1, width / 3), fitH = max(1, height / 3)
            let surfaces = [
                GeometrySurface.whole(imageWidth: fitW, imageHeight: fitH, sourceWidth: width, sourceHeight: height),
                GeometrySurface(sourceWidth: width, sourceHeight: height, surfaceWidth: width, surfaceHeight: height, originX: width / 4, originY: height / 5,
                                imageWidth: max(1, width / 2), imageHeight: max(1, height / 2)),
            ]
            for surface in surfaces {
                let uniforms = LensVignetteUniforms(model: map.vignette, surface: surface, extentMinX: 0, extentMinY: 0)
                for (ix, iy) in [(0, 0), (surface.imageWidth - 1, 0), (surface.imageWidth / 2, surface.imageHeight / 2), (0, surface.imageHeight - 1)] {
                    // Core Image: origin bottom-left, pixel centres at +0.5.
                    let gain = uniforms.kernelGain(destinationX: Float(ix) + 0.5, destinationY: Float(surface.imageHeight - 1 - iy) + 0.5)
                    let sx = Double(surface.surfaceWidth) / Double(width), sy = Double(surface.surfaceHeight) / Double(height)
                    let truth = map.vignetteGain(at: GeometryPoint(x: (Double(ix + surface.originX) + 0.5) / sx, y: (Double(iy + surface.originY) + 0.5) / sy))
                    #expect(abs(Double(gain) - truth) <= 1e-5 * truth, "\(id) at (\(ix), \(iy)): \(gain) vs \(truth)")
                }
            }
        }
    }

    // MARK: Graph

    @Test("Graph v3: the lens operations compile to the lensVignette node (route B) and to hook 5 of the one geometry node")
    func graphNodes() throws {
        let root = try Self.json("lens-fixtures.json")
        let cases = try #require(root["cases"] as? [[String: Any]])
        let object = try #require(cases.first { $0["id"] as? String == "raster-tca" } ?? (root["raster"] as? [[String: Any]])?.first)
        let lens = try Self.lens(object)
        let values = DevelopValues(lensProfile: lens.profile, lensManual: lens.manual)
        #expect(LensVignettingRoute.selected == .gainOnMaterializedSurface, "provisional until E-VIG")
        let compiled = DevelopGraph.compile(values)
        #expect(compiled.first { $0.slot == .lensVignette }?.node == .lensVignette(values.lens))
        #expect(compiled.first { $0.slot == .geometry }?.node == .geometry(.identity, perspective: .identity, lens: values.lens))
        #expect(DevelopGraph.nodes(DevelopValues()) == [], "no operation: no node")
        // Manual vignetting alone: a vignetting node and no geometry node; a midpoint alone: nothing.
        let manual = DevelopValues(lensManual: try LensManualValues(vignettingAmount: 30))
        #expect(DevelopGraph.nodes(manual) == [.lensVignette(manual.lens)])
        #expect(DevelopGraph.nodes(DevelopValues(lensManual: try LensManualValues(vignettingMidpoint: 20))) == [])
        // A disabled profile renders nothing.
        #expect(DevelopGraph.nodes(DevelopValues(lensProfile: lens.profile.with(enabled: false))) == [])
    }

    // MARK: Never a double correction (C-6)

    static func inspection(supported: Bool, enabled: Bool, rendered: Bool = false) -> RawInspection {
        RawInspection(
            providerID: rendered ? RenderedProviderIdentity.providerID : "coreimage.cirawfilter", supportedDecoderVersions: ["8"],
            defaultDecoderVersion: "8", nativeWidth: 6960, nativeHeight: 4640, providerOrientation: 1, cameraModelListed: true, controls: [],
            lensCorrection: LensCorrectionState(supported: supported, enabled: enabled), decodability: .decodable
        )
    }

    @Test("C-6: the render compiler refuses a profile component the decoder applied or may have applied; manual sliders stay allowed")
    func doubleCorrectionGuard() throws {
        let root = try Self.json("lens-fixtures.json")
        let cases = try #require(root["cases"] as? [[String: Any]])
        let profile = try S17bLensParams.profile(try #require(cases.first { $0["id"] as? String == "ptlens-40mm-r7" })["profile"])
        let withProfile = DevelopValues(lensProfile: profile)
        let manualOnly = DevelopValues(lensManual: try LensManualValues(distortion: 20, vignettingAmount: 10))
        func refused(_ values: DevelopValues, _ inspection: RawInspection) -> Bool {
            do throws(PhotoError) {
                try LensCorrectionGuard.check(values, inspection: inspection)
                return false
            } catch {
                return error.code == .unsupportedOperation
            }
        }
        #expect(!refused(withProfile, Self.inspection(supported: false, enabled: false)), "the kit: the R7 decoder corrects nothing")
        #expect(!refused(withProfile, Self.inspection(supported: true, enabled: false)), "supported but off")
        #expect(refused(withProfile, Self.inspection(supported: true, enabled: true)), "Tier B: the decoder corrects")
        #expect(refused(withProfile, Self.inspection(supported: false, enabled: false, rendered: true)), "a rendered file: unknown")
        #expect(!refused(manualOnly, Self.inspection(supported: true, enabled: true)) && !refused(manualOnly, Self.inspection(supported: false, enabled: false, rendered: true)))
        #expect(!refused(DevelopValues(lensProfile: profile.with(enabled: false)), Self.inspection(supported: true, enabled: true)), "disabled: nothing applied")
    }

    @Test("Status matrix (section 7): the decoder decides first; the photo's own edit decides what TruongRoom applies")
    func statusMatrix() throws {
        let loaded = try S17Lens.synthetic()
        let identity = LensShotIdentity(cameraMake: "Testmaker", cameraModel: "Testmaker Q1", lensModel: "Testlens 20-60mm F2.8 Q", focalLength: 35,
                                        fNumber: 4, imageWidth: 6000, imageHeight: 4000)
        let match = LensMatcher.match(shot: identity, loaded: loaded)
        let selected = try #require(match.outcome.selected)
        // (No #require inside #require: the macro cannot expand recursively.)
        let lens = try #require(match.lenses[selected.id])
        let camera = try #require(match.camera)
        let assignment = try #require(LensProfileResolver.lensfunAssignment(
            lens: lens, mountRelation: .native, sourceVersion: loaded.source.version,
            imageCrop: camera.cropFactor, orientation: .up, shot: .exif(identity), selection: .auto
        ))
        let edited = LensProfileValues.identity.with(assignment, enable: true)
        func report(_ recipe: LensProfileValues, decoder: LensCorrectionState? = LensCorrectionState(supported: false, enabled: false),
                    kind: LensSourceProviderKind = .raw) -> LensCorrectionReport {
            LensCorrectionStatusBuilder.report(
                request: LensStatusRequest(shot: identity, decoder: decoder, providerKind: kind, recipeLens: recipe), loaded: loaded,
                databaseStatus: loaded.status
            )
        }
        let applied = report(edited)
        #expect(applied.components.allSatisfy { $0.state == .appliedByTruongRoom || $0.state == .notApplied(.componentNotInProfile) })
        #expect(applied.status(.distortion)?.state == .appliedByTruongRoom && applied.status(.distortion)?.labels.first == .unqualified)
        #expect(report(edited.with(enabled: false)).status(.distortion)?.state == .notApplied(.disabledInRecipe))
        #expect(report(edited.with(.distortion, 0)).status(.distortion)?.state == .notApplied(.amountZero))
        #expect(report(.identity).status(.distortion)?.state == .notApplied(.notInRecipe), "a photo from before lens support keeps its look")
        // ADR-101.4: built-in correction covers distortion and lateral CA; the profile's vignetting stays the photo's.
        let builtIn = report(edited, decoder: LensCorrectionState(supported: true, enabled: true))
        #expect(builtIn.status(.distortion)?.state == .appliedByDecoder && builtIn.status(.chromaticAberration)?.state == .appliedByDecoder)
        #expect(builtIn.status(.vignetting)?.state == .appliedByTruongRoom)
        #expect(report(edited, kind: .rendered).components.allSatisfy { $0.state == .unknown })
        #expect(report(edited, decoder: nil).components.allSatisfy { $0.state == .notApplied(.awaitingInspection) })
        // The database is gone: the photo still renders its own pinned terms.
        let offline = LensCorrectionStatusBuilder.report(
            // (providerKind .raw: since batch B1-C a request that does not state a camera RAW reads "unknown".)
            request: LensStatusRequest(shot: identity, decoder: LensCorrectionState(supported: false, enabled: false), providerKind: .raw,
                                       recipeLens: edited), loaded: nil,
            databaseStatus: .unavailable(.integrityFailure, reason: "test")
        )
        #expect(offline.status(.distortion)?.state == .appliedByTruongRoom && offline.resolved != nil)
        // C-7: no component reports "qualified" without a Q02 row for it (the synthetic manifest has one, for vignetting).
        #expect(applied.components.filter { $0.labels.contains(.qualified) }.allSatisfy { $0.component == .vignetting })
    }

    // MARK: LCP resolution (L-3 evaluator half)

    @Test("LCP sub-profile selection and interpolation equal the oracle's lcp-expected.json (resolved within 1e-12; rejections rejected)")
    func lcpResolution() throws {
        let expected = try Self.json("lcp-expected.json")
        let cases = try #require(expected["cases"] as? [[String: Any]])
        #expect(cases.count >= 10)
        for item in cases {
            let file = try S17bLensParams.string(item["file"])
            let bytes = try Data(contentsOf: Self.fixtureRoot().appending(path: "lcp/\(file)"))
            let target = try #require(item["expected"] as? [String: Any])
            if target["error"] != nil {
                #expect(throws: ParseFailure.self, "\(file) must be rejected") { _ = try LCPReader.parse(bytes) }
                continue
            }
            let profile = try LCPReader.parse(bytes)
            let orientation = try #require(ExifOrientation(rawValue: Int(try S17bLensParams.number(item["orientation"]))))
            let imageCrop = try S17bLensParams.number(item["imageCrop"])
            let resolution = try LCPEvaluator.resolve(
                profile, focal: try S17bLensParams.number(item["focal"]), fNumber: try S17bLensParams.number(item["fNumber"]), imageCrop: imageCrop,
                orientation: orientation
            )
            let calibration = LCPEvaluator.calibration(profile, imageCrop: imageCrop)
            let reference = try #require(target["profile"] as? [String: Any])
            #expect(abs(calibration.calibCrop - (try S17bLensParams.number(reference["calibCrop"]))) <= 1e-12, "\(file) calibCrop")
            #expect(abs(calibration.calibAspect - (try S17bLensParams.number(reference["calibAspect"]))) <= 1e-12, "\(file) calibAspect")
            let wanted = try S17bLensParams.profile([
                "enable": true, "profile": reference, "resolved": target["resolved"] as Any, "scales": ["distortion": 100, "tca": 100, "vignetting": 100],
                "selection": ["mode": "manual", "ruleID": NSNull()], "shot": ["apertureSource": "none", "focalSource": "none"],
            ]).resolved
            let truth = try #require(wanted)
            #expect(resolution.flags == truth.flags, "\(file) at \(item["focal"] ?? "") f/\(item["fNumber"] ?? ""): flags")
            #expect(Self.close(resolution, truth), "\(file) at \(item["focal"] ?? "") f/\(item["fNumber"] ?? ""): terms")
        }
    }

    static func close(_ a: LensProfileResolution, _ b: LensProfileResolution) -> Bool {
        func near(_ x: [Double], _ y: [Double]) -> Bool { x.count == y.count && zip(x, y).allSatisfy { abs($0 - $1) <= 1e-12 * max(1, abs($1)) } }
        func acm(_ m: LensACMModel) -> [Double] { [m.focalX, m.focalY, m.centerX, m.centerY] + m.terms }
        func distortion(_ d: LensDistortionTerms?) -> [Double] {
            if case .acm(let m)? = d { return acm(m) }
            return d == nil ? [] : [.nan]
        }
        func tca(_ t: LensTCATerms?) -> [Double] {
            if case .acm(let r, let bl)? = t { return acm(r.model) + [r.scale] + acm(bl.model) + [bl.scale] }
            return t == nil ? [] : [.nan]
        }
        func vignetting(_ v: LensVignettingTerms?) -> [Double] {
            if case .acm(let m)? = v { return acm(m) }
            return v == nil ? [] : [.nan]
        }
        return near(distortion(a.distortion), distortion(b.distortion)) && near(tca(a.tca), tca(b.tca)) && near(vignetting(a.vignetting), vignetting(b.vignetting))
            && a.orientation == b.orientation && abs(a.realFocal - b.realFocal) <= 1e-12 && abs(a.imageCrop - b.imageCrop) <= 1e-12
    }

    // MARK: Pinned database (C-1 through the recipe path)

    @Test("C-1 through the recipe: the 17-40 at 40 mm on an R7 frame maps output index (0, 0) to source index (−200.366, −133.568) before the frame fill",
          .enabled(if: S17Lens.pinnedFolder != nil, "needs the pinned database (NOT RUN otherwise)"))
    func pinnedCornerVector() throws {
        let loaded = try #require(S17Lens.pinned)
        let identity = LensShotIdentity(cameraMake: "Canon", cameraModel: "Canon EOS R7", lensModel: "17-40mm F1.8 DC | Art 025", focalLength: 40,
                                        fNumber: 5.6, imageWidth: 6960, imageHeight: 4640)
        let match = LensMatcher.match(shot: identity, loaded: loaded)
        let selected = try #require(match.outcome.selected, "the 17-40 is an exact native match")
        // (No #require inside #require: the macro cannot expand recursively.)
        let matched = try #require(match.lenses[selected.id])
        let camera = try #require(match.camera)
        let assignment = try #require(LensProfileResolver.lensfunAssignment(
            lens: matched, mountRelation: selected.mountRelation, sourceVersion: loaded.source.version,
            imageCrop: camera.cropFactor, orientation: .up, shot: .exif(identity), selection: .auto
        ))
        let lens = LensCorrectionValues(profile: LensProfileValues.identity.with(assignment, enable: true))
        // The C-1 vector is the model formula: the map without the frame fill.
        let source = LensOpticalMap(lens, sourceWidth: 6960, sourceHeight: 4640, fillsFrame: false).distorted(GeometryPoint(x: 0.5, y: 0.5))
        #expect(abs(source.x - 0.5 - -200.366) <= 1e-3 && abs(source.y - 0.5 - -133.568) <= 1e-3, "\(source)")
        // B2-A lease 9: the pincushion correction no longer leaves white corners: the profile part is zoomed to fill the
        // frame (the oracle's selftest: z = 1.052634…), so the plan is opaque.
        let plan = GeometryPlan(crop: .identity, lens: lens, sourceWidth: 6960, sourceHeight: 4640)
        #expect(plan.isOpaque, "the profile's frame fill covers the frame")
        let fill = try #require(plan.hooks.lens?.profileFillScale)
        #expect(abs(fill - 1.052634305581246) <= 1e-9, "\(fill)")
    }
}
