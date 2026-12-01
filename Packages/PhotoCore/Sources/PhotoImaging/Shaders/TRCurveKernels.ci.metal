// PhotoImaging tone curve kernel (S11): OP-CURVE-PARAM-1 and OP-CURVE-1 (S10-S15 operator sheets
// 0.5, 2.1, 2.2; ADR-060 item 4). A Core Image kernel in its own source file, compiled in the same
// translation unit as TRKernels.ci.metal (which includes this file), so Scripts/compile-metal.sh
// still builds one .air and one PhotoImaging.metallib.
//
// trToneCurve is a GENERAL kernel (it reads lookup tables through samplers), unlike the color
// kernels of S04-S10. It is still pointwise: the source is read only at the destination pixel, so
// its region of interest is the destination rectangle and tiles need no halo.
//
// No number of the operator sheets is typed here: the transfer's constants and the table size
// arrive as uniforms from the CPU reference (PhotoDomain's TransferTRC, PhotoImaging's CurveLUT),
// so the two sides cannot disagree.
//
// Precision contract (operator sheets 0.11, 2.1): float32 math. The parametric curve is evaluated
// analytically from per-region uniforms (orchestrator ruling on S11, 2026-10-02: never composed
// into the master table, which missed the curve by 6.7e-4 at a steepened one-unit step). Each
// point curve is, inside [0, 1], a linear interpolation in its own 16,384-entry table baked on
// the CPU from the Float64 curve (T-LUT: within 2e-4 of that curve in the encoded domain); outside
// it is the curve's linear extension, evaluated analytically. The kernels are compiled without
// fast math, so cos is Metal's precise one. Alpha passes through; nothing is clamped (negative
// channels and headroom flow on).
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// TR-C, linear -> encoded. a = (toe slope k, linear break, encoded break, table size - 1),
// b = (scale 1.055, offset 0.055, gamma 2.4, 1 / gamma). A negative value continues the toe.
float trCurveEncode(float v, float4 a, float4 b) {
    return v <= a.y ? a.x * v : b.x * pow(v, b.w) - b.y;
}

// TR-C, encoded -> linear.
float trCurveDecode(float e, float4 a, float4 b) {
    return e <= a.z ? e / a.x : pow((e + b.y) / b.x, b.z);
}

// One baked curve at an encoded value x.
//   ends = (f(0), f'(0), f(1), f'(1)); last = table size - 1.
// The table is a (size x 1) image; texel i holds entry i as (hi, lo, 0, 1) with hi + lo = the
// float32 entry and hi exactly representable in half precision, so the entry survives a
// half-float copy of the table (the preview context's working format) to about 1e-7.
float trCurveLookup(sampler table, float4 ends, float last, float x) {
    if (x <= 0.0) {
        return ends.x + ends.y * x;
    }
    if (x >= 1.0) {
        return ends.z + ends.w * (x - 1.0);
    }
    float position = x * last;
    float index = min(floor(position), last - 1.0);
    float t = position - index;
    float4 lower = table.sample(table.transform(float2(index + 0.5, 0.5)));
    float4 upper = table.sample(table.transform(float2(index + 1.5, 0.5)));
    float v0 = lower.r + lower.g;
    float v1 = upper.r + upper.g;
    return v0 + (v1 - v0) * t;
}

// One region's bump of the parametric curve at x: amount * (1 - cos(frequency * (x - lower)))
// strictly inside (lower, upper), else 0. amount = (v / 100) * kappa * width / 2 and frequency =
// 2 pi / width arrive as uniforms; a region whose amount is 0 is never evaluated.
float trCurveBump(float x, float lower, float upper, float frequency, float amount) {
    if (amount == 0.0 || x <= lower || x >= upper) {
        return 0.0;
    }
    return amount * (1.0 - cos(frequency * (x - lower)));
}

// The parametric curve at an encoded value x (identity outside (0, 1)): the four bumps summed in
// the order shadows, darks, lights, highlights, then added to x. Mirrors
// ToneCurveOperator.parametric.
float trCurveParametric(float x, float4 lower, float4 upper, float4 frequency, float4 amount) {
    if (x <= 0.0 || x >= 1.0) {
        return x;
    }
    float delta = 0.0;
    delta += trCurveBump(x, lower.x, upper.x, frequency.x, amount.x);
    delta += trCurveBump(x, lower.y, upper.y, frequency.y, amount.y);
    delta += trCurveBump(x, lower.z, upper.z, frequency.z, amount.z);
    delta += trCurveBump(x, lower.w, upper.w, frequency.w, amount.w);
    return x + delta;
}

// One channel's encoded value through the stages that are present: the parametric curve
// (analytic), the master table, the channel's table.
float trCurveStages(float e, bool regions, bool master, bool channel, sampler tableM, float4 endsM, sampler tableC,
                    float4 endsC, float4 lower, float4 upper, float4 frequency, float4 amount, float last) {
    if (regions) {
        e = trCurveParametric(e, lower, upper, frequency, amount);
    }
    if (master) {
        e = trCurveLookup(tableM, endsM, last, e);
    }
    if (channel) {
        e = trCurveLookup(tableC, endsC, last, e);
    }
    return e;
}

// toneCurve version 1. Mirrors ToneCurveOperator.applyTables (the float32 emulation) statement
// for statement.
//   tableM, tableR, tableG, tableB: the master and channel point curves (one table each)
//   endsM, endsR, endsG, endsB: (f(0), f'(0), f(1), f'(1)) of each table's curve
//   stages = (master curve present, red, green, blue), each 0 or 1
//   regionLower, regionUpper, regionFrequency, regionAmount: the parametric curve, one component
//     per region (shadows, darks, lights, highlights); all amounts 0 when it is no stage
//   trcA, trcB: the transfer's constants (see trCurveEncode)
// Per channel: e = E(v); the parametric curve when present; the master curve when present; the
// channel's curve when present; D(e). At most two table lookups per channel. A channel with no
// stage is returned unchanged, bit for bit (an identity table is never read).
float4 trToneCurve(sampler src, sampler tableM, sampler tableR, sampler tableG, sampler tableB,
                   float4 endsM, float4 endsR, float4 endsG, float4 endsB, float4 stages,
                   float4 regionLower, float4 regionUpper, float4 regionFrequency, float4 regionAmount,
                   float4 trcA, float4 trcB) {
    float4 s = src.sample(src.coord());
    float3 result = s.rgb;
    bool regions = any(regionAmount != 0.0);
    bool master = stages.x > 0.5;
    bool shared = regions || master;
    if (shared || stages.y > 0.5) {
        float e = trCurveStages(trCurveEncode(s.r, trcA, trcB), regions, master, stages.y > 0.5, tableM, endsM, tableR, endsR,
                                regionLower, regionUpper, regionFrequency, regionAmount, trcA.w);
        result.r = trCurveDecode(e, trcA, trcB);
    }
    if (shared || stages.z > 0.5) {
        float e = trCurveStages(trCurveEncode(s.g, trcA, trcB), regions, master, stages.z > 0.5, tableM, endsM, tableG, endsG,
                                regionLower, regionUpper, regionFrequency, regionAmount, trcA.w);
        result.g = trCurveDecode(e, trcA, trcB);
    }
    if (shared || stages.w > 0.5) {
        float e = trCurveStages(trCurveEncode(s.b, trcA, trcB), regions, master, stages.w > 0.5, tableM, endsM, tableB, endsB,
                                regionLower, regionUpper, regionFrequency, regionAmount, trcA.w);
        result.b = trCurveDecode(e, trcA, trcB);
    }
    return float4(result, s.a);
}

}
}
