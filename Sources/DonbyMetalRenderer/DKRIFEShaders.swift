import Foundation

/// 32-byte uniform block for `sf_rife_prepare_input` and `sf_rife_scenecut_detect`.
internal struct DKRIFEPrepUniforms {
    var fullWidth: UInt32
    var fullHeight: UInt32
    var infWidth: UInt32
    var infHeight: UInt32
    var padWidth: UInt32
    var padHeight: UInt32
    var cutThreshold: Float
    var lumaJumpThreshold: Float
}

/// 48-byte uniform block for `sf_rife_synthesize_hdr`.
internal struct DKRIFESynthUniforms {
    var fullWidth: UInt32
    var fullHeight: UInt32
    var infWidth: UInt32
    var infHeight: UInt32
    var padWidth: UInt32
    var padHeight: UInt32
    var alpha: Float
    var cutSnapAlpha: Float
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0
    var pad2: UInt32 = 0
    var pad3: UInt32 = 0
}

/// 16-byte GPU scene-cut summary buffer shared between `sf_rife_scenecut_detect` and
/// `sf_rife_synthesize_hdr`.
public struct DKRIFESceneCutStats: Sendable, Equatable {
    public var isCut: UInt32 = 0
    public var mad: Float = 0
    public var lumaJump: Float = 0
    public var pad: UInt32 = 0

    public init(isCut: UInt32 = 0, mad: Float = 0, lumaJump: Float = 0, pad: UInt32 = 0) {
        self.isCut = isCut
        self.mad = mad
        self.lumaJump = lumaJump
        self.pad = pad
    }
}

/// Embedded MSL compute kernels for HDR/EDR-lossless RIFE input preparation, fast GPU
/// scene-cut detection, and full-resolution linear Display P3 synthesis.
internal enum DKRIFEShaders {
    static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct DKRIFEPrepUniforms {
        uint fullWidth;
        uint fullHeight;
        uint infWidth;
        uint infHeight;
        uint padWidth;
        uint padHeight;
        float cutThreshold;
        float lumaJumpThreshold;
    };

    struct DKRIFESynthUniforms {
        uint fullWidth;
        uint fullHeight;
        uint infWidth;
        uint infHeight;
        uint padWidth;
        uint padHeight;
        float alpha;
        float cutSnapAlpha;
        uint pad0;
        uint pad1;
        uint pad2;
        uint pad3;
    };

    struct DKRIFESceneCutStats {
        uint isCut;
        float mad;
        float lumaJump;
        uint pad;
    };

    // Smooth C1 HDR highlight roll-off (identity on [0, 0.8], asymptotes toward 1.0 for > 1.0
    // linear EDR highlights) followed by sRGB gamma for RIFE neural optical-flow input.
    static inline float3 linearP3ToRIFESRGB(float3 rgb) {
        float3 c = max(rgb, float3(0.0));
        float3 excess = max(c - float3(0.8), float3(0.0));
        float3 rolled = select(c, float3(0.8) + float3(0.2) * (excess / (excess + float3(0.2))), c > float3(0.8));
        return pow(clamp(rolled, 0.0, 1.0), float3(1.0 / 2.2));
    }

    // Downsamples full-res linear Display P3 .rgba16Float into planar NCHW [3, padH, padW] Float32
    // with border-replicate padding outside [0, infW) x [0, infH).
    kernel void sf_rife_prepare_input(
        texture2d<float, access::sample> srcRGBA [[texture(0)]],
        device float* outPlanar [[buffer(0)]],
        constant DKRIFEPrepUniforms& u [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.padWidth || gid.y >= u.padHeight) return;

        constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
        uint cx = min(gid.x, max(1u, u.infWidth) - 1u);
        uint cy = min(gid.y, max(1u, u.infHeight) - 1u);

        float invW = 1.0 / float(max(1u, u.infWidth));
        float invH = 1.0 / float(max(1u, u.infHeight));
        float2 uv = float2((float(cx) + 0.5) * invW, (float(cy) + 0.5) * invH);

        // 4-tap tent prefilter to avoid aliasing when downscaling 4K/1080p to 512-640px.
        float2 d = float2(0.25 * invW, 0.25 * invH);
        float3 rgb = 0.25 * (
            srcRGBA.sample(linSamp, uv + float2(-d.x, -d.y)).rgb +
            srcRGBA.sample(linSamp, uv + float2( d.x, -d.y)).rgb +
            srcRGBA.sample(linSamp, uv + float2(-d.x,  d.y)).rgb +
            srcRGBA.sample(linSamp, uv + float2( d.x,  d.y)).rgb
        );

        float3 srgb = linearP3ToRIFESRGB(rgb);
        uint planeStride = u.padWidth * u.padHeight;
        uint idx = gid.y * u.padWidth + gid.x;
        outPlanar[idx] = srgb.r;
        outPlanar[planeStride + idx] = srgb.g;
        outPlanar[2u * planeStride + idx] = srgb.b;
    }

    // Fast single-threadgroup (64-thread) MAD & luma-jump scene-cut detector across a 64x36
    // sample grid over the active [0, infW) x [0, infH) region (excluding letterbox black bars).
    kernel void sf_rife_scenecut_detect(
        device const float* prevPlanar [[buffer(0)]],
        device const float* currPlanar [[buffer(1)]],
        device DKRIFESceneCutStats* outStats [[buffer(2)]],
        constant DKRIFEPrepUniforms& u [[buffer(3)]],
        uint tid [[thread_index_in_threadgroup]]
    ) {
        threadgroup float shDiff[64];
        threadgroup float shL0[64];
        threadgroup float shL1[64];
        threadgroup float shCount[64];

        uint planeStride = u.padWidth * u.padHeight;
        uint infW = max(1u, u.infWidth);
        uint infH = max(1u, u.infHeight);
        uint colX = min(infW - 1u, (tid * infW + (infW >> 1)) / 64u);

        float localDiff = 0.0;
        float localL0 = 0.0;
        float localL1 = 0.0;
        float localCnt = 0.0;

        for (uint row = 0u; row < 36u; ++row) {
            uint rowY = min(infH - 1u, (row * infH + (infH >> 1)) / 36u);
            uint idx = rowY * u.padWidth + colX;

            float3 c0 = float3(prevPlanar[idx], prevPlanar[planeStride + idx], prevPlanar[2u * planeStride + idx]);
            float3 c1 = float3(currPlanar[idx], currPlanar[planeStride + idx], currPlanar[2u * planeStride + idx]);

            float l0 = dot(c0, float3(0.2126, 0.7152, 0.0722));
            float l1 = dot(c1, float3(0.2126, 0.7152, 0.0722));

            // Exclude 2.39:1 letterbox black bars where both frames are near-black.
            if (max(l0, l1) < 0.03) continue;

            float3 diff = abs(c0 - c1);
            localDiff += dot(diff, float3(0.299, 0.587, 0.114));
            localL0 += l0;
            localL1 += l1;
            localCnt += 1.0;
        }

        shDiff[tid] = localDiff;
        shL0[tid] = localL0;
        shL1[tid] = localL1;
        shCount[tid] = localCnt;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (uint stride = 32u; stride > 0u; stride >>= 1u) {
            if (tid < stride) {
                shDiff[tid] += shDiff[tid + stride];
                shL0[tid] += shL0[tid + stride];
                shL1[tid] += shL1[tid + stride];
                shCount[tid] += shCount[tid + stride];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        if (tid == 0u) {
            float cnt = max(shCount[0], 1.0);
            float mad = shDiff[0] / cnt;
            float lumaJump = abs(shL0[0] - shL1[0]) / cnt;
            uint isCut = (mad > u.cutThreshold || lumaJump > u.lumaJumpThreshold) ? 1u : 0u;
            outStats->isCut = isCut;
            outStats->mad = mad;
            outStats->lumaJump = lumaJump;
            outStats->pad = 0u;
        }
    }

    static inline float samplePlanarBilinear(
        device const float* buf,
        uint channel,
        uint planeStride,
        uint padWidth,
        float fx,
        float fy,
        uint maxX,
        uint maxY
    ) {
        float cx = clamp(fx, 0.0, float(maxX));
        float cy = clamp(fy, 0.0, float(maxY));
        uint x0 = uint(floor(cx));
        uint y0 = uint(floor(cy));
        uint x1 = min(x0 + 1u, maxX);
        uint y1 = min(y0 + 1u, maxY);
        float wx = cx - float(x0);
        float wy = cy - float(y0);

        uint base = channel * planeStride;
        float v00 = buf[base + y0 * padWidth + x0];
        float v10 = buf[base + y0 * padWidth + x1];
        float v01 = buf[base + y1 * padWidth + x0];
        float v11 = buf[base + y1 * padWidth + x1];
        return mix(mix(v00, v10, wx), mix(v01, v11, wx), wy);
    }

    // Full-resolution linear Display P3 HDR/EDR-lossless synthesis from RIFE flow [4, padH, padW]
    // and mask [1, padH, padW]. Preserves >1.0 linear highlights without clipping and snaps cleanly
    // on GPU-detected scene cuts.
    kernel void sf_rife_synthesize_hdr(
        texture2d<float, access::sample> prevRGBA [[texture(0)]],
        texture2d<float, access::sample> currRGBA [[texture(1)]],
        texture2d<float, access::write> outRGBA [[texture(2)]],
        device const float* flowBuf [[buffer(0)]],
        device const float* maskBuf [[buffer(1)]],
        device const DKRIFESceneCutStats* sceneCut [[buffer(2)]],
        constant DKRIFESynthUniforms& u [[buffer(3)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.fullWidth || gid.y >= u.fullHeight) return;

        if (sceneCut->isCut != 0u) {
            float4 snapped = (u.alpha < u.cutSnapAlpha) ? prevRGBA.read(gid) : currRGBA.read(gid);
            outRGBA.write(float4(snapped.rgb, 1.0), gid);
            return;
        }

        constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
        float invFullW = 1.0 / float(max(1u, u.fullWidth));
        float invFullH = 1.0 / float(max(1u, u.fullHeight));
        float2 uv = float2((float(gid.x) + 0.5) * invFullW, (float(gid.y) + 0.5) * invFullH);

        uint infW = max(1u, u.infWidth);
        uint infH = max(1u, u.infHeight);
        uint maxX = infW - 1u;
        uint maxY = infH - 1u;
        float fx = uv.x * float(infW) - 0.5;
        float fy = uv.y * float(infH) - 0.5;

        uint planeStride = u.padWidth * u.padHeight;
        float f0x = samplePlanarBilinear(flowBuf, 0u, planeStride, u.padWidth, fx, fy, maxX, maxY);
        float f0y = samplePlanarBilinear(flowBuf, 1u, planeStride, u.padWidth, fx, fy, maxX, maxY);
        float f1x = samplePlanarBilinear(flowBuf, 2u, planeStride, u.padWidth, fx, fy, maxX, maxY);
        float f1y = samplePlanarBilinear(flowBuf, 3u, planeStride, u.padWidth, fx, fy, maxX, maxY);
        float maskLogit = samplePlanarBilinear(maskBuf, 0u, planeStride, u.padWidth, fx, fy, maxX, maxY);

        // Flow is in inference pixels: (flow_inf * full / inf) / full == flow_inf / inf.
        float2 flowScale = float2(1.0 / float(infW), 1.0 / float(infH));
        float2 uv0 = uv + float2(f0x, f0y) * flowScale;
        float2 uv1 = uv + float2(f1x, f1y) * flowScale;

        float4 w0 = prevRGBA.sample(linSamp, uv0);
        float4 w1 = currRGBA.sample(linSamp, uv1);

        float m = 1.0 / (1.0 + exp(-clamp(maskLogit, -20.0, 20.0)));
        float3 blended = w0.rgb * m + w1.rgb * (1.0 - m);
        outRGBA.write(float4(blended, 1.0), gid);
    }
    """
}
