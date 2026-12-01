// PhotoImaging detail-band kernels, version 2 (ADR-095): OP-DETAIL-BAND-2, Clarity and Texture as a
// local-Laplacian pyramid in log luminance. Core Image kernels in their own source file, compiled in
// the same translation unit as TRKernels.ci.metal (which includes this file after
// TRDetailBandKernels.ci.metal), so Scripts/compile-metal.sh still builds one .air and one
// PhotoImaging.metallib. Every helper is named trBand2... so that nothing else in the translation unit
// collides with it.
//
// Mirrors the Float64 CPU reference (PhotoImaging/Operators/DetailBandPyramid.swift) in float32. The
// Gaussian levels come from iterated REDUCE passes here (the CPU uses the equivalent kernels; the
// same sums up to rounding).
//
// FRAME SPACE. Every plane but the working image and the output lives in frame space: the Core Image
// pixel (i, j) of a level-l plane IS the level-l sample (i, j) of the frame (sample positions 2^l (i, j)
// in frame pixels, rows top-down, anchored at the frame's top-left). The extend kernel maps frame
// space to the working image (and mirrors); the apply kernel maps the working image back:
//   map = (map.x, map.y): working CI x = frame X + map.x;  working CI y = map.y - frame Y   (pixel centres)
//   with map.x = extent.minX - originX and map.y = extent.maxY + originY.
//
// PLANES are single-channel float32 (the kernels are loaded with outputPixelFormat Rf), so preview
// (half working format) and export (float32) carry the same plane precision; only the working image
// and the output are in the context's working format.
//
// SPLIT PLANES (T-PREC, 2026-11-15). Core Image hands a kernel's output to the next kernel's sampler at half precision on
// this host, whatever the output pixel format, the context's working format or an explicit intermediate (measured:
// trBand2Extend's L read by trBand2ReduceX was quantized to half, |error| up to 2.3e-3 at |L| in [4, 8), the source of the
// T-PREC failures). Every plane therefore carries its value as two channels, hi = the value rounded to half precision and
// lo = the remainder (as the weights below), written with trBand2Split and read with trBand2Join; the planes' kernels are
// loaded with outputPixelFormat RGf. hi survives a half store exactly and lo's own rounding is 2^-11 of a remainder.
//
// WEIGHTS. The level kernels K_k and E_k^phi are an RGBA image, packed: texel (u + R_k, 2k + phi) holds
// (K_hi, K_lo, E_hi, E_lo) of offset u, hi = the value rounded to half precision, lo = the remainder.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// A plane value as (hi, lo): hi = half(v), lo = v - hi (see SPLIT PLANES).
float4 trBand2Split(float v) {
    float hi = float(half(v));
    return float4(hi, v - hi, 0.0, 1.0);
}

float trBand2Join(float4 s) { return s.r + s.g; }

// The half-sample mirror, repeated: -1 -> 0, n -> n - 1 (period 2n).
int trBand2Mirror(int i, int n) {
    int period = 2 * n;
    int m = i % period;
    if (m < 0) { m += period; }
    return m < n ? m : period - 1 - m;
}

float trBand2Smooth(float t) {
    float x = clamp(t, 0.0, 1.0);
    return x * x * (3.0 - 2.0 * x);
}

// The extended plane of L = log2(max(Y, F)/0.18) in frame space, the working image's edges mirrored.
//   map    = (map.x, map.y, 0, 0) (see FRAME SPACE)
//   mirror = (x0, y0, width, height): the working image in frame pixels
//   floorValue = F = 2^-20
float4 trBand2Extend(sampler image, float4 map, float4 mirror, float floorValue, destination dest) {
    float2 c = dest.coord();
    int x = int(floor(c.x)), y = int(floor(c.y));
    int x0 = int(mirror.x), y0 = int(mirror.y);
    float fx = float(x0 + trBand2Mirror(x - x0, int(mirror.z))) + 0.5;
    float fy = float(y0 + trBand2Mirror(y - y0, int(mirror.w))) + 0.5;
    float4 s = image.sample(image.transform(float2(fx + map.x, map.y - fy)));
    float lum = dot(float3(0.2627, 0.6780, 0.0593), s.rgb);
    return trBand2Split(log2(max(lum, floorValue) / 0.18));
}

// REDUCE along x: out(i, j) = sum_m w(m) plane(2i + m, j), w = [1, 4, 6, 4, 1]/16.
float4 trBand2ReduceX(sampler plane, destination dest) {
    float2 c = dest.coord();
    float x = 2.0 * floor(c.x) + 0.5;
    float total = 0.0625 * trBand2Join(plane.sample(plane.transform(float2(x - 2.0, c.y))))
        + 0.25 * trBand2Join(plane.sample(plane.transform(float2(x - 1.0, c.y))))
        + 0.375 * trBand2Join(plane.sample(plane.transform(float2(x, c.y))))
        + 0.25 * trBand2Join(plane.sample(plane.transform(float2(x + 1.0, c.y))))
        + 0.0625 * trBand2Join(plane.sample(plane.transform(float2(x + 2.0, c.y))));
    return trBand2Split(total);
}

// REDUCE along y.
float4 trBand2ReduceY(sampler plane, destination dest) {
    float2 c = dest.coord();
    float y = 2.0 * floor(c.y) + 0.5;
    float total = 0.0625 * trBand2Join(plane.sample(plane.transform(float2(c.x, y - 2.0))))
        + 0.25 * trBand2Join(plane.sample(plane.transform(float2(c.x, y - 1.0))))
        + 0.375 * trBand2Join(plane.sample(plane.transform(float2(c.x, y))))
        + 0.25 * trBand2Join(plane.sample(plane.transform(float2(c.x, y + 1.0))))
        + 0.0625 * trBand2Join(plane.sample(plane.transform(float2(c.x, y + 2.0))));
    return trBand2Split(total);
}

// The remap c(d) = psi_sigma(d) * gamma_tau(|d|): psi = d (1 - (d/sigma)^2)^2 for |d| < sigma, else 0;
// gamma = S((|d| - tau)/tau) when tau > 0, else 1.   r = (inverse sigma, tau, inverse tau, 0)
float trBand2Remap(float d, float4 r) {
    float x = d * r.x;
    float t = max(1.0 - x * x, 0.0);
    float psi = d * t * t;
    return r.y > 0.0 ? psi * trBand2Smooth((abs(d) - r.y) * r.z) : psi;
}

// D_l at the level-l sample of the destination (exact local-Laplacian form; ADR-095.1):
//   D = kT sum_{u,v} W(u, v) cT(L - g) + kC bump(g) sum_{u,v} W(u, v) cC(L - g),
//   W(u, v) = K(u) K(v) - E^{phi_y}(u) E^{phi_x}(v),  g = G_l(p) (the plane `mean`),
// read from `source` at source positions step * p + (v, u): the extended plane (exact: step = 2^l, the
// kernels of level l) or a Gaussian level s (the coarse-start shortcut: step = 2^(l-s), level l-s).
//   p0 = (step, 2k (the weight row of phase 0), R_k, R_k at phase 1)
//   p1 = (kT = k_t w_t(l), 1/sigma_t, tau_t, 1/tau_t)   kT 0: no Texture term
//   p2 = (kC = k_c w_c(l), 1/sigma_c, tau_c, 1/tau_c)   kC 0: no Clarity term
//   p3 = (midtone width w, 0, 0, 0)
float4 trBand2Level(sampler source, sampler mean, sampler weights, float4 p0, float4 p1, float4 p2, float4 p3, destination dest) {
    float2 c = dest.coord();
    int px = int(floor(c.x)), py = int(floor(c.y));
    int phaseX = px & 1, phaseY = py & 1;
    int radius = int(p0.z);
    int radiusX = phaseX == 0 ? radius : int(p0.w);
    int radiusY = phaseY == 0 ? radius : int(p0.w);
    float step = p0.x;
    float g = trBand2Join(mean.sample(mean.transform(c)));
    float4 remapT = float4(p1.y, p1.z, p1.w, 0.0);
    float4 remapC = float4(p2.y, p2.z, p2.w, 0.0);
    bool texture = p1.x != 0.0, clarity = p2.x != 0.0;
    // Affine sampler steps: one source pixel along x and y, one weight column.
    float2 centre = float2(step * float(px) + 0.5, step * float(py) + 0.5);
    float2 origin = source.transform(centre);
    float2 dx = source.transform(centre + float2(1.0, 0.0)) - origin;
    float2 dy = source.transform(centre + float2(0.0, 1.0)) - origin;
    float rowX = p0.y + float(phaseX) + 0.5, rowY = p0.y + float(phaseY) + 0.5;
    float2 weightX0 = weights.transform(float2(float(radius) + 0.5, rowX));
    float2 weightDX = weights.transform(float2(float(radius) + 1.5, rowX)) - weightX0;
    float sumT = 0.0, sumC = 0.0;
    for (int u = -radiusY; u <= radiusY; u++) {
        float4 wy = weights.sample(weights.transform(float2(float(radius + u) + 0.5, rowY)));
        float ku = wy.x + wy.y, eu = wy.z + wy.w;
        float2 row = origin + float(u) * dy;
        float kT = 0.0, eT = 0.0, kC = 0.0, eC = 0.0;
        for (int v = -radiusX; v <= radiusX; v++) {
            float4 wx = weights.sample(weightX0 + float(v) * weightDX);
            float kv = wx.x + wx.y, ev = wx.z + wx.w;
            float d = trBand2Join(source.sample(row + float(v) * dx)) - g;
            if (texture) {
                float t = trBand2Remap(d, remapT);
                kT += kv * t; eT += ev * t;
            }
            if (clarity) {
                float t = trBand2Remap(d, remapC);
                kC += kv * t; eC += ev * t;
            }
        }
        sumT += ku * kT - eu * eT;
        sumC += ku * kC - eu * eC;
    }
    float value = 0.0;
    if (texture) { value += p1.x * sumT; }
    if (clarity) { value += p2.x * (1.0 - trBand2Smooth(abs(g) / p3.x)) * sumC; }
    return trBand2Split(value);
}

// EXPAND along x: out(q, j) = sum over m with q - m even of 2 w(m) coarse((q - m)/2, j).
float4 trBand2ExpandX(sampler coarse, destination dest) {
    float2 c = dest.coord();
    int q = int(floor(c.x));
    int j = q >> 1;                    // floor(q / 2), also for negative q (arithmetic shift)
    float total;
    if ((q & 1) == 0) {
        total = 0.125 * trBand2Join(coarse.sample(coarse.transform(float2(float(j + 1) + 0.5, c.y))))
            + 0.75 * trBand2Join(coarse.sample(coarse.transform(float2(float(j) + 0.5, c.y))))
            + 0.125 * trBand2Join(coarse.sample(coarse.transform(float2(float(j - 1) + 0.5, c.y))));
    } else {
        total = 0.5 * trBand2Join(coarse.sample(coarse.transform(float2(float(j + 1) + 0.5, c.y))))
            + 0.5 * trBand2Join(coarse.sample(coarse.transform(float2(float(j) + 0.5, c.y))));
    }
    return trBand2Split(total);
}

// EXPAND along y, plus the level's own D (hasDetail > 0.5): R_l = D_l + EXPAND(R_{l+1}).
float4 trBand2ExpandYAdd(sampler rows, sampler detail, float hasDetail, destination dest) {
    float2 c = dest.coord();
    int q = int(floor(c.y));
    int j = q >> 1;
    float total;
    if ((q & 1) == 0) {
        total = 0.125 * trBand2Join(rows.sample(rows.transform(float2(c.x, float(j + 1) + 0.5))))
            + 0.75 * trBand2Join(rows.sample(rows.transform(float2(c.x, float(j) + 0.5))))
            + 0.125 * trBand2Join(rows.sample(rows.transform(float2(c.x, float(j - 1) + 0.5))));
    } else {
        total = 0.5 * trBand2Join(rows.sample(rows.transform(float2(c.x, float(j + 1) + 0.5))))
            + 0.5 * trBand2Join(rows.sample(rows.transform(float2(c.x, float(j) + 0.5))));
    }
    if (hasDetail > 0.5) { total += trBand2Join(detail.sample(detail.transform(c))); }
    return trBand2Split(total);
}

// OP-DETAIL-BAND-2's output: RGB' = RGB 2^dL (ADR-086 rule G), with the chroma-gain bound (ADR-090.1,
// rule A', rho = 16 = PixelChromaBound.rho), exactly as trDetailBandApply. dL is read from the
// frame-space plane `delta` at the pixel's frame position.
//   map = (map.x, map.y, 0, 0) (see FRAME SPACE);  floorValue = F
float4 trDetailBand2Apply(sampler image, sampler delta, float4 map, float floorValue, destination dest) {
    float2 c = dest.coord();
    float4 pixel = image.sample(image.transform(c));
    float dl = trBand2Join(delta.sample(delta.transform(float2(c.x - map.x, map.y - c.y))));
    float y = dot(float3(0.2627, 0.6780, 0.0593), pixel.rgb);
    float q = exp2(dl);
    float3 chroma = pixel.rgb - y;
    float m = max(abs(chroma.r), max(abs(chroma.g), abs(chroma.b)));
    float yc = max(y, floorValue);
    if (m > 16.0 * yc) {
        return float4(float3(q * y) + (1.0 + (16.0 * yc / m) * (q - 1.0)) * chroma, pixel.a);
    }
    return float4(pixel.rgb * q, pixel.a);
}

}
}
