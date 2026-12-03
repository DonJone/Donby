import SwiftUI
import AppKit
import DonbyCore
import DonbyNetwork

public struct PersonAvatarView: View {
    @Environment(\.colorScheme) private var colorScheme
    public let server: EmbyServerConfig?
    public let person: EmbyPerson
    public var fallbackServers: [EmbyServerConfig] = []
    public var width: CGFloat = 78
    public var height: CGFloat = 100
    public var size: CGFloat = 70
    public var accentColor: Color = .primary
    public var refreshToken: Int = 0

    @State private var avatarImage: NSImage? = nil

    public init(
        server: EmbyServerConfig?,
        person: EmbyPerson,
        fallbackServers: [EmbyServerConfig] = [],
        width: CGFloat = 78,
        height: CGFloat = 100,
        size: CGFloat = 70,
        accentColor: Color = .primary,
        refreshToken: Int = 0
    ) {
        self.server = server
        self.person = person
        self.fallbackServers = fallbackServers
        self.width = width
        self.height = height
        self.size = size
        self.accentColor = accentColor
        self.refreshToken = refreshToken
    }

    private var cacheKey: String {
        "\(server?.activeBaseURL ?? "local")|person|\(person.id)|\(person.name)|\(person.primaryImageTag ?? "")|\(person.uhdImageURL ?? "")"
    }

    private var sharedNameCacheKey: String? {
        let norm = PersonNameNormalizer.normalize(person.name)
        return norm.isEmpty ? nil : "person_avatar_by_name|\(norm)"
    }

    private var taskKey: String {
        let fallbackSig = fallbackServers.map { $0.id.uuidString }.joined(separator: ",")
        return "\(cacheKey)|fb:\(fallbackSig)|r:\(refreshToken)"
    }

    private var hasExplicitPrimaryAvatarMetadata: Bool {
        let hasTag = !(person.primaryImageTag?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasDirect = !(person.uhdImageURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasTag || hasDirect
    }

    public var body: some View {
        let isLight = (colorScheme == .light)
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        ZStack {
            if let img = avatarImage {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height, alignment: .top)
                    .clipShape(shape)
            } else {
                if isLight {
                    shape
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.90, green: 0.91, blue: 0.93), Color(red: 0.85, green: 0.86, blue: 0.89)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(String(person.name.prefix(1)))
                        .font(.system(size: min(width, height) * 0.36, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(red: 0.40, green: 0.40, blue: 0.45))
                } else {
                    shape
                        .fill(
                            LinearGradient(
                                colors: [accentColor.opacity(0.34), Color(red: 0.16, green: 0.17, blue: 0.22)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(String(person.name.prefix(1)))
                        .font(.system(size: min(width, height) * 0.36, weight: .bold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }
        }
        .frame(width: width, height: height)
        .overlay(
            shape
                .strokeBorder(
                    isLight ? Color.black.opacity(0.08) : Color.white.opacity(0.08),
                    lineWidth: 0.5
                )
        )
        .shadow(color: Color.black.opacity(isLight ? 0.08 : 0.32), radius: isLight ? 5 : 8, y: isLight ? 2.5 : 4)
        .task(id: taskKey) {
            await loadAvatar()
        }
    }

    private func loadAvatar() async {
        let targetPx = Int(size * 3.5)

        // 1. Primary server cache hit (memory -> disk).
        if let cached = ArtworkImageCache.shared.imageFromMemory(for: cacheKey) {
            self.avatarImage = cached
            return
        }
        self.avatarImage = nil
        if let diskImg = await ArtworkImageCache.shared.imageFromDiskAsync(for: cacheKey, maxPixelSize: targetPx) {
            if !Task.isCancelled {
                await MainActor.run { self.avatarImage = diskImg }
            }
            return
        }

        // 2. If the current server reports no avatar tag/URL, serve an already-cached cross-server avatar immediately.
        if !hasExplicitPrimaryAvatarMetadata, let sharedKey = sharedNameCacheKey {
            if let sharedMem = ArtworkImageCache.shared.imageFromMemory(for: sharedKey) {
                await MainActor.run { self.avatarImage = sharedMem }
                return
            }
            if let sharedDisk = await ArtworkImageCache.shared.imageFromDiskAsync(for: sharedKey, maxPixelSize: targetPx) {
                if !Task.isCancelled {
                    await MainActor.run { self.avatarImage = sharedDisk }
                }
                return
            }
        }

        // 3. Try the current server's own avatar URLs first.
        if let server, !server.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let candidates = EmbyClient.shared.personImageURLs(server: server, person: person, maxWidth: targetPx)
            if let downloaded = await downloadFirstValid(
                candidates: candidates.map { PersonAvatarCandidate(url: $0, server: server) },
                targetPx: targetPx,
                storePrimaryKey: cacheKey,
                storeSharedKey: sharedNameCacheKey
            ) {
                if !Task.isCancelled {
                    await MainActor.run { self.avatarImage = downloaded }
                }
                return
            }
        }

        if Task.isCancelled { return }

        // 4. Cross-server fallback: check shared normalized-name cache, then probe other logged-in servers.
        if let sharedKey = sharedNameCacheKey {
            if let sharedMem = ArtworkImageCache.shared.imageFromMemory(for: sharedKey) {
                await MainActor.run { self.avatarImage = sharedMem }
                return
            }
            if let sharedDisk = await ArtworkImageCache.shared.imageFromDiskAsync(for: sharedKey, maxPixelSize: targetPx) {
                if !Task.isCancelled {
                    await MainActor.run { self.avatarImage = sharedDisk }
                }
                return
            }
        }

        let fallbackCandidates = await PersonAvatarIndex.shared.fallbackCandidates(
            for: person.name,
            excludingServerId: server?.id,
            availableServers: fallbackServers,
            maxWidth: targetPx
        )
        guard !fallbackCandidates.isEmpty, !Task.isCancelled else { return }

        if let fallbackImg = await downloadFirstValid(
            candidates: fallbackCandidates,
            targetPx: targetPx,
            storePrimaryKey: nil,
            storeSharedKey: sharedNameCacheKey
        ) {
            if !Task.isCancelled {
                await MainActor.run { self.avatarImage = fallbackImg }
            }
        }
    }

    private func downloadFirstValid(
        candidates: [PersonAvatarCandidate],
        targetPx: Int,
        storePrimaryKey: String?,
        storeSharedKey: String?
    ) async -> NSImage? {
        for candidate in candidates {
            if Task.isCancelled { return nil }
            if ArtworkDownloadManager.shared.isNegativelyCached(candidate.url) { continue }
            for attempt in 0..<2 {
                if Task.isCancelled { return nil }
                do {
                    let req = EmbyClient.shared.makeImageRequest(url: candidate.url, server: candidate.server)
                    let (data, resp) = try await ArtworkDownloadManager.shared.download(for: req, priority: .high)
                    if Task.isCancelled { return nil }
                    if let http = resp as? HTTPURLResponse {
                        if (200...299).contains(http.statusCode), data.count > 128 {
                            let primaryStorageKey = storePrimaryKey ?? storeSharedKey ?? cacheKey
                            if let img = await ArtworkImageCache.shared.storeRawDataAsync(
                                data,
                                for: primaryStorageKey,
                                maxPixelSize: targetPx
                            ), img.size.width > 1 {
                                if let storeSharedKey, storeSharedKey != primaryStorageKey {
                                    _ = await ArtworkImageCache.shared.storeRawDataAsync(
                                        data,
                                        for: storeSharedKey,
                                        maxPixelSize: targetPx
                                    )
                                }
                                return img
                            }
                        }
                        if http.statusCode == 404 || http.statusCode == 410 || http.statusCode == 500 {
                            ArtworkDownloadManager.shared.recordNegativeMiss(candidate.url)
                            break
                        }
                    }
                } catch {
                    if Task.isCancelled { return nil }
                    if attempt == 0 {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        continue
                    }
                }
                break
            }
        }
        return nil
    }
}
