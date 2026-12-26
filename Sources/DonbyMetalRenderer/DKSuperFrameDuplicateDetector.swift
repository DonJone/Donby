import CoreVideo
import Foundation
import DonbyKernelC

/// Content-level duplicate frame detector for Super Frame (MCFI) cross-frame interpolation.
///
/// Extracts compact 96x54 (16x9 macro-blocks x 6x6 cells) 2x2 box-averaged perceptual
/// YCbCr fingerprints directly from decoded 8-bit NV12, 10-bit P010 (`x420`/`xf20`/`p010`),
/// or 32-bit BGRA `CVPixelBuffer`s, caching up to 8 recent frames so every decoded frame
/// is sampled at most once (~25-40 us).
///
/// Conservative 4-gate classification catches H.264/HEVC/AV1 anime duplicate frames
/// (on-2s/on-3s/on-4s with B-frame quantization noise) while rejecting slow 1px camera
/// pans, heavy film grain, and localized lip-flap / eye-blink motion on static backgrounds.
public final class DKSuperFrameDuplicateDetector {

    public static let blocksX = 16
    public static let blocksY = 9
    public static let cellsPerBlockX = 6
    public static let cellsPerBlockY = 6
    public static let gridW = blocksX * cellsPerBlockX // 96
    public static let gridH = blocksY * cellsPerBlockY // 54
    public static let cellCount = gridW * gridH        // 5184

    /// Tuning thresholds for content-level duplicate detection.
    public struct Thresholds: Sendable, Equatable {
        /// Maximum active-area mean perceptual difference (normalized `[0, 1]`).
        public var maxGlobalMAD: Float
        /// Maximum single 16x9 macro-block perceptual MAD (guards lip-flap / eye-blink).
        public var maxBlockMAD: Float
        /// Maximum fraction of active cells exceeding `cellDiffThreshold` (guards 1px pan).
        public var maxChangedCellRatio: Float
        /// Maximum fraction of cells inside any single macro-block exceeding `cellDiffThreshold`.
        public var maxBlockChangedRatio: Float
        /// Per-cell perceptual difference considered a real pixel change (~8/255).
        public var cellDiffThreshold: Float

        public static let `default` = Thresholds(
            maxGlobalMAD: 0.0045,
            maxBlockMAD: 0.012,
            maxChangedCellRatio: 0.008,
            maxBlockChangedRatio: 0.09,
            cellDiffThreshold: 0.032
        )

        public init(
            maxGlobalMAD: Float,
            maxBlockMAD: Float,
            maxChangedCellRatio: Float,
            maxBlockChangedRatio: Float,
            cellDiffThreshold: Float
        ) {
            self.maxGlobalMAD = maxGlobalMAD
            self.maxBlockMAD = maxBlockMAD
            self.maxChangedCellRatio = maxChangedCellRatio
            self.maxBlockChangedRatio = maxBlockChangedRatio
            self.cellDiffThreshold = cellDiffThreshold
        }
    }

    /// Detailed comparison output between two frame fingerprints.
    public struct DiffResult: Sendable, Equatable {
        public let globalMAD: Float
        public let maxBlockMAD: Float
        public let changedCellRatio: Float
        public let maxBlockChangedRatio: Float
        public let activeBlockCount: Int
        public let isDuplicate: Bool
    }

    /// Compact 10-bit-equivalent (`0...1020`) perceptual YCbCr fingerprint on a 96x54 grid.
    public struct FrameFingerprint: Sendable {
        public let width: Int
        public let height: Int
        /// Interleaved `(Y, Cb, Cr)` tuples, length `cellCount * 3`, values in `0...1020`.
        internal let ycbcr: [UInt16]
    }

    /// Result of probing future decoded frames for the next unique content target.
    public struct LookaheadResolution {
        public let plan: DKSuperFrameCadence.LookaheadPlan
        public let targetPixelBuffer: CVPixelBuffer?
        public let targetPts: Double?
        public let targetColorUniforms: DKGpuColorUniforms?
    }

    /// Default maximum number of consecutive duplicate frames to skip in a single span
    /// (4 duplicates = 5x span: covers 24fps on-2s/on-3s/on-4s and 60fps->12fps anime).
    public static let defaultMaxDuplicateSkip = 4
    /// Default maximum wall-media duration bridged by a single cross-frame span (185 ms).
    public static let defaultMaxSpanDuration: Double = 0.185

    public let thresholds: Thresholds

    private struct CacheEntry {
        var pts: Double
        var bufferIdentity: UInt
        var fingerprint: FrameFingerprint
    }

    private var cache: [CacheEntry] = []
    private static let cacheCapacity = 8

    public init(thresholds: Thresholds = .default) {
        self.thresholds = thresholds
        self.cache.reserveCapacity(Self.cacheCapacity)
    }

    /// Clears all cached frame fingerprints (call on seek, source switch, or Super Frame off).
    public func reset() {
        cache.removeAll(keepingCapacity: true)
    }

    /// Returns a cached or freshly extracted fingerprint for `pixelBuffer`.
    public func fingerprint(for pixelBuffer: CVPixelBuffer, pts: Double) -> FrameFingerprint? {
        let identity = UInt(bitPattern: Unmanaged.passUnretained(pixelBuffer).toOpaque())
        for entry in cache where entry.bufferIdentity == identity && abs(entry.pts - pts) < 1e-6 {
            return entry.fingerprint
        }
        guard let extracted = Self.extractFingerprint(from: pixelBuffer) else {
            return nil
        }
        if cache.count >= Self.cacheCapacity {
            cache.removeFirst()
        }
        cache.append(CacheEntry(pts: pts, bufferIdentity: identity, fingerprint: extracted))
        return extracted
    }

    /// Compares two `CVPixelBuffer`s (using cached fingerprints when available).
    public func compare(
        _ a: CVPixelBuffer,
        ptsA: Double,
        _ b: CVPixelBuffer,
        ptsB: Double
    ) -> DiffResult? {
        guard let fpA = fingerprint(for: a, pts: ptsA),
              let fpB = fingerprint(for: b, pts: ptsB) else {
            return nil
        }
        return Self.compare(fpA, fpB, thresholds: thresholds)
    }

    /// Probes decoded future frames via `peekFuture(index)` starting from `currentPixelBuffer`
    /// at `currentPts`, skipping up to `maxDuplicateSkip` consecutive content-level duplicates
    /// within `maxSpanDuration` to locate the next unique target frame.
    public func resolveLookahead(
        currentPixelBuffer: CVPixelBuffer,
        currentPts: Double,
        maxDuplicateSkip: Int = DKSuperFrameDuplicateDetector.defaultMaxDuplicateSkip,
        maxSpanDuration: Double = DKSuperFrameDuplicateDetector.defaultMaxSpanDuration,
        peekFuture: (Int) -> (pixelBuffer: CVPixelBuffer, pts: Double, colorUniforms: DKGpuColorUniforms)?
    ) -> LookaheadResolution {
        guard let currFP = fingerprint(for: currentPixelBuffer, pts: currentPts) else {
            return LookaheadResolution(
                plan: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: nil, skippedDuplicateCount: 0, isStaticHold: false),
                targetPixelBuffer: nil,
                targetPts: nil,
                targetColorUniforms: nil
            )
        }

        let minStep = 1.0 / 240.0
        var skipped = 0
        var lastCheckedSpan: Double = 0
        let maxIndex = max(0, maxDuplicateSkip)

        for idx in 0...maxIndex {
            guard let future = peekFuture(idx) else {
                // Queue ended before we hit the duplicate cap: only declare static hold if we
                // already saw >= 3 duplicates or approached the span cap; otherwise wait for
                // the decoder without falsely freezing or prematurely warping.
                let hold = (skipped >= 3 && lastCheckedSpan >= 0.12)
                return LookaheadResolution(
                    plan: DKSuperFrameCadence.LookaheadPlan(
                        nextUniquePts: nil,
                        skippedDuplicateCount: skipped,
                        isStaticHold: hold
                    ),
                    targetPixelBuffer: nil,
                    targetPts: nil,
                    targetColorUniforms: nil
                )
            }

            let span = future.pts - currentPts
            if span <= minStep {
                // Non-monotonic or same-PTS frame in queue: stop probing safely.
                return LookaheadResolution(
                    plan: DKSuperFrameCadence.LookaheadPlan(nextUniquePts: nil, skippedDuplicateCount: 0, isStaticHold: false),
                    targetPixelBuffer: nil,
                    targetPts: nil,
                    targetColorUniforms: nil
                )
            }
            if span > maxSpanDuration {
                // Exceeded bridgeable duration: if every frame up to here was a duplicate,
                // this is a true static hold rather than an animated on-2s/on-3s/on-4s cadence.
                return LookaheadResolution(
                    plan: DKSuperFrameCadence.LookaheadPlan(
                        nextUniquePts: nil,
                        skippedDuplicateCount: skipped,
                        isStaticHold: skipped > 0
                    ),
                    targetPixelBuffer: nil,
                    targetPts: nil,
                    targetColorUniforms: nil
                )
            }
            lastCheckedSpan = span

            guard let futFP = fingerprint(for: future.pixelBuffer, pts: future.pts) else {
                // Unreadable buffer: fail safe and treat as unique so we never skip real motion.
                return LookaheadResolution(
                    plan: DKSuperFrameCadence.LookaheadPlan(
                        nextUniquePts: future.pts,
                        skippedDuplicateCount: skipped,
                        isStaticHold: false
                    ),
                    targetPixelBuffer: future.pixelBuffer,
                    targetPts: future.pts,
                    targetColorUniforms: future.colorUniforms
                )
            }

            let diff = Self.compare(currFP, futFP, thresholds: thresholds)
            if diff.isDuplicate {
                skipped += 1
                continue
            }

            return LookaheadResolution(
                plan: DKSuperFrameCadence.LookaheadPlan(
                    nextUniquePts: future.pts,
                    skippedDuplicateCount: skipped,
                    isStaticHold: false
                ),
                targetPixelBuffer: future.pixelBuffer,
                targetPts: future.pts,
                targetColorUniforms: future.colorUniforms
            )
        }

        // Every peeked frame up through `maxDuplicateSkip` was a duplicate -> sustained static hold.
        return LookaheadResolution(
            plan: DKSuperFrameCadence.LookaheadPlan(
                nextUniquePts: nil,
                skippedDuplicateCount: skipped,
                isStaticHold: true
            ),
            targetPixelBuffer: nil,
            targetPts: nil,
            targetColorUniforms: nil
        )
    }

    // MARK: - Pure Comparison

    public static func compare(
        _ a: FrameFingerprint,
        _ b: FrameFingerprint,
        thresholds: Thresholds = .default
    ) -> DiffResult {
        guard a.width == b.width, a.height == b.height,
              a.ycbcr.count == cellCount * 3,
              b.ycbcr.count == cellCount * 3 else {
            return DiffResult(
                globalMAD: 1.0,
                maxBlockMAD: 1.0,
                changedCellRatio: 1.0,
                maxBlockChangedRatio: 1.0,
                activeBlockCount: 0,
                isDuplicate: false
            )
        }

        let invScale: Float = 1.0 / 1020.0
        let cellThresh = thresholds.cellDiffThreshold
        let cellsPerBlock = cellsPerBlockX * cellsPerBlockY // 36
        let invCellsPerBlock = 1.0 / Float(cellsPerBlock)

        var activeBlockSumMAD: Float = 0
        var activeBlocks = 0
        var activeChangedCells = 0
        var maxBlockMAD: Float = 0
        var maxBlockChangedRatio: Float = 0

        // Fallback totals when the entire frame is near-black (fade-to-black scenes).
        var allBlockSumMAD: Float = 0
        var allChangedCells = 0
        var allMaxBlockMAD: Float = 0
        var allMaxBlockChangedRatio: Float = 0

        a.ycbcr.withUnsafeBufferPointer { bufA in
            b.ycbcr.withUnsafeBufferPointer { bufB in
                for by in 0..<blocksY {
                    let rowStart = by * cellsPerBlockY
                    for bx in 0..<blocksX {
                        let colStart = bx * cellsPerBlockX
                        var blockDiffSum: Float = 0
                        var blockChanged = 0
                        var blockMaxLumaSum: Float = 0

                        for cy in 0..<cellsPerBlockY {
                            let rowOff = (rowStart + cy) * gridW + colStart
                            for cx in 0..<cellsPerBlockX {
                                let base = (rowOff + cx) * 3
                                let yA = Float(bufA[base])
                                let cbA = Float(bufA[base + 1])
                                let crA = Float(bufA[base + 2])
                                let yB = Float(bufB[base])
                                let cbB = Float(bufB[base + 1])
                                let crB = Float(bufB[base + 2])

                                blockMaxLumaSum += max(yA, yB) * invScale
                                let d = (abs(yA - yB) + 0.5 * abs(cbA - cbB) + 0.5 * abs(crA - crB)) * invScale
                                blockDiffSum += d
                                if d > cellThresh {
                                    blockChanged += 1
                                }
                            }
                        }

                        let blockMAD = blockDiffSum * invCellsPerBlock
                        let blockChangedRatio = Float(blockChanged) * invCellsPerBlock
                        let blockMeanMaxLuma = blockMaxLumaSum * invCellsPerBlock

                        allBlockSumMAD += blockMAD
                        allChangedCells += blockChanged
                        if blockMAD > allMaxBlockMAD { allMaxBlockMAD = blockMAD }
                        if blockChangedRatio > allMaxBlockChangedRatio { allMaxBlockChangedRatio = blockChangedRatio }

                        // Exclude 2.39:1 letterbox black bars (video-range black Y <= 0.08)
                        // unless actual content/flash appeared in the block (`blockMAD >= 0.004`).
                        let isBlackBar = (blockMeanMaxLuma <= 0.085 && blockMAD < 0.004 && blockChanged == 0)
                        if !isBlackBar {
                            activeBlocks += 1
                            activeBlockSumMAD += blockMAD
                            activeChangedCells += blockChanged
                            if blockMAD > maxBlockMAD { maxBlockMAD = blockMAD }
                            if blockChangedRatio > maxBlockChangedRatio { maxBlockChangedRatio = blockChangedRatio }
                        }
                    }
                }
            }
        }

        let finalGlobalMAD: Float
        let finalMaxBlockMAD: Float
        let finalChangedRatio: Float
        let finalMaxBlockChangedRatio: Float
        if activeBlocks > 0 {
            finalGlobalMAD = activeBlockSumMAD / Float(activeBlocks)
            finalMaxBlockMAD = maxBlockMAD
            finalChangedRatio = Float(activeChangedCells) / Float(activeBlocks * cellsPerBlock)
            finalMaxBlockChangedRatio = maxBlockChangedRatio
        } else {
            // Completely dark / black fade frame.
            finalGlobalMAD = allBlockSumMAD / Float(blocksX * blocksY)
            finalMaxBlockMAD = allMaxBlockMAD
            finalChangedRatio = Float(allChangedCells) / Float(cellCount)
            finalMaxBlockChangedRatio = allMaxBlockChangedRatio
        }

        let isDup = (finalGlobalMAD < thresholds.maxGlobalMAD)
            && (finalMaxBlockMAD < thresholds.maxBlockMAD)
            && (finalChangedRatio < thresholds.maxChangedCellRatio)
            && (finalMaxBlockChangedRatio < thresholds.maxBlockChangedRatio)

        return DiffResult(
            globalMAD: finalGlobalMAD,
            maxBlockMAD: finalMaxBlockMAD,
            changedCellRatio: finalChangedRatio,
            maxBlockChangedRatio: finalMaxBlockChangedRatio,
            activeBlockCount: activeBlocks,
            isDuplicate: isDup
        )
    }

    // MARK: - CVPixelBuffer Extraction

    /// Extracts a 96x54 2x2-averaged perceptual YCbCr fingerprint from an 8-bit NV12,
    /// 10-bit P010, or 32-bit BGRA `CVPixelBuffer`.
    public static func extractFingerprint(from pixelBuffer: CVPixelBuffer) -> FrameFingerprint? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width >= 16, height >= 16 else { return nil }

        let lockResult = CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        guard lockResult == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let pf = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let planeCount = CVPixelBufferGetPlaneCount(pixelBuffer)

        if planeCount == 2 {
            let is10Bit = DKMetalLayerView.isTenBitBiPlanar(pf)
            return extractBiPlanar(pixelBuffer: pixelBuffer, width: width, height: height, is10Bit: is10Bit)
        } else if pf == kCVPixelFormatType_32BGRA || pf == 0x42475241 {
            return extractBGRA(pixelBuffer: pixelBuffer, width: width, height: height)
        }
        return nil
    }

    private static func extractBiPlanar(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int,
        is10Bit: Bool
    ) -> FrameFingerprint? {
        guard let yBaseRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
              let uvBaseRaw = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
            return nil
        }
        let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let yW = min(width, CVPixelBufferGetWidthOfPlane(pixelBuffer, 0))
        let yH = min(height, CVPixelBufferGetHeightOfPlane(pixelBuffer, 0))
        let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
        guard yW >= 2, yH >= 2, uvW >= 1, uvH >= 1 else { return nil }

        var samples = [UInt16](repeating: 0, count: cellCount * 3)
        let maxX = yW - 2
        let maxY = yH - 2

        // Precompute interior [4%, 96%] sampling coordinates.
        var xs = [Int](repeating: 0, count: gridW)
        for gx in 0..<gridW {
            let u = 0.04 + 0.92 * (Double(gx) + 0.5) / Double(gridW)
            xs[gx] = min(maxX, max(0, Int(u * Double(yW))))
        }

        if is10Bit {
            let yStride = yBpr / 2
            let uvStride = uvBpr / 2
            let yPtr = yBaseRaw.assumingMemoryBound(to: UInt16.self)
            let uvPtr = uvBaseRaw.assumingMemoryBound(to: UInt16.self)

            samples.withUnsafeMutableBufferPointer { out in
                for gy in 0..<gridH {
                    let v = 0.04 + 0.92 * (Double(gy) + 0.5) / Double(gridH)
                    let py = min(maxY, max(0, Int(v * Double(yH))))
                    let row0 = py * yStride
                    let row1 = (py + 1) * yStride
                    let cy = min(uvH - 1, py >> 1)
                    let uvRow = cy * uvStride
                    let outRow = gy * gridW

                    for gx in 0..<gridW {
                        let px = xs[gx]
                        let ySum = UInt32(yPtr[row0 + px])
                            + UInt32(yPtr[row0 + px + 1])
                            + UInt32(yPtr[row1 + px])
                            + UInt32(yPtr[row1 + px + 1])
                        let yVal = UInt16(min(1020, ySum >> 8))

                        let cx = min(uvW - 1, px >> 1)
                        let uvIdx = uvRow + cx * 2
                        let cbVal = UInt16(min(1020, UInt32(uvPtr[uvIdx]) >> 6))
                        let crVal = UInt16(min(1020, UInt32(uvPtr[uvIdx + 1]) >> 6))

                        let base = (outRow + gx) * 3
                        out[base] = yVal
                        out[base + 1] = cbVal
                        out[base + 2] = crVal
                    }
                }
            }
        } else {
            let yPtr = yBaseRaw.assumingMemoryBound(to: UInt8.self)
            let uvPtr = uvBaseRaw.assumingMemoryBound(to: UInt8.self)

            samples.withUnsafeMutableBufferPointer { out in
                for gy in 0..<gridH {
                    let v = 0.04 + 0.92 * (Double(gy) + 0.5) / Double(gridH)
                    let py = min(maxY, max(0, Int(v * Double(yH))))
                    let row0 = py * yBpr
                    let row1 = (py + 1) * yBpr
                    let cy = min(uvH - 1, py >> 1)
                    let uvRow = cy * uvBpr
                    let outRow = gy * gridW

                    for gx in 0..<gridW {
                        let px = xs[gx]
                        let ySum = UInt16(yPtr[row0 + px])
                            + UInt16(yPtr[row0 + px + 1])
                            + UInt16(yPtr[row1 + px])
                            + UInt16(yPtr[row1 + px + 1])

                        let cx = min(uvW - 1, px >> 1)
                        let uvIdx = uvRow + cx * 2
                        let cbVal = UInt16(uvPtr[uvIdx]) << 2
                        let crVal = UInt16(uvPtr[uvIdx + 1]) << 2

                        let base = (outRow + gx) * 3
                        out[base] = ySum
                        out[base + 1] = cbVal
                        out[base + 2] = crVal
                    }
                }
            }
        }

        return FrameFingerprint(width: width, height: height, ycbcr: samples)
    }

    private static func extractBGRA(
        pixelBuffer: CVPixelBuffer,
        width: Int,
        height: Int
    ) -> FrameFingerprint? {
        guard let baseRaw = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = baseRaw.assumingMemoryBound(to: UInt8.self)

        var samples = [UInt16](repeating: 0, count: cellCount * 3)
        let maxX = width - 2
        let maxY = height - 2

        var xs = [Int](repeating: 0, count: gridW)
        for gx in 0..<gridW {
            let u = 0.04 + 0.92 * (Double(gx) + 0.5) / Double(gridW)
            xs[gx] = min(maxX, max(0, Int(u * Double(width))))
        }

        samples.withUnsafeMutableBufferPointer { out in
            for gy in 0..<gridH {
                let v = 0.04 + 0.92 * (Double(gy) + 0.5) / Double(gridH)
                let py = min(maxY, max(0, Int(v * Double(height))))
                let row0 = py * bpr
                let row1 = (py + 1) * bpr
                let outRow = gy * gridW

                for gx in 0..<gridW {
                    let px = xs[gx]
                    let o00 = row0 + px * 4
                    let o01 = o00 + 4
                    let o10 = row1 + px * 4
                    let o11 = o10 + 4

                    let bSum = Int(ptr[o00]) + Int(ptr[o01]) + Int(ptr[o10]) + Int(ptr[o11])
                    let gSum = Int(ptr[o00 + 1]) + Int(ptr[o01 + 1]) + Int(ptr[o10 + 1]) + Int(ptr[o11 + 1])
                    let rSum = Int(ptr[o00 + 2]) + Int(ptr[o01 + 2]) + Int(ptr[o10 + 2]) + Int(ptr[o11 + 2])

                    // BT.709 perceptual luma + centered chroma in [0, 1020].
                    let yVal = (54 * rSum + 183 * gSum + 19 * bSum) >> 8
                    let cbVal = max(0, min(1020, ((bSum - yVal) >> 1) + 512))
                    let crVal = max(0, min(1020, ((rSum - yVal) >> 1) + 512))

                    let base = (outRow + gx) * 3
                    out[base] = UInt16(max(0, min(1020, yVal)))
                    out[base + 1] = UInt16(cbVal)
                    out[base + 2] = UInt16(crVal)
                }
            }
        }

        return FrameFingerprint(width: width, height: height, ycbcr: samples)
    }
}
