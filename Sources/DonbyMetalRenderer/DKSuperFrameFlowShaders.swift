import Foundation

/// 64-byte uniform layout shared identically between Swift and MSL compute kernels.
internal struct DKSuperFrameUniforms {
    var alpha: Float
    var mode: UInt32
    var flowWidth: UInt32
    var flowHeight: UInt32
    var fullWidth: UInt32
    var fullHeight: UInt32
    var cutThreshold: Float
    var lumaJumpThreshold: Float
    var searchRadius: Int32
    var hasCoarse: UInt32
    var splatWidth: UInt32
    var splatHeight: UInt32
    var cutSnapAlpha: Float
    var _pad0: UInt32 = 0
    var _pad1: UInt32 = 0
    var _pad2: UInt32 = 0
}

/// 32-byte GPU-written scene-cut & global flow-quality statistics buffer (`storageModeShared`).
internal struct DKSuperFrameSceneCutStats {
    var mad: Float
    var lumaDelta: Float
    var occFailRatio: Float
    var isCut: UInt32
    var meanWarpedErr: Float
    var meanUnwarpedErr: Float
    var globalConfidence: Float
    var meanFlowGrad: Float
}

/// Optical-flow pyramid, feature extraction, occlusion consistency, and post-flow scene-cut
/// MSL compute shaders (Intel `.mac2` safe, zero `simdgroup` ops).
///
/// Canonical motion-vector sign convention used across every kernel:
/// - `fwdFlow` (`F_{0->1}` on `prev` grid): normalized UV offset FROM `prev` TO `curr` (`+v`).
///   `prev(uv)` matches `curr(uv + fwdFlow(uv))`.
/// - `bwdFlow` (`F_{1->0}` on `curr` grid): normalized UV offset FROM `curr` TO `prev` (`-v`).
///   `curr(uv)` matches `prev(uv + bwdFlow(uv))`.
/// - `alphaFlow` (`v` on intermediate `t = alpha` grid): normalized UV velocity `x_curr - x_prev`.
///   `prevUV = uv - v * alpha`, `currUV = uv + v * (1.0 - alpha)`.
internal enum DKSuperFrameFlowShaders {
    static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct DKSuperFrameUniformsMSL {
        float alpha;
        uint  mode;
        uint  flowWidth;
        uint  flowHeight;
        uint  fullWidth;
        uint  fullHeight;
        float cutThreshold;
        float lumaJumpThreshold;
        int   searchRadius;
        uint  hasCoarse;
        uint  splatWidth;
        uint  splatHeight;
        float cutSnapAlpha;
        uint  _pad0;
        uint  _pad1;
        uint  _pad2;
    };

    struct DKSuperFrameSceneCutStatsMSL {
        float mad;
        float lumaDelta;
        float occFailRatio;
        uint  isCut;
        float meanWarpedErr;
        float meanUnwarpedErr;
        float globalConfidence;
        float meanFlowGrad;
    };

    // Perceptual YCbCr feature difference (luma + chroma weighted so skin, foliage, fabric,
    // and sky stay cleanly separable even under identical exposure).
    inline float dkFeatDiff(half3 a, half3 b) {
        float3 d = fabs(float3(a) - float3(b));
        return d.x + 0.60f * d.y + 0.60f * d.z;
    }

    // Exact 19-comparator branchless median of 9 floats (Paeth 1990).
    #define DK_SWAP(a, b) { float _t = min(a, b); b = max(a, b); a = _t; }
    inline float dkMedian9(float v0, float v1, float v2,
                           float v3, float v4, float v5,
                           float v6, float v7, float v8)
    {
        DK_SWAP(v0, v1); DK_SWAP(v1, v2); DK_SWAP(v0, v1);
        DK_SWAP(v3, v4); DK_SWAP(v4, v5); DK_SWAP(v3, v4);
        DK_SWAP(v6, v7); DK_SWAP(v7, v8); DK_SWAP(v6, v7);
        DK_SWAP(v0, v3); DK_SWAP(v3, v6);
        DK_SWAP(v5, v8); DK_SWAP(v2, v5);
        DK_SWAP(v1, v4); DK_SWAP(v4, v7); DK_SWAP(v1, v4);
        DK_SWAP(v6, v4); DK_SWAP(v4, v2); DK_SWAP(v6, v4);
        return v4;
    }
    #undef DK_SWAP

    // Full-frame 9-tap (3x3 bilinear) anti-aliased perceptual YCbCr extraction with black-level
    // toe (`(sqrt((lin+0.0025)/(lin+0.2525)) - 0.0995) * 1.1105`). Suppresses 4K film grain
    // aliasing and prevents near-black shadow noise amplification while keeping HDR/SDR parity.
    kernel void sf_extract_features(texture2d<half, access::sample> srcRGBA [[texture(0)]],
                                    texture2d<half, access::write> dstFeat [[texture(1)]],
                                    uint2 gid [[thread_position_in_grid]])
    {
        uint dw = dstFeat.get_width();
        uint dh = dstFeat.get_height();
        if (gid.x >= dw || gid.y >= dh) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 dstSize = float2(float(dw), float(dh));
        float2 uv = (float2(gid) + 0.5f) / dstSize;
        float2 stepUV = 0.3333333f / dstSize;

        float3 acc = float3(0.0f);
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 o = float2(float(dx), float(dy)) * stepUV;
                acc += max(float3(srcRGBA.sample(s, uv + o).rgb), float3(0.0f));
            }
        }
        float3 lin = acc * (1.0f / 9.0f);
        float3 p = saturate((sqrt((lin + 0.0025f) / (lin + 0.2525f)) - 0.0995037f) * 1.1105f);
        float y  = dot(p, float3(0.2126f, 0.7152f, 0.0722f));
        float cb = clamp(0.5f + 0.65f * (p.b - y), 0.0f, 1.0f);
        float cr = clamp(0.5f + 0.65f * (p.r - y), 0.0f, 1.0f);
        dstFeat.write(half4(half(y), half(cb), half(cr), 1.0h), gid);
    }

    // Reusable 2x2 anti-aliased box downsample for perceptual YCbCr pyramid (L0->L1->L2->L3->64x36).
    kernel void sf_downsample_features(texture2d<half, access::sample> srcFeat [[texture(0)]],
                                       texture2d<half, access::write> dstFeat [[texture(1)]],
                                       uint2 gid [[thread_position_in_grid]])
    {
        uint dw = dstFeat.get_width();
        uint dh = dstFeat.get_height();
        if (gid.x >= dw || gid.y >= dh) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 dstSize = float2(float(dw), float(dh));
        float2 uv = (float2(gid) + 0.5f) / dstSize;
        float2 duv = 0.25f / dstSize;
        half4 f = 0.25h * (
            srcFeat.sample(s, uv + float2(-duv.x, -duv.y)) +
            srcFeat.sample(s, uv + float2( duv.x, -duv.y)) +
            srcFeat.sample(s, uv + float2(-duv.x,  duv.y)) +
            srcFeat.sample(s, uv + float2( duv.x,  duv.y))
        );
        dstFeat.write(half4(f.rgb, 1.0h), gid);
    }

    // 9-tap 3x3 perceptual YCbCr patch SAD (normalized to [0, 1] scale).
    inline float dkPatchSAD3x3(texture2d<half, access::sample> a,
                               texture2d<half, access::sample> b,
                               float2 centerA,
                               float2 centerB,
                               float2 invSize)
    {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float sad = 0.0f;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 o = float2(float(dx), float(dy));
                half3 fa = a.sample(s, (centerA + o) * invSize).rgb;
                half3 fb = b.sample(s, (centerB + o) * invSize).rgb;
                sad += dkFeatDiff(fa, fb);
            }
        }
        return sad * (1.0f / 9.0f);
    }

    // 13-tap 5x5 star perceptual YCbCr patch SAD (3x3 core + ±2 axial arms) for strong
    // aperture disambiguation and immunity to 4K film grain.
    inline float dkPatchSAD5x5(texture2d<half, access::sample> a,
                               texture2d<half, access::sample> b,
                               float2 centerA,
                               float2 centerB,
                               float2 invSize)
    {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float sad = 0.0f;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 o = float2(float(dx), float(dy));
                half3 fa = a.sample(s, (centerA + o) * invSize).rgb;
                half3 fb = b.sample(s, (centerB + o) * invSize).rgb;
                sad += dkFeatDiff(fa, fb);
            }
        }
        const float2 arms[4] = {
            float2(-2.0f, 0.0f), float2(2.0f, 0.0f),
            float2(0.0f, -2.0f), float2(0.0f, 2.0f)
        };
        for (int i = 0; i < 4; i++) {
            half3 fa = a.sample(s, (centerA + arms[i]) * invSize).rgb;
            half3 fb = b.sample(s, (centerB + arms[i]) * invSize).rgb;
            sad += dkFeatDiff(fa, fb);
        }
        return sad * (1.0f / 13.0f);
    }

    // 4-level coarse-to-fine regularized optical flow estimator (L3->L2->L1->L0).
    // Uses capped zero-motion tie-breaking (never punches static holes into fast moving faces),
    // center-preferred coarse propagation, and single-pass 3x3 polish + guarded parabolic fit at L0.
    // `u.hasCoarse`: 0 = L3 global sweep, 1 = L2/L1 5x5 coarse-to-fine, 2 = L0 fast 3x3 refine.
    kernel void sf_estimate_flow_level(texture2d<half, access::sample> srcFeat [[texture(0)]],
                                       texture2d<half, access::sample> dstFeat [[texture(1)]],
                                       texture2d<half, access::sample> coarseFlow [[texture(2)]],
                                       texture2d<half, access::write> flowOut [[texture(3)]],
                                       constant DKSuperFrameUniformsMSL &u [[buffer(0)]],
                                       uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= u.flowWidth || gid.y >= u.flowHeight) return;
        constexpr sampler sLin(address::clamp_to_edge, filter::linear);
        float2 texSize = float2(float(u.flowWidth), float(u.flowHeight));
        float2 invSize = 1.0f / texSize;
        float2 center = float2(gid) + 0.5f;
        float2 uv = center * invSize;
        float maxR = float(max(u.searchRadius, 1));

        float2 best = float2(0.0f, 0.0f);
        float2 seedV = float2(0.0f, 0.0f);

        if (u.hasCoarse == 0u) {
            // Coarsest L3 pyramid level (e.g. 80x45): full stride-1 2D sweep eliminates both
            // stride aliasing and local-minimum traps while averaging out 4K film grain.
            int rx = u.searchRadius;
            int ry = max(4, (rx * 3) / 4);
            float bestCoarse3 = dkPatchSAD3x3(srcFeat, dstFeat, center, center, invSize);
            float2 best3 = float2(0.0f, 0.0f);
            for (int dy = -ry; dy <= ry; dy++) {
                for (int dx = -rx; dx <= rx; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 cand = float2(float(dx), float(dy));
                    float tie = min(0.008f, 0.0015f * length(cand));
                    float cost = dkPatchSAD3x3(srcFeat, dstFeat, center, center + cand, invSize) + tie;
                    if (cost < bestCoarse3) {
                        bestCoarse3 = cost;
                        best3 = cand;
                    }
                }
            }
            float bestCost = dkPatchSAD5x5(srcFeat, dstFeat, center, center, invSize);
            float cand5 = dkPatchSAD5x5(srcFeat, dstFeat, center, center + best3, invSize)
                        + min(0.008f, 0.0015f * length(best3));
            if (cand5 < bestCost) {
                bestCost = cand5;
                best = best3;
            }
            // Consistent 5x5 8-neighbor 1px polish around L3 seed.
            float2 bestInt = best;
            for (int dy = -1; dy <= 1; dy++) {
                for (int dx = -1; dx <= 1; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 cand = clamp(bestInt + float2(float(dx), float(dy)), float2(-maxR), float2(maxR));
                    float cost = dkPatchSAD5x5(srcFeat, dstFeat, center, center + cand, invSize)
                               + min(0.008f, 0.0015f * length(cand));
                    if (cost < bestCost) { bestCost = cost; best = cand; }
                }
            }
        } else if (u.hasCoarse == 1u) {
            // Intermediate levels (L2/L1): start from smooth bilinear coarseFlow(uv) (bias 0),
            // allow 4 coarse neighbors with small bias (0.004) to align true silhouettes without
            // jittering flat faces, and test (0,0) only with an explicit margin (0.012).
            float2 coarseInv = 1.0f / float2(float(coarseFlow.get_width()), float(coarseFlow.get_height()));
            float2 c0v = float2(coarseFlow.sample(sLin, uv).xy) * texSize;
            best = c0v;
            float bestCost = dkPatchSAD5x5(srcFeat, dstFeat, center, center + c0v, invSize);

            const float2 cOffs[4] = {
                float2(-1.0f, 0.0f), float2(1.0f, 0.0f),
                float2(0.0f, -1.0f), float2(0.0f, 1.0f)
            };
            for (int i = 0; i < 4; i++) {
                float2 cuv = clamp(uv + cOffs[i] * coarseInv, float2(0.0f), float2(1.0f));
                float2 cand = float2(coarseFlow.sample(sLin, cuv).xy) * texSize;
                float cost = dkPatchSAD5x5(srcFeat, dstFeat, center, center + cand, invSize) + 0.004f;
                if (cost < bestCost) {
                    bestCost = cost;
                    best = cand;
                }
            }
            // Allow (0,0) only at L2 (searchRadius >= 2) when static background beats coarse decisively.
            if (u.searchRadius >= 2) {
                float zeroCost = dkPatchSAD5x5(srcFeat, dstFeat, center, center, invSize) + 0.012f;
                if (zeroCost < bestCost) {
                    bestCost = zeroCost;
                    best = float2(0.0f);
                }
            }
            seedV = best;
            const float coarseReg = 0.0040f;

            // Diamond step=2 (when searchRadius >= 2) + 8-neighbor 1px polish (all 5x5).
            if (u.searchRadius >= 2) {
                const float2 dirs2[4] = { float2(2.0f, 0.0f), float2(-2.0f, 0.0f), float2(0.0f, 2.0f), float2(0.0f, -2.0f) };
                for (int i = 0; i < 4; i++) {
                    float2 cand = best + dirs2[i];
                    float cost = dkPatchSAD5x5(srcFeat, dstFeat, center, center + cand, invSize)
                               + coarseReg * length(cand - seedV);
                    if (cost < bestCost) { bestCost = cost; best = cand; }
                }
            }
            float2 bestInt = best;
            for (int dy = -1; dy <= 1; dy++) {
                for (int dx = -1; dx <= 1; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 cand = bestInt + float2(float(dx), float(dy));
                    float cost = dkPatchSAD5x5(srcFeat, dstFeat, center, center + cand, invSize)
                               + coarseReg * length(cand - seedV);
                    if (cost < bestCost) { bestCost = cost; best = cand; }
                }
            }
        } else {
            // Finest level L0 (`hasCoarse == 2`): fast single-pass 3x3 metric (saves ~65% L0
            // texture bandwidth while sharpening eyes/lips), strongly anchored to smooth L1 flow.
            float2 coarseInv = 1.0f / float2(float(coarseFlow.get_width()), float(coarseFlow.get_height()));
            float2 c0v = float2(coarseFlow.sample(sLin, uv).xy) * texSize;
            best = c0v;
            float bestCost = dkPatchSAD3x3(srcFeat, dstFeat, center, center + c0v, invSize);

            const float2 cOffs[4] = {
                float2(-1.0f, 0.0f), float2(1.0f, 0.0f),
                float2(0.0f, -1.0f), float2(0.0f, 1.0f)
            };
            for (int i = 0; i < 4; i++) {
                float2 cuv = clamp(uv + cOffs[i] * coarseInv, float2(0.0f), float2(1.0f));
                float2 cand = float2(coarseFlow.sample(sLin, cuv).xy) * texSize;
                float cost = dkPatchSAD3x3(srcFeat, dstFeat, center, center + cand, invSize) + 0.005f;
                if (cost < bestCost) {
                    bestCost = cost;
                    best = cand;
                }
            }
            seedV = best;
            const float coarseReg = 0.0065f;
            float2 bestInt = best;
            for (int dy = -1; dy <= 1; dy++) {
                for (int dx = -1; dx <= 1; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 cand = bestInt + float2(float(dx), float(dy));
                    float cost = dkPatchSAD3x3(srcFeat, dstFeat, center, center + cand, invSize)
                               + coarseReg * length(cand - seedV);
                    if (cost < bestCost) { bestCost = cost; best = cand; }
                }
            }
        }

        // Guarded parabolic sub-pixel refinement: only applies when `best` is a strict local
        // minimum with sufficient texture curvature, preventing film-grain jitter on smooth skin.
        float c0 = dkPatchSAD3x3(srcFeat, dstFeat, center, center + best, invSize);
        float cL = dkPatchSAD3x3(srcFeat, dstFeat, center, center + best + float2(-1.0f, 0.0f), invSize);
        float cR = dkPatchSAD3x3(srcFeat, dstFeat, center, center + best + float2( 1.0f, 0.0f), invSize);
        float cU = dkPatchSAD3x3(srcFeat, dstFeat, center, center + best + float2(0.0f, -1.0f), invSize);
        float cD = dkPatchSAD3x3(srcFeat, dstFeat, center, center + best + float2(0.0f,  1.0f), invSize);
        float denomX = cL + cR - 2.0f * c0;
        float denomY = cU + cD - 2.0f * c0;
        float subX = (c0 < cL && c0 < cR && denomX > 1.5e-3f) ? clamp(0.5f * (cL - cR) / denomX, -0.5f, 0.5f) : 0.0f;
        float subY = (c0 < cU && c0 < cD && denomY > 1.5e-3f) ? clamp(0.5f * (cU - cD) / denomY, -0.5f, 0.5f) : 0.0f;
        best += float2(subX, subY);

        half2 outUV = half2(best * invSize);
        flowOut.write(half4(outUV.x, outUV.y, 0.0h, 1.0h), gid);
    }

    // Image-guided variational flow diffusion with color-gated outlier protection.
    // Deliberately omits cliff-locking `exp(-dv)` so multi-pixel wrong-flow islands on smooth
    // skin, cloth, and bokeh diffuse completely away into a smooth rubber-sheet flow while
    // `exp(-dl * 16)` preserves sharp motion boundaries along true object silhouettes.
    // `u.hasCoarse`: 1 = apply color-gated 3x3 median pre-reject (for L3/L2), 0 = pure diffusion.
    kernel void sf_smooth_flow_level(texture2d<half, access::read> flowIn [[texture(0)]],
                                     texture2d<half, access::read> guideFeat [[texture(1)]],
                                     texture2d<half, access::write> flowOut [[texture(2)]],
                                     constant DKSuperFrameUniformsMSL &u [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]])
    {
        uint w = flowIn.get_width();
        uint h = flowIn.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int2 maxIdx = int2(int(w) - 1, int(h) - 1);

        float vx[9];
        float vy[9];
        half3 nFeat[9];
        int k = 0;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                int2 p = clamp(int2(gid) + int2(dx, dy), int2(0), maxIdx);
                float2 v = float2(flowIn.read(uint2(p)).xy);
                vx[k] = v.x;
                vy[k] = v.y;
                nFeat[k] = guideFeat.read(uint2(p)).rgb;
                k++;
            }
        }

        half3 cFeat = nFeat[4];
        int similarCount = 0;
        for (int i = 0; i < 9; i++) {
            if (dkFeatDiff(nFeat[i], cFeat) < 0.08f) {
                similarCount++;
            }
        }

        // At coarsest levels, replace isolated single-pixel spikes ONLY inside uniform regions
        // (`similarCount >= 5`), never eroding thin moving arms or small foreground circles.
        float2 centerV = float2(vx[4], vy[4]);
        if (u.hasCoarse != 0u && similarCount >= 5) {
            float2 med = float2(
                dkMedian9(vx[0], vx[1], vx[2], vx[3], vx[4], vx[5], vx[6], vx[7], vx[8]),
                dkMedian9(vy[0], vy[1], vy[2], vy[3], vy[4], vy[5], vy[6], vy[7], vy[8])
            );
            vx[4] = med.x;
            vy[4] = med.y;
            centerV = med;
        }

        const float spatialW[9] = {
            0.55f, 0.85f, 0.55f,
            0.85f, 1.35f, 0.85f,
            0.55f, 0.85f, 0.55f
        };
        float2 sum = float2(0.0f);
        float wsum = 0.0f;
        for (int i = 0; i < 9; i++) {
            float dl = dkFeatDiff(nFeat[i], cFeat);
            float wt = exp(-dl * 16.0f) * spatialW[i];
            sum += float2(vx[i], vy[i]) * wt;
            wsum += wt;
        }
        float2 smoothed = (wsum > 1e-4f) ? (sum / wsum) : centerV;
        flowOut.write(half4(half(smoothed.x), half(smoothed.y), 0.0h, 1.0h), gid);
    }

    // 5-tap star perceptual YCbCr residual between `a(centerA)` and `b(centerB)`.
    inline float dkStarPhotoErr(texture2d<half, access::sample> a,
                                texture2d<half, access::sample> b,
                                float2 centerA,
                                float2 centerB,
                                float2 invSize)
    {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        const float2 offs[5] = {
            float2(0.0f, 0.0f),
            float2(-1.0f, 0.0f), float2(1.0f, 0.0f),
            float2(0.0f, -1.0f), float2(0.0f, 1.0f)
        };
        float err = 0.0f;
        for (int i = 0; i < 5; i++) {
            half3 fa = a.sample(s, (centerA + offs[i]) * invSize).rgb;
            half3 fb = b.sample(s, (centerB + offs[i]) * invSize).rgb;
            err += dkFeatDiff(fa, fb);
        }
        return err * 0.2f;
    }

    // Computes bidirectional consistency reliability & 5-tap warped photometric error at L0:
    // occOut.x = relFwd, occOut.y = relBwd, occOut.z = photoFwd, occOut.w = photoBwd.
    kernel void sf_compute_occlusion(texture2d<half, access::sample> fwdFlow [[texture(0)]],
                                     texture2d<half, access::sample> bwdFlow [[texture(1)]],
                                     texture2d<half, access::sample> prevFeat [[texture(2)]],
                                     texture2d<half, access::sample> currFeat [[texture(3)]],
                                     texture2d<half, access::write> occOut [[texture(4)]],
                                     uint2 gid [[thread_position_in_grid]])
    {
        uint w = fwdFlow.get_width();
        uint h = fwdFlow.get_height();
        if (gid.x >= w || gid.y >= h) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 sizeF = float2(float(w), float(h));
        float2 invSize = 1.0f / sizeF;
        float2 center = float2(gid) + 0.5f;
        float2 uv = center * invSize;

        float2 fwd = float2(fwdFlow.read(gid).xy);
        float2 bwdAtFwd = float2(bwdFlow.sample(s, clamp(uv + fwd, float2(0.0f), float2(1.0f))).xy);
        float magF = length(fwd * sizeF);
        float errFwd = length((fwd + bwdAtFwd) * sizeF);
        float tolFwd = 1.6f + 0.08f * magF;
        float geoRelFwd = saturate(1.0f - max(0.0f, errFwd - 0.5f) / (tolFwd * 1.4f));
        float photoFwd = dkStarPhotoErr(prevFeat, currFeat, center, center + fwd * sizeF, invSize);
        float relFwd = geoRelFwd * (0.05f + 0.95f * exp(-photoFwd * 12.0f));

        float2 bwd = float2(bwdFlow.read(gid).xy);
        float2 fwdAtBwd = float2(fwdFlow.sample(s, clamp(uv + bwd, float2(0.0f), float2(1.0f))).xy);
        float magB = length(bwd * sizeF);
        float errBwd = length((bwd + fwdAtBwd) * sizeF);
        float tolBwd = 1.6f + 0.08f * magB;
        float geoRelBwd = saturate(1.0f - max(0.0f, errBwd - 0.5f) / (tolBwd * 1.4f));
        float photoBwd = dkStarPhotoErr(currFeat, prevFeat, center, center + bwd * sizeF, invSize);
        float relBwd = geoRelBwd * (0.05f + 0.95f * exp(-photoBwd * 12.0f));

        occOut.write(half4(half(relFwd), half(relBwd), half(photoFwd), half(photoBwd)), gid);
    }

    // 64 threads, 1 threadgroup, zero simdgroup ops (Intel-safe).
    // Two-stage post-flow scene-cut & global flow-quality gate. Excludes 2.39:1 black letterbox
    // bars from denominator dilution and matches L1 unwarped noise floor to 5-tap warped error.
    kernel void sf_scenecut_detect(texture2d<half, access::read> prev64x36 [[texture(0)]],
                                   texture2d<half, access::read> curr64x36 [[texture(1)]],
                                   texture2d<half, access::sample> prevFeatL1 [[texture(2)]],
                                   texture2d<half, access::sample> currFeatL1 [[texture(3)]],
                                   texture2d<half, access::sample> occTex [[texture(4)]],
                                   texture2d<half, access::sample> fwdFlow [[texture(5)]],
                                   device DKSuperFrameSceneCutStatsMSL *outStats [[buffer(0)]],
                                   constant DKSuperFrameUniformsMSL &u [[buffer(1)]],
                                   uint tid [[thread_index_in_threadgroup]])
    {
        threadgroup float madShared[64];
        threadgroup float3 deltaShared[64];
        threadgroup float validBlockShared[64];
        threadgroup float occFailShared[64];
        threadgroup float warpedShared[64];
        threadgroup float unwarpedShared[64];
        threadgroup float gradShared[64];
        threadgroup float validSampleShared[64];

        // Stage A: 16x9 macro-block perceptual YCbCr shift on 64x36 (ignoring black letterbox bars).
        float madSum = 0.0f;
        float3 deltaSum = float3(0.0f);
        float validBlocks = 0.0f;
        for (uint blk = tid; blk < 144u; blk += 64u) {
            uint bx = (blk % 16u) * 4u;
            uint by = (blk / 16u) * 4u;
            float3 pAvg = float3(0.0f);
            float3 cAvg = float3(0.0f);
            for (uint dy = 0u; dy < 4u; dy++) {
                for (uint dx = 0u; dx < 4u; dx++) {
                    uint2 p = uint2(bx + dx, by + dy);
                    pAvg += float3(prev64x36.read(p).rgb);
                    cAvg += float3(curr64x36.read(p).rgb);
                }
            }
            pAvg *= (1.0f / 16.0f);
            cAvg *= (1.0f / 16.0f);
            if (max(pAvg.x, cAvg.x) < 0.025f) continue;
            float3 d = cAvg - pAvg;
            madSum += fabs(d.x) + 0.60f * fabs(d.y) + 0.60f * fabs(d.z);
            deltaSum += d;
            validBlocks += 1.0f;
        }

        // Stage B: 32x18 = 576 post-flow samples across interior 88% of frame.
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 l0Size = float2(float(u.flowWidth), float(u.flowHeight));
        float2 invL0 = 1.0f / l0Size;
        float occFailSum = 0.0f;
        float warpedSum = 0.0f;
        float unwarpedSum = 0.0f;
        float gradSum = 0.0f;
        float validSamples = 0.0f;

        for (uint idx = tid; idx < 576u; idx += 64u) {
            uint gx = idx % 32u;
            uint gy = idx / 32u;
            float2 uv = float2(
                0.06f + 0.88f * ((float(gx) + 0.5f) / 32.0f),
                0.06f + 0.88f * ((float(gy) + 0.5f) / 18.0f)
            );
            half3 pf = prevFeatL1.sample(s, uv).rgb;
            half3 cf = currFeatL1.sample(s, uv).rgb;
            if (max(float(pf.x), float(cf.x)) < 0.025f) continue;

            float4 occ = float4(occTex.sample(s, uv));
            if (occ.x < 0.38f && occ.y < 0.38f) {
                occFailSum += 1.0f;
            }
            warpedSum += 0.5f * (occ.z + occ.w);
            unwarpedSum += dkFeatDiff(pf, cf);

            float2 f0 = float2(fwdFlow.sample(s, uv).xy);
            float2 fx = float2(fwdFlow.sample(s, uv + float2(2.0f * invL0.x, 0.0f)).xy);
            float2 fy = float2(fwdFlow.sample(s, uv + float2(0.0f, 2.0f * invL0.y)).xy);
            gradSum += 0.5f * (length((fx - f0) * l0Size) + length((fy - f0) * l0Size));
            validSamples += 1.0f;
        }

        madShared[tid] = madSum;
        deltaShared[tid] = deltaSum;
        validBlockShared[tid] = validBlocks;
        occFailShared[tid] = occFailSum;
        warpedShared[tid] = warpedSum;
        unwarpedShared[tid] = unwarpedSum;
        gradShared[tid] = gradSum;
        validSampleShared[tid] = validSamples;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (uint stride = 32; stride > 0; stride >>= 1) {
            if (tid < stride) {
                madShared[tid] += madShared[tid + stride];
                deltaShared[tid] += deltaShared[tid + stride];
                validBlockShared[tid] += validBlockShared[tid + stride];
                occFailShared[tid] += occFailShared[tid + stride];
                warpedShared[tid] += warpedShared[tid + stride];
                unwarpedShared[tid] += unwarpedShared[tid + stride];
                gradShared[tid] += gradShared[tid + stride];
                validSampleShared[tid] += validSampleShared[tid + stride];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        if (tid == 0) {
            float nb = max(validBlockShared[0], 1.0f);
            float ns = max(validSampleShared[0], 1.0f);
            float mad = madShared[0] / nb;
            float3 avgDelta = deltaShared[0] / nb;
            float lumaDelta = fabs(avgDelta.x) + 0.60f * (fabs(avgDelta.y) + fabs(avgDelta.z));
            float occFailRatio = occFailShared[0] / ns;
            float meanWarped = warpedShared[0] / ns;
            float meanUnwarped = unwarpedShared[0] / ns;
            float meanGrad = gradShared[0] / ns;
            float explainRatio = meanWarped / max(meanUnwarped, 0.02f);

            uint isCut = 0u;
            if (validSampleShared[0] >= 16.0f) {
                bool macroCut = (mad > u.cutThreshold && (explainRatio > 0.42f || occFailRatio > 0.18f))
                             || (lumaDelta > u.lumaJumpThreshold);
                bool flowCollapseCut = (occFailRatio > 0.52f && meanWarped > 0.024f && meanUnwarped > 0.055f);
                bool residualCut = (explainRatio > 0.58f && meanWarped > 0.052f && meanUnwarped > 0.065f);
                bool comboCut = (occFailRatio > 0.34f && meanWarped > 0.042f && meanUnwarped > 0.060f);
                isCut = (macroCut || flowCollapseCut || residualCut || comboCut) ? 1u : 0u;
            }

            float gConf = saturate(1.0f - occFailRatio * 1.55f)
                        * saturate(1.0f - max(0.0f, meanWarped - 0.022f) * 12.0f);

            outStats[0].mad = mad;
            outStats[0].lumaDelta = lumaDelta;
            outStats[0].occFailRatio = occFailRatio;
            outStats[0].isCut = isCut;
            outStats[0].meanWarpedErr = meanWarped;
            outStats[0].meanUnwarpedErr = meanUnwarped;
            outStats[0].globalConfidence = gConf;
            outStats[0].meanFlowGrad = meanGrad;
        }
    }
    """
}
