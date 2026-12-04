import Foundation
import DonbyCore

/// Short-lived in-memory TTL cache for Emby/Jellyfin BoxSet membership and children lookups
/// to avoid redundant network calls while navigating between movies in the same series.
public actor EmbyBoxSetCache {
    public static let shared = EmbyBoxSetCache()

    private struct CacheEntry {
        let items: [EmbyItem]
        let expiresAt: Date
    }

    private let ttl: TimeInterval
    private var boxSetChildren: [String: CacheEntry] = [:]
    private var itemBoxSets: [String: CacheEntry] = [:]

    public init(ttl: TimeInterval = 300) {
        self.ttl = ttl
    }

    public func getBoxSetChildren(serverId: UUID, boxSetId: String) -> [EmbyItem]? {
        let key = "\(serverId.uuidString)|\(boxSetId)"
        guard let entry = boxSetChildren[key] else { return nil }
        if entry.expiresAt > Date() {
            return entry.items
        }
        boxSetChildren.removeValue(forKey: key)
        return nil
    }

    public func setBoxSetChildren(serverId: UUID, boxSetId: String, items: [EmbyItem]) {
        let key = "\(serverId.uuidString)|\(boxSetId)"
        boxSetChildren[key] = CacheEntry(items: items, expiresAt: Date().addingTimeInterval(ttl))
    }

    public func getItemBoxSets(serverId: UUID, itemId: String) -> [EmbyItem]? {
        let key = "\(serverId.uuidString)|\(itemId)"
        guard let entry = itemBoxSets[key] else { return nil }
        if entry.expiresAt > Date() {
            return entry.items
        }
        itemBoxSets.removeValue(forKey: key)
        return nil
    }

    public func setItemBoxSets(serverId: UUID, itemId: String, boxSets: [EmbyItem]) {
        let key = "\(serverId.uuidString)|\(itemId)"
        itemBoxSets[key] = CacheEntry(items: boxSets, expiresAt: Date().addingTimeInterval(ttl))
    }

    public func invalidate(serverId: UUID) {
        let prefix = "\(serverId.uuidString)|"
        boxSetChildren = boxSetChildren.filter { !$0.key.hasPrefix(prefix) }
        itemBoxSets = itemBoxSets.filter { !$0.key.hasPrefix(prefix) }
    }

    public func clear() {
        boxSetChildren.removeAll()
        itemBoxSets.removeAll()
    }
}

extension EmbyClient {
    /// Fetches the child items belonging to an Emby/Jellyfin BoxSet in chronological order.
    public func fetchBoxSetItems(
        server: EmbyServerConfig,
        boxSetId: String,
        limit: Int = 200
    ) async throws -> [EmbyItem] {
        guard server.isLoggedIn,
              !server.userId.isEmpty,
              !boxSetId.isEmpty,
              !isUHDNativeExtensionActive(for: server) else {
            return []
        }

        if let cached = await EmbyBoxSetCache.shared.getBoxSetChildren(serverId: server.id, boxSetId: boxSetId) {
            return cached
        }

        let clampedLimit = max(1, min(500, limit))
        let query = [
            URLQueryItem(name: "ParentId", value: boxSetId),
            URLQueryItem(name: "Recursive", value: "false"),
            URLQueryItem(name: "SortBy", value: "PremiereDate,ProductionYear,SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "Limit", value: "\(clampedLimit)")
        ] + Self.standardBrowseQueryItems

        let req = try makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 12
        )
        let resp = try await requestJSON(EmbyItemsResponse.self, for: req)
        let serverTag = server.canonicalServerTag
        let stamped = resp.items.map { $0.withServerIdFallback(serverTag) }
        await EmbyBoxSetCache.shared.setBoxSetChildren(serverId: server.id, boxSetId: boxSetId, items: stamped)
        return stamped
    }

    /// Discovers Emby/Jellyfin BoxSets that contain `itemId`, verifying membership via cached
    /// `fetchBoxSetItems` so Jellyfin or older servers that ignore `ListItemIds` never produce false positives.
    public func fetchBoxSetsContaining(
        server: EmbyServerConfig,
        itemId: String
    ) async -> [EmbyItem] {
        guard server.isLoggedIn,
              !server.userId.isEmpty,
              !itemId.isEmpty,
              !isUHDNativeExtensionActive(for: server) else {
            return []
        }

        if let cached = await EmbyBoxSetCache.shared.getItemBoxSets(serverId: server.id, itemId: itemId) {
            return cached
        }

        let serverTag = server.canonicalServerTag
        var candidates: [EmbyItem] = []
        var seenIds: Set<String> = []
        var needsAncestorsFallback = (server.type == .jellyfin)

        // 1. Primary Emby/Jellyfin query using `ListItemIds`.
        let listQuery = [
            URLQueryItem(name: "IncludeItemTypes", value: "BoxSet"),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "ListItemIds", value: itemId),
            URLQueryItem(name: "Limit", value: "12")
        ] + Self.standardBrowseQueryItems

        if let req = try? makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items",
            queryItems: listQuery,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 10
        ),
           let resp = try? await requestJSON(EmbyItemsResponse.self, for: req) {
            let total = resp.totalRecordCount ?? resp.items.count
            if total > 12 || resp.items.isEmpty {
                needsAncestorsFallback = true
            }
            // If server ignored ListItemIds and returned all BoxSets (total > 12), avoid blind scanning
            // too many unrelated BoxSets unless ancestors fallback finds exact candidates.
            if total <= 12 {
                for boxSet in resp.items where boxSet.isBoxSet && seenIds.insert(boxSet.id).inserted {
                    candidates.append(boxSet.withServerIdFallback(serverTag))
                }
            }
        } else {
            needsAncestorsFallback = true
        }

        // 2. Ancestors fallback for Jellyfin or older Emby servers that ignore `ListItemIds`.
        if needsAncestorsFallback {
            if let req = try? makeRequest(
                baseURL: server.activeBaseURL,
                path: "/Items/\(itemId)/Ancestors",
                queryItems: [URLQueryItem(name: "UserId", value: server.userId)],
                token: server.accessToken,
                userId: server.userId,
                serverType: server.type,
                timeout: 10
            ),
               let ancestors = try? await requestJSON([EmbyItem].self, for: req) {
                for ancestor in ancestors where ancestor.isBoxSet && seenIds.insert(ancestor.id).inserted {
                    candidates.append(ancestor.withServerIdFallback(serverTag))
                }
            }
        }

        guard !candidates.isEmpty else {
            await EmbyBoxSetCache.shared.setItemBoxSets(serverId: server.id, itemId: itemId, boxSets: [])
            return []
        }

        // 3. Verify actual membership using cached `fetchBoxSetItems` (guarantees zero false positives
        //    and warms the BoxSet children cache for subsequent UI/merge reads).
        let cappedCandidates = Array(candidates.prefix(12))
        var verified: [EmbyItem] = []
        for candidate in cappedCandidates {
            if let children = try? await fetchBoxSetItems(server: server, boxSetId: candidate.id),
               children.contains(where: { $0.id == itemId }) {
                verified.append(candidate)
            }
        }

        await EmbyBoxSetCache.shared.setItemBoxSets(serverId: server.id, itemId: itemId, boxSets: verified)
        return verified
    }

    /// Queries an Emby/Jellyfin server for items matching a specific TMDB integer ID,
    /// strictly verifying `item.tmdbIntId == tmdbId` to guard against servers ignoring `AnyProviderIdEquals`.
    public func fetchItemsByTmdbId(
        server: EmbyServerConfig,
        tmdbId: Int,
        includeItemTypes: String = "Movie"
    ) async -> [EmbyItem] {
        guard server.isLoggedIn,
              !server.userId.isEmpty,
              tmdbId > 0,
              !isUHDNativeExtensionActive(for: server) else {
            return []
        }

        let query = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes),
            URLQueryItem(name: "AnyProviderIdEquals", value: "tmdb.\(tmdbId)"),
            URLQueryItem(name: "Limit", value: "8")
        ] + Self.standardBrowseQueryItems

        guard let req = try? makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Users/\(server.userId)/Items",
            queryItems: query,
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 10
        ),
              let resp = try? await requestJSON(EmbyItemsResponse.self, for: req) else {
            return []
        }

        let serverTag = server.canonicalServerTag
        return resp.items
            .filter { $0.tmdbIntId == tmdbId }
            .map { $0.withServerIdFallback(serverTag) }
    }
}
