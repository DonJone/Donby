import Foundation
import Darwin
import DonbyCore

public enum CastNetworkUtilities {

    // MARK: - Shared Ephemeral Session

    internal static func makeEphemeralSession(
        requestTimeout: TimeInterval = 10,
        resourceTimeout: TimeInterval = 15,
        maxConnectionsPerHost: Int = 2
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    // MARK: - LAN IPv4 Resolution

    /// Resolves the exact local LAN IPv4 address selected by the macOS kernel routing table
    /// to reach `remoteHost:port` (safe under VPN/proxy `utun` and Personal Hotspot `172.20.10.x`).
    public static func resolveLocalLANIPv4(forRemoteHost remoteHost: String, port: Int) -> String? {
        guard let targetIP = resolveHostToIPv4(remoteHost) else {
            return fallbackLANIPv4()
        }

        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return fallbackLANIPv4() }
        defer { close(sock) }

        var remoteAddr = sockaddr_in()
        remoteAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remoteAddr.sin_family = sa_family_t(AF_INET)
        remoteAddr.sin_port = UInt16(clamping: port > 0 ? port : 80).bigEndian

        guard targetIP.withCString({ inet_pton(AF_INET, $0, &remoteAddr.sin_addr) }) == 1 else {
            return fallbackLANIPv4()
        }

        let connectOK = withUnsafePointer(to: &remoteAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard connectOK else { return fallbackLANIPv4() }

        var localAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOK = withUnsafeMutablePointer(to: &localAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &addrLen) == 0
            }
        }
        guard nameOK else { return fallbackLANIPv4() }

        if let ip = ipv4String(from: localAddr.sin_addr),
           !ip.isEmpty, ip != "0.0.0.0", !ip.hasPrefix("127.") {
            return ip
        }
        return fallbackLANIPv4()
    }

    /// Iterates UP+RUNNING IPv4 interfaces via `getifaddrs`, skipping virtual/loopback interfaces
    /// and preferring `en0`/`en1` RFC1918 or link-local addresses.
    public static func fallbackLANIPv4() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return nil }
        defer { freeifaddrs(firstAddr) }

        let skippedPrefixes = ["lo", "utun", "awdl", "llw", "bridge", "ap", "anpi", "gif", "stf", "ipsec", "ppp"]
        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        var best: (ip: String, score: Int)?

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ifa = cursor?.pointee {
            cursor = ifa.ifa_next
            guard let addrPtr = ifa.ifa_addr, addrPtr.pointee.sa_family == UInt8(AF_INET) else { continue }

            let flags = UInt32(ifa.ifa_flags)
            guard (flags & requiredFlags) == requiredFlags, (flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }

            let ifName = String(cString: ifa.ifa_name)
            if skippedPrefixes.contains(where: { ifName.hasPrefix($0) }) { continue }

            let sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            guard let ip = ipv4String(from: sin.sin_addr),
                  !ip.isEmpty, ip != "0.0.0.0", !ip.hasPrefix("127.") else { continue }

            var score = ifName == "en0" ? 100 : (ifName == "en1" ? 90 : (ifName.hasPrefix("en") ? 70 : 20))
            if isRFC1918IPv4(ip) {
                score += 50
            } else if ip.hasPrefix("169.254.") {
                score += 15
            } else if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") {
                score -= 40
            }

            if best == nil || score > best!.score {
                best = (ip, score)
            }
        }
        return best?.ip
    }

    /// Returns all active local IPv4 addresses on this machine (used to filter self AirPlay Receiver).
    public static func localIPv4Addresses() -> Set<String> {
        var result: Set<String> = ["127.0.0.1"]
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else { return result }
        defer { freeifaddrs(firstAddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let ifa = cursor?.pointee {
            cursor = ifa.ifa_next
            guard let addrPtr = ifa.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET),
                  (UInt32(ifa.ifa_flags) & UInt32(IFF_UP)) != 0 else { continue }
            let sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            if let ip = ipv4String(from: sin.sin_addr), !ip.isEmpty, ip != "0.0.0.0" {
                result.insert(ip)
            }
        }
        return result
    }

    /// Resolves a hostname or IPv4 literal into an IPv4 dotted-quad string via `getaddrinfo`.
    public static func resolveHostToIPv4(_ host: String) -> String? {
        let trimmed = stripHostDecorations(host)
        guard !trimmed.isEmpty else { return nil }

        var testAddr = in_addr()
        if trimmed.withCString({ inet_pton(AF_INET, $0, &testAddr) == 1 }) {
            return trimmed
        }

        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var resPtr: UnsafeMutablePointer<addrinfo>?
        guard trimmed.withCString({ getaddrinfo($0, nil, &hints, &resPtr) == 0 }), let first = resPtr else {
            return nil
        }
        defer { freeaddrinfo(first) }

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor?.pointee {
            cursor = info.ai_next
            if info.ai_family == AF_INET, let sa = info.ai_addr {
                let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                if let ip = ipv4String(from: sin.sin_addr), !ip.isEmpty { return ip }
            }
        }
        return nil
    }

    // MARK: - XML Helpers

    public static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    public static func xmlUnescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Extracts the inner text of the first matching `<tag ...>value</tag>` or `<ns:tag ...>value</ns:tag>`.
    public static func extractXMLTag(_ tag: String, from xml: String) -> String? {
        guard let raw = extractAllXMLBlocks(tag, from: xml).first else { return nil }
        return xmlUnescape(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Extracts all matching inner XML blocks for `<tag ...>...</tag>` (namespace-tolerant).
    internal static func extractAllXMLBlocks(_ tag: String, from xml: String) -> [String] {
        let escaped = NSRegularExpression.escapedPattern(for: tag)
        let pattern = "<(?:[A-Za-z0-9_.-]+:)?\(escaped)(?:\\s(?:[^>\"']|\"[^\"]*\"|'[^']*')*)?(?<!/)>([\\s\\S]*?)</(?:[A-Za-z0-9_.-]+:)?\(escaped)\\s*>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        return regex.matches(in: xml, options: [], range: range).compactMap { match in
            guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: xml) else { return nil }
            return String(xml[r])
        }
    }

    internal static func parseSSDPHeaders(_ text: String) -> [String: String] {
        var headers: [String: String] = [:]
        for rawLine in text.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).uppercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && !val.isEmpty { headers[key] = val }
        }
        return headers
    }

    internal static func resolveRelativeURL(_ path: String, against baseURL: URL) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
            return URL(string: trimmed)
        }
        var root = URLComponents()
        root.scheme = baseURL.scheme ?? "http"
        root.host = baseURL.host
        root.port = baseURL.port
        if trimmed.hasPrefix("/") {
            return root.url.flatMap { URL(string: trimmed, relativeTo: $0)?.absoluteURL }
        }
        return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
            ?? root.url.flatMap { URL(string: "/" + trimmed, relativeTo: $0)?.absoluteURL }
    }

    // MARK: - DLNA Time & DIDL-Lite Formatting

    public static func formatDLNATime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "00:00:00" }
        let clamped = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d:%02d", clamped / 3600, (clamped % 3600) / 60, clamped % 60)
    }

    public static func parseDLNATime(_ text: String) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }

        let upper = trimmed.uppercased()
        if upper == "NOT_IMPLEMENTED" || upper == "UNKNOWN" || upper == "--:--:--" {
            return 0
        }

        let parts = trimmed.split(separator: ":").map(String.init)
        func parseSeconds(_ token: String) -> Double {
            let clean = token.split(separator: "/").first.map(String.init) ?? token
            return Double(clean) ?? 0
        }

        let total: Double
        switch parts.count {
        case 3:
            total = (Double(parts[0]) ?? 0) * 3600.0 + (Double(parts[1]) ?? 0) * 60.0 + parseSeconds(parts[2])
        case 2:
            total = (Double(parts[0]) ?? 0) * 60.0 + parseSeconds(parts[1])
        case 1:
            total = parseSeconds(parts[0])
        default:
            total = 0
        }
        return total.isFinite ? max(0, total) : 0
    }

    public static func buildDIDLLiteMetadata(
        mediaURL: URL,
        metadata: CastMediaDescriptor,
        subtitleURL: URL?,
        mimeType: String
    ) -> String {
        let safeTitle = xmlEscape(metadata.title.isEmpty ? "Donby Media" : metadata.title)
        let safeMediaURL = xmlEscape(mediaURL.absoluteString)
        let safeMime = xmlEscape(mimeType.isEmpty ? "video/mp4" : mimeType)
        let durationAttr = metadata.durationSeconds > 0
            ? " duration=\"\(formatDLNATime(metadata.durationSeconds))\""
            : ""

        var xml = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" "
            + "xmlns:dc=\"http://purl.org/dc/elements/1.1/\" "
            + "xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\" "
            + "xmlns:sec=\"http://www.sec.co.kr/dlna\" "
            + "xmlns:pv=\"http://www.pv.com/pvns/\">"
            + "<item id=\"0\" parentID=\"-1\" restricted=\"1\">"
            + "<dc:title>\(safeTitle)</dc:title>"
            + "<upnp:class>object.item.videoItem</upnp:class>"

        if let artworkURL = metadata.artworkURL {
            xml += "<upnp:albumArtURI>\(xmlEscape(artworkURL.absoluteString))</upnp:albumArtURI>"
        }

        let pvSubtitleAttr: String
        if let subtitleURL {
            let safeSubURL = xmlEscape(subtitleURL.absoluteString)
            pvSubtitleAttr = " pv:subtitleFileUri=\"\(safeSubURL)\" pv:subtitleFileType=\"SRT\""
        } else {
            pvSubtitleAttr = ""
        }

        xml += "<res protocolInfo=\"http-get:*:\(safeMime):DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000\"\(durationAttr)\(pvSubtitleAttr)>\(safeMediaURL)</res>"

        if let subtitleURL {
            let safeSubURL = xmlEscape(subtitleURL.absoluteString)
            xml += "<sec:CaptionInfo sec:type=\"srt\">\(safeSubURL)</sec:CaptionInfo>"
            xml += "<sec:CaptionInfoEx sec:type=\"srt\">\(safeSubURL)</sec:CaptionInfoEx>"
            xml += "<res protocolInfo=\"http-get:*:text/srt:*\">\(safeSubURL)</res>"
        }

        xml += "</item></DIDL-Lite>"
        return xml
    }

    // MARK: - AirPlay Parsing Helpers

    public static func parseAirPlayPlaybackInfo(_ data: Data) -> CastRemoteStatus? {
        guard !data.isEmpty,
              let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let plist = object as? [String: Any] else {
            return nil
        }

        if plist.isEmpty {
            return CastRemoteStatus(
                isPlaying: false, isBuffering: false, isEnded: true,
                positionSeconds: 0, durationSeconds: 0, volume: nil, rate: 0
            )
        }

        let position = max(0, plistDouble(plist["position"]) ?? 0)
        let duration = max(0, plistDouble(plist["duration"]) ?? 0)
        let rate = plistDouble(plist["rate"]) ?? 0
        let hasLoadedRange = !((plist["loadedTimeRanges"] as? [[String: Any]])?.isEmpty ?? true)
        let readyToPlay = plistBool(plist["readyToPlay"]) ?? (rate > 0.01 || position > 0 || hasLoadedRange)
        let playbackBufferEmpty = plistBool(plist["playbackBufferEmpty"]) ?? false
        let playbackLikelyToKeepUp = plistBool(plist["playbackLikelyToKeepUp"]) ?? readyToPlay

        let isPlaying = rate > 0.01
        let isEnded = duration > 2.0 && position >= duration - 1.0 && rate <= 0.01 && readyToPlay
        let isBuffering = !isEnded && (!readyToPlay || (playbackBufferEmpty && !playbackLikelyToKeepUp))
        let volume = plistDouble(plist["volume"]).map { Float(min(1.0, max(0.0, $0))) }

        return CastRemoteStatus(
            isPlaying: isPlaying,
            isBuffering: isBuffering,
            isEnded: isEnded,
            positionSeconds: position,
            durationSeconds: duration,
            volume: volume,
            rate: rate
        )
    }

    public static func parseAirPlayFeatures(_ raw: String?) -> UInt64 {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return 0
        }
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if parts.count >= 2 {
            let low = parseFeatureWord(parts[0]) ?? 0
            let high = parseFeatureWord(parts[1]) ?? 0
            return ((high & 0xFFFF_FFFF) << 32) | (low & 0xFFFF_FFFF)
        }
        return parseFeatureWord(parts[0]) ?? 0
    }

    // MARK: - Private Utilities

    private static func ipv4String(from addr: in_addr) -> String? {
        var mutableAddr = addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &mutableAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buffer)
    }

    private static func stripHostDecorations(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("[") && value.hasSuffix("]") && value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        if let zoneIndex = value.firstIndex(of: "%") {
            value = String(value[..<zoneIndex])
        }
        return value
    }

    private static func isRFC1918IPv4(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") { return true }
        if ip.hasPrefix("172.") {
            let octets = ip.split(separator: ".")
            if octets.count == 4, let second = Int(octets[1]), (16...31).contains(second) { return true }
        }
        return false
    }

    private static func parseFeatureWord(_ token: String) -> UInt64? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            return UInt64(trimmed.dropFirst(2), radix: 16)
        }
        return UInt64(trimmed, radix: 10) ?? UInt64(trimmed, radix: 16)
    }

    private static func plistDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d.isFinite ? d : nil }
        if let n = value as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = value as? String, let d = Double(s) { return d.isFinite ? d : nil }
        return nil
    }

    private static func plistBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            switch s.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }
}
