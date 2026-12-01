// PhotoImaging basicTone version 2 kernel (ADR-144; T10 Whites and Blacks, PLAN §3.2): `trBasicToneT10`. Compiled in
// the same translation unit as TRKernels.ci.metal, which includes this file after the ADR-140 kernels. `trBasicTone`
// stays byte-unchanged (version 2 runs it first for Highlights, Shadows and Contrast with Whites and Blacks zeroed).
//
// A GENERAL kernel (it reads the T10 offset table through a sampler), still pointwise: the source is read only at the
// destination pixel, so its region of interest is the destination rectangle and the table's is the whole table.
//
// Mirrors BasicToneT10 (Operators/BasicToneT10.swift) in Float32 (the CPU reference is Float64, the lab's
// fit10wb.T10), statement for statement except the P-hue form (see trT10Stage: the same value, rearranged against
// cancellation). No number of the operator is typed here: every constant arrives as a uniform or a table texel (ln 2
// and the series coefficients of trT10ExpM1 are mathematical constants).
//   src:            the working image (linear Rec.2020)
//   offsets:        the T10 lookup image, 220 x 2 texels (one row per control), each (hi, lo, 0, 1) with
//                   offset = hi + lo (hi exact in half precision; manual two-texel lerp as trCurveV2Lookup; no half
//                   table): the offset m_s - CEN of the current slider value at bin centre CEN_i
//   toPP0..2:       linear Rec.2020 -> linear ProPhoto (P = inv(M_P) * M2020_XYZ50, M_P the golden ICC matrix), rows
//   fromPP0..2:     its inverse, rows
//   yRow:           (M_P row 1, F-ID floor 2^-12): Y = yRow.xyz . x in the ProPhoto domain
//   whites, blacks: (present 0/1, colour model: 0 P-hue, 1 Y-ratio, 2 P-RGB, anchor a in log2 units, table row y
//                   coordinate at the texel centre); a slider at 0 is absent (present 0)
//   axis:           (first bin centre CEN_0, bin width, last bin index, positive floor 1e-12)
// Order: Whites (a = the anchor) then Blacks (a = 0). Alpha passes through. Loaded at
// PhotoImagingKernels.rgbHandoffFormat (ADR-143). Float32 math, compiled without fast math.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// np.interp(u, CEN, off): linear between the two bin centres around u, the end offsets outside [CEN_0, CEN_last].
float trT10Offset(sampler offsets, float row, float4 axis, float u) {
    float position = clamp((u - axis.x) / axis.y, 0.0, axis.z);
    float index = min(floor(position), axis.z - 1.0);
    float t = position - index;
    float4 lower = offsets.sample(offsets.transform(float2(index + 0.5, row)));
    float4 upper = offsets.sample(offsets.transform(float2(index + 1.5, row)));
    float v0 = lower.r + lower.g;
    float v1 = upper.r + upper.g;
    return v0 + (v1 - v0) * t;
}

// The gain F(v) / v = 2^off(log2 v - a), v > 0.
float trT10Gain(sampler offsets, float4 stage, float4 axis, float v) {
    return exp2(trT10Offset(offsets, stage.w, axis, log2(v) - stage.z));
}

// F(v) for the per-channel models: v > 0 ? F(max(v, floor)) : v.
float trT10Map(sampler offsets, float4 stage, float4 axis, float v) {
    if (v > 0.0) {
        float w = max(v, axis.w);
        return w * trT10Gain(offsets, stage, axis, w);
    }
    return v;
}

// 2^off - 1 without cancellation near 0 (a Taylor series of e^y - 1, y = off ln 2, for |y| < 0.03; truncation below
// 1e-11 relative): the P-hue form below adds these deltas to the input, so a slider near 0 keeps its precision.
float trT10ExpM1(float off) {
    float y = off * 0.693147180559945;
    if (fabs(y) < 0.03) {
        return y * (1.0 + y * (0.5 + y * (0.166666667 + y * (0.0416666667 + y * 0.00833333333))));
    }
    return exp2(off) - 1.0;
}

// F(v) - v for the P-hue extremes: 0 for v <= 0 (passed through), else F(max(v, floor)) - v.
float trT10Delta(sampler offsets, float4 stage, float4 axis, float v) {
    if (v <= 0.0) {
        return 0.0;
    }
    float w = max(v, axis.w);
    float off = trT10Offset(offsets, stage.w, axis, log2(w) - stage.z);
    return v >= axis.w ? v * trT10ExpM1(off) : w * exp2(off) - v;
}

// One T10 stage on linear ProPhoto f.
float3 trT10Stage(float3 f, sampler offsets, float4 stage, float4 yRow, float4 axis) {
    if (stage.y < 0.5) {
        // P-hue: max and min through F, every channel at its position between them. The CPU reference's
        // F(min) + t (F(max) - F(min)) is evaluated as f + (1 - t)(F(min) - min) + t (F(max) - max) (the same value:
        // f = min + t (max - min)), so a channel made by cancellation (a zero channel between a negative minimum and a
        // positive maximum) keeps Float32 relative precision.
        float high = max(f.r, max(f.g, f.b));
        float low = min(f.r, min(f.g, f.b));
        float span = max(high - low, axis.w);
        float3 t = high > low ? (f - low) / span : float3(0.0);
        float3 u = high > low ? (high - f) / span : float3(1.0);
        float dHigh = trT10Delta(offsets, stage, axis, high);
        float dLow = trT10Delta(offsets, stage, axis, low);
        return f + u * dLow + t * dHigh;
    }
    if (stage.y < 1.5) {
        // Y-ratio with F-ID: the gain of Y_f = max(Y, 2^-12) on every channel (negative ones included).
        float y = dot(yRow.xyz, f);
        float yf = max(y, yRow.w);
        return f * trT10Gain(offsets, stage, axis, yf);
    }
    // P-RGB: each positive channel through F, the others unchanged.
    return float3(trT10Map(offsets, stage, axis, f.r), trT10Map(offsets, stage, axis, f.g), trT10Map(offsets, stage, axis, f.b));
}

float4 trBasicToneT10(sampler src, sampler offsets,
                      float4 toPP0, float4 toPP1, float4 toPP2,
                      float4 fromPP0, float4 fromPP1, float4 fromPP2,
                      float4 yRow, float4 whites, float4 blacks, float4 axis) {
    float4 s = src.sample(src.coord());
    float3 x = float3(dot(toPP0.xyz, s.rgb), dot(toPP1.xyz, s.rgb), dot(toPP2.xyz, s.rgb));
    if (whites.x > 0.5) {
        x = trT10Stage(x, offsets, whites, yRow, axis);
    }
    if (blacks.x > 0.5) {
        x = trT10Stage(x, offsets, blacks, yRow, axis);
    }
    float3 out = float3(dot(fromPP0.xyz, x), dot(fromPP1.xyz, x), dot(fromPP2.xyz, x));
    return float4(out, s.a);
}

}
}
