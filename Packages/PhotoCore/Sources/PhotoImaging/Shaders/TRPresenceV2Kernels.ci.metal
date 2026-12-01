// PhotoImaging presence version 2 kernel (ADR-144; vibrance v2 = VP-b+, PLAN §3.1): `trPresenceV2`. Compiled in the
// same translation unit as TRKernels.ci.metal, which includes this file after the ADR-140 kernels. `trPresence` stays
// byte-unchanged. Loaded at PhotoImagingKernels.rgbHandoffFormat (ADR-143). Float32 math, compiled without fast math.
//
// Mirrors PresenceV2Operator (PhotoImaging/Operators/PresenceV2.swift), which supplies every constant as a uniform
// (one source: ProcessBump2Tables.Vibrance and CurveV2Domain). Per pixel, extended linear Rec.2020 in:
//   pp = P * rgb (linear ProPhoto); outside the lab domain (min < 0, or max <= 0, or not finite) or neutral (d = 0):
//   the input is returned unchanged (D-V2).
//   HSV (ties in r, g, b order; numpy floor modulo), s = min(d / M, 1)
//   Vt = V0p * (1 - s)^ep * B(h) * G(h);  pw = exp(x' * Vt);  s2 = 1 - (1 - s)^pw
//   out = M - (s2 / s) * (M - pp)        (s2 / s by its series pw (1 - (pw-1) s/2 + (pw-1)(pw-2) s^2/6) for s < 1e-4,
//                                         where 1 - s loses the digits of s in float32; research/vibrance.md §1.5)
//   out *= (Y0 / max(Y1, 1e-12))^mup when Y1 > 1e-9;  rgb' = P^-1 * out. Alpha passes. Nothing is clamped.
//
// Uniforms (PresenceV2Operator.kernelParameters):
//   p0, p1, p2  rows of Rec.2020 -> ProPhoto          q0, q1, q2  rows of ProPhoto -> Rec.2020
//   k0 = (x', V0p, ep, dp)   k1 = (mup, hs, wb, 1e-9)   k2 = (hn0, hn1, hn2, hn3)   k3 = (hn4, hn5, 1e-12, 0)
//   yw = (YW, 0)
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// numpy's float `%`: the result has the divisor's sign.
static inline float trPV2Mod(float a, float b) {
    float m = fmod(a, b);
    if (m != 0.0f && ((m < 0.0f) != (b < 0.0f))) { m += b; }
    return m;
}

static inline float trPV2Smooth(float t) {
    float c = clamp(t, 0.0f, 1.0f);
    return c * c * (3.0f - 2.0f * c);
}

float4 trPresenceV2(sample_t s, float4 p0, float4 p1, float4 p2, float4 q0, float4 q1, float4 q2,
                    float4 k0, float4 k1, float4 k2, float4 k3, float4 yw) {
    float xp = k0.x;
    if (!(xp > 0.0f)) { return s; }
    float3 c = s.rgb;
    float3 pp = float3(p0.x * c.x + p0.y * c.y + p0.z * c.z,
                       p1.x * c.x + p1.y * c.y + p1.z * c.z,
                       p2.x * c.x + p2.y * c.y + p2.z * c.z);
    float mx = max(max(pp.x, pp.y), pp.z);
    float mn = min(min(pp.x, pp.y), pp.z);
    if (!(mn >= 0.0f && mx > 0.0f && isfinite(mx))) { return s; }
    float d = mx - mn;
    if (!(d > 0.0f)) { return s; }
    float h;
    if (mx == pp.x) {
        h = trPV2Mod((pp.y - pp.z) / d, 6.0f);
    } else if (mx == pp.y) {
        h = (pp.z - pp.x) / d + 2.0f;
    } else {
        h = (pp.x - pp.y) / d + 4.0f;
    }
    h = trPV2Mod(h * 60.0f, 360.0f);
    float sat = min(d / mx, 1.0f);
    // Skin bump B(h) around hs, half width wb.
    float dist = fabs(trPV2Mod(h - k1.y + 180.0f, 360.0f) - 180.0f);
    float bump = 1.0f - k0.w * (1.0f - trPV2Smooth(dist / k1.z));
    // Periodic linear hue gain G(h) over the nodes at 0, 60, ..., 300.
    float t = trPV2Mod(h, 360.0f) / 60.0f;
    float whole = floor(t);
    int i = int(whole) % 6;
    float f = t - whole;
    float nodes[6] = {k2.x, k2.y, k2.z, k2.w, k3.x, k3.y};
    float gain = (1.0f - f) * nodes[i] + f * nodes[(i + 1) % 6];
    float edge = (k0.z == 0.0f) ? 1.0f : pow(1.0f - sat, k0.z);
    float strength = k0.y * edge * bump * gain;
    float pw = exp(xp * strength);
    float ratio;
    if (sat < 1.0e-4f) {
        float a = pw - 1.0f;
        ratio = pw * (1.0f - a * sat * 0.5f + a * (pw - 2.0f) * sat * sat / 6.0f);
    } else {
        ratio = (1.0f - pow(1.0f - sat, pw)) / sat;
    }
    float3 out = mx - ratio * (mx - pp);
    float y0 = yw.x * pp.x + yw.y * pp.y + yw.z * pp.z;
    float y1 = yw.x * out.x + yw.y * out.y + yw.z * out.z;
    if (y1 > k1.w) {
        out *= pow(y0 / max(y1, k3.z), k1.x);
    }
    float3 rgb = float3(q0.x * out.x + q0.y * out.y + q0.z * out.z,
                        q1.x * out.x + q1.y * out.y + q1.z * out.z,
                        q2.x * out.x + q2.y * out.y + q2.z * out.z);
    return float4(rgb, s.a);
}

}
}
