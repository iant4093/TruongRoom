// PhotoImaging optics kernels (S17b): the lens vignetting gain of graph v3's `lensVignette` slot
// (route B, or route A as CIRAWFilter's linearSpaceFilter; Optics/LensVignetting.swift). Compiled
// in the same translation unit as TRKernels.ci.metal, which includes this file at its end, so
// Scripts/compile-metal.sh still builds one .air and one PhotoImaging.metallib.
//
// The lens distortion and lateral-CA hook (hook 5) is NOT here: it lives inside trGeometryResample
// (TRKernels.ci.metal, S16 section), the single inverse-mapped resample.
//
// Precision contract: float32; the gain is smooth, so the GPU stays within 1e-5 relative of the
// Float64 CPU model (LensVignetteModel) — tests bound LensVignetteUniforms.kernelGain, which mirrors
// this kernel statement for statement. Alpha passes through; nothing is clamped.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// trLensVignette: rgb * gain(p), p the source pixel centre in the full-resolution frame S.
//   place   = (extent minX, extent minY, input image height, unused)
//   scale   = (surface origin x, surface origin y, 1/sx, 1/sy)   surface pixels -> S pixels
//   pc      = (profile centre x, y, normalization scale x, y)   n = (p - c) * scale
//   pt      = (a1, a2, a3, clamp r^2 to 1: 1 | 0)                g = 1 / (1 + a1 r2 + a2 r2^2 + a3 r2^3)
//   pe      = (strength sigma, profile on: 1 | 0, minimum denominator, unused)   g^sigma
//   mc      = (manual centre x, y, 1 / half-diagonal, corner EV)
//   me      = (exponent q, manual on: 1 | 0, unused, unused)    2^(EV rho^q)
float4 trLensVignette(sample_t s, float4 place, float4 scale, float4 pc, float4 pt, float4 pe, float4 mc, float4 me, destination dest) {
    float2 d = dest.coord();
    float xs = d.x - place.x + scale.x;
    float ys = place.z - (d.y - place.y) + scale.y;
    float px = xs * scale.z;
    float py = ys * scale.w;
    float gain = 1.0;
    if (pe.y > 0.5) {
        float nx = (px - pc.x) * pc.z;
        float ny = (py - pc.y) * pc.w;
        float r2 = nx * nx + ny * ny;
        if (pt.w > 0.5) {
            r2 = min(r2, 1.0);
        }
        float denominator = max(1.0 + r2 * (pt.x + r2 * (pt.y + r2 * pt.z)), pe.z);
        gain = pow(1.0 / denominator, pe.x);
    }
    if (me.y > 0.5) {
        float qx = (px - mc.x) * mc.z;
        float qy = (py - mc.y) * mc.z;
        float rho = sqrt(qx * qx + qy * qy);
        gain *= exp2(mc.w * pow(rho, me.x));
    }
    return float4(s.rgb * gain, s.a);
}

}
}
