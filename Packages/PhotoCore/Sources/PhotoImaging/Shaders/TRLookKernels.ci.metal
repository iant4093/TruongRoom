// PhotoImaging camera look kernel (S18a): OP-LOOK-1 v1 (S18 operator sheet section 1). A Core
// Image kernel in its own source file, compiled in the same translation unit as TRKernels.ci.metal
// (which includes this file after TRCurveKernels.ci.metal, whose TR-C helpers it uses), so
// Scripts/compile-metal.sh still builds one .air and one PhotoImaging.metallib.
//
// trCameraLook is a GENERAL kernel (it reads its tables through samplers). It is pointwise: the
// source is read only at the destination pixel, so its region of interest is the destination
// rectangle and tiles need no halo.
//
// No number of the operator sheet is typed here: the matrix, the transfer's constants, the table
// sizes, the luminance weights and the floor arrive as uniforms from the CPU reference
// (PhotoDomain's TransferTRC and CameraLookEvaluator), so the two sides cannot disagree.
//
// Precision contract (operator sheet section 1): float32 math. Both tables are float32 data; each
// texel is stored as (hi, lo) with hi exactly representable in half precision and hi + lo the
// float32 value, so a table that Core Image copies into a half-float intermediate still yields the
// value to about 1e-7 (the S11 table convention). The kernel fetches texel centers and interpolates
// itself: two fetches per channel for the tone table, four nodes for the tetrahedron. Hardware
// filtering is never used. Compiled without fast math. Alpha passes through; nothing is clamped
// (negative channels and values above 1 flow on: the tone table continues with slope 1 and the
// residual of the clamped point is added).
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// The tone table with its extension at an encoded value e. The table is a (size x 1) image; texel
// i holds sample i as (hi, lo, 0, 1). Inside [0, 1] it is piecewise linear between the samples;
// outside, T(clamp(e)) + (e - clamp(e)). last = table size - 1.
float trLookTone(sampler table, float last, float e) {
    float c = clamp(e, 0.0, 1.0);
    float position = c * last;
    float index = min(floor(position), last - 1.0);
    float t = position - index;
    float4 lower = table.sample(table.transform(float2(index + 0.5, 0.5)));
    float4 upper = table.sample(table.transform(float2(index + 1.5, 0.5)));
    float v0 = lower.r + lower.g;
    float v1 = upper.r + upper.g;
    return v0 * (1.0 - t) + v1 * t + (e - c);
}

// One residual node (dR, dG, dB) at integer node coordinates (r, g, b). The two images hold the
// hi and the lo parts; each is (N*N) x (2N) texels with x = g*N + b and the node row r stored at
// BOTH image rows r and 2N - 1 - r, so the fetch at y = r + 0.5 reads node row r whichever way
// the bitmap's rows map to Core Image's y axis.
float3 trLookNode(sampler hi, sampler lo, float n, float3 node) {
    float2 p = float2(node.y * n + node.z + 0.5, node.x + 0.5);
    return hi.sample(hi.transform(p)).rgb + lo.sample(lo.transform(p)).rgb;
}

// Tetrahedral interpolation of the N^3 residual table at q in the unit cube (already clamped).
// The six tetrahedra are chosen by the sort order of the fractional coordinates, ties resolved
// r >= g >= b first, exactly as CameraLookEvaluator.residual: c000 + x (ca - c000) + y (cb - ca)
// + z (c111 - cb), with (x, y, z) the fractions in descending order and ca, cb the two middle
// corners. On the neutral diagonal only c000 and c111 carry weight.
float3 trLookResidual(sampler hi, sampler lo, float n, float3 q) {
    float3 scaled = q * (n - 1.0);
    float3 base = min(floor(scaled), float3(n - 2.0));
    float3 f = scaled - base;
    float3 cornerA;
    float3 cornerB;
    float x;
    float y;
    float z;
    if (f.r >= f.g) {
        if (f.g >= f.b) {
            cornerA = float3(1.0, 0.0, 0.0); cornerB = float3(1.0, 1.0, 0.0); x = f.r; y = f.g; z = f.b;
        } else if (f.r >= f.b) {
            cornerA = float3(1.0, 0.0, 0.0); cornerB = float3(1.0, 0.0, 1.0); x = f.r; y = f.b; z = f.g;
        } else {
            cornerA = float3(0.0, 0.0, 1.0); cornerB = float3(1.0, 0.0, 1.0); x = f.b; y = f.r; z = f.g;
        }
    } else {
        if (f.b >= f.g) {
            cornerA = float3(0.0, 0.0, 1.0); cornerB = float3(0.0, 1.0, 1.0); x = f.b; y = f.g; z = f.r;
        } else if (f.b >= f.r) {
            cornerA = float3(0.0, 1.0, 0.0); cornerB = float3(0.0, 1.0, 1.0); x = f.g; y = f.b; z = f.r;
        } else {
            cornerA = float3(0.0, 1.0, 0.0); cornerB = float3(1.0, 1.0, 0.0); x = f.g; y = f.r; z = f.b;
        }
    }
    float3 c000 = trLookNode(hi, lo, n, base);
    float3 ca = trLookNode(hi, lo, n, base + cornerA);
    float3 cb = trLookNode(hi, lo, n, base + cornerB);
    float3 c111 = trLookNode(hi, lo, n, base + float3(1.0));
    return c000 + x * (ca - c000) + y * (cb - ca) + z * (c111 - cb);
}

// The luminance map of toneMode luminance: D(T(E(y))).
float trLookLambda(sampler tone, float4 trcA, float4 trcB, float y) {
    return trCurveDecode(trLookTone(tone, trcA.w, trCurveEncode(y, trcA, trcB)), trcA, trcB);
}

// The luminance mode at or below the floor (y <= floorY): rule G (ADR-086), exactly as
// CameraLookEvaluator.luminanceFloorBranch: Y_c = F, t = Lambda(F), w * max(t, 0) / F + min(t, 0).
// The gain used just above the floor goes on below it, so the map is continuous at the floor,
// black is exactly 0 and a negative luminance keeps its sign. The one place the floor rule lives
// in the kernel; above the floor trCameraLook's own branch is unchanged.
float3 trLookFloorBranch(sampler tone, float4 trcA, float4 trcB, float3 w, float floorY) {
    float target = trLookLambda(tone, trcA, trcB, floorY);
    return w * (max(target, 0.0) / floorY) + float3(min(target, 0.0));
}

// cameraLook version 1. Mirrors CameraLookEvaluator.apply statement for statement.
//   tone: the 1025 x 1 tone table; residualHi, residualLo: the residual table (see trLookNode)
//   m0, m1, m2: the rows of the 3 x 3 matrix on linear Rec.2020 RGB (w unused)
//   trcA = (toe slope k, linear break, encoded break, tone table size - 1)
//   trcB = (scale 1.055, offset 0.055, gamma 2.4, 1 / gamma)
//   shape = (N of the residual table, toneMode: 0 perChannel / 1 luminance, floor F, 0)
//   weights = the Rec.2020 luminance weights (w unused)
// Steps: w = M v; t = T(E(w)) per channel, or E of the ratio-preserving luminance map;
// u = t + R(clamp(t, 0, 1)); result = D(u). Alpha unchanged; no clamp.
float4 trCameraLook(sampler src, sampler tone, sampler residualHi, sampler residualLo,
                    float4 m0, float4 m1, float4 m2, float4 trcA, float4 trcB, float4 shape, float4 weights) {
    float4 s = src.sample(src.coord());
    float3 v = s.rgb;
    float3 w = float3(dot(m0.xyz, v), dot(m1.xyz, v), dot(m2.xyz, v));
    float3 t;
    if (shape.y < 0.5) {
        t = float3(trLookTone(tone, trcA.w, trCurveEncode(w.r, trcA, trcB)),
                   trLookTone(tone, trcA.w, trCurveEncode(w.g, trcA, trcB)),
                   trLookTone(tone, trcA.w, trCurveEncode(w.b, trcA, trcB)));
    } else {
        float y = dot(weights.xyz, w);
        float3 mapped;
        if (y > shape.z) {
            float target = trLookLambda(tone, trcA, trcB, y);
            mapped = w * (max(target, 0.0) / y) + float3(min(target, 0.0));
        } else {
            mapped = trLookFloorBranch(tone, trcA, trcB, w, shape.z);
        }
        t = float3(trCurveEncode(mapped.r, trcA, trcB), trCurveEncode(mapped.g, trcA, trcB), trCurveEncode(mapped.b, trcA, trcB));
    }
    float3 u = t + trLookResidual(residualHi, residualLo, shape.x, clamp(t, 0.0, 1.0));
    return float4(trCurveDecode(u.r, trcA, trcB), trCurveDecode(u.g, trcA, trcB), trCurveDecode(u.b, trcA, trcB), s.a);
}

}
}
