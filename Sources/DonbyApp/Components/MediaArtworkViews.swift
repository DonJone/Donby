import SwiftUI
import AppKit
import AVFoundation
import DonbyCore
import DonbyNetwork
import DonbyKernelC

public extension Notification.Name {
    static let donbyLibraryCoverDidUpdate = Notification.Name("com.don.Donby.libraryCoverDidUpdate")
}

// MARK: - High-Resolution Media Artwork View (Real Bundled Posters + Live Emby Server Artwork)
public struct MediaArtworkView: View {
    @Environment(\.colorScheme) private var colorScheme
    public let server: EmbyServerConfig?
    public let item: EmbyItem
    public var kind: EmbyImageKind = .primary
    public var maxWidth: Int = 600
    public var alignment: Alignment = .center
    public var priority: Operation.QueuePriority = .high

    @State private var loadedImage: CGImage? = nil
    @State private var loadedKey: String = ""

    public init(
        server: EmbyServerConfig?,
        item: EmbyItem,
        kind: EmbyImageKind = .primary,
        maxWidth: Int = 600,
        alignment: Alignment = .center,
        priority: Operation.QueuePriority = .high
    ) {
        self.server = server; self.item = item; self.kind = kind
        self.maxWidth = maxWidth; self.alignment = alignment; self.priority = priority
    }

    nonisolated public static func resolvedTargetPixelSize(kind: EmbyImageKind, maxWidth: Int) -> Int {
        if kind == .backdrop && maxWidth >= 2400 {
            return maxWidth
        }
        if kind == .backdrop && maxWidth >= 1200 {
            return min(max(maxWidth, 1920), 2200)
        }
        if kind == .primary && maxWidth > 0 && maxWidth <= 480 {
            return min(max(Int(Double(maxWidth) * 1.45), 360), 720)
        }
        if maxWidth > 0 {
            return min(max(maxWidth, 280), 1200)
        }
        return 480
    }

    nonisolated public static func candidateURLs(server: EmbyServerConfig?, item: EmbyItem, kind: EmbyImageKind, maxWidth: Int) -> [URL] {
        var urls: [URL] = []

        func appendDirectItemURL(_ raw: String?) {
            guard let raw, !raw.isEmpty, let u = URL(string: raw), !urls.contains(u) else { return }
            urls.append(u)
        }

        switch kind {
        case .primary:
            appendDirectItemURL(item.uhdPosterURL)
            appendDirectItemURL(item.uhdThumbURL)
            appendDirectItemURL(item.uhdBackdropURL)
        case .backdrop:
            appendDirectItemURL(item.uhdBackdropURL)
            appendDirectItemURL(item.uhdThumbURL)
            appendDirectItemURL(item.uhdPosterURL)
        case .thumb:
            appendDirectItemURL(item.uhdThumbURL)
            appendDirectItemURL(item.uhdBackdropURL)
            appendDirectItemURL(item.uhdPosterURL)
        case .logo:
            appendDirectItemURL(item.uhdLogoURL)
        }

        guard let server, !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return urls
        }
        if kind == .backdrop {
            // For backdrops, prioritize series fanart for episodes before low-res thumbnails
            if item.isEpisode {
                if let sId = item.seriesId,
                   let sBackdrop = EmbyClient.shared.imageURL(server: server, itemId: sId, kind: .backdrop, maxWidth: maxWidth),
                   !urls.contains(sBackdrop) {
                    urls.append(sBackdrop)
                }
                if let pId = item.parentBackdropItemId,
                   let pBackdrop = EmbyClient.shared.imageURL(server: server, itemId: pId, kind: .backdrop, maxWidth: maxWidth),
                   !urls.contains(pBackdrop) {
                    urls.append(pBackdrop)
                }
            }
            if let primary = EmbyClient.shared.imageURL(server: server, item: item, kind: .backdrop, maxWidth: maxWidth), !urls.contains(primary) {
                urls.append(primary)
            }
            if let direct = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: .backdrop, maxWidth: maxWidth), !urls.contains(direct) {
                urls.append(direct)
            }
            if item.isEpisode {
                if let thumb = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: .thumb, maxWidth: maxWidth), !urls.contains(thumb) {
                    urls.append(thumb)
                }
            }
            if (item.backdropImageTags ?? []).isEmpty,
               item.imageTags?["Primary"] != nil,
               (item.isFolder == true || (item.primaryImageAspectRatio ?? 0) >= 1.2) {
                if let pUrl = EmbyClient.shared.imageURL(server: server, item: item, kind: .primary, maxWidth: maxWidth), !urls.contains(pUrl) {
                    urls.append(pUrl)
                }
            }
            return urls
        }

        // Prioritize tagged primary URL first because it is CDN-cached and fastest on Emby/Jellyfin
        if let primary = EmbyClient.shared.imageURL(server: server, item: item, kind: kind, maxWidth: maxWidth), !urls.contains(primary) {
            urls.append(primary)
        }
        if let direct = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: kind, maxWidth: maxWidth), !urls.contains(direct) {
            urls.append(direct)
        }
        if item.isEpisode {
            if let thumb = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: .thumb, maxWidth: maxWidth), !urls.contains(thumb) {
                urls.append(thumb)
            }
            if let sId = item.seriesId {
                if let sBackdrop = EmbyClient.shared.imageURL(server: server, itemId: sId, kind: .backdrop, maxWidth: maxWidth), !urls.contains(sBackdrop) {
                    urls.append(sBackdrop)
                }
                if let sPrimary = EmbyClient.shared.imageURL(server: server, itemId: sId, kind: .primary, maxWidth: maxWidth), !urls.contains(sPrimary) {
                    urls.append(sPrimary)
                }
            }
        } else if item.isFolder == true || item.type == "CollectionFolder" {
            if let thumb = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: .thumb, maxWidth: maxWidth), !urls.contains(thumb) {
                urls.append(thumb)
            }
            if let backdrop = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: .backdrop, maxWidth: maxWidth), !urls.contains(backdrop) {
                urls.append(backdrop)
            }
        }
        return urls
    }

    nonisolated static func fnv1a64(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    /// Host-agnostic path+query fingerprint for direct UHD/external artwork URLs.
    /// Switching CDN lines (host/port change, same `/img/...` path+query) keeps the same cache key,
    /// while any server-side cover URL update (e.g. team custom cover or versioned hash) busts stale cache immediately.
    nonisolated public static func directURLPathFingerprint(for item: EmbyItem, kind: EmbyImageKind) -> String? {
        let raw: String? = switch kind {
        case .primary: item.uhdPosterURL ?? item.uhdThumbURL ?? item.uhdBackdropURL
        case .backdrop: item.uhdBackdropURL ?? item.uhdThumbURL ?? item.uhdPosterURL
        case .thumb: item.uhdThumbURL ?? item.uhdBackdropURL ?? item.uhdPosterURL
        case .logo: item.uhdLogoURL
        }
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let normalizedPathAndQuery: String
        if let comps = URLComponents(string: trimmed) {
            let path = comps.percentEncodedPath.isEmpty ? trimmed : comps.percentEncodedPath
            if let q = comps.percentEncodedQuery, !q.isEmpty {
                normalizedPathAndQuery = "\(path)?\(q)"
            } else {
                normalizedPathAndQuery = path
            }
        } else {
            normalizedPathAndQuery = trimmed
        }
        return String(format: "%016llx", fnv1a64(normalizedPathAndQuery.utf8))
    }

    nonisolated public static func cacheKeys(for item: EmbyItem, kind: EmbyImageKind) -> [String] {
        let srvPrefix = (item.serverId?.isEmpty == false) ? "\(item.serverId!)_" : ""
        let urlSuffix = directURLPathFingerprint(for: item, kind: kind).map { "_u\($0)" } ?? ""
        let primaryKey = "\(srvPrefix)item_\(item.id)_\(kind.rawValue)\(urlSuffix)"
        if kind == .backdrop {
            var keys = [primaryKey]
            if item.isEpisode, let sId = item.seriesId {
                keys.append("\(srvPrefix)series_\(sId)_backdrop")
            }
            if (item.backdropImageTags ?? []).isEmpty,
               item.imageTags?["Primary"] != nil,
               (item.isFolder == true || (item.primaryImageAspectRatio ?? 0) >= 1.2) {
                keys.append("\(srvPrefix)item_\(item.id)_primary\(urlSuffix)")
            }
            return keys
        }
        return [primaryKey]
    }

    nonisolated public static func cachedCGImageInMemory(item: EmbyItem, kind: EmbyImageKind, maxWidth: Int) -> CGImage? {
        let targetPixelSize = resolvedTargetPixelSize(kind: kind, maxWidth: maxWidth)
        for key in cacheKeys(for: item, kind: kind) {
            if let cached = ArtworkImageCache.shared.cgImageFromMemory(for: key, maxPixelSize: targetPixelSize) {
                return cached
            }
        }
        return nil
    }

    nonisolated public static func loadOrFetchCGImage(
        server: EmbyServerConfig?,
        item: EmbyItem,
        kind: EmbyImageKind,
        maxWidth: Int,
        priority: Operation.QueuePriority = .normal
    ) async -> CGImage? {
        if let mem = cachedCGImageInMemory(item: item, kind: kind, maxWidth: maxWidth) {
            return mem
        }
        let targetPixelSize = resolvedTargetPixelSize(kind: kind, maxWidth: maxWidth)
        let checkKeys = cacheKeys(for: item, kind: kind)
        let primaryKey = checkKeys[0]
        let bucket = targetPixelSize >= 2400 ? "uhd" : (targetPixelSize > 900 ? "full" : "thumb")
        let coalesceKey = "\(primaryKey)#\(bucket)|\(server?.activeBaseURL ?? "")"

        return await ArtworkDownloadManager.shared.cgLoadCoordinator.load(key: coalesceKey, priority: priority) { escalator in
            if let mem = cachedCGImageInMemory(item: item, kind: kind, maxWidth: maxWidth) {
                return mem
            }
            if let diskImg = await ArtworkImageCache.shared.cgImageFromDiskBatchAsync(
                forKeys: checkKeys,
                maxPixelSize: targetPixelSize,
                priority: priority,
                escalator: escalator
            ) {
                return diskImg
            }

            let urls = candidateURLs(server: server, item: item, kind: kind, maxWidth: maxWidth)
            for url in urls {
                if Task.isCancelled { return nil }
                if url.isFileURL {
                    if let data = try? Data(contentsOf: url), data.count > 128 {
                        var aliases = [url.absoluteString]
                        if kind == .backdrop, item.isEpisode, let sId = item.seriesId {
                            aliases.append("series_\(sId)_backdrop")
                        }
                        if let decoded = await ArtworkImageCache.shared.storeRawDataCGAsync(
                            data,
                            for: primaryKey,
                            maxPixelSize: targetPixelSize,
                            aliases: aliases,
                            priority: priority,
                            escalator: escalator
                        ) {
                            return decoded
                        }
                    }
                    continue
                }
                let isHTTP = (url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https")
                guard isHTTP else { continue }
                let hasServerHost = (server?.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                let isDirectExternalURL = (
                    url.absoluteString == item.uhdPosterURL ||
                    url.absoluteString == item.uhdBackdropURL ||
                    url.absoluteString == item.uhdThumbURL ||
                    url.absoluteString == item.uhdLogoURL
                )
                guard hasServerHost || isDirectExternalURL else { continue }
                if ArtworkDownloadManager.shared.isNegativelyCached(url) { continue }
                do {
                    let req = EmbyClient.shared.makeImageRequest(url: url, server: server)
                    let (data, resp) = try await ArtworkDownloadManager.shared.download(for: req, priority: priority, escalator: escalator)
                    if Task.isCancelled { return nil }
                    if let http = resp as? HTTPURLResponse {
                        if http.statusCode == 404 || http.statusCode == 410 {
                            ArtworkDownloadManager.shared.recordNegativeMiss(url)
                            continue
                        }
                        guard (200...299).contains(http.statusCode), data.count > 128 else { continue }
                        if item.isFolder == true || item.type == "CollectionFolder" {
                            let valKey = "\(primaryKey)#\(url.path)\(url.query.map { "?\($0)" } ?? "")"
                            HomeArtworkPrewarmer.shared.recordLibraryCoverValidator(
                                key: valKey,
                                etag: http.value(forHTTPHeaderField: "ETag"),
                                lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                                data: data
                            )
                        }
                        var aliases = [url.absoluteString]
                        if kind == .backdrop, item.isEpisode, let sId = item.seriesId {
                            aliases.append("series_\(sId)_backdrop")
                        }
                        if let decoded = await ArtworkImageCache.shared.storeRawDataCGAsync(
                            data,
                            for: primaryKey,
                            maxPixelSize: targetPixelSize,
                            aliases: aliases,
                            priority: priority,
                            escalator: escalator
                        ) {
                            return decoded
                        }
                    }
                } catch {
                    continue
                }
            }
            return nil
        }
    }

    private var currentLoadKey: String {
        let directURL: String = switch kind {
        case .primary: item.uhdPosterURL ?? item.uhdThumbURL ?? ""
        case .backdrop: item.uhdBackdropURL ?? item.uhdThumbURL ?? item.uhdPosterURL ?? ""
        case .thumb: item.uhdThumbURL ?? item.uhdBackdropURL ?? item.uhdPosterURL ?? ""
        case .logo: item.uhdLogoURL ?? ""
        }
        return "\(server?.activeBaseURL ?? "")|\(item.id)|\(kind.rawValue)|\(directURL)"
    }

    public var body: some View {
        let isLight = (colorScheme == .light)
        Group {
            if let img = resolvedImage {
                Color.clear
                    .overlay(alignment: alignment) {
                        Image(decorative: img, scale: 2.0)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
            } else {
                ZStack {
                    isLight
                        ? Color(red: 0.91, green: 0.92, blue: 0.94)
                        : Color(red: 0.10, green: 0.11, blue: 0.14)
                    Image(systemName: "film")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(isLight ? Color.black.opacity(0.22) : Color.white.opacity(0.24))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .task(id: currentLoadKey) {
            let taskKey = currentLoadKey
            if resolvedImage != nil {
                return
            }
            if let img = await Self.loadOrFetchCGImage(server: server, item: item, kind: kind, maxWidth: maxWidth, priority: priority),
               !Task.isCancelled {
                await MainActor.run {
                    self.loadedImage = img
                    self.loadedKey = taskKey
                }
            }
        }
    }

    private var resolvedImage: CGImage? {
        if let loadedImage, loadedKey == currentLoadKey { return loadedImage }
        return Self.cachedCGImageInMemory(item: item, kind: kind, maxWidth: maxWidth)
    }
}

// MARK: - Watch Record Poster & Video Frame Thumbnail View
public struct RecordArtworkThumbnailView: View {
    public let record: WatchRecordItem
    public let server: EmbyServerConfig?
    public let isLightMode: Bool
    public var width: CGFloat = 78
    public var height: CGFloat = 114

    @State private var thumbnail: NSImage? = nil
    @State private var loadedKey: String = ""

    public init(
        record: WatchRecordItem,
        server: EmbyServerConfig?,
        isLightMode: Bool = false,
        width: CGFloat = 78,
        height: CGFloat = 114
    ) {
        self.record = record
        self.server = server
        self.isLightMode = isLightMode
        self.width = width
        self.height = height
    }

    private var cacheKey: String {
        "record_thumb_\(record.id)_\(record.posterURL ?? "")"
    }

    public var body: some View {
        ZStack {
            if let img = resolvedThumbnail {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } else {
                (isLightMode ? Color(red: 0.91, green: 0.92, blue: 0.94) : Color(red: 0.10, green: 0.11, blue: 0.14))
                    .frame(width: width, height: height)

                VStack(spacing: 5) {
                    Image(systemName: (record.sourceType == "Local" || record.sourceType == "本地文件") ? "play.rectangle.fill" : "film")
                        .font(.system(size: 22))
                        .foregroundStyle(isLightMode ? Color.black.opacity(0.28) : Color.white.opacity(0.35))
                    Text(record.sourceType)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(isLightMode ? Color.black.opacity(0.40) : Color.white.opacity(0.40))
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.65)
        )
        .shadow(color: Color.black.opacity(0.24), radius: 5, y: 2)
        .task(id: currentLoadKey) {
            await loadThumbnail(forKey: currentLoadKey)
        }
    }

    private var currentLoadKey: String {
        "\(record.id)|\(record.posterURL ?? "")"
    }

    private var resolvedThumbnail: NSImage? {
        if let thumbnail, loadedKey == currentLoadKey { return thumbnail }
        return ArtworkImageCache.shared.imageFromMemoryFirst(keys: candidateCacheKeys)
    }

    private var candidateCacheKeys: [String] {
        var keys: [String] = [cacheKey]
        if let pKey = record.posterKey { keys.append(pKey) }
        if let stream = record.streamURLString { keys.append("local_frame_\(stream)") }
        if let urlStr = record.posterURL { keys.append(urlStr) }
        if let embyId = record.embyItemId {
            keys.append(contentsOf: ["item_\(embyId)_primary", "item_\(embyId)_thumb", "emby_\(embyId)"])
        }
        return keys
    }

    private func loadThumbnail(forKey taskKey: String) async {
        if let cached = resolvedThumbnail {
            self.thumbnail = cached
            self.loadedKey = taskKey
            return
        }
        for key in candidateCacheKeys {
            if Task.isCancelled { return }
            if let diskImg = await ArtworkImageCache.shared.imageFromDiskAsync(for: key, maxPixelSize: 400) {
                if !Task.isCancelled {
                    await MainActor.run {
                        self.thumbnail = diskImg
                        self.loadedKey = taskKey
                    }
                }
                return
            }
        }

        // 1. Try remote posterURL string
        if let urlStr = record.posterURL, let url = URL(string: urlStr) {
            if let img = await fetchImage(url: url) {
                var aliases = [cacheKey, "record_\(record.id)"]
                if let embyId = record.embyItemId {
                    aliases.append("item_\(embyId)_primary")
                }
                ArtworkImageCache.shared.aliasKeys(aliases, to: url.absoluteString)
                if !Task.isCancelled {
                    self.thumbnail = img
                    self.loadedKey = taskKey
                }
                return
            }
        }

        // 2. Try Emby item ID with server
        if let itemId = record.embyItemId, let server, !server.host.isEmpty {
            if let url = EmbyClient.shared.imageURL(server: server, itemId: itemId, kind: .primary, maxWidth: 300) {
                if let img = await fetchImage(url: url) {
                    ArtworkImageCache.shared.aliasKeys([cacheKey, "item_\(itemId)_primary"], to: url.absoluteString)
                    if !Task.isCancelled {
                        self.thumbnail = img
                        self.loadedKey = taskKey
                    }
                    return
                }
            }
        }

        // 3. Try local video file frame extraction via AVAssetImageGenerator
        if let streamStr = record.streamURLString {
            let fileURL: URL? = {
                if let u = URL(string: streamStr), u.isFileURL { return u }
                if streamStr.hasPrefix("/") && FileManager.default.fileExists(atPath: streamStr) {
                    return URL(fileURLWithPath: streamStr)
                }
                return nil
            }()
            if let fileURL, let img = await extractLocalThumbnail(fileURL: fileURL) {
                ArtworkImageCache.shared.store(img, for: cacheKey, aliases: ["local_frame_\(streamStr)"])
                if !Task.isCancelled {
                    self.thumbnail = img
                    self.loadedKey = taskKey
                }
                return
            }
        }
    }

    private func fetchImage(url: URL) async -> NSImage? {
        if let cached = ArtworkImageCache.shared.imageFromMemory(for: url.absoluteString) {
            return cached
        }
        if let disk = await ArtworkImageCache.shared.imageFromDiskAsync(for: url.absoluteString, maxPixelSize: 400) {
            return disk
        }
        do {
            let req = server.map { EmbyClient.shared.makeImageRequest(url: url, server: $0) } ?? URLRequest(url: url)
            let (data, resp) = try await ArtworkDownloadManager.shared.download(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let img = await ArtworkImageCache.shared.storeRawDataAsync(data, for: url.absoluteString, maxPixelSize: 400) {
                return img
            }
        } catch {}
        return nil
    }

    private func extractLocalThumbnail(fileURL: URL) async -> NSImage? {
        let path = fileURL.path
        let pos = record.positionSeconds > 0 ? record.positionSeconds : 0.0

        // 1. Native FFmpeg video frame extractor: supports MKV, MP4, MOV, TS, WebM etc.
        // First tries stop frame (record.positionSeconds), then first keyframe (0.0s)
        let extracted: NSImage? = await Task.detached(priority: .utility) {
            let unmanaged = dk_extract_video_thumbnail(path, pos) ?? (pos > 0.1 ? dk_extract_video_thumbnail(path, 0.0) : nil)
            guard let unmanaged else { return nil }
            let cgImg = unmanaged.takeRetainedValue()
            return NSImage(cgImage: cgImg, size: NSSize(width: cgImg.width, height: cgImg.height))
        }.value
        if let extracted {
            return extracted
        }

        // 2. Fallback to AVAssetImageGenerator for native Apple formats
        let asset = AVURLAsset(url: fileURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 320, height: 480)
        let fallbackPos = max(1.0, min(record.positionSeconds, 120.0))
        let time = CMTime(seconds: fallbackPos, preferredTimescale: 600)
        do {
            let (cgImage, _) = try await generator.image(at: time)
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        } catch {
            return nil
        }
    }
}

// MARK: - ClearLogo with Fallback Typography Header
public struct ClearLogoHeaderView: View {
    public let server: EmbyServerConfig?
    public let item: EmbyItem
    public let isLightMode: Bool
    public let showTitle: String
    public let subtitle: String

    @State private var logoImage: NSImage? = nil
    @State private var loadedLogoKey: String = ""

    public init(
        server: EmbyServerConfig?,
        item: EmbyItem,
        isLightMode: Bool,
        showTitle: String,
        subtitle: String
    ) {
        self.server = server
        self.item = item
        self.isLightMode = isLightMode
        self.showTitle = showTitle
        self.subtitle = subtitle
    }

    private var candidateLogoURLs: [URL] {
        var urls: [URL] = []
        if let raw = item.uhdLogoURL, !raw.isEmpty, let u = URL(string: raw) {
            urls.append(u)
        }
        guard let server, !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return urls }
        if item.isEpisode {
            if let sId = item.seriesId,
               let sLogo = EmbyClient.shared.imageURL(server: server, itemId: sId, kind: .logo, maxWidth: 800) {
                urls.append(sLogo)
            }
            if let direct = EmbyClient.shared.imageURL(server: server, item: item, kind: .logo, maxWidth: 800), !urls.contains(direct) {
                urls.append(direct)
            }
            if let directId = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: .logo, maxWidth: 800), !urls.contains(directId) {
                urls.append(directId)
            }
        } else {
            if let direct = EmbyClient.shared.imageURL(server: server, item: item, kind: .logo, maxWidth: 800) {
                urls.append(direct)
            }
            if let directId = EmbyClient.shared.imageURL(server: server, itemId: item.id, kind: .logo, maxWidth: 800), !urls.contains(directId) {
                urls.append(directId)
            }
            if let sId = item.seriesId,
               let sLogo = EmbyClient.shared.imageURL(server: server, itemId: sId, kind: .logo, maxWidth: 800), !urls.contains(sLogo) {
                urls.append(sLogo)
            }
        }
        return urls
    }

    private var logoCacheKey: String {
        let primaryTargetId = item.isEpisode ? (item.seriesId ?? item.id) : item.id
        return "logo_\(primaryTargetId)"
    }

    private var logoTaskKey: String {
        "\(server?.activeBaseURL ?? "")|\(item.id)|\(item.seriesId ?? "")"
    }

    private var resolvedLogoImage: NSImage? {
        if let logoImage, loadedLogoKey == logoTaskKey { return logoImage }
        return ArtworkImageCache.shared.imageFromMemory(for: logoCacheKey)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let img = resolvedLogoImage {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 380, maxHeight: 86, alignment: .leading)
                    .shadow(color: Color.black.opacity(isLightMode ? 0.18 : 0.48), radius: 5, y: 2)
                if item.isEpisode && !subtitle.isEmpty && subtitle != showTitle {
                    Text(subtitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                        .lineLimit(1)
                }
            } else {
                Text(showTitle)
                    .font(.system(size: item.isEpisode ? 32 : 38, weight: .heavy, design: .rounded))
                    .foregroundStyle(DonbyGlassPalette.primaryText(isLight: isLightMode))
                    .shadow(color: Color.black.opacity(isLightMode ? 0.08 : 0.45), radius: 2, y: 1)
                    .lineLimit(2)
                if !subtitle.isEmpty && subtitle != showTitle {
                    Text(subtitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(DonbyGlassPalette.secondaryText(isLight: isLightMode))
                        .lineLimit(1)
                }
            }
        }
        .task(id: logoTaskKey) {
            let currentTaskKey = logoTaskKey
            let cacheKey = logoCacheKey
            if let cached = ArtworkImageCache.shared.imageFromMemory(for: cacheKey) {
                self.logoImage = cached
                self.loadedLogoKey = currentTaskKey
                return
            }
            if let disk = await ArtworkImageCache.shared.imageFromDiskAsync(for: cacheKey, maxPixelSize: 800) {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.logoImage = disk
                    self.loadedLogoKey = currentTaskKey
                }
                return
            }

            for url in candidateLogoURLs {
                if Task.isCancelled { return }
                if url.isFileURL {
                    if let data = try? Data(contentsOf: url), data.count > 100,
                       let decoded = await ArtworkImageCache.shared.storeRawDataAsync(data, for: cacheKey, maxPixelSize: 800) {
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            self.logoImage = decoded
                            self.loadedLogoKey = currentTaskKey
                        }
                        return
                    }
                    continue
                }
                do {
                    let req = server.map { EmbyClient.shared.makeImageRequest(url: url, server: $0) } ?? URLRequest(url: url)
                    let (data, resp) = try await ArtworkDownloadManager.shared.download(for: req)
                    if Task.isCancelled { return }
                    if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                       data.count > 100,
                       let decoded = await ArtworkImageCache.shared.storeRawDataAsync(data, for: cacheKey, maxPixelSize: 800) {
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            self.logoImage = decoded
                            self.loadedLogoKey = currentTaskKey
                        }
                        return
                    }
                } catch {
                    continue
                }
            }
        }
    }
}
