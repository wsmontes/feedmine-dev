import FeedConnectorSyndication
import Foundation

// MARK: - Bounded Download (P1-12)

/// Byte ceilings for user-controlled network responses.
private enum DownloadLimit {
    static let feedDiscoveryHTML = 256_000  // HTML page for feed discovery

    static let lookupJSON = 1_000_000       // iTunes lookup response — JSON, tiny
    static let episodesJSON = 4_000_000     // up to 200 episodes with their descriptions
}

/// Download with a byte ceiling. Streams the response body and aborts
/// as soon as `maxBytes` is exceeded — content is never fully buffered
/// before the guard. Also checks `Content-Length` ahead of transfer when
/// the header is present, rejecting oversized responses before the first
/// byte arrives.
private func boundedDownload(from url: URL, maxBytes: Int, session: URLSession = .shared) async throws -> (Data, HTTPURLResponse) {
    var request = URLRequest(url: url)
    request.timeoutInterval = 10

    let body = try await session.body(for: request, upTo: maxBytes, if: { $0.expectedContentLength <= Int64(maxBytes) })
    guard let http = body.response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    guard !body.isCut, http.expectedContentLength <= Int64(maxBytes) else { throw URLError(.cannotParseResponse) }
    return (body.data, http)
}

// MARK: - Resolve Result

struct ResolvedFeed: Sendable {
    let feedURL: String
    let title: String?
    let sourceURL: String      // Original URL that was resolved
    let mediaKind: MediaKind
}

enum ResolveError: Sendable {
    case noFeedFound
    case unreachable
    case timeout
    case invalidURL
}

struct ResolveResult: Sendable {
    let source: ClassifiedURL
    let feeds: [ResolvedFeed]
    let error: ResolveError?

    static func success(_ source: ClassifiedURL, feeds: [ResolvedFeed]) -> ResolveResult {
        ResolveResult(source: source, feeds: feeds, error: nil)
    }
    static func failure(_ source: ClassifiedURL, _ error: ResolveError) -> ResolveResult {
        ResolveResult(source: source, feeds: [], error: error)
    }
}

// MARK: - URL Resolver

/// Resolves classified URLs into actual feed URLs.
/// Handles: websites (feed discovery), YouTube (channel/video/playlist),
/// GitHub (releases/commits), podcasts (Apple lookup), direct feeds, OPMLs.
actor URLResolver {
    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
            return
        }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        config.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"
        ]
        self.session = URLSession(configuration: config)
    }

    /// Resolve a batch of classified URLs into feed URLs.
    /// Runs up to 5 concurrent resolutions.
    func resolveAll(_ classified: [ClassifiedURL]) async -> [ResolveResult] {
        await withTaskGroup(of: ResolveResult.self, returning: [ResolveResult].self) { group in
            var results: [ResolveResult] = []
            var started = 0
            let maxConcurrent = 5
            var iterator = classified.makeIterator()

            while started < maxConcurrent, let item = iterator.next() {
                group.addTask { await self.resolve(item) }
                started += 1
            }
            while let result = await group.next() {
                results.append(result)
                if let item = iterator.next() {
                    group.addTask { await self.resolve(item) }
                }
            }
            return results
        }
    }

    /// Resolve a single classified URL.
    func resolve(_ classified: ClassifiedURL) async -> ResolveResult {
        switch classified.kind {
        case .feed, .website:
            return await discoverFeeds(classified)
        case .youtube:
            return await resolveYouTube(classified)
        case .github:
            return await resolveGitHub(classified)
        case .podcast:
            return await resolvePodcast(classified)
        case .opml:
            // OPMLs are handled separately by ImportPipeline
            return .success(classified, feeds: [])
        case .unknown:
            // Try website discovery as fallback
            return await discoverFeeds(classified)
        }
    }

    /// Probe candidate feed URLs in parallel. Returns the first URL that
    /// responds with a valid feed, cancelling all remaining probes.
    // P2-14: Distinguish deadline expiry from a failed probe so the deadline
    // actually cancels the remaining search rather than continuing silently.
    private enum ProbeEvent: Sendable {
        case match(String)
        case miss
        case deadline
    }

    private func firstMatchingFeed(_ candidates: [String], maxConcurrent: Int, deadlineSeconds: Int) async -> String? {
        await withTaskGroup(of: ProbeEvent.self) { group in
            var iterator = candidates.makeIterator()
            var started = 0
            let cap = max(1, maxConcurrent)

            // Deadline task — fires once and signals the group to stop.
            group.addTask {
                try? await Task.sleep(for: .seconds(deadlineSeconds))
                return .deadline
            }

            // Prime the window
            var pending = 0
            while started < cap, let candidate = iterator.next() {
                group.addTask {
                    await self.answersWithAFeed(candidate) ? .match(candidate) : .miss
                }
                started += 1
                pending += 1
            }

            while let event = await group.next() {
                switch event {
                case .match(let url):
                    group.cancelAll()
                    return url
                case .deadline:
                    group.cancelAll()
                    return nil
                case .miss:
                    pending -= 1
                    if let candidate = iterator.next() {
                        group.addTask {
                            await self.answersWithAFeed(candidate) ? .match(candidate) : .miss
                        }
                        pending += 1
                    } else if pending == 0 {
                        // Every candidate has answered and none is a feed. The timeout task would otherwise
                        // hold the caller for the rest of the budget with nothing left to probe — the common
                        // case (a site with no feed) paid the full 8 s of discovery latency for no answer
                        // (S20). Cancelling here ends the group and its deadline child.
                        group.cancelAll()
                        return nil
                    }
                }
            }
            return nil
        }
    }

    // MARK: - Feed Probe

    // MARK: - Feed Discovery (Website → Feed URL)

    private func discoverFeeds(_ classified: ClassifiedURL) async -> ResolveResult {
        let url = classified.url

        // Strategy 1: the address itself is a feed, whatever its name says, or a page that names its feeds.
        let page = await firstPart(of: url)
        if let page, page.looksLikeFeedData {
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: url.absoluteString, title: nil, sourceURL: classified.raw, mediaKind: .text)
            ])
        }
        if let page, let htmlFeeds = parseHTMLForFeeds(page, at: url), !htmlFeeds.isEmpty {
            return .success(classified, feeds: htmlFeeds)
        }

        // Strategy 2: Try common feed paths in parallel (max 3 concurrent).
        // Cancel remaining probes as soon as the first valid feed is found.
        let root = "\(url.scheme ?? "https")://\(url.host ?? "")"
        let commonPaths = ["/feed", "/rss", "/atom.xml", "/feed.xml", "/rss.xml",
                          "/index.xml", "/feed/", "/feeds/posts/default", "/?feed=rss2"]
        let candidates = commonPaths.map { root + $0 }

        if let firstMatch = await firstMatchingFeed(candidates, maxConcurrent: 3, deadlineSeconds: 8) {
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: firstMatch, title: nil, sourceURL: classified.raw, mediaKind: .text)
            ])
        }

        return .failure(classified, page == nil ? .unreachable : .noFeedFound)
    }

    /// The start of a page: its head names the feeds, and a feed says it is one in its first lines.
    private func firstPart(of url: URL) async -> Data? {
        let body = try? await session.body(
            for: URLRequest(url: url),
            upTo: DownloadLimit.feedDiscoveryHTML,
            until: { $0.count >= 500 && $0.prefix(500).looksLikeFeedData }
        )
        guard let body, let http = body.response as? HTTPURLResponse, (200...299).contains(http.statusCode)
        else { return nil }
        return body.data
    }

    /// Parse HTML page for <link rel="alternate" type="application/rss+xml">
    private func parseHTMLForFeeds(_ page: Data, at url: URL) -> [ResolvedFeed]? {
        // Not a strict decode: the page may be cut inside a character.
        let html = String(decoding: page, as: UTF8.self)

        var feeds: [ResolvedFeed] = []
        let pattern = #"<link[^>]+rel\s*=\s*["']alternate["'][^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))

        for match in matches {
            guard let range = Range(match.range, in: html) else { continue }
            let tag = String(html[range])

            // Check type is RSS/Atom
            let types = ["application/rss+xml", "application/atom+xml", "application/json", "application/feed+json"]
            guard types.contains(where: { tag.lowercased().contains($0) }) else { continue }

            // Extract href
            let hrefPattern = #"href\s*=\s*["']([^"']+)["']"#
            guard let hrefRegex = try? NSRegularExpression(pattern: hrefPattern),
                  let hrefMatch = hrefRegex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
                  let hrefRange = Range(hrefMatch.range(at: 1), in: tag) else { continue }
            var href = String(tag[hrefRange])

            // Resolve relative URLs using the standard URL API.
            // Handles ../feed.xml, ./rss, ?output=rss, //cdn.example.com/feed,
            // and other edge cases that string concatenation gets wrong.
            if !href.hasPrefix("http") {
                href = URL(string: href, relativeTo: url)?.absoluteString ?? href
            }

            // Extract title
            let titlePattern = #"title\s*=\s*["']([^"']+)["']"#
            var title: String?
            if let titleRegex = try? NSRegularExpression(pattern: titlePattern),
               let titleMatch = titleRegex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)),
               let titleRange = Range(titleMatch.range(at: 1), in: tag) {
                title = String(tag[titleRange])
            }

            feeds.append(ResolvedFeed(feedURL: href, title: title, sourceURL: url.absoluteString, mediaKind: .text))
        }

        return feeds.isEmpty ? nil : feeds
    }

    // MARK: - YouTube Resolver

    private func resolveYouTube(_ classified: ClassifiedURL) async -> ResolveResult {
        let url = classified.url
        let path = url.path.lowercased()
        let components = url.pathComponents

        // youtube.com/feeds/videos.xml?channel_id=X — already a feed
        if path.contains("/feeds/") {
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: url.absoluteString, title: nil, sourceURL: classified.raw, mediaKind: .video)
            ])
        }

        // youtube.com/channel/UCxxxx
        if components.count >= 3, components[1].lowercased() == "channel" {
            let channelID = components[2]
            let feedURL = "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelID)"
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: feedURL, title: nil, sourceURL: classified.raw, mediaKind: .video)
            ])
        }

        // youtube.com/playlist?list=PLxxxx
        if let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let playlistID = queryItems.first(where: { $0.name == "list" })?.value {
            let feedURL = "https://www.youtube.com/feeds/videos.xml?playlist_id=\(playlistID)"
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: feedURL, title: nil, sourceURL: classified.raw, mediaKind: .video)
            ])
        }

        // youtube.com/@handle or youtube.com/c/name or youtube.com/user/name
        // youtube.com/watch?v=xxx (resolve channel from video page)
        // All require fetching the page to extract channel ID
        if let channelID = await extractYouTubeChannelID(url) {
            let feedURL = "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelID)"
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: feedURL, title: nil, sourceURL: classified.raw, mediaKind: .video)
            ])
        }

        return .failure(classified, .noFeedFound)
    }

    /// Fetch a YouTube page and extract the channel ID from meta tags or page data.
    private func extractYouTubeChannelID(_ url: URL) async -> String? {
        // P1-12: Bound YouTube metadata downloads to 512 KB.
        guard let (data, http) = try? await boundedDownload(
            from: url, maxBytes: 512_000, session: session
        ), (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else { return nil }

        // Try: <meta itemprop="channelId" content="UCxxxx">
        let metaPattern = #"<meta[^>]+itemprop\s*=\s*["']channelId["'][^>]+content\s*=\s*["']([^"']+)["']"#
        if let regex = try? NSRegularExpression(pattern: metaPattern),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html) {
            return String(html[range])
        }

        // Try: "channelId":"UCxxxx"
        let jsonPattern = #""channelId"\s*:\s*"(UC[^"]+)""#
        if let regex = try? NSRegularExpression(pattern: jsonPattern),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html) {
            return String(html[range])
        }

        // Try: /channel/UCxxxx in canonical or og:url
        let canonicalPattern = #"/channel/(UC[a-zA-Z0-9_-]+)"#
        if let regex = try? NSRegularExpression(pattern: canonicalPattern),
           let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let range = Range(match.range(at: 1), in: html) {
            return String(html[range])
        }

        return nil
    }

    // MARK: - GitHub Resolver

    private func resolveGitHub(_ classified: ClassifiedURL) async -> ResolveResult {
        let components = classified.url.pathComponents
        // github.com/user/repo → releases.atom
        // github.com/user → user.atom
        guard components.count >= 2 else { return .failure(classified, .invalidURL) }

        let user = components[1]
        if components.count >= 3 {
            let repo = components[2]
            // Repo: offer releases feed
            let feedURL = "https://github.com/\(user)/\(repo)/releases.atom"
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: feedURL, title: "\(repo) releases",
                            sourceURL: classified.raw, mediaKind: .text)
            ])
        } else {
            // User profile: activity feed
            let feedURL = "https://github.com/\(user).atom"
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: feedURL, title: "\(user) activity",
                            sourceURL: classified.raw, mediaKind: .text)
            ])
        }
    }

    // MARK: - Podcast Resolver

    /// True when `host` is exactly `domain` or a subdomain of it.
    /// Avoids `host.contains(domain)` which matches lookalike hosts like
    /// `fake-podcasts.apple.com.evil.org`.
    private nonisolated func hostBelongsTo(_ host: String, _ domain: String) -> Bool {
        host == domain || host.hasSuffix(".\(domain)")
    }

    private func resolvePodcast(_ classified: ClassifiedURL) async -> ResolveResult {
        let host = classified.url.host?.lowercased() ?? ""

        // Apple Podcasts: use iTunes Lookup API
        if hostBelongsTo(host, "podcasts.apple.com")
            || hostBelongsTo(host, "itunes.apple.com") {
            if let feedURL = await resolveApplePodcast(classified.url) {
                return .success(classified, feeds: [
                    ResolvedFeed(feedURL: feedURL, title: nil, sourceURL: classified.raw, mediaKind: .audio)
                ])
            }
        }

        // Anchor.fm → RSS pattern
        if hostBelongsTo(host, "anchor.fm") {
            let path = classified.url.path
            let feedURL = "https://anchor.fm\(path)/rss"
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: feedURL, title: nil, sourceURL: classified.raw, mediaKind: .audio)
            ])
        }

        // Direct podcast feed hosts (buzzsprout, simplecast, etc.) — likely already a feed
        let directFeedHosts = ["feeds.buzzsprout.com", "feeds.simplecast.com", "feeds.megaphone.fm",
                              "rss.art19.com", "feeds.transistor.fm", "feeds.acast.com",
                              "feeds.libsyn.com", "pinecast.com", "omny.fm"]
        if directFeedHosts.contains(where: { hostBelongsTo(host, $0) }) {
            return .success(classified, feeds: [
                ResolvedFeed(feedURL: classified.url.absoluteString, title: nil,
                            sourceURL: classified.raw, mediaKind: .audio)
            ])
        }

        // Fallback: try feed discovery on the page
        return await discoverFeeds(classified)
    }

    /// Resolve Apple Podcasts URL via iTunes Lookup API.
    private func resolveApplePodcast(_ url: URL) async -> String? {
        // Extract podcast ID from URL: /podcast/name/id123456
        let path = url.path
        let idPattern = #"id(\d+)"#
        guard let regex = try? NSRegularExpression(pattern: idPattern),
              let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
              let range = Range(match.range(at: 1), in: path) else { return nil }
        let podcastID = String(path[range])

        // iTunes Lookup API
        guard let lookupURL = URL(string: "https://itunes.apple.com/lookup?id=\(podcastID)&entity=podcast"),
              let (data, _) = try? await boundedDownload(
                  from: lookupURL, maxBytes: DownloadLimit.lookupJSON, session: session
              ),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]],
              let first = results.first,
              let feedURL = first["feedUrl"] as? String else { return nil }

        return feedURL
    }

    // MARK: - Probe Helper

    /// Quick check if a URL returns a valid feed (HTTP 200 + XML/JSON feed content).
    func answersWithAFeed(_ urlString: String) async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return await firstPart(of: url)?.looksLikeFeedData ?? false
    }
}

// MARK: - Apple Podcasts

/// Where Apple Podcasts has an episode. Its own link for a feed only asks the reader to follow the podcast, so Apple's
/// directory is asked by name, and only the podcast with this very feed is believed.
enum ApplePodcasts {
    struct Listing: Decodable {
        var collectionId: Int?
        var feedUrl: String?
        var collectionViewUrl: String?
        var trackName: String?
        var trackViewUrl: String?
        var episodeUrl: String?
    }
    private struct Answer: Decodable { let results: [Listing] }

    /// The episode's page, or its podcast's; nil when Apple does not have the podcast or does not answer.
    static func page(for item: FeedItem) async -> URL? {
        guard let shows = await ask("search", ["media": "podcast", "limit": "50", "term": item.sourceTitle],
                                    upTo: DownloadLimit.lookupJSON),
              let show = show(withFeed: item.sourceURL, in: shows), let id = show.collectionId else { return nil }
        let episodes = await ask("lookup", ["id": "\(id)", "entity": "podcastEpisode", "limit": "200"],
                                 upTo: DownloadLimit.episodesJSON) ?? []
        return address(episode(of: item, in: episodes)?.trackViewUrl) ?? address(show.collectionViewUrl)
    }

    static func show(withFeed feed: String, in shows: [Listing]) -> Listing? {
        shows.first { $0.feedUrl.map(bare) == bare(feed) }
    }

    static func episode(of item: FeedItem, in episodes: [Listing]) -> Listing? {
        let sound = item.audioURL.map(bare), title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return episodes.first { $0.episodeUrl != nil && $0.episodeUrl.map(bare) == sound }
            ?? episodes.first { $0.trackName?.trimmingCharacters(in: .whitespacesAndNewlines)
                .localizedCaseInsensitiveCompare(title) == .orderedSame }
    }

    /// Only a page of Apple Podcasts itself.
    static func address(_ raw: String?) -> URL? {
        raw.flatMap { URL(string: $0) }.flatMap { $0.scheme == "https" && $0.host() == "podcasts.apple.com" ? $0 : nil }
    }

    private static func bare(_ address: String) -> String {
        var text = address.lowercased()
        for start in ["https://", "http://", "www."] where text.hasPrefix(start) { text.removeFirst(start.count) }
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    private static func ask(_ service: String, _ query: [String: String], upTo limit: Int) async -> [Listing]? {
        var parts = URLComponents(string: "https://itunes.apple.com/\(service)")
        var query = query
        query["country"] = Locale.current.region?.identifier.count == 2 ? Locale.current.region?.identifier : "US"
        parts?.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts?.url, let (data, _) = try? await boundedDownload(from: url, maxBytes: limit) else { return nil }
        return try? JSONDecoder().decode(Answer.self, from: data).results
    }
}
