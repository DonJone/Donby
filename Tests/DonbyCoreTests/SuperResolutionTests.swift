import Foundation
import Metal
import MetalFX
import simd
import Testing
@testable import DonbyMetalRenderer

@Suite("Super Resolution (MetalFX & Anime4K v4.0.1) GPU Tests")
struct SuperResolutionTests {

    // MARK: - Portable IEEE 754 Float16 Helpers (arm64 + x86_64 macOS 13+)

    private static func float32ToIEEE754Half(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let frac = bits & 0x007F_FFFF
        if exp <= 0 {
            if exp < -10 { return sign }
            let mantissa = (frac | 0x0080_0000) >> UInt32(1 - exp + 13)
            return sign | UInt16(mantissa & 0x03FF)
        }
        if exp >= 31 {
            if frac == 0 { return sign | 0x7C00 }
            return sign | 0x7E00 | UInt16((frac >> 13) & 0x01FF)
        }
        return sign | UInt16(exp << 10) | UInt16(frac >> 13)
    }

    private static func srgbToLinearScalar(_ c: Float) -> Float {
        let x = max(0.0, min(1.0, c))
        if x <= 0.04045 { return x / 12.92 }
        return powf((x + 0.055) / 1.055, 2.4)
    }

    private static func linearToSrgbScalar(_ c: Float) -> Float {
        let x = max(0.0, min(1.0, c))
        if x <= 0.0031308 { return x * 12.92 }
        return 1.055 * powf(x, 1.0 / 2.4) - 0.055
    }

    private static func makePrivateRGBA16FTexture(
        device: MTLDevice,
        queue: MTLCommandQueue,
        width: Int,
        height: Int,
        pixels: [SIMD4<Float>]
    ) -> MTLTexture? {
        precondition(pixels.count == width * height)
        let bytesPerRow = width * 8
        let byteCount = bytesPerRow * height
        guard let stagingBuf = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            return nil
        }
        let dst = stagingBuf.contents().bindMemory(to: UInt16.self, capacity: width * height * 4)
        for i in 0..<pixels.count {
            let p = pixels[i]
            let base = i * 4
            dst[base + 0] = float32ToIEEE754Half(p.x)
            dst[base + 1] = float32ToIEEE754Half(p.y)
            dst[base + 2] = float32ToIEEE754Half(p.z)
            dst[base + 3] = float32ToIEEE754Half(p.w)
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let tex = device.makeTexture(descriptor: desc),
              let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            return nil
        }
        blit.copy(
            from: stagingBuf,
            sourceOffset: 0,
            sourceBytesPerRow: bytesPerRow,
            sourceBytesPerImage: byteCount,
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: tex,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return tex
    }

    private static func readbackPrivateRGBA16FTexture(
        device: MTLDevice,
        queue: MTLCommandQueue,
        texture: MTLTexture
    ) -> [SIMD4<Float>]? {
        let w = texture.width
        let h = texture.height
        let bytesPerRow = w * 8
        let byteCount = bytesPerRow * h
        guard let outBuf = device.makeBuffer(length: byteCount, options: .storageModeShared),
              let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            return nil
        }
        blit.copy(
            from: texture,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: w, height: h, depth: 1),
            to: outBuf,
            destinationOffset: 0,
            destinationBytesPerRow: bytesPerRow,
            destinationBytesPerImage: byteCount
        )
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        let src = outBuf.contents().bindMemory(to: UInt16.self, capacity: w * h * 4)
        var out = [SIMD4<Float>](repeating: .zero, count: w * h)
        for i in 0..<(w * h) {
            let base = i * 4
            out[i] = SIMD4<Float>(
                DKAnime4KWeights.ieee754HalfToFloat(src[base + 0]),
                DKAnime4KWeights.ieee754HalfToFloat(src[base + 1]),
                DKAnime4KWeights.ieee754HalfToFloat(src[base + 2]),
                DKAnime4KWeights.ieee754HalfToFloat(src[base + 3])
            )
        }
        return out
    }

    private static func verifyAllFinite(_ pixels: [SIMD4<Float>]) -> Bool {
        for p in pixels {
            if !p.x.isFinite || !p.y.isFinite || !p.z.isFinite || !p.w.isFinite {
                return false
            }
        }
        return true
    }

    // MARK: - 1. Locked Public API Contract & Weights Integrity

    @Test("Super Resolution API contract and Anime4K v4.0.1 weights SHA-256 integrity")
    func contractAndWeightsIntegrity() {
        #expect(DKSuperResolutionMode.off.displayLabel == "off")
        #expect(DKSuperResolutionMode.metalFX.displayLabel == "Apple MetalFX")
        #expect(DKSuperResolutionMode.anime4K.displayLabel == "Anime4K")
        #expect(DKAnime4KPreset.modeA.displayLabel == "Mode A")
        #expect(DKAnime4KPreset.modeB.displayLabel == "Mode B")
        #expect(DKAnime4KPreset.modeC.displayLabel == "Mode C")
        #expect(DKSuperResolutionBypassReason.allCases.count == 5)

        let empty = DKRenderTelemetrySnapshot.empty
        #expect(empty.superResolutionRequestedMode == .off)
        #expect(empty.superResolutionAnime4KPreset == .modeA)
        #expect(empty.superResolutionActuallyActive == false)
        #expect(empty.superResolutionBypassReason == .off)
        #expect(empty.superResolutionOutputWidth == 0)
        #expect(empty.superResolutionOutputHeight == 0)
        #expect(empty.superResolutionLastGpuMs == 0)
        #expect(empty.superResolutionTextureBytes == 0)

        // Portable Float16 decoder edge cases.
        #expect(DKAnime4KWeights.ieee754HalfToFloat(0x0000) == 0.0)
        #expect(DKAnime4KWeights.ieee754HalfToFloat(0x3C00) == 1.0)
        #expect(DKAnime4KWeights.ieee754HalfToFloat(0xBC00) == -1.0)
        #expect(DKAnime4KWeights.ieee754HalfToFloat(0x3800) == 0.5)
        #expect(DKAnime4KWeights.ieee754HalfToFloat(0x7BFF) == 65504.0)
        #expect(abs(DKAnime4KWeights.ieee754HalfToFloat(0x0001) - Float(bitPattern: 0x3380_0000)) < 1e-12)
        #expect(DKAnime4KWeights.ieee754HalfToFloat(0x7C00).isInfinite)
        #expect(DKAnime4KWeights.ieee754HalfToFloat(0x7E00).isNaN)

        // Embedded official Anime4K v4.0.1 weights payload verification.
        let raw = DKAnime4KWeights.decodedRawHalfBytes()
        #expect(raw.count == 17_024)
        #expect(DKAnime4KWeights.rawPayloadSHA256Hex() == "97fefbe80767b0aa12242259fa4d8d163318cda2499469ed0b75a2ed722b4112")

        let floats = DKAnime4KWeights.decodedFloats()
        #expect(floats.count == 8_512)
        #expect(floats.allSatisfy { $0.isFinite })

        if let device = MTLCreateSystemDefaultDevice() {
            let buf = DKAnime4KWeights.makeWeightBuffer(device: device)
            #expect(buf != nil)
            #expect(buf?.length == DKAnime4KWeights.expectedRawByteCount)
        }
    }

    // MARK: - 2. MetalFX Spatial Scaler Real GPU Test

    @Test("DKMetalFXUpscaler real GPU upscale, HDR highlight preservation, auto-bypass, and teardown")
    func metalFXRealGPUTest() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              DKSuperResolutionCapability.isMetalFXSupported(device: device) else {
            return
        }

        let srcW = 320
        let srcH = 180
        var srcPixels = [SIMD4<Float>](repeating: SIMD4<Float>(0.02, 0.02, 0.02, 1.0), count: srcW * srcH)
        for y in 0..<srcH {
            for x in 0..<srcW {
                var rgb = SIMD3<Float>(0.02, 0.02, 0.02)
                // Sharp vertical edge at x = 120.
                if x >= 120 {
                    rgb = SIMD3<Float>(0.75, 0.72, 0.70)
                }
                // Sharp diagonal band in lower-left quadrant.
                if x < 110 && (x - y) > 10 {
                    rgb = SIMD3<Float>(0.68, 0.70, 0.74)
                }
                // HDR specular highlight patch (EDR > 1.0).
                if x >= 220 && x < 280 && y >= 40 && y < 100 {
                    rgb = SIMD3<Float>(1.85, 1.85, 1.85)
                }
                srcPixels[y * srcW + x] = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 1.0)
            }
        }

        let inputTex = try #require(Self.makePrivateRGBA16FTexture(device: device, queue: queue, width: srcW, height: srcH, pixels: srcPixels))
        let upscaler = DKMetalFXUpscaler(device: device)

        // Verify auto-bypass when target <= source.
        let bypassCB = try #require(queue.makeCommandBuffer())
        let bypassOutcome = upscaler.encode(
            commandBuffer: bypassCB,
            inputTexture: inputTex,
            targetVideoWidth: srcW,
            targetVideoHeight: srcH
        )
        bypassCB.commit()
        bypassCB.waitUntilCompleted()
        guard case .bypassed(let reason) = bypassOutcome else {
            Issue.record("Expected sourceAlreadyAtTarget bypass when target <= source")
            return
        }
        #expect(reason == .sourceAlreadyAtTarget)
        #expect(upscaler.allocatedTextureBytes == 0)

        // Run real MetalFX 320x180 -> 640x360 HDR upscale.
        let cb = try #require(queue.makeCommandBuffer())
        let outcome = upscaler.encode(
            commandBuffer: cb,
            inputTexture: inputTex,
            targetVideoWidth: 640,
            targetVideoHeight: 360
        )
        cb.commit()
        cb.waitUntilCompleted()

        guard case .upscaled(let outTex, let outW, let outH) = outcome else {
            Issue.record("Expected MetalFX .upscaled outcome")
            return
        }
        #expect(outW == 640)
        #expect(outH == 360)
        #expect(upscaler.allocatedTextureBytes > 0)

        let outPixels = try #require(Self.readbackPrivateRGBA16FTexture(device: device, queue: queue, texture: outTex))
        #expect(Self.verifyAllFinite(outPixels))

        // Verify HDR peak preservation inside highlight patch (x in 460..<540, y in 100..<180).
        var hdrPeak: Float = 0
        for y in 100..<180 {
            for x in 460..<540 {
                let p = outPixels[y * outW + x]
                hdrPeak = max(hdrPeak, max(p.x, max(p.y, p.z)))
            }
        }
        #expect(hdrPeak >= 1.75)

        // Verify sharp vertical edge transition around x = 240 at y = 90.
        let rowY = 90
        var minEdge: Float = 10.0
        var maxEdge: Float = -10.0
        var maxStepGrad: Float = 0.0
        for x in 232..<248 {
            let cur = outPixels[rowY * outW + x].x
            let nxt = outPixels[rowY * outW + (x + 1)].x
            minEdge = min(minEdge, cur)
            maxEdge = max(maxEdge, cur)
            maxStepGrad = max(maxStepGrad, abs(nxt - cur))
        }
        #expect((maxEdge - minEdge) > 0.60)
        #expect(maxStepGrad > 0.25)

        // Verify teardown frees all allocated GPU textures.
        upscaler.teardown()
        #expect(upscaler.allocatedTextureBytes == 0)
    }

    // MARK: - 3. Anime4K v4.0.1 Mode A / B / C Real GPU Test

    /// Builds a `320x180` blurred synthetic anime line-art frame (black ink lines on pastel cel +
    /// `1.85` HDR specular highlight) plus its pure bilinear `640x360` baseline for comparison.
    private static func makeSyntheticAnimeFrame(width: Int, height: Int) -> (pixels: [SIMD4<Float>], lineCenterX: Int) {
        let bgSrgb = SIMD3<Float>(0.88, 0.84, 0.92)
        let bgLin = SIMD3<Float>(srgbToLinearScalar(bgSrgb.x), srgbToLinearScalar(bgSrgb.y), srgbToLinearScalar(bgSrgb.z))
        var pixels = [SIMD4<Float>](repeating: SIMD4<Float>(bgLin.x, bgLin.y, bgLin.z, 1.0), count: width * height)

        // Blurred vertical black ink outline centered at x = 90..91 (profile matches 2x downsampled 3px ink line).
        let lineCenterX = 90
        let lineWeights: [(Int, Float)] = [
            (-2, 0.82), (-1, 0.58), (0, 0.24), (1, 0.24), (2, 0.58), (3, 0.82)
        ]
        for y in 20..<(height - 20) {
            for (dx, srgbFactor) in lineWeights {
                let x = lineCenterX + dx
                let s = bgSrgb * (srgbFactor / 0.88)
                let lin = SIMD3<Float>(srgbToLinearScalar(s.x), srgbToLinearScalar(s.y), srgbToLinearScalar(s.z))
                pixels[y * width + x] = SIMD4<Float>(lin.x, lin.y, lin.z, 1.0)
            }
        }

        // Blurred horizontal black ink outline centered at y = 120..121.
        for x in 20..<190 {
            for (dy, srgbFactor) in lineWeights {
                let y = 120 + dy
                let s = bgSrgb * (srgbFactor / 0.88)
                let lin = SIMD3<Float>(srgbToLinearScalar(s.x), srgbToLinearScalar(s.y), srgbToLinearScalar(s.z))
                pixels[y * width + x] = SIMD4<Float>(lin.x, lin.y, lin.z, 1.0)
            }
        }

        // HDR specular highlight patch (EDR 1.85) in upper-right quadrant.
        for y in 30..<90 {
            for x in 220..<280 {
                pixels[y * width + x] = SIMD4<Float>(1.85, 1.85, 1.85, 1.0)
            }
        }
        return (pixels, lineCenterX)
    }

    @Test("DKAnime4KEngine Mode A/B/C 2x upscale, line-art sharpening, 1x restore, 4K bypass, and teardown")
    func anime4KRealGPUTest() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              DKSuperResolutionCapability.isAnime4KSupported(device: device) else {
            return
        }

        let srcW = 320
        let srcH = 180
        let (srcPixels, lineCenterX) = Self.makeSyntheticAnimeFrame(width: srcW, height: srcH)
        let inputTex = try #require(Self.makePrivateRGBA16FTexture(device: device, queue: queue, width: srcW, height: srcH, pixels: srcPixels))
        let engine = try #require(DKAnime4KEngine(device: device))

        // Compute pure bilinear sRGB edge gradient at y = 60 across the vertical ink line for reference.
        let sampleRowSrcY = 60
        let sampleRowOutY = sampleRowSrcY * 2
        var bilinSrgbRow = [Float](repeating: 0, count: 40)
        let windowStartX = (lineCenterX - 6) * 2
        for i in 0..<40 {
            let ox = windowStartX + i
            let u = (Float(ox) + 0.5) / Float(srcW * 2) * Float(srcW) - 0.5
            let x0 = max(0, min(srcW - 1, Int(floorf(u))))
            let x1 = max(0, min(srcW - 1, x0 + 1))
            let t = max(0.0, min(1.0, u - Float(x0)))
            let s0 = Self.linearToSrgbScalar(srcPixels[sampleRowSrcY * srcW + x0].x)
            let s1 = Self.linearToSrgbScalar(srcPixels[sampleRowSrcY * srcW + x1].x)
            bilinSrgbRow[i] = s0 * (1.0 - t) + s1 * t
        }
        var bilinMaxGrad: Float = 0
        for i in 0..<39 {
            bilinMaxGrad = max(bilinMaxGrad, abs(bilinSrgbRow[i + 1] - bilinSrgbRow[i]))
        }

        // Verify Mode A, Mode B, Mode C 2x upscaling (320x180 -> 640x360).
        var presetGradients: [DKAnime4KPreset: Float] = [:]
        for preset in DKAnime4KPreset.allCases {
            let cb = try #require(queue.makeCommandBuffer())
            let outcome = engine.encode(
                commandBuffer: cb,
                inputTexture: inputTex,
                targetVideoWidth: 640,
                targetVideoHeight: 360,
                preset: preset
            )
            cb.commit()
            cb.waitUntilCompleted()

            guard case .upscaled(let outTex, let outW, let outH) = outcome else {
                Issue.record("Expected Anime4K \(preset.displayLabel) .upscaled outcome")
                return
            }
            #expect(outW == 640)
            #expect(outH == 360)
            #expect(engine.allocatedTextureBytes > 0)

            let outPixels = try #require(Self.readbackPrivateRGBA16FTexture(device: device, queue: queue, texture: outTex))
            #expect(Self.verifyAllFinite(outPixels))

            // HDR specular peak preserved in patch interior (x in 460..<540, y in 80..<160).
            var hdrPeak: Float = 0
            for y in 80..<160 {
                for x in 460..<540 {
                    let p = outPixels[y * outW + x]
                    hdrPeak = max(hdrPeak, max(p.x, max(p.y, p.z)))
                }
            }
            #expect(hdrPeak >= 1.75)

            // Verify genuine sharpening & line restoration vs blurry bilinear baseline.
            var maxGrad: Float = 0
            var diffSum: Float = 0
            for i in 0..<40 {
                let ox = windowStartX + i
                let curSrgb = Self.linearToSrgbScalar(outPixels[sampleRowOutY * outW + ox].x)
                diffSum += abs(curSrgb - bilinSrgbRow[i])
                if i + 1 < 40 {
                    let nxtSrgb = Self.linearToSrgbScalar(outPixels[sampleRowOutY * outW + (ox + 1)].x)
                    maxGrad = max(maxGrad, abs(nxtSrgb - curSrgb))
                }
            }
            let meanDiff = diffSum / 40.0
            #expect(meanDiff > 0.005)
            #expect(maxGrad > bilinMaxGrad * 1.15)
            presetGradients[preset] = maxGrad
        }

        // Mode A performs strongest line restoration (>= Mode C).
        if let gradA = presetGradients[.modeA], let gradC = presetGradients[.modeC] {
            #expect(gradA >= gradC)
        }

        // Verify 1x Restore-only path for Mode A when target == source on <= 2048px source.
        let restoreCB = try #require(queue.makeCommandBuffer())
        let restoreOutcome = engine.encode(
            commandBuffer: restoreCB,
            inputTexture: inputTex,
            targetVideoWidth: srcW,
            targetVideoHeight: srcH,
            preset: .modeA
        )
        restoreCB.commit()
        restoreCB.waitUntilCompleted()
        guard case .upscaled(let restoreTex, let rW, let rH) = restoreOutcome else {
            Issue.record("Expected 1x restore-only outcome for Mode A at target == source")
            return
        }
        #expect(rW == srcW)
        #expect(rH == srcH)
        let restoredPixels = try #require(Self.readbackPrivateRGBA16FTexture(device: device, queue: queue, texture: restoreTex))
        #expect(Self.verifyAllFinite(restoredPixels))
        var restoreHdrPeak: Float = 0
        for y in 40..<80 {
            for x in 230..<270 {
                restoreHdrPeak = max(restoreHdrPeak, restoredPixels[y * srcW + x].x)
            }
        }
        #expect(restoreHdrPeak >= 1.75)

        // Mode C has no 1x restore pass -> auto-bypasses when target == source.
        let modeCBypassCB = try #require(queue.makeCommandBuffer())
        let modeCBypass = engine.encode(
            commandBuffer: modeCBypassCB,
            inputTexture: inputTex,
            targetVideoWidth: srcW,
            targetVideoHeight: srcH,
            preset: .modeC
        )
        modeCBypassCB.commit()
        modeCBypassCB.waitUntilCompleted()
        guard case .bypassed(let modeCReason) = modeCBypass else {
            Issue.record("Expected Mode C auto-bypass at target == source")
            return
        }
        #expect(modeCReason == .sourceAlreadyAtTarget)

        // Native 4K source at 4K target auto-bypasses across all presets.
        for preset in DKAnime4KPreset.allCases {
            let plan = DKAnime4KEngine.executionPlan(
                sourceWidth: 3840,
                sourceHeight: 2160,
                targetVideoWidth: 3840,
                targetVideoHeight: 2160,
                preset: preset
            )
            #expect(plan == .bypass(.sourceAlreadyAtTarget))
        }

        // Teardown releases all allocated GPU textures.
        engine.teardown()
        #expect(engine.allocatedTextureBytes == 0)
    }

    // MARK: - 4. 1080p -> 4K Real GPU Performance Benchmark

    @Test("1920x1080 -> 3840x2160 GPU performance benchmark (MetalFX & Anime4K Mode A/B/C)")
    func superResolution1080pTo4KBenchmark() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: 1920,
            height: 1080,
            mipmapped: false
        )
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let input1080p = try #require(device.makeTexture(descriptor: desc))

        // Clear the 1080p texture once so Metal validation sees initialized contents.
        if let initCB = queue.makeCommandBuffer() {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = input1080p
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].storeAction = .store
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.30, 0.35, 1.0)
            if let enc = initCB.makeRenderCommandEncoder(descriptor: rp) {
                enc.endEncoding()
            }
            initCB.commit()
            initCB.waitUntilCompleted()
        }

        func measureMedianMs(_ encodeBlock: (MTLCommandBuffer) -> DKSuperResolutionEncodeOutcome) throws -> Double {
            // 2 warmup frames + 5 timed frames.
            for _ in 0..<2 {
                let cb = try #require(queue.makeCommandBuffer())
                guard case .upscaled = encodeBlock(cb) else {
                    Issue.record("Benchmark warmup failed to upscale")
                    return -1
                }
                cb.commit()
                cb.waitUntilCompleted()
            }
            var samples: [Double] = []
            samples.reserveCapacity(5)
            for _ in 0..<5 {
                let t0 = ProcessInfo.processInfo.systemUptime
                let cb = try #require(queue.makeCommandBuffer())
                guard case .upscaled = encodeBlock(cb) else {
                    Issue.record("Benchmark pass failed to upscale")
                    return -1
                }
                cb.commit()
                cb.waitUntilCompleted()
                let gpuMs = (cb.gpuStartTime > 0 && cb.gpuEndTime > cb.gpuStartTime)
                    ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
                    : (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
                samples.append(gpuMs)
            }
            samples.sort()
            return samples[samples.count / 2]
        }

        if DKSuperResolutionCapability.isMetalFXSupported(device: device) {
            let upscaler = DKMetalFXUpscaler(device: device)
            let ms = try measureMedianMs { cb in
                upscaler.encode(commandBuffer: cb, inputTexture: input1080p, targetVideoWidth: 3840, targetVideoHeight: 2160)
            }
            let mb = Double(upscaler.allocatedTextureBytes) / (1024.0 * 1024.0)
            print(String(format: "[SRBench] %@ | MetalFX 1080p->4K: %.2f ms (VRAM %.1f MB)", device.name, ms, mb))
            #expect(ms > 0)
            upscaler.teardown()
            #expect(upscaler.allocatedTextureBytes == 0)
        }

        if DKSuperResolutionCapability.isAnime4KSupported(device: device),
           let engine = DKAnime4KEngine(device: device) {
            for preset in DKAnime4KPreset.allCases {
                let ms = try measureMedianMs { cb in
                    engine.encode(commandBuffer: cb, inputTexture: input1080p, targetVideoWidth: 3840, targetVideoHeight: 2160, preset: preset)
                }
                let mb = Double(engine.allocatedTextureBytes) / (1024.0 * 1024.0)
                print(String(format: "[SRBench] %@ | Anime4K %@ 1080p->4K: %.2f ms (VRAM %.1f MB)", device.name, preset.displayLabel, ms, mb))
                #expect(ms > 0)
            }
            engine.teardown()
            #expect(engine.allocatedTextureBytes == 0)
        }
    }
}
