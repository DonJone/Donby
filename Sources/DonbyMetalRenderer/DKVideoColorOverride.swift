import Foundation
import simd
import DonbyKernelC

/// Real-time 4-stage Metal color management override configured per playback session.
public struct DKVideoColorOverride: Sendable, Equatable {
    public enum DynamicRangeTarget: UInt32, Sendable, Equatable {
        case auto = 0
        case dolbyVision = 1
        case hdr10 = 2
        case sdr = 3
    }

    public enum DynamicRangeBoost: UInt32, Sendable, Equatable {
        case off = 0
        case low = 1
        case medium = 2
        case high = 3
    }

    public enum ColorMode: UInt32, Sendable, Equatable {
        case original = 0
        case bwFilm = 1
        case highContrastBW = 2
    }

    public enum TextureMode: UInt32, Sendable, Equatable {
        case off = 0
        case screen = 1
        case filmGrain = 2
    }

    public enum TextureStrength: UInt32, Sendable, Equatable {
        case low = 0
        case medium = 1
        case high = 2
    }

    public var dynamicRange: DynamicRangeTarget
    public var dynamicRangeBoost: DynamicRangeBoost
    public var colorMode: ColorMode
    public var textureMode: TextureMode
    public var textureStrength: TextureStrength

    public static let `default` = DKVideoColorOverride()

    public init(
        dynamicRange: DynamicRangeTarget = .auto,
        dynamicRangeBoost: DynamicRangeBoost = .off,
        colorMode: ColorMode = .original,
        textureMode: TextureMode = .off,
        textureStrength: TextureStrength = .medium
    ) {
        self.dynamicRange = dynamicRange
        self.dynamicRangeBoost = dynamicRangeBoost
        self.colorMode = colorMode
        self.textureMode = textureMode
        self.textureStrength = textureStrength
    }
}

/// 64-byte fragment constant buffer shared with `DKToneMapConstantsMSL` at `[[buffer(1)]]`.
struct DKToneMapConstants {
    var wSrc: Float
    var maxLum: Float
    var ks: Float
    var dstPeakNits: Float

    var srcPeakNits: Float
    var physicalHeadroom: Float
    var dynamicRange: UInt32
    var dynamicRangeBoost: UInt32

    var colorMode: UInt32
    var textureMode: UInt32
    var textureStrength: UInt32
    var frameSeed: UInt32

    var viewportSize: SIMD2<Float>
    var pad0: UInt32 = 0
    var pad1: UInt32 = 0

    init(
        uniforms: DKGpuColorUniforms,
        colorOverride: DKVideoColorOverride = .default,
        viewportSize: SIMD2<Float> = .zero,
        frameSeed: UInt32 = 0
    ) {
        let physHeadroom = max(uniforms.edr_headroom, 1.0)
        let targetHeadroom: Float = (colorOverride.dynamicRange == .sdr) ? 1.0 : physHeadroom
        let dstPeak = Float(203.0) * targetHeadroom

        let srcPeak: Float
        if colorOverride.dynamicRange == .hdr10 && uniforms.transfer_fn == 1 && uniforms.use_dovi_chain != 0 {
            // Profile 5 (IPTPQc2): lock static 1000 nit peak to eliminate dynamic dimming flicker.
            srcPeak = 1000.0
        } else if uniforms.transfer_fn == 2 {
            srcPeak = max(uniforms.source_peak_nits, 1000.0)
        } else {
            srcPeak = max(uniforms.source_peak_nits, 203.0)
        }

        let w = max(Self.nitsToPQ(srcPeak), 1e-4)
        let mLum = min(max(Self.nitsToPQ(dstPeak) / w, 0.05), 1.0)
        let k = max(1.5 * mLum - 0.5, 0.10)

        self.wSrc = w
        self.maxLum = mLum
        self.ks = k
        self.dstPeakNits = dstPeak
        self.srcPeakNits = srcPeak
        self.physicalHeadroom = physHeadroom
        self.dynamicRange = colorOverride.dynamicRange.rawValue
        self.dynamicRangeBoost = colorOverride.dynamicRangeBoost.rawValue
        self.colorMode = colorOverride.colorMode.rawValue
        self.textureMode = colorOverride.textureMode.rawValue
        self.textureStrength = colorOverride.textureStrength.rawValue
        self.frameSeed = frameSeed
        self.viewportSize = viewportSize
    }

    private static func nitsToPQ(_ nits: Float) -> Float {
        let y = min(max(nits / 10000.0, 0.0), 1.0)
        let m1: Float = 2610.0 / 16384.0
        let m2: Float = (2523.0 / 4096.0) * 128.0
        let c1: Float = 3424.0 / 4096.0
        let c2: Float = (2413.0 / 4096.0) * 32.0
        let c3: Float = (2392.0 / 4096.0) * 32.0
        let ym = powf(y, m1)
        return powf((c1 + c2 * ym) / (1.0 + c3 * ym), m2)
    }
}
