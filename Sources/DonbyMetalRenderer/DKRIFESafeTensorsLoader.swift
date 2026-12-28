import Foundation

/// Typed errors thrown while parsing or validating a RIFE safetensors weight file.
public enum DKRIFESafeTensorsError: Error, Equatable, Sendable {
    case fileReadFailed(String)
    case truncatedHeader
    case invalidHeaderLength(UInt64)
    case invalidJSONHeader
    case invalidTensorEntry(String)
    case offsetOutOfBounds(name: String)
    case unsupportedDType(name: String, dtype: String)
    case byteLengthMismatch(name: String, expected: Int, actual: Int)
    case missingTensor(String)
    case unexpectedShape(name: String, expected: [Int], actual: [Int])
    case invalidChannelWidth(blockIndex: Int, channels: Int)
}

/// Metadata slice for a single validated tensor inside a safetensors binary blob.
public struct DKRIFETensorView: Sendable, Equatable {
    public let name: String
    public let shape: [Int]
    public let byteOffset: Int
    public let byteLength: Int
    public let isFloat16: Bool

    public init(name: String, shape: [Int], byteOffset: Int, byteLength: Int, isFloat16: Bool) {
        self.name = name
        self.shape = shape
        self.byteOffset = byteOffset
        self.byteLength = byteLength
        self.isFloat16 = isFloat16
    }
}

/// Validated RIFE v4.25-lite / v4.26 safetensors weight bundle backed by mapped file data.
public struct DKRIFEWeights: Sendable {
    public let blockChannels: [Int]
    public let tensors: [String: DKRIFETensorView]
    private let storage: Data

    public var tensorCount: Int { tensors.count }

    internal init(storage: Data, tensors: [String: DKRIFETensorView], blockChannels: [Int]) {
        self.storage = storage
        self.tensors = tensors
        self.blockChannels = blockChannels
    }

    public func tensorView(named name: String) -> DKRIFETensorView? {
        tensors[name]
    }

    /// Returns tightly packed little-endian Float32 tensor bytes for `name`.
    /// If the safetensors file stored F16, decodes IEEE-754 half-precision floats to Float32
    /// using portable bit manipulation (compatible with both arm64 and x86_64).
    public func float32Data(for name: String) throws -> Data {
        guard let view = tensors[name] else {
            throw DKRIFESafeTensorsError.missingTensor(name)
        }
        let end = view.byteOffset + view.byteLength
        guard view.byteOffset >= 0, end <= storage.count else {
            throw DKRIFESafeTensorsError.offsetOutOfBounds(name: name)
        }
        if !view.isFloat16 {
            return Data(storage[view.byteOffset..<end])
        }

        let elemCount = view.byteLength / 2
        var out = Data(count: elemCount * 4)
        storage.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                let srcPtr = srcRaw.baseAddress!.advanced(by: view.byteOffset).assumingMemoryBound(to: UInt16.self)
                let dstPtr = dstRaw.baseAddress!.assumingMemoryBound(to: Float.self)
                for i in 0..<elemCount {
                    dstPtr[i] = Self.float16BitsToFloat32(UInt16(littleEndian: srcPtr[i]))
                }
            }
        }
        return out
    }

    private static func float16BitsToFloat32(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = UInt32((bits >> 10) & 0x1F)
        let frac = UInt32(bits & 0x03FF)
        let f32Bits: UInt32
        if exp == 0 {
            if frac == 0 {
                f32Bits = sign
            } else {
                var e: UInt32 = 127 - 14
                var f = frac
                while (f & 0x0400) == 0 {
                    f <<= 1
                    e -= 1
                }
                f &= 0x03FF
                f32Bits = sign | (e << 23) | (f << 13)
            }
        } else if exp == 31 {
            f32Bits = sign | 0x7F80_0000 | (frac << 13)
        } else {
            f32Bits = sign | ((exp + (127 - 15)) << 23) | (frac << 13)
        }
        return Float(bitPattern: f32Bits)
    }
}

/// Bounds-checked parser and schema validator for RIFE v4.25-lite / v4.26 `.safetensors` files.
public enum DKRIFESafeTensorsLoader {
    /// Maximum accepted JSON header length (64 MiB) to reject malformed headers early.
    private static let maxHeaderBytes: UInt64 = 64 * 1024 * 1024

    public static func load(from url: URL) throws -> DKRIFEWeights {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw DKRIFESafeTensorsError.fileReadFailed(error.localizedDescription)
        }
        return try load(from: data)
    }

    public static func load(from data: Data) throws -> DKRIFEWeights {
        guard data.count >= 8 else {
            throw DKRIFESafeTensorsError.truncatedHeader
        }
        let headerLen: UInt64 = data.withUnsafeBytes { raw in
            var v: UInt64 = 0
            withUnsafeMutableBytes(of: &v) { dst in
                dst.copyBytes(from: UnsafeRawBufferPointer(start: raw.baseAddress, count: 8))
            }
            return UInt64(littleEndian: v)
        }
        guard headerLen > 0, headerLen <= maxHeaderBytes else {
            throw DKRIFESafeTensorsError.invalidHeaderLength(headerLen)
        }
        let dataBaseU64 = headerLen &+ 8
        guard dataBaseU64 >= headerLen, dataBaseU64 <= UInt64(data.count) else {
            throw DKRIFESafeTensorsError.truncatedHeader
        }
        let dataBase = Int(dataBaseU64)
        let headerSlice = data[8..<dataBase]

        let jsonObj: Any
        do {
            jsonObj = try JSONSerialization.jsonObject(with: headerSlice, options: [])
        } catch {
            throw DKRIFESafeTensorsError.invalidJSONHeader
        }
        guard let root = jsonObj as? [String: Any] else {
            throw DKRIFESafeTensorsError.invalidJSONHeader
        }

        var parsed: [String: DKRIFETensorView] = [:]
        parsed.reserveCapacity(root.count)

        for (key, value) in root {
            if key == "__metadata__" { continue }
            guard let entry = value as? [String: Any],
                  let dtype = entry["dtype"] as? String,
                  let rawShape = entry["shape"] as? [Any],
                  let rawOffsets = entry["data_offsets"] as? [Any],
                  rawOffsets.count == 2 else {
                throw DKRIFESafeTensorsError.invalidTensorEntry(key)
            }

            let isFloat16: Bool
            let bytesPerElem: Int
            switch dtype {
            case "F32":
                isFloat16 = false
                bytesPerElem = 4
            case "F16":
                isFloat16 = true
                bytesPerElem = 2
            default:
                throw DKRIFESafeTensorsError.unsupportedDType(name: key, dtype: dtype)
            }

            var shape: [Int] = []
            shape.reserveCapacity(rawShape.count)
            var elemCount = 1
            for dimObj in rawShape {
                guard let dimNum = dimObj as? NSNumber else {
                    throw DKRIFESafeTensorsError.invalidTensorEntry(key)
                }
                let dim = dimNum.intValue
                guard dim > 0 else {
                    throw DKRIFESafeTensorsError.invalidTensorEntry(key)
                }
                let (nextCount, overflow) = elemCount.multipliedReportingOverflow(by: dim)
                guard !overflow else {
                    throw DKRIFESafeTensorsError.invalidTensorEntry(key)
                }
                elemCount = nextCount
                shape.append(dim)
            }

            guard let startNum = rawOffsets[0] as? NSNumber,
                  let endNum = rawOffsets[1] as? NSNumber else {
                throw DKRIFESafeTensorsError.invalidTensorEntry(key)
            }
            let relStart = startNum.int64Value
            let relEnd = endNum.int64Value
            guard relStart >= 0, relEnd >= relStart else {
                throw DKRIFESafeTensorsError.offsetOutOfBounds(name: key)
            }
            let (absStart, startOverflow) = Int64(dataBase).addingReportingOverflow(relStart)
            let (absEnd, endOverflow) = Int64(dataBase).addingReportingOverflow(relEnd)
            guard !startOverflow, !endOverflow, absEnd <= Int64(data.count) else {
                throw DKRIFESafeTensorsError.offsetOutOfBounds(name: key)
            }

            let (expectedBytes, byteOverflow) = elemCount.multipliedReportingOverflow(by: bytesPerElem)
            guard !byteOverflow else {
                throw DKRIFESafeTensorsError.invalidTensorEntry(key)
            }
            let actualBytes = Int(relEnd - relStart)
            guard actualBytes == expectedBytes else {
                throw DKRIFESafeTensorsError.byteLengthMismatch(name: key, expected: expectedBytes, actual: actualBytes)
            }

            parsed[key] = DKRIFETensorView(
                name: key,
                shape: shape,
                byteOffset: Int(absStart),
                byteLength: actualBytes,
                isFloat16: isFloat16
            )
        }

        let blockChannels = try validateRIFESchema(parsed)
        return DKRIFEWeights(storage: data, tensors: parsed, blockChannels: blockChannels)
    }

    private static func validateRIFESchema(_ tensors: [String: DKRIFETensorView]) throws -> [Int] {
        func require(_ name: String, shape expected: [Int]) throws {
            guard let view = tensors[name] else {
                throw DKRIFESafeTensorsError.missingTensor(name)
            }
            guard view.shape == expected else {
                throw DKRIFESafeTensorsError.unexpectedShape(name: name, expected: expected, actual: view.shape)
            }
        }

        // Head encoder (8 tensors)
        try require("encode.cnn0.weight", shape: [16, 3, 3, 3])
        try require("encode.cnn0.bias", shape: [16])
        try require("encode.cnn1.weight", shape: [16, 16, 3, 3])
        try require("encode.cnn1.bias", shape: [16])
        try require("encode.cnn2.weight", shape: [16, 16, 3, 3])
        try require("encode.cnn2.bias", shape: [16])
        try require("encode.cnn3.weight", shape: [16, 4, 4, 4])
        try require("encode.cnn3.bias", shape: [4])

        // 5 IFBlocks (30 tensors each = 150 tensors; total = 158)
        var channels: [Int] = []
        channels.reserveCapacity(5)

        for i in 0..<5 {
            let biasKey = "blocks.\(i).conv0.1.0.bias"
            guard let biasView = tensors[biasKey] else {
                throw DKRIFESafeTensorsError.missingTensor(biasKey)
            }
            guard biasView.shape.count == 1 else {
                throw DKRIFESafeTensorsError.unexpectedShape(name: biasKey, expected: [biasView.shape.first ?? 0], actual: biasView.shape)
            }
            let c = biasView.shape[0]
            guard c > 0, c % 2 == 0 else {
                throw DKRIFESafeTensorsError.invalidChannelWidth(blockIndex: i, channels: c)
            }
            channels.append(c)

            let inCh = (i == 0) ? 15 : 28
            try require("blocks.\(i).conv0.0.0.weight", shape: [c / 2, inCh, 3, 3])
            try require("blocks.\(i).conv0.0.0.bias", shape: [c / 2])
            try require("blocks.\(i).conv0.1.0.weight", shape: [c, c / 2, 3, 3])
            try require("blocks.\(i).conv0.1.0.bias", shape: [c])

            for j in 0..<8 {
                try require("blocks.\(i).convblock.\(j).conv.weight", shape: [c, c, 3, 3])
                try require("blocks.\(i).convblock.\(j).conv.bias", shape: [c])
                try require("blocks.\(i).convblock.\(j).beta", shape: [1, c, 1, 1])
            }

            try require("blocks.\(i).lastconv.0.weight", shape: [c, 52, 4, 4])
            try require("blocks.\(i).lastconv.0.bias", shape: [52])
        }

        return channels
    }
}
