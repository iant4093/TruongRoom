import Foundation

// S17b: the lens corrections as maps on the oriented source frame S (S17 brief section 4; document
// 29 OP-LENS-1 with the Q15 corrections). Pure Float64 value math shared by the geometry plan, the
// CPU reference, the GPU uniforms (PhotoImaging mirrors it in float32), the vignetting stage, the
// forward map for overlays and the tests. Written from the documented formulas: Lensfun's lens
// models (no Lensfun code; LGPL-3.0 is not used) and Adobe's camera-model report for imported LCPs.
//
// **Frames.** Every model is defined on the unoriented sensor. Instead of mapping each point to the
// sensor and back, the maps are expressed in S once: the centre offset, the per-axis focal lengths
// and an LCP's tangential terms are carried through the orientation's ±1 permutation `Q`
// (``ExifOrientation/sensorToFrame``), which is exact because every model is either isotropic or
// covariant under `Q` (`t′ = Q t` for the tangential vector, axes swapped for the focal lengths).
// The independent oracle (`s17_oracle.py`) evaluates on the sensor and maps back.
//
// **Direction.** Both lens models map undistorted → distorted coordinates, which is the direction
// the inverse-mapped resample needs (an output pixel's source position): no inversion at render.

extension ExifOrientation {
    /// The linear part of the sensor → S map on offsets: `(a, b, c, d)` with
    /// `X = a·dx + b·dy`, `Y = c·dx + d·dy` (a ±1 permutation; its inverse is its transpose).
    public var sensorToFrame: (a: Double, b: Double, c: Double, d: Double) {
        switch self {
        case .up: (1, 0, 0, 1)
        case .upMirrored: (-1, 0, 0, 1)
        case .down: (-1, 0, 0, -1)
        case .downMirrored: (1, 0, 0, -1)
        case .leftMirrored: (0, 1, 1, 0)
        case .right: (0, -1, 1, 0)
        case .rightMirrored: (0, -1, -1, 0)
        case .left: (0, 1, -1, 0)
        }
    }

    /// A sensor-frame offset in S.
    public func frameOffset(dx: Double, dy: Double) -> (x: Double, y: Double) {
        let q = sensorToFrame
        return (q.a * dx + q.b * dy, q.c * dx + q.d * dy)
    }
}

/// A normalization of S pixels: `n = (p − center) ⊙ scale`.
public struct LensNormalization: Sendable, Hashable {
    public let center: GeometryPoint
    public let scaleX: Double
    public let scaleY: Double

    public init(center: GeometryPoint, scaleX: Double, scaleY: Double) {
        self.center = center
        self.scaleX = scaleX
        self.scaleY = scaleY
    }

    @inline(__always)
    public func normalized(_ p: GeometryPoint) -> (x: Double, y: Double) {
        ((p.x - center.x) * scaleX, (p.y - center.y) * scaleY)
    }

    @inline(__always)
    public func pixel(_ x: Double, _ y: Double) -> GeometryPoint {
        GeometryPoint(x: center.x + x / scaleX, y: center.y + y / scaleY)
    }
}

/// One radial-plus-tangential polynomial on normalized coordinates:
/// `n′ = scale · (n · f(r) + 2 (t·n) n + r² t)`, `f(r) = c0 + c1 r + c2 r² + c3 r³ + c4 r⁴ + c6 r⁶`.
/// Lensfun's distortion and lateral-CA models and Adobe's camera model are all of this form.
public struct LensPolynomial: Sendable, Hashable {
    public let c0: Double
    public let c1: Double
    public let c2: Double
    public let c3: Double
    public let c4: Double
    public let c6: Double
    public let tx: Double
    public let ty: Double
    public let scale: Double

    public init(c0: Double = 1, c1: Double = 0, c2: Double = 0, c3: Double = 0, c4: Double = 0, c6: Double = 0, tx: Double = 0, ty: Double = 0,
                scale: Double = 1) {
        self.c0 = c0
        self.c1 = c1
        self.c2 = c2
        self.c3 = c3
        self.c4 = c4
        self.c6 = c6
        self.tx = tx
        self.ty = ty
        self.scale = scale
    }

    /// The polynomial of the zoomed map `n ↦ P(n / z)`, exactly: the radial coefficient of rᵏ
    /// divided by z^(k+1) and the tangential vector by z² (S17b frame fill, ``LensOpticalMap``).
    public func zoomed(_ z: Double) -> LensPolynomial {
        guard z != 1 else { return self }
        let z2 = z * z, z3 = z2 * z, z4 = z3 * z, z5 = z4 * z, z7 = z5 * z2
        return LensPolynomial(c0: c0 / z, c1: c1 / z2, c2: c2 / z3, c3: c3 / z4, c4: c4 / z5, c6: c6 / z7, tx: tx / z2, ty: ty / z2,
                              scale: scale)
    }

    @inline(__always)
    public func apply(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        let r2 = x * x + y * y
        let r = r2.squareRoot()
        let f = c0 + r * (c1 + r * (c2 + r * (c3 + r * c4))) + c6 * r2 * r2 * r2
        let tangent = 2 * (tx * x + ty * y)
        return (scale * (x * f + tangent * x + r2 * tx), scale * (y * f + tangent * y + r2 * ty))
    }
}

/// The vignetting gain of one source pixel (before tone): the profile's devignetting gain raised
/// to the amount, times the manual vignetting gain. Evaluated at pixel centres of S.
public struct LensVignetteModel: Sendable, Hashable {
    /// The profile part: normalization to the model's own units, `1 / (1 + a1 r² + a2 r⁴ + a3 r⁶)`.
    public struct Profile: Sendable, Hashable {
        public let normalization: LensNormalization
        public let a1: Double
        public let a2: Double
        public let a3: Double
        /// Lensfun `pa`: r is clamped to 1 (the calibration half-diagonal); never extrapolated.
        public let clampsRadius: Bool
        /// The amount σ (0…2): the gain is raised to σ.
        public let strength: Double
    }

    /// The manual part: `2^(amount · ρ^q)` with ρ the radius over the half-diagonal.
    public struct Manual: Sendable, Hashable {
        public let center: GeometryPoint
        public let inverseHalfDiagonal: Double
        /// `1.5 · amount / 100` (EV at the corner, ρ = 1).
        public let cornerEV: Double
        public let exponent: Double
    }

    public let profile: Profile?
    public let manual: Manual?

    /// The smallest denominator of the profile polynomial (a protection against a polynomial that
    /// reaches 0 inside the frame; real calibrations stay far above it).
    public static let minimumDenominator = 1e-3

    public var isIdentity: Bool { profile == nil && manual == nil }

    public func gain(at p: GeometryPoint) -> Double {
        var gain = 1.0
        if let profile {
            let n = profile.normalization.normalized(p)
            var r2 = n.x * n.x + n.y * n.y
            if profile.clampsRadius { r2 = min(r2, 1) }
            let denominator = max(1 + r2 * (profile.a1 + r2 * (profile.a2 + r2 * profile.a3)), Self.minimumDenominator)
            gain = profile.strength == 1 ? 1 / denominator : pow(1 / denominator, profile.strength)
        }
        if let manual {
            let dx = (p.x - manual.center.x) * manual.inverseHalfDiagonal, dy = (p.y - manual.center.y) * manual.inverseHalfDiagonal
            let rho = (dx * dx + dy * dy).squareRoot()
            gain *= pow(2, manual.cornerEV * pow(rho, manual.exponent))
        }
        return gain
    }
}

/// The lens corrections of one photo as maps on its oriented full-resolution source frame S
/// (W × H, continuous pixel coordinates, centres at +0.5).
///
/// - **Geometry (step 5 of the resample):** `x_G = Dist_profile(Dist_manual(p_u))`, the manual
///   distortion innermost; then the red and blue sample positions from the lateral-CA model on
///   `x_G`, about the optical centre. Amounts blend displacements: `p + σ (Dist(p) − p)`.
/// - **Vignetting:** ``vignette`` (before tone; E-VIG decides the route).
///
/// Built from the stored values only (the `resolved` terms, the amounts, the manual sliders) and
/// the source size: no database, no file.
///
/// **Frame fill (B2-A lease 9 follow-up).** A profile distortion correction that would leave part
/// of the frame uncovered (a pincushion correction maps the frame's edges outside the source, which
/// showed as a thin white margin on RF 100-400 photos) is zoomed about the optical centre by the
/// smallest factor ``profileFillScale`` ≥ 1 (LCP: see below) that keeps every frame boundary pixel centre at least
/// half a pixel (plus ``fillMargin``) inside the source: `x_G = p + σ (Dist(C + (p − C)/z) − p)`.
/// It is folded into ``distortion`` (``LensPolynomial/zoomed(_:)``), so the GPU uniforms, the CPU
/// reference, coverage, the forward map and the constrain solver all use it. It is a function of the
/// stored values and the source size only (no new recipe field). The profile part alone decides it:
/// manual distortion, perspective and the crop keep the white fill and the Constrain rule (ADR-067),
/// as in Lightroom's Manual and Transform tabs. Lightroom's own profile behaviour is unverified (the
/// S17b user checklist item 2 stays open); the orchestrator directed this fill (lease 9 item 1).
///
/// **Two-sided fill for Adobe LCP distortion (ADR-142 item 7, A2).** An LCP (ACM) distortion model is
/// fitted to the frame both ways, as Lightroom does: when the unzoomed correction already covers the
/// frame (a barrel correction), it is zoomed **out** to the smallest factor in [``minimumFillScale``, 1]
/// that still covers it, so a frame boundary pixel touches the same margin. Measured on A-183 (RF-S
/// 18-150 @ 18 mm, lab `e-lens-adobe-2026-11-23`): Lightroom's short-edge middles move 0.05 px and its
/// corners 112.9 px; the unzoomed model moved them 50 and 203.6 px. Lensfun models keep z ≥ 1: their
/// own normalisation already keeps the frame (their behaviour is unchanged).
public struct LensOpticalMap: Sendable, Hashable {
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// Manual distortion: `p′ = c + (p − c)(1 + manualK |p − c|²)` (pixels; 0 = none).
    public let manualK: Double
    public let imageCenter: GeometryPoint
    /// The normalization of the profile's distortion and lateral-CA models (nil without either).
    public let geometryNormalization: LensNormalization?
    /// The profile's distortion with the frame fill folded in (``profileFillScale``).
    public let distortion: LensPolynomial?
    public let distortionStrength: Double
    /// The frame-fill zoom of the profile distortion (1: the correction covers the frame already,
    /// or no profile distortion renders; below 1 only for an LCP distortion zoomed out to the frame).
    public let profileFillScale: Double
    public let red: LensPolynomial?
    public let blue: LensPolynomial?
    public let tcaStrength: Double
    /// S17c: OP-CA-AUTO-1's channel map about the image centre, when the photo's lateral-CA source
    /// is its estimate (then ``red`` and ``blue`` are nil: exactly one source, never both).
    public let autoCA: AutoLateralCAModel?
    public let vignette: LensVignetteModel

    /// Diagonal of the 36 × 24 mm frame (43.2666 mm).
    public static let fullFrameDiagonal = (36.0 * 36.0 + 24.0 * 24.0).squareRoot()

    /// The smallest boundary distance (full-resolution pixels) beyond half a pixel that the frame fill keeps.
    public static let fillMargin = 1e-3
    /// The largest frame-fill zoom (no real profile comes near it; a map that needs more keeps this one).
    public static let maximumFillScale = 2.0
    /// The smallest frame-fill zoom of an LCP distortion (zoomed out; a map that still covers there keeps it).
    public static let minimumFillScale = 0.5
    /// Bisection steps of the frame-fill zoom on [1, ``maximumFillScale``].
    static let fillIterations = 60

    /// The maps of `values` on a `sourceWidth × sourceHeight` oriented source. `fillsFrame` false
    /// leaves the profile distortion unzoomed (the model formulas alone; tests of the C-1 vectors).
    public init(_ values: LensCorrectionValues, sourceWidth: Int, sourceHeight: Int, fillsFrame: Bool = true) {
        let w = Double(max(1, sourceWidth)), h = Double(max(1, sourceHeight))
        self.sourceWidth = max(1, sourceWidth)
        self.sourceHeight = max(1, sourceHeight)
        imageCenter = GeometryPoint(x: w / 2, y: h / 2)
        let halfDiagonal = (w * w + h * h).squareRoot() / 2
        let manual = values.manual
        manualK = manual.distortion == 0 ? 0 : -0.15 * Double(manual.distortion) / 100 / (halfDiagonal * halfDiagonal)

        let profile = values.profile
        let resolved = profile.enabled ? profile.resolved : nil
        let reference = profile.profile
        var normalization: LensNormalization?
        var distortion: LensPolynomial?
        var fillsBothWays = false
        var red: LensPolynomial?
        var blue: LensPolynomial?
        var vignetteProfile: LensVignetteModel.Profile?
        if let resolved, let reference {
            let frame = Self.Frame(resolved: resolved, reference: reference, width: w, height: h)
            switch resolved.distortion {
            case .acm(let model)?:
                normalization = frame.acm(model)
            case .some:
                normalization = frame.lensfun
            case nil:
                switch resolved.tca {
                case .acm(let red, _)?: normalization = frame.acm(red.model)
                case .some: normalization = frame.lensfun
                case nil: break
                }
            }
            if profile.renders(.distortion), let terms = resolved.distortion {
                distortion = frame.distortion(terms)
                if case .acm = terms { fillsBothWays = true }
            }
            // S17c: the profile's TCA only when it is the photo's one lateral-CA source.
            if values.lateralCASource == .profile, let terms = resolved.tca {
                (red, blue) = frame.tca(terms)
            }
            if profile.renders(.vignetting), let terms = resolved.vignetting {
                vignetteProfile = frame.vignette(terms, strength: Double(profile.scales.vignetting) / 100)
            }
        }
        geometryNormalization = (distortion != nil || red != nil) ? normalization : nil
        distortionStrength = Double(profile.scales.distortion) / 100
        var fill = 1.0
        if fillsFrame, let model = distortion, let normalization {
            fill = Self.fillScale(distortion: model, normalization: normalization, strength: distortionStrength, width: w, height: h,
                                  zoomsOut: fillsBothWays)
            distortion = model.zoomed(fill)
        }
        profileFillScale = fill
        self.distortion = distortion
        self.red = red
        self.blue = blue
        tcaStrength = Double(profile.scales.tca) / 100
        if case .auto(let estimate) = values.lateralCASource {
            autoCA = AutoLateralCAModel(estimate, sourceWidth: self.sourceWidth, sourceHeight: self.sourceHeight)
        } else {
            autoCA = nil
        }
        var vignetteManual: LensVignetteModel.Manual?
        if manual.vignettingAmount != 0 {
            vignetteManual = LensVignetteModel.Manual(
                center: GeometryPoint(x: w / 2, y: h / 2), inverseHalfDiagonal: 1 / halfDiagonal, cornerEV: 1.5 * Double(manual.vignettingAmount) / 100,
                exponent: 2 * pow(2, Double(manual.vignettingMidpoint - 50) / 25)
            )
        }
        vignette = LensVignetteModel(profile: vignetteProfile, manual: vignetteManual)
    }

    /// The frame-fill zoom of a profile distortion on a `width × height` frame: 1 when the profile
    /// part alone (`p + σ (Dist(p) − p)`) keeps every boundary pixel centre (the corners and
    /// ``GeometryPlan/lensBoundarySamples`` per edge, as the plan's opacity test samples them) at
    /// least `0.5 + fillMargin` px inside the frame; otherwise the smallest such z found by bisection
    /// on [1, ``maximumFillScale``] (the covered end), or ``maximumFillScale`` if even that does not cover.
    /// `zoomsOut` (an LCP distortion, A2): a correction that covers at 1 is zoomed out instead, to the covered end of a
    /// bisection on [``minimumFillScale``, 1], or ``minimumFillScale`` if even that covers.
    static func fillScale(
        distortion: LensPolynomial, normalization: LensNormalization, strength: Double, width: Double, height: Double, zoomsOut: Bool = false
    ) -> Double {
        var points = [GeometryPoint(x: 0.5, y: 0.5), GeometryPoint(x: width - 0.5, y: 0.5), GeometryPoint(x: 0.5, y: height - 0.5),
                      GeometryPoint(x: width - 0.5, y: height - 0.5)]
        let n = GeometryPlan.lensBoundarySamples
        for index in 0..<n {
            let t = Double(index) / Double(n - 1)
            let x = 0.5 + (width - 1) * t, y = 0.5 + (height - 1) * t
            points += [GeometryPoint(x: x, y: 0.5), GeometryPoint(x: x, y: height - 0.5), GeometryPoint(x: 0.5, y: y), GeometryPoint(x: width - 0.5, y: y)]
        }
        let limit = 0.5 + fillMargin
        func covers(_ z: Double) -> Bool {
            let polynomial = distortion.zoomed(z)
            for p in points {
                let u = normalization.normalized(p)
                let d = polynomial.apply(u.x, u.y)
                let g = normalization.pixel(u.x + strength * (d.x - u.x), u.y + strength * (d.y - u.y))
                guard g.x.isFinite, g.y.isFinite, min(min(g.x, width - g.x), min(g.y, height - g.y)) >= limit else { return false }
            }
            return true
        }
        if covers(1) {
            guard zoomsOut else { return 1 }
            if covers(minimumFillScale) { return minimumFillScale }
            var low = minimumFillScale, high = 1.0
            for _ in 0..<fillIterations {
                let middle = (low + high) / 2
                if covers(middle) { high = middle } else { low = middle }
            }
            return high
        }
        guard covers(maximumFillScale) else { return maximumFillScale }
        var low = 1.0, high = maximumFillScale
        for _ in 0..<fillIterations {
            let middle = (low + high) / 2
            if covers(middle) { high = middle } else { low = middle }
        }
        return high
    }

    /// No distortion and no lateral CA: the geometry node needs no lens hook.
    public var isGeometryIdentity: Bool { manualK == 0 && distortion == nil && red == nil && autoCA == nil }

    /// The channels are sampled at their own positions (lateral CA active: the profile's or, S17c,
    /// the photo's estimate).
    public var splitsChannels: Bool { red != nil || autoCA != nil }

    /// Step 5a: `x_G = Dist_profile(Dist_manual(p))` (full-resolution S pixels).
    public func distorted(_ p: GeometryPoint) -> GeometryPoint {
        var point = p
        if manualK != 0 {
            let dx = point.x - imageCenter.x, dy = point.y - imageCenter.y
            let f = 1 + manualK * (dx * dx + dy * dy)
            point = GeometryPoint(x: imageCenter.x + dx * f, y: imageCenter.y + dy * f)
        }
        if let distortion, let normalization = geometryNormalization {
            let n = normalization.normalized(point)
            let d = distortion.apply(n.x, n.y)
            let s = distortionStrength
            point = normalization.pixel(n.x + s * (d.x - n.x), n.y + s * (d.y - n.y))
        }
        return point
    }

    /// Step 5b: the red and blue sample positions for the green position (identity without CA).
    public func channelPoints(green: GeometryPoint) -> (red: GeometryPoint, green: GeometryPoint, blue: GeometryPoint) {
        // S17c: the estimate about the image centre (no amount: Lightroom's switch has none).
        if let autoCA { return autoCA.channelPoints(green: green) }
        guard let red, let blue, let normalization = geometryNormalization else { return (green, green, green) }
        let n = normalization.normalized(green)
        let s = tcaStrength
        let r = red.apply(n.x, n.y), b = blue.apply(n.x, n.y)
        return (
            normalization.pixel(n.x + s * (r.x - n.x), n.y + s * (r.y - n.y)), green,
            normalization.pixel(n.x + s * (b.x - n.x), n.y + s * (b.y - n.y))
        )
    }

    /// The vignetting gain at a source pixel centre (full-resolution S pixels).
    public func vignetteGain(at p: GeometryPoint) -> Double { vignette.gain(at: p) }

    // MARK: Model construction

    /// The photo's frame as each model family normalizes it.
    struct Frame {
        let resolved: LensProfileResolution
        let reference: LensProfileReference
        let width: Double
        let height: Double

        var orientation: ExifOrientation { resolved.orientation }
        /// The sensor (unoriented) size.
        var sensorWidth: Double { orientation.swapsAxes ? height : width }
        var sensorHeight: Double { orientation.swapsAxes ? width : height }

        /// Lensfun: `normScale = 43.2666 / imageCrop / hypot(W, H) / realFocal`, centre
        /// `((W − 1)/2, (H − 1)/2) + Q·offset · min(W − 1, H − 1)/2` in index coordinates (+0.5).
        var lensfun: LensNormalization {
            let scale = LensOpticalMap.fullFrameDiagonal / resolved.imageCrop / (width * width + height * height).squareRoot() / resolved.realFocal
            let half = min(sensorWidth - 1, sensorHeight - 1) / 2
            let offset = orientation.frameOffset(dx: resolved.centerX * half, dy: resolved.centerY * half)
            return LensNormalization(
                center: GeometryPoint(x: (width - 1) / 2 + offset.x + 0.5, y: (height - 1) / 2 + offset.y + 0.5), scaleX: scale, scaleY: scale
            )
        }

        /// Real focal ÷ half the short side of the calibration sensor (distortion and CA units).
        var shortSideScale: Double {
            resolved.realFocal
                / (LensOpticalMap.fullFrameDiagonal / reference.calibCrop / (reference.calibAspect * reference.calibAspect + 1).squareRoot() / 2)
        }

        /// Real focal ÷ half the calibration diagonal (pa vignetting units).
        var diagonalScale: Double { resolved.realFocal / (LensOpticalMap.fullFrameDiagonal / reference.calibCrop / 2) }

        /// The cross-sensor factor of an LCP: (calibCrop / imageCrop)·(Dmax/diag)_photo /
        /// (Dmax/diag)_calibration; 1 when the sensors agree.
        var acmSensorFactor: Double {
            let dmax = max(width, height), diagonal = (width * width + height * height).squareRoot()
            let aspect = reference.calibAspect
            return (reference.calibCrop / resolved.imageCrop) * (dmax / diagonal) / (aspect / (aspect * aspect + 1).squareRoot())
        }

        /// An LCP model's normalization: centre per axis (fractions of the sensor width and
        /// height), focal × the longer side, the cross-sensor factor, carried into S.
        func acm(_ model: LensACMModel) -> LensNormalization {
            let dmax = max(width, height)
            let offset = orientation.frameOffset(
                dx: model.centerX * sensorWidth - sensorWidth / 2, dy: model.centerY * sensorHeight - sensorHeight / 2
            )
            let focalX = (orientation.swapsAxes ? model.focalY : model.focalX) * dmax
            let focalY = (orientation.swapsAxes ? model.focalX : model.focalY) * dmax
            let k = acmSensorFactor
            return LensNormalization(center: GeometryPoint(x: width / 2 + offset.x, y: height / 2 + offset.y), scaleX: k / focalX, scaleY: k / focalY)
        }

        /// An LCP polynomial (k1, k2, k3 radial; k4, k5 tangential as the vector (k5, k4)) in S.
        func acmPolynomial(_ terms: [Double], scale: Double = 1) -> LensPolynomial {
            let t = orientation.frameOffset(dx: terms[4], dy: terms[3])
            return LensPolynomial(c0: 1, c2: terms[0], c4: terms[1], c6: terms[2], tx: t.x, ty: t.y, scale: scale)
        }

        func distortion(_ terms: LensDistortionTerms) -> LensPolynomial {
            let s = shortSideScale
            switch terms {
            case .poly3(let k1):
                let d = 1 - k1
                return LensPolynomial(c2: k1 * s * s / (d * d * d))
            case .poly5(let k1, let k2):
                return LensPolynomial(c2: k1 * s * s, c4: k2 * s * s * s * s)
            case .ptlens(let a, let b, let c):
                let d = 1 - a - b - c
                return LensPolynomial(c1: c * s / (d * d), c2: b * s * s / (d * d * d), c3: a * s * s * s / (d * d * d * d))
            case .acm(let model):
                return acmPolynomial(model.terms)
            }
        }

        func tca(_ terms: LensTCATerms) -> (LensPolynomial, LensPolynomial) {
            switch terms {
            case .linear(let red, let blue):
                return (LensPolynomial(c0: red), LensPolynomial(c0: blue))
            case .poly3(let t):
                let s = shortSideScale
                return (LensPolynomial(c0: t[0], c1: t[2] * s, c2: t[4] * s * s), LensPolynomial(c0: t[1], c1: t[3] * s, c2: t[5] * s * s))
            case .acm(let red, let blue):
                return (acmPolynomial(red.model.terms, scale: red.scale), acmPolynomial(blue.model.terms, scale: blue.scale))
            }
        }

        func vignette(_ terms: LensVignettingTerms, strength: Double) -> LensVignetteModel.Profile {
            switch terms {
            case .pa(let k1, let k2, let k3):
                let base = lensfun
                let s = diagonalScale
                return LensVignetteModel.Profile(
                    normalization: LensNormalization(center: base.center, scaleX: base.scaleX * s, scaleY: base.scaleY * s), a1: k1, a2: k2, a3: k3,
                    clampsRadius: true, strength: strength
                )
            case .acm(let model):
                return LensVignetteModel.Profile(
                    normalization: acm(model), a1: model.terms[0], a2: model.terms[1], a3: model.terms[2], clampsRadius: false, strength: strength
                )
            }
        }
    }
}

extension LensCorrectionValues {
    /// The maps on a `sourceWidth × sourceHeight` oriented source, or nil when neither the
    /// geometry part nor the vignetting part renders anything.
    public func opticalMap(sourceWidth: Int, sourceHeight: Int) -> LensOpticalMap? {
        guard !isGeometryIdentity || !isVignettingIdentity else { return nil }
        return LensOpticalMap(self, sourceWidth: sourceWidth, sourceHeight: sourceHeight)
    }
}

extension DevelopValues {
    /// S17b: the two lens operations together (S17c: with `caAuto`).
    public var lens: LensCorrectionValues { LensCorrectionValues(profile: lensProfile, manual: lensManual, caAuto: caAuto) }
}
