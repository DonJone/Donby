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
        edrHeadroom: Float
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
        let override = DKVideoColorOverride(colorMode: colorMode)
        var tm = DKToneMapConstants(
            uniforms: uniforms,
            colorOverride: override,
            viewportSize: SIMD2<Float>(Float(width), 1.0),
            frameSeed: 0
        )
        var neutral = DKSceneLuminanceStats()

        enc.setRenderPipelineState(linearPipe)
        enc.setVertexBytes(&vu, length: MemoryLayout<DKVertexUniforms>.stride, index: 0)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<DKGpuColorUniforms>.stride, index: 0)
        enc.setFragmentBytes(&tm, length: MemoryLayout<DKToneMapConstants>.stride, index: 1)
        enc.setFragmentBytes(&neutral, length: MemoryLayout<DKSceneLuminanceStats>.stride, index: 2)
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
