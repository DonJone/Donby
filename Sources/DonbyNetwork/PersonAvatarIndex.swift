import Foundation
import DonbyCore

public struct PersonCrossServerHint: Codable, Equatable, Sendable {
    public let serverId: UUID
    public let personId: String
    public let primaryImageTag: String?
    public let directImageURL: String?
    public let updatedAt: Date

    public init(
        serverId: UUID,
        personId: String,
        primaryImageTag: String? = nil,
        directImageURL: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.serverId = serverId
        self.personId = personId
        self.primaryImageTag = primaryImageTag
        self.directImageURL = directImageURL
        self.updatedAt = updatedAt
    }

    public var hasAvatarSource: Bool {
        if let u = directImageURL, !u.isEmpty { return true }
        if let t = primaryImageTag, !t.isEmpty, !personId.isEmpty { return true }
        return false
    }
}

public struct PersonAvatarCandidate: Equatable, Sendable {
    public let url: URL
    public let server: EmbyServerConfig?

    public init(url: URL, server: EmbyServerConfig?) {
        self.url = url
        self.server = server
    }
}

/// Persistent `DONBY_HOME`-isolated index mapping normalized person names to known
/// per-server IDs and avatar hints so server B can reuse server A's portrait or
/// resolve person IDs across logged-in servers.
public actor PersonAvatarIndex {
    public static let shared = PersonAvatarIndex()

    private let cacheFileURL: URL
    private let maxNormalizedNames = 4000
    private var entriesByName: [String: [PersonCrossServerHint]] = [:]
    private var didLoadFromDisk = false
    private var saveTask: Task<Void, Never>?

    public init(cacheFileURL: URL? = nil) {
        self.cacheFileURL = cacheFileURL
            ?? DonbyStoragePaths.cachesDirectoryURL.appendingPathComponent("person_avatar_index_v1.json")
    }

    public func record(people: [EmbyPerson], server: EmbyServerConfig) {
        guard server.isLoggedIn, !people.isEmpty else { return }
        loadFromDiskIfNeeded()
        var mutated = false
        let now = Date()
        for person in people {
            let norm = PersonNameNormalizer.normalize(person.name)
            guard !norm.isEmpty else { continue }
            let directURL = person.uhdImageURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanDirect = (directURL?.isEmpty == false) ? directURL : nil
            let tag = person.primaryImageTag?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanTag = (tag?.isEmpty == false) ? tag : nil
            let cleanId = person.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleanDirect != nil || cleanTag != nil || !cleanId.isEmpty else { continue }

            if upsertHint(
                normalizedName: norm,
                serverId: server.id,
                personId: cleanId,
                primaryImageTag: cleanTag,
                directImageURL: cleanDirect,
                now: now
            ) {
                mutated = true
            }
        }
        if mutated {
            trimIfNeeded()
            scheduleSave()
        }
    }

    public func record(profile: DonbyPersonProfile, server: EmbyServerConfig) {
        guard server.isLoggedIn else { return }
        let norm = PersonNameNormalizer.normalize(profile.name)
        guard !norm.isEmpty else { return }
        loadFromDiskIfNeeded()
        let directURL = profile.imageURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDirect = (directURL?.isEmpty == false) ? directURL : nil
        let tag = profile.primaryImageTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTag = (tag?.isEmpty == false) ? tag : nil
        let cleanId = profile.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanDirect != nil || cleanTag != nil || !cleanId.isEmpty else { return }

        if upsertHint(
            normalizedName: norm,
            serverId: server.id,
            personId: cleanId,
            primaryImageTag: cleanTag,
            directImageURL: cleanDirect,
            now: Date()
        ) {
            trimIfNeeded()
            scheduleSave()
        }
    }

    public func knownPersonId(forName name: String, serverId: UUID) -> String? {
        let norm = PersonNameNormalizer.normalize(name)
        guard !norm.isEmpty else { return nil }
        loadFromDiskIfNeeded()
        guard let hint = entriesByName[norm]?.first(where: { $0.serverId == serverId }),
              !hint.personId.isEmpty else {
            return nil
        }
        return hint.personId
    }

    /// Builds ordered cross-server portrait fallback candidates for `personName`
    /// across other logged-in servers, prioritizing verified avatar hints before
    /// speculative `/Persons/{name}/Images/Primary` probes on Emby/Jellyfin servers.
    public func fallbackCandidates(
        for personName: String,
        excludingServerId: UUID?,
        availableServers: [EmbyServerConfig],
        maxWidth: Int = 260
    ) -> [PersonAvatarCandidate] {
        let norm = PersonNameNormalizer.normalize(personName)
        guard !norm.isEmpty else { return [] }
        loadFromDiskIfNeeded()

        let otherLoggedIn = availableServers.filter { srv in
            srv.isLoggedIn && srv.id != excludingServerId
        }
        guard !otherLoggedIn.isEmpty else { return [] }

        let serverById = Dictionary(uniqueKeysWithValues: otherLoggedIn.map { ($0.id, $0) })
        var results: [PersonAvatarCandidate] = []
        var seenURLs = Set<String>()

        func appendCandidate(url: URL, server: EmbyServerConfig?) {
            let key = url.absoluteString
            if seenURLs.insert(key).inserted {
                results.append(PersonAvatarCandidate(url: url, server: server))
            }
        }

        // Priority 1: verified avatar hints recorded from other logged-in servers (newest first).
        let hints = (entriesByName[norm] ?? [])
            .filter { $0.hasAvatarSource && serverById[$0.serverId] != nil }
            .sorted { $0.updatedAt > $1.updatedAt }

        for hint in hints {
            guard let srv = serverById[hint.serverId] else { continue }
            if let direct = hint.directImageURL, let u = URL(string: direct) {
                appendCandidate(url: u, server: srv)
            } else if !EmbyClient.shared.isUHDNativeExtensionActive(for: srv),
                      let tag = hint.primaryImageTag, !tag.isEmpty,
                      !hint.personId.isEmpty {
                let synthetic = EmbyPerson(
                    id: hint.personId,
                    name: personName,
                    primaryImageTag: tag
                )
                for u in EmbyClient.shared.personImageURLs(server: srv, person: synthetic, maxWidth: maxWidth) {
                    appendCandidate(url: u, server: srv)
                }
            }
        }

        // Priority 2: live by-name Emby/Jellyfin `/Persons/{name}/Images/Primary` probes.
        for srv in otherLoggedIn where !EmbyClient.shared.isUHDNativeExtensionActive(for: srv) {
            let synthetic = EmbyPerson(id: "", name: personName)
            for u in EmbyClient.shared.personImageURLs(server: srv, person: synthetic, maxWidth: maxWidth) {
                appendCandidate(url: u, server: srv)
            }
        }

        return results
    }

    public func diskCacheSizeBytes() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: cacheFileURL.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func clearCache() {
        saveTask?.cancel()
        saveTask = nil
        entriesByName.removeAll()
        didLoadFromDisk = true
        try? FileManager.default.removeItem(at: cacheFileURL)
    }

    public func flushNowForTesting() {
        saveTask?.cancel()
        saveTask = nil
        persistToDisk()
    }

    private func upsertHint(
        normalizedName: String,
        serverId: UUID,
        personId: String,
        primaryImageTag: String?,
        directImageURL: String?,
        now: Date
    ) -> Bool {
        var list = entriesByName[normalizedName] ?? []
        if let idx = list.firstIndex(where: { $0.serverId == serverId }) {
            let existing = list[idx]
            let mergedId = personId.isEmpty ? existing.personId : personId
            let mergedTag = primaryImageTag ?? existing.primaryImageTag
            let mergedDirect = directImageURL ?? existing.directImageURL
            if existing.personId == mergedId
                && existing.primaryImageTag == mergedTag
                && existing.directImageURL == mergedDirect {
                return false
            }
            list[idx] = PersonCrossServerHint(
                serverId: serverId,
                personId: mergedId,
                primaryImageTag: mergedTag,
                directImageURL: mergedDirect,
                updatedAt: now
            )
            entriesByName[normalizedName] = list
            return true
        } else {
            list.append(
                PersonCrossServerHint(
                    serverId: serverId,
                    personId: personId,
                    primaryImageTag: primaryImageTag,
                    directImageURL: directImageURL,
                    updatedAt: now
                )
            )
            entriesByName[normalizedName] = list
            return true
        }
    }

    private func trimIfNeeded() {
        guard entriesByName.count > maxNormalizedNames else { return }
        let sortedKeys = entriesByName.keys.sorted { lhs, rhs in
            let lDate = entriesByName[lhs]?.map(\.updatedAt).max() ?? .distantPast
            let rDate = entriesByName[rhs]?.map(\.updatedAt).max() ?? .distantPast
            return lDate > rDate
        }
        for key in sortedKeys.dropFirst(maxNormalizedNames) {
            entriesByName.removeValue(forKey: key)
        }
    }

    private func loadFromDiskIfNeeded() {
        guard !didLoadFromDisk else { return }
        didLoadFromDisk = true
        guard let data = try? Data(contentsOf: cacheFileURL),
              let decoded = try? JSONDecoder().decode([String: [PersonCrossServerHint]].self, from: data) else {
            return
        }
        entriesByName = decoded
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await self?.persistToDisk()
        }
    }

    private func persistToDisk() {
        do {
            let dir = cacheFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entriesByName)
            try data.write(to: cacheFileURL, options: .atomic)
        } catch {
            // Non-fatal metadata cache write error.
        }
    }
}
