import Foundation
import DonbyCore

extension AppUpdateManager {
    private static let autoCheckSuccessInterval: TimeInterval = 4 * 60 * 60
    private static let autoCheckFailureRetryInterval: TimeInterval = 10 * 60
    private static let initialStartupRetryDelaySeconds: UInt64 = 45

    public func startAutoUpdateMonitoring() {
        guard autoCheckLoopTask == nil else { return }
        autoCheckLoopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.checkForUpdatesIfAutoEnabled(force: true)

            if !Task.isCancelled && self.autoCheckEnabled && !self.lastAutoCheckSucceeded {
                try? await Task.sleep(nanoseconds: Self.initialStartupRetryDelaySeconds * 1_000_000_000)
                if !Task.isCancelled {
                    await self.checkForUpdatesIfAutoEnabled(force: true)
                }
            }

            while !Task.isCancelled {
                let sleepSeconds = UInt64(Self.autoCheckSuccessInterval)
                try? await Task.sleep(nanoseconds: sleepSeconds * 1_000_000_000)
                guard !Task.isCancelled else { break }
                await self.checkForUpdatesIfAutoEnabled(force: false)
            }
        }
    }

    public func checkForUpdatesIfAutoEnabled(force: Bool = false) async {
        guard autoCheckEnabled else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !force && lastAutoCheckAttemptUptime > 0 {
            let requiredInterval = lastAutoCheckSucceeded
                ? Self.autoCheckSuccessInterval
                : Self.autoCheckFailureRetryInterval
            if (now - lastAutoCheckAttemptUptime) < requiredInterval {
                return
            }
        }
        await checkForUpdates(manual: false)
    }

    public func checkForUpdatesOnAppActiveIfNeeded() async {
        await checkForUpdatesIfAutoEnabled(force: false)
    }

    public func consumePendingAutoPromptIfAvailable() -> Bool {
        guard hasPendingAutoPrompt, let release = availableRelease else { return false }
        guard release.version != skippedVersion else {
            hasPendingAutoPrompt = false
            return false
        }
        hasPendingAutoPrompt = false
        lastPromptedVersionInSession = release.version
        showUpdatePromptSheet = true
        return true
    }

    public func checkForUpdates(manual: Bool) async {
        guard !isBusy else { return }
        state = .checking
        lastAutoCheckAttemptUptime = ProcessInfo.processInfo.systemUptime

        do {
            guard let release = try await fetchLatestReleaseInfo() else {
                lastCheckTimestamp = Date().timeIntervalSince1970
                lastAutoCheckSucceeded = true
                availableRelease = nil
                hasPendingAutoPrompt = false
                state = .upToDate(currentVersion: Self.currentVersion)
                return
            }
            lastCheckTimestamp = Date().timeIntervalSince1970
            lastAutoCheckSucceeded = true

            if AppVersionComparator.isVersion(release.version, newerThan: Self.currentVersion) {
                availableRelease = release
                state = .available(release)
                DonbyLogger.shared.log(
                    "检测到 Donby 新版本 v\(release.version) (当前 v\(Self.currentVersion), 通道 \(updateChannel.rawValue))",
                    level: .info,
                    subsystem: "Updater"
                )
                if !manual && release.version != skippedVersion && release.version != lastPromptedVersionInSession {
                    hasPendingAutoPrompt = true
                }
            } else {
                availableRelease = nil
                hasPendingAutoPrompt = false
                state = .upToDate(currentVersion: Self.currentVersion)
                DonbyLogger.shared.log("当前版本 v\(Self.currentVersion) 已是最新", level: .info, subsystem: "Updater")
            }
        } catch {
            lastAutoCheckSucceeded = false
            DonbyLogger.shared.log("检查更新失败: \(error.localizedDescription)", level: .warning, subsystem: "Updater")
            if manual {
                state = .error(message: L10n.f("update.error.checkFailed", "检查更新失败：%@", String(describing: error.localizedDescription)))
            } else {
                state = availableRelease.map { .available($0) } ?? .idle
            }
        }
    }

    private func makeNoCacheRequest(url: URL, timeout: TimeInterval = 15, gitHubAPI: Bool = false) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.setValue("Donby/\(Self.currentVersion)", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if gitHubAPI {
            req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        return req
    }

    func fetchLatestReleaseInfo() async throws -> AppReleaseInfo? {
        let preferredArch = DonbyAppInfo.preferredUpdateArchitecture
        let channel = updateChannel

        if channel == .prerelease {
            let listReq = makeNoCacheRequest(url: Self.githubReleasesListAPI, timeout: 15, gitHubAPI: true)
            if let (data, response) = try? await URLSession.shared.data(for: listReq),
               let http = response as? HTTPURLResponse {
                if http.statusCode == 404 {
                    return nil
                }
                if (200...299).contains(http.statusCode),
                   let parsed = try? AppVersionComparator.parseGitHubReleasesList(
                       data: data,
                       preferredArch: preferredArch,
                       includePrereleases: true
                   ),
                   parsed.preferredUpdateAsset != nil {
                    return parsed
                }
            }

            // Rate-limit-free pre-release fallback: GitHub's public releases.atom feed + per-tag latest.json
            if let atomRelease = await fetchLatestFromAtomFeed(preferredArch: preferredArch, includePrereleases: true) {
                return atomRelease
            }
        }

        let req = makeNoCacheRequest(url: Self.githubLatestReleaseAPI, timeout: 15, gitHubAPI: true)
        if let (data, response) = try? await URLSession.shared.data(for: req),
           let http = response as? HTTPURLResponse {
            if http.statusCode == 404 {
                return nil
            }
            if (200...299).contains(http.statusCode),
               let parsed = try? AppVersionComparator.parseGitHubLatestRelease(data: data, preferredArch: preferredArch),
               parsed.preferredUpdateAsset != nil {
                return parsed
            }
        }

        // Static release manifest fallback avoids REST API rate limits (403/429) and transient API issues
        let staticReq = makeNoCacheRequest(url: Self.githubStaticManifestURL, timeout: 15, gitHubAPI: false)
        let (manifestData, manifestResp) = try await URLSession.shared.data(for: staticReq)
        guard let http = manifestResp as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 404 {
            return nil
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "DonbyUpdater", code: http.statusCode, userInfo: [
                NSLocalizedDescriptionKey: L10n.f("update.error.httpStatus", "GitHub 更新源返回状态码 %@", String(describing: http.statusCode))
            ])
        }
        let parsedStatic = try AppVersionComparator.parseStaticManifestJSON(data: manifestData, preferredArch: preferredArch)
        if parsedStatic.preferredUpdateAsset != nil {
            return parsedStatic
        }
        return await fetchLatestFromAtomFeed(preferredArch: preferredArch, includePrereleases: false)
    }

    private func fetchLatestFromAtomFeed(preferredArch: String, includePrereleases: Bool) async -> AppReleaseInfo? {
        let atomReq = makeNoCacheRequest(url: Self.githubReleasesAtomURL, timeout: 15, gitHubAPI: false)
        guard let (atomData, atomResp) = try? await URLSession.shared.data(for: atomReq),
              let atomHTTP = atomResp as? HTTPURLResponse,
              (200...299).contains(atomHTTP.statusCode) else {
            return nil
        }
        let candidates = AppVersionComparator.parseGitHubReleasesAtomEntries(data: atomData)
            .filter { includePrereleases || !$0.isPrerelease }
            .prefix(4)
        for entry in candidates {
            let manifestURL = Self.githubReleasesPageURL
                .appendingPathComponent("download")
                .appendingPathComponent(entry.tagName)
                .appendingPathComponent("latest.json")
            let req = makeNoCacheRequest(url: manifestURL, timeout: 15, gitHubAPI: false)
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let parsed = try? AppVersionComparator.parseStaticManifestJSON(
                      data: data,
                      preferredArch: preferredArch,
                      titleOverride: entry.title,
                      isPrerelease: entry.isPrerelease
                  ),
                  parsed.preferredUpdateAsset != nil else {
                continue
            }
            return parsed
        }
        return nil
    }
}
