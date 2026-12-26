import Foundation
import Metal
import MetalFX

/// Shared execution outcome returned by `DKMetalFXUpscaler` and `DKAnime4KEngine`.
internal enum DKSuperResolutionEncodeOutcome {
    case upscaled(texture: MTLTexture, outputWidth: Int, outputHeight: Int)
    case bypassed(DKSuperResolutionBypassReason)
}

/// Real-time Apple MetalFX Spatial Upscaler (`MTLFXSpatialScaler`) operating on linear
/// Display P3 `.rgba16Float` frames with native `.hdr` reversible tone mapping so EDR > 1.0
/// specular highlights pass through without clipping or double-gamma corruption.
///
/// Not thread-safe by itself -- callers serialize GPU encoding via `DKMetalLayerView.renderLock`.
internal final class DKMetalFXUpscaler {
    let deviceRegistryID: UInt64

    private let device: MTLDevice
    private let timingLock = NSLock()
    private var _lastGpuMs: Double = 0

    private struct CacheKey: Equatable {
        let inputWidth: Int
        let inputHeight: Int
        let outputWidth: Int
        let outputHeight: Int
    }

    private var cachedKey: CacheKey?
    private var scaler: MTLFXSpatialScaler?
    private var outputTexture: MTLTexture?
    private(set) var allocatedTextureBytes: Int = 0

    /// Maximum long-edge output dimension capped for VRAM safety.
    static let maxOutputLongEdge = 4096

    var lastGpuMs: Double {
        timingLock.lock()
        defer { timingLock.unlock() }
        return _lastGpuMs
    }

    init(device: MTLDevice) {
        self.device = device
        self.deviceRegistryID = device.registryID
    }

    /// Computes the aspect-preserving MetalFX target output dimensions from `(sourceWidth, sourceHeight)`
    /// and the fitted video drawable rectangle `(targetVideoWidth, targetVideoHeight)`.
    /// Returns `nil` when no upscaling is required (`sourceAlreadyAtTarget`).
    static func computeTargetSize(
        sourceWidth: Int,
        sourceHeight: Int,
        targetVideoWidth: Int,
        targetVideoHeight: Int
    ) -> (width: Int, height: Int)? {
        guard sourceWidth >= 16, sourceHeight >= 16,
              targetVideoWidth > 0, targetVideoHeight > 0 else {
            return nil
        }
        // Auto-bypass when target video rectangle does not exceed source dimensions.
        if targetVideoWidth <= sourceWidth && targetVideoHeight <= sourceHeight {
            return nil
        }
        let maxEdge = Double(maxOutputLongEdge)
        let srcLong = Double(max(sourceWidth, sourceHeight))
        if srcLong >= maxEdge {
            return nil
        }

        let scaleX = Double(targetVideoWidth) / Double(sourceWidth)
        let scaleY = Double(targetVideoHeight) / Double(sourceHeight)
        let requestedScale = max(scaleX, scaleY)
        let maxScaleByVRAM = maxEdge / srcLong
        let clampedScale = min(requestedScale, min(4.0, maxScaleByVRAM))

        let outW = min(maxOutputLongEdge, max(sourceWidth + 1, Int((Double(sourceWidth) * clampedScale).rounded())))
        let outH = min(maxOutputLongEdge, max(sourceHeight + 1, Int((Double(sourceHeight) * clampedScale).rounded())))
        return (outW, outH)
    }

    /// Encodes MetalFX HDR spatial upscaling from `inputTexture` into the cached private `.rgba16Float`
    /// output texture on `commandBuffer`.
    func encode(
        commandBuffer: MTLCommandBuffer,
        inputTexture: MTLTexture,
        targetVideoWidth: Int,
        targetVideoHeight: Int,
        onGpuTimeMs: ((Double) -> Void)? = nil
    ) -> DKSuperResolutionEncodeOutcome {
        guard DKSuperResolutionCapability.isMetalFXSupported(device: device) else {
            return .bypassed(.deviceUnsupported)
        }
        let srcW = inputTexture.width
        let srcH = inputTexture.height
        guard let target = Self.computeTargetSize(
            sourceWidth: srcW,
            sourceHeight: srcH,
            targetVideoWidth: targetVideoWidth,
            targetVideoHeight: targetVideoHeight
        ) else {
            return .bypassed(.sourceAlreadyAtTarget)
        }
        guard inputTexture.pixelFormat == .rgba16Float else {
            return .bypassed(.pixelFormatNotEDR)
        }
        guard let (activeScaler, outTex) = ensureScaler(
            inputWidth: srcW,
            inputHeight: srcH,
            outputWidth: target.width,
            outputHeight: target.height
        ) else {
            return .bypassed(.allocationFailed)
        }
        guard inputTexture.usage.contains(activeScaler.colorTextureUsage) else {
            return .bypassed(.allocationFailed)
        }

        activeScaler.colorTexture = inputTexture
        activeScaler.inputContentWidth = srcW
        activeScaler.inputContentHeight = srcH
        activeScaler.outputTexture = outTex
        activeScaler.encode(commandBuffer: commandBuffer)

        commandBuffer.addCompletedHandler { [weak self] cb in
            guard cb.gpuStartTime > 0, cb.gpuEndTime > cb.gpuStartTime else { return }
            let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
            if let self {
                self.timingLock.lock()
                self._lastGpuMs = ms
                self.timingLock.unlock()
            }
            onGpuTimeMs?(ms)
        }

        return .upscaled(texture: outTex, outputWidth: outTex.width, outputHeight: outTex.height)
    }

    /// Releases cached `MTLFXSpatialScaler` and private output texture (`allocatedTextureBytes == 0`).
    func teardown() {
        scaler?.colorTexture = nil
        scaler?.outputTexture = nil
        scaler = nil
        outputTexture = nil
        cachedKey = nil
        allocatedTextureBytes = 0
        timingLock.lock()
        _lastGpuMs = 0
        timingLock.unlock()
    }

    // MARK: - Private

    private func ensureScaler(
        inputWidth: Int,
        inputHeight: Int,
        outputWidth: Int,
        outputHeight: Int
    ) -> (MTLFXSpatialScaler, MTLTexture)? {
        let requestedKey = CacheKey(
            inputWidth: inputWidth,
            inputHeight: inputHeight,
            outputWidth: outputWidth,
            outputHeight: outputHeight
        )
        if cachedKey == requestedKey, let activeScaler = scaler, let outTex = outputTexture {
            return (activeScaler, outTex)
        }

        scaler?.colorTexture = nil
        scaler?.outputTexture = nil
        scaler = nil
        outputTexture = nil
        cachedKey = nil
        allocatedTextureBytes = 0

        var finalOutW = outputWidth
        var finalOutH = outputHeight
        var created = makeScaler(inputWidth: inputWidth, inputHeight: inputHeight, outputWidth: finalOutW, outputHeight: finalOutH)

        // Fallback to 2x if a GPU caps spatial scale below the requested ratio.
        if created == nil && (finalOutW > inputWidth * 2 || finalOutH > inputHeight * 2) {
            finalOutW = min(Self.maxOutputLongEdge, min(finalOutW, inputWidth * 2))
            finalOutH = min(Self.maxOutputLongEdge, min(finalOutH, inputHeight * 2))
            created = makeScaler(inputWidth: inputWidth, inputHeight: inputHeight, outputWidth: finalOutW, outputHeight: finalOutH)
        }

        guard let activeScaler = created else {
            return nil
        }

        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: finalOutW,
            height: finalOutH,
            mipmapped: false
        )
        texDesc.storageMode = .private
        texDesc.usage = activeScaler.outputTextureUsage.union([.shaderRead])
        guard let outTex = device.makeTexture(descriptor: texDesc) else {
            return nil
        }

        scaler = activeScaler
        outputTexture = outTex
        cachedKey = requestedKey
        allocatedTextureBytes = finalOutW * finalOutH * 8
        return (activeScaler, outTex)
    }

    private func makeScaler(
        inputWidth: Int,
        inputHeight: Int,
        outputWidth: Int,
        outputHeight: Int
    ) -> MTLFXSpatialScaler? {
        let desc = MTLFXSpatialScalerDescriptor()
        desc.colorTextureFormat = .rgba16Float
        desc.outputTextureFormat = .rgba16Float
        desc.inputWidth = inputWidth
        desc.inputHeight = inputHeight
        desc.outputWidth = outputWidth
        desc.outputHeight = outputHeight
        desc.colorProcessingMode = .hdr
        return desc.makeSpatialScaler(device: device)
    }
}
