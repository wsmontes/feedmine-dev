import Foundation

/// Where the full version of a declared thumbnail usually is.
///
/// Feeds name the small copy a site made for its own lists. These are guesses: the address may not exist,
/// so whoever asks for one falls back to the address the feed declared.
public enum LargerPicture {
    /// A side, in pixels, that is already enough for a card.
    private static let enough = 1200

    /// The addresses worth trying before `url`, best first.
    public static func addresses(for url: URL) -> [URL] {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let host = parts.host?.lowercased() else { return [] }
        if let video = videoSizes(of: parts, host: host) { return video }

        // A signed address answers only as it was written.
        let query = parts.percentEncodedQueryItems ?? []
        if query.contains(where: { isSignature($0.name.lowercased()) }) { return [] }

        if host.hasSuffix(".blogspot.com") || host == "blogger.googleusercontent.com" {
            if let size = parts.percentEncodedPath.firstMatch(of: #/\/[sw](\d{2,4})(?:-[a-z0-9-]+)?(?=\/[^\/]+$)/#),
               let side = Int(size.output.1), side < enough {
                parts.percentEncodedPath.replaceSubrange(size.range, with: "/s1600")
            }
        } else if let size = parts.percentEncodedPath.firstMatch(
            of: #/-([1-9]\d{1,3})x[1-9]\d{1,3}(?=(?:-\d+)?\.(?:jpe?g|png|webp|avif)$)/#.ignoresCase()
        ), let side = Int(size.output.1), side < enough {
            parts.percentEncodedPath.removeSubrange(size.range)
        }

        let sizes = query.filter { sizeNames.contains($0.name.lowercased()) && Int($0.value ?? "") != nil }
        if !sizes.isEmpty, !sizes.contains(where: { Int($0.value ?? "") ?? 0 >= enough }) {
            let kept = query.filter { !sizes.contains($0) }
            parts.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        }

        guard let larger = parts.url, larger.absoluteString != url.absoluteString else { return [] }
        return [larger]
    }

    private static let sizeNames: Set<String> = [
        "w", "h", "width", "height", "largura", "altura", "ancho", "alto", "size", "maxwidth", "maxheight",
    ]

    private static func isSignature(_ name: String) -> Bool {
        name.hasPrefix("x-amz-") || [
            "s", "sig", "sign", "signature", "token", "hash", "hmac", "itok", "auth", "expires", "key-pair-id",
        ].contains(name)
    }

    /// YouTube keeps one picture per video in several sizes; the two largest exist only for some videos.
    private static func videoSizes(of parts: URLComponents, host: String) -> [URL]? {
        guard host.wholeMatch(of: #/i\d*\.ytimg\.com|img\.youtube\.com/#) != nil,
              let match = parts.path.wholeMatch(of: #/\/vi\/([\w-]+)\/(\w+)\.jpg/#) else { return nil }
        let sizes = ["maxresdefault", "hq720", "sddefault"]
        return sizes.prefix { $0 != match.output.2 }.compactMap {
            URL(string: "https://i.ytimg.com/vi/\(match.output.1)/\($0).jpg")
        }
    }
}
