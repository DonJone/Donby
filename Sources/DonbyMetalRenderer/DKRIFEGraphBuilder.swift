import Foundation
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph

/// Compute precision for compiled RIFE MPSGraph executables.
public enum DKRIFEGraphPrecision: Sendable, Equatable {
    /// Full FP32 across all convolutions, warps, and activations.
    case float32
    /// FP16 convolutions/activations with FP32 grid warping and flow accumulation.
    case mixedFloat16
}

/// Errors thrown during RIFE MPSGraph construction or Metal compilation.
public enum DKRIFEGraphError: Error, Sendable {
    case invalidDimensions(width: Int, height: Int)
    case weightsMissing(String)
    case compileFailed(String)
}

/// Compiled RIFE v4.25-lite / v4.26 MPSGraph pair:
/// - `encodeExecutable`: `Head` encoder (`[1, 3, H, W] -> [1, 4, H, W]`), cached per frame PTS.
/// - `ifnetExecutable`: 5-block `IFNet` (`img0, img1, f0, f1, timestep -> flow [1, 4, H, W], mask [1, 1, H, W]`).
@available(macOS 13.1, *)
public final class DKRIFECompiledExecutables: @unchecked Sendable {
    public let padWidth: Int
    public let padHeight: Int
    public let precision: DKRIFEGraphPrecision

    public let encodeExecutable: MPSGraphExecutable
    public let ifnetExecutable: MPSGraphExecutable

    /// Ordered indices mapping logical IFNet inputs `(img0, img1, f0, f1, timestep)` into
    /// `ifnetExecutable.feedTensors` order required by `encode(to:inputs:results:executionDescriptor:)`.
    public let ifnetInputSlots: [Int]

    internal init(
        padWidth: Int,
        padHeight: Int,
        precision: DKRIFEGraphPrecision,
        encodeExecutable: MPSGraphExecutable,
        ifnetExecutable: MPSGraphExecutable,
        ifnetInputSlots: [Int]
    ) {
        self.padWidth = padWidth
        self.padHeight = padHeight
        self.precision = precision
        self.encodeExecutable = encodeExecutable
        self.ifnetExecutable = ifnetExecutable
        self.ifnetInputSlots = ifnetInputSlots
    }

    /// Reorders `[img0, img1, f0, f1, timestep]` into the exact `feedTensors` order of
    /// `ifnetExecutable`.
    public func orderedIFNetInputs(
        img0: MPSGraphTensorData,
        img1: MPSGraphTensorData,
        f0: MPSGraphTensorData,
        f1: MPSGraphTensorData,
        timestep: MPSGraphTensorData
    ) -> [MPSGraphTensorData] {
        let logical = [img0, img1, f0, f1, timestep]
        return ifnetInputSlots.map { logical[$0] }
    }
}

/// Constructs and compiles exact RIFE v4.25-lite / v4.26 `MPSGraphExecutable`s for a fixed
/// `(padHeight, padWidth)` (both multiples of 64).
@available(macOS 13.1, *)
public enum DKRIFEGraphBuilder {

    /// Builds and compiles both `encode` (`Head`) and `IFNet` executables for `device`.
    public static func compile(
        device: MTLDevice,
        weights: DKRIFEWeights,
        padHeight: Int,
        padWidth: Int,
        precision: DKRIFEGraphPrecision = .mixedFloat16
    ) throws -> DKRIFECompiledExecutables {
        guard padWidth >= 64, padHeight >= 64, padWidth % 64 == 0, padHeight % 64 == 0 else {
            throw DKRIFEGraphError.invalidDimensions(width: padWidth, height: padHeight)
        }

        let mpsDevice = MPSGraphDevice(mtlDevice: device)
        let compDesc = MPSGraphCompilationDescriptor()
        compDesc.optimizationLevel = .level1

        let encodeExec = try compileHead(
            mpsDevice: mpsDevice,
            weights: weights,
            padHeight: padHeight,
            padWidth: padWidth,
            precision: precision,
            compilationDescriptor: compDesc
        )

        let (ifnetExec, inputSlots) = try compileIFNet(
            mpsDevice: mpsDevice,
            weights: weights,
            padHeight: padHeight,
            padWidth: padWidth,
            precision: precision,
            compilationDescriptor: compDesc
        )

        return DKRIFECompiledExecutables(
            padWidth: padWidth,
            padHeight: padHeight,
            precision: precision,
            encodeExecutable: encodeExec,
            ifnetExecutable: ifnetExec,
            ifnetInputSlots: inputSlots
        )
    }

    // MARK: - Head (`encode`)

    private static func compileHead(
        mpsDevice: MPSGraphDevice,
        weights: DKRIFEWeights,
        padHeight: Int,
        padWidth: Int,
        precision: DKRIFEGraphPrecision,
        compilationDescriptor: MPSGraphCompilationDescriptor
    ) throws -> MPSGraphExecutable {
        let g = MPSGraph()
        let imgShape: [NSNumber] = [1, 3, NSNumber(value: padHeight), NSNumber(value: padWidth)]
        let img = g.placeholder(shape: imgShape, dataType: .float32, name: "img")

        let computeType: MPSDataType = (precision == .mixedFloat16) ? .float16 : .float32
        var x = castIfNeeded(g, img, to: computeType, name: "head_in_cast")

        x = try conv2d(g, x, weights: weights, weightKey: "encode.cnn0.weight", biasKey: "encode.cnn0.bias", stride: 2, padding: 1, computeType: computeType, name: "encode.cnn0")
        x = g.leakyReLU(with: x, alpha: 0.2, name: "encode.relu0")

        x = try conv2d(g, x, weights: weights, weightKey: "encode.cnn1.weight", biasKey: "encode.cnn1.bias", stride: 1, padding: 1, computeType: computeType, name: "encode.cnn1")
        x = g.leakyReLU(with: x, alpha: 0.2, name: "encode.relu1")

        x = try conv2d(g, x, weights: weights, weightKey: "encode.cnn2.weight", biasKey: "encode.cnn2.bias", stride: 1, padding: 1, computeType: computeType, name: "encode.cnn2")
        x = g.leakyReLU(with: x, alpha: 0.2, name: "encode.relu2")

        let outShape: [NSNumber] = [1, 4, NSNumber(value: padHeight), NSNumber(value: padWidth)]
        x = try convTranspose2d(
            g, x, weights: weights,
            weightKey: "encode.cnn3.weight", biasKey: "encode.cnn3.bias",
            outputShape: outShape, stride: 2, padding: 1, computeType: computeType, name: "encode.cnn3"
        )

        let outF32 = castIfNeeded(g, x, to: .float32, name: "head_out_f32")

        let feeds: [MPSGraphTensor: MPSGraphShapedType] = [
            img: MPSGraphShapedType(shape: imgShape, dataType: .float32)
        ]
        return g.compile(
            with: mpsDevice,
            feeds: feeds,
            targetTensors: [outF32],
            targetOperations: nil,
            compilationDescriptor: compilationDescriptor
        )
    }

    // MARK: - IFNet (5-block multiscale flow + mask)

    private static func compileIFNet(
        mpsDevice: MPSGraphDevice,
        weights: DKRIFEWeights,
        padHeight: Int,
        padWidth: Int,
        precision: DKRIFEGraphPrecision,
        compilationDescriptor: MPSGraphCompilationDescriptor
    ) throws -> (MPSGraphExecutable, [Int]) {
        let g = MPSGraph()
        let hNum = NSNumber(value: padHeight)
        let wNum = NSNumber(value: padWidth)
        let imgShape: [NSNumber] = [1, 3, hNum, wNum]
        let featShape: [NSNumber] = [1, 4, hNum, wNum]
        let tsShape: [NSNumber] = [1, 1, 1, 1]

        let img0 = g.placeholder(shape: imgShape, dataType: .float32, name: "img0")
        let img1 = g.placeholder(shape: imgShape, dataType: .float32, name: "img1")
        let f0 = g.placeholder(shape: featShape, dataType: .float32, name: "f0")
        let f1 = g.placeholder(shape: featShape, dataType: .float32, name: "f1")
        let timestep = g.placeholder(shape: tsShape, dataType: .float32, name: "timestep")

        let computeType: MPSDataType = (precision == .mixedFloat16) ? .float16 : .float32
        let tMap = g.broadcast(timestep, shape: [1, 1, hNum, wNum], name: "timestep_map")
        let baseGrid = makePixelBaseGrid(g, height: padHeight, width: padWidth)

        let scaleList = [16, 8, 4, 2, 1]
        var warped0 = img0
        var warped1 = img1
        var flow: MPSGraphTensor? = nil
        var mask: MPSGraphTensor? = nil
        var feat: MPSGraphTensor? = nil

        for i in 0..<5 {
            let scale = scaleList[i]
            let hS = padHeight / scale
            let wS = padWidth / scale
            let prefix = "blocks.\(i)"

            let blockInput: MPSGraphTensor
            if i == 0 {
                let xCat = g.concatTensors([img0, img1, f0, f1, tMap], dimension: 1, name: "\(prefix).in_cat")
                blockInput = resizeBilinear(g, xCat, height: hS, width: wS, name: "\(prefix).down_x")
            } else {
                guard let curFlow = flow, let curMask = mask, let curFeat = feat else {
                    throw DKRIFEGraphError.compileFailed("Missing recurrent state at block \(i)")
                }
                let flow0 = sliceChannels(g, curFlow, start: 0, length: 2, height: padHeight, width: padWidth, name: "\(prefix).flow0")
                let flow1 = sliceChannels(g, curFlow, start: 2, length: 2, height: padHeight, width: padWidth, name: "\(prefix).flow1")
                let wf0 = backwarp(g, source: f0, flow: flow0, baseGrid: baseGrid, name: "\(prefix).warp_f0")
                let wf1 = backwarp(g, source: f1, flow: flow1, baseGrid: baseGrid, name: "\(prefix).warp_f1")

                let x24 = g.concatTensors([warped0, warped1, wf0, wf1, tMap, curMask, curFeat], dimension: 1, name: "\(prefix).cat24")
                if scale > 1 {
                    let xScaled = resizeBilinear(g, x24, height: hS, width: wS, name: "\(prefix).down_x")
                    let fDown = resizeBilinear(g, curFlow, height: hS, width: wS, name: "\(prefix).down_flow")
                    let invScale = g.constant(1.0 / Double(scale), dataType: .float32)
                    let fScaled = g.multiplication(fDown, invScale, name: "\(prefix).scale_down_flow")
                    blockInput = g.concatTensors([xScaled, fScaled], dimension: 1, name: "\(prefix).cat28")
                } else {
                    blockInput = g.concatTensors([x24, curFlow], dimension: 1, name: "\(prefix).cat28")
                }
            }

            // IFBlock forward: conv0.0 (s=2) -> conv0.1 (s=2) -> 8x ResConv -> lastconv (s=2) -> PixelShuffle(2)
            var h = castIfNeeded(g, blockInput, to: computeType, name: "\(prefix).in_cast")
            h = try conv2d(g, h, weights: weights, weightKey: "\(prefix).conv0.0.0.weight", biasKey: "\(prefix).conv0.0.0.bias", stride: 2, padding: 1, computeType: computeType, name: "\(prefix).conv0.0")
            h = g.leakyReLU(with: h, alpha: 0.2, name: "\(prefix).relu0.0")

            h = try conv2d(g, h, weights: weights, weightKey: "\(prefix).conv0.1.0.weight", biasKey: "\(prefix).conv0.1.0.bias", stride: 2, padding: 1, computeType: computeType, name: "\(prefix).conv0.1")
            h = g.leakyReLU(with: h, alpha: 0.2, name: "\(prefix).relu0.1")

            for j in 0..<8 {
                let cbName = "\(prefix).convblock.\(j)"
                let convOut = try conv2d(
                    g, h, weights: weights,
                    weightKey: "\(cbName).conv.weight", biasKey: "\(cbName).conv.bias",
                    stride: 1, padding: 1, computeType: computeType, name: "\(cbName).conv"
                )
                let beta = try constantTensor(g, weights: weights, key: "\(cbName).beta", computeType: computeType)
                let scaled = g.multiplication(convOut, beta, name: "\(cbName).mul_beta")
                let resid = g.addition(scaled, h, name: "\(cbName).resid")
                h = g.leakyReLU(with: resid, alpha: 0.2, name: "\(cbName).relu")
            }

            let h2 = hS / 2
            let w2 = wS / 2
            let lastOutShape: [NSNumber] = [1, 52, NSNumber(value: h2), NSNumber(value: w2)]
            let lastOut = try convTranspose2d(
                g, h, weights: weights,
                weightKey: "\(prefix).lastconv.0.weight", biasKey: "\(prefix).lastconv.0.bias",
                outputShape: lastOutShape, stride: 2, padding: 1, computeType: computeType, name: "\(prefix).lastconv"
            )
            let shuffled = pixelShuffle2(g, lastOut, channelsOut: 13, inHeight: h2, inWidth: w2, name: "\(prefix).ps2")
            let shuffledF32 = castIfNeeded(g, shuffled, to: .float32, name: "\(prefix).ps2_f32")

            let tmp: MPSGraphTensor
            if scale > 1 {
                tmp = resizeBilinear(g, shuffledF32, height: padHeight, width: padWidth, name: "\(prefix).up_tmp")
            } else {
                tmp = shuffledF32
            }

            let rawFlow = sliceChannels(g, tmp, start: 0, length: 4, height: padHeight, width: padWidth, name: "\(prefix).raw_flow")
            let scaleConst = g.constant(Double(scale), dataType: .float32)
            let fd = (scale > 1) ? g.multiplication(rawFlow, scaleConst, name: "\(prefix).flow_delta") : rawFlow

            mask = sliceChannels(g, tmp, start: 4, length: 1, height: padHeight, width: padWidth, name: "\(prefix).mask")
            feat = sliceChannels(g, tmp, start: 5, length: 8, height: padHeight, width: padWidth, name: "\(prefix).feat")

            if let prevFlow = flow {
                flow = g.addition(prevFlow, fd, name: "\(prefix).flow_accum")
            } else {
                flow = fd
            }

            if i < 4, let curFlow = flow {
                let flow0 = sliceChannels(g, curFlow, start: 0, length: 2, height: padHeight, width: padWidth, name: "\(prefix).wflow0")
                let flow1 = sliceChannels(g, curFlow, start: 2, length: 2, height: padHeight, width: padWidth, name: "\(prefix).wflow1")
                warped0 = backwarp(g, source: img0, flow: flow0, baseGrid: baseGrid, name: "\(prefix).warp_img0")
                warped1 = backwarp(g, source: img1, flow: flow1, baseGrid: baseGrid, name: "\(prefix).warp_img1")
            }
        }

        guard let finalFlow = flow, let finalMask = mask else {
            throw DKRIFEGraphError.compileFailed("IFNet produced no output tensors")
        }

        let feeds: [MPSGraphTensor: MPSGraphShapedType] = [
            img0: MPSGraphShapedType(shape: imgShape, dataType: .float32),
            img1: MPSGraphShapedType(shape: imgShape, dataType: .float32),
            f0: MPSGraphShapedType(shape: featShape, dataType: .float32),
            f1: MPSGraphShapedType(shape: featShape, dataType: .float32),
            timestep: MPSGraphShapedType(shape: tsShape, dataType: .float32)
        ]
        let executable = g.compile(
            with: mpsDevice,
            feeds: feeds,
            targetTensors: [finalFlow, finalMask],
            targetOperations: nil,
            compilationDescriptor: compilationDescriptor
        )

        let logicalPlaceholders = [img0, img1, f0, f1, timestep]
        let feedTensors = executable.feedTensors ?? []
        guard feedTensors.count == logicalPlaceholders.count else {
            throw DKRIFEGraphError.compileFailed("Unexpected IFNet feed tensor count \(feedTensors.count)")
        }
        var slots: [Int] = []
        slots.reserveCapacity(feedTensors.count)
        for feed in feedTensors {
            guard let idx = logicalPlaceholders.firstIndex(where: { $0 === feed }) else {
                throw DKRIFEGraphError.compileFailed("Unrecognized IFNet feed tensor")
            }
            slots.append(idx)
        }
        return (executable, slots)
    }

    // MARK: - Verified Graph Building Blocks (internal for GPU parity tests)

    /// Exact PyTorch `nn.PixelShuffle(2)` (CRD layout):
    /// `[1, C*4, H, W] -> [1, C, 2, 2, H, W] -> permute(0,1,4,2,5,3) -> [1, C, H*2, W*2]`.
    public static func pixelShuffle2(
        _ g: MPSGraph,
        _ input: MPSGraphTensor,
        channelsOut: Int,
        inHeight: Int,
        inWidth: Int,
        name: String
    ) -> MPSGraphTensor {
        let r1 = g.reshape(
            input,
            shape: [1, NSNumber(value: channelsOut), 2, 2, NSNumber(value: inHeight), NSNumber(value: inWidth)],
            name: "\(name)_r1"
        )
        let t = g.transpose(r1, permutation: [0, 1, 4, 2, 5, 3], name: "\(name)_t")
        return g.reshape(
            t,
            shape: [1, NSNumber(value: channelsOut), NSNumber(value: inHeight * 2), NSNumber(value: inWidth * 2)],
            name: "\(name)_r2"
        )
    }

    /// Precomputes constant pixel coordinate grid `[1, H, W, 2]` where `[0, y, x] = (Float(x), Float(y))`.
    public static func makePixelBaseGrid(_ g: MPSGraph, height: Int, width: Int) -> MPSGraphTensor {
        var coords = [Float](repeating: 0, count: height * width * 2)
        var idx = 0
        for y in 0..<height {
            let fy = Float(y)
            for x in 0..<width {
                coords[idx] = Float(x)
                coords[idx + 1] = fy
                idx += 2
            }
        }
        let data = coords.withUnsafeBytes { Data($0) }
        return g.constant(data, shape: [1, NSNumber(value: height), NSNumber(value: width), 2], dataType: .float32)
    }

    /// Exact PyTorch `warp(tenInput, tenFlow)` using `MPSGraph.sampleGrid`:
    /// samples `source` (`[1, C, H, W]`) at `(x + flow_x, y + flow_y)` with bilinear interpolation,
    /// `alignCorners = true`, and border clamping (`.clampToEdge`).
    public static func backwarp(
        _ g: MPSGraph,
        source: MPSGraphTensor,
        flow: MPSGraphTensor,
        baseGrid: MPSGraphTensor,
        name: String
    ) -> MPSGraphTensor {
        let flowNHWC = g.transpose(flow, permutation: [0, 2, 3, 1], name: "\(name)_nhwc")
        let coords = g.addition(baseGrid, flowNHWC, name: "\(name)_coords")
        return g.sampleGrid(
            withSourceTensor: source,
            coordinateTensor: coords,
            layout: .NCHW,
            normalizeCoordinates: false,
            relativeCoordinates: false,
            alignCorners: true,
            paddingMode: .clampToEdge,
            samplingMode: .bilinear,
            constantValue: 0.0,
            name: name
        )
    }

    /// Exact PyTorch `ConvTranspose2d(inC, outC, kH, kW, stride, padding)` where PyTorch weights
    /// are stored as `[inC, outC, kH, kW]` (= `.OIHW` of the corresponding forward Conv2d descriptor).
    public static func convTranspose2DLayer(
        _ g: MPSGraph,
        input: MPSGraphTensor,
        weightTensor: MPSGraphTensor,
        biasTensor: MPSGraphTensor?,
        outputShape: [NSNumber],
        stride: Int,
        padding: Int,
        name: String
    ) -> MPSGraphTensor {
        let desc = MPSGraphConvolution2DOpDescriptor(
            strideInX: stride,
            strideInY: stride,
            dilationRateInX: 1,
            dilationRateInY: 1,
            groups: 1,
            paddingLeft: padding,
            paddingRight: padding,
            paddingTop: padding,
            paddingBottom: padding,
            paddingStyle: .explicit,
            dataLayout: .NCHW,
            weightsLayout: .OIHW
        )!
        let conv = g.convolutionTranspose2D(
            input,
            weights: weightTensor,
            outputShape: outputShape,
            descriptor: desc,
            name: name
        )
        if let biasTensor {
            return g.addition(conv, biasTensor, name: "\(name)_bias")
        }
        return conv
    }

    // MARK: - Private Layer Helpers

    private static func constantTensor(
        _ g: MPSGraph,
        weights: DKRIFEWeights,
        key: String,
        shapeOverride: [Int]? = nil,
        computeType: MPSDataType
    ) throws -> MPSGraphTensor {
        guard let view = weights.tensorView(named: key) else {
            throw DKRIFEGraphError.weightsMissing(key)
        }
        let f32Data = try weights.float32Data(for: key)
        let shape = (shapeOverride ?? view.shape).map { NSNumber(value: $0) }
        if computeType == .float16 {
            let f16Data = float32DataToFloat16Data(f32Data)
            return g.constant(f16Data, shape: shape, dataType: .float16)
        }
        return g.constant(f32Data, shape: shape, dataType: .float32)
    }

    /// Portable IEEE-754 Float32 -> Float16 conversion (arm64 + x86_64 safe) executed once at graph compile time.
    private static func float32DataToFloat16Data(_ f32Data: Data) -> Data {
        let count = f32Data.count / 4
        var out = Data(count: count * 2)
        f32Data.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                let src = srcRaw.bindMemory(to: UInt32.self)
                let dst = dstRaw.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let bits = UInt32(littleEndian: src[i])
                    let sign = UInt16((bits >> 16) & 0x8000)
                    let exp = Int((bits >> 23) & 0xFF) - 127 + 15
                    let mant = bits & 0x007F_FFFF
                    let half: UInt16
                    if exp <= 0 {
                        if exp < -10 {
                            half = sign
                        } else {
                            let m = (mant | 0x0080_0000) >> UInt32(1 - exp)
                            half = sign | UInt16((m + 0x0000_1000) >> 13)
                        }
                    } else if exp >= 31 {
                        half = sign | 0x7C00
                    } else {
                        let rounded = mant + 0x0000_1000
                        if (rounded & 0x0080_0000) != 0 {
                            half = (exp + 1 >= 31) ? (sign | 0x7C00) : (sign | UInt16((exp + 1) << 10))
                        } else {
                            half = sign | UInt16(exp << 10) | UInt16(rounded >> 13)
                        }
                    }
                    dst[i] = half.littleEndian
                }
            }
        }
        return out
    }

    private static func castIfNeeded(
        _ g: MPSGraph,
        _ tensor: MPSGraphTensor,
        to dataType: MPSDataType,
        name: String
    ) -> MPSGraphTensor {
        if tensor.dataType == dataType { return tensor }
        return g.cast(tensor, to: dataType, name: name)
    }

    private static func conv2d(
        _ g: MPSGraph,
        _ input: MPSGraphTensor,
        weights: DKRIFEWeights,
        weightKey: String,
        biasKey: String,
        stride: Int,
        padding: Int,
        computeType: MPSDataType,
        name: String
    ) throws -> MPSGraphTensor {
        let w = try constantTensor(g, weights: weights, key: weightKey, computeType: computeType)
        guard let biasView = weights.tensorView(named: biasKey), let outC = biasView.shape.first else {
            throw DKRIFEGraphError.weightsMissing(biasKey)
        }
        let b = try constantTensor(g, weights: weights, key: biasKey, shapeOverride: [1, outC, 1, 1], computeType: computeType)
        let desc = MPSGraphConvolution2DOpDescriptor(
            strideInX: stride,
            strideInY: stride,
            dilationRateInX: 1,
            dilationRateInY: 1,
            groups: 1,
            paddingLeft: padding,
            paddingRight: padding,
            paddingTop: padding,
            paddingBottom: padding,
            paddingStyle: .explicit,
            dataLayout: .NCHW,
            weightsLayout: .OIHW
        )!
        let c = g.convolution2D(input, weights: w, descriptor: desc, name: name)
        return g.addition(c, b, name: "\(name)_bias")
    }

    private static func convTranspose2d(
        _ g: MPSGraph,
        _ input: MPSGraphTensor,
        weights: DKRIFEWeights,
        weightKey: String,
        biasKey: String,
        outputShape: [NSNumber],
        stride: Int,
        padding: Int,
        computeType: MPSDataType,
        name: String
    ) throws -> MPSGraphTensor {
        let w = try constantTensor(g, weights: weights, key: weightKey, computeType: computeType)
        guard let biasView = weights.tensorView(named: biasKey), let outC = biasView.shape.first else {
            throw DKRIFEGraphError.weightsMissing(biasKey)
        }
        let b = try constantTensor(g, weights: weights, key: biasKey, shapeOverride: [1, outC, 1, 1], computeType: computeType)
        return convTranspose2DLayer(
            g,
            input: input,
            weightTensor: w,
            biasTensor: b,
            outputShape: outputShape,
            stride: stride,
            padding: padding,
            name: name
        )
    }

    private static func resizeBilinear(
        _ g: MPSGraph,
        _ input: MPSGraphTensor,
        height: Int,
        width: Int,
        name: String
    ) -> MPSGraphTensor {
        g.resize(
            input,
            size: [NSNumber(value: height), NSNumber(value: width)],
            mode: .bilinear,
            centerResult: true,
            alignCorners: false,
            layout: .NCHW,
            name: name
        )
    }

    private static func sliceChannels(
        _ g: MPSGraph,
        _ input: MPSGraphTensor,
        start: Int,
        length: Int,
        height: Int,
        width: Int,
        name: String
    ) -> MPSGraphTensor {
        g.sliceTensor(
            input,
            starts: [0, NSNumber(value: start), 0, 0],
            ends: [1, NSNumber(value: start + length), NSNumber(value: height), NSNumber(value: width)],
            strides: [1, 1, 1, 1],
            name: name
        )
    }
}
