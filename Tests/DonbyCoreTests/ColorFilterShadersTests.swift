import Foundation
import Metal
import simd
import Testing
@testable import DonbyCore
@testable import DonbyMetalRenderer
import DonbyKernelC

@Suite("Vivid Color Filter Metal GPU Tests")
struct ColorFilterShadersTests {
    private static let p3Lum = SIMD3<Float>(0.22897456, 0.69173852, 0.07928691)

    private static func luma(_ rgb: SIMD3<Float>) -> Float {
        simd_dot(rgb, p3Lum)
    }

    private static func saturation(_ rgb: SIMD3<Float>) -> Float {
        let mx = max(rgb.x, max(rgb.y, rgb.z))
        let mn = min(rgb.x, min(rgb.y, rgb.z))
        return mx > 1e-4 ? (mx - mn) / mx : 0
    }

    /// Runs `fragment_linear_p3` on the real Metal GPU over a 1D row of linear Display P3 pixels.
    private static func runLinearP3(
        pixels: [SIMD3<Float>],
        colorMode: DKVideoColorOverride.ColorMode,
        isHDR: Bool,
        edrHeadroom: Float,
        dynamicRangeBoost: DKVideoColorOverride.DynamicRangeBoost = .off,
        dynamicRange: DKVideoColorOverride.DynamicRangeTarget = .auto,
        sceneStats: DKSceneLuminanceStats = DKSceneLuminanceStats()
    ) -> [SIMD3<Float>]? {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let pipelines = DKMetalPipelineSet.cached(
                  device: device,
                  shaderSource: DKMetalLayerView.metalShaderSource,
                  pixelFormat: .rgba16Float
              ),
              let linearPipe = pipelines.linearP3Pipeline else {
            return nil
        }

        let width = pixels.count
        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: 1,
            mipmapped: false
        )
        srcDesc.storageMode = .shared
        srcDesc.usage = [.shaderRead]

        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: 1,
            mipmapped: false
        )
        dstDesc.storageMode = .shared
        dstDesc.usage = [.renderTarget, .shaderRead]

        guard let srcTex = device.makeTexture(descriptor: srcDesc),
              let dstTex = device.makeTexture(descriptor: dstDesc),
              let cb = queue.makeCommandBuffer() else {
            return nil
        }

        var inHalf = [Float16](repeating: 0, count: width * 4)
        for (x, p) in pixels.enumerated() {
            inHalf[x * 4 + 0] = Float16(p.x)
            inHalf[x * 4 + 1] = Float16(p.y)
            inHalf[x * 4 + 2] = Float16(p.z)
            inHalf[x * 4 + 3] = 1.0
        }
        let bytesPerRow = width * 4 * MemoryLayout<Float16>.stride
        inHalf.withUnsafeBytes { raw in
            srcTex.replace(
                region: MTLRegionMake2D(0, 0, width, 1),
                mipmapLevel: 0,
                withBytes: raw.baseAddress!,
                bytesPerRow: bytesPerRow
            )
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dstTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { return nil }

        var vu = DKVertexUniforms(scale: SIMD2<Float>(1.0, 1.0), uvRect: SIMD4<Float>(0.0, 0.0, 1.0, 1.0))
        var uniforms = DKGpuColorUniforms()
        uniforms.transfer_fn = isHDR ? 1 : 0
        uniforms.use_dovi_chain = isHDR ? 1 : 0
        uniforms.edr_headroom = edrHeadroom
        let override = DKVideoColorOverride(
            dynamicRange: dynamicRange,
            dynamicRangeBoost: dynamicRangeBoost,
            colorMode: colorMode
        )
        var tm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: override,
            viewportSize: SIMD2<Float>(Float(width), 1.0),
            frameSeed: 0
        )
        var stats = sceneStats

        enc.setRenderPipelineState(linearPipe)
        enc.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
        enc.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        enc.setFragmentBytes(&stats, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        var outHalf = [Float16](repeating: 0, count: width * 4)
        outHalf.withUnsafeMutableBytes { raw in
            dstTex.getBytes(
                raw.baseAddress!,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, width, 1),
                mipmapLevel: 0
            )
        }
        return (0..<width).map { x in
            SIMD3<Float>(
                Float(outHalf[x * 4 + 0]),
                Float(outHalf[x * 4 + 1]),
                Float(outHalf[x * 4 + 2])
            )
        }
    }

    @Test func vividPresetsLiftDoViMidtonesPreserveBlackFloorAndEDRHeadroom() {
        let probes: [SIMD3<Float>] = [
            SIMD3<Float>(0.0, 0.0, 0.0),      // 0: pure letterbox black
            SIMD3<Float>(0.02, 0.02, 0.02),   // 1: deep shadow
            SIMD3<Float>(0.20, 0.20, 0.20),   // 2: typical DV midtone
            SIMD3<Float>(0.36, 0.22, 0.14),   // 3: human skin tone
            SIMD3<Float>(0.12, 0.28, 0.10),   // 4: lush foliage green
            SIMD3<Float>(2.00, 2.00, 2.00),   // 5: bright HDR specular
        ]
        guard let original = Self.runLinearP3(pixels: probes, colorMode: .original, isHDR: true, edrHeadroom: 3.0) else {
            return
        }

        // Original stays identity on linear P3 input.
        #expect(abs(Self.luma(original[2]) - 0.20) < 0.005)
        #expect(abs(Self.luma(original[5]) - 2.00) < 0.02)

        let vividModes: [DKVideoColorOverride.ColorMode] = [.bright, .vivid, .cinemaWarm, .anime]
        var outputs: [DKVideoColorOverride.ColorMode: [SIMD3<Float>]] = [:]
        for mode in vividModes {
            guard let out = Self.runLinearP3(pixels: probes, colorMode: mode, isHDR: true, edrHeadroom: 3.0) else {
                Issue.record("Metal pipeline unavailable for mode \(mode)")
                return
            }
            outputs[mode] = out

            // Pure black stays strictly black (zero letterbox gray haze).
            #expect(Self.luma(out[0]) < 1e-4)

            // Typical DV midtone (0.20) is lifted noticeably brighter than original (> 1.35x linear).
            #expect(Self.luma(out[2]) > 0.27)

            // HDR specular preserves EDR headroom > 2.0 while staying bounded under 3.0 ceiling.
            #expect(Self.luma(out[5]) > 2.15)
            #expect(max(out[5].x, max(out[5].y, out[5].z)) <= 3.01)

            // No negative channels or NaN across any probe.
            for p in out {
                #expect(p.x.isFinite && p.y.isFinite && p.z.isFinite)
                #expect(p.x >= 0 && p.y >= 0 && p.z >= 0)
            }
        }

        guard let bright = outputs[.bright],
              let vivid = outputs[.vivid],
              let cinema = outputs[.cinemaWarm],
              let anime = outputs[.anime] else {
            return
        }

        // Bright & Clear opens deep shadows more than theatrical Cinema Vivid.
        #expect(Self.luma(bright[1]) > Self.luma(cinema[1]))
        // Vivid achieves the strongest overall DV midtone luminance lift.
        #expect(Self.luma(vivid[2]) > Self.luma(cinema[2]))

        // Adaptive vibrance + skin protection: foliage gains markedly more saturation than skin
        // in natural-skin presets (bright, vivid, cinemaWarm).
        let inSkinSat = Self.saturation(probes[3])
        let inFoliageSat = Self.saturation(probes[4])
        for mode in [DKVideoColorOverride.ColorMode.bright, .vivid, .cinemaWarm] {
            let out = outputs[mode]!
            let skinDelta = Self.saturation(out[3]) - inSkinSat
            let foliageDelta = Self.saturation(out[4]) - inFoliageSat
            #expect(foliageDelta > skinDelta + 0.02)
        }

        // Distinct color temperature signatures on bright neutral speculars:
        // Cinema Vivid warms highlights (R > B); Anime Pop crisps highlights cool (B > R).
        #expect(cinema[5].x > cinema[5].z + 0.05)
        #expect(anime[5].z > anime[5].x + 0.03)
    }

    @Test func sdrToHDRReachesTargetPeakLiftsMidtonesAndNeverDimsSDRWhite() {
        let count = 64
        let ramp = (0..<count).map { i -> SIMD3<Float> in
            let v = Float(i) / Float(count - 1)
            return SIMD3<Float>(v, v, v)
        }
        let gray = Self.luma(SIMD3<Float>(repeating: 0.18))
        var prevWhite: Float = 0
        for boost in [DKVideoColorOverride.DynamicRangeBoost.low, .medium, .high] {
            guard let edr = Self.runLinearP3(pixels: ramp + [SIMD3<Float>(repeating: 0.18)], colorMode: .original,
                                             isHDR: false, edrHeadroom: 4.0, dynamicRangeBoost: boost),
                  let flat = Self.runLinearP3(pixels: ramp + [SIMD3<Float>(repeating: 0.18)], colorMode: .original,
                                              isHDR: false, edrHeadroom: 1.0, dynamicRangeBoost: boost) else {
                return
            }
            // EDR: SDR white expands toward the preset share of live headroom (1.6 / 2.5 / 3.4 at 4.0).
            let white = Self.luma(edr[count - 1])
            #expect(white > prevWhite + 0.5)
            #expect(white > 1.5)
            #expect(max(edr[count - 1].x, max(edr[count - 1].y, edr[count - 1].z)) <= 4.01)
            prevWhite = white
            // Midtones get a real exposure lift, not only the highlights.
            #expect(Self.luma(edr[count]) > gray * 1.07)
            // No EDR headroom: SDR white stays at 1.0 (never dimmed) and midtones lift.
            #expect(Self.luma(flat[count - 1]) >= 0.99)
            #expect(Self.luma(flat[count]) > gray * 1.10)
            var prevE: Float = -1
            var prevF: Float = -1
            for i in 0..<count {
                #expect(Self.luma(edr[i]) >= prevE - 0.002)
                #expect(Self.luma(flat[i]) >= prevF - 0.002)
                #expect(max(flat[i].x, max(flat[i].y, flat[i].z)) <= 1.005)
                prevE = Self.luma(edr[i])
                prevF = Self.luma(flat[i])
            }
        }
        #expect(prevWhite > 3.2)

        // MacBook Pro XDR indoor brightness (headroom ~8): high boost uses most of the panel peak.
        guard let xdr = Self.runLinearP3(pixels: [SIMD3<Float>(repeating: 1.0)], colorMode: .original,
                                         isHDR: false, edrHeadroom: 8.0, dynamicRangeBoost: .high) else {
            return
        }
        #expect(Self.luma(xdr[0]) > 6.0)
        #expect(Self.luma(xdr[0]) <= 8.01)
    }

    @Test func brightAndClearAdaptsToXDRHeadroomGuardsHighKeyAndStacksCleanly() {
        let probes: [SIMD3<Float>] = [
            SIMD3<Float>(0.00, 0.00, 0.00), // 0: pure black
            SIMD3<Float>(0.18, 0.18, 0.18), // 1: mid-gray
            SIMD3<Float>(0.50, 0.50, 0.50), // 2: upper midtone
            SIMD3<Float>(0.90, 0.90, 0.90), // 3: near-white highlight
            SIMD3<Float>(1.00, 1.00, 1.00), // 4: diffuse white
        ]
        let normalKey = DKSceneLuminanceStats(emaKey: 0.18, emaPeak: 1.0, prevKey: 0.18, flags: 1)
        let highKey = DKSceneLuminanceStats(emaKey: 0.58, emaPeak: 1.0, prevKey: 0.58, flags: 1)

        // 1. HDR + Bright & Clear adapts to XDR headroom (indoor 8.0 brighter than max-brightness 3.2).
        guard let hdr32 = Self.runLinearP3(pixels: probes + [SIMD3<Float>(repeating: 4.0)],
                                           colorMode: .bright, isHDR: true, edrHeadroom: 3.2),
              let hdr80 = Self.runLinearP3(pixels: probes + [SIMD3<Float>(repeating: 4.0)],
                                           colorMode: .bright, isHDR: true, edrHeadroom: 8.0) else {
            return
        }
        #expect(Self.luma(hdr32[0]) < 1e-4)
        #expect(Self.luma(hdr80[0]) < 1e-4)
        #expect(Self.luma(hdr32[1]) > 0.33)
        #expect(Self.luma(hdr80[1]) > Self.luma(hdr32[1]) + 0.03)
        #expect(Self.luma(hdr80[5]) > 4.9 && Self.luma(hdr80[5]) <= 8.01)

        // 2. SDR standalone on XDR unlocks controlled gentle EDR headroom and backs off on high-key scenes.
        guard let sdrFlat = Self.runLinearP3(pixels: probes, colorMode: .bright, isHDR: false, edrHeadroom: 1.0),
              let sdrForced = Self.runLinearP3(pixels: probes, colorMode: .bright, isHDR: false, edrHeadroom: 8.0, dynamicRange: .sdr),
              let sdr32 = Self.runLinearP3(pixels: probes, colorMode: .bright, isHDR: false, edrHeadroom: 3.2, sceneStats: normalKey),
              let sdr80 = Self.runLinearP3(pixels: probes, colorMode: .bright, isHDR: false, edrHeadroom: 8.0, sceneStats: normalKey),
              let sdr80HiKey = Self.runLinearP3(pixels: probes, colorMode: .bright, isHDR: false, edrHeadroom: 8.0, sceneStats: highKey) else {
            return
        }
        #expect(Self.luma(sdrFlat[0]) < 1e-4)
        #expect(Self.luma(sdrFlat[4]) >= 0.99 && Self.luma(sdrFlat[4]) <= 1.005)
        #expect(Self.luma(sdrForced[4]) <= 1.005)
        // Brighter than old SDR clamp while staying well below full SDR-to-HDR peak expansion.
        #expect(Self.luma(sdr32[1]) > 0.27 && Self.luma(sdr32[4]) > 1.20 && Self.luma(sdr32[4]) < 1.60)
        #expect(Self.luma(sdr80[1]) > Self.luma(sdr32[1]) + 0.03)
        #expect(Self.luma(sdr80[4]) > 1.40 && Self.luma(sdr80[4]) < 1.85)
        // High-key full-field protection backs off smoothly.
        #expect(Self.luma(sdr80HiKey[4]) < Self.luma(sdr80[4]) - 0.10)
        #expect(Self.luma(sdr80HiKey[4]) > 1.15)

        // 3. Stacked with SDR-to-HDR High: midtones get brighter while top highlights keep clear separation.
        guard let itmOnly = Self.runLinearP3(pixels: probes, colorMode: .original, isHDR: false, edrHeadroom: 3.2, dynamicRangeBoost: .high, sceneStats: normalKey),
              let stacked32 = Self.runLinearP3(pixels: probes, colorMode: .bright, isHDR: false, edrHeadroom: 3.2, dynamicRangeBoost: .high, sceneStats: normalKey),
              let stacked80 = Self.runLinearP3(pixels: probes, colorMode: .bright, isHDR: false, edrHeadroom: 8.0, dynamicRangeBoost: .high, sceneStats: normalKey) else {
            return
        }
        #expect(Self.luma(stacked32[1]) > Self.luma(itmOnly[1]) + 0.06)
        #expect(Self.luma(stacked32[4]) - Self.luma(stacked32[3]) > 0.45)
        #expect(Self.luma(stacked32[4]) <= 3.21)
        #expect(Self.luma(stacked80[4]) - Self.luma(stacked80[3]) > 1.50)
        #expect(Self.luma(stacked80[4]) <= 8.01)

        // 4. Smooth headroom transition from 1.00 -> 1.35 has no step jump or dip.
        let headrooms: [Float] = [1.00, 1.06, 1.15, 1.30, 3.20, 8.00]
        var prevMid: Float = -1
        var prevWhite: Float = -1
        for hr in headrooms {
            guard let out = Self.runLinearP3(pixels: [probes[1], probes[4]], colorMode: .bright, isHDR: false, edrHeadroom: hr, sceneStats: normalKey) else {
                return
            }
            let mid = Self.luma(out[0])
            let white = Self.luma(out[1])
            #expect(mid >= prevMid - 0.003)
            #expect(white >= prevWhite - 0.003)
            prevMid = mid
            prevWhite = white
        }
    }

    @Test func vividPresetsKeepSDRWhitesCrispAndAllLuminanceRampsStrictlyMonotonic() {
        let count = 64
        let sdrRamp = (0..<count).map { i -> SIMD3<Float> in
            let v = Float(i) / Float(count - 1)
            return SIMD3<Float>(v, v, v)
        }
        let hdrRamp = (0..<count).map { i -> SIMD3<Float> in
            let v = Float(i) / Float(count - 1) * 3.0
            return SIMD3<Float>(v, v, v)
        }

        for mode in [DKVideoColorOverride.ColorMode.bright, .vivid, .cinemaWarm, .anime] {
            guard let sdrOut = Self.runLinearP3(pixels: sdrRamp, colorMode: mode, isHDR: false, edrHeadroom: 1.0),
                  let hdrOut = Self.runLinearP3(pixels: hdrRamp, colorMode: mode, isHDR: true, edrHeadroom: 3.0) else {
                return
            }

            // SDR white stays crisp (>= 0.97) and never exceeds 1.0 ceiling.
            let whiteLum = Self.luma(sdrOut[count - 1])
            #expect(whiteLum >= 0.97)
            #expect(max(sdrOut[count - 1].x, max(sdrOut[count - 1].y, sdrOut[count - 1].z)) <= 1.005)

            // SDR midtone (index 16 ~= 0.25) is visibly lifted above original.
            #expect(Self.luma(sdrOut[16]) > 0.275)

            // Monotonic luminance across both SDR and HDR ramps (zero banding inversions).
            var prevSDR: Float = -1.0
            var prevHDR: Float = -1.0
            for i in 0..<count {
                let lS = Self.luma(sdrOut[i])
                let lH = Self.luma(hdrOut[i])
                #expect(lS >= prevSDR - 0.002)
                #expect(lH >= prevHDR - 0.005)
                #expect(max(sdrOut[i].x, max(sdrOut[i].y, sdrOut[i].z)) <= 1.005)
                #expect(max(hdrOut[i].x, max(hdrOut[i].y, hdrOut[i].z)) <= 3.01)
                prevSDR = lS
                prevHDR = lH
            }
        }
    }

    @Test func monochromePresetsRemainNeutralAndPreserveHDRHighlights() {
        let probes: [SIMD3<Float>] = [
            SIMD3<Float>(0.12, 0.28, 0.10),
            SIMD3<Float>(2.00, 2.00, 2.00),
        ]
        for mode in [DKVideoColorOverride.ColorMode.bwFilm, .highContrastBW] {
            guard let out = Self.runLinearP3(pixels: probes, colorMode: mode, isHDR: true, edrHeadroom: 3.0) else {
                return
            }
            for p in out {
                #expect(abs(p.x - p.y) < 0.003)
                #expect(abs(p.y - p.z) < 0.003)
            }
            #expect(out[1].x > 1.5)
            #expect(out[1].x <= 3.01)
        }
    }
}
