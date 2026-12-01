// PhotoImaging compute kernels (not Core Image kernels): built by Scripts/compile-metal.sh
// into PhotoImagingCompute.metallib, bundled with the app and loaded by
// MetalRenderContext (document 25: shaders are never compiled at runtime). Fast math is off.
#include <metal_stdlib>
using namespace metal;

// float4 → half4 with round-to-nearest-even (the MSL float → half conversion), from a
// Core Image RGBA32Float strip into a region of an RGBA16Float surface (B1: ≤ ½ ulp).
// geometry: (strip width, strip height, destination x, destination y)
kernel void trRoundToHalf(texture2d<float, access::read> source [[texture(0)]],
                          texture2d<half, access::write> destination [[texture(1)]],
                          constant uint4 &geometry [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= geometry.x || gid.y >= geometry.y) { return; }
    float4 value = source.read(gid);
    half4 rounded = half4(value);
    destination.write(rounded, uint2(gid.x + geometry.z, gid.y + geometry.w));
}

// S06 export quantizer (brief section 3.2 step 4, C6-4): one RGBA32Float band, already in sRGB
// IEC61966-2.1 and clamped by Core Image, is written as packed RGB with no alpha into the
// output buffer: each sample is clamped to [0, 1] (NaN → 0, recorded), multiplied by 2^n − 1 and
// rounded half to even (`rint`, IEEE round-to-nearest-even; fast math is off), then stored as
// 8-bit or little-endian 16-bit. Core Image's own integer write is not trusted (it rounds toward
// zero for half, docs/20), so this is the only integer conversion of an export.
// geometry: (band width, band rows, first output row of the band, bits per sample 8|16)
// rowBytes: bytes per output row (width × 3 × bytes per sample)
// encode (ADR-112 item 5): mode 0 when the band is already encoded by Core Image; otherwise the
// band is UNCLAMPED linear Rec.2020 and each pixel is converted here by the analytic matrix
// (rows, computed in double precision on the CPU: OutputColorSpace.swift AnalyticOutputMatrix),
// clamped, and encoded by the output profile's exact curve before the rounding: mode 1
// v^curve.x (Adobe RGB 563/256: Core Image renders that profile with gamma 2.2), mode 2 the
// inverse of ICC parametric type 3 (ProPhoto's ROMM curve with its toe): v / c below the knee c·d,
// else (v^(1/g) − b) / a with curve = (1/g, a, b, c).
struct TRQuantizeEncode {
    float4 row0;
    float4 row1;
    float4 row2;
    float4 curve;
    float knee;
    uint mode;
    uint pad0;
    uint pad1;
};

kernel void trQuantizeRGB(texture2d<float, access::read> source [[texture(0)]],
                          device uchar *destination [[buffer(0)]],
                          constant uint4 &geometry [[buffer(1)]],
                          constant uint &rowBytes [[buffer(2)]],
                          constant TRQuantizeEncode &encode [[buffer(3)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= geometry.x || gid.y >= geometry.y) { return; }
    float4 value = source.read(gid);
    if (encode.mode != 0u) {
        float3 linear = value.rgb;
        value = float4(dot(encode.row0.xyz, linear), dot(encode.row1.xyz, linear), dot(encode.row2.xyz, linear), value.a);
    }
    uint row = gid.y + geometry.z;
    bool wide = geometry.w == 16;
    float scale = wide ? 65535.0f : 255.0f;
    uint bytesPerSample = wide ? 2u : 1u;
    ulong base = ulong(row) * ulong(rowBytes) + ulong(gid.x) * 3ul * ulong(bytesPerSample);
    for (uint c = 0; c < 3; c++) {
        float v = value[c];
        if (isnan(v)) { v = 0.0f; }
        v = clamp(v, 0.0f, 1.0f);
        if (encode.mode == 1u) {
            v = precise::pow(v, encode.curve.x);
        } else if (encode.mode == 2u) {
            v = v < encode.knee ? v / encode.curve.w : (precise::pow(v, encode.curve.x) - encode.curve.z) / encode.curve.y;
        }
        uint code = uint(rint(v * scale));
        if (wide) {
            destination[base + c * 2] = uchar(code & 0xFFu);
            destination[base + c * 2 + 1] = uchar((code >> 8) & 0xFFu);
        } else {
            destination[base + c] = uchar(code);
        }
    }
}

// ---------------------------------------------------------------------------------------------
// S21b export output stage (S21 brief section 3; OutputStage.swift). Linear light, RGBA32Float,
// after the processing graph and before the destination transform. Never used by Develop.
// The CPU references are ResampleReference.swift and OutputSharpenReference.swift; the kernels
// must match them to 1e-5 relative to the image peak (T21-6, T21-7).
// ---------------------------------------------------------------------------------------------

// OP-RESIZE-1, horizontal pass: Lanczos-3 with CPU-built taps (LanczosAxisPlan) and the V1
// anti-ringing clamp (E-RS1): a sample is never below the minimum of its main-lobe taps.
// source:      one graph band, input width x band rows
// destination: the intermediate, output width x source height; the band lands at row geometry.z
// bounds:      per output column (first source column, taps, first main-lobe tap, main-lobe taps)
// weights:     output width x geometry.w float weights
// geometry:    (output width, band rows, first destination row, taps per output sample)
kernel void trResampleLanczos3H(texture2d<float, access::read> source [[texture(0)]],
                                texture2d<float, access::write> destination [[texture(1)]],
                                const device int4 *bounds [[buffer(0)]],
                                const device float *weights [[buffer(1)]],
                                constant uint4 &geometry [[buffer(2)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= geometry.x || gid.y >= geometry.y) { return; }
    int4 bound = bounds[gid.x];
    uint base = gid.x * geometry.w;
    float4 sum = float4(0.0f);
    float4 low = float4(INFINITY);
    for (int tap = 0; tap < bound.y; tap++) {
        float4 value = source.read(uint2(uint(bound.x + tap), gid.y));
        sum += value * weights[base + uint(tap)];
        if (tap >= bound.z && tap < bound.z + bound.w) { low = min(low, value); }
    }
    destination.write(max(sum, low), uint2(gid.x, gid.y + geometry.z));
}

// OP-RESIZE-1, vertical pass (same taps and clamp along y).
// source:      the intermediate, output width x source height
// destination: the output surface, output width x output height
// bounds:      per output row (first source row, taps, first main-lobe tap, main-lobe taps)
// geometry:    (output width, rows of this dispatch, first output row, taps per output sample)
kernel void trResampleLanczos3V(texture2d<float, access::read> source [[texture(0)]],
                                texture2d<float, access::write> destination [[texture(1)]],
                                const device int4 *bounds [[buffer(0)]],
                                const device float *weights [[buffer(1)]],
                                constant uint4 &geometry [[buffer(2)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= geometry.x || gid.y >= geometry.y) { return; }
    uint row = gid.y + geometry.z;
    int4 bound = bounds[row];
    uint base = row * geometry.w;
    float4 sum = float4(0.0f);
    float4 low = float4(INFINITY);
    for (int tap = 0; tap < bound.y; tap++) {
        float4 value = source.read(uint2(gid.x, uint(bound.x + tap)));
        sum += value * weights[base + uint(tap)];
        if (tap >= bound.z && tap < bound.z + bound.w) { low = min(low, value); }
    }
    destination.write(max(sum, low), uint2(gid.x, row));
}

// OP-OUTPUT-SHARPEN-1 helpers: Y' = max(0.2627 R + 0.6780 G + 0.0593 B, 0)^(1/2.2), and the
// mirrored border index with the edge sample repeated (-k -> k - 1, size - 1 + k -> size - k).
static inline float trPerceptualLuminance(float4 value) {
    float luminance = 0.2627f * value.r + 0.6780f * value.g + 0.0593f * value.b;
    return pow(max(luminance, 0.0f), 1.0f / 2.2f);
}

static inline uint trMirror(int index, int size) {
    int period = 2 * size;
    int wrapped = index % period;
    if (wrapped < 0) { wrapped += period; }
    return uint(wrapped >= size ? period - 1 - wrapped : wrapped);
}

// OP-OUTPUT-SHARPEN-1, pass 1 of 2: the horizontally blurred Y' of rows
// [geometry.z, geometry.z + geometry.y) of the linear output surface, into an R32Float plane of
// the same size.
// weights:  2 * radius + 1 normalized Gaussian weights
// geometry: (width, rows of this dispatch, first row, radius)
kernel void trOutputSharpenLumaH(texture2d<float, access::read> source [[texture(0)]],
                                 texture2d<float, access::write> destination [[texture(1)]],
                                 const device float *weights [[buffer(0)]],
                                 constant uint4 &geometry [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= geometry.x || gid.y >= geometry.y) { return; }
    uint row = gid.y + geometry.z;
    int radius = int(geometry.w);
    int width = int(geometry.x);
    float sum = 0.0f;
    for (int k = -radius; k <= radius; k++) {
        uint x = trMirror(int(gid.x) + k, width);
        sum += weights[k + radius] * trPerceptualLuminance(source.read(uint2(x, row)));
    }
    destination.write(float4(sum, 0.0f, 0.0f, 1.0f), uint2(gid.x, row));
}

// OP-OUTPUT-SHARPEN-1, pass 2 of 2: the vertical blur of the plane above, the unsharp mask on Y'
// and one gain per pixel on its linear RGB (alpha is copied). Chroma-gain bound (ADR-090.1, rule
// A' with rho = 16 = PixelChromaBound.rho in Swift; OutputSharpenReference.applyGain): with
// Y = 0.2627 R + 0.6780 G + 0.0593 B, c = RGB - Y, m = max |c_i| and Y_c = max(Y, F), F = 2^-20,
// a pixel with m > 16 Y_c (no in-gamut pixel) gets g Y + (1 + beta (g - 1)) c, beta = 16 Y_c / m,
// instead of RGB g; the in-band line is unchanged. Rows
// [geometry.z, geometry.z + geometry.y) of the surface are written into a band texture at row 0.
// Medium None never reaches this kernel (the stage is bypassed).
// geometry:   (width, rows of this band, first row, radius)
// parameters: (amount, 0, 0, 0)
kernel void trOutputSharpen(texture2d<float, access::read> source [[texture(0)]],
                            texture2d<float, access::read> lumaH [[texture(1)]],
                            texture2d<float, access::write> destination [[texture(2)]],
                            const device float *weights [[buffer(0)]],
                            constant uint4 &geometry [[buffer(1)]],
                            constant float4 &parameters [[buffer(2)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= geometry.x || gid.y >= geometry.y) { return; }
    uint row = gid.y + geometry.z;
    int radius = int(geometry.w);
    int height = int(source.get_height());
    float blurred = 0.0f;
    for (int k = -radius; k <= radius; k++) {
        uint y = trMirror(int(row) + k, height);
        blurred += weights[k + radius] * lumaH.read(uint2(gid.x, y)).r;
    }
    float4 value = source.read(uint2(gid.x, row));
    // ADR-086.6 (rule G at the threshold): the gain is evaluated at Y'c = max(Y', 1e-4), so it is
    // continuous across the threshold; at and above it Y'c = Y' and the result is unchanged.
    float centre = max(trPerceptualLuminance(value), 1.0e-4f);
    float target = max(0.0f, centre + parameters.x * (centre - blurred));
    float gain = clamp(pow(target / centre, 2.2f), 0.0f, 8.0f);
    // ADR-090.1: the out-of-band branch (16.0f is PixelChromaBound.rho; 9.5367431640625e-7f is 2^-20 = BasicToneCurve.floor, exact).
    float y = 0.2627f * value.r + 0.6780f * value.g + 0.0593f * value.b;
    float3 chroma = value.rgb - y;
    float m = max(abs(chroma.r), max(abs(chroma.g), abs(chroma.b)));
    float yc = max(y, 9.5367431640625e-7f);
    if (m > 16.0f * yc) {
        float chromaGain = 1.0f + (16.0f * yc / m) * (gain - 1.0f);
        destination.write(float4(float3(gain * y) + chromaGain * chroma, value.a), uint2(gid.x, gid.y));
        return;
    }
    destination.write(float4(value.rgb * gain, value.a), uint2(gid.x, gid.y));
}

// ---------------------------------------------------------------------------------------------
// S21c export watermark (OP-WATERMARK-1; S21 brief section 4; WatermarkCompositor.swift). Linear
// light, after output sharpening, before the destination transform (C21-9). The CPU reference is
// WatermarkCompositor.composite; this kernel must match it to 1e-6 (T21-9).
// ---------------------------------------------------------------------------------------------

// out.rgb = mark.rgb + base.rgb * (1 - mark.a); out.a = base.a. The mark holds premultiplied linear
// Rec. 2020 with the opacity applied (rgb = C*alpha*o, a = alpha*o) and may extend past the image.
// source:      the linear output (the output-size surface, or a sharpened band); row geometry.z is
//              output row geometry.w
// layer:       the mark, layer width x layer height
// destination: one band, output width x geometry.y rows, written at row 0
// geometry:    (output width, band rows, first source row, first output row of the band)
// placement:   (layer x, layer y in output pixels, layer width, layer height)
kernel void trWatermarkOver(texture2d<float, access::read> source [[texture(0)]],
                            texture2d<float, access::read> layer [[texture(1)]],
                            texture2d<float, access::write> destination [[texture(2)]],
                            constant uint4 &geometry [[buffer(0)]],
                            constant int4 &placement [[buffer(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= geometry.x || gid.y >= geometry.y) { return; }
    float4 value = source.read(uint2(gid.x, gid.y + geometry.z));
    int lx = int(gid.x) - placement.x;
    int ly = int(gid.y + geometry.w) - placement.y;
    if (lx >= 0 && ly >= 0 && lx < placement.z && ly < placement.w) {
        float4 mark = layer.read(uint2(uint(lx), uint(ly)));
        float keep = 1.0f - mark.a;
        value = float4(mark.r + value.r * keep, mark.g + value.g * keep, mark.b + value.b * keep, value.a);
    }
    destination.write(value, uint2(gid.x, gid.y));
}
// ---- ADR-103: grain v4's field on the GPU (GrainFieldV4GPU; the bit-exact float32 CPU twin is
// GrainFieldV4Float) -------------------------------------------------------------------------------
// The field of `grain` version 4 for one region of the output frame, from absolute coordinates only:
// the lattice index of every crop-frame column and row (`round(frame + (k + 0.5)·step − 0.5)`, computed
// in Float64 on the CPU and passed in), the PCG lattice of the stored seed, two octaves of separable
// Gaussian taps (and, below Size 25, the blurred taps of the 3×3 binomial high-pass), the normalisers
// and the octave mix. Every multiply-add is an explicit fma and every sum runs in ascending tap order,
// as GrainFieldV4Float does; the lattice values are exact in float32. So the GPU and the CPU twin give
// the same bits, and a tile, a band and the whole frame hold the same values. The output is the
// UNBOUNDED field F; the amplitude kernel (trGrainApplyV4) applies 4·tanh(F/4).
struct TRGrainV4Uniforms {
    uint base0;          // the octave hashes pcg(seed + o·0x9E3779B9)
    uint base1;
    int latticeX0;       // the lattice rectangle of this band
    int latticeY0;
    uint latticeWidth;
    uint latticeHeight;
    uint columns;        // crop-frame columns of the region (the qx table's length)
    uint rows;           // crop-frame rows of this band
    uint bandRow0;       // the band's first row in the region's qy table
    uint highPass;       // 1: the Size < 25 high-pass is on
    float h;
    float m0;
    float m1;
    float inverseDeviation;
    float norm0;
    float norm1;
    uint taps0;          // Gaussian taps of octave 0 (x and y have the same count only at equal steps)
    uint tapsY0;
    uint taps1;
    uint tapsY1;
    uint offsetsX0;      // offsets into the tap buffer: gx0, gy0, bx0, by0, gx1, gy1, bx1, by1
    uint offsetsY0;
    uint offsetsBX0;
    uint offsetsBY0;
    uint offsetsX1;
    uint offsetsY1;
    uint offsetsBX1;
    uint offsetsBY1;
    int kx0;             // the region's crop-frame rectangle origin
    int ky0;
    int p00x;            // output-local (u, v) → crop frame: kx = p00x + ax·u + bx·v, ky = p00y + ay·u + by·v
    int p00y;
    int ax;
    int bx;
    int ay;
    int by;
    uint outputWidth;    // the region's size in the output frame
    uint outputHeight;
};

inline uint trPCG(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

// (h >> 8 + 0.5)·2^−23 − 1 = (2m + 1)·2^−24 with m = (h >> 8) − 2^23: exact in float32.
inline float trLatticeValue(uint columnHash, int qy) {
    uint hash = trPCG(columnHash + uint(qy));
    int m = int(hash >> 8u) - 8388608;
    return float(2 * m + 1) * 0x1p-24f;
}

// Pass 1: for every lattice row of the band and crop-frame column, the inner (horizontal) sums of each octave. A
// threadgroup is a run of up to 256 columns on one lattice row of one octave: it hashes the lattice values its columns
// reach once into threadgroup memory (no lattice buffer: at a fit scale that buffer would be the size of the
// full-resolution frame), then each thread sums its taps in ascending order. A run whose reach does not fit (render
// steps above ~3.9) hashes in place: the same values, the same order.
constant uint TR_GRAIN_V4_RUN = 256u;
constant uint TR_GRAIN_V4_SPAN = 1024u;

kernel void trGrainV4Horizontal(constant float *taps [[buffer(1)]],
                                device const int *qx [[buffer(2)]],
                                device float *smooth [[buffer(3)]],
                                device float *blurred [[buffer(4)]],
                                constant TRGrainV4Uniforms &u [[buffer(5)]],
                                uint3 gid [[thread_position_in_grid]],
                                uint3 group [[threadgroup_position_in_grid]],
                                uint3 local [[thread_position_in_threadgroup]],
                                uint3 groupSize [[threads_per_threadgroup]]) {
    threadgroup float values[TR_GRAIN_V4_SPAN];
    uint octave = group.z;
    uint count = octave == 0u ? u.taps0 : u.taps1;
    uint gOffset = octave == 0u ? u.offsetsX0 : u.offsetsX1;
    uint bOffset = octave == 0u ? u.offsetsBX0 : u.offsetsBX1;
    uint base = octave == 0u ? u.base0 : u.base1;
    int radius = int(count - 1u) / 2;
    int qyRow = u.latticeY0 + int(group.y);
    // The run's columns and the lattice span they reach (one more each side for the blurred taps).
    uint c0 = group.x * TR_GRAIN_V4_RUN;
    uint c1 = min(c0 + groupSize.x, u.columns) - 1u;
    int spanFirst = qx[c0] - radius - 1;
    uint span = uint(qx[c1] + radius + 1 - spanFirst + 1);
    bool shared = span <= TR_GRAIN_V4_SPAN;
    if (shared) {
        for (uint i = local.x; i < span; i += groupSize.x) {
            values[i] = trLatticeValue(trPCG(base + uint(spanFirst + int(i))), qyRow);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint column = gid.x;
    if (column >= u.columns || group.y >= u.latticeHeight) { return; }
    int first = qx[column] - radius;
    uint index = (octave * u.latticeHeight + group.y) * u.columns + column;
    constant float *g = taps + gOffset;
    if (shared) {
        threadgroup const float *line = values + (first - spanFirst);
        float inner = 0.0f;
        for (uint n = 0u; n < count; n++) { inner = fma(g[n], line[n], inner); }
        smooth[index] = inner;
        if (u.highPass != 0u) {
            constant float *b = taps + bOffset;
            float sum = 0.0f;
            for (uint n = 0u; n < count + 2u; n++) { sum = fma(b[n], line[int(n) - 1], sum); }
            blurred[index] = sum;
        }
        return;
    }
    float inner = 0.0f;
    for (uint n = 0u; n < count; n++) { inner = fma(g[n], trLatticeValue(trPCG(base + uint(first + int(n))), qyRow), inner); }
    smooth[index] = inner;
    if (u.highPass != 0u) {
        constant float *b = taps + bOffset;
        float sum = 0.0f;
        for (uint n = 0u; n < count + 2u; n++) { sum = fma(b[n], trLatticeValue(trPCG(base + uint(first - 1 + int(n))), qyRow), sum); }
        blurred[index] = sum;
    }
}

inline float trGrainV4Octave(device const float *smooth, device const float *blurred, constant float *taps,
                             constant TRGrainV4Uniforms &u, uint octave, uint column, int qyRow) {
    uint count = octave == 0u ? u.tapsY0 : u.tapsY1;
    uint gOffset = octave == 0u ? u.offsetsY0 : u.offsetsY1;
    uint bOffset = octave == 0u ? u.offsetsBY0 : u.offsetsBY1;
    int radius = int(count - 1u) / 2;
    int start = qyRow - radius - u.latticeY0;
    uint plane = octave * u.latticeHeight;
    float s = 0.0f;
    for (uint m = 0u; m < count; m++) { s = fma(taps[gOffset + m], smooth[(plane + uint(start + int(m))) * u.columns + column], s); }
    float norm = octave == 0u ? u.norm0 : u.norm1;
    if (u.highPass == 0u) { return norm * s; }
    float b = 0.0f;
    for (uint m = 0u; m < count + 2u; m++) { b = fma(taps[bOffset + m], blurred[(plane + uint(start - 1 + int(m))) * u.columns + column], b); }
    return norm * fma(-u.h, b, s);
}

// Pass 2: per crop-frame pixel of the band, the outer (vertical) sums, the mix and the high-pass
// deviation; written at its output-frame place in the region (the dihedral element inverted).
kernel void trGrainV4Vertical(device const float *smooth [[buffer(0)]],
                              device const float *blurred [[buffer(1)]],
                              constant float *taps [[buffer(2)]],
                              device const int *qy [[buffer(3)]],
                              constant TRGrainV4Uniforms &u [[buffer(4)]],
                              texture2d<float, access::write> output [[texture(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= u.columns || gid.y >= u.rows) { return; }
    int qyRow = qy[u.bandRow0 + gid.y];
    float f0 = trGrainV4Octave(smooth, blurred, taps, u, 0u, gid.x, qyRow);
    float f1 = trGrainV4Octave(smooth, blurred, taps, u, 1u, gid.x, qyRow);
    float f = u.m0 * f0;
    f = fma(u.m1, f1, f);
    if (u.highPass != 0u) { f = f * u.inverseDeviation; }
    // crop-frame pixel → output-local (u, v): the inverse of a signed permutation is its transpose.
    int dx = u.kx0 + int(gid.x) - u.p00x;
    int dy = u.ky0 + int(u.bandRow0 + gid.y) - u.p00y;
    int ou = u.ax * dx + u.ay * dy;
    int ov = u.bx * dx + u.by * dy;
    if (ou < 0 || ov < 0 || uint(ou) >= u.outputWidth || uint(ov) >= u.outputHeight) { return; }
    output.write(float4(f, 0.0f, 0.0f, 1.0f), uint2(uint(ou), uint(ov)));
}


// ADR-144 (packet P4): grain version 5's field (G12, PLAN §3.3), appended; the v4 functions above are unchanged.
// The lattice (numpy SeedSequence/PCG64, ruling Q1 = A) is generated on the CPU into a float32 buffer
// (octave-major, row-major over the region's lattice rectangle); these kernels only sum it. Octave 0 is a DoG band-pass
// in one of two summation forms, given by the taps and `sign` (GrainFieldV5Float32Plan): horizontal taps P, Q; vertical
// taps P', Q'; d = A + sign B with A = sum P' (sum P L), B = sum Q' (sum Q L). Octave 1 is the Gaussian g1.
// F = m0 d + m1 C (the unbounded field; the gain kernel bounds it). Every sum ascending, fma; the CPU twin
// GrainFieldV5Float performs the same operations in the same order.
struct TRGrainV5Uniforms {
    int latticeX0;          // the region's lattice rectangle (absolute lattice columns and rows)
    int latticeY0;
    uint latticeWidth;
    uint latticeHeight;
    uint columns;           // crop-frame columns of the region (the qx table's length)
    uint rows;              // crop-frame rows of this band
    uint bandRow0;          // the band's first row in the region's qy table
    int bandLatticeY0;      // the band's first lattice row (absolute) and its lattice row count
    uint bandLatticeHeight;
    float m0;               // float(mix0 n0), float(mix1 n1)
    float m1;
    float sign;             // -1: the difference of two convolutions; +1: the separable identity
    uint countX0;           // tap counts: octave 0 (P, Q padded to one length) and octave 1, per axis
    uint countX1;
    uint countY0;
    uint countY1;
    uint offsetPX;          // offsets into the tap buffer
    uint offsetQX;
    uint offsetG1X;
    uint offsetPY;
    uint offsetQY;
    uint offsetG1Y;
    int kx0;                // the region's crop-frame rectangle origin
    int ky0;
    int p00x;               // output-local (u, v) -> crop frame: kx = p00x + ax u + bx v, ky = p00y + ay u + by v
    int p00y;
    int ax;
    int bx;
    int ay;
    int by;
    uint outputWidth;       // the region's size in the output frame
    uint outputHeight;
};

// Pass 1: for every lattice row of the band and crop-frame column, the horizontal sums: z = 0 writes planes 0 (P) and
// 1 (Q) of octave 0; z = 1 writes plane 2 (g1) of octave 1.
kernel void trGrainV5Horizontal(device const float *lattice [[buffer(0)]],
                                constant float *taps [[buffer(1)]],
                                device const int *qx [[buffer(2)]],
                                device float *sums [[buffer(3)]],
                                constant TRGrainV5Uniforms &u [[buffer(4)]],
                                uint3 gid [[thread_position_in_grid]]) {
    uint column = gid.x;
    if (column >= u.columns || gid.y >= u.bandLatticeHeight || gid.z > 1u) { return; }
    uint octave = gid.z;
    uint latticeRow = uint(u.bandLatticeY0 - u.latticeY0) + gid.y;
    device const float *line = lattice + (octave * u.latticeHeight + latticeRow) * u.latticeWidth;
    uint plane = u.bandLatticeHeight * u.columns;
    uint index = gid.y * u.columns + column;
    if (octave == 0u) {
        uint count = u.countX0;
        int first = qx[column] - int(count - 1u) / 2 - u.latticeX0;
        constant float *p = taps + u.offsetPX;
        constant float *q = taps + u.offsetQX;
        float a = 0.0f;
        for (uint n = 0u; n < count; n++) { a = fma(p[n], line[first + int(n)], a); }
        float b = 0.0f;
        for (uint n = 0u; n < count; n++) { b = fma(q[n], line[first + int(n)], b); }
        sums[index] = a;
        sums[plane + index] = b;
    } else {
        uint count = u.countX1;
        int first = qx[column] - int(count - 1u) / 2 - u.latticeX0;
        constant float *g = taps + u.offsetG1X;
        float c = 0.0f;
        for (uint n = 0u; n < count; n++) { c = fma(g[n], line[first + int(n)], c); }
        sums[2u * plane + index] = c;
    }
}

inline float trGrainV5Vertical1(device const float *sums, constant float *taps, uint offset, uint count, uint plane,
                                constant TRGrainV5Uniforms &u, uint column, int qyRow) {
    int start = qyRow - int(count - 1u) / 2 - u.bandLatticeY0;
    device const float *base = sums + plane * u.bandLatticeHeight * u.columns;
    float s = 0.0f;
    for (uint m = 0u; m < count; m++) { s = fma(taps[offset + m], base[uint(start + int(m)) * u.columns + column], s); }
    return s;
}

// Pass 2: per crop-frame pixel of the band, the vertical sums and the mix; written at its output-frame place in the
// region (the dihedral element inverted).
kernel void trGrainV5Vertical(device const float *sums [[buffer(0)]],
                              constant float *taps [[buffer(1)]],
                              device const int *qy [[buffer(2)]],
                              constant TRGrainV5Uniforms &u [[buffer(3)]],
                              texture2d<float, access::write> output [[texture(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= u.columns || gid.y >= u.rows) { return; }
    int qyRow = qy[u.bandRow0 + gid.y];
    float a = trGrainV5Vertical1(sums, taps, u.offsetPY, u.countY0, 0u, u, gid.x, qyRow);
    float b = trGrainV5Vertical1(sums, taps, u.offsetQY, u.countY0, 1u, u, gid.x, qyRow);
    float c = trGrainV5Vertical1(sums, taps, u.offsetG1Y, u.countY1, 2u, u, gid.x, qyRow);
    float d = fma(u.sign, b, a);
    float f = fma(u.m1, c, u.m0 * d);
    int dx = u.kx0 + int(gid.x) - u.p00x;
    int dy = u.ky0 + int(u.bandRow0 + gid.y) - u.p00y;
    int ou = u.ax * dx + u.ay * dy;
    int ov = u.bx * dx + u.by * dy;
    if (ou < 0 || ov < 0 || uint(ou) >= u.outputWidth || uint(ov) >= u.outputHeight) { return; }
    output.write(float4(f, 0.0f, 0.0f, 1.0f), uint2(uint(ou), uint(ov)));
}
