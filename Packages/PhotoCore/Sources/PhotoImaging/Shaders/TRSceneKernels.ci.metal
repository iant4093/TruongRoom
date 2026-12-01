// PhotoImaging scene-stage kernels (ADR-140; graph v3 sceneStage slot): VG-1, `postCropVignette` version 2, as a
// per-channel scene ratio on linear ProPhoto (plan §2, §3.1; e-vignette DESIGN §5). Compiled in the same translation unit
// as TRKernels.ci.metal, which includes this file. Mirrors Operators/SceneVignette.swift (SceneVignetteOperator,
// SceneResponse, SceneStagePixel); no number of the operator is typed here: every constant arrives as a uniform or a table.
//
//   trSceneVignette        the ratio form: u = 2^kappa (x + b) from the scene tap X0 = hi + lo (linear Rec.2020)
//   trSceneVignetteOracle  the oracle form (no scene data): u = L^-1(in) / 2^E from the stage input itself
//
// Per pixel: both inputs to linear ProPhoto (rows m0..m2); w from (u_O, v_O): the destination coordinate to the source
// position relative to the source centre (rows a0, a1), plus the undistortion displacement read bilinearly from `grid`
// (when gridSize.z = 1), then the projective rows g0..g2 (SceneForwardMap); the radius law, the Midpoint warp and the
// Feather table; the scene
// operation on s = u + beta (darkening with the Highlights key max_c s_c, or brightening); R_c = L(max(2^E (s'_c - beta), 0))
// / L(2^E u_c), with R = 1 (and, when brightening, an absolute lift) where L(2^E u_c) < 2^-20; out = in R + lift, back to
// Rec.2020 (rows n0..n2). Alpha passes; nothing is clamped (DESIGN §5.6).
//
// Tables (data images, texel centres, (hi, lo, 0, 1) with value = hi + lo, so a half-float copy keeps ~1e-7):
//   lTable   81 x 1: l(s) = log2 L(2^s) at s = s0 + 0.25 i (s0 = -13)
//   feather  64 x 1: W_F at t_i = (i + 0.5) / 64
//   grid     n_x x n_y: (dx hi, dx lo, dy hi, dy lo) of the undistortion displacement in source pixels (1 x 1 zeros without a lens)
// Uniforms:
//   scene  = (2^kappa, b, beta, 2^E)
//   shape  = (superellipse ? 1 : 0, a or p, gamma, amount sign: -1, 0, +1)
//   dark   = (k, (H/100) a_h, s0 of Highlights, 1/ds)
//   bright = (C100 x^eta, alpha, s_w, 0.98 s_w)
//   limits = (2^-8 gain floor, 2^-20 black limit, first knot s0, 1e-12 log floor)
// Precision contract (plan §7.3): float32 math, no fast math; against the Float64 CPU reference within 2e-5.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

float trSceneTable(sampler table, float index) {
    float4 t = table.sample(table.transform(float2(index + 0.5, 0.5)));
    return t.r + t.g;
}

// L(u) (lcurve.fwd): linear in (s, l) at 81 knots s0 + 0.25 i, slope 1 below, constant above.
float trSceneForward(sampler lTable, float4 limits, float u) {
    float s = log2(max(u, limits.w));
    float l;
    if (s < limits.z) {
        l = trSceneTable(lTable, 0.0) + (s - limits.z);
    } else {
        float position = (s - limits.z) * 4.0;
        if (position >= 80.0) {
            l = trSceneTable(lTable, 80.0);
        } else {
            float index = floor(position);
            float t = position - index;
            float l0 = trSceneTable(lTable, index);
            float l1 = trSceneTable(lTable, index + 1.0);
            l = l0 + t * (l1 - l0);
        }
    }
    return exp2(l);
}

// L^-1(y) (lcurve.inv): the inverse interpolation of the same knots (non-decreasing; the last knot at or below l).
float trSceneInverse(sampler lTable, float4 limits, float y) {
    float l = log2(max(y, limits.w));
    float first = trSceneTable(lTable, 0.0);
    if (l < first) { return exp2(limits.z + (l - first)); }
    if (l >= trSceneTable(lTable, 80.0)) { return exp2(limits.z + 20.0); }
    float low = 0.0;
    float high = 80.0;
    for (int step = 0; step < 7; step++) {
        float mid = floor((low + high) * 0.5);
        if (trSceneTable(lTable, mid) <= l) { low = mid; } else { high = mid; }
    }
    float l0 = trSceneTable(lTable, low);
    float l1 = trSceneTable(lTable, low + 1.0);
    float t = l1 > l0 ? (l - l0) / (l1 - l0) : 0.0;
    return exp2(limits.z + 0.25 * (low + t));
}

float trSceneSmooth(float x) {
    float c = clamp(x, 0.0, 1.0);
    return c * c * (3.0 - 2.0 * c);
}

float4 trSceneGridTexel(sampler grid, float i, float j) {
    return grid.sample(grid.transform(float2(i + 0.5, j + 0.5)));
}

// w(u_O, v_O) at the destination: the forward map, the radius, rho = min(r / sqrt 2, 1), t = rho^gamma, W_F(t).
//   gridScale = ((n_x - 1)/W_S, (n_y - 1)/H_S, c_x (n_x - 1)/W_S, c_y (n_y - 1)/H_S), gridSize = (n_x - 1, n_y - 1, on, 0)
float trSceneWeight(sampler feather, sampler grid, float4 a0, float4 a1, float4 g0, float4 g1, float4 g2,
                    float4 gridScale, float4 gridSize, float4 shape, float2 d) {
    float2 q = float2(fma(a0.x, d.x, fma(a0.y, d.y, a0.z)), fma(a1.x, d.x, fma(a1.y, d.y, a1.z)));
    if (gridSize.z > 0.5) {
        float gx = clamp(fma(q.x, gridScale.x, gridScale.z), 0.0, gridSize.x);
        float gy = clamp(fma(q.y, gridScale.y, gridScale.w), 0.0, gridSize.y);
        float i = min(floor(gx), gridSize.x - 1.0);
        float j = min(floor(gy), gridSize.y - 1.0);
        float fx = gx - i;
        float fy = gy - j;
        float4 t00 = trSceneGridTexel(grid, i, j);
        float4 t10 = trSceneGridTexel(grid, i + 1.0, j);
        float4 t01 = trSceneGridTexel(grid, i, j + 1.0);
        float4 t11 = trSceneGridTexel(grid, i + 1.0, j + 1.0);
        float2 d00 = float2(t00.x + t00.y, t00.z + t00.w);
        float2 d10 = float2(t10.x + t10.y, t10.z + t10.w);
        float2 d01 = float2(t01.x + t01.y, t01.z + t01.w);
        float2 d11 = float2(t11.x + t11.y, t11.z + t11.w);
        q += (d00 * (1.0 - fx) + d10 * fx) * (1.0 - fy) + (d01 * (1.0 - fx) + d11 * fx) * fy;
    }
    float h = fma(g2.x, q.x, fma(g2.y, q.y, g2.z));
    float u = h > 1e-12 ? fma(g0.x, q.x, fma(g0.y, q.y, g0.z)) / h : 1.0;
    float v = h > 1e-12 ? fma(g1.x, q.x, fma(g1.y, q.y, g1.z)) / h : 1.0;
    float r;
    if (shape.x > 0.5) {
        r = sqrt(pow(abs(u), shape.y) + pow(abs(v), shape.y));
    } else {
        float a = shape.y;
        r = sqrt((u * a) * (u * a) + (v / a) * (v / a));
    }
    float rho = min(r * 0.70710678118654752, 1.0);
    float t = pow(rho, shape.z);
    if (t < 0.5 / 64.0) { return 0.0; }
    if (t > 63.5 / 64.0) { return 1.0; }
    float position = t * 64.0 - 0.5;
    float index = min(floor(position), 62.0);
    float f = position - index;
    float w0 = trSceneTable(feather, index);
    float w1 = trSceneTable(feather, index + 1.0);
    return w0 + f * (w1 - w0);
}

// The factor and lift of one pixel from its unexposed scene values u (linear ProPhoto).
float3 trSceneFactor(sampler lTable, float3 u, float w, float4 scene, float4 shape, float4 dark, float4 bright, float4 limits,
                     thread float3 &lift) {
    lift = float3(0.0);
    float3 s = u + scene.z;
    float3 shifted;
    if (shape.w < 0.0) {
        float strength = dark.x;
        if (dark.y > 0.0) {
            float key = max(max(s.x, s.y), s.z);
            strength = dark.x * (1.0 - dark.y * trSceneSmooth((log2(max(key, limits.w)) - dark.z) * dark.w));
        }
        float gain = max(1.0 - strength * w, limits.x);
        shifted = s * gain;
    } else {
        float lifted = min(bright.x * (exp2(bright.y * w) - 1.0), bright.w);
        shifted = s + lifted * max(1.0 - s / bright.z, float3(0.0));
    }
    float3 ratio = float3(1.0);
    for (int c = 0; c < 3; c++) {
        float numerator = trSceneForward(lTable, limits, max(scene.w * (shifted[c] - scene.z), 0.0));
        float denominator = trSceneForward(lTable, limits, scene.w * u[c]);
        if (denominator < limits.y) {
            if (shape.w > 0.0) { lift[c] = numerator - denominator; }
        } else {
            ratio[c] = numerator / denominator;
        }
    }
    return ratio;
}

float4 trSceneApply(float4 s, float3 inPro, float3 ratio, float3 lift, float4 n0, float4 n1, float4 n2) {
    float3 outPro = inPro * ratio + lift;
    return float4(dot(n0.xyz, outPro), dot(n1.xyz, outPro), dot(n2.xyz, outPro), s.a);
}

float4 trSceneVignette(sample_t s, sampler hi, sampler lo, sampler lTable, sampler feather, sampler grid,
                       float4 m0, float4 m1, float4 m2, float4 n0, float4 n1, float4 n2,
                       float4 a0, float4 a1, float4 g0, float4 g1, float4 g2, float4 gridScale, float4 gridSize,
                       float4 scene, float4 shape, float4 dark, float4 bright, float4 limits, destination dest) {
    float2 d = dest.coord();
    float3 x = hi.sample(hi.transform(d)).rgb + lo.sample(lo.transform(d)).rgb;
    float3 xPro = float3(dot(m0.xyz, x), dot(m1.xyz, x), dot(m2.xyz, x));
    float3 inPro = float3(dot(m0.xyz, s.rgb), dot(m1.xyz, s.rgb), dot(m2.xyz, s.rgb));
    float w = trSceneWeight(feather, grid, a0, a1, g0, g1, g2, gridScale, gridSize, shape, d);
    float3 u = scene.x * (xPro + scene.y);
    float3 lift;
    float3 ratio = trSceneFactor(lTable, u, w, scene, shape, dark, bright, limits, lift);
    return trSceneApply(s, inPro, ratio, lift, n0, n1, n2);
}

float4 trSceneVignetteOracle(sample_t s, sampler lTable, sampler feather, sampler grid,
                             float4 m0, float4 m1, float4 m2, float4 n0, float4 n1, float4 n2,
                             float4 a0, float4 a1, float4 g0, float4 g1, float4 g2, float4 gridScale, float4 gridSize,
                             float4 scene, float4 shape, float4 dark, float4 bright, float4 limits, destination dest) {
    float2 d = dest.coord();
    float3 inPro = float3(dot(m0.xyz, s.rgb), dot(m1.xyz, s.rgb), dot(m2.xyz, s.rgb));
    float w = trSceneWeight(feather, grid, a0, a1, g0, g1, g2, gridScale, gridSize, shape, d);
    float3 u = float3(trSceneInverse(lTable, limits, max(inPro.x, 0.0)), trSceneInverse(lTable, limits, max(inPro.y, 0.0)),
                      trSceneInverse(lTable, limits, max(inPro.z, 0.0))) / scene.w;
    float3 lift;
    float3 ratio = trSceneFactor(lTable, u, w, scene, shape, dark, bright, limits, lift);
    return trSceneApply(s, inPro, ratio, lift, n0, n1, n2);
}

}
}
