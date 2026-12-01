import Foundation
import PhotoDomain
import Testing

/// S17b: the lens maps against the independent oracle (acceptance C-1/C-3/C-4/C-5 shapes on
/// synthetic terms; the database-derived C-1 vectors run in the oracle's selftest and in
/// PhotoImagingTests with the pinned database).
@Suite("S17b lens optics: maps, gains and the geometry plan against the independent oracle")
struct S17bLensOpticsTests {
    static let fixtures = Result { try S17bLensFixtures.load() }

    func fixtures() throws -> S17bLensFixtures { try Self.fixtures.get() }

    @Test("Every fixture point: green, red and blue source positions within 1e-6 px; the gain within 1e-9 relative")
    func points() throws {
        var worst = 0.0
        var checked = 0
        for item in try fixtures().cases {
            let plan = GeometryPlan(crop: item.crop, lens: item.lens, sourceWidth: item.width, sourceHeight: item.height)
            #expect(plan.outputWidth == item.outputWidth && plan.outputHeight == item.outputHeight, "\(item.id) output size")
            let map = item.lens.opticalMap(sourceWidth: item.width, sourceHeight: item.height)
            for point in item.points {
                let green = plan.sourcePoint(output: point.p)
                let channels = plan.hooks.channelPoints(green: green)
                for (mine, theirs) in [(channels.red, point.red), (channels.green, point.green), (channels.blue, point.blue)] {
                    let error = max(abs(mine.x - theirs.x), abs(mine.y - theirs.y))
                    worst = max(worst, error)
                    #expect(error <= 1e-6, "\(item.id) at \(point.p): \(mine) vs \(theirs)")
                }
                let gain = map?.vignetteGain(at: point.green) ?? 1
                #expect(abs(gain - point.gainAtGreen) <= 1e-9 * max(1, abs(point.gainAtGreen)), "\(item.id) gain at \(point.green)")
                checked += 1
            }
        }
        #expect(checked > 100, "the fixtures hold the points (\(checked)); worst \(worst) px")
    }

    @Test("Coverage and opacity follow the lens coverage rule (green position, affine edge scales)")
    func coverage() throws {
        for item in try fixtures().cases {
            let plan = GeometryPlan(crop: item.crop, lens: item.lens, sourceWidth: item.width, sourceHeight: item.height)
            #expect(plan.isOpaque == item.opaque, "\(item.id) opacity")
            for point in item.points where point.p.x == point.p.x.rounded(.down) + 0.5 && point.p.y == point.p.y.rounded(.down) + 0.5 {
                let alpha = plan.coverage(outputX: Int(point.p.x), outputY: Int(point.p.y))
                #expect(abs(alpha - point.alpha) <= 1e-9, "\(item.id) coverage at \(point.p): \(alpha) vs \(point.alpha)")
            }
        }
    }

    @Test("C-3: the forward map (Newton) returns every oracle round trip within 0.05 px, and inverts the inverse map")
    func roundTrips() throws {
        let fixtures = try fixtures()
        var worst = 0.0
        for trip in fixtures.roundTrips {
            let item = try #require(fixtures.cases.first { $0.id == trip.caseID })
            let plan = GeometryPlan(crop: item.crop, lens: item.lens, sourceWidth: item.width, sourceHeight: item.height)
            let output = try #require(plan.outputPoint(source: trip.source), "\(trip.caseID): the forward map converged")
            let error = max(abs(output.x - trip.output.x), abs(output.y - trip.output.y))
            worst = max(worst, error)
            #expect(error <= 0.05, "\(trip.caseID): \(output) vs \(trip.output)")
            let back = plan.sourcePoint(output: output)
            #expect(max(abs(back.x - trip.source.x), abs(back.y - trip.source.y)) <= 1e-5, "\(trip.caseID) round trip")
        }
        #expect(!fixtures.roundTrips.isEmpty, "worst \(worst)")
    }

    @Test("Gain maps: profile gain^amount times manual gain on the 9 x 7 grid within 1e-9 relative (C-5: r clamped at 1 for pa)")
    func gainMaps() throws {
        let fixtures = try fixtures()
        for map in fixtures.gainMaps {
            let item = try #require(fixtures.cases.first { $0.id == map.caseID })
            let optical = try #require(item.lens.opticalMap(sourceWidth: item.width, sourceHeight: item.height))
            for entry in map.grid {
                let gain = optical.vignetteGain(at: entry.p)
                #expect(abs(gain - entry.total) <= 1e-9 * max(1, abs(entry.total)), "\(map.caseID) at \(entry.p)")
            }
        }
    }

    @Test("C-4: scale 0 removes the component (no hook, gain 1); distortion displacement grows monotonically 0 → 50 → 100 → 200")
    func strengths() throws {
        let fixtures = try fixtures()
        let base = try #require(fixtures.cases.first { $0.id == "ptlens-40mm-r7" })
        let corner = GeometryPoint(x: 0.5, y: 0.5)
        var previous = -1.0
        for amount in [0, 50, 100, 200] {
            let profile = base.lens.profile.with(.distortion, amount).with(.vignetting, amount).with(.tca, amount)
            let lens = LensCorrectionValues(profile: profile, manual: .identity)
            let plan = GeometryPlan(crop: .identity, lens: lens, sourceWidth: base.width, sourceHeight: base.height)
            // The blend itself is the model's (no frame fill: the fill zoom depends on the amount).
            let source = amount == 0 ? plan.sourcePoint(output: corner)
                : LensOpticalMap(lens, sourceWidth: base.width, sourceHeight: base.height, fillsFrame: false).distorted(corner)
            let displacement = ((source.x - corner.x) * (source.x - corner.x) + (source.y - corner.y) * (source.y - corner.y)).squareRoot()
            if amount == 0 {
                #expect(!plan.hooks.hasLens && plan.isRenderIdentity && displacement == 0, "scale 0: no geometry node")
                #expect(lens.isGeometryIdentity && profile.renderedComponents.isEmpty)
            } else {
                #expect(displacement > previous, "monotone at \(amount)")
            }
            previous = displacement
        }
        // Disabled: nothing renders whatever the terms.
        let disabled = LensCorrectionValues(profile: base.lens.profile.with(enabled: false), manual: .identity)
        #expect(disabled.isGeometryIdentity && disabled.isVignettingIdentity && disabled.opticalMap(sourceWidth: 100, sourceHeight: 100) == nil)
    }

    @Test("C17-10: a portrait file (orientation 6, centre offset) is the landscape evaluation carried by the orientation")
    func orientation() throws {
        let fixtures = try fixtures()
        let landscape = try #require(fixtures.cases.first { $0.id == "orientation-1-center" })
        let portrait = try #require(fixtures.cases.first { $0.id == "orientation-6-center" })
        let w = landscape.width, h = landscape.height
        #expect(portrait.width == h && portrait.height == w)
        let landMap = try #require(landscape.lens.opticalMap(sourceWidth: w, sourceHeight: h))
        let portMap = try #require(portrait.lens.opticalMap(sourceWidth: h, sourceHeight: w))
        // Orientation 6: display (X, Y) = (Hs − y, x) for a sensor point (x, y).
        for (x, y) in [(10.5, 20.5), (Double(w) - 3.5, 7.5), (1000.5, Double(h) - 0.5), (Double(w) / 2, Double(h) / 2)] {
            let sensor = landMap.distorted(GeometryPoint(x: x, y: y))
            let shown = portMap.distorted(GeometryPoint(x: Double(h) - y, y: x))
            #expect(abs(shown.x - (Double(h) - sensor.y)) <= 1e-6 && abs(shown.y - sensor.x) <= 1e-6, "(\(x), \(y))")
        }
    }

    @Test("Manual distortion is innermost: x_G = Dist_profile(Dist_manual(p))")
    func manualFirst() throws {
        let fixtures = try fixtures()
        let base = try #require(fixtures.cases.first { $0.id == "ptlens-40mm-r7" })
        let manual = try LensManualValues(distortion: 60)
        let both = try #require(LensCorrectionValues(profile: base.lens.profile, manual: manual).opticalMap(sourceWidth: base.width, sourceHeight: base.height))
        let profileOnly = try #require(base.lens.opticalMap(sourceWidth: base.width, sourceHeight: base.height))
        let manualOnly = try #require(LensCorrectionValues(manual: manual).opticalMap(sourceWidth: base.width, sourceHeight: base.height))
        let p = GeometryPoint(x: 333.5, y: 4100.5)
        let expected = profileOnly.distorted(manualOnly.distorted(p))
        let actual = both.distorted(p)
        #expect(abs(actual.x - expected.x) <= 1e-9 && abs(actual.y - expected.y) <= 1e-9)
    }

    @Test("Constrain under a lens map: a pincushion correction's fill is cropped out; the rectangle is valid on 33 samples per edge")
    func constrain() throws {
        let fixtures = try fixtures()
        let base = try #require(fixtures.cases.first { $0.id == "ptlens-40mm-r7" })
        let crop = try CropValues(left: 0, top: 0, right: 1_000_000, bottom: 1_000_000, angleHundredths: 0, aspect: .original,
                                  dihedral: DihedralTransform(quarterTurns: 0, flipH: false), constrain: true)
        // The profile's own fill is zoomed away (frame fill); a manual pincushion correction on top keeps the white
        // fill that Constrain crops out (ADR-067).
        let lens = LensCorrectionValues(profile: base.lens.profile, manual: LensManualValues.identity.with(.distortion, -60))
        #expect(!GeometryPlan(crop: crop.with(constrain: false), lens: lens, sourceWidth: base.width, sourceHeight: base.height).isOpaque)
        let resolved = CropEditing.resolved(crop, sourceWidth: base.width, sourceHeight: base.height, lens: lens)
        let frame = CropFrame(resolved, sourceWidth: base.width, sourceHeight: base.height, lens: lens)
        #expect(resolved != crop, "the full frame shows fill under the manual pincushion correction")
        #expect(frame.isValid(resolved.rect))
        let plan = GeometryPlan(crop: resolved, lens: lens, sourceWidth: base.width, sourceHeight: base.height)
        #expect(plan.isOpaque, "a constrained crop shows no fill")
        // Without the flag the crop is kept and the corners fill white.
        let off = CropEditing.resolved(crop.with(constrain: false), sourceWidth: base.width, sourceHeight: base.height, lens: lens)
        #expect(off == crop.with(constrain: false))
    }

    /// Batch B2-A lease 9: lens-corrected photos (RF 100-400) showed a thin white margin at every edge — the profile's
    /// pincushion correction maps the frame's boundary outside the source, which the S16 fill rule painted white.
    @Test("Frame fill: a profile pincushion correction at the frame edge is zoomed to the smallest factor that covers every edge pixel")
    func frameFill() throws {
        let fixtures = try fixtures()
        for id in ["ptlens-40mm-r7", "orientation-6-center"] {
            let base = try #require(fixtures.cases.first { $0.id == id })
            let profileOnly = LensCorrectionValues(profile: base.lens.profile, manual: .identity)
            let w = Double(base.width), h = Double(base.height)
            // Every 4th pixel centre along each edge (denser than the plan's 257 samples) and the corners.
            var edge: [GeometryPoint] = [GeometryPoint(x: 0.5, y: 0.5), GeometryPoint(x: w - 0.5, y: 0.5), GeometryPoint(x: 0.5, y: h - 0.5),
                                         GeometryPoint(x: w - 0.5, y: h - 0.5)]
            for x in stride(from: 0.5, to: w, by: 4) { edge += [GeometryPoint(x: x, y: 0.5), GeometryPoint(x: x, y: h - 0.5)] }
            for y in stride(from: 0.5, to: h, by: 4) { edge += [GeometryPoint(x: 0.5, y: y), GeometryPoint(x: w - 0.5, y: y)] }
            func nearest(_ map: LensOpticalMap) -> Double {
                edge.map { q -> Double in
                    let g = map.distorted(q)
                    return min(min(g.x, w - g.x), min(g.y, h - g.y))
                }.min() ?? .infinity
            }
            // Without the fill the correction samples outside the source at the frame edge (the white margin).
            let bare = LensOpticalMap(profileOnly, sourceWidth: base.width, sourceHeight: base.height, fillsFrame: false)
            #expect(bare.profileFillScale == 1 && nearest(bare) < 0, "\(id): the unfilled correction leaves the frame uncovered")
            // With it every edge pixel centre is covered, the plan is opaque (no white anywhere, no compose), and the zoom is
            // the smallest: the closest edge point sits at the margin.
            let filled = LensOpticalMap(profileOnly, sourceWidth: base.width, sourceHeight: base.height)
            #expect(filled.profileFillScale > 1 && filled.profileFillScale < 1.1, "\(id): \(filled.profileFillScale)")
            let closest = nearest(filled)
            #expect(closest >= 0.5 + LensOpticalMap.fillMargin - 1e-6 && closest <= 0.5 + LensOpticalMap.fillMargin + 1e-3, "\(id): \(closest)")
            let plan = GeometryPlan(crop: .identity, lens: profileOnly, sourceWidth: base.width, sourceHeight: base.height)
            #expect(plan.isOpaque, "\(id): no fill pixel with the profile alone")
            // The fill is a zoom about the optical centre: the map is the unfilled one at (p − C)/z + C.
            let centre = try #require(filled.geometryNormalization?.center)
            let z = filled.profileFillScale
            for q in [GeometryPoint(x: 0.5, y: 0.5), GeometryPoint(x: w / 3, y: h - 0.5), GeometryPoint(x: w - 0.5, y: h / 2)] {
                let zoomed = GeometryPoint(x: centre.x + (q.x - centre.x) / z, y: centre.y + (q.y - centre.y) / z)
                let expected = bare.distorted(zoomed), actual = filled.distorted(q)
                // σ = 1 here: p + σ (Dist(zoomed) − p) is Dist(zoomed).
                #expect(abs(actual.x - expected.x) <= 1e-7 && abs(actual.y - expected.y) <= 1e-7, "\(id) \(q): \(actual) vs \(expected)")
            }
        }
        // A Lensfun correction that already covers the frame is never zoomed (barrel: the C-1 17-40 shape is the opposite case).
        for id in ["poly3-r7", "poly5-6000x4000"] {
            let base = try #require(fixtures.cases.first { $0.id == id })
            let map = LensOpticalMap(LensCorrectionValues(profile: base.lens.profile, manual: .identity), sourceWidth: base.width,
                                     sourceHeight: base.height)
            #expect(map.profileFillScale == 1, "\(id)")
        }
        // ADR-142 item 7 (A2): an LCP barrel correction that covers the frame is zoomed out to the smallest covering factor.
        do {
            let base = try #require(fixtures.cases.first { $0.id == "acm-r7-k" })
            let map = LensOpticalMap(LensCorrectionValues(profile: base.lens.profile, manual: .identity), sourceWidth: base.width,
                                     sourceHeight: base.height)
            #expect(map.profileFillScale < 1 && map.profileFillScale > LensOpticalMap.minimumFillScale, "\(map.profileFillScale)")
            #expect(GeometryPlan(crop: .identity, lens: LensCorrectionValues(profile: base.lens.profile, manual: .identity),
                                 sourceWidth: base.width, sourceHeight: base.height).isOpaque, "zoomed out, still no fill pixel")
        }
        // Manual distortion alone is not filled (it keeps the white fill and the Constrain rule).
        let manual = LensOpticalMap(LensCorrectionValues(manual: LensManualValues.identity.with(.distortion, -100)), sourceWidth: 6960,
                                    sourceHeight: 4640)
        #expect(manual.profileFillScale == 1)
        #expect(!GeometryPlan(crop: .identity, lens: LensCorrectionValues(manual: LensManualValues.identity.with(.distortion, -100)),
                              sourceWidth: 6960, sourceHeight: 4640).isOpaque)
    }

    /// ADR-142 item 7 (A2): synthetic LCP (ACM) radial models whose fill zoom is known in closed form. Centred, k1 only,
    /// calibration crop and aspect equal to the photo's (cross-sensor factor 1), focal × the longer side as the unit.
    /// Barrel (k1 < 0): the binding boundary point is the short-edge middle, (w/2, 0.5); pincushion (k1 > 0): the corner's
    /// short coordinate. The zoom z solves `(d/z)·(1 + k1·((ρ/z)·s)²) = d − margin` for that point (d its distance along the
    /// short axis, ρ its radius, s = 1/(focal·D)), here by Newton on the scalar equation.
    @Test("A2: an LCP distortion is fitted to the frame both ways: zoomed out (barrel) or in (pincushion) to the known covering zoom")
    func lcpFillBothWays() throws {
        let w = 6960, h = 4640
        let W = Double(w), H = Double(h), D = max(W, H), focal = 0.828382
        let margin = 0.5 + LensOpticalMap.fillMargin
        let reference = try LensProfileReference(
            calibAspect: 1.5, calibCrop: 1.5, key: "Synthetic|synthetic lcp fill", mountRelation: .native, name: "synthetic lcp fill",
            source: .userLCP, sourceVersion: "synthetic-fill-1"
        )
        func values(_ k1: Double) throws -> LensCorrectionValues {
            let model = try LensACMModel(focalX: focal, focalY: focal, centerX: 0.5, centerY: 0.5, terms: [k1, 0, 0, 0, 0], termCount: 5)
            let resolved = try LensProfileResolution(distortion: .acm(model), tca: nil, vignetting: nil, flags: [], imageCrop: 1.5,
                                                     orientation: .up, realFocal: 18)
            return LensCorrectionValues(profile: try LensProfileValues(enabled: true, profile: reference, resolved: resolved))
        }
        /// z with (d/z)(1 + k1 ((ρ/z) s)²) = d − m (ρ the point's radius, d its short-axis distance; both in px from the centre).
        func knownZoom(k1: Double, d: Double, rho: Double) -> Double {
            let s = 1 / (focal * D)
            var z = 1.0
            for _ in 0..<60 {
                let g = (d / z) * (1 + k1 * (rho * s / z) * (rho * s / z)) - (d - margin + 0.5)
                let dg = -(d / (z * z)) * (1 + 3 * k1 * (rho * s / z) * (rho * s / z))
                z -= g / dg
            }
            return z
        }
        // Barrel: the short-edge middle (w/2, 0.5) binds: d = ρ = H/2 − 0.5 … expressed in source pixels from the centre.
        let barrelK1 = -0.15
        let barrel = LensOpticalMap(try values(barrelK1), sourceWidth: w, sourceHeight: h)
        let barrelZ = knownZoom(k1: barrelK1, d: H / 2 - 0.5, rho: H / 2 - 0.5)
        #expect(barrelZ < 1 && abs(barrel.profileFillScale - barrelZ) <= 1e-9, "barrel: \(barrel.profileFillScale) vs known \(barrelZ)")
        let unfilled = LensOpticalMap(try values(barrelK1), sourceWidth: w, sourceHeight: h, fillsFrame: false)
        #expect(unfilled.profileFillScale == 1)
        let top = barrel.distorted(GeometryPoint(x: W / 2, y: 0.5))
        #expect(abs(top.y - margin) <= 1e-6, "the short-edge middle touches the margin: \(top)")
        // Pincushion: the corner's short coordinate binds: d = H/2 − 0.5, ρ = the corner pixel centre's radius.
        let pinK1 = 0.05
        let pin = LensOpticalMap(try values(pinK1), sourceWidth: w, sourceHeight: h)
        let pinZ = knownZoom(k1: pinK1, d: H / 2 - 0.5, rho: ((W / 2 - 0.5) * (W / 2 - 0.5) + (H / 2 - 0.5) * (H / 2 - 0.5)).squareRoot())
        #expect(pinZ > 1 && abs(pin.profileFillScale - pinZ) <= 1e-9, "pincushion: \(pin.profileFillScale) vs known \(pinZ)")
        // Both plans are opaque (no white fill), and a Lensfun-normalised correction of either shape keeps its old rule (see frameFill).
        for lens in [try values(barrelK1), try values(pinK1)] {
            #expect(GeometryPlan(crop: .identity, lens: lens, sourceWidth: w, sourceHeight: h).isOpaque)
        }
    }

    /// ADR-142 item 10 (A5): the stored-lens bound is ±1e15 (long-focal Adobe models resolve to terms beyond 1e6); non-finite
    /// and beyond-bound terms stay refused. Synthetic values of the size the RF-S 18-150's 100–150 mm models resolve to.
    @Test("A5: long-focal LCP terms (beyond 1e6) are valid stored terms; beyond 1e15 or non-finite are refused")
    func longFocalTermsBound() throws {
        let vignette = try LensACMModel(focalX: 9.8, focalY: 9.8, centerX: 0.5, centerY: 0.5, terms: [-36.25, 34400.5, -9_700_000.125], termCount: 3)
        let distortion = try LensACMModel(focalX: 9.8, focalY: 9.8, centerX: 0.5, centerY: 0.5, terms: [-0.03, 40.5, 2900.25, 0, 0], termCount: 5)
        let resolution = try LensProfileResolution(distortion: .acm(distortion), tca: nil, vignetting: .acm(vignette), flags: [], imageCrop: 1.613,
                                                   orientation: .up, realFocal: 150)
        #expect(resolution.vignetting == .acm(vignette))
        #expect(LensValueLimits.maximumTerm == 1e15)
        for bad in [2e15, -2e15, .infinity, .nan] {
            #expect(throws: PhotoError.self, "\(bad)") {
                _ = try LensACMModel(focalX: 9.8, focalY: 9.8, centerX: 0.5, centerY: 0.5, terms: [-36.25, 34400.5, bad], termCount: 3)
            }
        }
    }

    @Test("The plan's render identity: lens values alone make a geometry node; vignetting alone does not")
    func renderIdentity() throws {
        let fixtures = try fixtures()
        let vignetteOnly = try #require(fixtures.cases.first { $0.id == "pa-vignetting" })
        let plan = GeometryPlan(values: DevelopValues(lensProfile: vignetteOnly.lens.profile), sourceWidth: 600, sourceHeight: 400)
        #expect(plan.isRenderIdentity, "vignetting is not geometry")
        let ptlens = try #require(fixtures.cases.first { $0.id == "ptlens-40mm-r7" })
        #expect(!GeometryPlan(values: DevelopValues(lensProfile: ptlens.lens.profile), sourceWidth: 600, sourceHeight: 400).isRenderIdentity)
        #expect(!GeometryPlan(values: DevelopValues(lensManual: try LensManualValues(distortion: -10)), sourceWidth: 600, sourceHeight: 400).isRenderIdentity)
        #expect(GeometryPlan(values: DevelopValues(lensManual: try LensManualValues(vignettingAmount: 40)), sourceWidth: 600, sourceHeight: 400).isRenderIdentity)
    }
}
