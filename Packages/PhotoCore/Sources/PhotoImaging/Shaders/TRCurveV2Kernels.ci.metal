// PhotoImaging tone curve version 2 kernel (ADR-140; ADR-120 item 9: V5-PC point curves; plan §3.3):
// `trToneCurveV2`. Compiled in the same translation unit as TRKernels.ci.metal, which includes this file after
// TRCurveKernels.ci.metal, so version 1's TR-C and parametric helpers (trCurveEncode, trCurveDecode,
// trCurveParametric) are reused unchanged for the version-1 parametric stage. `trToneCurve` stays byte-unchanged.
//
// A GENERAL kernel (it reads four lookup tables through samplers), still pointwise: the source is read only at
// the destination pixel, so its region of interest is the destination rectangle and tiles need no halo.
//
// No number of the operator is typed here: the matrices, the sRGB constants, the table size and the composite
// floor arrive as uniforms from the CPU reference (PhotoDomain's CurveV2Domain, PhotoImaging's CurveLUTV2 and
// ToneCurveV2Operator), so the two sides cannot disagree. Float32 math, compiled without fast math.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// sRGB (published slope 12.92), linear -> encoded, for v in [0, 1].
//   a = (linear limit, slope, decode limit, 1 / gamma), b = (scale, offset, gamma, 0)
float trCurveV2Encode(float v, float4 a, float4 b) {
    return v <= a.x ? a.y * v : b.x * pow(max(v, 1e-12), a.w) - b.y;
}

// sRGB, encoded -> linear.
float trCurveV2Decode(float e, float4 a, float4 b) {
    return e <= a.z ? e / a.y : pow((max(e, 0.0) + b.y) / b.x, b.z);
}

// One version-2 table at an encoded value e in [0, 1]: position e * last, linear interpolation between two
// samples (np.interp on the frozen 4,081-sample table). Texel i holds sample i / 255 as (hi, lo, 0, 1), hi exact
// in half precision, so a half-float copy of the table keeps the sample to about 1e-7.
float trCurveV2Lookup(sampler table, float last, float e) {
    float position = clamp(e, 0.0, 1.0) * last;
    float index = min(floor(position), last - 1.0);
    float t = position - index;
    float4 lower = table.sample(table.transform(float2(index + 0.5, 0.5)));
    float4 upper = table.sample(table.transform(float2(index + 1.5, 0.5)));
    float v0 = lower.r + lower.g;
    float v1 = upper.r + upper.g;
    return v0 + (v1 - v0) * t;
}

// toneCurve version 2. Mirrors ToneCurveV2Operator.applyTables (the float32 emulation) statement for statement.
//   tableC, tableR, tableG, tableB: the composite (master) and channel tables (an absent curve's is never read)
//   stages = (composite present, red, green, blue), each 0 or 1
//   flags = (parametric stage present, point stage present, table size - 1, composite floor on the [0, 1] axis)
//   regionLower, regionUpper, regionFrequency, regionAmount, trcA, trcB: version 1's parametric stage, unchanged
//   toPP0..2, fromPP0..2: linear Rec.2020 -> linear ProPhoto and back, rows (xyz)
//   srgbA, srgbB: the sRGB constants (see trCurveV2Encode)
// 1. The parametric stage when present: per channel, E_TR-C, the parametric curve, D_TR-C (version 1's math).
// 2. The point stage when present: ProPhoto, clip [0, 1], encode; the composite curve hue-preserving (max and min
//    through it, every channel at f(min) + (f(max) - f(min)) (x - min) / max(max - min, floor)); then the channel
//    curves (order O1); clip [0, 1], decode, back to Rec.2020. Alpha passes through.
float4 trToneCurveV2(sampler src, sampler tableC, sampler tableR, sampler tableG, sampler tableB,
                     float4 stages, float4 flags,
                     float4 regionLower, float4 regionUpper, float4 regionFrequency, float4 regionAmount,
                     float4 trcA, float4 trcB,
                     float4 toPP0, float4 toPP1, float4 toPP2, float4 fromPP0, float4 fromPP1, float4 fromPP2,
                     float4 srgbA, float4 srgbB) {
    float4 s = src.sample(src.coord());
    float3 x = s.rgb;
    if (flags.x > 0.5) {
        x.r = trCurveDecode(trCurveParametric(trCurveEncode(x.r, trcA, trcB), regionLower, regionUpper, regionFrequency, regionAmount), trcA, trcB);
        x.g = trCurveDecode(trCurveParametric(trCurveEncode(x.g, trcA, trcB), regionLower, regionUpper, regionFrequency, regionAmount), trcA, trcB);
        x.b = trCurveDecode(trCurveParametric(trCurveEncode(x.b, trcA, trcB), regionLower, regionUpper, regionFrequency, regionAmount), trcA, trcB);
    }
    if (flags.y < 0.5) {
        return float4(x, s.a);
    }
    float3 p = float3(dot(toPP0.xyz, x), dot(toPP1.xyz, x), dot(toPP2.xyz, x));
    float3 e = float3(trCurveV2Encode(clamp(p.r, 0.0, 1.0), srgbA, srgbB),
                      trCurveV2Encode(clamp(p.g, 0.0, 1.0), srgbA, srgbB),
                      trCurveV2Encode(clamp(p.b, 0.0, 1.0), srgbA, srgbB));
    float last = flags.z;
    if (stages.x > 0.5) {
        float high = max(e.r, max(e.g, e.b));
        float low = min(e.r, min(e.g, e.b));
        float fHigh = trCurveV2Lookup(tableC, last, high);
        float fLow = trCurveV2Lookup(tableC, last, low);
        float span = max(high - low, flags.w);
        e = fLow + (fHigh - fLow) * (e - low) / span;
    }
    if (stages.y > 0.5) {
        e.r = trCurveV2Lookup(tableR, last, e.r);
    }
    if (stages.z > 0.5) {
        e.g = trCurveV2Lookup(tableG, last, e.g);
    }
    if (stages.w > 0.5) {
        e.b = trCurveV2Lookup(tableB, last, e.b);
    }
    float3 q = float3(trCurveV2Decode(clamp(e.r, 0.0, 1.0), srgbA, srgbB),
                      trCurveV2Decode(clamp(e.g, 0.0, 1.0), srgbA, srgbB),
                      trCurveV2Decode(clamp(e.b, 0.0, 1.0), srgbA, srgbB));
    float3 out = float3(dot(fromPP0.xyz, q), dot(fromPP1.xyz, q), dot(fromPP2.xyz, q));
    return float4(out, s.a);
}

}
}
