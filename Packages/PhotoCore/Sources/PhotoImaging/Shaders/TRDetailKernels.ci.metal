// PhotoImaging detail kernels (S13): the shared local filter (a mirrored, truncated, separable
// Gaussian on a packed single-channel plane) and OP-SHARPEN-BASELINE-1 with its Option
// diagnostic fields (DIAG-02). Core Image kernels in their own source file, compiled in the same
// translation unit as TRKernels.ci.metal (which includes this file), so
// Scripts/compile-metal.sh still builds one .air and one PhotoImaging.metallib. Every helper is
// named trDetail… so that no other kernel file of the translation unit collides with it.
//
// Mirrors the Float64 CPU reference (PhotoImaging/Operators/LocalFilters.swift and Sharpen.swift)
// statement for statement, in float32. S14 (Clarity, Texture) reuses trDetailLuminanceRoot,
// trDetailBlur and the packing helpers.
//
// PACKED PLANES. A single value v is carried between passes as (hi, mid, lo', 1):
//   hi  = round(256 v) / 256, clamped to [-8, 8]          (a multiple of 2^-8)
//   mid = round(2^18 (v - hi)) / 2^18, |mid| <= 2^-9      (a multiple of 2^-18)
//   lo' = 1024 (v - hi - mid), |lo'| <= 2^-9              (the rest, scaled into the normal half range)
// and read back as hi + mid + lo' / 1024. Develop's graph context stores intermediates as half
// floats (11 significant bits): hi and mid are then stored exactly and the rest with an absolute
// error below 2^-30 (1e-9), so a plane keeps float32 precision in a half-float surface. (Until the
// B1-A lease pass the plane was (hi, lo, 0, 1) with an error up to 1e-6, and the mask statistic
// measured in the preview differed from the export's by up to 1.5e-5 relative.) In the export
// context (float32 intermediates) the three parts sum to exactly v. Alpha stays 1. A plane packed
// as (hi, lo, 0, 1) — the detail-band planes — reads back unchanged (the third part is 0).
//
// BORDERS. Every neighbour read goes through trDetailMirror with `bounds` = the IMAGE rectangle
// (minX, minY, maxX, maxY): the half-sample mirror (pixel -1 -> 0, n -> n - 1). A tile or band
// border is never a mirror: Core Image supplies the halo through each kernel's region of interest.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// The signed cube root (J = cbrt(Y); operator sheet 4.1).
float trDetailCbrt(float y) {
    if (y == 0.0) {
        return 0.0;
    }
    return sign(y) * pow(abs(y), 1.0 / 3.0);
}

// S(t) = t^2 (3 - 2t), t clamped to [0, 1].
float trDetailSmooth(float t) {
    float x = clamp(t, 0.0, 1.0);
    return x * x * (3.0 - 2.0 * x);
}

float3 trDetailPack(float v) {
    float hi = clamp(floor(v * 256.0 + 0.5), -2048.0, 2048.0) / 256.0;
    float rest = v - hi;
    float mid = floor(rest * 262144.0 + 0.5) / 262144.0;
    return float3(hi, mid, (rest - mid) * 1024.0);
}

// The half-sample mirror of a pixel-center coordinate into `bounds` (a triangle wave of period
// twice the size, so any reach is folded back, also on an axis shorter than the kernel).
float2 trDetailMirror(float2 c, float4 bounds) {
    float2 size = bounds.zw - bounds.xy;
    float2 t = c - bounds.xy;
    t = t - 2.0 * size * floor(t / (2.0 * size));
    if (t.x > size.x) {
        t.x = 2.0 * size.x - t.x;
    }
    if (t.y > size.y) {
        t.y = 2.0 * size.y - t.y;
    }
    return bounds.xy + t;
}

// The value of a packed sample.
float trDetailValue(float4 s) {
    return s.x + s.y + s.z * 0.0009765625;
}

// One packed value of the sampler `plane` at a mirrored position. A macro, so that samplers are
// only ever used inside kernel bodies (helper functions here take plain values).
#define TR_DETAIL_READ(plane, c, bounds) trDetailValue((plane).sample((plane).transform(trDetailMirror((c), (bounds)))))

// g = 0.5 sqrt((G[x+1] - G[x-1])^2 + (G[y+1] - G[y-1])^2) of the packed plane `coarse` at c.
#define TR_DETAIL_EDGE(coarse, c, bounds) \
    (0.5 * length(float2( \
        TR_DETAIL_READ(coarse, (c) + float2(1.0, 0.0), bounds) - TR_DETAIL_READ(coarse, (c) - float2(1.0, 0.0), bounds), \
        TR_DETAIL_READ(coarse, (c) + float2(0.0, 1.0), bounds) - TR_DETAIL_READ(coarse, (c) - float2(0.0, 1.0), bounds))))

// J = cbrt(Y), Y = 0.2627 R + 0.6780 G + 0.0593 B, of the working image (extended linear
// Rec.2020), as a packed plane.
float4 trDetailLuminanceRoot(sample_t s) {
    float y = dot(float3(0.2627, 0.6780, 0.0593), s.rgb);
    float3 packed = trDetailPack(trDetailCbrt(y));
    return float4(packed.x, packed.y, packed.z, 1.0);
}

// One direction of the Gaussian: sum over k = -r ... r of w[|k|] * plane[mirror(c + k * direction)].
//   direction = (1, 0) for rows, (0, 1) for columns; radius = r = ceil(3 sigma) <= 11
//   w0, w1, w2 = the normalized weights w[0 ... 11] (zeros beyond r)
float4 trDetailBlur(sampler plane, float4 bounds, float2 direction, float radius, float4 w0, float4 w1, float4 w2, destination dest) {
    float weights[12] = { w0.x, w0.y, w0.z, w0.w, w1.x, w1.y, w1.z, w1.w, w2.x, w2.y, w2.z, w2.w };
    float2 c = dest.coord();
    int r = int(radius + 0.5);
    float total = 0.0;
    for (int k = -r; k <= r; k++) {
        total += weights[abs(k)] * TR_DETAIL_READ(plane, c + direction * float(k), bounds);
    }
    float3 packed = trDetailPack(total);
    return float4(packed.x, packed.y, packed.z, 1.0);
}

// The edge measure of the blurred plane G, returned in all three channels (the mask statistic
// reads it back as a float plane).
float4 trDetailEdge(sampler coarse, float4 bounds, destination dest) {
    float2 c = dest.coord();
    float g = TR_DETAIL_EDGE(coarse, c, bounds);
    return float4(g, g, g, 1.0);
}

// OP-SHARPEN-BASELINE-1 version 1 (operator sheet 4.1 with the masking amendment of ADR-062.3).
//   image  = the stage input (extended linear Rec.2020)
//   root   = J of it, packed (trDetailLuminanceRoot)
//   coarse = G = Gaussian(J, sigma), packed (trDetailBlur, rows then columns)
//   p0 = (a = amount / 100, d = detail / 100, theta_f * m, 1 / omega_f)   m = masking / 100
//        theta_f * m <= 0 or 1 / omega_f <= 0: every pixel is eligible (e = 1)
//   p1 = (mode, response gain, cbrt(F), F)   F = 2^-20
//        mode 0: the sharpened image; 1: the eligibility e as gray; 2: gray clamp(0.5 + gain R)
//   fine = (w[0], w[1], w[2], 0): the normalized weights of the fine Gaussian (sigma 0.5, r = 2)
// Fields:
//   H = J - G;  H_f = J - Gaussian(J, 0.5);  R = (1 - d) H + d H_f
//   g = the edge measure of G;  e = S((g - theta_f m) / omega_f + 1)
//   J' = J + a e R;  Y' = J'^3
//   Y > F:  RGB' = RGB max(Y', 0) / Y + min(Y', 0)   (as (J'/J)^3, so an unchanged J is an exact bypass)
//   Y <= F: RGB' = g RGB + (Y' - g Y), g = max((cbrt(F) + a e R)^3, 0) / F   (ADR-086 form L: the chroma
//           takes the gain of the floor and the luminance stays exactly Y' = J'^3; continuous at Y = F)
//   Chroma-gain bound (ADR-090.1, rule A' with rho = 16 = PixelChromaBound.rho in Swift): with
//   c = RGB - Y, m = max |c_i| and Y_c = max(Y, F), a pixel with m > 16 Y_c (no in-gamut pixel) gets
//   RGB' = Y' + (1 + beta (G - 1)) c, beta = 16 Y_c / m, G = the chroma gain of the two lines above
//   ((J'/J)^3 or 0 above F, g at or below it). Taken first; the two lines above are unchanged.
// Alpha passes through; nothing is clamped. The two diagnostic modes return display grays with
// alpha 1 from the SAME e and R the output uses (document 28: the actual operator buffers).
float4 trDetailSharpen(sampler image, sampler root, sampler coarse, float4 bounds, float4 p0, float4 p1, float4 fine, destination dest) {
    float2 c = dest.coord();
    float4 pixel = image.sample(image.transform(c));
    float j = TR_DETAIL_READ(root, c, bounds);
    float g0 = TR_DETAIL_READ(coarse, c, bounds);
    float response = j - g0;
    if (p0.y > 0.0) {
        float fineWeights[3] = { fine.x, fine.y, fine.z };
        float blurred = 0.0;
        for (int ky = -2; ky <= 2; ky++) {
            float row = 0.0;
            for (int kx = -2; kx <= 2; kx++) {
                row += fineWeights[abs(kx)] * TR_DETAIL_READ(root, c + float2(float(kx), float(ky)), bounds);
            }
            blurred += fineWeights[abs(ky)] * row;
        }
        response = (1.0 - p0.y) * (j - g0) + p0.y * (j - blurred);
    }
    float e = 1.0;
    if (p0.z > 0.0 && p0.w > 0.0) {
        float g = TR_DETAIL_EDGE(coarse, c, bounds);
        e = trDetailSmooth((g - p0.z) * p0.w + 1.0);
    }
    if (p1.x > 1.5) {
        float v = clamp(0.5 + p1.y * response, 0.0, 1.0);
        return float4(v, v, v, 1.0);
    }
    if (p1.x > 0.5) {
        return float4(e, e, e, 1.0);
    }
    float delta = p0.x * e * response;
    float y = dot(float3(0.2627, 0.6780, 0.0593), pixel.rgb);
    // ADR-090.1: the out-of-band branch (16.0 is PixelChromaBound.rho).
    float3 chroma = pixel.rgb - y;
    float m = max(abs(chroma.r), max(abs(chroma.g), abs(chroma.b)));
    float yc = max(y, p1.w);
    if (m > 16.0 * yc) {
        float gain;
        if (y > p1.w) {
            float target = j + delta;
            float q = target / j;
            gain = target >= 0.0 ? q * q * q : 0.0;
        } else {
            float low = p1.z + delta;
            gain = max(low * low * low, 0.0) / p1.w;
        }
        float lifted = j + delta;
        return float4(float3(lifted * lifted * lifted) + (1.0 + (16.0 * yc / m) * (gain - 1.0)) * chroma, pixel.a);
    }
    if (y > p1.w) {
        float target = j + delta;
        if (target >= 0.0) {
            float q = target / j;
            return float4(pixel.rgb * (q * q * q), pixel.a);
        }
        return float4(float3(target * target * target), pixel.a);
    }
    float low = p1.z + delta;
    float gain = max(low * low * low, 0.0) / p1.w;
    float lifted = j + delta;
    return float4(pixel.rgb * gain + float3(lifted * lifted * lifted - gain * y), pixel.a);
}

// The Amount view (document 28): the luminance of the final graph output as a neutral image in
// the working space; the normal display transform follows.
float4 trDetailLuminanceGray(sample_t s) {
    float y = dot(float3(0.2627, 0.6780, 0.0593), s.rgb);
    return float4(y, y, y, s.a);
}

// A packed plane's value in all three channels (tests and readbacks only; never a graph node).
float4 trDetailUnpack(sample_t s) {
    float v = trDetailValue(s);
    return float4(v, v, v, 1.0);
}

}
}
