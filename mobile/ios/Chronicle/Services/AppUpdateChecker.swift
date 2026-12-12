import Foundation

enum AppUpdateChecker {
    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    static var currentDisplayVersion: String {
        "\(currentVersion) (\(currentBuild))"
    }
}

#if ENABLE_SELF_HOSTED_OTA
struct AppReleaseManifest: Decodable, Equatable {
    let version: String
    let build: String
    let manifestUrl: String
    let publishedAt: String?
    let notes: String?
}

enum AppUpdateError: LocalizedError {
    case missingServerHost
    case invalidResponse(Int)
    case invalidInstallURL

    var errorDescription: String? {
        switch self {
        case .missingServerHost:
            return "Configure a Chronicle server URL first."
        case .invalidResponse(let status):
            return "Update server returned HTTP \(status)."
        case .invalidInstallURL:
            return "Could not build the iOS OTA install link."
        }
    }
}

extension AppUpdateChecker {
    static let defaultOtaPort = 9451

    static func latestJsonURL(forBackendURL raw: String, port: Int = defaultOtaPort) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = URLComponents(string: trimmed),
              let host = parsed.host,
              !host.isEmpty else {
            return nil
        }

        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = host
        comps.port = port
        comps.path = "/latest.json"
        return comps.url
    }

    static func installURL(forManifestURL manifestURL: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encoded = manifestURL.addingPercentEncoding(withAllowedCharacters: allowed) else {
            return nil
        }
        return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
    }

    static func isUpdateAvailable(
        remote: AppReleaseManifest,
        currentVersion: String = currentVersion,
        currentBuild: String = currentBuild
    ) -> Bool {
        if let remoteBuildInt = Int(remote.build), let currentBuildInt = Int(currentBuild) {
            if remoteBuildInt != currentBuildInt {
                return remoteBuildInt > currentBuildInt
            }
        }
        return remote.version.compare(currentVersion, options: .numeric) == .orderedDescending
    }

    static func fetchLatest(fromBackendURL backendURL: String) async throws -> AppReleaseManifest {
        guard let url = latestJsonURL(forBackendURL: backendURL) else {
            throw AppUpdateError.missingServerHost
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw AppUpdateError.invalidResponse(http.statusCode)
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(AppReleaseManifest.self, from: data)
    }
}
#endif
