// Anime4K v4.0.1 Medium CNN pretrained weights (Restore_CNN_M, Restore_CNN_Soft_M,
// Upscale_CNN_x2_M, Upscale_Denoise_CNN_x2_M).
//
// MIT License
// Copyright (c) 2019-2021 bloc97
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation
import CryptoKit
import Metal

/// Model index within the concatenated Anime4K v4.0.1 Medium CNN weight payload.
internal enum DKAnime4KModel: Int, CaseIterable, Sendable {
    case restoreM = 0
    case restoreSoftM = 1
    case upscaleX2M = 2
    case upscaleDenoiseX2M = 3

    /// Starting `float4` vector index in the unified GPU weight buffer.
    var baseVec4Offset: Int {
        rawValue * DKAnime4KWeights.vec4sPerModel
    }
}

/// Embedded official Anime4K v4.0.1 Medium CNN pretrained weights (4 models x 2,128 Float16 values).
///
/// Layout per model (2,128 floats = 532 `float4` vectors, all 4x4 matrices column-major):
/// - Layer 0 (offset 0, 148 floats / 37 vec4s): 9 x `float4x4` in tap order
///   `[(-1,-1),(-1,0),(-1,1),(0,-1),(0,0),(0,1),(1,-1),(1,0),(1,1)]` (col 3 zero) + `float4` bias.
/// - Layers 1..6 (offset 148 + (l-1)*292, each 292 floats / 73 vec4s): 9 x `float4x4` for
///   `max(prev, 0)` + 9 x `float4x4` for `max(-prev, 0)` + `float4` bias.
/// - Final 1x1 dense concat (offset 1900, 228 floats / 57 vec4s): 14 x `float4x4` for
///   `g_0..g_13` (`max(f_k, 0)`, `max(-f_k, 0)` for `k = 0..6`) + `float4` bias.
internal enum DKAnime4KWeights {
    static let modelCount = 4
    static let floatsPerModel = 2_128
    static let vec4sPerModel = 532
    static let totalFloatCount = modelCount * floatsPerModel
    static let expectedRawByteCount = totalFloatCount * 2
    static let expectedSHA256Hex = "97fefbe80767b0aa12242259fa4d8d163318cda2499469ed0b75a2ed722b4112"

    static let layer0Vec4Offset = 0
    static let hiddenLayerBaseVec4Offset = 37
    static let hiddenLayerStrideVec4 = 73
    static let finalLayerVec4Offset = 475

    private static let cachedRawBytes: Data = {
        let cleaned = base64Payload.filter { !$0.isWhitespace }
        return Data(base64Encoded: cleaned) ?? Data()
    }()

    private static let cachedFloats: [Float] = {
        let raw = cachedRawBytes
        guard raw.count == expectedRawByteCount else { return [] }
        var out = [Float](repeating: 0, count: totalFloatCount)
        raw.withUnsafeBytes { ptr in
            for i in 0..<totalFloatCount {
                let lo = UInt16(ptr[i * 2])
                let hi = UInt16(ptr[i * 2 + 1])
                out[i] = ieee754HalfToFloat(lo | (hi << 8))
            }
        }
        return out
    }()

    /// Raw little-endian IEEE 754 binary16 payload (17,024 bytes).
    static func decodedRawHalfBytes() -> Data {
        cachedRawBytes
    }

    /// Lowercase SHA-256 hex digest of the raw binary16 payload.
    static func rawPayloadSHA256Hex() -> String {
        let digest = SHA256.hash(data: cachedRawBytes)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Decoded 32-bit float weights (8,512 values across 4 models).
    static func decodedFloats() -> [Float] {
        cachedFloats
    }

    /// Portable bit-level IEEE 754 binary16 -> Float32 decoder (arm64 + x86_64 macOS 13+).
    static func ieee754HalfToFloat(_ bits: UInt16) -> Float {
        let sign = UInt32(bits & 0x8000) << 16
        let exp = Int((bits >> 10) & 0x1F)
        let frac = UInt32(bits & 0x03FF)
        if exp == 0 {
            if frac == 0 {
                return Float(bitPattern: sign)
            }
            // Exact binary16 subnormal: frac * 2^-24 (0x33800000 == 2^-24).
            let magnitude = Float(frac) * Float(bitPattern: 0x3380_0000)
            return (bits & 0x8000) != 0 ? -magnitude : magnitude
        }
        if exp == 31 {
            if frac == 0 {
                return Float(bitPattern: sign | 0x7F80_0000)
            }
            return Float(bitPattern: sign | 0x7FC0_0000 | (frac << 13))
        }
        let fExp = UInt32(exp + 112) << 23
        return Float(bitPattern: sign | fExp | (frac << 13))
    }

    /// Uploads all 4 models as a single 17,024-byte `half4` (`Float16`) `MTLBuffer`
    /// (0-offset aligned for constant cache, avoiding per-tap float->half casts on GPU).
    static func makeWeightBuffer(device: MTLDevice) -> MTLBuffer? {
        let raw = cachedRawBytes
        guard raw.count == expectedRawByteCount else { return nil }
        return raw.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: ptr.count, options: .storageModeShared)
        }
    }

    private static let base64Payload: String = """
        Za5pMACoEqyAtfoqfzVqN4ItwilkMMExAAAAAAAAAAAzpvCttI6HNT6wPS/OHQ2OFay0IGUvZK8AAAAAAAAAAIOwBialKe+kGbel
        rXG2CrMVsQijUKWDIgAAAAAAAAAAqCKFtUY2AzLsMySkgC7yMHGrTCRvqxGvAAAAAAAAAADtNU4pZrUzt0IyrDJ6tEy4yzKQp4m4
        sScAAAAAAAAAACSwXSvOLXisY7AbqiM3sLflq9KkgTJArwAAAAAAAAAAjyG7tV0xSi0UqfQoOTUpor4j57CAM0AuAAAAAAAAAADs
        qa6xQC0FtLE4zKvWpfssc7GTKoYn9LAAAAAAAAAAAC2vSDB9sigtJ68zqmCtui5EMIMpkyomLAAAAAAAAAAA1qtHNpsnnyZAsXy2
        MzDtpb8uu6uDqXWwBTBXpcYnODCNsKMyzRqutO0xqzRJtBcpiSZPrAorQyoVMNqtbDDfNWAthS6EsUAwTrG5IoOx2S0VsGatprQ7
        NRQx7aJyq44viywpphg1KK9eN+asVjOXMcEuhK/xL9ahQCdhMPMgeTJXKgS14rhbsFwoX7blOH23gqd2N9813CVWL/+u3K2yLH24
        GDWjoXq3R6tTNO+tgrhdrFuzkC0zsV8u4apdH7mxHzYnsREriS4jLI0uNbeUMnizCzAtstSwULDjKnCuSbB1qZ2nCa2vMl0hQahj
        t/wcbzOZq5uwXDAWIxkxmSmXMWc1cTZYrc0x/68AssysfprBqFYxVTHCoVUfJBuzLymuxjA4saEs3zQBLncxn61popYvCydytD6y
        drUfNQyzZjUxMfougTAXMJawsrBmtP8tkS9IormyiDdVrKc4BbRotTgwkKnyMLIpRqtSHemufC4QuHwf1TqLNNAltjQetks5MSMB
        KEi04q/VtY41zKkPqA+x15cmtKSzLDAQKcGxuy4PMQQwijR9rTUe0jOHpHiyIq6OonawKjEkMLA25imgObgulbICqHQ0NK2psFo0
        j7KcIjImKirRMgyzEbcsq2k1ELXzMM8qt7L1qT8oVTUdMIczkKuDLdouhayHr/OxHy0YqwGwCTHbrXEpwDBKMVIwMqxUq+ksgbMd
        MEgjoCrXKtSzarZGMsCxuzD4MIYpeqwmMt2yhre8tsmx7bJMGuM1JLakmPe1obSvpC6t9asnrQw1ZDNJrLK4axu+Ma6wljHIqvqw
        Oit8ojIwRy8NrqqvULRir+s0TawVtHWw4jUGssqlgjIfr6811aJYrgS0rzWjIWCwGjSUtWuzxDGdOJouRbHjKOYvwiIXssgsmKTk
        MNaqnTODMtSqzK96s5+yCS9fr24w166lNLAl/ydMNOUwWzP3tFWzCjR7rzuyji8ALQ6sCKDfLA8uXrG6nry0oDb6NtW17K9Tsdat
        LDCVNFw06C9poCUuS56Es9I0hzD9MrorDzYEKUyzwa1drEu0ArC6KAKtMyxIrVEw/CsLMMgyA7DLMnO06rQgn22mvy9trGMzxTEU
        slAxprQMtP2yZDBoJOIu2jLxtLMu/rJnLuOwuTIftCWzqrR4rKaulKquMBseK7QjNWIlQy4Usbcw/rNKqJgx2K1RLrku0avpIjiv
        wzDBsDMylrF8LiGv1beFLsmody2bMfCwmqsVJ6IqYKqbL1yyyahqLXevA7f4re4oqKq5MugueDJMKw4uyBaJlhQvObS4qya1eKr1
        NPI0wydsJ8oorDJasnEoJa4ArDuwUqHnLB43lCnGH9I2hjePNfKwrbA9t74v9B5cK1IuwSn/sFYzGK6TIuSwOzRlsTqwJatMpIS1
        b7PfLzywerBMsTYwya1JqJSz2TC2MgYoCp3NLeQwP6gsLjm1BjIMsaAxLi+UrYEzri6zsJc0iK2cKwu1UrS4q4KsxzFUMQk07Stw
        suIsVK4KLqu1BTYAreQ0rC54scIndLAsJMIzoZ7rKJWgCZ4vrV4lKbOQnhe14TncI60zyjCWtcas9i2WsN6zirAZLA6zyjQarVy1
        SjFnLY42e7GUMeUwxTQUM6cum7QtrOKwMTD7MQUkrrEyNCwvFbEotmS1D6j4pQi1y7I1sAuy76nDLcCc+7QCNROprCikp20rlA6p
        qcQxnTBNrgIzIqPyqXK13p6VtRq4tis8sZsyly24s9Mz0zMONzAzHjROtNKyXi2AJVurmLbNJfM1RCh1KokpojLJM+wsrbJeIjCy
        5i1MMjiybbHhMxQ2lTDnoT2vzrGhs2cgtLULsAQhqbSaM8UxlK10rqw0ri6+LZsgtC4TKfMlca8RJu60sq+DKusx/jBSrnwusLQ2
        Nnw4N6m1J8+xS67vJOgw7LAUr/Oq9qwRLWKscjOAr6U0r58tpbGx/rCYrQIwFjTfqZCu3zG8tJAt6ibJsGOesLRdMnWxAjB5MPCk
        oyv8rLe42aWArQotP6j+tiUyy6sltIUs0C0DGwMv+ydsqtolUrRnq1A4kK7grWYc67Girx02+iz7MJG0LrNLquWwAjMgrt4wuxa0
        pjQquLdjH3cx5yrqpn+x2rD3lA+yT63es3O3eLSMNgYsIbFTmikvPyiIMIEyiap5MNskoqwIK8uwlq4Js9k32jFPtLw1/zUxrnyx
        DDSTsbqkPS5AJJayfzh9MTe0iTTgshi3maCCLtexGCqQNg+uM6akLjezzi7iNauuViv3Mg0tDrPSMHIvMqCksJYseisrK/4tbbBn
        MCkp+yhINJethTB+sWezmqtDpaEs6aOktDWw9jSsK3CqwDAmrnc0uCtTqZkoNa0frZAvZ7QGMyIw97JrtYol2CqFMI4pSLRTpDO0
        iSEILJ+yX7F2s5KxQK2Ts5meObBCq++mAzCJHIYw7jDFriMqCTFNMTShOqyRJvauALUIMsO10DGHtb6sdjetHjEtwzS5tUupDrZ5
        Kp8pPi+dsMExSbGGuPGv2DZjr2MxezLqKmWsjrjTr6kxcjX8N+Aw1TJftGWqjCi9si00NSTItBQ2Tyr7tHwnRqLMnO0wNal2MjWt
        vzWYM/kyQKyUJwe1gKoCrO8pAq/TqU+tnaZbrpOwZzT9LB4zQCwDt7G0XLSNsI44oTJ2OIg27LHRsAs0WywyJIAypTTiq6O0pa/p
        Ihg1ujR7qaOkP7AfNIQdA67ZqwauwKytFSUiB6w6pcGvmCSyrK8qvTUIJmguOTJxMz4y+6+WGZmxy6TasOgxYys+rVEysCyStDUk
        WyyJNLks2DaZNC2wnLGJq1axF7RzrsqqaC0jLGwwsqo+M2unTDJEsN4oiaCAsuktHbYYLw+v2rMsMwioILJgruYuPDGxMPu1QKx+
        OE+g9rUBMOiwzijrrl4kzjGQKIyicLa3stqx/KYtNEoprajKqWW2y7JkpUywyjWzMs0wNzT9LCa0Xqw2qwgu6TLUqQWvKq0Ftf4s
        wzOrM2QwSiHSLbayBLCgMEeYlKwzNT6r0DH0NXIxATYmNR00XbQotHy2MbUIrASuQbLFMOArFKs4LyYwYy7LsZG2bys3qyst6jFC
        qjCr2yfPp+gw+ibFMB2xcjEVuOSwcqslOJK1nxzoKl4yZqpKLySxUCgNJWEykDEjNMyyfqNdNlavq7O8LSM2FDR8L4ywDjDGsLQt
        KjEDKb8znqhQt+ouYJiJICMzkzPIKR4vG6GWq9wzPbOUN00m/q7/KNW2DrasNWC4arQNrgEyG7LTJ5cyUDJlqK0r2CnTMaGwHjCe
        MnWplK8vrwGyQ7IFJ7MzwjgLKzoxLLQEMFg3qigaMzs39ZRhq9WrpC9Yqmc0aTD/r8elbzSnKT60qCuFtBM1ZS2Ari4x4a05skY1
        Dbi7qGoz86WsLMaxYLDurs8wQLKTLT20PDLfLqqwTLW7M06uejS1sz4yrjd3q8s1LbejM/Qw/azvmi6vSCgltJ0zDLF8jWQrQLFS
        sIyyP6bKMNGtFKkODsGz2qoTndMmPjZjtNerLqSiqKwnIy94ibu0wjFysj0w57Hhs+grGKeNNF42hK9rptOqVLRMNFCuYiu8JMSx
        Q7CdsDi0sKV7qrWoQTDoseqp5SjBraKsDy9IsReuRLE5uA8wVKsWKw41/yaJF+U0gi0OKOYfL7QQsEkweKy1s9MkYaresomwla2J
        N8MlwTAHLDAz0ymMJdUxu7QgLeqkPqK+M/WparYqtuwua7EqMcGwpLHyrhczZi5zMLc0IyX1KqCucZ64M2qxEzDhsSm5CDAIr2gz
        ajFcsPytlzKFtRsyuCqZLHIn+qNILWe4Kbb0LRKtfjeXrQwsMjF/Ka+iNS6CMzcyYbHiMbAxbqqjq7ghJihrMBsmSLODrU01kS0D
        sj6rIbBJrPwqzzBMsIslwzByrC80Ny+4MSuuOS9qMjcwoai/MXWsmjQAsBUwHCphsTuxQDBhrQOzGi2VtIQ0ryeQo5S1yC4Wo3Mx
        6y4trRmzurgPNy0wybQhI4Ayla93sB8tga7KssMu9zTcrA4qDbaksJgv2LJVsCoyFyyKslw0VDGytC6z7TG1sbcymDBkq782a7Pu
        t5O1+y6HtC6q3q9+KRSqvahgMwQuwCVLLeg0U7hlK2wzrbEVtaYwBC5CsbKkJ7NUqb+w7zH5sOmrcDG3sj8xDK7mqruyGiZUMhA1
        eyIfsk+q3bJNLNYtFrTALwszSLZFsCex67GqLmsWhJesqQSs0K2KKW8s1rKusGUvfrKkOLcwu7Ihruci4LIpMHg2W7XSsfowo6le
        N8Mw7azaqkay8q6Ds1E0EKy8sYQxADQruLeuebM8OMwba7DfJTMyqzA0Mo+udzUjNHSyejhUL9evIql0MXizXrHYqEyruzMsrb+z
        n67kMOK0K62gLhMxtDBIoOCtALB9NFaw0iwrrqOukjMftF0u6rR9KAUmZTPBKpY1oi1SNHMwgrbKMXKuZTjxM6A23K5ssGgwWDQK
        LHStHygNqHe1LriTseq1uzE8rnyvG63AMfE1JDGUMLc07i0ms4o1bLXrH6Ks7THRslsvKDGSsWoufy8YKP0xly2pInKsb7J9oRq0
        lTVlsHG2IjQIMbIpRjU2F/4tNzZnNkmws6mAuAY0ATgysOuxAKpXLLSwAiM9rRaqpTSorS2scagAAHsl/yLuJAAA0iqVKPIpAADR
        r8YlMyQAAPArNStbLAAAIp2RnCWoAAA4JGQwxzAAACElpKwkrQAAtTM1LdYqAADKoIqqbasAAIGwTiFwHQAAxLBMrByrAAApsIUi
        kCQAALAxdzKbMQAAGTC5LD0rAAB0MawsLSwAAH+vkaonpwAAVLHHrxCuAABOqdUmbigAAGWtKaz0qgAAvi8XLrosAAD3K9AqBCgA
        AKksuSYFIQAAui+xLD8rAAAhr2evqK4AACysXqzwqgAAMaiIoMufAABQpj6qRKkAAG8r0yylKwAAvClkKQonAABDKuUjQiAAABOi
        qJ86ngAAkCnvK18rAAAVrOKqC6oAAC0kYii6JwAATinsKDsoAADKm0wT4pAAAIguWi9oLgAAwayirRqtAADcp4KloqAAAMQerBSj
        FgAAA6l/qSWpAAAJqAypc6gAAEQvBjBBLwAAzSZdKfEoAAA0Kl8qdSoAAL0vVzAJMAAA0ZhBFeIZAABXIIEgNCAAAC+rO6y5qwAA
        PK2BrjCuAACjqVmp56gAANUulC/MLgAAh6snrB6sAADsJIIkdSQAAM+sJ609rAAAXaFIoD+hAACtrF0vOCeTpQq0i602NqI2DSww
        JBwsUTAAAAAAAAAAAKer86dVKaI1irFULBmoNC4ar88fES50qwAAAAAAAAAAs68GJ72meaastqOri7RyrPuuD6Rbpz6sAAAAAAAA
        AABmLAywHTbBMWY08CP3MjAz9avGLFkwx6gAAAAAAAAAAPM1kCZ6tqO27TNkLoi4VLnJMlWtObhSpAAAAAAAAAAAFq9JoTYvqB1F
        sPcc/jV2tlWuAiidNHepAAAAAAAAAACvLtm4gyb8LvOuBjGtNN0p4SzprqktNy0AAAAAAAAAAHCp2K84L7uvOzgXoh+tkisKsEYt
        u6DprAAAAAAAAAAAoa9+MBOuiyoEsIutUakmKngvrJ4Gps8nAAAAAAAAAADtrJY2bSmWrQeui68YLuMzmijvqninSqKqLQOwvSt7
        KkCy5TIrKX20abCAMXQsZh2kp6axZyhBKrEvlq2QLwI1Zy1hLvarNzRQLn+r9qFdpcGt7THXIbYyujLnKNek5SqarS6gpjSZMEYw
        FraIMIYu06l0HeyuMaosMa0y4yziM3ydRbJ4t9YYhjSzsLQznrX+MSI2jC3PMOitHLRuryQzbLTiL2CoarY2n8oxyLLnr8ur7bT3
        HLIrnCzfn70mvpS6Mh60eqwzNeQWW6MKuDYq7p1AmmunPrH7sOCqIKswsAEdCydzJFGssymdsUS0wjBaL+QrQrAhLIwoiTRrMAQe
        CjGuNjayjCzlsROrXiRXrwwxFqL/LWErGyyRpL8vAKy/MwgxlzPtJRItCy22pVOwszBbJ9WzfLQ7sPQy87DRKT0xhazfKMorGC5U
        sZS1eKbnNGGoILRDMpCdNjTRIOqzHStIo7Io2LDKrJUhgCjAL8S1wKG6PR85xi5rrxWvHzKGMIYlyrUyrXGsGzbfJjCpEK72pkix
        UC/esNGwBLT1rpQw5CyHN7spJ7QjL2Gpy568tKijRy6nKEk0oDaWKuU4AyWZr3kwwilGqfawTzVqrwGsHjQNrYu5fBxELsEgWjTt
        s20wfir+to2hMjDSNHky0CTeKxsv6yRiLv0ptKmcLzyqtq0HJ5EnrK4ENakwXiopG4KyVS3DrTUsibCard00ZrX6thMxtbOBMDIu
        vKUpo0oiuLNutyW0ZynyskGkNDCMtXKorrRTsGqt7aVjqzWtcDR6KfMk3rlxHlYyIJknMRSotKuvLdSuLjBjrJKoZ7DHs0WtRi0z
        KhSyXqlnNha1U7AhKMesFDPaqRywdLRgK2atXKpgse2wlLGCrr01HzDorGIqSTD0qnstC60mLIIrn7GJOD0rXaUFHgG0R7L9JKaw
        bzFOKt0xDCvZLvYWbzLONX+rz7YcNQaxnbRZp2GmhylJJq2qLza1seU2g6/mMj8zgbKiMvyxnaocsG842jMjLQWsOKxrq9mzkDON
        qYYwXi2pMtMnXbDkrP2uVrIlsAAut7F+KLmppaz4pZcy5TS4JTYxW7SUtuSVuy1PrSudgSzbpwAo4jWRtTGpI7IPJIouS6+XrXik
        YSm9sHIuvazjMP+saa4ttDiqOixaMPEygiywsQYx8LA0rEGoOzOzpqKyNjB6qxgz1C0vsDir9KZrK+awJC4pq0wtbK1jtskuky77
        MrwvN7YPKHcwDDDqIUcuqq/lK1owoihap4e2d6gKsJowHSlJMgcqHa1HqgqtdjWJtMOpgrYGpfE1qDRasvQxo5v8Ln62UC9HsZaY
        4LJyFB0zvDNVtRQ0JznkMRuy+La+sbK43aRQtJGs3SxkNEmymjAptNMWPbHiIOi1KqqHsssjDK99rJ0xPaKPsdSweS1lLIWxHbDn
        MEczNjOxMwKvuTOxsTstKrFZMASuPSKQqUcwpi4GKpqupzjLrZmkyK0zuAMvL7SFMRYitTUmNXW0/DCALHUxHrWnNBSuRDO7LuCz
        P6UOMFoxsyJ9rYSsUx52p9ymBSfELAythbTvMyys6jNgLju0g6iKqMyuDbRxryus3bQBJB2yLbSgsImxujMCrwYscilBMHcsEjEr
        tjSwRbGkp3E04COMsCgtQzXLrEK0B7LdLUqxf7Pcr0WwBLQZq6osYadWsFMqwqNCMBuwcqKgIjwg9y+ZNSmxRrReoYEs+LA6MBqu
        SrbpM9CysDAbNiauESzHNzk1rjAbNIy2vqpDqQqftS3DpFEkADXEJU6fQ64psOEw7DK8rJytJraprQOeRbU6LQAVhDTINQIWEqxh
        KUGrKahVs56ym5xgs0c06jCtsYOxPS1zrrAnvrB2rWoqRisNsK+oLLXjsOmwZzJkM1myGCuetMo1TjVnrQEs+aWkpJ6jMS+fsn6z
        lqEDrHotmTMlLYCvTjJyNNesErSFNZusgzJlNecwWLNGL/ydoDQyLKaxhKbJsGQk4LCYMH0yHzP4oTObirFQsDOsLqixslG4YDEB
        r4SvyzAirDusdBcTovUpSaWdsBquGjMAs+OuxyI7sAOwMDQYMDAxcLZRsIWupisqKgy0sTIwrOiu0LLytDIxtS9Wr9ozRrS+s7Wy
        I7CAszezoLRftc84RDYWsE+lbTbfKS4oCDWNsc6gjTHuNJympq5sIroogDVrM/upbjJjL3SvH7AKHXSwHrQfr0OoPBsNNiQr9LCO
        MXe0SrARMZw2brUkrFc2Wa/JpTovN66zMIM1lS1Rra0ttLKgtHgxPjKZMYSzaKe8KUiotysVGHYz5jKoLPMwKq+3LKSxKrbcJcoj
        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
        xrcUtBQyxjOIup4kOjGCr5sl+Cw6rl6w4i65NkQs7a5IMBQrBCrqLm6ykqnWqWQrSp+4M2qsGSQcIRiysrEBsEczx7Frrn8kGikz
        MLwijbLML7CxQC4tLqqsXDPjpKk1UauqMdsnx7a+KGSoxq+2pM8pFLBLKDSuWC6vqBAvPDAmMIGuRRpvr80pWy8+KzWqly7Tn6St
        FKH3rx2oY7DgLVmsE6mjMRWvDTQctoGvZalSrlWvCjKtsKMzNixVsB80wrQ5J0q2trA2Mu2xCrXUsCW2oCUks+mtazE0sHkwnyGF
        q/mqZ7Czp3uqx7Axqb2nlzRyMQkwiaxNLUsmB6YxsJ8xvSwRtZkxIjeAt1KyxChTrHwovi/mL+6rzTkiKyO4EzaarVC38LdoMXC2
        uyZFsAsvXrGKsoUvvqmrsVYzmielsxEpMa+ls9EoAqmAMEYlwqzmL/6pYqp3LOCyPK0/LgWocTCwsKs0La0WtNUkAqQZpGatda7j
        sxigLTC4MBU0ByukrLi00KgPK3mr0qcBrIskiC2Np7Ot3xwsrrkp+DCKrOamaytopM2dOJ0jHX2hDCIEqgkyaa8/NOSwmjBnq3ot
        azS5HL8sGa1QLV8uL6zuNh4t9rSYKGIqJ659M/SvODd6NNIsSi+cqS6rL6wHIV46bKtYMjAhNrBrLwuxLJyIMqQ0OC36LA0lUiJw
        qB+ywyQksPWxHSmJNJOx4TXGKMG1MS+PrJQiy614LsEsrrBjNz60+rh3rfglxLlctb00SaiutMU0nDeKIlwyG7RutuQ0BTIlNRsZ
        Q6+fMJu0byaBNBcnVCxULRquVbJ3tsCzKTXCJ6Ac6qnHpokrqTDLKGmwOy1LKAKkzjD4LDykwiY3LzclUC8xqXevjSMmL7M4abTq
        sWGm/rDgGTqv5K8btZw14DDDMngwo64rNIWhuiM6MIAwBaCUJlCtTarFqvCeljAlLiEtki77p88yPrD6MZawUZ7SsO2whDZHrTcn
        26tTMNOePagyqz4sW6QtLPWmobGrsPI1XrAWrqQwq61tpw6vjjDxJsMrNqdfJXwxDSSjsf6sDbNIrekw/yqhLP8vprCjqHeyKzG2
        sMkpUqzPNXuzpbGjMwqwyTADNhY0vJObpwAwCCkHJwUsFqdxtm04/DB1M4MpAraNJaiwJbflL0MzJLJjtt61ijUnNS0wkKoiJx4w
        Gy5pH0AsM6mdMOEoWiZ7rKyzPjGiHGC0RaroNZuzl6dMMIKspai5MmWe4S8OsjUk1y1Qnw+teCotHyyyebQ0oymi07I7M1Is3yi4
        rQEx3TU3L1sWlbCUtgYpRymisEwyl7FlLC8yQp+krV4pdjBoNFWtgykgpyqwATIaofGxcyGOLqAoAK9zKz2pjy+Ur50vEazVMNev
        Lp8Llewo5ak4KrS2DDRnM1mREamjIEoxBrC0MX20KTbRqL+tEiznLNov5jKQrhc0wCkJL4Ko/KCLpYQtK7LRMcSxJZoLsK+nSLR5
        suIwz6/4sC+x7S7YLiWysrQgtYgtK7H9N9+127fZtSE1KCgdrKoglDN0t20xLjV/O7Ike7v1qTSvOB7dr3utDjR0JgM06y94tigw
        grQ8LVo0PiwosDQxICp0qwqsvJ41rJwj2y0CtIggFLOANmquBrhIsOAyZK0uMterxLF1shGpOi2fIXUsObCwNQQ5lrR0tBucczal
        N+0wcCzcsLmzyy43r2cskjAjpc61v6BitrKymaXbLDE0gZ8qqRSspSy7sduV1zFCsmKdEKMSLEIwiyA6LNUroSI6KjAeTKxqrCex
        5S43sD24ZiwtqvS32jX2MsOvYrTar1cjlTJXN760ZCzGsVMmni8QLk2x7arToXmguS4jqYKYpzAcqMykAbBoMgul6aZAtqmwcq87
        sIovqK2mrWqzC7HrJyaogTJNsus33TnwuE64zbAmL445GC1tLBiyWLJyOWW0EbGUN8ot2bHkLVMxOCtDKPq4OzQArkk19LOUs/21
        nrIqteOsnK1eLBgss7AWsf2tXisxqr2gNrQWqGWxKKYUL34pPiwAqPk08TVErdSyArZ0rWWx9iHRtFA0wa05sggza6kwNDqpjS/S
        M4gpGKRNsjswKaMKLqC3xpJ3rfgusy7Rqj4mPCc2KO0h3KTFp0Gpkq5GKG8ynYuepE6ntizQLJQn1jBIriOcSyz/KDI4I60vKYYo
        6yyCqD2t0C3FLowys7iCKaY28i15KAIml6LtrKYwyqiJsHSrHDIfKwouVqEJtU410qroqsAwbylLsnAw2ywsrBkuZSkQKb0yYi6m
        JzCthyz/Mmm48yd3NN0vQLQLIGS5qTIHtcAsHjSotVgypbcQMay0nTW4rNOmtrLwoMoobrWJoaMtXDHfr58xzjC1LDU1eC8nLm2r
        Z6hlLCIq5iZjKeQpITEGLUwcpyyxrsqtIzEVJCEoF6saLUEvqi/DrIcu4qHaMDoZdzOVq1es1bHoHRsp56uPrLqhFKwuqCQW+Cdt
        LM8ew6prqp4u56eysMcvaKpjoV2gvK0RrQ8v9SZmr0cxvjSDr9O13zC6oPermay/LKKqwx76niOh4LF7LbkzjrL1OMKxEKKzL5k0
        C6X4q10hMaoyp1svGrEtrYYuGagxKMUnaKfhKXwn9ywQrKW0TSt5MM6vFrF2rrGvH7WLtio0xTg9q5M0IjVUlcurX7SLM9cypSFv
        rEovYDilrF00RLSjOdIxZzrVM0O1SrQTLAy8UDfdNl6zUrkmMrgn6iwHODkrVCehsHOwKqigrw2y4DcOOMWwsK45rLGtMjAPJrMi
        KLTjKAKvfbLwooynqLFUMPWrRa7brmytNKgnDiMmFKp/sqctr7Ihr08x6qzMp3iyPSpMt8u0sriKIOgrAanUM5Or2LJ/rYewVC4c
        pMapGS5eq9UydKgstNWybS5xNXWuVyVdp5omsiLuKF8whSmRMSejNKQ/n9cffLTsLfqsDTCtrqooPaxLK/MwVS14LO4rHquon+uw
        g6iJK+Yw0x5lsv6s5a4QsEytSChkLXgxdRx8I7kpZjFTpN4xmjChpoqwIbSeLJomgzAKJv8w6CZ8ICywCazEr+SvJhALN+sxMTDG
        tQO21rd5OKezIjJiMcy0Kbe/JEw5FzVasV0riStjtf8iMStPMNmsCqxRLAsyBS74sh4wEa51tZesoSzCKn6wCS0eswWhYyYCL+or
        kCXDLwQuxys4JC4tBK8DMqKnyS4QMYotAC4hMG0znrRCNPgvODKkK2wbEzeiqJSuiSY+r9Ow9ipErR+s3SkQOaIzuDWWKQewBZFl
        qr4rYakaLCErMSBmrYixLjCutJ0ywTAbsYEtJq56rlEsSyqxKBUzcrFaJksnXCz5r1c4iS2jNBkvK7KvsQOyayslrRQzGzI5pPom
        pyM2Ks8o8CdQG6ys2Kr3J4awpq7Ro+ghHzGnLWEpKzA5Lt03YbXEsuAkXbTbNH4wX7CENE+0NbG6LhG4UzbNtsswMhL7NSE3VzUr
        tJYt67agMl41SLBPsCkz6rV4tT80fZzKLjiuALE1qPQtpQx9rzmk+iVtHpSwW7QgsW2sRSj2LzuwcDCNJICiZa+HLR0u7ac7KRip
        AyaYrJ0zfLGRr28vtzgMtkMkjKzOHy2m4KzKsBEsoKyRseYnESk6nwMvFCx0q0AUJihQHgSooiJ6sToxqSw1LKodWDA6KVIpByhE
        rXqoHCq3L+2v+SoWreGkLK5Qpk8pKKwEq+qybTIetE61/bUPMB+oozZDN0itiy+GLiEsgq4VrgGxFK0GsHyma6MLrsurl7ZasIss
        0qqfISAy/SoUJKouQiEpquimvbViLqqv7qgduPQ1dK77Mpiv1DAHKoqw0jcWsOY3m7bwMhYmXbjxMRwxy7p/twGztDh6u9O0xju3
        M8E1gTItPRm45a/eMToqsLLtKxssqSz7shCwgLOloECuBLCBLXCf5jCIquMsfbDYLq+wHDVJs2Wy1DFKsuwzW6hcqXWyDy69tYSy
        Da+/MjG0KykZNZ6raTROqS4y1rQZIqWuwifWJkgw3qH0szMsnarSLSijTikDqvaISytGJlg0d6R8JuuqUyxopQGkESvcKCAuEyXE
        Liia1qTnICMg0qXEHFukY6GDpFGR0aCxmfipp6QHqQ+nDaTDG0OYIRxPq7mkNqhJHBIqERvnJEyb+KlspFGotqEHL6MoGi0oKxKo
        TJqkmkcZgB1Rpc6Qc6ISL/YnCC3BpHOq6Kw+rbyt7CjBn2cgQKCfqNKlACaxJ9asK6VepV8eECWkK+0knitFHLwOppUyGDGpE6jv
        o+amu5bbJMGiP6C4qaSgTaqbqa2sFKz3JGOnVitIKYYtiy/Lq/Qp3a6DJF0wkzL8ItwtjShnKnYs5y1bpYKmcapJqlYacqByq/Wo
        /qu6rManWa3/qGmsMKoWrTQumTH7LVwxjygVpxwrsiLGL6grv6MZqtCteh37IzEm4K6SpHutrbDhqKQkQqRsrAOsi6uwE9mmLSpm
        JzOnT5zvIMMixCz9KG6jZaX9LfWdoy1YLJUtZyuMru2sDKzErEkuvx9/sECj4rE4M8K0rjAvrWSsN6/Zr1CsdiwiMFupP7UpKAY3
        MCjCLlQthbKTsKGvXKc9JSusuSz5JpCtji5iMZqx27HZMGwb2phbKm8rnDCPLCkpIqP1KH+xnTK2s02u7CGqL1qrqCVlJb0nhCU=
        """
}
