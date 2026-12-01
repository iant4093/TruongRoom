// PhotoImaging detail-band kernels (S14): OP-DETAIL-BAND-1 v1, Clarity and Texture (S10-S15
// operator sheet 5.1). Core Image kernels in their own source file, compiled in the same
// translation unit as TRKernels.ci.metal (which includes this file after TRDetailKernels.ci.metal),
// so Scripts/compile-metal.sh still builds one .air and one PhotoImaging.metallib. Every helper is
// named trBand... so that no other kernel file of the translation unit collides with it; S13's
// trDetailSmooth and trDetailValue are reused.
//
// Mirrors the Float64 CPU reference (PhotoImaging/Operators/DetailBand.swift) statement for
// statement, in float32.
//
// PACKED PLANES. A value v is carried between passes as (hi, lo, 0, 1) with hi = v rounded to half
// precision and lo = v - hi. Develop's graph context stores intermediates as half floats: hi is
// stored exactly and lo with a relative error of about 2^-11, so a plane keeps about 22
// significant bits whatever its magnitude (L reaches -17.5 EV at the floor and E[L^2] about 300,
// beyond S13's [-8, 8] packing). In the export context (float32 intermediates) hi + lo is v.
//
// BORDERS. Box means count in-image pixels only (operator sheet 0.9): a tap outside `bounds`
// (minX, minY, maxX, maxY) = the IMAGE rectangle is skipped, never mirrored. A tile or band border
// is never a border: Core Image supplies the halo through each kernel's region of interest.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

float2 trBandPack(float v) {
    float hi = float(half(v));
    return float2(hi, v - hi);
}

float4 trBandPacked(float v) {
    float2 packed = trBandPack(v);
    return float4(packed.x, packed.y, 0.0, 1.0);
}

// L = log2(max(Y, F) / 0.18), Y = 0.2627 R + 0.6780 G + 0.0593 B, as a packed plane.
//   floorValue = F = 2^-20
float4 trBandLog(sample_t s, float floorValue) {
    float y = dot(float3(0.2627, 0.6780, 0.0593), s.rgb);
    return trBandPacked(log2(max(y, floorValue) / 0.18));
}

// The horizontal box mean of radius r: the sum of v (square > 0.5: of v^2) over the in-image
// columns x - r ... x + r in ascending order, divided by their count.
float4 trBandBoxRows(sampler plane, float4 bounds, float radius, float square, destination dest) {
    float2 c = dest.coord();
    int r = int(radius + 0.5);
    float total = 0.0;
    float count = 0.0;
    for (int k = -r; k <= r; k++) {
        float x = c.x + float(k);
        if (x > bounds.x && x < bounds.z) {
            float v = trDetailValue(plane.sample(plane.transform(float2(x, c.y))));
            total += square > 0.5 ? v * v : v;
            count += 1.0;
        }
    }
    return trBandPacked(total / max(count, 1.0));
}

// The horizontal box mean of one guided-filter coefficient, computed per tap from the box means
// of L (mean) and of L^2 (meanSquare):  var = E[L^2] - mu^2;  a = var / (var + eps);  b = mu (1 - a).
//   p = (eps, which, 0, 0): which 0 averages a, 1 averages b
float4 trBandCoefficientRows(sampler mean, sampler meanSquare, float4 bounds, float radius, float4 p, destination dest) {
    float2 c = dest.coord();
    int r = int(radius + 0.5);
    float total = 0.0;
    float count = 0.0;
    for (int k = -r; k <= r; k++) {
        float x = c.x + float(k);
        if (x > bounds.x && x < bounds.z) {
            float2 at = float2(x, c.y);
            float mu = trDetailValue(mean.sample(mean.transform(at)));
            float m2 = trDetailValue(meanSquare.sample(meanSquare.transform(at)));
            float variance = m2 - mu * mu;
            float a = variance / (variance + p.x);
            total += p.y > 0.5 ? mu * (1.0 - a) : a;
            count += 1.0;
        }
    }
    return trBandPacked(total / max(count, 1.0));
}

// The vertical box mean of radius r over the in-image rows y - r ... y + r.
float4 trBandBoxColumns(sampler plane, float4 bounds, float radius, destination dest) {
    float2 c = dest.coord();
    int r = int(radius + 0.5);
    float total = 0.0;
    float count = 0.0;
    for (int k = -r; k <= r; k++) {
        float y = c.y + float(k);
        if (y > bounds.y && y < bounds.w) {
            total += trDetailValue(plane.sample(plane.transform(float2(c.x, y))));
            count += 1.0;
        }
    }
    return trBandPacked(total / max(count, 1.0));
}

// One packed coefficient texel (nearest) at integer analysis indices (i, j), clamped to the edge.
#define TR_BAND_TEXEL(plane, i, j, size) \
    trDetailValue((plane).sample((plane).transform(float2(clamp((i), 0.0, (size).x - 1.0) + 0.5, clamp((j), 0.0, (size).y - 1.0) + 0.5))))

// Bilinear between analysis pixel centres at analysis coordinate (u, v), clamped to the edge.
#define TR_BAND_BILINEAR(plane, u, v, size) \
    mix(mix(TR_BAND_TEXEL(plane, floor(u), floor(v), size), TR_BAND_TEXEL(plane, floor(u) + 1.0, floor(v), size), (u) - floor(u)), \
        mix(TR_BAND_TEXEL(plane, floor(u), floor(v) + 1.0, size), TR_BAND_TEXEL(plane, floor(u) + 1.0, floor(v) + 1.0, size), (u) - floor(u)), \
        (v) - floor(v))

// OP-DETAIL-BAND-1 version 1.
//   image          = the stage input (extended linear Rec.2020, after exposure)
//   clarityA, B    = the analysis node's (a_c, b_c), packed, analysis resolution (nearest)
//   midA, midB     = box(a), box(b) of GF(L, r_m, eps_c)        (unused when clarity is 0)
//   textureA, B    = box(a), box(b) of GF(L, r_m, eps_m)        (unused when texture is 0)
//   p0 = (k_c, k_t, tau, E)      p1 = (F, gate, w, 0)   gate 1: positive Texture is gated
//   map = (s_x, o_x, s_y, o_y): analysis coordinate of the pixel centre c = (c.x s_x + o_x, c.y s_y + o_y)
//   size = (W_a, H_a, 0, 0)
// L = log2(max(Y, F)/0.18)
// B_c = a_c(L - E) + b_c + E;  B_mc = midA L + midB;  M = B_mc - B_c
// B_m = textureA L + textureB;  T = L - B_m;  gamma = S((|T| - tau)/tau) if gated, else 1
// dL = k_c (1 - S(|B_c| / w)) M + k_t gamma T
// RGB' = RGB 2^dL for every pixel (ADR-086 rule G: L is that of max(Y, F), so a pixel at or below
// the floor takes the gain of the floor; there is no additive branch). Alpha passes through; no clamp.
// Chroma-gain bound (ADR-090.1, rule A' with rho = 16 = PixelChromaBound.rho in Swift): with c = RGB - Y,
// m = max |c_i| and Y_c = max(Y, F), a pixel with m > 16 Y_c (no in-gamut pixel) gets
// RGB' = 2^dL Y + (1 + beta (2^dL - 1)) c, beta = 16 Y_c / m; every other pixel RGB 2^dL as before.
float4 trDetailBandApply(sampler image, sampler clarityA, sampler clarityB, sampler midA, sampler midB, sampler textureA,
                         sampler textureB, float4 p0, float4 p1, float4 map, float4 size, destination dest) {
    float2 c = dest.coord();
    float4 pixel = image.sample(image.transform(c));
    float y = dot(float3(0.2627, 0.6780, 0.0593), pixel.rgb);
    float l = log2(max(y, p1.x) / 0.18);
    float delta = 0.0;
    if (p0.x != 0.0) {
        float u = c.x * map.x + map.y - 0.5;
        float v = c.y * map.z + map.w - 0.5;
        float a = TR_BAND_BILINEAR(clarityA, u, v, size);
        float b = TR_BAND_BILINEAR(clarityB, u, v, size);
        float base = a * (l - p0.w) + b + p0.w;
        float mid = trDetailValue(midA.sample(midA.transform(c))) * l + trDetailValue(midB.sample(midB.transform(c))) - base;
        delta += p0.x * (1.0 - trDetailSmooth(abs(base) / p1.z)) * mid;
    }
    if (p0.y != 0.0) {
        float texture = l - (trDetailValue(textureA.sample(textureA.transform(c))) * l + trDetailValue(textureB.sample(textureB.transform(c))));
        float gamma = p1.y > 0.5 ? trDetailSmooth((abs(texture) - p0.z) / p0.z) : 1.0;
        delta += p0.y * gamma * texture;
    }
    float q = exp2(delta);
    // ADR-090.1: the out-of-band branch (16.0 is PixelChromaBound.rho).
    float3 chroma = pixel.rgb - y;
    float m = max(abs(chroma.r), max(abs(chroma.g), abs(chroma.b)));
    float yc = max(y, p1.x);
    if (m > 16.0 * yc) {
        return float4(float3(q * y) + (1.0 + (16.0 * yc / m) * (q - 1.0)) * chroma, pixel.a);
    }
    return float4(pixel.rgb * q, pixel.a);
}

}
}
