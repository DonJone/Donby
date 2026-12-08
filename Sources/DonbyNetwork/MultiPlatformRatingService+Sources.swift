import Foundation
import DonbyCore

// MARK: - Internal Pipeline Types

struct EnrichmentCandidate {
    let item: EmbyItem
    let cacheKey: String
    let isSeries: Bool
    var tmdbId: Int?
    var imdbId: String?
    var wikidataId: String?
    var doubanId: String?
    var rtSlug: String?
    var mcSlug: String?
    var lbSlug: String?
}

struct TMDBRatingAndExternalInfo {
    let voteAverage: Double?
    let voteCount: Int?
    let imdbId: String?
    let wikidataId: String?
    let countries: [String]?
}

struct CinemetaFetchedMeta {
    let imdbId: String
    let imdb: Double?
    let awardsSummary: String?
    let countries: [String]?
}

struct WikidataParsedEntity {
    var rtSlug: String?
    var mcSlug: String?
    var lbSlug: String?
    var doubanId: String?
    var rtCriticsScore: Int?
    var metacriticScore: Int?
    var imdbScore: Double?
    var letterboxdScore: Double?
    var rogerEbertScore: Double?
}

struct RottenTomatoesParsedScores {
    let critics: Int?
    let audience: Int?
}

struct DoubanParsedResult {
    let score: Double
    let country: String?
}

struct TraktParsedRating {
    let percent: Int
    let votes: Int?
}

// MARK: - Multi-Source Fetchers & Parsers

extension MultiPlatformRatingService {
    private static let browserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static let apiUserAgent = "Donby/\(DonbyAppInfo.version) (macOS)"

    // MARK: 1. MDBList Optional Override

    func fetchMDBListBatch(mediaType: String, tmdbIds: [Int], apiKey: String) async -> [Int: MultiPlatformRatings] {
        guard !tmdbIds.isEmpty,
              let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.mdblist.com/tmdb/\(mediaType)/?apikey=\(encodedKey)") else {
            return [:]
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["ids": tmdbIds])

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let entries = try? JSONDecoder().decode([MDBListEntryDTO].self, from: data) else {
            return [:]
        }

        var map: [Int: MultiPlatformRatings] = [:]
        for entry in entries {
            guard let tid = entry.tmdbid ?? entry.ids?.tmdb else { continue }
            map[tid] = entry.toMultiPlatformRatings()
        }
        return map
    }

    func fetchMDBListImdbBatch(imdbIds: [String], apiKey: String) async -> [String: MultiPlatformRatings] {
        guard !imdbIds.isEmpty,
              let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.mdblist.com/imdb/?apikey=\(encodedKey)") else {
            return [:]
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["ids": imdbIds])

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let entries = try? JSONDecoder().decode([MDBListEntryDTO].self, from: data) else {
            return [:]
        }

        var map: [String: MultiPlatformRatings] = [:]
        for entry in entries {
            guard let iid = entry.imdbid ?? entry.ids?.imdb, !iid.isEmpty else { continue }
            map[iid.lowercased()] = entry.toMultiPlatformRatings()
        }
        return map
    }

    // MARK: 2. TMDB Public API (Emby/Kodi Public Key)

    func fetchTMDBFindIds(targets: [EnrichmentCandidate], apiKey: String) async -> [String: Int] {
        await boundedMap(targets: targets, maxConcurrent: 6) { [session] candidate -> (String, Int)? in
            guard let imdbId = candidate.imdbId,
                  let encodedImdb = imdbId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://api.themoviedb.org/3/find/\(encodedImdb)?api_key=\(encodedKey)&external_source=imdb_id") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let dto = try? JSONDecoder().decode(TMDBFindResponseDTO.self, from: data) else {
                return nil
            }
            if candidate.isSeries {
                if let id = dto.tvResults?.first?.id { return (candidate.cacheKey, id) }
                if let id = dto.movieResults?.first?.id { return (candidate.cacheKey, id) }
            } else {
                if let id = dto.movieResults?.first?.id { return (candidate.cacheKey, id) }
                if let id = dto.tvResults?.first?.id { return (candidate.cacheKey, id) }
            }
            return nil
        }
    }

    func fetchTMDBDetails(targets: [EnrichmentCandidate], apiKey: String) async -> [String: TMDBRatingAndExternalInfo] {
        await boundedMap(targets: targets, maxConcurrent: 6) { [session] candidate -> (String, TMDBRatingAndExternalInfo)? in
            guard let tmdbId = candidate.tmdbId,
                  let encodedKey = apiKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
                return nil
            }
            let kind = candidate.isSeries ? "tv" : "movie"
            guard let url = URL(string: "https://api.themoviedb.org/3/\(kind)/\(tmdbId)?api_key=\(encodedKey)&append_to_response=external_ids") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let dto = try? JSONDecoder().decode(TMDBDetailWithExternalDTO.self, from: data) else {
                return nil
            }

            let voteAvg = dto.voteAverage.flatMap { ($0 > 0 && $0 <= 10.0) ? $0 : nil }
            let voteCnt = dto.voteCount.flatMap { $0 > 0 ? $0 : nil }
            let rawImdb = dto.externalIds?.imdbId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let imdbId = (rawImdb?.hasPrefix("tt") == true) ? rawImdb : nil
            let rawQid = dto.externalIds?.wikidataId?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let wikidataId = (rawQid?.hasPrefix("Q") == true) ? rawQid : nil

            var countries = (dto.productionCountries ?? [])
                .compactMap { $0.name?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if countries.isEmpty, let originCodes = dto.originCountry {
                let locale = Locale(identifier: "en_US")
                countries = originCodes.compactMap { code in
                    let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    guard !trimmed.isEmpty else { return nil }
                    return locale.localizedString(forRegionCode: trimmed) ?? trimmed
                }
            }

            guard voteAvg != nil || imdbId != nil || wikidataId != nil || !countries.isEmpty else {
                return nil
            }
            return (
                candidate.cacheKey,
                TMDBRatingAndExternalInfo(
                    voteAverage: voteAvg,
                    voteCount: voteCnt,
                    imdbId: imdbId,
                    wikidataId: wikidataId,
                    countries: countries.isEmpty ? nil : countries
                )
            )
        }
    }

    // MARK: 3. Stremio Cinemeta

    func fetchCinemetaMetadata(
        targets: [(cacheKey: String, imdbId: String, isSeries: Bool)]
    ) async -> [String: CinemetaFetchedMeta] {
        await boundedMap(targets: targets, maxConcurrent: 6) { [session] target -> (String, CinemetaFetchedMeta)? in
            let kind = target.isSeries ? "series" : "movie"
            guard let url = URL(string: "https://v3-cinemeta.strem.io/meta/\(kind)/\(target.imdbId).json") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let parsed = try? JSONDecoder().decode(CinemetaMetaResponseDTO.self, from: data),
                  let meta = parsed.meta else {
                return nil
            }
            let imdbScore = meta.imdbRating.flatMap(Double.init).flatMap { ($0 > 0 && $0 <= 10.0) ? $0 : nil }
            let awards = meta.awards?.trimmingCharacters(in: .whitespacesAndNewlines)
            let countries: [String]? = meta.country.map { raw in
                raw.split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            }
            guard imdbScore != nil || !(awards ?? "").isEmpty || !(countries ?? []).isEmpty else {
                return nil
            }
            return (
                target.cacheKey,
                CinemetaFetchedMeta(
                    imdbId: target.imdbId,
                    imdb: imdbScore,
                    awardsSummary: (awards?.isEmpty == false) ? awards : nil,
                    countries: (countries?.isEmpty == false) ? countries : nil
                )
            )
        }
    }

    // MARK: 4. Wikidata Batch Entity API

    func fetchWikidataEntities(qids: [String]) async -> [String: WikidataParsedEntity] {
        let unique = Array(Set(qids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() }.filter { $0.hasPrefix("Q") }))
        guard !unique.isEmpty else { return [:] }

        var chunks: [[String]] = []
        var idx = 0
        while idx < unique.count {
            let end = min(idx + 50, unique.count)
            chunks.append(Array(unique[idx..<end]))
            idx = end
        }

        var combined: [String: WikidataParsedEntity] = [:]
        for chunk in chunks {
            let joined = chunk.joined(separator: "|")
            guard let encodedIds = joined.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://www.wikidata.org/w/api.php?action=wbgetentities&ids=\(encodedIds)&props=claims&format=json") else {
                continue
            }
            var req = URLRequest(url: url)
            req.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entities = obj["entities"] as? [String: Any] else {
                continue
            }

            for (qid, rawEnt) in entities {
                guard let ent = rawEnt as? [String: Any],
                      let claims = ent["claims"] as? [String: Any] else { continue }
                combined[qid.uppercased()] = Self.parseWikidataClaims(claims)
            }
        }
        return combined
    }

    nonisolated static func parseWikidataClaims(_ claims: [String: Any]) -> WikidataParsedEntity {
        func firstStringClaim(_ prop: String) -> String? {
            guard let list = claims[prop] as? [[String: Any]] else { return nil }
            for item in list {
                if let mainsnak = item["mainsnak"] as? [String: Any],
                   let dv = mainsnak["datavalue"] as? [String: Any],
                   let str = dv["value"] as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }

        var entity = WikidataParsedEntity(
            rtSlug: firstStringClaim("P1258"),
            mcSlug: firstStringClaim("P1712"),
            lbSlug: firstStringClaim("P6127"),
            doubanId: firstStringClaim("P4529")
        )

        if let p444List = claims["P444"] as? [[String: Any]] {
            for claim in p444List {
                guard let mainsnak = claim["mainsnak"] as? [String: Any],
                      let dv = mainsnak["datavalue"] as? [String: Any],
                      let rawScore = dv["value"] as? String,
                      let qualifiers = claim["qualifiers"] as? [String: Any],
                      let p447List = qualifiers["P447"] as? [[String: Any]] else {
                    continue
                }
                let reviewerQids: [String] = p447List.compactMap { q in
                    (q["datavalue"] as? [String: Any])
                        .flatMap { $0["value"] as? [String: Any] }
                        .flatMap { $0["id"] as? String }?
                        .uppercased()
                }
                let normalizedScore = rawScore
                    .replacingOccurrences(of: ",", with: ".")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                for reviewer in reviewerQids {
                    switch reviewer {
                    case "Q105584": // Rotten Tomatoes
                        if normalizedScore.hasSuffix("%"),
                           let val = Int(normalizedScore.dropLast()),
                           (1...100).contains(val) {
                            entity.rtCriticsScore = val
                        }
                    case "Q150248": // Metacritic
                        if let val = parseNumerator(normalizedScore, expectedDenominator: 100),
                           (1...100).contains(Int(val.rounded())) {
                            entity.metacriticScore = Int(val.rounded())
                        }
                    case "Q37312": // IMDb
                        if let val = parseNumerator(normalizedScore, expectedDenominator: 10),
                           val > 0 && val <= 10.0 {
                            entity.imdbScore = val
                        }
                    case "Q18709181": // Letterboxd
                        if let val = parseNumerator(normalizedScore, expectedDenominator: 5),
                           val > 0 && val <= 5.0 {
                            entity.letterboxdScore = val
                        }
                    case "Q30588211": // RogerEbert.com
                        if let val = parseNumerator(normalizedScore, expectedDenominator: 4),
                           val > 0 && val <= 4.0 {
                            entity.rogerEbertScore = val
                        }
                    default:
                        break
                    }
                }
            }
        }
        return entity
    }

    // MARK: 5. Direct Verified Sources (RT, Metacritic, Letterboxd, Douban, Trakt)

    func fetchRottenTomatoesScores(targets: [(String, String)]) async -> [String: RottenTomatoesParsedScores] {
        await boundedMap(targets: targets, maxConcurrent: 4) { [session] (cacheKey, slug) -> (String, RottenTomatoesParsedScores)? in
            let cleanSlug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !cleanSlug.isEmpty,
                  let url = URL(string: "https://www.rottentomatoes.com/\(cleanSlug)") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let html = String(data: data, encoding: .utf8),
                  let parsed = Self.parseRottenTomatoesHTML(html) else {
                return nil
            }
            return (cacheKey, parsed)
        }
    }

    func fetchMetacriticScores(targets: [(String, String)]) async -> [String: Int] {
        await boundedMap(targets: targets, maxConcurrent: 4) { [session] (cacheKey, slug) -> (String, Int)? in
            let cleanSlug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !cleanSlug.isEmpty,
                  let url = URL(string: "https://www.metacritic.com/\(cleanSlug)/") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let html = String(data: data, encoding: .utf8),
                  let score = Self.parseMetacriticHTML(html) else {
                return nil
            }
            return (cacheKey, score)
        }
    }

    func fetchLetterboxdScores(targets: [(String, String)]) async -> [String: Double] {
        await boundedMap(targets: targets, maxConcurrent: 4) { [session] (cacheKey, slug) -> (String, Double)? in
            let cleanSlug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !cleanSlug.isEmpty,
                  let url = URL(string: "https://letterboxd.com/film/\(cleanSlug)/") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let html = String(data: data, encoding: .utf8),
                  let score = Self.parseLetterboxdHTML(html) else {
                return nil
            }
            return (cacheKey, score)
        }
    }

    func fetchDoubanScores(targets: [(String, String)]) async -> [String: DoubanParsedResult] {
        await boundedMap(targets: targets, maxConcurrent: 4) { [session] (cacheKey, doubanId) -> (String, DoubanParsedResult)? in
            let clean = doubanId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  let encoded = clean.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://movie.douban.com/j/subject_abstract?subject_id=\(encoded)") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let dto = try? JSONDecoder().decode(DoubanAbstractResponseDTO.self, from: data),
                  let sub = dto.subject,
                  let rateStr = sub.rate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let rate = Double(rateStr),
                  rate > 0 && rate <= 10.0 else {
                return nil
            }
            let country = Self.mapDoubanRegionToEnglishCountry(sub.region)
            return (cacheKey, DoubanParsedResult(score: rate, country: country))
        }
    }

    func fetchTraktScores(
        targets: [(cacheKey: String, isSeries: Bool, lookupId: String)],
        clientId: String
    ) async -> [String: TraktParsedRating] {
        await boundedMap(targets: targets, maxConcurrent: 4) { [session] target -> (String, TraktParsedRating)? in
            let kind = target.isSeries ? "shows" : "movies"
            guard let encodedId = target.lookupId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let url = URL(string: "https://api.trakt.tv/\(kind)/\(encodedId)/ratings") else {
                return nil
            }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("2", forHTTPHeaderField: "trakt-api-version")
            req.setValue(clientId, forHTTPHeaderField: "trakt-api-key")
            guard let (data, resp) = try? await session.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let dto = try? JSONDecoder().decode(TraktRatingsResponseDTO.self, from: data),
                  let rating = dto.rating,
                  rating > 0 && rating <= 10.0 else {
                return nil
            }
            let percent = Int((rating * 10.0).rounded())
            guard (1...100).contains(percent) else { return nil }
            let votes = dto.votes.flatMap { $0 > 0 ? $0 : nil }
            return (target.cacheKey, TraktParsedRating(percent: percent, votes: votes))
        }
    }

    // MARK: - Pure HTML & JSON Parsers (Testable Nonisolated)

    nonisolated static func parseRottenTomatoesHTML(_ html: String) -> RottenTomatoesParsedScores? {
        var critics: Int?
        var audience: Int?

        if let cRange = html.range(of: #""criticsScore":\s*\{[^}]+\}"#, options: .regularExpression) {
            let block = String(html[cRange])
            if let pct = firstCapturedInt(in: block, pattern: #""scorePercent"\s*:\s*"(\d{1,3})%""#),
               (1...100).contains(pct) {
                critics = pct
            }
        }
        if critics == nil, let ldVal = extractJSONLDAggregateRating(from: html) {
            let rounded = Int(ldVal.rounded())
            if (1...100).contains(rounded) {
                critics = rounded
            }
        }
        if let aRange = html.range(of: #""audienceScore":\s*\{[^}]+\}"#, options: .regularExpression) {
            let block = String(html[aRange])
            if let pct = firstCapturedInt(in: block, pattern: #""scorePercent"\s*:\s*"(\d{1,3})%""#),
               (1...100).contains(pct) {
                audience = pct
            }
        }
        guard critics != nil || audience != nil else { return nil }
        return RottenTomatoesParsedScores(critics: critics, audience: audience)
    }

    nonisolated static func parseMetacriticHTML(_ html: String) -> Int? {
        guard let val = extractJSONLDAggregateRating(from: html) else { return nil }
        let score = Int(val.rounded())
        return (1...100).contains(score) ? score : nil
    }

    nonisolated static func parseLetterboxdHTML(_ html: String) -> Double? {
        guard let val = extractJSONLDAggregateRating(from: html),
              val > 0.1 && val <= 5.0 else {
            return nil
        }
        return val
    }

    // MARK: - Shared Helpers

    private func boundedMap<Target: Sendable, Output: Sendable>(
        targets: [Target],
        maxConcurrent: Int,
        work: @escaping @Sendable (Target) async -> (String, Output)?
    ) async -> [String: Output] {
        guard !targets.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, Output)?.self) { group in
            var nextIdx = 0
            var results: [String: Output] = [:]

            while nextIdx < min(maxConcurrent, targets.count) {
                let target = targets[nextIdx]
                group.addTask { await work(target) }
                nextIdx += 1
            }

            for await outcome in group {
                if let (key, val) = outcome {
                    results[key] = val
                }
                if nextIdx < targets.count {
                    let target = targets[nextIdx]
                    group.addTask { await work(target) }
                    nextIdx += 1
                }
            }
            return results
        }
    }

    private nonisolated static func parseNumerator(_ text: String, expectedDenominator: Int) -> Double? {
        let parts = text.split(separator: "/")
        guard parts.count == 2,
              let denom = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              Int(denom.rounded()) == expectedDenominator,
              let num = Double(parts[0].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }
        return num
    }

    private nonisolated static func firstCapturedInt(in text: String, pattern: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[range])
    }

    private nonisolated static func extractJSONLDAggregateRating(from html: String) -> Double? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<script\b[^>]*type="application/ld\+json"[^>]*>(.*?)</script>"#,
            options: [.dotMatchesLineSeparators, .caseInsensitive]
        ) else {
            return nil
        }
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        for match in matches {
            guard match.numberOfRanges >= 2,
                  let range = Range(match.range(at: 1), in: html) else { continue }
            let jsonStr = String(html[range])
                .replacingOccurrences(of: "/* <![CDATA[ */", with: "")
                .replacingOccurrences(of: "/* ]]> */", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = jsonStr.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else {
                continue
            }
            if let found = findAggregateRatingValue(in: obj) {
                return found
            }
        }
        return nil
    }

    private nonisolated static func findAggregateRatingValue(in node: Any) -> Double? {
        if let dict = node as? [String: Any] {
            if let agg = dict["aggregateRating"] as? [String: Any] {
                if let n = agg["ratingValue"] as? NSNumber {
                    return n.doubleValue
                }
                if let s = agg["ratingValue"] as? String, let d = Double(s.trimmingCharacters(in: .whitespaces)) {
                    return d
                }
            }
            if let graph = dict["@graph"] {
                return findAggregateRatingValue(in: graph)
            }
        } else if let arr = node as? [Any] {
            for item in arr {
                if let found = findAggregateRatingValue(in: item) {
                    return found
                }
            }
        }
        return nil
    }

    private nonisolated static func mapDoubanRegionToEnglishCountry(_ region: String?) -> String? {
        guard let raw = region?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let first = raw.split(separator: "/").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? raw
        let map: [String: String] = [
            "美国": "United States",
            "英国": "United Kingdom",
            "中国大陆": "China",
            "中国香港": "Hong Kong",
            "中国台湾": "Taiwan",
            "日本": "Japan",
            "韩国": "South Korea",
            "泰国": "Thailand",
            "法国": "France",
            "德国": "Germany",
            "加拿大": "Canada",
            "澳大利亚": "Australia",
            "意大利": "Italy",
            "西班牙": "Spain"
        ]
        return map[first] ?? first
    }
}

// MARK: - Network DTOs

private struct MDBListEntryDTO: Decodable {
    struct IDsDTO: Decodable {
        let imdb: String?
        let tmdb: Int?
    }

    struct RatingItemDTO: Decodable {
        let source: String
        let value: Double?
        let score: Int?
        let votes: Int?
    }

    let imdbid: String?
    let tmdbid: Int?
    let ids: IDsDTO?
    let score: Int?
    let country: String?
    let ratings: [RatingItemDTO]?

    func toMultiPlatformRatings() -> MultiPlatformRatings {
        let parsedCountries = country.map { raw in
            raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        var result = MultiPlatformRatings(
            mdblistScore: score,
            imdbId: imdbid ?? ids?.imdb,
            countries: (parsedCountries?.isEmpty == false) ? parsedCountries : nil,
            mdblistFetched: true,
            fetchedAt: Date()
        )
        for r in ratings ?? [] {
            let src = r.source.lowercased()
            switch src {
            case "imdb":
                if let v = r.value, v > 0 { result.imdb = v }
                if let votes = r.votes, votes > 0 { result.imdbVotes = votes }
            case "tmdb":
                if let v = r.value, v > 0 {
                    result.tmdb = v > 10 ? (v / 10.0) : v
                } else if let s = r.score, s > 0 {
                    result.tmdb = Double(s) / 10.0
                }
                if let votes = r.votes, votes > 0 { result.tmdbVotes = votes }
            case "tomatoes", "rottentomatoes":
                if let v = r.value, v > 0 { result.rottenTomatoesCritics = Int(v.rounded()) }
                else if let s = r.score, s > 0 { result.rottenTomatoesCritics = s }
            case "tomatoesaudience", "popcorn", "rottentomatoesaudience":
                if let v = r.value, v > 0 { result.rottenTomatoesAudience = Int(v.rounded()) }
                else if let s = r.score, s > 0 { result.rottenTomatoesAudience = s }
            case "trakt":
                if let v = r.value, v > 0 { result.trakt = Int(v.rounded()) }
                else if let s = r.score, s > 0 { result.trakt = s }
                if let votes = r.votes, votes > 0 { result.traktVotes = votes }
            case "metacritic":
                if let v = r.value, v > 0 { result.metacritic = Int(v.rounded()) }
                else if let s = r.score, s > 0 { result.metacritic = s }
            case "letterboxd":
                if let v = r.value, v > 0 { result.letterboxd = v }
                else if let s = r.score, s > 0 { result.letterboxd = Double(s) / 20.0 }
            case "rogerebert":
                if let v = r.value, v > 0 && v <= 4.0 { result.rogerEbert = v }
            default:
                break
            }
        }
        return result
    }
}

private struct TMDBFindResponseDTO: Decodable {
    struct Entry: Decodable { let id: Int? }
    let movieResults: [Entry]?
    let tvResults: [Entry]?

    enum CodingKeys: String, CodingKey {
        case movieResults = "movie_results"
        case tvResults = "tv_results"
    }
}

private struct TMDBDetailWithExternalDTO: Decodable {
    struct ExternalIDs: Decodable {
        let imdbId: String?
        let wikidataId: String?

        enum CodingKeys: String, CodingKey {
            case imdbId = "imdb_id"
            case wikidataId = "wikidata_id"
        }
    }

    struct Country: Decodable {
        let name: String?
    }

    let voteAverage: Double?
    let voteCount: Int?
    let externalIds: ExternalIDs?
    let productionCountries: [Country]?
    let originCountry: [String]?

    enum CodingKeys: String, CodingKey {
        case voteAverage = "vote_average"
        case voteCount = "vote_count"
        case externalIds = "external_ids"
        case productionCountries = "production_countries"
        case originCountry = "origin_country"
    }
}

private struct CinemetaMetaResponseDTO: Decodable {
    struct MetaDTO: Decodable {
        let imdbRating: String?
        let awards: String?
        let country: String?
    }
    let meta: MetaDTO?
}

private struct DoubanAbstractResponseDTO: Decodable {
    struct SubjectDTO: Decodable {
        let rate: String?
        let region: String?
    }
    let subject: SubjectDTO?
}

private struct TraktRatingsResponseDTO: Decodable {
    let rating: Double?
    let votes: Int?
}
