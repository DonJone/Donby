import Foundation
import DonbyCore

/// Host-source adapter that scans local folders (`.mkv`, `.mp4`, `.mov`, `.ts`, `.m2ts`, `.webm`,
/// Blu-ray `.iso`, lossless/standard audio, and `.strm`) plus offline downloads off the main thread.
public struct LocalMTVSourceAdapter: DonbyMTVSourceCatalogProvider {
    public let sourceKind: MTVSourceKind = .local

    public static let sourceId = "local:host"
    public static let offlinePartitionId = "offline:downloads"

    public static let videoExtensions: Set<String> = ["mkv", "mp4", "mov", "ts", "m2ts", "webm"]
    public static let isoExtensions: Set<String> = ["iso"]
    public static let audioExtensions: Set<String> = [
        "flac", "alac", "wav", "aiff", "dsf", "dff", "m4a", "mp3", "aac", "ogg", "opus"
    ]
    public static let strmExtensions: Set<String> = ["strm"]

    public static let supportedExtensions: Set<String> = videoExtensions
        .union(isoExtensions)
        .union(audioExtensions)
        .union(strmExtensions)

    private static let concertKeywords: [String] = [
        "concert", "live", "tour", "unplugged", "festival", "bluray", "bdmv",
        "演唱会", "现场", "巡演", "歌会", "音乐会"
    ]

    public init() {}

    public func discoverSources(host: MTVHostContextSnapshot) async -> [MTVSourceDescriptor] {
        let hasContent = !host.localFolders.isEmpty || !host.offlineDownloads.isEmpty
        return [
            MTVSourceDescriptor(
                id: Self.sourceId,
                kind: .local,
                displayName: L10n.t("mtv.source.local", "本地与离线"),
                subtitle: L10n.f("mtv.source.local.count", "%@ 个目录", String(describing: host.localFolders.count)),
                serverId: nil,
                isAvailable: hasContent
            )
        ]
    }

    public func fetchPartitions(
        for source: MTVSourceDescriptor,
        host: MTVHostContextSnapshot
    ) async -> [MTVLibraryPartitionOption] {
        var options: [MTVLibraryPartitionOption] = host.localFolders.map { folder in
            MTVLibraryPartitionOption(
                id: folder.path,
                sourceId: source.id,
                title: folder.name,
                subtitle: folder.path,
                isAutoMatchedConcert: true
            )
        }
        if !host.offlineDownloads.isEmpty {
            options.append(
                MTVLibraryPartitionOption(
                    id: Self.offlinePartitionId,
                    sourceId: source.id,
                    title: L10n.t("mtv.source.offline", "离线缓存"),
                    subtitle: L10n.f("mtv.source.offline.count", "%@ 项", String(describing: host.offlineDownloads.count)),
                    isAutoMatchedConcert: true
                )
            )
        }
        return options
    }

    public func fetchItems(
        for source: MTVSourceDescriptor,
        selectedPartitionIds: Set<String>?,
        host: MTVHostContextSnapshot
    ) async throws -> [MTVMediaItem] {
        let hasExplicitSelection = selectedPartitionIds.map { !$0.isEmpty } ?? false
        let filterSet = selectedPartitionIds ?? []

        var folderTargets: [(name: String, path: String)] = []
        var seenPaths = Set<String>()

        for folder in host.localFolders {
            if !hasExplicitSelection || filterSet.contains(folder.path) {
                let norm = URL(fileURLWithPath: folder.path).standardizedFileURL.path
                if seenPaths.insert(norm).inserted {
                    folderTargets.append((folder.name, norm))
                }
            }
        }

        // Allow callers to pass extra directory paths directly via selectedPartitionIds.
        if hasExplicitSelection {
            for candidate in filterSet where candidate != Self.offlinePartitionId && candidate.hasPrefix("/") {
                let norm = URL(fileURLWithPath: candidate).standardizedFileURL.path
                if seenPaths.insert(norm).inserted {
                    let name = URL(fileURLWithPath: norm).lastPathComponent
                    folderTargets.append((name, norm))
                }
            }
        }

        let includeOffline = !hasExplicitSelection || filterSet.contains(Self.offlinePartitionId)
        let offlineItems = includeOffline ? host.offlineDownloads : []
        let sourceName = source.displayName
        let sourceId = source.id

        return await Task.detached(priority: .utility) {
            var results: [MTVMediaItem] = []
            var seenItemPaths = Set<String>()

            for target in folderTargets {
                let scanned = Self.scanFolder(
                    name: target.name,
                    path: target.path,
                    sourceId: sourceId,
                    sourceName: sourceName
                )
                for item in scanned {
                    let key = item.playbackHint.localPath ?? item.id
                    if seenItemPaths.insert(key).inserted {
                        results.append(item)
                    }
                }
            }

            for dl in offlineItems {
                let normPath = URL(fileURLWithPath: dl.localPath).standardizedFileURL.path
                guard seenItemPaths.insert(normPath).inserted else { continue }
                results.append(Self.mapOfflineSnapshot(dl, sourceId: sourceId, sourceName: sourceName))
            }

            return results
        }.value
    }

    public func resolvePlayback(
        for item: MTVMediaItem,
        host: MTVHostContextSnapshot
    ) async throws -> ResolvedPlaybackResource? {
        let hint = item.playbackHint

        if let rawURL = hint.streamURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawURL.isEmpty,
           let url = URL(string: rawURL),
           let scheme = url.scheme?.lowercased(),
           scheme != "file" {
            let mediaSource = MediaSourceInfo(
                id: item.id,
                name: item.title,
                path: rawURL,
                sourceProtocol: "Http",
                container: item.codecBadge?.lowercased(),
                supportsDirectPlay: true,
                supportsDirectStream: true,
                supportsTranscoding: false,
                isRemote: true,
                directStreamUrl: rawURL,
                requiredHttpHeaders: hint.headers.isEmpty ? nil : hint.headers
            )
            return ResolvedPlaybackResource(
                streamURL: url,
                originStreamURL: url,
                headers: hint.headers,
                playSessionId: "mtv-local-strm-\(UUID().uuidString.prefix(8))",
                mediaSource: mediaSource,
                subtitleURLs: [],
                isDirectStream: true,
                routeNote: "local-strm-remote"
            )
        }

        let resolvedPath: String? = {
            if let path = hint.localPath, !path.isEmpty { return path }
            if let rawURL = hint.streamURLString, let url = URL(string: rawURL), url.isFileURL {
                return url.path
            }
            return nil
        }()

        guard let localPath = resolvedPath, !localPath.isEmpty else {
            return nil
        }

        let fileURL = URL(fileURLWithPath: localPath).standardizedFileURL
        let ext = fileURL.pathExtension.lowercased()
        let mediaSource = MediaSourceInfo(
            id: item.id,
            name: item.title,
            path: fileURL.path,
            sourceProtocol: "File",
            container: ext.isEmpty ? nil : ext,
            supportsDirectPlay: true,
            supportsDirectStream: true,
            supportsTranscoding: false,
            isRemote: false,
            directStreamUrl: fileURL.absoluteString,
            requiredHttpHeaders: hint.headers.isEmpty ? nil : hint.headers
        )

        return ResolvedPlaybackResource(
            streamURL: fileURL,
            originStreamURL: fileURL,
            localOriginFileURL: fileURL,
            headers: hint.headers,
            playSessionId: "offline-mtv-\(UUID().uuidString.prefix(8))",
            mediaSource: mediaSource,
            subtitleURLs: [],
            isDirectStream: true,
            routeNote: hint.isBlurayISO ? "local-bluray-iso" : "local-file"
        )
    }

    // MARK: - Background Scanning Helpers

    private static func scanFolder(
        name folderName: String,
        path folderPath: String,
        sourceId: String,
        sourceName: String
    ) -> [MTVMediaItem] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folderPath, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let rootURL = URL(fileURLWithPath: folderPath, isDirectory: true)
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var items: [MTVMediaItem] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard values?.isRegularFile == true else { continue }
            let ext = fileURL.pathExtension.lowercased()
            guard supportedExtensions.contains(ext) else { continue }

            let stem = fileURL.deletingPathExtension().lastPathComponent
            let parentFolderName = fileURL.deletingLastPathComponent().lastPathComponent
            let fallbackArtist = parentFolderName.isEmpty ? folderName : parentFolderName
            let (artist, title) = parseArtistAndTitle(from: stem, fallbackArtist: fallbackArtist)

            if strmExtensions.contains(ext) {
                if let item = mapStrmFile(
                    fileURL: fileURL,
                    stem: stem,
                    artist: artist,
                    title: title,
                    modifiedAt: values?.contentModificationDate,
                    sourceId: sourceId,
                    sourceName: sourceName
                ) {
                    items.append(item)
                }
                continue
            }

            let isISO = isoExtensions.contains(ext)
            let isAudio = audioExtensions.contains(ext)
            let contentKind = classifyLocalKind(
                isISO: isISO,
                isAudio: isAudio,
                ext: ext,
                pathContext: "\(parentFolderName) \(stem)"
            )

            let badge: String? = isISO ? "ISO" : (ext == "dsf" || ext == "dff" ? "DSD" : (isAudio && ext == "flac" ? "LOSSLESS" : nil))
            items.append(
                MTVMediaItem(
                    id: "\(sourceId):\(fileURL.path)",
                    sourceId: sourceId,
                    sourceKind: .local,
                    sourceName: sourceName,
                    contentKind: contentKind,
                    title: title,
                    artist: artist,
                    album: parentFolderName.isEmpty ? nil : parentFolderName,
                    qualityBadge: badge,
                    codecBadge: ext.uppercased(),
                    playbackHint: MTVPlaybackHint(
                        localPath: fileURL.path,
                        isAudioOnly: isAudio,
                        isBlurayISO: isISO
                    ),
                    addedAt: values?.contentModificationDate
                )
            )
        }

        return items
    }

    private static func mapStrmFile(
        fileURL: URL,
        stem: String,
        artist: String,
        title: String,
        modifiedAt: Date?,
        sourceId: String,
        sourceName: String
    ) -> MTVMediaItem? {
        guard let resolved = try? StrmFileParser.resolve(fileURL: fileURL) else {
            return nil
        }

        let targetExt = resolved.targetURL.pathExtension.lowercased()
        let isISO = isoExtensions.contains(targetExt)
        let isAudio = audioExtensions.contains(targetExt)
        let contentKind = classifyLocalKind(
            isISO: isISO,
            isAudio: isAudio,
            ext: targetExt,
            pathContext: stem
        )

        let hint: MTVPlaybackHint
        if resolved.isRemote {
            hint = MTVPlaybackHint(
                streamURLString: resolved.targetURL.absoluteString,
                headers: resolved.headers,
                localPath: nil,
                isAudioOnly: isAudio,
                isBlurayISO: isISO
            )
        } else {
            hint = MTVPlaybackHint(
                streamURLString: nil,
                headers: resolved.headers,
                localPath: resolved.targetURL.path,
                isAudioOnly: isAudio,
                isBlurayISO: isISO
            )
        }

        return MTVMediaItem(
            id: "\(sourceId):\(fileURL.path)",
            sourceId: sourceId,
            sourceKind: .local,
            sourceName: sourceName,
            contentKind: contentKind,
            title: title,
            artist: artist,
            qualityBadge: "STRM",
            codecBadge: targetExt.isEmpty ? "STRM" : targetExt.uppercased(),
            playbackHint: hint,
            addedAt: modifiedAt
        )
    }

    private static func mapOfflineSnapshot(
        _ snapshot: MTVOfflineDownloadSnapshot,
        sourceId: String,
        sourceName: String
    ) -> MTVMediaItem {
        let ext = URL(fileURLWithPath: snapshot.localPath).pathExtension.lowercased()
        let isISO = isoExtensions.contains(ext)
        let isAudio = audioExtensions.contains(ext)
        let artist = snapshot.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? snapshot.seriesName!
            : L10n.t("mtv.source.offline", "离线缓存")
        let kind = classifyLocalKind(
            isISO: isISO,
            isAudio: isAudio,
            ext: ext,
            pathContext: "\(artist) \(snapshot.title)"
        )

        return MTVMediaItem(
            id: "\(sourceId):offline:\(snapshot.itemId)",
            sourceId: sourceId,
            sourceKind: .local,
            sourceName: sourceName,
            contentKind: kind,
            title: snapshot.title,
            artist: artist,
            durationSeconds: snapshot.durationSeconds,
            artworkURL: snapshot.artworkPath.map { URL(fileURLWithPath: $0).absoluteString },
            qualityBadge: isISO ? "ISO" : "OFFLINE",
            codecBadge: ext.isEmpty ? nil : ext.uppercased(),
            playbackHint: MTVPlaybackHint(
                localPath: snapshot.localPath,
                isAudioOnly: isAudio,
                isBlurayISO: isISO
            ),
            addedAt: snapshot.addedAt
        )
    }

    private static func classifyLocalKind(
        isISO: Bool,
        isAudio: Bool,
        ext: String,
        pathContext: String
    ) -> MTVContentKind {
        if isISO { return .concert }
        if isAudio { return .audioTrack }
        let lower = pathContext.lowercased()
        if concertKeywords.contains(where: { lower.contains($0) }) {
            return .concert
        }
        if ext == "m2ts" || ext == "ts" {
            return .concert
        }
        return .musicVideo
    }

    private static func parseArtistAndTitle(from stem: String, fallbackArtist: String) -> (artist: String, title: String) {
        let trimmed = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        for sep in [" - ", " – ", " — "] {
            if let range = trimmed.range(of: sep) {
                let left = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !left.isEmpty && !right.isEmpty {
                    return (left, right)
                }
            }
        }
        return (fallbackArtist, trimmed)
    }
}
