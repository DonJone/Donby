import Foundation
import DonbyCore

// MARK: - Emby / Jellyfin Person Profile & Works APIs

extension EmbyClient {
    /// Resolves a person's profile on a standard Emby/Jellyfin server.
    /// Falls back gracefully across `/Users/{uid}/Items/{id}`, `/Persons/{name}`, and `/Persons?searchTerm=`.
    public func fetchPersonProfile(
        server: EmbyServerConfig,
        personId: String? = nil,
        personName: String
    ) async -> DonbyPersonProfile? {
        guard server.isLoggedIn, !server.userId.isEmpty else { return nil }

        func mapProfile(from item: EmbyItem) -> DonbyPersonProfile {
            let tmdb = item.providerIds?["Tmdb"] ?? item.providerIds?["tmdb"]
            let imdb = item.providerIds?["Imdb"] ?? item.providerIds?["imdb"]
            let tag = item.imageTags?["Primary"]
            return DonbyPersonProfile(
                id: item.id,
                name: item.name.isEmpty ? personName : item.name,
                overview: item.overview,
                tmdbId: tmdb,
                imdbId: imdb,
                imageURL: nil,
                primaryImageTag: tag,
                isFavorite: item.userData?.isFavorite,
                supportsFavorite: !item.id.isEmpty
            )
        }

        // 1. Direct lookup by local personId when known for this server.
        if let pid = personId?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
            if let item = try? await fetchItemDetail(server: server, itemId: pid) {
                return mapProfile(from: item)
            }
        }

        let trimmedName = personName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }

        // 2. Standard Emby/Jellyfin `/Persons/{encodedName}` lookup.
        if let encoded = trimmedName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let req = try? makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Persons/\(encoded)",
            queryItems: [URLQueryItem(name: "userId", value: server.userId)],
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 12
           ),
           let item = try? await requestJSON(EmbyItem.self, for: req) {
            return mapProfile(from: item)
        }

        // 3. Fallback `/Persons?searchTerm=...` for proxies/servers that disallow path-encoded person names.
        if let req = try? makeRequest(
            baseURL: server.activeBaseURL,
            path: "/Persons",
            queryItems: [
                URLQueryItem(name: "searchTerm", value: trimmedName),
                URLQueryItem(name: "userId", value: server.userId),
                URLQueryItem(name: "limit", value: "10"),
                URLQueryItem(name: "fields", value: "Overview,ProviderIds,PrimaryImageAspectRatio")
            ],
            token: server.accessToken,
            userId: server.userId,
            serverType: server.type,
            timeout: 12
        ),
           let resp = try? await requestJSON(EmbyItemsResponse.self, for: req) {
            let targetNorm = PersonNameNormalizer.normalize(trimmedName)
            if let exact = resp.items.first(where: { PersonNameNormalizer.normalize($0.name) == targetNorm }) {
                return mapProfile(from: exact)
            }
        }

        return nil
    }

    /// Fetches a person's filmography on a standard Emby/Jellyfin server.
    /// Uses `PersonIds` when a local ID is known and automatically falls back to `Person={name}`.
    public func fetchPersonWorks(
        server: EmbyServerConfig,
        personId: String? = nil,
        personName: String,
        mediaType: String? = nil,
        sortBy: String = "release_date",
        startIndex: Int = 0,
        limit: Int = 40
    ) async throws -> DonbyPersonWorksPage {
        guard server.isLoggedIn, !server.userId.isEmpty else {
            return DonbyPersonWorksPage(items: [], totalCount: 0, nextCursor: nil, hasMore: false)
        }

        let includeTypes: String = {
            switch mediaType?.lowercased() {
            case "movie": return "Movie"
            case "tv", "series": return "Series"
            default: return "Movie,Series"
            }
        }()

        let (embySortBy, embySortOrder): (String, String) = {
            switch sortBy {
            case "rating": return ("CommunityRating,SortName", "Descending")
            case "date_added", "asset_updated_at": return ("DateCreated,SortName", "Descending")
            case "title": return ("SortName", "Ascending")
            default: return ("PremiereDate,ProductionYear,SortName", "Descending")
            }
        }()

        func runQuery(personQueryItem: URLQueryItem) async throws -> EmbyItemsResponse {
            let query = [
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "IncludeItemTypes", value: includeTypes),
                URLQueryItem(name: "SortBy", value: embySortBy),
                URLQueryItem(name: "SortOrder", value: embySortOrder),
                URLQueryItem(name: "StartIndex", value: "\(max(0, startIndex))"),
                URLQueryItem(name: "Limit", value: "\(max(1, min(100, limit)))"),
                personQueryItem
            ] + Self.standardBrowseQueryItems
            let req = try makeRequest(
                baseURL: server.activeBaseURL,
                path: "/Users/\(server.userId)/Items",
                queryItems: query,
                token: server.accessToken,
                userId: server.userId,
                serverType: server.type,
                timeout: 15
            )
            return try await requestJSON(EmbyItemsResponse.self, for: req)
        }

        var response: EmbyItemsResponse? = nil
        var firstError: Error? = nil

        if let pid = personId?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
            do {
                let res = try await runQuery(personQueryItem: URLQueryItem(name: "PersonIds", value: pid))
                if !res.items.isEmpty || startIndex > 0 {
                    response = res
                }
            } catch {
                firstError = error
            }
        }

        if response == nil {
            let trimmedName = personName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty {
                do {
                    response = try await runQuery(personQueryItem: URLQueryItem(name: "Person", value: trimmedName))
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
        }

        if let response {
            let total = response.totalRecordCount ?? response.items.count
            let nextOffset = startIndex + response.items.count
            let hasMore = response.items.count > 0 && nextOffset < total
            return DonbyPersonWorksPage(
                items: response.items,
                totalCount: total,
                nextCursor: hasMore ? String(nextOffset) : nil,
                hasMore: hasMore
            )
        }

        if let firstError {
            throw firstError
        }
        return DonbyPersonWorksPage(items: [], totalCount: 0, nextCursor: nil, hasMore: false)
    }
}

// MARK: - Cross-Server Person Aggregator

public struct PersonServerWorksResult: Identifiable, Sendable {
    public let server: EmbyServerConfig
    public let resolvedPersonId: String?
    public let profile: DonbyPersonProfile?
    public var items: [EmbyItem]
    public var totalCount: Int?
    public var nextCursor: String?
    public var nextStartIndex: Int
    public var hasMore: Bool
    public var errorMessage: String?

    public var id: UUID { server.id }

    public init(
        server: EmbyServerConfig,
        resolvedPersonId: String? = nil,
        profile: DonbyPersonProfile? = nil,
        items: [EmbyItem] = [],
        totalCount: Int? = nil,
        nextCursor: String? = nil,
        nextStartIndex: Int = 0,
        hasMore: Bool = false,
        errorMessage: String? = nil
    ) {
        self.server = server
        self.resolvedPersonId = resolvedPersonId
        self.profile = profile
        self.items = items
        self.totalCount = totalCount
        self.nextCursor = nextCursor
        self.nextStartIndex = nextStartIndex
        self.hasMore = hasMore
        self.errorMessage = errorMessage
    }
}

/// Aggregates person metadata and filmography across all logged-in servers
/// (both standard Emby/Jellyfin servers and registered extension providers).
public enum PersonCatalogService {
    public static func orderedLoggedInServers(
        sourceServer: EmbyServerConfig?,
        allServers: [EmbyServerConfig]
    ) -> [EmbyServerConfig] {
        var result: [EmbyServerConfig] = []
        var seen = Set<UUID>()
        if let sourceServer, sourceServer.isLoggedIn, seen.insert(sourceServer.id).inserted {
            result.append(sourceServer)
        }
        for srv in allServers where srv.isLoggedIn {
            if seen.insert(srv.id).inserted {
                result.append(srv)
            }
        }
        return result
    }

    public static func fetchServerWorks(
        server: EmbyServerConfig,
        person: EmbyPerson,
        sourceServer: EmbyServerConfig?,
        mediaType: String?,
        sortBy: String,
        limit: Int = 36
    ) async -> PersonServerWorksResult {
        if EmbyClient.shared.isUHDNativeExtensionActive(for: server),
           let provider = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
            return await fetchExtensionServerWorks(
                server: server,
                provider: provider,
                person: person,
                sourceServer: sourceServer,
                mediaType: mediaType,
                sortBy: sortBy,
                limit: limit
            )
        }
        return await fetchStandardEmbyServerWorks(
            server: server,
            person: person,
            sourceServer: sourceServer,
            mediaType: mediaType,
            sortBy: sortBy,
            limit: limit
        )
    }

    public static func loadMoreWorks(
        for existing: PersonServerWorksResult,
        personName: String,
        mediaType: String?,
        sortBy: String,
        limit: Int = 36
    ) async -> PersonServerWorksResult {
        guard existing.hasMore else { return existing }
        var updated = existing

        if EmbyClient.shared.isUHDNativeExtensionActive(for: existing.server),
           let provider = DonbyMediaServiceRegistry.shared.provider(for: existing.server.type) {
            guard let pid = existing.resolvedPersonId, !pid.isEmpty,
                  let cursor = existing.nextCursor, !cursor.isEmpty else {
                updated.hasMore = false
                return updated
            }
            if let page = try? await provider.fetchPersonWorks(
                server: existing.server,
                personId: pid,
                mediaType: mediaType,
                sortBy: sortBy,
                limit: limit,
                cursor: cursor
            ) {
                let seen = Set(updated.items.map(\.id))
                updated.items.append(contentsOf: page.items.filter { !seen.contains($0.id) })
                updated.nextCursor = page.nextCursor
                updated.hasMore = page.hasMore
                if let total = page.totalCount { updated.totalCount = total }
            }
            return updated
        }

        if let page = try? await EmbyClient.shared.fetchPersonWorks(
            server: existing.server,
            personId: existing.resolvedPersonId,
            personName: personName,
            mediaType: mediaType,
            sortBy: sortBy,
            startIndex: existing.nextStartIndex,
            limit: limit
        ) {
            let seen = Set(updated.items.map(\.id))
            updated.items.append(contentsOf: page.items.filter { !seen.contains($0.id) })
            updated.nextStartIndex += page.items.count
            updated.nextCursor = page.nextCursor
            updated.hasMore = page.hasMore
            if let total = page.totalCount { updated.totalCount = total }
        }
        return updated
    }

    public static func setPersonFavorite(
        server: EmbyServerConfig,
        personId: String,
        isFavorite: Bool
    ) async -> Bool {
        guard server.isLoggedIn, !personId.isEmpty else { return false }
        if EmbyClient.shared.isUHDNativeExtensionActive(for: server),
           let provider = DonbyMediaServiceRegistry.shared.provider(for: server.type) {
            return (try? await provider.setPersonFavorite(server: server, personId: personId, isFavorite: isFavorite)) ?? false
        }
        do {
            try await EmbyClient.shared.setFavorite(server: server, itemId: personId, isFavorite: isFavorite)
            return true
        } catch {
            return false
        }
    }

    private static func fetchExtensionServerWorks(
        server: EmbyServerConfig,
        provider: DonbyMediaServiceProvider,
        person: EmbyPerson,
        sourceServer: EmbyServerConfig?,
        mediaType: String?,
        sortBy: String,
        limit: Int
    ) async -> PersonServerWorksResult {
        let resolvedId: String? = await {
            if sourceServer?.id == server.id && !person.id.isEmpty {
                return person.id
            }
            if sourceServer?.type == server.type && !person.id.isEmpty {
                return person.id
            }
            return await PersonAvatarIndex.shared.knownPersonId(forName: person.name, serverId: server.id)
        }()

        guard let pid = resolvedId, !pid.isEmpty else {
            return PersonServerWorksResult(server: server)
        }

        async let profileTask = try? provider.fetchPersonProfile(server: server, personId: pid)
        let worksResult: Result<DonbyPersonWorksPage, Error>
        do {
            let page = try await provider.fetchPersonWorks(
                server: server,
                personId: pid,
                mediaType: mediaType,
                sortBy: sortBy,
                limit: limit,
                cursor: nil
            )
            worksResult = .success(page)
        } catch {
            worksResult = .failure(error)
        }
        let profile = await profileTask
        if let profile {
            await PersonAvatarIndex.shared.record(profile: profile, server: server)
        }

        switch worksResult {
        case .success(let page):
            return PersonServerWorksResult(
                server: server,
                resolvedPersonId: pid,
                profile: profile,
                items: page.items,
                totalCount: page.totalCount,
                nextCursor: page.nextCursor,
                nextStartIndex: page.items.count,
                hasMore: page.hasMore
            )
        case .failure(let error):
            return PersonServerWorksResult(
                server: server,
                resolvedPersonId: pid,
                profile: profile,
                errorMessage: error.localizedDescription
            )
        }
    }

    private static func fetchStandardEmbyServerWorks(
        server: EmbyServerConfig,
        person: EmbyPerson,
        sourceServer: EmbyServerConfig?,
        mediaType: String?,
        sortBy: String,
        limit: Int
    ) async -> PersonServerWorksResult {
        guard !server.userId.isEmpty else {
            return PersonServerWorksResult(server: server)
        }

        let initialLocalId: String? = await {
            if sourceServer?.id == server.id && !person.id.isEmpty {
                return person.id
            }
            return await PersonAvatarIndex.shared.knownPersonId(forName: person.name, serverId: server.id)
        }()

        let profile = await EmbyClient.shared.fetchPersonProfile(
            server: server,
            personId: initialLocalId,
            personName: person.name
        )
        let effectiveId = profile?.id ?? initialLocalId
        if let profile {
            await PersonAvatarIndex.shared.record(profile: profile, server: server)
        }

        do {
            let page = try await EmbyClient.shared.fetchPersonWorks(
                server: server,
                personId: effectiveId,
                personName: person.name,
                mediaType: mediaType,
                sortBy: sortBy,
                startIndex: 0,
                limit: limit
            )
            return PersonServerWorksResult(
                server: server,
                resolvedPersonId: effectiveId,
                profile: profile,
                items: page.items,
                totalCount: page.totalCount,
                nextCursor: page.nextCursor,
                nextStartIndex: page.items.count,
                hasMore: page.hasMore
            )
        } catch {
            return PersonServerWorksResult(
                server: server,
                resolvedPersonId: effectiveId,
                profile: profile,
                errorMessage: error.localizedDescription
            )
        }
    }
}
