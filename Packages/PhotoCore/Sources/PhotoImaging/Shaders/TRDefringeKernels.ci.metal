// PhotoImaging defringe kernels (S17d): OP-DEFRINGE-1 version 1, a CANDIDATE operator (experiment
// E-DF decides whether it is accepted; nothing here is tuned by eye) and its Option diagnostic
// field. Core Image kernels in their own source file, compiled in the same translation unit as
// TRKernels.ci.metal (which includes this file last: it uses the packed-plane helpers of
// TRDetailKernels.ci.metal and the pinned Oklab helpers of TRColorKernels.ci.metal), so
// Scripts/compile-metal.sh still builds one .air and one PhotoImaging.metallib.
//
// No number of the operator sheet is typed here: every constant arrives as a uniform from the CPU
// reference (Operators/Defringe.swift, DefringeOperator), which owns them. The kernels mirror that
// Float64 reference statement for statement, in float32.
//
// Graph position: the first stage after the geometry node, on the output frame. The planes:
//   root = J = cbrt(Y) of the stage input, packed (trDetailLuminanceRoot)
//   edge = g = 0.5 sqrt((J[x+1] - J[x-1])^2 + (J[y+1] - J[y-1])^2), packed (trDefringeEdge)
//   M    = the maximum of g over the (2r + 1)^2 window, rows then columns (trDefringeMaximum twice;
//          a maximum is exactly separable)
// BORDERS. Neighbours are read through trDetailMirror with `bounds` = the IMAGE rectangle. For the
// maximum the mirrored pixels are pixels of the clipped window itself, so the mirrored maximum IS
// the maximum over the in-image part of the window. A tile or band border is never a mirror: Core
// Image supplies the halo (r + 1) through each kernel's region of interest.
//
// Precision contract (S10-S15 operator sheets 0.11): float32; GPU against the Float64 CPU
// reference within 2e-4 in each Oklab coordinate, plus one half-precision ulp on a stored channel.
// Alpha passes through; nothing is clamped.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// The edge measure of the packed J plane `root`, packed (B1-A's three parts: hi, mid, 1024 lo).
float4 trDefringeEdge(sampler root, float4 bounds, destination dest) {
    float2 c = dest.coord();
    float g = TR_DETAIL_EDGE(root, c, bounds);
    float3 packed = trDetailPack(g);
    return float4(packed.x, packed.y, packed.z, 1.0);
}

// One direction of the window maximum of a packed plane: max over k = -r ... r of
// plane[mirror(c + k * direction)].   direction = (1, 0) for rows, (0, 1) for columns.
float4 trDefringeMaximum(sampler plane, float4 bounds, float2 direction, float radius, destination dest) {
    float2 c = dest.coord();
    int r = int(radius + 0.5);
    float m = TR_DETAIL_READ(plane, c, bounds);
    for (int k = 1; k <= r; k++) {
        m = max(m, TR_DETAIL_READ(plane, c + direction * float(k), bounds));
        m = max(m, TR_DETAIL_READ(plane, c - direction * float(k), bounds));
    }
    float3 packed = trDetailPack(m);
    return float4(packed.x, packed.y, packed.z, 1.0);
}

// The trapezoid membership of a hue (degrees) in the window [w.x, w.y] with feathers of 1 / w.w
// degrees outside it: 1 inside, falling linearly to 0.
float trDefringeHueWeight(float hue, float4 w) {
    float outside = max(max(w.x - hue, hue - w.y), 0.0);
    return clamp(1.0 - outside * w.w, 0.0, 1.0);
}

// OP-DEFRINGE-1 version 1 (S17 brief section 11). Mirrors DefringeOperator.
//   s      = the stage input (extended linear Rec.2020)
//   m      = M, packed, at the same pixel
//   purple = (window low, window high, amount / 20, 1 / feather)   degrees of pinned Oklab hue
//   green  = the same for the green window
//   p0     = (edge start, 1 / edge span, chroma start, 1 / chroma span)
//   p1     = (mode, 0, 0, 0)   mode 0: the image; 1: the purple field; 2: the green field
// Fields:
//   w_e = S((M - edge start) / edge span);  w_c = S((C - chroma start) / chroma span)
//   w_h = the trapezoid of the pixel's hue in the colour's window
//   k   = (purple.z w_h,purple + green.z w_h,green) w_e w_c, at most 1
//   C'  = C (1 - k) at constant Oklab L and hue
// A pixel with k = 0 is returned unchanged, bit for bit (no Oklab round trip). The two field modes
// return the display gray w_h w_e w_c of that colour times the pixel's coverage alpha, with alpha
// 1: the SAME weights the output uses (document 28: the actual operator buffers), independent of
// the amount.
float4 trDefringe(sample_t s, sample_t m, float4 purple, float4 green, float4 p0, float4 p1) {
    float3 lab = trOklabFromRGB(s.rgb);
    float chroma = length(lab.yz);
    float hue = trOklabHue(lab, chroma);
    float edge = trSmooth((trDetailValue(m) - p0.x) * p0.y);
    float common = edge * trSmooth((chroma - p0.z) * p0.w);
    float fieldPurple = trDefringeHueWeight(hue, purple) * common;
    float fieldGreen = trDefringeHueWeight(hue, green) * common;
    if (p1.x > 1.5) {
        float v = fieldGreen * s.a;
        return float4(v, v, v, 1.0);
    }
    if (p1.x > 0.5) {
        float v = fieldPurple * s.a;
        return float4(v, v, v, 1.0);
    }
    float k = min(purple.z * fieldPurple + green.z * fieldGreen, 1.0);
    if (!(k > 0.0)) {
        return s;
    }
    return float4(trOklabToRGB(float3(lab.x, lab.yz * (1.0 - k))), s.a);
}

}
}
