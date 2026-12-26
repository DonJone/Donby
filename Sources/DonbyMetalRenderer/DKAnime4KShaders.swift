// Anime4K v4.0.1 Metal Compute Shaders (Clamp_Highlights + Restore_CNN_M / Restore_CNN_Soft_M +
// Upscale_CNN_x2_M / Upscale_Denoise_CNN_x2_M) with HDR-preserving linear Display P3 decomposition.
//
// MIT License (Anime4K CNN architecture & Clamp_Highlights algorithm)
// Copyright (c) 2019-2021 bloc97
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation

/// 16-byte uniform struct matching `A4KPassUniforms` in `DKAnime4KShaders.source`.
internal struct DKAnime4KPassUniforms {
    var width: UInt32
    var height: UInt32
    var weightOffsetVec4: UInt32
    /// For `a4k_restore_dense`: `0` outputs highlight-clamped perceptual sRGB for a subsequent
    /// 2x upscale pass; `1` applies inverse sRGB EOTF + HDR excess recombine for 1x restore-only.
    var flags: UInt32
}

/// Intel-safe (`.mac2`, zero `simdgroup` ops, fixed `16x16` threadgroups) Metal Shading Language
/// compute kernels implementing the official Anime4K v4.0.1 Medium CNN restoration and 2x
/// upscaling pipelines over linear Display P3 `.rgba16Float` frames with lossless EDR preservation.
internal enum DKAnime4KShaders {
    static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct A4KPassUniforms {
        uint width;
        uint height;
        uint weightOffsetVec4;
        uint flags;
    };

    static_assert(sizeof(A4KPassUniforms) == 16, "A4KPassUniforms size mismatch");

    // Exact IEC 61966-2-1 linear -> perceptual sRGB OETF on [0, 1].
    inline float3 a4k_linear_to_srgb(float3 c) {
        c = clamp(c, 0.0f, 1.0f);
        float3 lo = c * 12.92f;
        float3 hi = 1.055f * pow(max(c, 1e-12f), 1.0f / 2.4f) - 0.055f;
        return select(hi, lo, c <= 0.0031308f);
    }

    // Exact IEC 61966-2-1 perceptual sRGB -> linear EOTF on [0, 1].
    inline float3 a4k_srgb_to_linear(float3 c) {
        c = clamp(c, 0.0f, 1.0f);
        float3 lo = c / 12.92f;
        float3 hi = pow(max((c + 0.055f) / 1.055f, 0.0f), 2.4f);
        return select(hi, lo, c <= 0.04045f);
    }

    inline float a4k_luma(float3 rgb) {
        return dot(float3(0.299f, 0.587f, 0.114f), rgb);
    }

    // Column-major 4x4 matrix-vector multiply (3 RGB input channels; col 3 is 0 in Layer 0).
    inline half4 a4k_mat4_mul_rgb_half(constant half4 *m, half3 v) {
        half4 r = m[0] * v.x;
        r = fma(m[1], half4(v.y), r);
        r = fma(m[2], half4(v.z), r);
        return r;
    }

    // Column-major 4x4 matrix-vector multiply in native half precision for hidden 3x3 layers.
    inline half4 a4k_mat4_mul_half(constant half4 *m, half4 v) {
        half4 r = m[0] * v.x;
        r = fma(m[1], half4(v.y), r);
        r = fma(m[2], half4(v.z), r);
        r = fma(m[3], half4(v.w), r);
        return r;
    }

    // Column-major 4x4 matrix-vector multiply in float precision for final 1x1 dense concat.
    inline float4 a4k_mat4_mul_float(constant half4 *m, float4 v) {
        float4 r = float4(m[0]) * v.x;
        r = fma(float4(m[1]), float4(v.y), r);
        r = fma(float4(m[2]), float4(v.z), r);
        r = fma(float4(m[3]), float4(v.w), r);
        return r;
    }

    // Pass 1: Split linear Display P3 HDR frame into perceptual sRGB base [0, 1] + linear HDR excess (> 1).
    kernel void a4k_prepare_srgb_and_hdr(
        texture2d<float, access::read> inLinear [[texture(0)]],
        texture2d<half, access::write> outSrgb [[texture(1)]],
        texture2d<half, access::write> outHdrExcess [[texture(2)]],
        constant A4KPassUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.width || gid.y >= u.height) {
            return;
        }
        float3 raw = inLinear.read(gid).rgb;
        float3 lin = select(float3(0.0f), max(raw, float3(0.0f)), isfinite(raw));
        float3 base = min(lin, float3(1.0f));
        float3 excess = max(lin - float3(1.0f), float3(0.0f));
        float3 srgb = a4k_linear_to_srgb(base);
        outSrgb.write(half4(half3(srgb), 1.0h), gid);
        outHdrExcess.write(half4(half3(excess), 0.0h), gid);
    }

    // Pass 2a: Anime4K Clamp_Highlights horizontal 5-tap max perceptual luma.
    kernel void a4k_statsmax_h(
        texture2d<half, access::read> inSrgb [[texture(0)]],
        texture2d<half, access::write> outStatsH [[texture(1)]],
        constant A4KPassUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.width || gid.y >= u.height) {
            return;
        }
        const int maxX = int(u.width) - 1;
        const int cx = int(gid.x);
        float maxL = 0.0f;
        for (int dx = -2; dx <= 2; ++dx) {
            uint sx = uint(clamp(cx + dx, 0, maxX));
            float3 rgb = float3(inSrgb.read(uint2(sx, gid.y)).rgb);
            maxL = max(maxL, a4k_luma(rgb));
        }
        outStatsH.write(half4(half(maxL), 0.0h, 0.0h, 0.0h), gid);
    }

    // Pass 2b: Anime4K Clamp_Highlights vertical 5-tap max perceptual luma -> 5x5 local max.
    kernel void a4k_statsmax_v(
        texture2d<half, access::read> inStatsH [[texture(0)]],
        texture2d<half, access::write> outStatsMax [[texture(1)]],
        constant A4KPassUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.width || gid.y >= u.height) {
            return;
        }
        const int maxY = int(u.height) - 1;
        const int cy = int(gid.y);
        half maxL = 0.0h;
        for (int dy = -2; dy <= 2; ++dy) {
            uint sy = uint(clamp(cy + dy, 0, maxY));
            maxL = max(maxL, inStatsH.read(uint2(gid.x, sy)).r);
        }
        outStatsMax.write(half4(maxL, 0.0h, 0.0h, 0.0h), gid);
    }

    // Pass 3: CNN Layer 0 (3x3 RGB -> 4 features) with 18x18 threadgroup shared halo tile.
    // MUST be dispatched with fixed 16x16 threadgroups.
    kernel void a4k_conv3x3_in(
        texture2d<half, access::read> inTex [[texture(0)]],
        texture2d<half, access::write> outTex [[texture(1)]],
        constant half4 *weights [[buffer(0)]],
        constant A4KPassUniforms &u [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]],
        uint2 lid [[thread_position_in_threadgroup]],
        uint2 tgp [[threadgroup_position_in_grid]]
    ) {
        threadgroup half4 tile[18][18];
        const uint tid = lid.y * 16u + lid.x;
        const int2 tileOrigin = int2(int(tgp.x) * 16 - 1, int(tgp.y) * 16 - 1);
        const int2 maxCoord = int2(int(u.width) - 1, int(u.height) - 1);

        for (uint i = tid; i < 324u; i += 256u) {
            const int ty = int(i / 18u);
            const int tx = int(i % 18u);
            const int2 p = clamp(tileOrigin + int2(tx, ty), int2(0), maxCoord);
            tile[ty][tx] = inTex.read(uint2(p));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (gid.x >= u.width || gid.y >= u.height) {
            return;
        }

        constant half4 *w = weights + u.weightOffsetVec4;
        half4 acc = w[36];

        // Tap order: [(-1,-1),(-1,0),(-1,1),(0,-1),(0,0),(0,1),(1,-1),(1,0),(1,1)]
        // where dx = ix - 1, dy = iy - 1, k = ix * 3 + iy.
        for (int ix = 0; ix < 3; ++ix) {
            for (int iy = 0; iy < 3; ++iy) {
                const uint k = uint(ix * 3 + iy);
                half3 v = tile[int(lid.y) + iy][int(lid.x) + ix].rgb;
                acc += a4k_mat4_mul_rgb_half(w + k * 4u, v);
            }
        }
        outTex.write(acc, gid);
    }

    // Pass 4: CNN Hidden Layers 1..6 (3x3 CReLU 8->4 features) with 18x18 threadgroup halo tile.
    // MUST be dispatched with fixed 16x16 threadgroups.
    kernel void a4k_conv3x3_hidden(
        texture2d<half, access::read> inTex [[texture(0)]],
        texture2d<half, access::write> outTex [[texture(1)]],
        constant half4 *weights [[buffer(0)]],
        constant A4KPassUniforms &u [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]],
        uint2 lid [[thread_position_in_threadgroup]],
        uint2 tgp [[threadgroup_position_in_grid]]
    ) {
        threadgroup half4 tile[18][18];
        const uint tid = lid.y * 16u + lid.x;
        const int2 tileOrigin = int2(int(tgp.x) * 16 - 1, int(tgp.y) * 16 - 1);
        const int2 maxCoord = int2(int(u.width) - 1, int(u.height) - 1);

        for (uint i = tid; i < 324u; i += 256u) {
            const int ty = int(i / 18u);
            const int tx = int(i % 18u);
            const int2 p = clamp(tileOrigin + int2(tx, ty), int2(0), maxCoord);
            tile[ty][tx] = inTex.read(uint2(p));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (gid.x >= u.width || gid.y >= u.height) {
            return;
        }

        constant half4 *wPos = weights + u.weightOffsetVec4;
        constant half4 *wNeg = wPos + 36;
        half4 acc = wPos[72];

        for (int ix = 0; ix < 3; ++ix) {
            for (int iy = 0; iy < 3; ++iy) {
                const uint k = uint(ix * 3 + iy);
                half4 v = tile[int(lid.y) + iy][int(lid.x) + ix];
                half4 go0 = max(v, half4(0.0h));
                half4 go1 = max(-v, half4(0.0h));
                acc += a4k_mat4_mul_half(wPos + k * 4u, go0);
                acc += a4k_mat4_mul_half(wNeg + k * 4u, go1);
            }
        }
        outTex.write(acc, gid);
    }

    // Pass 5: Restore CNN final 1x1 dense concat + residual add + Clamp_Highlights.
    // flags == 0: writes perceptual sRGB (intermediate input to Upscale_CNN_x2_M).
    // flags != 0: applies inverse sRGB EOTF + HDR excess recombine (1x restore-only output).
    kernel void a4k_restore_dense(
        texture2d<half, access::read> feat0 [[texture(0)]],
        texture2d<half, access::read> feat1 [[texture(1)]],
        texture2d<half, access::read> feat2 [[texture(2)]],
        texture2d<half, access::read> feat3 [[texture(3)]],
        texture2d<half, access::read> feat4 [[texture(4)]],
        texture2d<half, access::read> feat5 [[texture(5)]],
        texture2d<half, access::read> feat6 [[texture(6)]],
        texture2d<half, access::read> baseSrgb [[texture(7)]],
        texture2d<half, access::read> statsMax [[texture(8)]],
        texture2d<half, access::read> hdrExcess [[texture(9)]],
        texture2d<float, access::write> outTex [[texture(10)]],
        constant half4 *weights [[buffer(0)]],
        constant A4KPassUniforms &u [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.width || gid.y >= u.height) {
            return;
        }
        constant half4 *w = weights + u.weightOffsetVec4;
        float4 acc = float4(w[56]);
        float4 f;
        f = float4(feat0.read(gid)); acc += a4k_mat4_mul_float(w +  0, max(f, float4(0.0f))) + a4k_mat4_mul_float(w +  4, max(-f, float4(0.0f)));
        f = float4(feat1.read(gid)); acc += a4k_mat4_mul_float(w +  8, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 12, max(-f, float4(0.0f)));
        f = float4(feat2.read(gid)); acc += a4k_mat4_mul_float(w + 16, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 20, max(-f, float4(0.0f)));
        f = float4(feat3.read(gid)); acc += a4k_mat4_mul_float(w + 24, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 28, max(-f, float4(0.0f)));
        f = float4(feat4.read(gid)); acc += a4k_mat4_mul_float(w + 32, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 36, max(-f, float4(0.0f)));
        f = float4(feat5.read(gid)); acc += a4k_mat4_mul_float(w + 40, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 44, max(-f, float4(0.0f)));
        f = float4(feat6.read(gid)); acc += a4k_mat4_mul_float(w + 48, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 52, max(-f, float4(0.0f)));

        float3 srgb = acc.rgb + float3(baseSrgb.read(gid).rgb);
        float maxLuma = float(statsMax.read(gid).r);
        float curLuma = a4k_luma(srgb);
        float newLuma = min(curLuma, maxLuma);
        srgb = clamp(srgb - float3(curLuma - newLuma), float3(0.0f), float3(1.0f));

        if (u.flags != 0u) {
            float3 lin = a4k_srgb_to_linear(srgb);
            float3 hdr = max(float3(hdrExcess.read(gid).rgb), float3(0.0f));
            outTex.write(float4(lin + hdr, 1.0f), gid);
        } else {
            outTex.write(float4(srgb, 1.0f), gid);
        }
    }

    // Pass 6: Upscale CNN final 1x1 dense concat fused with 2x Depth-to-Space,
    // Clamp_Highlights, inverse sRGB EOTF, and bilinear HDR excess recombine.
    // Dispatched at source resolution (W x H); each thread writes its 2x2 output block into (2W x 2H).
    kernel void a4k_upscale_dense_finalize(
        texture2d<half, access::read> feat0 [[texture(0)]],
        texture2d<half, access::read> feat1 [[texture(1)]],
        texture2d<half, access::read> feat2 [[texture(2)]],
        texture2d<half, access::read> feat3 [[texture(3)]],
        texture2d<half, access::read> feat4 [[texture(4)]],
        texture2d<half, access::read> feat5 [[texture(5)]],
        texture2d<half, access::read> feat6 [[texture(6)]],
        texture2d<float, access::sample> baseSrgb [[texture(7)]],
        texture2d<float, access::sample> statsMax [[texture(8)]],
        texture2d<float, access::sample> hdrExcess [[texture(9)]],
        texture2d<float, access::write> outLinear2x [[texture(10)]],
        constant half4 *weights [[buffer(0)]],
        constant A4KPassUniforms &u [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.width || gid.y >= u.height) {
            return;
        }
        constant half4 *w = weights + u.weightOffsetVec4;
        float4 res = float4(w[56]);
        float4 f;
        f = float4(feat0.read(gid)); res += a4k_mat4_mul_float(w +  0, max(f, float4(0.0f))) + a4k_mat4_mul_float(w +  4, max(-f, float4(0.0f)));
        f = float4(feat1.read(gid)); res += a4k_mat4_mul_float(w +  8, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 12, max(-f, float4(0.0f)));
        f = float4(feat2.read(gid)); res += a4k_mat4_mul_float(w + 16, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 20, max(-f, float4(0.0f)));
        f = float4(feat3.read(gid)); res += a4k_mat4_mul_float(w + 24, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 28, max(-f, float4(0.0f)));
        f = float4(feat4.read(gid)); res += a4k_mat4_mul_float(w + 32, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 36, max(-f, float4(0.0f)));
        f = float4(feat5.read(gid)); res += a4k_mat4_mul_float(w + 40, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 44, max(-f, float4(0.0f)));
        f = float4(feat6.read(gid)); res += a4k_mat4_mul_float(w + 48, max(f, float4(0.0f))) + a4k_mat4_mul_float(w + 52, max(-f, float4(0.0f)));

        constexpr sampler linearClamp(address::clamp_to_edge, filter::linear);
        const float2 invOutSize = float2(1.0f / float(u.width * 2u), 1.0f / float(u.height * 2u));
        const float subVals[4] = { res.x, res.y, res.z, res.w };

        for (uint dy = 0u; dy < 2u; ++dy) {
            for (uint dx = 0u; dx < 2u; ++dx) {
                uint2 outCoord = uint2(gid.x * 2u + dx, gid.y * 2u + dy);
                float2 uv = (float2(outCoord) + 0.5f) * invOutSize;
                float3 base = baseSrgb.sample(linearClamp, uv).rgb;
                float c = subVals[dy * 2u + dx];
                float3 srgb = base + float3(c);

                float maxLuma = statsMax.sample(linearClamp, uv).r;
                float curLuma = a4k_luma(srgb);
                float newLuma = min(curLuma, maxLuma);
                srgb = clamp(srgb - float3(curLuma - newLuma), float3(0.0f), float3(1.0f));

                float3 lin = a4k_srgb_to_linear(srgb);
                float3 hdr = max(hdrExcess.sample(linearClamp, uv).rgb, float3(0.0f));
                outLinear2x.write(float4(lin + hdr, 1.0f), outCoord);
            }
        }
    }
    """
}
