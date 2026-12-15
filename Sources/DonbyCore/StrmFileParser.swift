import Foundation

/// Errors thrown when parsing or resolving a local `.strm` file.
public enum StrmFileParserError: LocalizedError, Equatable, Sendable {
    case missingSourceFile(String)
    case fileTooLarge(Int64)
    case unreadableFile(String)
    case binaryOrInvalidEncoding
    case emptyContent
    case unsupportedScheme(String)
    case invalidRemoteURL(String)
    case missingLocalTarget(String)
    case cycleDetected(String)
    case maxChainDepthExceeded(Int)

    public var errorDescription: String? {
        switch self {
        case .missingSourceFile(let path):
            return L10n.f("strm.error.notFound", "STRM 文件不存在: %@", String(describing: path))
        case .fileTooLarge(let bytes):
            return L10n.f("strm.error.tooLarge", "STRM 文件过大 (%@ 字节)，已拒绝读取", String(describing: bytes))
        case .unreadableFile(let reason):
            return L10n.f("strm.error.unreadable", "无法读取 STRM 文件: %@", String(describing: reason))
        case .binaryOrInvalidEncoding:
            return L10n.t("strm.error.binaryContent", "STRM 文件包含二进制内容或不支持的文本编码")
        case .emptyContent:
            return L10n.t("strm.error.empty", "STRM 文件内容为空，未找到有效媒体地址")
        case .unsupportedScheme(let scheme):
            return L10n.f("strm.error.unsupportedScheme", "不支持的流媒体协议: %@", String(describing: scheme))
        case .invalidRemoteURL(let raw):
            return L10n.f("strm.error.invalidRemoteURL", "无效的远程流媒体地址: %@", String(describing: raw))
        case .missingLocalTarget(let path):
            return L10n.f("strm.error.localTargetMissing", "STRM 指向的本地文件不存在: %@", String(describing: path))
        case .cycleDetected(let path):
            return L10n.f("strm.error.cyclicReference", "检测到 STRM 循环引用: %@", String(describing: path))
        case .maxChainDepthExceeded(let maxDepth):
            return L10n.f("strm.error.maxDepthExceeded", "STRM 嵌套引用超过最大深度 (%@)", String(describing: maxDepth))
        }
    }
}

/// Resolved media target and optional HTTP headers parsed from a `.strm` file.
public struct StrmResolutionResult: Equatable, Sendable {
    public let targetURL: URL
    public let headers: [String: String]
    public let isRemote: Bool

    public init(targetURL: URL, headers: [String: String] = [:], isRemote: Bool) {
        self.targetURL = targetURL
        self.headers = headers
        self.isRemote = isRemote
    }
}

/// Parses local `.strm` files into a validated local file URL or normalized remote stream URL.
public struct StrmFileParser: Sendable {
    /// Hard upper bound (64 KiB) to prevent reading accidentally renamed large binary files into RAM.
    public static let maxFileSizeBytes: Int64 = 65_536

    /// Maximum chained `.strm -> .strm` hop count.
    public static let maxChainDepth: Int = 3

    /// Network schemes accepted in `.strm` media references.
    public static let supportedRemoteSchemes: Set<String> = [
        "http", "https", "rtsp", "rtmp", "rtmps", "mms", "mmsh", "srt"
    ]

    private static let gb18030Encoding: String.Encoding = {
        let cfEnc = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
    }()

    /// Resolves a local `.strm` file URL, following chained `.strm` references up to `maxChainDepth`.
    public static func resolve(fileURL: URL) throws -> StrmResolutionResult {
        let standardized = fileURL.standardizedFileURL
        let canonical = canonicalFilePath(for: standardized)
        var visited: Set<String> = [canonical]
        return try resolveRecursive(fileURL: standardized, depth: 0, visited: &visited)
    }

    /// Parses raw `.strm` text content relative to `baseDirectoryURL` without reading from disk.
    public static func parseContent(
        _ content: String,
        relativeTo baseDirectoryURL: URL
    ) throws -> (targetURL: URL, headers: [String: String], isRemote: Bool) {
        var extHeaders: [String: String] = [:]
        var mediaReferenceLine: String?

        let lines = content.components(separatedBy: .newlines)
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("#") {
                parseDirectiveLine(trimmed, into: &extHeaders)
                continue
            }

            mediaReferenceLine = trimmed
            break
        }

        guard let refLine = mediaReferenceLine else {
            throw StrmFileParserError.emptyContent
        }

        let (rawTarget, pipeHeaders) = splitPipeHeaders(from: refLine)
        let mergedHeaders = mergeHeaders(base: extHeaders, override: pipeHeaders)

        guard !rawTarget.isEmpty else {
            throw StrmFileParserError.emptyContent
        }

        if let scheme = extractExplicitScheme(from: rawTarget) {
            let lowerScheme = scheme.lowercased()
            if lowerScheme == "file" {
                let localURL = resolveFileSchemeURL(rawTarget)
                return (localURL, mergedHeaders, false)
            }
            guard supportedRemoteSchemes.contains(lowerScheme) else {
                throw StrmFileParserError.unsupportedScheme(scheme)
            }
            let normalized = normalizeRemoteURLString(rawTarget)
            guard let remoteURL = URL(string: normalized),
                  remoteURL.host?.isEmpty == false else {
                throw StrmFileParserError.invalidRemoteURL(rawTarget)
            }
            return (remoteURL, mergedHeaders, true)
        }

        let localURL: URL
        if rawTarget.hasPrefix("/") {
            localURL = URL(fileURLWithPath: rawTarget).standardizedFileURL
        } else {
            localURL = URL(fileURLWithPath: rawTarget, relativeTo: baseDirectoryURL).standardizedFileURL
        }
        return (localURL, mergedHeaders, false)
    }

    // MARK: - Recursive Resolution & Bounded File Read

    private static func resolveRecursive(
        fileURL: URL,
        depth: Int,
        visited: inout Set<String>
    ) throws -> StrmResolutionResult {
        let data = try readBoundedTextData(from: fileURL)
        let text = try decodeText(from: data)
        let parsed = try parseContent(text, relativeTo: fileURL.deletingLastPathComponent())

        if parsed.isRemote {
            return StrmResolutionResult(
                targetURL: parsed.targetURL,
                headers: parsed.headers,
                isRemote: true
            )
        }

        let targetURL = parsed.targetURL
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            throw StrmFileParserError.missingLocalTarget(targetURL.path)
        }

        if targetURL.pathExtension.lowercased() == "strm" {
            let nextDepth = depth + 1
            guard nextDepth <= maxChainDepth else {
                throw StrmFileParserError.maxChainDepthExceeded(maxChainDepth)
            }
            let nextCanonical = canonicalFilePath(for: targetURL)
            guard visited.insert(nextCanonical).inserted else {
                throw StrmFileParserError.cycleDetected(targetURL.path)
            }
            let chained = try resolveRecursive(fileURL: targetURL, depth: nextDepth, visited: &visited)
            let combinedHeaders = mergeHeaders(base: parsed.headers, override: chained.headers)
            return StrmResolutionResult(
                targetURL: chained.targetURL,
                headers: combinedHeaders,
                isRemote: chained.isRemote
            )
        }

        return StrmResolutionResult(
            targetURL: targetURL,
            headers: parsed.headers,
            isRemote: false
        )
    }

    private static func readBoundedTextData(from fileURL: URL) throws -> Data {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw StrmFileParserError.missingSourceFile(fileURL.path)
        }

        if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize,
           Int64(size) > maxFileSizeBytes {
            throw StrmFileParserError.fileTooLarge(Int64(size))
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw StrmFileParserError.unreadableFile(error.localizedDescription)
        }
        defer { try? handle.close() }

        let limitPlusOne = Int(maxFileSizeBytes) + 1
        let data: Data
        do {
            data = try handle.read(upToCount: limitPlusOne) ?? Data()
        } catch {
            throw StrmFileParserError.unreadableFile(error.localizedDescription)
        }

        if Int64(data.count) > maxFileSizeBytes {
            throw StrmFileParserError.fileTooLarge(Int64(data.count))
        }
        if data.isEmpty {
            throw StrmFileParserError.emptyContent
        }
        return data
    }

    private static func decodeText(from data: Data) throws -> String {
        let bytes = [UInt8](data)

        // Check UTF-8 BOM (EF BB BF)
        if bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
            let payload = data.dropFirst(3)
            if payload.contains(0x00) {
                throw StrmFileParserError.binaryOrInvalidEncoding
            }
            if let str = String(data: payload, encoding: .utf8) {
                return stripLeadingBOM(str)
            }
        }

        // Check UTF-16 LE BOM (FF FE)
        if bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
            let payload = data.dropFirst(2)
            if let str = String(data: payload, encoding: .utf16LittleEndian) {
                return stripLeadingBOM(str)
            }
            throw StrmFileParserError.binaryOrInvalidEncoding
        }

        // Check UTF-16 BE BOM (FE FF)
        if bytes.count >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
            let payload = data.dropFirst(2)
            if let str = String(data: payload, encoding: .utf16BigEndian) {
                return stripLeadingBOM(str)
            }
            throw StrmFileParserError.binaryOrInvalidEncoding
        }

        // Reject NUL bytes in non-UTF-16 files as binary content
        if bytes.contains(0x00) {
            throw StrmFileParserError.binaryOrInvalidEncoding
        }

        if let utf8 = String(data: data, encoding: .utf8) {
            return stripLeadingBOM(utf8)
        }
        if let gb = String(data: data, encoding: gb18030Encoding) {
            return stripLeadingBOM(gb)
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return stripLeadingBOM(latin1)
        }
        throw StrmFileParserError.binaryOrInvalidEncoding
    }

    private static func stripLeadingBOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    // MARK: - Directives, Pipe Headers & URL Normalization

    private static func parseDirectiveLine(_ line: String, into headers: inout [String: String]) {
        let prefix = "#EXTVLCOPT:"
        guard line.count >= prefix.count,
              line.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else {
            return
        }
        let body = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        guard let eqIndex = body.firstIndex(of: "=") else { return }
        let key = String(body[..<eqIndex]).trimmingCharacters(in: .whitespaces).lowercased()
        let value = String(body[body.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }

        switch key {
        case "http-user-agent":
            setHeader("User-Agent", value: value, in: &headers)
        case "http-referrer", "http-referer":
            setHeader("Referer", value: value, in: &headers)
        default:
            break
        }
    }

    private static func splitPipeHeaders(from line: String) -> (target: String, headers: [String: String]) {
        guard let pipeIdx = line.firstIndex(of: "|") else {
            return (line, [:])
        }
        let target = String(line[..<pipeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = String(line[line.index(after: pipeIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty else {
            return (target, [:])
        }

        var headers: [String: String] = [:]
        for pair in suffix.split(separator: "&", omittingEmptySubsequences: true) {
            guard let eqIdx = pair.firstIndex(of: "=") else { continue }
            let rawKey = String(pair[..<eqIdx])
            let rawVal = String(pair[pair.index(after: eqIdx)...])
            let key = (rawKey.removingPercentEncoding ?? rawKey).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = (rawVal.removingPercentEncoding ?? rawVal).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !val.isEmpty else { continue }
            setHeader(key, value: val, in: &headers)
        }
        return (target, headers)
    }

    private static func mergeHeaders(base: [String: String], override: [String: String]) -> [String: String] {
        var result = base
        for (key, value) in override {
            setHeader(key, value: value, in: &result)
        }
        return result
    }

    private static func setHeader(_ key: String, value: String, in dict: inout [String: String]) {
        if let existingKey = dict.keys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
            dict.removeValue(forKey: existingKey)
        }
        dict[key] = value
    }

    private static func extractExplicitScheme(from raw: String) -> String? {
        guard let range = raw.range(of: "://") else { return nil }
        let prefix = String(raw[..<range.lowerBound])
        guard !prefix.isEmpty,
              let first = prefix.unicodeScalars.first,
              CharacterSet.letters.contains(first) else {
            return nil
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "+.-"))
        guard prefix.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return nil
        }
        return prefix
    }

    private static func resolveFileSchemeURL(_ raw: String) -> URL {
        if let parsed = URL(string: raw), parsed.isFileURL {
            return parsed.standardizedFileURL
        }
        let withoutScheme = String(raw.dropFirst("file://".count))
        let decoded = withoutScheme.removingPercentEncoding ?? withoutScheme
        return URL(fileURLWithPath: decoded).standardizedFileURL
    }

    /// Percent-encodes raw spaces, CJK, and unsafe ASCII bytes while preserving valid `%XX` sequences and URL structure.
    static func normalizeRemoteURLString(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        var out = String()
        out.reserveCapacity(bytes.count)

        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x25, i + 2 < bytes.count, isHexDigit(bytes[i + 1]), isHexDigit(bytes[i + 2]) {
                out.append(Character(UnicodeScalar(b)))
                out.append(Character(UnicodeScalar(bytes[i + 1])))
                out.append(Character(UnicodeScalar(bytes[i + 2])))
                i += 3
                continue
            }
            if isAllowedRawURLByte(b) {
                out.append(Character(UnicodeScalar(b)))
            } else {
                out.append(String(format: "%%%02X", b))
            }
            i += 1
        }
        return out
    }

    private static func isHexDigit(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }

    private static func isAllowedRawURLByte(_ b: UInt8) -> Bool {
        if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
            return true
        }
        switch b {
        case 0x2D, 0x2E, 0x5F, 0x7E, // - . _ ~
             0x3A, 0x2F, 0x3F, 0x23, 0x5B, 0x5D, 0x40, // : / ? # [ ] @
             0x21, 0x24, 0x26, 0x27, 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x3B, 0x3D: // ! $ & ' ( ) * + , ; =
            return true
        default:
            return false
        }
    }

    private static func canonicalFilePath(for url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
