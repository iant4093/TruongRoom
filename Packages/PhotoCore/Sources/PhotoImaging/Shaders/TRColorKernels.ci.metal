// PhotoImaging color kernels (S10): the pinned Oklab helpers, OP-PRESENCE-1 (Saturation,
// Vibrance) and OP-HSL-1 (HSL mixer and Black & White). Core Image kernels in their own source
// file, compiled in the same translation unit as TRKernels.ci.metal (its last line includes this
// file), so Scripts/compile-metal.sh still builds one .air and one PhotoImaging.metallib.
//
// Every constant comes from TRColorConstants.generated.h, which Scripts/compile-metal.sh writes
// at build time from Shaders/TRColorConstants.table (the table also generates the Swift
// constants of the CPU reference). No number of the operator sheets is typed here.
//
// Precision contract (S10-S15 operator sheets 0.11): float32 math; GPU against the Float64 CPU
// reference (PhotoImaging/Color/Oklab.swift, Operators/Presence.swift, Operators/ColorMixer.swift)
// within 2e-4 in each Oklab coordinate (T-OK), plus one half-precision ulp on the stored channel.
// Alpha passes through; nothing is clamped (negative channels and headroom flow on).
//
// S12 (grading) and S15 (grain on Oklab L) reuse trOklabFromRGB / trOklabToRGB from this file.
#include <CoreImage/CoreImage.h>
#include "TRColorConstants.generated.h"

extern "C" {
namespace coreimage {

// Extended linear Rec.2020 -> pinned Oklab (L, a, b): row-normalized M1, the sign-preserving
// cube root, then M2 with zero-sum a and b rows (operator sheet 0.4).
float3 trOklabFromRGB(float3 c) {
    float3 lms = float3(dot(TR_OKLAB_M1_ROW0, c), dot(TR_OKLAB_M1_ROW1, c), dot(TR_OKLAB_M1_ROW2, c));
    float3 root = sign(lms) * pow(abs(lms), float3(1.0 / 3.0));
    return float3(dot(TR_OKLAB_M2_ROW0, root), dot(TR_OKLAB_M2_ROW1, root), dot(TR_OKLAB_M2_ROW2, root));
}

// Pinned Oklab -> extended linear Rec.2020 (the exact inverses, derived from the same table).
float3 trOklabToRGB(float3 lab) {
    float3 root = float3(dot(TR_OKLAB_M2_INVERSE_ROW0, lab), dot(TR_OKLAB_M2_INVERSE_ROW1, lab), dot(TR_OKLAB_M2_INVERSE_ROW2, lab));
    float3 lms = root * root * root;
    return float3(dot(TR_OKLAB_M1_INVERSE_ROW0, lms), dot(TR_OKLAB_M1_INVERSE_ROW1, lms), dot(TR_OKLAB_M1_INVERSE_ROW2, lms));
}

// S(t) = t^2 (3 - 2t), t clamped to [0, 1].
float trSmooth(float t) {
    float x = clamp(t, 0.0, 1.0);
    return x * x * (3.0 - 2.0 * x);
}

// The Oklab hue in degrees, [0, 360); 0 for a neutral pixel (atan2(0, 0) is never evaluated).
float trOklabHue(float3 lab, float chroma) {
    if (!(chroma > 1.0e-12)) {
        return 0.0;
    }
    float h = atan2(lab.z, lab.y) * 57.29577951308232;
    return h < 0.0 ? h + 360.0 : h;
}

// T-OK probes (precision tests only; never a graph node): the Oklab of a pixel as (L, a, b) in the
// color channels, and the pixel of an Oklab triple. They expose the two helpers so the forward and
// the inverse transform are each measured in their own domain.
float4 trOklabProbe(sample_t s) {
    return float4(trOklabFromRGB(s.rgb), s.a);
}

float4 trOklabInverseProbe(sample_t s) {
    return float4(trOklabToRGB(s.rgb), s.a);
}

// OP-PRESENCE-1 version 1 (operator sheets 1.1, 1.2; C-8). Mirrors PresenceOperator.chromaScale.
//   p = (s/100, v/100, 0, 0)
//   C1 = C * (1 + s/100)
//   k  = (v/100) * (1 - depth * (1 - S(|dh(h, skin hue)| / width)))     skin protection
//   C2 = C1 * (1 + k * (1 - S(C1 / 0.25)))
// The pixel's (a, b) is scaled by C2 / C at constant L and hue; s = -100 gives an exact neutral.
float4 trPresence(sample_t s, float4 p) {
    float3 lab = trOklabFromRGB(s.rgb);
    float chroma = length(lab.yz);
    float hue = trOklabHue(lab, chroma);
    float c1 = chroma * (1.0 + p.x);
    float hueAway = abs(fmod(hue - TR_PRESENCE_SKIN_HUE + 540.0, 360.0) - 180.0);
    float protection = 1.0 - TR_PRESENCE_SKIN_DEPTH * (1.0 - trSmooth(hueAway / TR_PRESENCE_SKIN_WIDTH));
    float k = p.y * protection;
    float scale = (1.0 + p.x) * (1.0 + k * (1.0 - trSmooth(c1 / TR_PRESENCE_VIBRANCE_CHROMA)));
    return float4(trOklabToRGB(float3(lab.x, lab.yz * scale)), s.a);
}

// OP-HSL-1 version 1 (operator sheets 1.3, 1.4; C-3, C-4, C-5, C-7). Mirrors ColorMixerOperator.
//   h0, h1: hue shift delta_i in degrees (sign resolved by the caller: U_i or D_i), bands 0-3, 4-7
//   s0, s1: sat_i / 100 (Color), 0 in Black & White
//   l0, l1: lum_i / 100 (Color) or gray_i / 100 (Black & White)
//   mode:   0 Color, 1 Black & White
// Weights at the input hue: between centers i and i+1, t = (h - c_i) / gap_i,
// w_i = cos^2(pi t / 2), w_{i+1} = 1 - w_i. Neutral ramp n = S(C / 0.04).
//   Color:  h' = h + n * sum(w delta); C' = C * (1 + g * (g > 0 ? n : 1)); L' = L * (1 + 0.3 n sum(w lum))
//   B&W:    L' = L * (1 + 0.3 n sum(w gray)); a = b = 0; R' = G' = B' = the luminance of that Oklab colour (one value, exactly neutral)
// The hue change is applied as a rotation of (a, b), which equals (C' cos h', C' sin h').
float4 trColorMixer(sample_t s, float4 h0, float4 h1, float4 s0, float4 s1, float4 l0, float4 l1, float mode) {
    float3 lab = trOklabFromRGB(s.rgb);
    float chroma = length(lab.yz);
    float hue = trOklabHue(lab, chroma);
    const float centers[TR_BAND_COUNT] = TR_BAND_CENTERS;
    const float gaps[TR_BAND_COUNT] = TR_BAND_GAPS;
    int lower = TR_BAND_COUNT - 1;
    for (int k = 0; k < TR_BAND_COUNT - 1; k++) {
        if (hue >= centers[k] && hue < centers[k + 1]) {
            lower = k;
        }
    }
    int upper = lower == TR_BAND_COUNT - 1 ? 0 : lower + 1;
    float offset = hue - centers[lower];
    if (offset < 0.0) {
        offset += 360.0;
    }
    float t = clamp(offset / gaps[lower], 0.0, 1.0);
    float cosine = cos(1.5707963267948966 * t);
    float wLower = cosine * cosine;
    float wUpper = 1.0 - wLower;
    float hues[TR_BAND_COUNT] = {h0.x, h0.y, h0.z, h0.w, h1.x, h1.y, h1.z, h1.w};
    float sats[TR_BAND_COUNT] = {s0.x, s0.y, s0.z, s0.w, s1.x, s1.y, s1.z, s1.w};
    float lums[TR_BAND_COUNT] = {l0.x, l0.y, l0.z, l0.w, l1.x, l1.y, l1.z, l1.w};
    float ramp = trSmooth(chroma / TR_MIXER_NEUTRAL_CHROMA);
    float lightness = lab.x * (1.0 + TR_MIXER_LUMINANCE_GAIN * ramp * (wLower * lums[lower] + wUpper * lums[upper]));
    if (mode > 0.5) {
        // Neutral by construction: the gray that has the luminance of the conversion of (L', 0, 0), one value
        // in all three channels (the conversion's channels agree only to a few ulps).
        float gray = dot(float3(0.2627, 0.6780, 0.0593), trOklabToRGB(float3(lightness, 0.0, 0.0)));
        return float4(gray, gray, gray, s.a);
    }
    float gain = wLower * sats[lower] + wUpper * sats[upper];
    float scale = 1.0 + gain * (gain > 0.0 ? ramp : 1.0);
    float angle = ramp * (wLower * hues[lower] + wUpper * hues[upper]) * 0.017453292519943295;
    float c = cos(angle);
    float sn = sin(angle);
    float2 ab = float2(lab.y * c - lab.z * sn, lab.y * sn + lab.z * c) * scale;
    return float4(trOklabToRGB(float3(lightness, ab)), s.a);
}

}
}
