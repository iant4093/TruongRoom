// PhotoImaging effects kernels (S15): OP-VIGNETTE-PC-1 (post-crop vignette, Highlight Priority)
// and OP-GRAIN-1 (grain on Oklab L); ADR-103 adds grain version 4 (trGrainApplyV4). Core Image kernels in their own source file, compiled in the
// same translation unit as TRKernels.ci.metal (which includes this file after
// TRColorKernels.ci.metal, whose trOklabFromRGB / trOklabToRGB / trSmooth this file uses), so
// Scripts/compile-metal.sh still builds one .air and one PhotoImaging.metallib.
//
// No number of the operator sheets is typed here: every constant arrives as a uniform from the
// CPU reference (Operators/PostCropVignette.swift, Operators/Grain.swift), which owns them.
//
// Precision contract (S10-S15 operator sheets 0.11): float32 math; GPU against the Float64 CPU
// reference within 1e-3 EV (vignette, a log-domain gain) and 2e-4 in Oklab L (grain), plus one
// half-precision ulp on the stored channel. Alpha passes through; nothing is clamped.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// OP-VIGNETTE-PC-1 version 1 (operator sheet 6.1; C-17). Mirrors VignetteOperator.
//   geometry = (originX - minX, 2/Wo, originY + maxY, 2/Ho)
//              X = x + g.x, Y = g.z - y: the output-frame pixel center, exact in float32 (half-integers
//              below 2^23), so a region and the whole frame compute the same u, v for the same pixel;
//              u = X g.y - 1, v = Y g.w - 1: [-1, 1] across the whole output frame (the crop)
//   shape    = (round scale u, round scale v, p, 1/p)       r = (|u su|^p + |v sv|^p)^(1/p)
//   falloff  = (m - f/2, 1/f, A in EV, highlights/100)      e = S((r - (m - f/2)) / f)
//   tone     = (highlight start, 1/highlight span, log2(0.18), F)
//   luma     = (0.2627, 0.6780, 0.0593, 0)
// For A < 0: A_eff = A (1 - (highlights/100) S((L - start) / span)), L = log2(max(Y, F)) - log2(0.18)
// of the stage input; for A >= 0: A_eff = A. RGB' = RGB 2^(A_eff e): one factor for the three
// channels (ratio preserving; signs kept).
float4 trVignette(sample_t s, float4 geometry, float4 shape, float4 falloff, float4 tone, float4 luma, destination dest) {
    float2 d = dest.coord();
    float u = abs(((d.x + geometry.x) * geometry.y - 1.0) * shape.x);
    float v = abs(((geometry.z - d.y) * geometry.w - 1.0) * shape.y);
    float r = pow(pow(u, shape.z) + pow(v, shape.z), shape.w);
    float e = trSmooth((r - falloff.x) * falloff.y);
    float strength = falloff.z;
    if (strength < 0.0) {
        float y = dot(luma.xyz, s.rgb);
        float l = log2(max(y, tone.w)) - tone.z;
        strength = strength * (1.0 - falloff.w * trSmooth((l - tone.x) * tone.y));
    }
    return float4(s.rgb * exp2(strength * e), s.a);
}

// OP-GRAIN-1 version 1 (operator sheet 6.2; C-31). Mirrors GrainOperator.
//   f: the field image, F_c in its first channel (CPU-generated from the stored seed, cached)
//   p = (0.04 amount/100, bump center, bump width, 0)
//   L' = L + p.x (1 - S(|L - center| / width)) F_c;  a, b unchanged
float4 trGrainApply(sample_t s, sample_t f, float4 p) {
    float3 lab = trOklabFromRGB(s.rgb);
    float bump = 1.0 - trSmooth(abs(lab.x - p.y) / p.z);
    return float4(trOklabToRGB(float3(lab.x + p.x * bump * f.r, lab.yz)), s.a);
}

// grain version 4 (ADR-103; E-FX card 3 arm G4). Mirrors GrainOperatorV4.
//   f: the field image, the UNBOUNDED F in its first channel (GrainFieldV4GPU: pixel-aligned lattice, generated per
//      region on the GPU from absolute coordinates); F_c = bound·tanh(F/bound) here
//   p = (a, 1/gamma, gamma, Y floor 1e-12); luma = (the D50 Y row of linear Rec.2020, bound 4)
//   V = max(Y, 0)^(1/gamma);  Y' = max(V + a F_c, 0)^gamma
//   RGB' = RGB Y'/Y where Y > floor, else RGB + (Y' - max(Y, 0)) (a neutral offset); alpha unchanged
// Precision contract (E-FX card 1 L-PREC): within 2e-4 of the Float64 reference in V, plus one ulp of
// the stored channel.
float4 trGrainApplyV4(sample_t s, sample_t f, float4 p, float4 luma) {
    float y = dot(luma.xyz, s.rgb);
    float clamped = max(y, 0.0);
    float bounded = luma.w * tanh(f.r / luma.w);
    float shifted = pow(max(pow(clamped, p.y) + p.x * bounded, 0.0), p.z);
    float3 rgb = y > p.w ? s.rgb * (shifted / y) : s.rgb + (shifted - clamped);
    return float4(rgb, s.a);
}

}
}
