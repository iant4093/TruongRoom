// PhotoImaging color grading kernel (S12): OP-GRADE-1 version 1. A Core Image kernel in its own
// source file, compiled in the same translation unit as TRKernels.ci.metal (which includes
// TRColorKernels.ci.metal first, then this file), so Scripts/compile-metal.sh still builds one
// .air and one PhotoImaging.metallib.
//
// It uses trOklabFromRGB, trOklabToRGB and trSmooth of TRColorKernels.ci.metal and the constants of
// TRColorConstants.generated.h (written at build time from Shaders/TRColorConstants.table, the same
// table that generates the Swift constants of the CPU reference). No number of the operator sheet
// is typed here; everything that depends on the recipe arrives as a uniform, resolved in Float64 by
// ColorGradeOperator (PhotoImaging/Operators/ColorGrade.swift): the Lightroom hue -> Oklab hue map
// runs on the CPU only.
//
// Precision contract (S10-S15 operator sheets 0.11): float32 math; GPU against the Float64 CPU
// reference within 2e-4 in each Oklab coordinate (T-OK), plus one half-precision ulp on the stored
// channel. Alpha passes through; nothing is clamped (negative channels and headroom flow on).

extern "C" {
namespace coreimage {

// OP-GRADE-1 version 1 (operator sheet 3; C-11 ... C-14). Mirrors ColorGradeOperator.apply.
//   tone = (m, h, hLum, 0)     m: tonal pivot (Balance); h: half width of the chroma weights
//                              (Blending); hLum: half width of the luminance weights (fixed)
//   c0   = (oS.a, oS.b, oM.a, oM.b)   chroma offsets at weight 1: shadows, midtones
//   c1   = (oH.a, oH.b, oG.a, oG.b)   highlights, global
//   lum  = (lS, lM, lH, lG)           lightness offsets at weight 1
// With L the Oklab lightness of the input:
//   w_S = 1 - S((L - m + beta) / h), w_H = S((L - m - beta) / h), w_M = 1 - w_S - w_H
//   (da, db) = S(L / black width) * (w_S oS + w_M oM + w_H oH + oG)      black stays black
//   L' = L + u_S lS + u_M lM + u_H lH + lG      u: the same weights with hLum in place of h
float4 trColorGrade(sample_t s, float4 tone, float4 c0, float4 c1, float4 lum) {
    float3 lab = trOklabFromRGB(s.rgb);
    float low = lab.x - tone.x + TR_GRADE_TONE_BETA;
    float high = lab.x - tone.x - TR_GRADE_TONE_BETA;
    float wShadows = 1.0 - trSmooth(low / tone.y);
    float wHighlights = trSmooth(high / tone.y);
    float wMidtones = 1.0 - wShadows - wHighlights;
    float protection = trSmooth(lab.x / TR_GRADE_BLACK_WIDTH);
    float2 offset = protection * (wShadows * c0.xy + wMidtones * c0.zw + wHighlights * c1.xy + c1.zw);
    float uShadows = 1.0 - trSmooth(low / tone.z);
    float uHighlights = trSmooth(high / tone.z);
    float uMidtones = 1.0 - uShadows - uHighlights;
    float lightness = lab.x + uShadows * lum.x + uMidtones * lum.y + uHighlights * lum.z + lum.w;
    return float4(trOklabToRGB(float3(lightness, lab.yz + offset)), s.a);
}

}
}
