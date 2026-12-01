// PhotoImaging grain version 5 kernels (ADR-144; G12, PLAN §3.3): the blur-mix passes `trGrainV5BlurH` and
// `trGrainV5BlurV`, and the per-channel gain `trGrainApplyV5`. Compiled in the same translation unit as
// TRKernels.ci.metal, which includes this file after the ADR-140 kernels. `trGrainApply` and `trGrainApplyV4` stay
// byte-unchanged; the v5 field kernels are compute functions in TRCompute.metal.
//
// Every function is loaded at PhotoImagingKernels.rgbHandoffFormat (ADR-143): no float16 anywhere in grain v5. The
// kernels mirror the Float64 references (Operators/GrainV5.swift, GrainV5Blur.swift) statement for statement, in float32.
#include <CoreImage/CoreImage.h>

extern "C" {
namespace coreimage {

// numpy `symmetric` padding (the edge pixel repeated), for any distance: period 2N.
inline int trGrainV5Mirror(int index, int count) {
    int period = 2 * count;
    int m = index % period;
    if (m < 0) { m += period; }
    return m < count ? m : period - 1 - m;
}

inline float trGrainV5Tap(float4 t0, float4 t1, float4 t2, float4 t3, float4 t4, float4 t5, float4 t6, float4 t7, int k) {
    float4 taps[8] = {t0, t1, t2, t3, t4, t5, t6, t7};
    return taps[k >> 2][k & 3];
}

// The horizontal blur pass: sum over j = -r ... r (ascending) of taps[j + r] * s[mirror(u + j)] on the output frame's
// row, per channel; alpha of the pixel itself.
//   g = (originX - extent minX, frame width N, r, 0): the pixel's frame column is floor(x) + g.x
//   t0 ... t7 = the taps (up to 32; zero beyond 2r + 1)
float4 trGrainV5BlurH(sampler s, float4 g, float4 t0, float4 t1, float4 t2, float4 t3, float4 t4, float4 t5, float4 t6, float4 t7,
                      destination dest) {
    float2 c = dest.coord();
    int offset = int(g.x);
    int n = int(g.y);
    int r = int(g.z);
    int u = int(floor(c.x)) + offset;
    float3 sum = float3(0.0);
    for (int j = -r; j <= r; j++) {
        int i = trGrainV5Mirror(u + j, n);
        float w = trGrainV5Tap(t0, t1, t2, t3, t4, t5, t6, t7, j + r);
        float4 v = s.sample(s.transform(float2(float(i - offset) + 0.5, c.y)));
        sum = fma(float3(w), v.rgb, sum);
    }
    float4 centre = s.sample(s.transform(c));
    return float4(sum, centre.a);
}

// The vertical blur pass over the horizontal pass `h`, then the mix with the unblurred input `s`:
//   out = (1 - w) s + w blur   (per channel; alpha of s)
//   g = (originY + extent maxY - 1, frame height N, r, 0): the pixel's frame row (top-down) is g.x - floor(y)
//   m = (w, 1 - w, 0, 0)
float4 trGrainV5BlurV(sampler h, sampler s, float4 g, float4 m, float4 t0, float4 t1, float4 t2, float4 t3, float4 t4, float4 t5,
                      float4 t6, float4 t7, destination dest) {
    float2 c = dest.coord();
    int top = int(g.x);
    int n = int(g.y);
    int r = int(g.z);
    int v = top - int(floor(c.y));
    float3 sum = float3(0.0);
    for (int j = -r; j <= r; j++) {
        int i = trGrainV5Mirror(v + j, n);
        float w = trGrainV5Tap(t0, t1, t2, t3, t4, t5, t6, t7, j + r);
        float4 value = h.sample(h.transform(float2(c.x, float(top - i) + 0.5)));
        sum = fma(float3(w), value.rgb, sum);
    }
    float4 centre = s.sample(s.transform(c));
    return float4(fma(float3(m.x), sum, float3(m.y) * centre.rgb), centre.a);
}

inline float trGrainV5Row(float4 row, float3 c) {
    return fma(row.z, c.z, fma(row.y, c.y, row.x * c.x));
}

// G12's gain (grain_u.apply_rgb, per-channel path), on each linear ProPhoto channel c:
//   c+ = c where c > eps, else 0 (D-G2, ADR-144 Amendment 1: the channel passes unchanged); V = c+^(1/gamma); D = max(V, max(V_k, 1e-9)) * (1 - beta (1 - min(V / V_s, 1))^2) (beta > 0 only)
//   gain = (max(D + a F_c, 0) / D)^gamma;  c' = c + c+ (gain - 1)   (never c+ gain: black stays exactly 0)
// with F_c = 4 tanh(F / 4) of the unbounded field f.r. Rec.2020 -> ProPhoto -> Rec.2020 through the product's true matrices.
//   r0 ... r2 = Rec.2020 -> ProPhoto rows; q0 ... q2 = ProPhoto -> Rec.2020 rows
//   p = (a, gamma, 1 / gamma, max(V_k, 1e-9)); k = (beta, V_s, bound 4, eps = 2^-21 from GrainV5Model.gainEpsilon)
float4 trGrainApplyV5(sample_t s, sample_t f, float4 r0, float4 r1, float4 r2, float4 q0, float4 q1, float4 q2, float4 p, float4 k) {
    float fc = k.z * tanh(f.r / k.z);
    float3 pro = float3(trGrainV5Row(r0, s.rgb), trGrainV5Row(r1, s.rgb), trGrainV5Row(r2, s.rgb));
    float3 positive = select(float3(0.0), pro, pro > float3(k.w));
    float3 v = pow(positive, float3(p.z));
    float3 d = max(v, float3(p.w));
    if (k.x > 0.0) {
        float3 t = 1.0 - min(v / k.y, float3(1.0));
        d = d * (1.0 - k.x * (t * t));
    }
    float3 gain = pow(max(fma(float3(p.x), float3(fc), d), float3(0.0)) / d, float3(p.y));
    float3 out = fma(positive, gain - 1.0, pro);
    return float4(trGrainV5Row(q0, out), trGrainV5Row(q1, out), trGrainV5Row(q2, out), s.a);
}

}
}
