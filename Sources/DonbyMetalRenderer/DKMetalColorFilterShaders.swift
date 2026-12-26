import Foundation

/// Stage 3 Metal color rendition shader library (`apply_color_mode`) spliced into
/// `DKMetalLayerView.metalShaderSource`.
///
/// Color filters operate in linear Display P3 (`1.0 == 203 nit` reference diffuse white)
/// after Stage 1 dynamic-range/DoVi tone mapping and Stage 2 dynamic-range boost.
/// Every preset guarantees:
/// - Exact black floor (`L == 0 -> 0`) so OLED/Mini-LED letterboxes stay pure black.
/// - Strictly monotonic luminance shaping with C1 continuity across `L == 1.0` into EDR.
/// - Adaptive vibrance with `itm_skin_mask` skin-tone protection and shadow chroma guard.
/// - Luminance-preserving Display P3 negative-channel and peak-ceiling containment.
enum DKMetalColorFilterShaders {
    nonisolated static let source = """
    struct DKVividColorPresetMSL {
        float blackToe;
        float shadowRollIn;
        float liftHDR;
        float liftSDR;
        float liftDecay;
        float contrast;
        float satGain;
        float vibrance;
        float skinProtect;
        float3 hiTint;
        float3 loTint;
    };

    // C1-continuous hyperbolic highlight/gamut shoulder cap: identity below knee,
    // exact slope 1.0 at knee, strictly monotonic, asymptotically bounded by ceiling.
    inline float dk_tanh_shoulder_cap(float x, float ceiling, float kneeRatio) {
        float knee = ceiling * kneeRatio;
        if (x <= knee) {
            return x;
        }
        float span = max(ceiling - knee, 1e-4f);
        return knee + span * tanh((x - knee) / span);
    }

    inline float3 apply_vivid_color_filter(float3 p3,
                                           bool isHDRBase,
                                           float ceiling,
                                           DKVividColorPresetMSL preset) {
        const float3 kP3Lum = float3(0.22897456f, 0.69173852f, 0.07928691f);
        float3 safeP3 = max(p3, 0.0f);
        float L = dot(safeP3, kP3Lum);
        if (L <= 1e-6f) {
            return float3(0.0f);
        }

        // 1. Black-floor toe keeps near-black compression noise and letterbox bars clean.
        float toe = 1.0f - preset.blackToe * smoothstep(0.065f, 0.0f, L);
        float L1 = L * toe;

        // 2. Strictly monotonic perceptual midtone exposure lift anchored above pure black.
        float anchor = smoothstep(0.002f, preset.shadowRollIn, L1);
        float lift = isHDRBase ? preset.liftHDR : preset.liftSDR;
        float L2 = L1 * (1.0f + (lift * anchor) / (1.0f + preset.liftDecay * L1));

        // 3. C1-continuous perceptual midtone S-curve on [0, 1] seamlessly extending into EDR > 1.
        float L_out = L2;
        if (preset.contrast > 0.0f) {
            if (L2 <= 1.0f) {
                float pw = pow(L2, 1.0f / 2.2f);
                float s = pw * pw * (3.0f - 2.0f * pw);
                float pOut = mix(pw, s, preset.contrast);
                L_out = pow(pOut, 2.2f);
            } else {
                float slope = mix(1.0f - preset.contrast, 1.0f, smoothstep(1.0f, 2.0f, L2));
                L_out = 1.0f + (L2 - 1.0f) * slope;
            }
        }
        L_out = dk_tanh_shoulder_cap(L_out, ceiling, 0.86f);
        float3 c = safeP3 * (L_out / L);

        // 4. Optional luminance-normalized split-tone balance, tapering cleanly near ceiling white.
        float whiteFade = 1.0f - smoothstep(ceiling * 0.82f, ceiling * 0.99f, L_out);
        float hiWeight = smoothstep(0.18f, 0.85f, L_out) * whiteFade;
        float loWeight = 1.0f - smoothstep(0.02f, 0.22f, L_out);
        float3 tint = float3(1.0f)
            + (preset.hiTint - float3(1.0f)) * hiWeight
            + (preset.loTint - float3(1.0f)) * loWeight;
        float3 tinted = c * tint;
        float Lt = dot(tinted, kP3Lum);
        if (Lt > 1e-6f) {
            c = tinted * (L_out / Lt);
        }

        // 5. Adaptive vibrance + saturation with skin-tone protection, shadow noise guard,
        //    and highlight desaturation roll-off.
        float Lc = dot(c, kP3Lum);
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float sat = (mx - mn) / max(mx, 1e-4f);
        float3 dir = c / max(Lc, 1e-4f);
        float skin = itm_skin_mask(dir);

        float rawGain = preset.satGain + preset.vibrance * (1.0f - sat) * (1.0f - sat * 0.35f);
        float skinGain = mix(rawGain, 1.0f + (rawGain - 1.0f) * (1.0f - preset.skinProtect), skin);
        float hiRoll = smoothstep(max(ceiling * 0.65f, 0.72f), max(ceiling * 0.98f, 1.15f), Lc);
        float finalGain = mix(skinGain, 1.0f, hiRoll * 0.65f);
        float loGuard = smoothstep(0.002f, 0.025f, Lc);
        finalGain = mix(1.0f, finalGain, loGuard);

        float3 graded = Lc + (c - Lc) * finalGain;

        // 6. Luminance-preserving Display P3 lower and upper gamut containment
        //    (avoids negative-channel clipping and never double-compresses neutral whites).
        float minG = min(graded.r, min(graded.g, graded.b));
        if (minG < 0.0f && Lc > 1e-5f) {
            float t = clamp(Lc / (Lc - minG), 0.0f, 1.0f);
            graded = mix(float3(Lc), graded, t);
        }
        graded = max(graded, 0.0f);

        float maxG = max(graded.r, max(graded.g, graded.b));
        float room = max(ceiling - Lc, 0.0f);
        float delta = maxG - Lc;
        if (delta > room * 0.75f && delta > 1e-5f) {
            float cappedDelta = (room > 1e-4f) ? dk_tanh_shoulder_cap(delta, room, 0.75f) : 0.0f;
            float scale = cappedDelta / delta;
            graded = Lc + (graded - Lc) * scale;
        }
        return clamp(graded, float3(0.0f), float3(ceiling));
    }

    // Stage 3: Color rendition mode (vivid/bright presets + Display P3 photometric monochrome)
    inline float3 apply_color_mode(float3 p3, bool isHDRBase, constant DKToneMapConstantsMSL &tm) {
        if (tm.colorMode == 0u) {
            return p3;
        }
        bool allowEDR = isHDRBase || (tm.dynamicRangeBoost != 0u && tm.physicalHeadroom > 1.05f && tm.dynamicRange != 3u);
        float ceiling = allowEDR ? max(tm.physicalHeadroom, 1.0f) : 1.0f;

        if (tm.colorMode == 1u || tm.colorMode == 2u) {
            const float3 kP3Lum = float3(0.22897456f, 0.69173852f, 0.07928691f);
            float L = max(dot(max(p3, 0.0f), kP3Lum), 0.0f);
            float baseL = min(L, 1.0f);
            float p = pow(baseL, 1.0f / 2.2f);
            float s1 = p * p * (3.0f - 2.0f * p);
            float L_out;
            if (tm.colorMode == 1u) {
                float pOut = mix(p, s1, 0.28f);
                L_out = pow(pOut, 2.2f);
                if (L > 1.0f) {
                    L_out = 1.0f + (L - 1.0f) * 0.90f;
                }
            } else {
                float s2 = s1 * s1 * (3.0f - 2.0f * s1);
                float pOut = mix(p, s2, 0.65f);
                L_out = pow(pOut, 2.2f);
                if (L > 1.0f) {
                    L_out = 1.0f + (L - 1.0f) * 0.95f;
                }
            }
            return float3(soft_knee_cap(L_out, ceiling));
        }

        DKVividColorPresetMSL preset;
        if (tm.colorMode == 3u) {
            // Bright & Clear: opens dim DV/HDR midtones & shadows cleanly with natural skin tones.
            preset = {
                0.00f, 0.018f, 0.62f, 0.22f, 0.85f, 0.06f,
                1.06f, 0.16f, 0.75f,
                float3(1.000f, 1.000f, 1.000f),
                float3(1.000f, 1.000f, 1.000f)
            };
        } else if (tm.colorMode == 4u) {
            // Vivid: radiant midtone pop, crisp OLED blacks, and rich Display P3 vibrance.
            preset = {
                0.06f, 0.032f, 0.72f, 0.28f, 0.75f, 0.22f,
                1.18f, 0.34f, 0.62f,
                float3(1.000f, 1.000f, 1.000f),
                float3(1.000f, 1.000f, 1.000f)
            };
        } else if (tm.colorMode == 5u) {
            // Cinema Vivid: theatrical contrast, warm golden highlights, and subtle cool shadow depth.
            preset = {
                0.05f, 0.038f, 0.48f, 0.14f, 0.80f, 0.28f,
                1.15f, 0.24f, 0.68f,
                float3(1.032f, 1.004f, 0.962f),
                float3(0.985f, 0.998f, 1.022f)
            };
        } else if (tm.colorMode == 6u) {
            // Anime Pop: luminous cel highlights, high-chroma primaries, and crisp cool clarity.
            preset = {
                0.02f, 0.025f, 0.58f, 0.24f, 0.78f, 0.15f,
                1.24f, 0.42f, 0.35f,
                float3(0.992f, 1.001f, 1.016f),
                float3(1.000f, 1.000f, 1.000f)
            };
        } else {
            return p3;
        }
        return apply_vivid_color_filter(p3, isHDRBase, ceiling, preset);
    }
    """
}
