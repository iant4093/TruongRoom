// PhotoImaging Core Image kernels (S04). Built only by Scripts/compile-metal.sh into
// PhotoImaging.metallib (document 25: the single shader build path; SwiftPM excludes this
// folder). Loaded with CIColorKernel(functionName:fromMetalLibraryData:); never compiled at
// runtime. Kernel version 2 (S09 adds trBasicTone and trClipOverlay; version 1 kernels unchanged).
// Kernel version 3 (S10): the color kernels trPresence and trColorMixer and the Oklab helpers live
// in TRColorKernels.ci.metal, included at the end of this file (one translation unit).
// Kernel version 4 (S11): the tone curve kernel trToneCurve lives in TRCurveKernels.ci.metal,
// included the same way.
// S16 adds one delimited section (trGeometryResample, trComposeFill, trCoveragePremultiply).
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// SDR clipping flags for the Option diagnostic (document 28; ADR-002 "missing behavior").
//
// rows 0-2: a 3x3 matrix applied to the working RGB (linear Rec.2020 -> linear sRGB in the
// app; the identity in the boundary fixtures). The sRGB transfer is monotonic with f(0)=0
// and f(1)=1, so flags on these linear values equal flags after the transfer, before any
// clamp. Highlight mode (shadowMode < 0.5): per-channel hi = v >= 1; unclipped black, all
// three white, otherwise the channel colors (R, G, B, RG yellow, RB magenta, GB cyan).
// Shadow mode (S09 binds it): per-channel lo = v <= 0; unclipped white, all three black,
// otherwise the channel colors. Alpha is 1: the map is a display diagnostic, not a photo.
float4 trClipFlags(sample_t s, float4 row0, float4 row1, float4 row2, float shadowMode) {
    float3 c = s.rgb;
    float3 v = float3(dot(row0.xyz, c), dot(row1.xyz, c), dot(row2.xyz, c));
    if (shadowMode < 0.5) {
        float3 hi = select(float3(0.0), float3(1.0), v >= float3(1.0));
        return float4(hi, 1.0);
    }
    float3 lo = select(float3(0.0), float3(1.0), v <= float3(0.0));
    float count = lo.r + lo.g + lo.b;
    float3 color = count == 0.0 ? float3(1.0) : (count == 3.0 ? float3(0.0) : lo);
    return float4(color, 1.0);
}

// Exposure fallback (brief section 4.1): used only if the B1 test finds that CIColorMatrix
// clamps or rounds. One float multiply per color channel; alpha passes through unchanged.
float4 trExposure(sample_t s, float scale) {
    return float4(s.rgb * scale, s.a);
}

// OP-TONE-BASIC-1 version 1 (S09; operator sheet sections 0.3, 2.1, 2.4-2.6; ADR-046 item 5).
// Mirrors the CPU reference in Operators/BasicTone.swift statement for statement, in float32.
// Input: the working image (extended linear Rec.2020) BEFORE exposure; the exposure multiply is
// the first statement, so no half-float intermediate sits between exposure and tone.
//   p0 = (exposure scale 2^EV, k - 1, whites w/100, blacks lift b/100 for b > 0 else 0)
//   p1 = (black point beta for b < 0 else 0, unused (the floor shift before ADR-086), highlights h/100, shadows s/100)
// Highlights and Shadows (S09b; ADR-063 item 3) are the global curve E-T1b selected: pointwise on
// L, base layer B = L (ADR-060). With h = s = 0 both terms are exactly 0, so earlier recipes
// render bit-identically; neither the recipe format nor the graph version changed.
// Stages on L = log2(Yc / 0.18), Y = 0.2627 R + 0.6780 G + 0.0593 B, Yc = max(Y, F), F = 2^-20:
//   highlights L += 1.25 * (h/100) * S(L / 3)
//   shadows    L += 1.5 * (s/100) * (1 - S((L + 4) / 3.5))
//   contrast  L += (k - 1) * a * tanh(L / a), a = 1.5 for L >= 0 and 4 below
//   whites    L += (w/100) * S((L - 1) / 3)
//   blacks    L += (b/100) * (1 - S((L + 6) / 3))                    (b > 0)
//   Y1 = 0.18 * 2^L;  Y' = Y1 - beta * (1 - S(Y1 / (8 beta)))        (b < 0)
//   RGB' = RGB * max(Y', 0) / Yc + min(Y', 0)   (ratio preserving; a crushed pixel is neutral <= 0)
// ADR-086 rule G: the luminance is floored, not the pixel. For Y > F this is the ratio rule
// unchanged; for Y <= F (including negative Y) the pixel takes the gain of the floor, so the
// result is continuous at Y = F, black stays 0 when T(F) >= 0 and a negative luminance keeps
// its sign. S(t) = t^2 (3 - 2t), t in [0, 1].
// Alpha passes through; nothing is clamped (headroom and negatives flow to the display branch).
float4 trBasicTone(sample_t s, float4 p0, float4 p1) {
    float3 c = s.rgb * p0.x;
    float y = dot(float3(0.2627, 0.6780, 0.0593), c);
    float yc = y > 9.5367431640625e-7 ? y : 9.5367431640625e-7;
    float l = log2(yc / 0.18);
    float th = clamp(l / 3.0, 0.0, 1.0);
    l = l + 1.25 * p1.z * (th * th * (3.0 - 2.0 * th));
    float ts = clamp((l + 4.0) / 3.5, 0.0, 1.0);
    l = l + 1.5 * p1.w * (1.0 - ts * ts * (3.0 - 2.0 * ts));
    float a = l >= 0.0 ? 1.5 : 4.0;
    l = l + p0.y * a * tanh(l / a);
    float tw = clamp((l - 1.0) / 3.0, 0.0, 1.0);
    l = l + p0.z * (tw * tw * (3.0 - 2.0 * tw));
    float tb = clamp((l + 6.0) / 3.0, 0.0, 1.0);
    l = l + p0.w * (1.0 - tb * tb * (3.0 - 2.0 * tb));
    float y1 = 0.18 * exp2(l);
    float yOut = y1;
    if (p1.x > 0.0) {
        float tk = clamp(y1 / (8.0 * p1.x), 0.0, 1.0);
        yOut = y1 - p1.x * (1.0 - tk * tk * (3.0 - 2.0 * tk));
    }
    float3 result = c * (max(yOut, 0.0) / yc) + float3(min(yOut, 0.0));
    return float4(result, s.a);
}

// Persistent clipping indicators (`J`; S09; operator sheet section 4; ADR-046 item 2): on the
// normal frame, a pixel with ANY linear-sRGB channel >= 1 becomes hiColor, else one with ANY
// channel <= 0 becomes loColor, else the pixel is returned unchanged. rows 0-2: the working RGB
// -> linear sRGB matrix (as trClipFlags). The colors are given in the working space (the display
// transform follows). Display state only: never part of a recipe, a preview file or an export.
float4 trClipOverlay(sample_t s, float4 row0, float4 row1, float4 row2, float4 hiColor, float4 loColor) {
    float3 c = s.rgb;
    float3 v = float3(dot(row0.xyz, c), dot(row1.xyz, c), dot(row2.xyz, c));
    if (v.r >= 1.0 || v.g >= 1.0 || v.b >= 1.0) {
        return float4(hiColor.rgb, 1.0);
    }
    if (v.r <= 0.0 || v.g <= 0.0 || v.b <= 0.0) {
        return float4(loColor.rgb, 1.0);
    }
    return s;
}

// ===== S16 geometry (OP-CROP-GEOM-1) — begin ==============================================
// The single inverse-mapped resample of graph v3's geometry slot (S16 brief section 2) and its
// compose stages. Mirrors GeometryPlan (PhotoDomain) and the Float64 reference in
// PhotoImaging/Geometry/CatmullRom.swift; uniforms come from GeometryKernelUniforms.
//
// Output pixel q (y down, output pixels at the render scale). The affine part of the map is
// evaluated relative to an ANCHOR output pixel whose source position the CPU split, in Float64,
// into an integer texel and a fraction: u = M · (q − anchor) + frac is the texel-space offset from
// that integer texel, so float32 only carries |q − anchor| ≤ a tile or a view (G-5 precision;
// the brief's bound "under 1e-3 px at 7,000 px" with margin).
//   m      = (m00, m01, m10, m11)                    source surface pixels per output pixel; without a
//            homography each element rounded to a multiple of 2^-7, its remainder in mlo (see the affine branch)
//   anchor = (anchor q.x, anchor q.y, base texel x, base texel y)   integers, exact in float32
//   frac   = (frac x, frac y, output height, opaque 1 | ramp 0)
//   bounds = (surface width, surface height, image origin x, image origin y): the whole source at
//            the surface's scale; the input image holds surface pixels from the origin on
//   extra  = (input image height, edge scale x, edge scale y, unused)
// Taps: Catmull-Rom (Mitchell B = 0, C = 0.5), separable 4 × 4, weights in float32 from the
// fraction, texels read with nearest sampling at their centers (never hardware filtering); a tap
// outside the source clamps to the edge texel. Coverage: alpha = clamp(0.5 + d, 0, 1) with d the
// signed distance in OUTPUT pixels to the nearest source edge (1 when the CPU proved the whole
// output covered). Output: unpremultiplied RGB plus alpha; trComposeFill makes it opaque.
// Hook points (S16b fills hook 4 here; S17b fills hook 5 here and nowhere else):
//   [hook 4: perspective  p_u = P^-1(p_S')]  [hook 5: distortion x_G = Dist(p_u); CA x_R, x_B]
// Both hooks keep B1-C's precision: the position stays the split (cell, f) and hook 5 adds double-float
// displacements to it (lens-df follow-up of batch B1-H; nine float4 low-part uniforms after lensS).
// S16b (hook 4, PhotoImaging/Geometry/Perspective.swift): with a homography the map of steps 1-4
// is projective; relative to the anchor it is u = (M' . delta) / den + frac, den = 1 + h . delta:
//   persp  = (h.x, h.y, w at the anchor, 1 | 0 = no homography: S16's statements unchanged)
//   edges  = gradient lengths of the edge functions (left, right, top, bottom) for the coverage
//   mlo    = the low parts of m (both branches); hlo = (low parts of persp.xy, 0, 0): double-float uniforms
//   extra.w = 1: every output pixel is behind the camera (fill)
// Behind the camera (w = w_anchor * den <= 1e-6) or farther than 1e7 texels: (0, 0, 0, 0), the fill.
float4 trCatmullRomWeights(float f) {
    float f2 = f * f;
    float f3 = f2 * f;
    return float4(-0.5 * f3 + f2 - 0.5 * f,
                  1.5 * f3 - 2.5 * f2 + 1.0,
                  -1.5 * f3 + 2.0 * f2 + 0.5 * f,
                  0.5 * f3 - 0.5 * f2);
}

// Double-float helpers of the projective branch (batch B1-C, G-5 review): exact products and sums
// as unevaluated pairs (hi, lo). The library is compiled with -fno-fast-math (no reassociation).
float2 trTwoProduct(float a, float b) {
    float p = a * b;
    return float2(p, fma(a, b, -p));
}

float2 trTwoSum(float a, float b) {
    float s = a + b;
    float bb = s - a;
    return float2(s, (a - (s - bb)) + (b - bb));
}

// (ah + al) * x + (bh + bl) * y for exact x, y, as (hi, lo): about 48 bits.
float2 trDotDF(float ah, float al, float bh, float bl, float x, float y) {
    float2 p = trTwoProduct(ah, x);
    float2 q = trTwoProduct(bh, y);
    float2 s = trTwoSum(p.x, q.x);
    return float2(s.x, ((s.y + p.y) + q.y) + fma(bl, y, al * x));
}

// S17b (hook 5, PhotoImaging/Geometry/LensHook.swift): lens distortion (manual, then profile) and
// lateral CA. mode = lensN.w (manual 1 + distortion 2 + CA 4; 0: S16/S16b statements unchanged).
// S17c: mode 8 is OP-CA-AUTO-1, the photo's estimate about the image centre M (never with 4).
// Lens-df (batch B1-H follow-up): every lens quantity is double-float (hi, lo); only the lens DISPLACEMENTS
// are formed, in cancellation-free form, and added to B1-C's (cell, f) position without collapsing it to one
// float32, so the sample positions stay within about 2e-7 px of the Float64 map, as without a lens (the G-5
// precision line is 1e-6 px). With p = cell + f (both exact) and surface pixels:
//   q0 = A + p (relative to the optical centre C), dm = Am + p (relative to the image centre M), where
//   A = lensA.xy + lensAL.xy, Am = lensA.zw + lensAL.zw are Float64 base + 0.5 - C and base + 0.5 - M, split;
//   manual (1):      D1 = dm (Kx dm.x^2 + Ky dm.y^2), K = (lensK.xy, lensK.zw) = manual K / s^2;  q1 = q0 + D1;
//   distortion (2):  n = q1 * N (N = lensN.xy + lensNL.xy), DD = sigma_d (q1 g(n) + |n|^2 t * invN), qG = q1 + DD,
//                    g(n) = k0 + r (k1 + r (k2 + r (k3 + r k4))) + k6 r^6 + 2 (t . n), r = |n|:
//                    the polynomial n' = s (n f(r) + 2 (t . n) n + r^2 t) as (n' - n) / N, with k0 = s c0 - 1
//                    (in Float64 on the CPU), k_i = s c_i, t = s (tx, ty);
//   lateral CA (4):  the same form for red and blue on nG = qG * N, with sigma_t;
//   auto CA (8):     e = dm + DG (qG relative to M), rho^2 = Hx e.x^2 + Hy e.y^2, Hx = 1 / (h^2 sx^2),
//                    red DG + e (c1R + c3R rho^2), blue DG + e (c1B + c3B rho^2); ADR-131 (OP-CA-AUTO-1 v2) with a
//                    translation t (surface px): red DG + (e (c1R + c3R rho^2) + tR), blue likewise with tB. Without
//                    one (every v1 estimate) the v1 statements run unchanged.
// Uniforms (high parts): lensA = (A, Am); lensN = (N, unused, mode); lensC = (1/sx, 1/sy, sigma_d, sigma_t);
// D0, D1 = (k0, k1, k2, k3), (k4, k6, tx, ty) of the distortion; R0, R1 and B0, B1 of red and blue (mode 8:
// R0 = (c1R, c3R, c1B, c3B), R1 = (Hx, Hy, tR.x, tR.y), B0 = (tB.x, tB.y, 0, 0)); lensS = (invN.x hi, lo, invN.y hi, lo). Low parts: lensAL
// (A, Am), lensNL = (N, sigma_d, sigma_t), lensK = (Kx hi, lo, Ky hi, lo), DL0, DL1, RL0, RL1, BL0, BL1.
// The coverage of a lens render is the distance of the GREEN position to the source edges over extra.y/extra.z
// (the plan's lens edge scales), with or without a homography.
float2 trQuickTwoSum(float a, float b) {
    float s = a + b;
    return float2(s, b - (s - a));
}

float2 trDFAdd(float2 a, float2 b) {
    float2 s = trTwoSum(a.x, b.x);
    return trQuickTwoSum(s.x, s.y + (a.y + b.y));
}

float2 trDFAddF(float2 a, float b) {
    float2 s = trTwoSum(a.x, b);
    return trQuickTwoSum(s.x, s.y + a.y);
}

float2 trDFMul(float2 a, float2 b) {
    float2 p = trTwoProduct(a.x, b.x);
    return trQuickTwoSum(p.x, p.y + fma(a.x, b.y, a.y * b.x));
}

// One Newton correction of the float32 root (exact remainder a - s^2 by the two-product).
float2 trDFSqrt(float2 a) {
    if (a.x <= 0.0) {
        return float2(0.0);
    }
    float s = sqrt(a.x);
    float2 p = trTwoProduct(s, s);
    return trQuickTwoSum(s, (((a.x - p.x) - p.y) + a.y) / (2.0 * s));
}

// Double-float 2-vectors: (x hi, x lo, y hi, y lo).
float4 trDFAdd2(float4 a, float4 b) {
    return float4(trDFAdd(a.xy, b.xy), trDFAdd(a.zw, b.zw));
}

float4 trDFMul2(float4 a, float2 b) {
    return float4(trDFMul(a.xy, b), trDFMul(a.zw, b));
}

// The displacement sigma (q g(n) + r^2 t * invN) of one polynomial (see above).
float4 trLensDisplacement(float4 q, float4 n, float4 invN, float4 hi0, float4 hi1, float4 lo0, float4 lo1, float2 sigma) {
    float2 r2 = trDFAdd(trDFMul(n.xy, n.xy), trDFMul(n.zw, n.zw));
    float2 r = trDFSqrt(r2);
    float2 h = trDFAdd(float2(hi0.w, lo0.w), trDFMul(r, float2(hi1.x, lo1.x)));
    h = trDFAdd(float2(hi0.z, lo0.z), trDFMul(r, h));
    h = trDFAdd(float2(hi0.y, lo0.y), trDFMul(r, h));
    float2 g = trDFAdd(float2(hi0.x, lo0.x), trDFMul(r, h));
    g = trDFAdd(g, trDFMul(float2(hi1.y, lo1.y), trDFMul(trDFMul(r2, r2), r2)));
    float2 tn = trDFAdd(trDFMul(float2(hi1.z, lo1.z), n.xy), trDFMul(float2(hi1.w, lo1.w), n.zw));
    g = trDFAdd(g, float2(2.0 * tn.x, 2.0 * tn.y));
    float2 dx = trDFAdd(trDFMul(q.xy, g), trDFMul(r2, trDFMul(float2(hi1.z, lo1.z), invN.xy)));
    float2 dy = trDFAdd(trDFMul(q.zw, g), trDFMul(r2, trDFMul(float2(hi1.w, lo1.w), invN.zw)));
    return float4(trDFMul(dx, sigma), trDFMul(dy, sigma));
}

// B1-C's split position (cell, f) plus a double-float displacement d as a new (cell, f), f in [0, 1): the
// fractional part of d.hi is exact; only the two additions below 3 round. Returns (cell, f).
float4 trShiftSplit(float2 cell, float2 f, float4 d) {
    float2 hi = float2(d.x, d.z);
    float2 hiCell = floor(hi);
    float2 rest = ((hi - hiCell) + float2(d.y, d.w)) + f;
    float2 restCell = floor(rest);
    return float4(cell + (hiCell + restCell), rest - restCell);
}

// The 4 x 4 Catmull-Rom taps at the texel offset (cell, f) from the anchor's base texel, f in [0, 1).
float4 trGeometryTapsSplit(sampler src, float2 cell, float2 f, float4 anchor, float4 bounds, float4 extra) {
    float2 tap = anchor.zw + cell;
    float4 wx = trCatmullRomWeights(f.x);
    float4 wy = trCatmullRomWeights(f.y);
    float4 total = float4(0.0);
    for (int j = 0; j < 4; j++) {
        float row = clamp(tap.y - 1.0 + float(j), 0.0, bounds.y - 1.0) - bounds.w;
        float y = extra.x - row - 0.5;
        float4 line = float4(0.0);
        for (int i = 0; i < 4; i++) {
            float column = clamp(tap.x - 1.0 + float(i), 0.0, bounds.x - 1.0) - bounds.z;
            line += wx[i] * src.sample(src.transform(float2(column + 0.5, y)));
        }
        total += wy[j] * line;
    }
    return total;
}

// Batch B1-H (merge of S17b's hook 5 with B1-C's double-float positions): the position is computed as
// (cell, f) on both branches, as in B1-C. Without a lens (mode 0) the taps and the coverage use (cell, f)
// directly, so a render without lens corrections is the B1-C kernel's. With a lens (lens-df follow-up) the
// double-float lens displacements are added to (cell, f) by trShiftSplit: never one float32 position.
float4 trGeometryResample(sampler src, float4 m, float4 anchor, float4 frac, float4 bounds, float4 extra, float4 persp, float4 edges,
                          float4 mlo, float4 hlo,
                          float4 lensA, float4 lensN, float4 lensC, float4 lensD0, float4 lensD1, float4 lensR0, float4 lensR1,
                          float4 lensB0, float4 lensB1, float4 lensS,
                          float4 lensAL, float4 lensNL, float4 lensK, float4 lensDL0, float4 lensDL1, float4 lensRL0, float4 lensRL1,
                          float4 lensBL0, float4 lensBL1, destination dest) {
    float2 d = dest.coord();
    float2 q = float2(d.x, frac.z - d.y);
    float2 delta = q - anchor.xy;
    // [hook 4: perspective — S16b]
    float2 cell;
    float2 f;
    float den = 1.0;
    if (persp.w > 0.5) {
        if (extra.w > 0.5) {
            return float4(0.0);
        }
        // Double-float (batch B1-C): den = 1 + h . delta and n = M' . delta keep about 48 bits; the
        // quotient's correction is the exact remainder fma(-q, den, n) plus the low parts, divided
        // once more. The sample position is then within about 2e-7 px of the Float64 map, as on the
        // affine path, instead of an ulp of the offset. h and M' arrive as (persp.xy, hlo.xy) and (m, mlo).
        float2 d = trDotDF(persp.x, hlo.x, persp.y, hlo.y, delta.x, delta.y);
        float2 one = trTwoSum(1.0, d.x);
        den = one.x;
        float denLow = one.y + d.y;
        if (persp.z * den <= 1.0e-6) {
            return float4(0.0);
        }
        float2 nx = trDotDF(m.x, mlo.x, m.y, mlo.y, delta.x, delta.y);
        float2 ny = trDotDF(m.z, mlo.z, m.w, mlo.w, delta.x, delta.y);
        float2 q = float2(nx.x / den, ny.x / den);
        if (abs(q.x) > 1.0e7 || abs(q.y) > 1.0e7) {
            return float4(0.0);
        }
        float2 correction = float2(fma(-q.x, denLow, fma(-q.x, den, nx.x) + nx.y),
                                   fma(-q.y, denLow, fma(-q.y, den, ny.x) + ny.y)) / den;
        float2 qCell = floor(q);
        float2 rest = ((q - qCell) + correction) + frac.xy;
        float2 restCell = floor(rest);
        cell = qCell + restCell;
        f = rest - restCell;
    } else {
        // The affine matrix arrives split (GeometryKernelUniforms): m holds multiples of 2^-7 and delta is a
        // multiple of 1/2 below 2^13, so m . delta is exact in float32 (fused or not); mlo holds the
        // remainders (at most 2^-8 each). Only the small product and the additions below 4 round: the
        // sample position is within about 2e-7 px of the Float64 map instead of an ulp of |m . delta|.
        float2 high = float2(m.x * delta.x + m.y * delta.y, m.z * delta.x + m.w * delta.y);
        float2 highCell = floor(high);
        float2 rest = (high - highCell) + (float2(mlo.x * delta.x + mlo.y * delta.y, mlo.z * delta.x + mlo.w * delta.y) + frac.xy);
        float2 restCell = floor(rest);
        cell = highCell + restCell;
        f = rest - restCell;
    }
    // [hook 5: distortion and per-channel CA — S17b]
    int mode = int(lensN.w + 0.5);
    float4 total;
    float2 p;
    if (mode == 0) {
        total = trGeometryTapsSplit(src, cell, f, anchor, bounds, extra);
        p = anchor.zw + cell + f + 0.5;
    } else {
        // Lens-df: double-float positions relative to C and M (the split anchor terms plus the exact cell and f).
        float4 q0 = float4(trDFAddF(trDFAddF(float2(lensA.x, lensAL.x), cell.x), f.x), trDFAddF(trDFAddF(float2(lensA.y, lensAL.y), cell.y), f.y));
        float4 dm = float4(trDFAddF(trDFAddF(float2(lensA.z, lensAL.z), cell.x), f.x), trDFAddF(trDFAddF(float2(lensA.w, lensAL.w), cell.y), f.y));
        float4 dG = float4(0.0);
        float4 q1 = q0;
        if ((mode & 1) != 0) {
            float2 fm = trDFAdd(trDFMul(lensK.xy, trDFMul(dm.xy, dm.xy)), trDFMul(lensK.zw, trDFMul(dm.zw, dm.zw)));
            dG = trDFMul2(dm, fm);
            q1 = trDFAdd2(q0, dG);
        }
        float4 qg = q1;
        if ((mode & 2) != 0) {
            float4 n = float4(trDFMul(q1.xy, float2(lensN.x, lensNL.x)), trDFMul(q1.zw, float2(lensN.y, lensNL.y)));
            float4 dd = trLensDisplacement(q1, n, lensS, lensD0, lensD1, lensDL0, lensDL1, float2(lensC.z, lensNL.z));
            dG = trDFAdd2(dG, dd);
            qg = trDFAdd2(q1, dd);
        }
        float4 dR = dG;
        float4 dB = dG;
        if ((mode & 4) != 0) {
            float4 ng = float4(trDFMul(qg.xy, float2(lensN.x, lensNL.x)), trDFMul(qg.zw, float2(lensN.y, lensNL.y)));
            float2 sigma = float2(lensC.w, lensNL.w);
            dR = trDFAdd2(dG, trLensDisplacement(qg, ng, lensS, lensR0, lensR1, lensRL0, lensRL1, sigma));
            dB = trDFAdd2(dG, trLensDisplacement(qg, ng, lensS, lensB0, lensB1, lensBL0, lensBL1, sigma));
        }
        if ((mode & 8) != 0) {
            float4 e = trDFAdd2(dm, dG);
            float2 rho2 = trDFAdd(trDFMul(float2(lensR1.x, lensRL1.x), trDFMul(e.xy, e.xy)), trDFMul(float2(lensR1.y, lensRL1.y), trDFMul(e.zw, e.zw)));
            float2 fr = trDFAdd(float2(lensR0.x, lensRL0.x), trDFMul(float2(lensR0.y, lensRL0.y), rho2));
            float2 fb = trDFAdd(float2(lensR0.z, lensRL0.z), trDFMul(float2(lensR0.w, lensRL0.w), rho2));
            if (lensR1.z != 0.0 || lensR1.w != 0.0 || lensB0.x != 0.0 || lensB0.y != 0.0) {
                float4 tR = float4(lensR1.z, lensRL1.z, lensR1.w, lensRL1.w);
                float4 tB = float4(lensB0.x, lensBL0.x, lensB0.y, lensBL0.y);
                dR = trDFAdd2(dG, trDFAdd2(trDFMul2(e, fr), tR));
                dB = trDFAdd2(dG, trDFAdd2(trDFMul2(e, fb), tB));
            } else {
                dR = trDFAdd2(dG, trDFMul2(e, fr));
                dB = trDFAdd2(dG, trDFMul2(e, fb));
            }
        }
        float4 green = trShiftSplit(cell, f, dG);
        total = trGeometryTapsSplit(src, green.xy, green.zw, anchor, bounds, extra);
        if ((mode & 12) != 0) {
            float4 red = trShiftSplit(cell, f, dR);
            float4 blue = trShiftSplit(cell, f, dB);
            total.r = trGeometryTapsSplit(src, red.xy, red.zw, anchor, bounds, extra).r;
            total.b = trGeometryTapsSplit(src, blue.xy, blue.zw, anchor, bounds, extra).b;
        }
        p = anchor.zw + green.xy + green.zw + 0.5;
    }
    float alpha = 1.0;
    if (frac.w < 0.5) {
        if (mode > 0) {
            // S17b: the green position's distance to the source edges over the plan's lens edge scales.
            float dx = min(p.x, bounds.x - p.x) / extra.y;
            float dy = min(p.y, bounds.y - p.y) / extra.z;
            alpha = clamp(0.5 + min(dx, dy), 0.0, 1.0);
        } else if (persp.w > 0.5) {
            // S16b: exact distances (output pixels) to the preimages of the four source edges.
            float dl = den * p.x / edges.x;
            float dr = den * (bounds.x - p.x) / edges.y;
            float dt = den * p.y / edges.z;
            float db = den * (bounds.y - p.y) / edges.w;
            alpha = clamp(0.5 + min(min(dl, dr), min(dt, db)), 0.0, 1.0);
        } else {
            float dx = min(p.x, bounds.x - p.x) / extra.y;
            float dy = min(p.y, bounds.y - p.y) / extra.z;
            alpha = clamp(0.5 + min(dx, dy), 0.0, 1.0);
        }
    }
    return float4(total.rgb, alpha);
}

// The final output compose (S16 brief section 2 step 7; C16-5; ADR-054.3: fill white): opaque
// out = a * rgb + (1 - a) * fill, with a from the geometry node's output (`coverage`) and rgb from
// the stages after it (vignette, grain, the J overlay or an Option map). fill is linear working RGB.
float4 trComposeFill(sample_t color, sample_t coverage, float4 fill) {
    float a = coverage.a;
    return float4(a * color.rgb + (1.0 - a) * fill.rgb, 1.0);
}

// Statistics (histogram): premultiplied (a * rgb, a), so readbacks can weight pixels by coverage.
float4 trCoveragePremultiply(sample_t color, sample_t coverage) {
    float a = coverage.a;
    return float4(a * color.rgb, a);
}
// ===== S16 geometry (OP-CROP-GEOM-1) — end ================================================

}
}

// S13: the detail kernels (the shared local filter, sharpening and its diagnostic fields) live in
// their own source file, compiled in this translation unit.
#include "TRDetailKernels.ci.metal"

// S14: the detail-band kernels (Clarity and Texture), after the detail kernels whose helpers they use.
#include "TRDetailBandKernels.ci.metal"

// ADR-095: the detail-band kernels version 2 (OP-DETAIL-BAND-2, the local-Laplacian pyramid), after
// version 1's file.
#include "TRDetailBandV2Kernels.ci.metal"

// S10: the color kernels (their own source file, the same translation unit and .air).
#include "TRColorKernels.ci.metal"

// S11: the tone curve kernel trToneCurve (its own source file, the same translation unit and .air).
#include "TRCurveKernels.ci.metal"
// S12: the color grading kernel (after the color kernels: it uses their Oklab helpers).
#include "TRGradeKernels.ci.metal"

// S15: the effects kernels trVignette and trGrainApply. After the color
// kernels: they use the Oklab helpers of that file.
#include "TREffectsKernels.ci.metal"

// S17b: the lens vignetting gain trLensVignette (graph v3 lensVignette slot). Hook 5 of the
// geometry resample (lens distortion, lateral CA) is in the S16 section above.
#include "TROpticsKernels.ci.metal"

// S18a: the camera look kernel trCameraLook (graph v3 cameraLook slot; OP-LOOK-1 v1). After the
// curve kernels: it uses their TR-C helpers.
#include "TRLookKernels.ci.metal"
// S17d: the defringe kernels trDefringeEdge, trDefringeMaximum and trDefringe (graph v3 defringe
// slot; a candidate operator until E-DF). Last: they use the packed-plane helpers of the detail
// kernels and the Oklab helpers of the color kernels.
#include "TRDefringeKernels.ci.metal"
// ADR-140 (graph-v3 process bump 1): the scene-stage kernels (VG-1, packet P3c) and the tone curve version 2
// kernel (V5-PC, packet P4).
#include "TRSceneKernels.ci.metal"
#include "TRCurveV2Kernels.ci.metal"
// ADR-144 (graph-v3 process bump 2): presence version 2 (vibrance v2, packet P2), basicTone version 2's T10
// Whites/Blacks (packet P3) and grain version 5's gain (packet P4). Scaffold placeholders until their packets land.
#include "TRPresenceV2Kernels.ci.metal"
#include "TRToneT10Kernels.ci.metal"
#include "TRGrainV5Kernels.ci.metal"
