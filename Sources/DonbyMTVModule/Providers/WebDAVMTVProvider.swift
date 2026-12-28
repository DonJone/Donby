import Foundation
import DonbyCore

// MARK: - WebDAV / Alist (OpenList) Models

public struct WebDAVResourceEntry: Equatable, Hashable, Sendable {
    public let href: String
    public let resolvedURL: URL
    public let displayName: String
    public let isCollection: Bool
    public let contentLength: Int64?
    public let contentType: String?
    public let lastModified: String?

    public init(
        href: String,
        resolvedURL: URL,
        displayName: String,
        isCollection: Bool,
        contentLength: Int64? = nil,
        contentType: String? = nil,
        lastModified: String? = nil
    ) {
        self.href = href
        self.resolvedURL = resolvedURL
        self.displayName = displayName
        self.isCollection = isCollection
        self.contentLength = contentLength
        self.contentType = contentType
        self.lastModified = lastModified
    }
}

public enum WebDAVProviderError: LocalizedError, Equatable, Sendable {
    case invalidBaseURL(String)
    case missingCredentials(String)
    case httpStatus(Int)
    case invalidXMLResponse

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let raw):
            return "Invalid WebDAV base URL: \(PlaybackDiagnosticsRedactor.redact(raw))"
        case .missingCredentials(let name):
            return "Missing WebDAV credentials for account: \(name)"
        case .httpStatus(let code):
            return "WebDAV PROPFIND HTTP error: \(code)"
        case .invalidXMLResponse:
            return "Invalid WebDAV PROPFIND XML response"
        }
    }
}

public struct WebDAVMediaClassification: Equatable, Sendable {
    public let contentKind: MTVContentKind
    public let isAudioOnly: Bool
    public let isBlurayISO: Bool
    public let qualityBadge: String?
    public let codecBadge: String?
}

// MARK: - WebDAV / Alist Provider

public final class WebDAVMTVProvider: DonbyMTVSourceCatalogProvider, @unchecked Sendable {
    public typealias DataFetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8"?>
    <D:propfind xmlns:D="DAV:">
      <D:prop>
        <D:displayname/>
        <D:resourcetype/>
        <D:getcontentlength/>
        <D:getcontenttype/>
        <D:getlastmodified/>
      </D:prop>
    </D:propfind>
    """.utf8)

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "mov", "m4v", "ts", "m2ts", "webm", "avi", "flv"
    ]
    private static let losslessAudioExtensions: Set<String> = [
        "flac", "alac", "wav", "aiff", "aif", "dsf", "dff", "ape", "wv"
    ]
    private static let lossyAudioExtensions: Set<String> = [
        "m4a", "mp3", "aac", "ogg", "opus", "wma"
    ]
    private static let artworkNames: Set<String> = [
        "cover.jpg", "cover.jpeg", "cover.png", "folder.jpg", "folder.png", "poster.jpg", "poster.png"
    ]
    private static let concertKeywords: [String] = [
        "concert", "live", "tour", "unplugged", "budokan", "arena", "stadium",
        "bdmv", "remux", "演唱会", "巡演", "现场", "音乐会", "实况"
    ]

    public let sourceKind: MTVSourceKind = .webdav
    private let store: MTVExternalSourceStore
    private let fetcher: DataFetcher

    public init(
        store: MTVExternalSourceStore = .shared,
        session: URLSession = .shared
    ) {
        self.store = store
        self.fetcher = { request in
            try await session.data(for: request)
        }
    }

    public init(
        store: MTVExternalSourceStore,
        fetcher: @escaping DataFetcher
    ) {
        self.store = store
        self.fetcher = fetcher
    }

    // MARK: - Auth & URL Helpers

    public static func buildAuthHeaders(
        account: MTVWebDAVAccountConfig,
        secret: MTVExternalCredentialSecret?
    ) throws -> [String: String] {
        switch account.authMode {
        case .none:
            return [:]
        case .basic:
            guard let password = secret?.password, !password.isEmpty || !account.username.isEmpty else {
                throw WebDAVProviderError.missingCredentials(account.name)
            }
            let raw = "\(account.username):\(password)"
            let encoded = Data(raw.utf8).base64EncodedString()
            return ["Authorization": "Basic \(encoded)"]
        case .bearer:
            guard let token = secret?.bearerToken.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else {
                throw WebDAVProviderError.missingCredentials(account.name)
            }
            return ["Authorization": "Bearer \(token)"]
        }
    }

    public static func buildDirectoryURL(baseURL: String, subPath: String) -> URL? {
        let trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let root = URL(string: trimmedBase),
              let scheme = root.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              root.host?.isEmpty == false else {
            return nil
        }

        let cleanSub = subPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var combined = root
        if !cleanSub.isEmpty {
            for component in cleanSub.split(separator: "/").map(String.init) {
                combined.appendPathComponent(component, isDirectory: true)
            }
        }
        var urlString = combined.absoluteString
        if !urlString.hasSuffix("/") {
            urlString.append("/")
        }
        return URL(string: urlString)
    }

    // MARK: - PROPFIND (Depth: 1) & XMLParser

    public func propfind(
        url: URL,
        account: MTVWebDAVAccountConfig,
        secret: MTVExternalCredentialSecret?
    ) async throws -> [WebDAVResourceEntry] {
        let authHeaders = try Self.buildAuthHeaders(account: account, secret: secret)
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.timeoutInterval = 20
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.propfindBody
        for (key, value) in authHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await fetcher(request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            DonbyLogger.shared.log(
                "WebDAV PROPFIND failed HTTP \(http.statusCode) url=\(PlaybackDiagnosticsRedactor.redact(url.absoluteString))",
                level: .warning,
                subsystem: "MTV"
            )
            throw WebDAVProviderError.httpStatus(http.statusCode)
        }

        return try Self.parsePropfindResponse(data, requestURL: url)
    }

    public static func parsePropfindResponse(
        _ data: Data,
        requestURL: URL
    ) throws -> [WebDAVResourceEntry] {
        let delegate = PropfindXMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse() else {
            throw WebDAVProviderError.invalidXMLResponse
        }

        let requestNormalizedPath = normalizedComparablePath(requestURL.path)
        var results: [WebDAVResourceEntry] = []

        for raw in delegate.responses {
            let trimmedHref = raw.href.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedHref.isEmpty,
                  let resolved = resolveHref(trimmedHref, relativeTo: requestURL) else {
                continue
            }

            let entryPath = normalizedComparablePath(resolved.path)
            if entryPath == requestNormalizedPath {
                continue
            }

            let fallbackName = resolved.lastPathComponent
            let cleanName = raw.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = (cleanName?.isEmpty == false) ? cleanName! : fallbackName

            results.append(WebDAVResourceEntry(
                href: trimmedHref,
                resolvedURL: resolved,
                displayName: displayName,
                isCollection: raw.isCollection,
                contentLength: raw.contentLength,
                contentType: raw.contentType,
                lastModified: raw.lastModified
            ))
        }
        return results
    }

    // MARK: - Media Classification

    public static func classifyEntry(_ entry: WebDAVResourceEntry) -> WebDAVMediaClassification? {
        guard !entry.isCollection else { return nil }
        let ext = (entry.displayName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }

        if ext == "iso" {
            return WebDAVMediaClassification(
                contentKind: .concert,
                isAudioOnly: false,
                isBlurayISO: true,
                qualityBadge: "BD-ISO",
                codecBadge: "ISO"
            )
        }

        if videoExtensions.contains(ext) {
            let lowerAll = "\(entry.displayName) \(entry.resolvedURL.path)".lowercased()
            let largeConcertSize = (entry.contentLength ?? 0) >= 1_200_000_000
            let isConcert = largeConcertSize || concertKeywords.contains(where: { lowerAll.contains($0) })
            let qualityBadge: String?
            if lowerAll.contains("2160p") || lowerAll.contains("4k") || lowerAll.contains("uhd") {
                qualityBadge = "4K"
            } else if lowerAll.contains("1080p") || lowerAll.contains("bluray") || lowerAll.contains("remux") {
                qualityBadge = "1080P"
            } else {
                qualityBadge = isConcert ? "Live" : "MV"
            }
            return WebDAVMediaClassification(
                contentKind: isConcert ? .concert : .musicVideo,
                isAudioOnly: false,
                isBlurayISO: false,
                qualityBadge: qualityBadge,
                codecBadge: ext.uppercased()
            )
        }

        if losslessAudioExtensions.contains(ext) {
            let badge = (ext == "dsf" || ext == "dff") ? "DSD" : "Lossless"
            return WebDAVMediaClassification(
                contentKind: .audioTrack,
                isAudioOnly: true,
                isBlurayISO: false,
                qualityBadge: badge,
                codecBadge: ext.uppercased()
            )
        }

        if lossyAudioExtensions.contains(ext) {
            return WebDAVMediaClassification(
                contentKind: .audioTrack,
                isAudioOnly: true,
                isBlurayISO: false,
                qualityBadge: ext.uppercased(),
                codecBadge: ext.uppercased()
            )
        }

        return nil
    }

    // MARK: - DonbyMTVSourceCatalogProvider

    public func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        store.loadWebDAVAccounts()
            .filter(\.isEnabled)
            .map { account in
                let hostLabel = URL(string: account.baseURL)?.host ?? account.baseURL
                let hasSecret: Bool = {
                    switch account.authMode {
                    case .none:
                        return true
                    case .basic:
                        let secret = store.webDAVSecret(for: account.id)
                        return !account.username.isEmpty || (secret?.password.isEmpty == false)
                    case .bearer:
                        return store.webDAVSecret(for: account.id)?.bearerToken.isEmpty == false
                    }
                }()
                return MTVSourceDescriptor(
                    id: account.sourceId,
                    kind: .webdav,
                    displayName: account.name.isEmpty ? "WebDAV" : account.name,
                    subtitle: "\(hostLabel)\(account.rootPath)",
                    isAvailable: hasSecret
                )
            }
    }

    public func fetchPartitions(
        for source: MTVSourceDescriptor,
        host: MTVHostContextSnapshot
    ) async -> [MTVLibraryPartitionOption] {
        guard let account = store.webDAVAccount(forSourceId: source.id),
              let rootURL = Self.buildDirectoryURL(baseURL: account.baseURL, subPath: account.rootPath) else {
            return []
        }
        let secret = store.webDAVSecret(for: account.id)
        guard let entries = try? await propfind(url: rootURL, account: account, secret: secret) else {
            return []
        }

        return entries
            .filter(\.isCollection)
            .map { entry in
                let lowerName = entry.displayName.lowercased()
                let isConcert = Self.concertKeywords.contains(where: { lowerName.contains($0) })
                return MTVLibraryPartitionOption(
                    id: entry.resolvedURL.absoluteString,
                    sourceId: source.id,
                    title: entry.displayName,
                    subtitle: account.name,
                    isAutoMatchedConcert: isConcert
                )
            }
    }

    public func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        guard let account = store.webDAVAccount(forSourceId: source.id) else {
            return []
        }
        let secret = store.webDAVSecret(for: account.id)
        // Validate credentials before starting traversal.
        _ = try Self.buildAuthHeaders(account: account, secret: secret)

        let startURLs: [URL]
        if let selectedPartitionIds, !selectedPartitionIds.isEmpty {
            startURLs = selectedPartitionIds.compactMap(URL.init(string:))
        } else {
            guard let rootURL = Self.buildDirectoryURL(baseURL: account.baseURL, subPath: account.rootPath) else {
                throw WebDAVProviderError.invalidBaseURL(account.baseURL)
            }
            startURLs = [rootURL]
        }

        var collected: [MTVMediaItem] = []
        var visited: Set<String> = []
        var queue: [(url: URL, depth: Int)] = startURLs.map { ($0, 0) }

        while !queue.isEmpty && collected.count < 500 {
            let current = queue.removeFirst()
            let key = Self.normalizedComparablePath(current.url.path)
            guard visited.insert(key).inserted else { continue }

            let entries = try await propfind(url: current.url, account: account, secret: secret)
            let siblingArtworkURL = entries.first {
                !$0.isCollection && Self.artworkNames.contains($0.displayName.lowercased())
            }?.resolvedURL.absoluteString

            for entry in entries {
                if entry.isCollection {
                    if current.depth + 1 < account.maxScanDepth {
                        queue.append((entry.resolvedURL, current.depth + 1))
                    }
                    continue
                }
                guard let classification = Self.classifyEntry(entry) else { continue }
                collected.append(Self.makeMediaItem(
                    entry: entry,
                    classification: classification,
                    account: account,
                    siblingArtworkURL: siblingArtworkURL
                ))
            }
        }

        return collected
    }

    public func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        guard item.sourceKind == .webdav,
              let account = store.webDAVAccount(forSourceId: item.sourceId),
              let streamString = item.playbackHint.streamURLString,
              let streamURL = URL(string: streamString) else {
            return nil
        }

        let secret = store.webDAVSecret(for: account.id)
        let rawAuthHeaders = try Self.buildAuthHeaders(account: account, secret: secret)
        let originURL = URL(string: account.baseURL)
        // Strip Authorization if streamURL points to a different host than the WebDAV origin.
        let safeHeaders = ResolvedPlaybackResource.sanitizedHeaders(
            rawAuthHeaders,
            forTargetURL: streamURL,
            originURL: originURL
        )

        let ext = (streamURL.lastPathComponent as NSString).pathExtension.lowercased()
        let mediaSource = MediaSourceInfo(
            id: item.id,
            name: item.title,
            path: streamURL.absoluteString,
            sourceProtocol: "Http",
            container: ext.isEmpty ? nil : ext,
            supportsDirectPlay: true,
            supportsDirectStream: true,
            supportsTranscoding: false,
            isRemote: true,
            requiredHttpHeaders: safeHeaders.isEmpty ? nil : safeHeaders
        )

        let safeRoute = "webdav-turbo-direct|\(PlaybackDiagnosticsRedactor.redact(streamURL.absoluteString))"
        return ResolvedPlaybackResource(
            streamURL: streamURL,
            originStreamURL: streamURL,
            headers: safeHeaders,
            playSessionId: "webdav-\(UUID().uuidString)",
            mediaSource: mediaSource,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: safeRoute,
            cache302Enabled: true,
            defer302Probe: true
        )
    }

    // MARK: - Private Helpers

    private static func makeMediaItem(
        entry: WebDAVResourceEntry,
        classification: WebDAVMediaClassification,
        account: MTVWebDAVAccountConfig,
        siblingArtworkURL: String?
    ) -> MTVMediaItem {
        let stem = (entry.displayName as NSString).deletingPathExtension
        let parentFolder = entry.resolvedURL.deletingLastPathComponent().lastPathComponent
        let (artist, title) = parseArtistAndTitle(stem: stem, parentFolder: parentFolder, fallbackArtist: account.name)

        // Never store Authorization headers in MTVMediaItem.playbackHint; inject freshly from Vault during resolvePlayback.
        let hint = MTVPlaybackHint(
            streamURLString: entry.resolvedURL.absoluteString,
            headers: [:],
            localPath: nil,
            isAudioOnly: classification.isAudioOnly,
            isBlurayISO: classification.isBlurayISO
        )

        return MTVMediaItem(
            id: "\(account.sourceId):\(entry.resolvedURL.path)",
            sourceId: account.sourceId,
            sourceKind: .webdav,
            sourceName: account.name.isEmpty ? "WebDAV" : account.name,
            contentKind: classification.contentKind,
            title: title,
            artist: artist,
            album: parentFolder.isEmpty || parentFolder == "/" ? nil : parentFolder,
            artworkURL: siblingArtworkURL,
            qualityBadge: classification.qualityBadge,
            codecBadge: classification.codecBadge,
            playbackHint: hint
        )
    }

    private static func parseArtistAndTitle(
        stem: String,
        parentFolder: String,
        fallbackArtist: String
    ) -> (artist: String, title: String) {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sepRange = trimmed.range(of: " - ") {
            let left = String(trimmed[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(trimmed[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !left.isEmpty && !right.isEmpty {
                // Avoid treating leading track numbers like "01 - Song Name" as an artist name.
                if left.allSatisfy({ $0.isNumber || $0 == "." }) {
                    let artist = (!parentFolder.isEmpty && parentFolder != "/") ? parentFolder : fallbackArtist
                    return (artist, right)
                }
                return (left, right)
            }
        }
        let artist = (!parentFolder.isEmpty && parentFolder != "/") ? parentFolder : fallbackArtist
        return (artist, trimmed.isEmpty ? "Untitled" : trimmed)
    }

    private static func resolveHref(_ href: String, relativeTo requestURL: URL) -> URL? {
        if let absolute = URL(string: href), absolute.scheme != nil {
            return absolute
        }
        if let resolved = URL(string: href, relativeTo: requestURL)?.absoluteURL {
            return resolved
        }
        if let encoded = href.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let resolved = URL(string: encoded, relativeTo: requestURL)?.absoluteURL {
            return resolved
        }
        return nil
    }

    private static func normalizedComparablePath(_ rawPath: String) -> String {
        let decoded = rawPath.removingPercentEncoding ?? rawPath
        let trimmed = decoded.hasSuffix("/") && decoded.count > 1
            ? String(decoded.dropLast())
            : decoded
        return trimmed.isEmpty ? "/" : trimmed
    }

    // MARK: - XMLParser Delegate

    private struct RawPropfindResponse {
        var href: String = ""
        var displayName: String?
        var isCollection: Bool = false
        var contentLength: Int64?
        var contentType: String?
        var lastModified: String?
    }

    private final class PropfindXMLParserDelegate: NSObject, XMLParserDelegate {
        var responses: [RawPropfindResponse] = []
        private var currentResponse: RawPropfindResponse?
        private var elementStack: [String] = []
        private var currentText: String = ""
        private var inResourceType = false

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = localName(of: elementName)
            elementStack.append(local)
            currentText = ""

            switch local {
            case "response":
                currentResponse = RawPropfindResponse()
            case "resourcetype":
                inResourceType = true
            case "collection":
                if inResourceType {
                    currentResponse?.isCollection = true
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText.append(string)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = localName(of: elementName)
            let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

            switch local {
            case "href":
                if currentResponse?.href.isEmpty == true, !trimmed.isEmpty {
                    currentResponse?.href = trimmed
                }
            case "displayname":
                if !trimmed.isEmpty {
                    currentResponse?.displayName = trimmed
                }
            case "getcontentlength":
                if let length = Int64(trimmed) {
                    currentResponse?.contentLength = length
                }
            case "getcontenttype":
                if !trimmed.isEmpty {
                    currentResponse?.contentType = trimmed
                }
            case "getlastmodified":
                if !trimmed.isEmpty {
                    currentResponse?.lastModified = trimmed
                }
            case "resourcetype":
                inResourceType = false
            case "response":
                if let finished = currentResponse, !finished.href.isEmpty {
                    responses.append(finished)
                }
                currentResponse = nil
            default:
                break
            }

            if !elementStack.isEmpty {
                elementStack.removeLast()
            }
            currentText = ""
        }

        private func localName(of raw: String) -> String {
            if let colon = raw.lastIndex(of: ":") {
                return String(raw[raw.index(after: colon)...]).lowercased()
            }
            return raw.lowercased()
        }
    }
}
