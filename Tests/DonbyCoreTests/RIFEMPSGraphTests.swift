import Foundation
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph
import Testing
import DonbyCore
@testable import DonbyMetalRenderer

@Suite("RIFE MPSGraph AI Super Frame Tests")
struct RIFEMPSGraphTests {

    // MARK: - Synthetic RIFE Safetensors Builder

    /// Builds a valid 158-tensor RIFE safetensors binary blob for arbitrary block channel widths.
    private static func makeSyntheticRIFESafeTensors(
        blockChannels: [Int] = [192, 128, 96, 64, 32],
        fillValue: Float = 0.0,
        asFloat16: Bool = false,
        omitKey: String? = nil,
        corruptShapeKey: String? = nil
    ) -> Data {
        var specs: [(String, [Int])] = [
            ("encode.cnn0.weight", [16, 3, 3, 3]),
            ("encode.cnn0.bias", [16]),
            ("encode.cnn1.weight", [16, 16, 3, 3]),
            ("encode.cnn1.bias", [16]),
            ("encode.cnn2.weight", [16, 16, 3, 3]),
            ("encode.cnn2.bias", [16]),
            ("encode.cnn3.weight", [16, 4, 4, 4]),
            ("encode.cnn3.bias", [4])
        ]
        for i in 0..<5 {
            let c = blockChannels[i]
            let inCh = (i == 0) ? 15 : 28
            specs.append(("blocks.\(i).conv0.0.0.weight", [c / 2, inCh, 3, 3]))
            specs.append(("blocks.\(i).conv0.0.0.bias", [c / 2]))
            specs.append(("blocks.\(i).conv0.1.0.weight", [c, c / 2, 3, 3]))
            specs.append(("blocks.\(i).conv0.1.0.bias", [c]))
            for j in 0..<8 {
                specs.append(("blocks.\(i).convblock.\(j).conv.weight", [c, c, 3, 3]))
                specs.append(("blocks.\(i).convblock.\(j).conv.bias", [c]))
                specs.append(("blocks.\(i).convblock.\(j).beta", [1, c, 1, 1]))
            }
            specs.append(("blocks.\(i).lastconv.0.weight", [c, 52, 4, 4]))
            specs.append(("blocks.\(i).lastconv.0.bias", [52]))
        }

        let elemBytes = asFloat16 ? 2 : 4
        let dtypeStr = asFloat16 ? "F16" : "F32"

        var headerDict: [String: Any] = [
            "__metadata__": ["format": "pt", "model": "rife_v4.26_synthetic"]
        ]
        var totalPayloadBytes = 0
        var layout: [(name: String, count: Int, offset: Int)] = []
        layout.reserveCapacity(specs.count)

        for (name, rawShape) in specs {
            if name == omitKey { continue }
            let shape = (name == corruptShapeKey) ? [rawShape[0] + 1] + Array(rawShape.dropFirst()) : rawShape
            let count = shape.reduce(1, *)
            let byteLen = count * elemBytes
            let start = totalPayloadBytes
            let end = start + byteLen
            headerDict[name] = [
                "dtype": dtypeStr,
                "shape": shape,
                "data_offsets": [start, end]
            ]
            layout.append((name, count, start))
            totalPayloadBytes = end
        }

        let headerJSON = try! JSONSerialization.data(withJSONObject: headerDict, options: [.sortedKeys])
        var out = Data(capacity: 8 + headerJSON.count + totalPayloadBytes)
        var headerLenLE = UInt64(headerJSON.count).littleEndian
        withUnsafeBytes(of: &headerLenLE) { out.append(contentsOf: $0) }
        out.append(headerJSON)

        var payload = Data(count: totalPayloadBytes)
        if fillValue != 0.0 {
            if asFloat16 {
                let halfBits = float32ToFloat16Bits(fillValue).littleEndian
                payload.withUnsafeMutableBytes { raw in
                    let ptr = raw.bindMemory(to: UInt16.self)
                    for idx in 0..<ptr.count { ptr[idx] = halfBits }
                }
            } else {
                payload.withUnsafeMutableBytes { raw in
                    let ptr = raw.bindMemory(to: Float.self)
                    for idx in 0..<ptr.count { ptr[idx] = fillValue }
                }
            }
        }
        out.append(payload)
        return out
    }

    /// Minimal portable Float32 -> IEEE-754 Float16 bit encoder for tests (arm64 + x86_64).
    private static func float32ToFloat16Bits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exp = Int((bits >> 23) & 0xFF) - 127 + 15
        let frac = (bits >> 13) & 0x03FF
        if exp <= 0 { return sign }
        if exp >= 31 { return sign | 0x7C00 }
        return sign | UInt16(exp << 10) | UInt16(frac)
    }

    // MARK: - 1. Capability & Telemetry Contract

    @Test("DKSuperFrameCapability AI support & locked telemetry defaults")
    func capabilityAndTelemetryContract() {
        #expect(DKSuperFrameEngineKind.opticalFlow.displayLabel == "Optical Flow")
        #expect(DKSuperFrameEngineKind.aiRIFE.displayLabel == "AI (RIFE)")

        let snap = DKRenderTelemetrySnapshot.empty
        #expect(snap.superFrameRequestedEngine == .opticalFlow)
        #expect(snap.superFrameActiveEngine == nil)
        #expect(snap.rifeModelCompiled == false)
        #expect(snap.rifeLastInferenceMs == 0)
        #expect(snap.rifeFallbackReason == nil)

        if let dev = MTLCreateSystemDefaultDevice() {
            let a = DKSuperFrameCapability.isAISupported(device: dev)
            let b = DKSuperFrameCapability.isAISupported(device: dev)
            let c = DKSuperFrameCapability.isDefaultDeviceAISupported()
            #expect(a == b)
            #expect(a == c)
            if dev.supportsFamily(.apple7) && dev.recommendedMaxWorkingSetSize >= 2 * 1024 * 1024 * 1024 {
                #expect(a == true)
            }
        }
    }

    // MARK: - 2. Safetensors Loader Tests

    @Test("DKRIFESafeTensorsLoader parses valid v4.26, v4.25-lite, and F16 bundles")
    func safeTensorsLoaderValidModels() throws {
        // v4.26 (c[4] = 32)
        let v426Data = Self.makeSyntheticRIFESafeTensors(blockChannels: [192, 128, 96, 64, 32], fillValue: 0.25)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let v426URL = tmpDir.appendingPathComponent("rife_v4.26.safetensors")
        try v426Data.write(to: v426URL)
        let w426 = try DKRIFESafeTensorsLoader.load(from: v426URL)
        #expect(w426.tensorCount == 158)
        #expect(w426.blockChannels == [192, 128, 96, 64, 32])
        let cnn0Data = try w426.float32Data(for: "encode.cnn0.bias")
        #expect(cnn0Data.count == 16 * 4)
        let firstVal = cnn0Data.withUnsafeBytes { $0.load(as: Float.self) }
        #expect(abs(firstVal - 0.25) < 1e-6)

        // v4.25-lite (c[4] = 24)
        let v425LiteData = Self.makeSyntheticRIFESafeTensors(blockChannels: [192, 128, 96, 64, 24], fillValue: 0.125)
        let w425Lite = try DKRIFESafeTensorsLoader.load(from: v425LiteData)
        #expect(w425Lite.tensorCount == 158)
        #expect(w425Lite.blockChannels == [192, 128, 96, 64, 24])

        // F16 storage decode path
        let f16Data = Self.makeSyntheticRIFESafeTensors(blockChannels: [16, 16, 16, 16, 16], fillValue: -0.5, asFloat16: true)
        let wF16 = try DKRIFESafeTensorsLoader.load(from: f16Data)
        let biasF32 = try wF16.float32Data(for: "encode.cnn3.bias")
        let decoded = biasF32.withUnsafeBytes { $0.load(as: Float.self) }
        #expect(abs(decoded - (-0.5)) < 1e-3)
    }

    @Test("DKRIFESafeTensorsLoader rejects corrupt, truncated, and missing-key files")
    func safeTensorsLoaderRejectsCorruptInputs() {
        // Truncated < 8 bytes
        #expect(throws: DKRIFESafeTensorsError.truncatedHeader) {
            _ = try DKRIFESafeTensorsLoader.load(from: Data([1, 2, 3]))
        }

        // Zero header length
        #expect(throws: DKRIFESafeTensorsError.invalidHeaderLength(0)) {
            _ = try DKRIFESafeTensorsLoader.load(from: Data(repeating: 0, count: 16))
        }

        // Header length exceeds file length
        var badLen = Data()
        var big: UInt64 = UInt64(1024).littleEndian
        withUnsafeBytes(of: &big) { badLen.append(contentsOf: $0) }
        badLen.append(Data(repeating: 0x20, count: 16))
        #expect(throws: DKRIFESafeTensorsError.truncatedHeader) {
            _ = try DKRIFESafeTensorsLoader.load(from: badLen)
        }

        // Invalid JSON
        var badJSON = Data()
        var jLen: UInt64 = UInt64(4).littleEndian
        withUnsafeBytes(of: &jLen) { badJSON.append(contentsOf: $0) }
        badJSON.append(contentsOf: Array("{{{{".utf8))
        #expect(throws: DKRIFESafeTensorsError.invalidJSONHeader) {
            _ = try DKRIFESafeTensorsLoader.load(from: badJSON)
        }

        // Missing required key
        let missing = Self.makeSyntheticRIFESafeTensors(blockChannels: [8, 8, 8, 8, 8], omitKey: "blocks.4.lastconv.0.weight")
        #expect(throws: DKRIFESafeTensorsError.missingTensor("blocks.4.lastconv.0.weight")) {
            _ = try DKRIFESafeTensorsLoader.load(from: missing)
        }

        // Wrong tensor shape
        let badShape = Self.makeSyntheticRIFESafeTensors(blockChannels: [8, 8, 8, 8, 8], corruptShapeKey: "encode.cnn0.weight")
        #expect(throws: DKRIFESafeTensorsError.unexpectedShape(name: "encode.cnn0.weight", expected: [16, 3, 3, 3], actual: [17, 3, 3, 3])) {
            _ = try DKRIFESafeTensorsLoader.load(from: badShape)
        }

        // Out-of-bounds offset
        var oob = Data()
        let oobHeader = #"{"encode.cnn0.bias":{"dtype":"F32","shape":[16],"data_offsets":[0,99999]}}"#
        var oobLen = UInt64(oobHeader.utf8.count).littleEndian
        withUnsafeBytes(of: &oobLen) { oob.append(contentsOf: $0) }
        oob.append(Data(oobHeader.utf8))
        oob.append(Data(repeating: 0, count: 64))
        #expect(throws: DKRIFESafeTensorsError.offsetOutOfBounds(name: "encode.cnn0.bias")) {
            _ = try DKRIFESafeTensorsLoader.load(from: oob)
        }
    }

    // MARK: - 3. GPU Math Parity Tests (PixelShuffle, sampleGrid backwarp, ConvTranspose2d)

    @Test("PixelShuffle(2) CRD permutation matches PyTorch exactness on GPU")
    func pixelShuffle2Exactness() throws {
        guard #available(macOS 13.1, *),
              let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isAISupported(device: device),
              let queue = device.makeCommandQueue() else { return }

        let cOut = 3
        let cIn = cOut * 4
        let hIn = 4
        let wIn = 5
        var input = [Float](repeating: 0, count: cIn * hIn * wIn)
        for i in 0..<input.count { input[i] = Float(i + 1) }

        let g = MPSGraph()
        let ph = g.placeholder(shape: [1, NSNumber(value: cIn), NSNumber(value: hIn), NSNumber(value: wIn)], dataType: .float32, name: "in")
        let outT = DKRIFEGraphBuilder.pixelShuffle2(g, ph, channelsOut: cOut, inHeight: hIn, inWidth: wIn, name: "ps")

        let inData = input.withUnsafeBytes { Data($0) }
        let td = MPSGraphTensorData(device: MPSGraphDevice(mtlDevice: device), data: inData, shape: [1, NSNumber(value: cIn), NSNumber(value: hIn), NSNumber(value: wIn)], dataType: .float32)
        let results = g.run(with: queue, feeds: [ph: td], targetTensors: [outT], targetOperations: nil)
        let outND = results[outT]!.mpsndarray()

        var actual = [Float](repeating: 0, count: cOut * (hIn * 2) * (wIn * 2))
        outND.readBytes(&actual, strideBytes: nil)

        var maxErr: Float = 0
        for c in 0..<cOut {
            for y in 0..<hIn {
                for x in 0..<wIn {
                    for ry in 0..<2 {
                        for rx in 0..<2 {
                            let srcCh = c * 4 + ry * 2 + rx
                            let expected = input[(srcCh * hIn + y) * wIn + x]
                            let oy = y * 2 + ry
                            let ox = x * 2 + rx
                            let got = actual[(c * (hIn * 2) + oy) * (wIn * 2) + ox]
                            maxErr = max(maxErr, abs(expected - got))
                        }
                    }
                }
            }
        }
        #expect(maxErr == 0)
    }

    @Test("backwarp (MPSGraph.sampleGrid) matches exact CPU bilinear warp for (dx=+3.25, dy=-2.5)")
    func backwarpExactness() throws {
        guard #available(macOS 13.1, *),
              let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isAISupported(device: device),
              let queue = device.makeCommandQueue() else { return }

        let ch = 3
        let h = 24
        let w = 32
        let dx: Float = 3.25
        let dy: Float = -2.5

        var src = [Float](repeating: 0, count: ch * h * w)
        for c in 0..<ch {
            for y in 0..<h {
                for x in 0..<w {
                    let fx = Float(x) / Float(w - 1)
                    let fy = Float(y) / Float(h - 1)
                    src[(c * h + y) * w + x] = sin(fx * Float(3 + c) + 0.3) * 0.4 + cos(fy * Float(2 + c)) * 0.3 + fx * 0.2 - fy * 0.1
                }
            }
        }

        var flow = [Float](repeating: 0, count: 2 * h * w)
        for i in 0..<(h * w) {
            flow[i] = dx
            flow[h * w + i] = dy
        }

        let g = MPSGraph()
        let srcPH = g.placeholder(shape: [1, NSNumber(value: ch), NSNumber(value: h), NSNumber(value: w)], dataType: .float32, name: "src")
        let flowPH = g.placeholder(shape: [1, 2, NSNumber(value: h), NSNumber(value: w)], dataType: .float32, name: "flow")
        let baseGrid = DKRIFEGraphBuilder.makePixelBaseGrid(g, height: h, width: w)
        let warped = DKRIFEGraphBuilder.backwarp(g, source: srcPH, flow: flowPH, baseGrid: baseGrid, name: "warp")

        let mpsDev = MPSGraphDevice(mtlDevice: device)
        let srcTD = MPSGraphTensorData(device: mpsDev, data: src.withUnsafeBytes { Data($0) }, shape: [1, NSNumber(value: ch), NSNumber(value: h), NSNumber(value: w)], dataType: .float32)
        let flowTD = MPSGraphTensorData(device: mpsDev, data: flow.withUnsafeBytes { Data($0) }, shape: [1, 2, NSNumber(value: h), NSNumber(value: w)], dataType: .float32)

        let results = g.run(with: queue, feeds: [srcPH: srcTD, flowPH: flowTD], targetTensors: [warped], targetOperations: nil)
        var actual = [Float](repeating: 0, count: ch * h * w)
        results[warped]!.mpsndarray().readBytes(&actual, strideBytes: nil)

        var maxErr: Float = 0
        for c in 0..<ch {
            for y in 0..<h {
                for x in 0..<w {
                    let sx = min(max(Float(x) + dx, 0.0), Float(w - 1))
                    let sy = min(max(Float(y) + dy, 0.0), Float(h - 1))
                    let x0 = Int(floor(sx))
                    let y0 = Int(floor(sy))
                    let x1 = min(x0 + 1, w - 1)
                    let y1 = min(y0 + 1, h - 1)
                    let wx = sx - Float(x0)
                    let wy = sy - Float(y0)
                    let v00 = src[(c * h + y0) * w + x0]
                    let v10 = src[(c * h + y0) * w + x1]
                    let v01 = src[(c * h + y1) * w + x0]
                    let v11 = src[(c * h + y1) * w + x1]
                    let expected = (v00 * (1 - wx) + v10 * wx) * (1 - wy) + (v01 * (1 - wx) + v11 * wx) * wy
                    let got = actual[(c * h + y) * w + x]
                    maxErr = max(maxErr, abs(expected - got))
                }
            }
        }
        #expect(maxErr < 1e-4, "backwarp maxError=\(maxErr)")
    }

    @Test("ConvTranspose2d PyTorch [inC, outC, kH, kW] weight layout matches analytical CPU reference")
    func convTranspose2DExactness() throws {
        guard #available(macOS 13.1, *),
              let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isAISupported(device: device),
              let queue = device.makeCommandQueue() else { return }

        let inC = 3
        let outC = 2
        let kH = 4
        let kW = 4
        let stride = 2
        let padding = 1
        let hIn = 4
        let wIn = 5
        let hOut = hIn * 2
        let wOut = wIn * 2

        var inp = [Float](repeating: 0, count: inC * hIn * wIn)
        for i in 0..<inp.count { inp[i] = sin(Float(i) * 0.37 + 0.1) }

        // PyTorch ConvTranspose2d weight layout: [inC, outC, kH, kW]
        var weight = [Float](repeating: 0, count: inC * outC * kH * kW)
        for i in 0..<weight.count { weight[i] = cos(Float(i) * 0.23 - 0.5) * 0.5 }
        let bias: [Float] = [0.15, -0.35]

        let g = MPSGraph()
        let inPH = g.placeholder(shape: [1, NSNumber(value: inC), NSNumber(value: hIn), NSNumber(value: wIn)], dataType: .float32, name: "in")
        let wConst = g.constant(weight.withUnsafeBytes { Data($0) }, shape: [NSNumber(value: inC), NSNumber(value: outC), NSNumber(value: kH), NSNumber(value: kW)], dataType: .float32)
        let bConst = g.constant(bias.withUnsafeBytes { Data($0) }, shape: [1, NSNumber(value: outC), 1, 1], dataType: .float32)
        let outT = DKRIFEGraphBuilder.convTranspose2DLayer(
            g, input: inPH, weightTensor: wConst, biasTensor: bConst,
            outputShape: [1, NSNumber(value: outC), NSNumber(value: hOut), NSNumber(value: wOut)],
            stride: stride, padding: padding, name: "deconv"
        )

        let mpsDev = MPSGraphDevice(mtlDevice: device)
        let inTD = MPSGraphTensorData(device: mpsDev, data: inp.withUnsafeBytes { Data($0) }, shape: [1, NSNumber(value: inC), NSNumber(value: hIn), NSNumber(value: wIn)], dataType: .float32)
        let results = g.run(with: queue, feeds: [inPH: inTD], targetTensors: [outT], targetOperations: nil)
        var actual = [Float](repeating: 0, count: outC * hOut * wOut)
        results[outT]!.mpsndarray().readBytes(&actual, strideBytes: nil)

        // Exact analytical CPU PyTorch ConvTranspose2d reference
        var expected = [Float](repeating: 0, count: outC * hOut * wOut)
        for oc in 0..<outC {
            for oy in 0..<hOut {
                for ox in 0..<wOut {
                    expected[(oc * hOut + oy) * wOut + ox] = bias[oc]
                }
            }
        }
        for ic in 0..<inC {
            for iy in 0..<hIn {
                for ix in 0..<wIn {
                    let xVal = inp[(ic * hIn + iy) * wIn + ix]
                    for oc in 0..<outC {
                        for ky in 0..<kH {
                            let oy = iy * stride + ky - padding
                            guard oy >= 0 && oy < hOut else { continue }
                            for kx in 0..<kW {
                                let ox = ix * stride + kx - padding
                                guard ox >= 0 && ox < wOut else { continue }
                                let wVal = weight[((ic * outC + oc) * kH + ky) * kW + kx]
                                expected[(oc * hOut + oy) * wOut + ox] += xVal * wVal
                            }
                        }
                    }
                }
            }
        }

        var maxErr: Float = 0
        for i in 0..<expected.count {
            maxErr = max(maxErr, abs(expected[i] - actual[i]))
        }
        #expect(maxErr < 1e-4, "ConvTranspose2d maxError=\(maxErr)")
    }

    // MARK: - 4. End-to-End HDR Synthesis, Scene-Cut Snap, Precision Parity & GPU Timing

    @Test("DKRIFEEngine end-to-end HDR >1.0 preservation, scene-cut snap, and GPU benchmark")
    func rifeEngineEndToEndAndBenchmark() throws {
        guard #available(macOS 13.1, *),
              let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isAISupported(device: device),
              let queue = device.makeCommandQueue(),
              let engine = DKRIFEEngine(device: device) else { return }

        // Full v4.26 channel architecture [192, 128, 96, 64, 32] with zero weights so flow=0, maskLogit=0 (m=0.5).
        let rawWeights = Self.makeSyntheticRIFESafeTensors(blockChannels: [192, 128, 96, 64, 32], fillValue: 0.0)
        let weights = try DKRIFESafeTensorsLoader.load(from: rawWeights)

        let fullW = 1280
        let fullH = 720
        func makeHDRTexture(fill: SIMD4<Float>) -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: fullW, height: fullH, mipmapped: false)
            desc.storageMode = .shared
            desc.usage = [.shaderRead, .shaderWrite]
            let tex = device.makeTexture(descriptor: desc)!
            var pixels = [UInt16](repeating: 0, count: fullW * fullH * 4)
            let r = Self.float32ToFloat16Bits(fill.x)
            let g = Self.float32ToFloat16Bits(fill.y)
            let b = Self.float32ToFloat16Bits(fill.z)
            let a = Self.float32ToFloat16Bits(fill.w)
            for i in stride(from: 0, to: pixels.count, by: 4) {
                pixels[i] = r; pixels[i + 1] = g; pixels[i + 2] = b; pixels[i + 3] = a
            }
            tex.replace(region: MTLRegionMake2D(0, 0, fullW, fullH), mipmapLevel: 0, withBytes: pixels, bytesPerRow: fullW * 8)
            return tex
        }

        func readCenterRGB(_ tex: MTLTexture) -> (Float, Float, Float) {
            var pixel = [UInt16](repeating: 0, count: 4)
            tex.getBytes(&pixel, bytesPerRow: 8, from: MTLRegionMake2D(fullW / 2, fullH / 2, 1, 1), mipmapLevel: 0)
            func f16ToF32(_ bits: UInt16) -> Float {
                let sign = UInt32(bits & 0x8000) << 16
                let exp = UInt32((bits >> 10) & 0x1F)
                let frac = UInt32(bits & 0x03FF)
                if exp == 0 { return 0 }
                return Float(bitPattern: sign | ((exp + 112) << 23) | (frac << 13))
            }
            return (f16ToF32(pixel[0]), f16ToF32(pixel[1]), f16ToF32(pixel[2]))
        }

        // Compile mixedFloat16 full v4.26 graph (1280x720 -> inf 448x252, pad 448x256 for .fps120)
        let tCompile0 = ProcessInfo.processInfo.systemUptime
        try engine.prepareSync(weights: weights, width: fullW, height: fullH, mode: .fps120, precision: .mixedFloat16)
        let compileMs = (ProcessInfo.processInfo.systemUptime - tCompile0) * 1000.0

        // 1. HDR highlight preservation (> 1.0 linear P3 values must NOT clip to 1.0)
        let hdrPrev = makeHDRTexture(fill: SIMD4<Float>(2.5, 2.0, 1.5, 1.0))
        let hdrCurr = makeHDRTexture(fill: SIMD4<Float>(2.5, 2.0, 1.5, 1.0))
        let hdrOut = makeHDRTexture(fill: SIMD4<Float>(0, 0, 0, 1))

        let mpsCB = MPSCommandBuffer(from: queue)
        let okHDR = engine.encodeSynthesize(
            mpsCommandBuffer: mpsCB, prevRGBA: hdrPrev, currRGBA: hdrCurr, outRGBA: hdrOut,
            prevPts: 0.0, currPts: 0.041667, alpha: 0.5, mode: .fps120, cutSnapAlpha: 0.5
        )
        #expect(okHDR == true)
        let waitCB = mpsCB.rootCommandBuffer
        mpsCB.commit()
        waitCB.waitUntilCompleted()
        #expect(waitCB.error == nil)

        let centerHDR = readCenterRGB(hdrOut)
        #expect(abs(centerHDR.0 - 2.5) < 0.02, "Expected HDR R=2.5 preserved, got \(centerHDR.0)")
        #expect(abs(centerHDR.1 - 2.0) < 0.02, "Expected HDR G=2.0 preserved, got \(centerHDR.1)")
        #expect(abs(centerHDR.2 - 1.5) < 0.02, "Expected HDR B=1.5 preserved, got \(centerHDR.2)")

        // 2. Warm steady-state benchmark (same PTS pair -> Head cached, measures IFNet + HDR synth)
        var warmTimesMs: [Double] = []
        for step in 1...5 {
            let alpha = Float(step) / 6.0
            let t0 = ProcessInfo.processInfo.systemUptime
            let cb = MPSCommandBuffer(from: queue)
            let ok = engine.encodeSynthesize(
                mpsCommandBuffer: cb, prevRGBA: hdrPrev, currRGBA: hdrCurr, outRGBA: hdrOut,
                prevPts: 0.0, currPts: 0.041667, alpha: alpha, mode: .fps120, cutSnapAlpha: 0.5
            )
            #expect(ok == true)
            let root = cb.rootCommandBuffer
            cb.commit()
            root.waitUntilCompleted()
            #expect(root.error == nil)
            warmTimesMs.append((ProcessInfo.processInfo.systemUptime - t0) * 1000.0)
        }
        let medianMixedMs = warmTimesMs.sorted()[warmTimesMs.count / 2]

        // 3. Also benchmark FP32 on the exact same v4.26 architecture for comparison
        try engine.prepareSync(weights: weights, width: fullW, height: fullH, mode: .fps120, precision: .float32)
        // Prime Head cache
        do {
            let cb = MPSCommandBuffer(from: queue)
            _ = engine.encodeSynthesize(mpsCommandBuffer: cb, prevRGBA: hdrPrev, currRGBA: hdrCurr, outRGBA: hdrOut, prevPts: 1.0, currPts: 1.041667, alpha: 0.5, mode: .fps120)
            let r = cb.rootCommandBuffer; cb.commit(); r.waitUntilCompleted()
        }
        var fp32TimesMs: [Double] = []
        for step in 1...5 {
            let t0 = ProcessInfo.processInfo.systemUptime
            let cb = MPSCommandBuffer(from: queue)
            _ = engine.encodeSynthesize(mpsCommandBuffer: cb, prevRGBA: hdrPrev, currRGBA: hdrCurr, outRGBA: hdrOut, prevPts: 1.0, currPts: 1.041667, alpha: Float(step) / 6.0, mode: .fps120)
            let r = cb.rootCommandBuffer; cb.commit(); r.waitUntilCompleted()
            fp32TimesMs.append((ProcessInfo.processInfo.systemUptime - t0) * 1000.0)
        }
        let medianFP32Ms = fp32TimesMs.sorted()[fp32TimesMs.count / 2]
        print(String(format: "[RIFE Benchmark M1 Pro 1280x720 -> 448x256 v4.26] compile=%.1fms mixedFP16_median=%.2fms fp32_median=%.2fms lastGPU=%.2fms",
                     compileMs, medianMixedMs, medianFP32Ms, engine.lastInferenceMs))

        // 4. Scene-cut protection: hard cut dark (0.05) -> bright (1.8) must snap at cutSnapAlpha
        let darkPrev = makeHDRTexture(fill: SIMD4<Float>(0.05, 0.05, 0.05, 1.0))
        let brightCurr = makeHDRTexture(fill: SIMD4<Float>(1.8, 1.8, 1.8, 1.0))
        let cutOutBefore = makeHDRTexture(fill: SIMD4<Float>(0, 0, 0, 1))
        let cutOutAfter = makeHDRTexture(fill: SIMD4<Float>(0, 0, 0, 1))

        do {
            let cb = MPSCommandBuffer(from: queue)
            let ok = engine.encodeSynthesize(
                mpsCommandBuffer: cb, prevRGBA: darkPrev, currRGBA: brightCurr, outRGBA: cutOutBefore,
                prevPts: 10.0, currPts: 10.041667, alpha: 0.3, mode: .fps120, cutSnapAlpha: 0.6
            )
            #expect(ok == true)
            let r = cb.rootCommandBuffer; cb.commit(); r.waitUntilCompleted()
            #expect(r.error == nil)
        }
        let cutStats = engine.latestSceneCutStats()
        #expect(cutStats?.isCut == 1)
        let beforeRGB = readCenterRGB(cutOutBefore)
        #expect(abs(beforeRGB.0 - 0.05) < 0.02, "Scene cut alpha < cutSnapAlpha should snap to prev (0.05), got \(beforeRGB.0)")

        do {
            let cb = MPSCommandBuffer(from: queue)
            let ok = engine.encodeSynthesize(
                mpsCommandBuffer: cb, prevRGBA: darkPrev, currRGBA: brightCurr, outRGBA: cutOutAfter,
                prevPts: 10.0, currPts: 10.041667, alpha: 0.75, mode: .fps120, cutSnapAlpha: 0.6
            )
            #expect(ok == true)
            let r = cb.rootCommandBuffer; cb.commit(); engine.teardown()
            #expect(r.status == .completed && r.error == nil)
        }
        let afterRGB = readCenterRGB(cutOutAfter)
        #expect(abs(afterRGB.0 - 1.8) < 0.02, "Scene cut alpha >= cutSnapAlpha should snap to curr (1.8), got \(afterRGB.0)")
    }

    @Test("DKRIFEEngine async background compilation reaches ready state and mixedFP16 matches FP32 parity")
    func rifeAsyncCompilationAndPrecisionParity() async throws {
        guard #available(macOS 13.1, *),
              let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isAISupported(device: device),
              let queue = device.makeCommandQueue(),
              let engine = DKRIFEEngine(device: device) else { return }

        // Non-zero small weights to verify FP32 vs mixedFP16 numerical parity across all 5 IFBlocks
        let rawWeights = Self.makeSyntheticRIFESafeTensors(blockChannels: [32, 32, 32, 32, 32], fillValue: 0.002)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let modelURL = tmpDir.appendingPathComponent("rife_test.safetensors")
        try rawWeights.write(to: modelURL)

        // Verify non-blocking async compilation transitions cleanly to .ready
        engine.prepareAsync(modelURL: modelURL, width: 256, height: 128, mode: .fps120)
        var reachedReady = false
        for _ in 0..<200 {
            let st = engine.status(forModelURL: modelURL, width: 256, height: 128, mode: .fps120)
            if st == .ready {
                reachedReady = true
                break
            }
            if case .failed(let reason) = st {
                Issue.record("Async compile failed: \(reason)")
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(reachedReady == true)

        // Compare FP32 vs mixedFloat16 outputs on identical non-trivial input
        let weights = try DKRIFESafeTensorsLoader.load(from: rawWeights)
        let compiledF32 = try DKRIFEGraphBuilder.compile(device: device, weights: weights, padHeight: 128, padWidth: 256, precision: .float32)
        let compiledF16 = try DKRIFEGraphBuilder.compile(device: device, weights: weights, padHeight: 128, padWidth: 256, precision: .mixedFloat16)

        let plane = 128 * 256
        var img0 = [Float](repeating: 0, count: 3 * plane)
        var img1 = [Float](repeating: 0, count: 3 * plane)
        for i in 0..<img0.count {
            img0[i] = 0.25 + 0.2 * sin(Float(i) * 0.013)
            img1[i] = 0.30 + 0.2 * cos(Float(i) * 0.011)
        }
        let mpsDev = MPSGraphDevice(mtlDevice: device)
        let imgShape: [NSNumber] = [1, 3, 128, 256]
        let featShape: [NSNumber] = [1, 4, 128, 256]
        let flowShape: [NSNumber] = [1, 4, 128, 256]
        let maskShape: [NSNumber] = [1, 1, 128, 256]
        let tsVal: [Float] = [0.5]

        func runFull(_ execs: DKRIFECompiledExecutables) -> ([Float], [Float]) {
            let img0TD = MPSGraphTensorData(device: mpsDev, data: img0.withUnsafeBytes { Data($0) }, shape: imgShape, dataType: .float32)
            let img1TD = MPSGraphTensorData(device: mpsDev, data: img1.withUnsafeBytes { Data($0) }, shape: imgShape, dataType: .float32)
            let tsTD = MPSGraphTensorData(device: mpsDev, data: tsVal.withUnsafeBytes { Data($0) }, shape: [1, 1, 1, 1], dataType: .float32)

            let f0Buf = device.makeBuffer(length: 4 * plane * 4, options: .storageModeShared)!
            let f1Buf = device.makeBuffer(length: 4 * plane * 4, options: .storageModeShared)!
            let flowBuf = device.makeBuffer(length: 4 * plane * 4, options: .storageModeShared)!
            let maskBuf = device.makeBuffer(length: plane * 4, options: .storageModeShared)!

            let f0TD = MPSGraphTensorData(f0Buf, shape: featShape, dataType: .float32)
            let f1TD = MPSGraphTensorData(f1Buf, shape: featShape, dataType: .float32)
            let flowTD = MPSGraphTensorData(flowBuf, shape: flowShape, dataType: .float32)
            let maskTD = MPSGraphTensorData(maskBuf, shape: maskShape, dataType: .float32)

            let mpsCB = MPSCommandBuffer(from: queue)
            _ = execs.encodeExecutable.encode(to: mpsCB, inputs: [img0TD], results: [f0TD], executionDescriptor: nil)
            _ = execs.encodeExecutable.encode(to: mpsCB, inputs: [img1TD], results: [f1TD], executionDescriptor: nil)
            let inputs = execs.orderedIFNetInputs(img0: img0TD, img1: img1TD, f0: f0TD, f1: f1TD, timestep: tsTD)
            _ = execs.ifnetExecutable.encode(to: mpsCB, inputs: inputs, results: [flowTD, maskTD], executionDescriptor: nil)
            let root = mpsCB.rootCommandBuffer
            mpsCB.commit()
            root.waitUntilCompleted()

            let flowPtr = flowBuf.contents().bindMemory(to: Float.self, capacity: 4 * plane)
            let maskPtr = maskBuf.contents().bindMemory(to: Float.self, capacity: plane)
            return (Array(UnsafeBufferPointer(start: flowPtr, count: 4 * plane)),
                    Array(UnsafeBufferPointer(start: maskPtr, count: plane)))
        }

        let (flow32, mask32) = runFull(compiledF32)
        let (flow16, mask16) = runFull(compiledF16)
        var maxFlowErr: Float = 0
        var maxMaskErr: Float = 0
        for i in 0..<flow32.count { maxFlowErr = max(maxFlowErr, abs(flow32[i] - flow16[i])) }
        for i in 0..<mask32.count { maxMaskErr = max(maxMaskErr, abs(mask32[i] - mask16[i])) }
        print(String(format: "[RIFE Parity FP32 vs mixedFP16] maxFlowErr=%.6f maxMaskErr=%.6f", maxFlowErr, maxMaskErr))
        #expect(maxFlowErr < 1e-3, "maxFlowErr=\(maxFlowErr)")
        #expect(maxMaskErr < 1e-3, "maxMaskErr=\(maxMaskErr)")
    }

    // MARK: - Opt-in Real RIFE v4.26 End-to-End Download + Motion Accuracy Test

    @Test("Live RIFE v4.26 download, SHA-256 verification, and real moving-HDR motion interpolation")
    func liveRIFEModelDownloadAndInterpolationAccuracy() async throws {
        guard ProcessInfo.processInfo.environment["DONBY_RUN_LIVE_RIFE_MODEL_TEST"] == "1" else { return }
        guard #available(macOS 13.1, *),
              let device = MTLCreateSystemDefaultDevice(),
              DKSuperFrameCapability.isAISupported(device: device),
              let queue = device.makeCommandQueue(),
              let engine = DKRIFEEngine(device: device) else {
            return
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("donby-live-rife-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let mgr = RIFEModelManager(descriptor: .rifeV426, storageDirectory: tmpDir)
        #expect(mgr.state == .notDownloaded)
        mgr.startDownloadIfNeeded()

        var modelURL: URL?
        for _ in 0..<1200 {
            switch mgr.state {
            case .ready(let url):
                modelURL = url
            case .failed(let msg):
                Issue.record("Live RIFE download failed: \(msg)")
                return
            default:
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            if modelURL != nil { break }
        }
        guard let verifiedURL = modelURL else {
            Issue.record("Timed out waiting for live RIFE download")
            return
        }

        let weights = try DKRIFESafeTensorsLoader.load(from: verifiedURL)
        #expect(weights.blockChannels == [192, 128, 96, 64, 32])

        let w = 640
        let h = 360
        func makeFrame(shiftX: Int, shiftY: Int) -> [SIMD4<Float>] {
            var px = [SIMD4<Float>](repeating: SIMD4<Float>(0.06, 0.08, 0.12, 1.0), count: w * h)
            let cx = w / 2 + shiftX
            let cy = h / 2 + shiftY
            let half = 48
            for y in max(0, cy - half)..<min(h, cy + half) {
                for x in max(0, cx - half)..<min(w, cx + half) {
                    let dx = Float(x - cx) / Float(half)
                    let dy = Float(y - cy) / Float(half)
                    let r = sqrt(dx * dx + dy * dy)
                    guard r <= 1.0 else { continue }
                    let ring: Float = (r < 0.35) ? 1.85 : (r < 0.7 ? 0.95 : 0.45)
                    let stripe: Float = ((x - cx + y - cy) & 8) == 0 ? 1.0 : 0.6
                    px[y * w + x] = SIMD4<Float>(ring * stripe, 0.75 * ring, 0.35 * ring, 1.0)
                }
            }
            return px
        }

        let prevPx = makeFrame(shiftX: -12, shiftY: -6)
        let currPx = makeFrame(shiftX: 12, shiftY: 6)
        let midGT = makeFrame(shiftX: 0, shiftY: 0)

        func uploadRGBA16F(_ pixels: [SIMD4<Float>]) -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            let tex = device.makeTexture(descriptor: desc)!
            var raw = [UInt16](repeating: 0, count: w * h * 4)
            for i in 0..<pixels.count {
                raw[i * 4 + 0] = Float16(pixels[i].x).bitPattern
                raw[i * 4 + 1] = Float16(pixels[i].y).bitPattern
                raw[i * 4 + 2] = Float16(pixels[i].z).bitPattern
                raw[i * 4 + 3] = Float16(pixels[i].w).bitPattern
            }
            raw.withUnsafeBytes { ptr in
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: ptr.baseAddress!, bytesPerRow: w * 8)
            }
            return tex
        }
        func readRGBA16F(_ tex: MTLTexture) -> [SIMD4<Float>] {
            var raw = [UInt16](repeating: 0, count: w * h * 4)
            raw.withUnsafeMutableBytes { ptr in
                tex.getBytes(ptr.baseAddress!, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            return (0..<(w * h)).map { i in
                SIMD4<Float>(
                    Float(Float16(bitPattern: raw[i * 4 + 0])),
                    Float(Float16(bitPattern: raw[i * 4 + 1])),
                    Float(Float16(bitPattern: raw[i * 4 + 2])),
                    Float(Float16(bitPattern: raw[i * 4 + 3]))
                )
            }
        }

        let prevTex = uploadRGBA16F(prevPx)
        let currTex = uploadRGBA16F(currPx)
        let outTex = uploadRGBA16F([SIMD4<Float>](repeating: .zero, count: w * h))

        for mode in [DKSuperFrameMode.fps60, DKSuperFrameMode.fps120] {
            try engine.prepareSync(weights: weights, width: w, height: h, mode: mode, precision: .float32, modelURL: verifiedURL)
            // Warmup + timed passes
            for iter in 0..<6 {
                let mpsCB = MPSCommandBuffer(from: queue)
                let ok = engine.encodeSynthesize(
                    mpsCommandBuffer: mpsCB, prevRGBA: prevTex, currRGBA: currTex, outRGBA: outTex,
                    prevPts: 0.0, currPts: 0.041667, alpha: 0.5, mode: mode, cutSnapAlpha: 0.5
                )
                #expect(ok == true)
                let root = mpsCB.rootCommandBuffer
                mpsCB.commit()
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    root.addCompletedHandler { _ in cont.resume() }
                }
                if iter == 5 {
                    let outPx = readRGBA16F(outTex)
                    var rifeErr: Double = 0
                    var blendErr: Double = 0
                    var peakOut: Float = 0
                    for i in 0..<outPx.count {
                        let o = outPx[i]
                        let g = midGT[i]
                        let b = (prevPx[i] + currPx[i]) * 0.5
                        peakOut = max(peakOut, o.x)
                        rifeErr += Double(abs(o.x - g.x) + abs(o.y - g.y) + abs(o.z - g.z))
                        blendErr += Double(abs(b.x - g.x) + abs(b.y - g.y) + abs(b.z - g.z))
                    }
                    let rifeMAE = rifeErr / Double(outPx.count * 3)
                    let blendMAE = blendErr / Double(outPx.count * 3)
                    print(String(format: "[LIVE RIFE v4.26 %@] gpuMs=%.2fms rifeMAE=%.5f naiveBlendMAE=%.5f ratio=%.2fx peakHDR=%.2f",
                                 mode.displayLabel, engine.lastInferenceMs, rifeMAE, blendMAE, blendMAE / max(rifeMAE, 1e-9), peakOut))
                    #expect(rifeMAE < blendMAE * 0.45, "Expected real RIFE motion accuracy << naive blend: rifeMAE=\(rifeMAE) blendMAE=\(blendMAE)")
                    #expect(peakOut > 1.4, "Expected HDR > 1.0 highlight preservation, got \(peakOut)")
                }
            }
        }
    }
}
