import Foundation
import FeedDomain
import FeedKit

/// What the wire declares about who published a representation, and which media it carries.
///
/// Both are derived from what the document *declares* and from nothing else:
///
/// * the provider is the item's own `<source url="…">`/`atom:source` when the document declares one,
///   otherwise the channel's own site link or title — the strings the document shipped, never a host
///   parsed out of an item link;
/// * a media candidate comes from an `<enclosure>` with its declared MIME type, or a Media RSS
///   `<media:content>` with its declared `medium`/`type`, or a `<media:thumbnail>`, or an
///   `itunes:image`. An element that declares neither a type nor a medium yields no candidate: the
///   connector does not invent a role from a URL's extension, which is the inference ADR-003 D14 and
///   plan §6 keep out of the canonical layer. Such an element is still kept as connector evidence by
///   the translator, so nothing is silently dropped;
/// * an item that declares no image that way has the first `<img>` its own markup shows, and an episode
///   has its programme's cover. A site's logo is never an article's image.
///
/// Nothing here decides identity, admission or publication: every value produced is a claim, and
/// Admission decides what a claim means (ADR-003 D5, D15).
public enum SyndicationAttribution {
    /// The provider key space. It is the connector's own namespace, so two connectors cannot collide on
    /// a provider key and the core never interprets the key (ADR-003 D5).
    public static let providerNamespace = SyndicationNamespace.connector

    /// The structural role a declared media type or Media RSS `medium` names, or `nil` when the
    /// declaration is not about media this runtime models.
    ///
    /// `medium` is the Media RSS vocabulary and wins when it is present, because it is a declaration
    /// about the resource's kind rather than a MIME spelling of it. An unrecognised `medium` yields no
    /// role instead of falling through to the MIME type: a document that says `medium="document"` has
    /// said what it is, and a `type="application/pdf"` must not turn it into an image.
    public static func mediaRole(mediaType: String?, medium: String?) -> MediaRole? {
        if let medium = normalized(medium) {
            switch medium {
            case "image": return .image
            case "audio": return .audio
            case "video": return .video
            case "document", "text", "data": return nil
            default: return nil
            }
        }
        guard let type = normalized(mediaType) else { return nil }
        if type.hasPrefix("audio/") { return .audio }
        if type.hasPrefix("video/") { return .video }
        if type.hasPrefix("image/") { return .image }
        return nil
    }

    // MARK: - RSS

    /// The channel as the provider of everything it declares.
    ///
    /// The key is the channel's own site link, and the display name its title — both as declared. A
    /// channel that declares neither a link nor a title states no provider, and the observations carry
    /// none: an attribution invented out of the target's endpoint would be the connector's own guess
    /// about a publisher (ADR-003 D5).
    static func feedProvider(_ feed: RSSFeed) -> ProviderClaim? {
        provider(key: feed.link, displayName: feed.title)
    }

    static func feedProvider(_ feed: AtomFeed) -> ProviderClaim? {
        provider(key: feed.id ?? selfLink(of: feed.links), displayName: feed.title)
    }

    /// The provider of one item: the `<source>` it declares, else the channel.
    ///
    /// RSS 2.0's `<source>` element names the channel an item came from, with its URL as an attribute
    /// and its title as the element's value — a declared attribution, which is why it wins over the
    /// feed the runtime happened to fetch.
    static func itemProvider(_ item: RSSFeedItem, fallback: ProviderClaim?) -> ProviderClaim? {
        provider(key: item.source?.attributes?.url, displayName: item.source?.value) ?? fallback
    }

    static func itemProvider(_ entry: AtomFeedEntry, fallback: ProviderClaim?) -> ProviderClaim? {
        guard let source = entry.source else { return fallback }
        return provider(key: source.id, displayName: source.title) ?? fallback
    }

    static func mediaCandidates(_ item: RSSFeedItem, channelCover: String? = nil) -> [MediaCandidateClaim] {
        var candidates: [MediaCandidateClaim] = []
        // Said of the episode, wherever its sound is declared.
        let length = item.iTunes?.iTunesDuration.flatMap { Int(exactly: $0.rounded()) }
        if let enclosure = item.enclosure?.attributes {
            append(
                role: mediaRole(mediaType: enclosure.type, medium: nil),
                url: enclosure.url,
                mediaTypeHint: enclosure.type,
                pixelWidth: nil,
                pixelHeight: nil,
                seconds: length,
                to: &candidates
            )
        }
        append(contentsOf: item.media, lasting: length, to: &candidates)
        if let href = item.iTunes?.iTunesImage?.attributes?.href {
            append(role: .poster, url: href, mediaTypeHint: nil, pixelWidth: nil, pixelHeight: nil, to: &candidates)
        }
        appendMarkupImage(
            in: [item.content?.contentEncoded, item.description],
            link: item.link,
            to: &candidates
        )
        if !hasImage(candidates), candidates.contains(where: { $0.role == .audio }) {
            append(role: .poster, url: channelCover, mediaTypeHint: nil, pixelWidth: nil, pixelHeight: nil, to: &candidates)
        }
        return candidates
    }

    static func mediaCandidates(_ entry: AtomFeedEntry) -> [MediaCandidateClaim] {
        var candidates: [MediaCandidateClaim] = []
        for link in entry.links ?? [] where relation(of: link) == "enclosure" {
            append(
                role: mediaRole(mediaType: link.attributes?.type, medium: nil),
                url: link.attributes?.href,
                mediaTypeHint: link.attributes?.type,
                pixelWidth: nil,
                pixelHeight: nil,
                to: &candidates
            )
        }
        append(contentsOf: entry.media, to: &candidates)
        // YouTube declares a thumbnail for every video inside `<media:group>`, where the parser does not
        // read thumbnails. Its address is the video's identifier, which the entry declares as its own.
        if !hasImage(candidates), let id = entry.id, id.hasPrefix(youTubeEntryPrefix) {
            append(
                role: .thumbnail,
                url: "https://i.ytimg.com/vi/\(id.dropFirst(youTubeEntryPrefix.count))/hqdefault.jpg",
                mediaTypeHint: nil,
                pixelWidth: nil,
                pixelHeight: nil,
                to: &candidates
            )
        }
        let link = entry.links?.first { relation(of: $0) == "alternate" }?.attributes?.href
        appendMarkupImage(in: [entry.content?.value, entry.summary?.value], link: link, to: &candidates)
        return candidates
    }

    private static let youTubeEntryPrefix = "yt:video:"

    // MARK: - Images in the markup

    private static func hasImage(_ candidates: [MediaCandidateClaim]) -> Bool {
        candidates.contains { [.image, .poster, .thumbnail].contains($0.role) }
    }

    /// Adds the first image the item's own markup shows, when it declared none any other way.
    private static func appendMarkupImage(
        in markup: [String?],
        link: String?,
        to candidates: inout [MediaCandidateClaim]
    ) {
        guard !hasImage(candidates) else { return }
        for text in markup.compactMap({ $0 }) where text.range(of: "<img", options: .caseInsensitive) != nil {
            for match in text.matches(of: #/<img\b[^>]*>/#.ignoresCase()) {
                guard let url = imageURL(ofTag: String(match.output), link: link) else { continue }
                append(role: .image, url: url, mediaTypeHint: nil, pixelWidth: nil, pixelHeight: nil, to: &candidates)
                return
            }
        }
    }

    /// The address one `<img>` shows, or nil for the pixels, icons and avatars that are not the photo.
    private static func imageURL(ofTag tag: String, link: String?) -> String? {
        var attributes: [String: String] = [:]
        for match in tag.matches(of: #/([a-zA-Z-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/#) {
            let value = match.output.2 ?? match.output.3 ?? ""
            attributes[match.output.1.lowercased()] = value.replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&#038;", with: "&")
        }
        for side in ["width", "height"] {
            if let size = attributes[side].flatMap({ Int($0) }), size < smallestPhotoSide { return nil }
        }
        // A page that loads its photos late keeps the address in `data-src` and a blank one in `src`.
        let addresses = ["data-srcset", "srcset"].map { cardSized(attributes[$0]) }
            + ["data-src", "data-lazy-src", "src"].map { attributes[$0] }
        for address in addresses {
            guard let value = trimmed(address), !value.hasPrefix("data:"), !isAvatarOrIcon(value),
                  let url = URL(string: value, relativeTo: link.flatMap { URL(string: $0) })?.absoluteURL,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
                  !["svg", "gif"].contains(url.pathExtension.lowercased())
            else { continue }
            return url.absoluteString
        }
        return nil
    }

    private static let smallestPhotoSide = 100

    /// The entry of a `srcset` a card should show: the smallest that fills its width, or else the widest.
    private static func cardSized(_ set: String?) -> String? {
        let entries = (set ?? "").matches(of: #/(\S+)\s+(\d+)w/#).compactMap { match in
            Int(match.output.2).map { (address: String(match.output.1.drop { $0 == "," }), width: $0) }
        }
        return (entries.filter { $0.width >= 1200 }.min { $0.width < $1.width }
            ?? entries.max { $0.width < $1.width })?.address
    }

    /// Pictures of the author or of the site's lettering, which feeds declare beside the photo.
    private static func isAvatarOrIcon(_ url: String) -> Bool {
        let address = url.lowercased()
        return ["gravatar.com/avatar", "s.w.org/images/core/emoji", "/emoji/", "favicon"]
            .contains { address.contains($0) }
    }

    // MARK: - Media RSS

    private static func append(
        contentsOf media: MediaNamespace?,
        lasting length: Int? = nil,
        to candidates: inout [MediaCandidateClaim]
    ) {
        guard let media else { return }
        for content in media.mediaContents ?? [] {
            append(
                role: mediaRole(mediaType: content.attributes?.type, medium: content.attributes?.medium),
                url: content.attributes?.url,
                mediaTypeHint: content.attributes?.type,
                pixelWidth: positive(content.attributes?.width),
                pixelHeight: positive(content.attributes?.height),
                seconds: positive(content.attributes?.duration) ?? length,
                to: &candidates
            )
        }
        for thumbnail in media.mediaThumbnails ?? [] {
            append(
                role: .thumbnail,
                url: thumbnail.attributes?.url,
                mediaTypeHint: nil,
                pixelWidth: positive(Int(thumbnail.attributes?.width ?? "")),
                pixelHeight: positive(Int(thumbnail.attributes?.height ?? "")),
                to: &candidates
            )
        }
    }

    /// Appends one candidate unless the role is unknown, the URL empty, or the same (role, URL) pair
    /// was already declared. `position` numbers the role's candidates in declaration order, which is
    /// what the schema's `UNIQUE (origin_revision_id, role, position)` expects.
    private static func append(
        role: MediaRole?,
        url: String?,
        mediaTypeHint: String?,
        pixelWidth: Int?,
        pixelHeight: Int?,
        seconds: Int? = nil,
        to candidates: inout [MediaCandidateClaim]
    ) {
        guard let role, let url, !url.isEmpty else { return }
        if [.image, .poster, .thumbnail].contains(role), isAvatarOrIcon(url) { return }
        let seconds = [.audio, .video].contains(role) ? positive(seconds) : nil
        if let same = candidates.firstIndex(where: { $0.role == role && $0.resourceURL == url }) {
            // The same sound declared again may be the one that says how long it is.
            let known = candidates[same]
            if known.durationSeconds == nil, let seconds, let longer = try? MediaCandidateClaim(
                role: role, resourceURL: url, mediaTypeHint: known.mediaTypeHint, pixelWidth: known.pixelWidth,
                pixelHeight: known.pixelHeight, durationSeconds: seconds, position: known.position
            ) { candidates[same] = longer }
            return
        }
        let position = candidates.reduce(0) { $0 + ($1.role == role ? 1 : 0) }
        guard let candidate = try? MediaCandidateClaim(
            role: role,
            resourceURL: url,
            mediaTypeHint: mediaTypeHint,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            durationSeconds: seconds,
            position: position
        ) else { return }
        candidates.append(candidate)
    }

    // MARK: - Small helpers

    private static func provider(key: String?, displayName: String?) -> ProviderClaim? {
        guard let key = trimmed(key) else { return nil }
        guard let claim = try? ProviderClaim(
            namespace: providerNamespace,
            providerKey: key,
            displayName: trimmed(displayName) ?? key,
            // `primary`, not `publisher`. Admission stores either, but Selection reads a candidate's
            // provider key from the **primary** attribution alone
            // (`SelectionSupplyRepository.primaryProviders:368`), and a quota counts that key. A
            // `.publisher` claim would be written and then never read: the content would lose the
            // attribution the document declared, which is exactly what the end-to-end test caught.
            role: .primary
        ) else { return nil }
        return claim
    }

    /// An Atom feed's own address, which is its `rel="self"` link, or failing that its `alternate`.
    private static func selfLink(of links: [AtomFeedLink]?) -> String? {
        let links = links ?? []
        for relation in ["self", "alternate"] {
            if let href = links.first(where: { normalized($0.attributes?.rel) == relation })?.attributes?.href {
                return href
            }
        }
        return nil
    }

    private static func relation(of link: AtomFeedEntryLink) -> String {
        (link.attributes?.rel ?? "alternate").lowercased()
    }

    private static func normalized(_ value: String?) -> String? {
        trimmed(value)?.lowercased()
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func positive(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }
}
