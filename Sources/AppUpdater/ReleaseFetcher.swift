import Foundation

/// Public release checks must also work when a shared network exhausts GitHub's anonymous API quota.
enum ReleaseFetcher {
    typealias Sender = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static func fetch(_ url: URL, assetName: String, userAgent: String,
                      tagPrefix: String? = nil,
                      protocolClasses: [AnyClass]? = nil) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        let session = URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await fetch(url, assetName: assetName, userAgent: userAgent, tagPrefix: tagPrefix) { request in
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
            return (data, response)
        }
    }

    static func fetch(_ url: URL, assetName: String, userAgent: String,
                      tagPrefix: String? = nil, send: Sender) async throws -> (Data, Int) {
        try Task.checkCancellation()
        func request(_ url: URL, method: String = "GET") -> URLRequest {
            var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            r.httpMethod = method
            r.httpShouldHandleCookies = false
            r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            if method == "GET" { r.setValue(url.host == "api.github.com" ? "application/vnd.github+json" : "text/html", forHTTPHeaderField: "Accept") }
            return r
        }
        let (data, response) = try await send(request(url))
        if response.statusCode == 200 { return (data, 200) }
        let failure = Failure.response(response)
        let prefix = tagPrefix.flatMap { $0.isEmpty ? nil : $0 }
        let isLatestEndpoint = url.query == nil && url.pathComponents.count == 6
            && url.pathComponents[4] == "releases" && url.pathComponents[5] == "latest"
        let isSharedListEndpoint = prefix != nil && url.query == "per_page=100"
            && url.pathComponents.count == 5 && url.pathComponents[4] == "releases"
        // A public web fallback is stable-only. Never substitute it for a beta query.
        guard [403, 429].contains(response.statusCode),
              url.scheme == "https", url.host == "api.github.com",
              url.pathComponents.count >= 5, url.pathComponents[1] == "repos",
              (isLatestEndpoint || isSharedListEndpoint),
              url.pathComponents[2...3].allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              assetName == (assetName as NSString).lastPathComponent,
              !assetName.contains("\\"), ["dmg", "zip"].contains((assetName as NSString).pathExtension.lowercased())
        else { throw failure }
        let owner = url.pathComponents[2], repository = url.pathComponents[3]
        let base = URL(string: "https://github.com/\(owner)/\(repository)/releases")!
        do {
            let tag: String
            let page: URL
            if let prefix, isSharedListEndpoint {
                guard prefix.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else { throw failure }
                let (htmlData, listResponse) = try await send(request(base, method: "GET"))
                guard listResponse.statusCode == 200, let finalList = listResponse.url,
                      trusted(finalList, hosts: ["github.com"]),
                      let foundTag = newestStableTag(in: htmlData, owner: owner, repository: repository, prefix: prefix)
                else { throw failure }
                tag = foundTag
                page = base.appendingPathComponent("tag").appendingPathComponent(tag)
            } else {
                let (_, latest) = try await send(request(base.appendingPathComponent("latest"), method: "HEAD"))
                guard latest.statusCode == 200, let latestPage = latest.url,
                      trusted(latestPage, hosts: ["github.com"]), latestPage.query == nil, latestPage.fragment == nil,
                      latestPage.pathComponents.count == 6,
                      Array(latestPage.pathComponents[1...4]) == [owner, repository, "releases", "tag"] else { throw failure }
                tag = latestPage.lastPathComponent
                page = latestPage
            }
            let unprefixed = prefix.map { String(tag.dropFirst($0.count)) } ?? tag
            let version = String((unprefixed.first == "v" || unprefixed.first == "V") ? unprefixed.dropFirst() : unprefixed[...])
            guard !version.isEmpty, version.split(separator: ".", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { throw failure }
            let name = (assetName as NSString).deletingPathExtension, ext = (assetName as NSString).pathExtension
            #if arch(arm64)
            let architecture = "arm64"
            #else
            let architecture = "x86_64"
            #endif
            let candidates = ["\(name)-\(version)-\(architecture).\(ext)", "\(name)-\(version)-universal.\(ext)",
                              "\(name)-\(version).\(ext)", "\(name)-\(architecture).\(ext)", assetName]
            for candidate in candidates {
                try Task.checkCancellation()
                let asset = base.appendingPathComponent("download").appendingPathComponent(tag).appendingPathComponent(candidate)
                let (_, probe) = try await send(request(asset, method: "HEAD"))
                if probe.statusCode == 404 { continue }
                guard probe.statusCode == 200, let final = probe.url,
                      trusted(final, hosts: ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]),
                      final.host != "github.com" || (final.path == asset.path && final.query == nil),
                      probe.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("text/html") != true else { throw failure }
                // Use the existing parser and installer trust boundary. Normalizing the asset name also supports older hosts.
                let release: [String: Any] = ["tag_name": tag, "draft": false, "prerelease": false,
                    "html_url": page.absoluteString,
                    "body": "",
                    "assets": [["name": assetName, "browser_download_url": asset.absoluteString]]]
                let payload: Any = isSharedListEndpoint ? [release] : release
                return (try JSONSerialization.data(withJSONObject: payload), 200)
            }
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw error }
        catch { throw failure }
        throw failure
    }

    private static func newestStableTag(in htmlData: Data, owner: String, repository: String, prefix: String) -> String? {
        guard htmlData.count <= 2 * 1024 * 1024,
              let html = String(data: htmlData, encoding: .utf8) else { return nil }
        let escapedOwner = NSRegularExpression.escapedPattern(for: owner)
        let escapedRepo = NSRegularExpression.escapedPattern(for: repository)
        let escapedPrefix = NSRegularExpression.escapedPattern(for: prefix)
        let pattern = "/\(escapedOwner)/\(escapedRepo)/releases/tag/(\(escapedPrefix)[vV]?[0-9]+(?:\\.[0-9]+)*)(?=[\"/?#\\s<>])"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var bestTag: String?
        var bestVersion: String?
        for match in matches {
            guard let range = Range(match.range(at: 1), in: html) else { continue }
            let tag = String(html[range])
            let unprefixed = String(tag.dropFirst(prefix.count))
            let version = String((unprefixed.first == "v" || unprefixed.first == "V") ? unprefixed.dropFirst() : unprefixed[...])
            guard ReleaseInfo.versionsMatch(version, version), !ReleaseInfo.isBeta(version) else { continue }
            if bestVersion == nil || ReleaseInfo.isNewer(version, than: bestVersion!) {
                bestVersion = version
                bestTag = tag
            }
        }
        return bestTag
    }

    private static func trusted(_ url: URL, hosts: Set<String>) -> Bool {
        url.scheme == "https" && hosts.contains(url.host ?? "") && url.user == nil && url.password == nil
            && (url.port == nil || url.port == 443)
    }

    static func redirected(_ request: URLRequest, original: URLRequest) -> URLRequest? {
        guard let url = request.url, let origin = original.url else { return nil }
        let discovery = original.httpMethod == "HEAD" && origin.path.hasSuffix("/releases/latest")
        let hosts: Set<String> = discovery ? ["github.com"]
            : (origin.host == "api.github.com" ? ["api.github.com"] : ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"])
        guard trusted(url, hosts: hosts) else { return nil }
        if discovery {
            guard url.pathComponents.count >= 3,
                  Array(url.pathComponents.prefix(3)) == Array(origin.pathComponents.prefix(3)) else { return nil }
        }
        var result = request
        if original.httpMethod == "HEAD" { result.httpMethod = "HEAD"; result.httpBody = nil }
        return result
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(task.originalRequest.flatMap { ReleaseFetcher.redirected(request, original: $0) })
        }
    }

    enum Failure: LocalizedError {
        case invalidResponse, limited(Date?), http(Int)
        static func response(_ response: HTTPURLResponse) -> Failure {
            if response.statusCode == 429 || (response.statusCode == 403 && response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
                let retryAfter = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    .flatMap { $0.isFinite && $0 >= 0 ? Date.now.addingTimeInterval($0) : nil }
                let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init)
                    .flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
                return .limited([retryAfter, reset].compactMap { $0 }.max())
            }
            return .http(response.statusCode)
        }
        var errorDescription: String? {
            switch self {
            case .invalidResponse: return "GitHub returned an unreadable update response. Try again later."
            case .limited(let reset):
                let retry = reset.map { " Try again after " + DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short) + "." } ?? " Try again later."
                return "GitHub has temporarily limited update checks from this network." + retry + " You can still view releases on GitHub."
            case .http(let code): return "GitHub couldn't provide the update information (HTTP \(code)). Try again later."
            }
        }
    }
}
