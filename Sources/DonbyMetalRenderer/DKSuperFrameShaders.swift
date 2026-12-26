import Foundation

/// Intermediate-time (`t = alpha`) L0->L0 Softmax Splatting, occluding-layer-repelled hole
/// filling, exact layer-blocked occlusion weighting, image-guided flow diffusion, and
/// full-resolution linear Display P3 MCFI synthesis shaders (Intel `.mac2` safe).
internal enum DKSuperFrameShaders {
    static let synthesisSource: String = """

    // Clears 3-channel fixed-point atomic splat buffer (sumVx, sumVy, sumW per L0 cell).
    kernel void sf_clear_splat(device atomic_int *splatBuf [[buffer(0)]],
                               constant DKSuperFrameUniformsMSL &u [[buffer(1)]],
                               uint gid [[thread_position_in_grid]])
    {
        uint total = u.splatWidth * u.splatHeight * 3u;
        if (gid >= total) return;
        atomic_store_explicit(&splatBuf[gid], 0, memory_order_relaxed);
    }

    // Overflow-proof fixed-point bilinear splat: iw = round(w * 64), iv = round(v * w * 4096),
    // decoded identically via `sumV / (sumW * 64.0)`. Tolerates >15,000 full-weight collisions.
    inline void dkBilinearSplat(device atomic_int *splatBuf,
                                uint splatW, uint splatH,
                                float2 dstPx, float2 velUV, float zWeight)
    {
        int2 base = int2(floor(dstPx));
        float2 frac = dstPx - float2(base);
        for (int dy = 0; dy <= 1; dy++) {
            int py = base.y + dy;
            if (py < 0 || py >= int(splatH)) continue;
            float wy = (dy == 0) ? (1.0f - frac.y) : frac.y;
            for (int dx = 0; dx <= 1; dx++) {
                int px = base.x + dx;
                if (px < 0 || px >= int(splatW)) continue;
                float wx = (dx == 0) ? (1.0f - frac.x) : frac.x;
                float w = zWeight * wx * wy;
                if (w < 0.03f) continue;
                int iw  = int(round(w * 64.0f));
                if (iw <= 0) continue;
                int ivx = int(round(clamp(velUV.x, -0.5f, 0.5f) * w * 4096.0f));
                int ivy = int(round(clamp(velUV.y, -0.5f, 0.5f) * w * 4096.0f));
                uint idx = (uint(py) * splatW + uint(px)) * 3u;
                atomic_fetch_add_explicit(&splatBuf[idx + 0u], ivx, memory_order_relaxed);
                atomic_fetch_add_explicit(&splatBuf[idx + 1u], ivy, memory_order_relaxed);
                atomic_fetch_add_explicit(&splatBuf[idx + 2u], iw,  memory_order_relaxed);
            }
        }
    }

    // Direct L0 -> L0 reliability-weighted Softmax Splatting of ALL reliable forward & backward
    // flow vectors to `t = alpha`. Foreground motion receives steep-but-bounded softmax priority
    // (`exp(min(magPx, 10) * 0.42) <= 66.7x`) so moving objects cleanly dominate static
    // backgrounds where they overlap at `t = alpha` without 12x12 L1 block aliasing.
    kernel void sf_splat_flow_alpha(texture2d<half, access::read> fwdFlow [[texture(0)]],
                                    texture2d<half, access::read> bwdFlow [[texture(1)]],
                                    texture2d<half, access::read> occTex [[texture(2)]],
                                    device atomic_int *splatBuf [[buffer(0)]],
                                    constant DKSuperFrameUniformsMSL &u [[buffer(1)]],
                                    uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= u.splatWidth || gid.y >= u.splatHeight) return;
        float2 l0Size = float2(float(u.splatWidth), float(u.splatHeight));
        float2 uv = (float2(gid) + 0.5f) / l0Size;
        float4 occ = float4(occTex.read(gid));

        float2 vf = float2(fwdFlow.read(gid).xy);
        float relF = smoothstep(0.08f, 0.55f, occ.x) * exp(-occ.z * 14.0f);
        if (relF > 0.015f) {
            float magF = length(vf * l0Size);
            float z = relF * (0.25f + 0.75f * occ.x) * exp(min(magF, 10.0f) * 0.42f);
            float2 dstPx = (uv + vf * u.alpha) * l0Size - 0.5f;
            dkBilinearSplat(splatBuf, u.splatWidth, u.splatHeight, dstPx, vf, z);
        }

        float2 vb = float2(bwdFlow.read(gid).xy);
        float relB = smoothstep(0.08f, 0.55f, occ.y) * exp(-occ.w * 14.0f);
        if (relB > 0.015f) {
            float magB = length(vb * l0Size);
            float z = relB * (0.25f + 0.75f * occ.y) * exp(min(magB, 10.0f) * 0.42f);
            float2 dstPx = (uv + vb * (1.0f - u.alpha)) * l0Size - 0.5f;
            dkBilinearSplat(splatBuf, u.splatWidth, u.splatHeight, dstPx, -vb, z);
        }
    }

    // Helper: reads normalized splat velocity & weight at an L0 integer coordinate.
    inline bool dkReadSplatCell(device const int *splatBuf,
                                int2 p, uint w, uint h,
                                thread float2 &outVel, thread float &outWeight)
    {
        int2 c = clamp(p, int2(0), int2(int(w) - 1, int(h) - 1));
        uint idx = (uint(c.y) * w + uint(c.x)) * 3u;
        float sumW = float(splatBuf[idx + 2u]);
        if (sumW <= 1.0f) {
            outVel = float2(0.0f);
            outWeight = 0.0f;
            return false;
        }
        outVel = float2(float(splatBuf[idx + 0u]), float(splatBuf[idx + 1u])) / (sumW * 64.0f);
        outWeight = sumW * (1.0f / 64.0f);
        return true;
    }

    // Continuous intermediate flow resolution at L0 (zero discrete 5-way 3x3 SAD lottery):
    // 1. Covered pixels use their continuous Softmax-splatted velocity directly.
    // 2. Disoccluded wake holes (`splatW < 0.15`) gather surrounding reliable neighbors while
    //    mathematically repelling the occluding foreground velocity (`vOcc`), so both static
    //    and handheld-panning shots fill wakes cleanly with true background flow.
    // 3. Computes exact layer-blocked occlusion weights (`prevBlocked`, `currBlocked`) by
    //    checking whether `fwdFlow(prevUV)` / `-bwdFlow(currUV)` belong to a different layer.
    kernel void sf_resolve_alpha_flow(texture2d<half, access::sample> prevFeat [[texture(0)]],
                                      texture2d<half, access::sample> currFeat [[texture(1)]],
                                      texture2d<half, access::sample> fwdFlow [[texture(2)]],
                                      texture2d<half, access::sample> bwdFlow [[texture(3)]],
                                      texture2d<half, access::sample> occTex [[texture(4)]],
                                      texture2d<half, access::write> alphaFlowOut [[texture(5)]],
                                      texture2d<half, access::write> alphaWeightOut [[texture(6)]],
                                      device const int *splatBuf [[buffer(0)]],
                                      constant DKSuperFrameUniformsMSL &u [[buffer(1)]],
                                      uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= u.flowWidth || gid.y >= u.flowHeight) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float2 l0Size = float2(float(u.flowWidth), float(u.flowHeight));
        float2 invL0 = 1.0f / l0Size;
        float2 center = float2(gid) + 0.5f;
        float2 uv = center * invL0;
        float a = u.alpha;
        float omA = 1.0f - a;

        float2 velSplat = float2(0.0f);
        float splatW = 0.0f;
        bool hasDirectSplat = dkReadSplatCell(splatBuf, int2(gid), u.splatWidth, u.splatHeight, velSplat, splatW);
        float2 vel = velSplat;

        // Smooth continuous transition from direct splat to neighbor hole-fill (zero binary
        // `splatW = 0.15` cliff). Only engage occluder-repulsion on genuine single-sided wakes.
        float holeMix = hasDirectSplat ? (1.0f - smoothstep(0.08f, 0.70f, splatW)) : 1.0f;
        if (holeMix > 0.005f) {
            float4 occHere = float4(occTex.read(gid));
            float2 vFwdHere = float2(fwdFlow.read(gid).xy);
            float2 vBwdHere = -float2(bwdFlow.read(gid).xy);
            float2 vOcc = (occHere.x >= occHere.y) ? vFwdHere : vBwdHere;
            bool repelActive = (splatW < 0.22f)
                            && (fabs(occHere.x - occHere.y) > 0.38f)
                            && (max(occHere.x, occHere.y) > 0.55f)
                            && (length(vOcc * l0Size) > 1.5f);

            float2 accV = float2(0.0f);
            float accW = 0.0f;
            for (int dy = -2; dy <= 2; dy++) {
                for (int dx = -2; dx <= 2; dx++) {
                    if (dx == 0 && dy == 0) continue;
                    float2 nv; float nw;
                    if (dkReadSplatCell(splatBuf, int2(gid) + int2(dx * 2, dy * 2), u.splatWidth, u.splatHeight, nv, nw) && nw > 0.20f) {
                        float repel = repelActive ? saturate(length((nv - vOcc) * l0Size) / 2.5f) : 1.0f;
                        float wt = min(nw, 4.0f) * (0.05f + 0.95f * repel);
                        accV += nv * wt;
                        accW += wt;
                    }
                }
            }
            if (accW < 0.10f) {
                const int2 wideOffs[8] = {
                    int2(-6,0), int2(6,0), int2(0,-6), int2(0,6),
                    int2(-5,-5), int2(5,-5), int2(-5,5), int2(5,5)
                };
                for (int i = 0; i < 8; i++) {
                    float2 nv; float nw;
                    if (dkReadSplatCell(splatBuf, int2(gid) + wideOffs[i], u.splatWidth, u.splatHeight, nv, nw) && nw > 0.20f) {
                        float repel = repelActive ? saturate(length((nv - vOcc) * l0Size) / 2.5f) : 1.0f;
                        float wt = min(nw, 4.0f) * (0.05f + 0.95f * repel);
                        accV += nv * wt;
                        accW += wt;
                    }
                }
            }
            float2 velHole = (accW > 1e-4f) ? (accV / accW) : (0.5f * (vFwdHere + vBwdHere));
            vel = hasDirectSplat ? mix(velSplat, velHole, holeMix) : velHole;
        }

        // High-precision continuous 4-direction 0.5px polish on all active tiers (never jumps across objects).
        if (u.mode >= 1u) {
            float2 vPx = vel * l0Size;
            float bestSAD = dkPatchSAD3x3(prevFeat, currFeat, center - vPx * a, center + vPx * omA, invL0);
            const float2 polish[4] = {
                float2(0.5f, 0.0f), float2(-0.5f, 0.0f),
                float2(0.0f, 0.5f), float2(0.0f, -0.5f)
            };
            for (int i = 0; i < 4; i++) {
                float2 cand = vel + polish[i] * invL0;
                float2 cPx = cand * l0Size;
                float sVal = dkPatchSAD3x3(prevFeat, currFeat, center - cPx * a, center + cPx * omA, invL0);
                if (sVal + 0.002f < bestSAD) {
                    bestSAD = sVal;
                    vel = cand;
                }
            }
        }

        // Exact layer-blocked occlusion weights: verify whether `prev(prevUV)` or `curr(currUV)`
        // is occupied by a DIFFERENT moving layer (`fwdAtPrev != vel` or `-bwdAtCurr != vel`).
        float2 prevUV = clamp(uv - vel * a, float2(0.0f), float2(1.0f));
        float2 currUV = clamp(uv + vel * omA, float2(0.0f), float2(1.0f));
        float4 occPrev = float4(occTex.sample(s, prevUV));
        float4 occCurr = float4(occTex.sample(s, currUV));
        float2 fwdAtPrev = float2(fwdFlow.sample(s, prevUV).xy);
        float2 bwdAtCurr = -float2(bwdFlow.sample(s, currUV).xy);

        float prevMis = length((fwdAtPrev - vel) * l0Size);
        float currMis = length((bwdAtCurr - vel) * l0Size);
        float prevBlocked = saturate((prevMis - 1.5f) / 3.0f) * saturate((occPrev.x - 0.30f) / 0.35f);
        float currBlocked = saturate((currMis - 1.5f) / 3.0f) * saturate((occCurr.y - 0.30f) / 0.35f);

        float validPrev = (1.0f - prevBlocked) * (0.28f + 0.72f * max(occPrev.x, currBlocked));
        float validCurr = (1.0f - currBlocked) * (0.28f + 0.72f * max(occCurr.y, prevBlocked));
        float rw0 = omA * (0.02f + 0.98f * validPrev);
        float rw1 = a   * (0.02f + 0.98f * validCurr);
        float rsum = max(rw0 + rw1, 1e-4f);
        float wPrev = rw0 / rsum;
        float wCurr = rw1 / rsum;

        // Warped perceptual YCbCr confidence & intermediate luma guide for `sf_smooth_alpha_flow`.
        // Never inflate confidence on hole-filled wakes or single-sided occluded seams so
        // `sf_smooth_alpha_flow` and `sf_synthesize_mcfi` can feather residual shear cleanly.
        half3 fPrev = prevFeat.sample(s, prevUV).rgb;
        half3 fCurr = currFeat.sample(s, currUV).rgb;
        float singleSidedOcc = max(prevBlocked, currBlocked);
        float warpDiff = dkFeatDiff(fPrev, fCurr);
        float endpointPhoto = wPrev * occPrev.z + wCurr * occCurr.w;
        float effErr = mix(warpDiff, endpointPhoto, singleSidedOcc * 0.70f);
        float splatConf = smoothstep(0.05f, 0.65f, splatW);
        float endpointRel = wPrev * occPrev.x + wCurr * occCurr.y;
        float rawConf = exp(-effErr * 10.0f) * (0.25f + 0.75f * endpointRel) * (0.35f + 0.65f * splatConf);
        float conf = rawConf * (1.0f - 0.45f * singleSidedOcc);
        float guideY = wPrev * float(fPrev.x) + wCurr * float(fCurr.x);

        alphaFlowOut.write(half4(half(vel.x), half(vel.y), 0.0h, 1.0h), gid);
        alphaWeightOut.write(half4(half(wPrev), half(wCurr), half(conf), half(guideY)), gid);
    }

    // Image-guided diffusion on intermediate `alphaFlow` & `alphaWeights` (NO `exp(-dv)` cliff
    // lock!). Smooths away residual velocity transitions across faces/hoods/cloaks while
    // confidence-modulated `exp(-dGuideY * edgeK)` preserves sharp moving silhouettes.
    kernel void sf_smooth_alpha_flow(texture2d<half, access::read> flowIn [[texture(0)]],
                                     texture2d<half, access::read> weightIn [[texture(1)]],
                                     texture2d<half, access::write> flowOut [[texture(2)]],
                                     texture2d<half, access::write> weightOut [[texture(3)]],
                                     constant DKSuperFrameUniformsMSL &u [[buffer(0)]],
                                     uint2 gid [[thread_position_in_grid]])
    {
        uint w = flowIn.get_width();
        uint h = flowIn.get_height();
        if (gid.x >= w || gid.y >= h) return;
        int2 maxIdx = int2(int(w) - 1, int(h) - 1);

        float4 cW = float4(weightIn.read(gid));
        float2 cV = float2(flowIn.read(gid).xy);
        float cY = cW.w;

        float2 fSum = float2(0.0f);
        float3 wSum = float3(0.0f);
        float ySum = 0.0f;
        float wtTotal = 0.0f;

        // 5x5 image-guided spatial diffusion (radius 2 when `hasCoarse == 0`, 3x3 on pass 2).
        // Confidence-modulated edge stiffness: crisp high-confidence moving boundaries stay sharp
        // (`edgeK ~ 12.5`), while low-confidence occlusion seams & shadowed folds feather smoothly.
        int rad = (u.hasCoarse == 0u) ? 2 : 1;
        for (int dy = -rad; dy <= rad; dy++) {
            for (int dx = -rad; dx <= rad; dx++) {
                int2 p = clamp(int2(gid) + int2(dx, dy), int2(0), maxIdx);
                float2 v = float2(flowIn.read(uint2(p)).xy);
                float4 wi = float4(weightIn.read(uint2(p)));
                float r2 = float(dx * dx + dy * dy);
                float dY = fabs(wi.w - cY);
                float pairConf = min(cW.z, wi.z);
                float edgeK = mix(2.0f, 12.5f, smoothstep(0.25f, 0.80f, pairConf));
                float wt = exp(-r2 * 0.30f - dY * edgeK) * (0.25f + 0.75f * wi.z);
                fSum += v * wt;
                wSum += wi.xyz * wt;
                ySum += wi.w * wt;
                wtTotal += wt;
            }
        }

        float2 smoothV = (wtTotal > 1e-4f) ? (fSum / wtTotal) : cV;
        float3 smoothW = (wtTotal > 1e-4f) ? (wSum / wtTotal) : cW.xyz;
        float smoothY  = (wtTotal > 1e-4f) ? (ySum / wtTotal) : cY;
        float normW = max(smoothW.x + smoothW.y, 1e-4f);
        float wPrev = smoothW.x / normW;
        float wCurr = smoothW.y / normW;
        float conf  = clamp(smoothW.z, 0.0f, 1.0f);

        flowOut.write(half4(half(smoothV.x), half(smoothV.y), 0.0h, 1.0h), gid);
        weightOut.write(half4(half(wPrev), half(wCurr), half(conf), half(smoothY)), gid);
    }

    // Full-resolution linear Display P3 MCFI synthesis.
    // Scene cut -> crisp whole-frame snap; otherwise pure diffeomorphic occlusion-aware warp
    // with spatially uniform whole-frame `globalConfidence` fallback only (zero per-pixel
    // unwarped fallback decals that create cookie-cutter cracked-glass seams on moving edges).
    kernel void sf_synthesize_mcfi(texture2d<half, access::sample> prevRGBA [[texture(0)]],
                                   texture2d<half, access::sample> currRGBA [[texture(1)]],
                                   texture2d<half, access::sample> alphaFlow [[texture(2)]],
                                   texture2d<half, access::sample> alphaWeights [[texture(3)]],
                                   texture2d<half, access::write> outRGBA [[texture(4)]],
                                   constant DKSuperFrameUniformsMSL &u [[buffer(0)]],
                                   constant DKSuperFrameSceneCutStatsMSL &cut [[buffer(1)]],
                                   uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= u.fullWidth || gid.y >= u.fullHeight) return;
        constexpr sampler s(address::clamp_to_edge, filter::linear);

        if (cut.isCut != 0u || cut.globalConfidence < 0.10f) {
            half4 snapped = (u.alpha < u.cutSnapAlpha) ? prevRGBA.read(gid) : currRGBA.read(gid);
            outRGBA.write(snapped, gid);
            return;
        }
        if (u.alpha <= 0.01f) {
            outRGBA.write(prevRGBA.read(gid), gid);
            return;
        }
        if (u.alpha >= 0.99f) {
            outRGBA.write(currRGBA.read(gid), gid);
            return;
        }

        float2 fullSize = float2(float(u.fullWidth), float(u.fullHeight));
        float2 halfTexel = 0.5f / fullSize;
        float2 fullUV = (float2(gid) + 0.5f) / fullSize;

        float2 vel = float2(alphaFlow.sample(s, fullUV).xy);
        float4 wInfo = float4(alphaWeights.sample(s, fullUV));
        float wNorm = max(wInfo.x + wInfo.y, 1e-4f);
        float wPrev = wInfo.x / wNorm;
        float wCurr = wInfo.y / wNorm;

        float2 prevUV = clamp(fullUV - vel * u.alpha, halfTexel, 1.0f - halfTexel);
        float2 currUV = clamp(fullUV + vel * (1.0f - u.alpha), halfTexel, 1.0f - halfTexel);

        half4 warpedPrev = prevRGBA.sample(s, prevUV);
        half4 warpedCurr = currRGBA.sample(s, currUV);
        half4 mcfi = warpedPrev * half(wPrev) + warpedCurr * half(wCurr);

        // Spatially uniform whole-frame safety blend for near-cut strobe/chaos (`gConf < 0.22`).
        float globalFallback = saturate((0.22f - cut.globalConfidence) / 0.12f) * 0.55f;
        if (globalFallback > 0.001f) {
            half4 linearDissolve = mix(prevRGBA.read(gid), currRGBA.read(gid), half(u.alpha));
            mcfi = mix(mcfi, linearDissolve, half(globalFallback));
        }

        outRGBA.write(mcfi, gid);
    }
    """

    /// Combined Metal Shading Language source compiled once per `MTLDevice`.
    static var shaderSource: String {
        DKSuperFrameFlowShaders.source + "\n" + synthesisSource
    }
}
