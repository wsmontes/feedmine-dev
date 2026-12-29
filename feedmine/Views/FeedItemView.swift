import SwiftUI
import FeedDomain
import FeedRuntime

/// Wraps a single feed item with all its modifiers,
/// extracted from FeedScreen to reduce type-checking complexity.
///
/// What a tap does and what the media slot holds arrive as presentation (PR-13): `card.affordances.tap`
/// and `mediaSlot`. The item is text — title, source, category, date and the identity a link is copied
/// from — never a source of decisions.
struct FeedItemView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(MainFeedRuntime.self) private var runtime
    @Environment(\.dynamicTypeSize) private var textSize
    let item: FeedItem
    /// The V2 presentation of this card.
    var card: CardPresentation
    /// The media slot the band currently drawn reserves for it.
    var mediaSlot: CardMediaSlot = .none
    /// The story as the page it is in draws it, in place of a card.
    var drawing: AnyView? = nil
    /// The day the page draws with it.
    var drawnDay: String? = nil
    var onOpen: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onPlaybackFailed: (() -> Void)? = nil
    var onViewSource: (() -> Void)? = nil
    var onAddSourceToCollection: (() -> Void)? = nil
    /// The surface this card is rendered on, and the durable scope of that surface.
    ///
    /// The Main Feed is the default; the source and collection sheets state their own, so a card's
    /// published action carries the identity of the surface it was presented on (PR-14, item 4).
    var actionSurface: FeedSurface = .main
    var actionScopeKey: String = ""

    /// Whether the media slot itself plays audio on a tap, which is the one case where the slot is a
    /// control rather than decoration.
    private var mediaSlotPlaysAudio: Bool {
        card.affordances.tap == .openReaderOrPlayAudioFromMedia
    }

    /// The Main Feed's cards say it themselves. The other pages hold posts as they were when the page opened.
    private var isSaved: Bool {
        actionSurface == .main ? card.isBookmarked : loader.bookmarkedIDs.contains(item.id)
    }

    /// A story on a page is one element, and at the accessibility sizes a card is too: its actions are named
    /// accessibility actions instead of hidden children.
    private var singleElement: Bool { drawing != nil || textSize.isAccessibilitySize }

    /// An episode plays on a tap, so its page needs a way of its own.
    private var episodePage: FeedItem.Page? {
        mediaSlotPlaysAudio && onOpen != nil ? loader.page(for: item) : nil
    }

    private var opensEpisodePage: (() -> Void)? {
        guard let onOpen, episodePage != nil else { return nil }
        return {
            runtime.opened(itemID: item.id)
            onOpen()
        }
    }

    var body: some View {
        // Frozen once per render. Reading `presentedAction` inside the tap's `Task` evaluated it when
        // the task ran, against whatever edition was current then — the opposite of what this file
        // documents: a card still tappable after its surface moved on would have been granted the new
        // surface's capability instead of being refused for the offer it was rendered with (ADR-001 D16).
        let offer = presentedAction
        Group {
            if let drawing {
                drawing
                    .contentShape(Rectangle())
                    // Lifted with a little of the page around it, so that its corners cut no letter.
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 8).inset(by: -4))
                    .contextMenu {
                        CardMenu(
                            item: item, page: episodePage, onOpenPage: opensEpisodePage, onViewSource: onViewSource,
                            onAddSourceToCollection: onAddSourceToCollection, onCopy: onCopy
                        )
                    }
            } else if loader.layout == .card {
                FeedItemCardView(
                    item: item,
                    isRead: card.isRead,
                    isBookmarked: isSaved,
                    mediaSlot: mediaSlot,
                    affordances: card.affordances,
                    page: episodePage,
                    onOpenPage: opensEpisodePage,
                    onBookmark: { runtime.toggleBookmark(itemID: item.id) },
                    onViewSource: onViewSource,
                    onAddSourceToCollection: onAddSourceToCollection,
                    onCopy: onCopy,
                    onImageTap: mediaSlotPlaysAudio ? { Task { await performCardAction(offer) } } : nil,
                    isInBookmarkBox: loader.selectedBookmarkListID != nil
                )
                .padding(.horizontal, 12)
            } else {
                // Row layout owns its context menu here. The card layout renders
                // FeedItemCardView's own menu instead — attaching both menus to
                // the same area makes the inner (card) one win and the outer one
                // unreachable, so the menu must not apply to the card branch.
                FeedItemRowView(
                    item: item,
                    isRead: card.isRead,
                    isBookmarked: isSaved,
                    mediaSlot: mediaSlot,
                    affordances: card.affordances,
                    onImageTap: mediaSlotPlaysAudio ? { Task { await performCardAction(offer) } } : nil
                )
                .contextMenu { contextMenuContent }
                Divider()
            }
        }
        .onTapGesture {
            // Diagnostic for the release review's ignored-tap class: this line is what separates "the synthesized tap
            // never reached the app's gesture" from "the app got the tap and the reader did not open". The observation
            // that costs the least to answer — the 20 s miss of 2026-09-17 could not be attributed without it, because
            // the device log for that window had already rotated away.
            Log.ui.info("card tap id=\(item.id) lang=\(item.language ?? "und") action=\(String(describing: card.affordances.tap)) read=\(card.isRead)")
            let impact = UIImpactFeedbackGenerator(style: .light)
            impact.impactOccurred()
            Task { await performCardAction(offer) }
        }
        .accessibilityElement(children: singleElement ? .ignore : .contain)
        .accessibilityIdentifier("feed-item-\(CuratedPreferenceEngine.baseLanguage(item.language) ?? "und")-\(item.id)")
        .accessibilityLabel(
            singleElement
                ? Text(verbatim: Self.spoken(item, card, day: drawnDay))
                : Text("\(item.title) from \(item.sourceTitle)")
        )
        .accessibilityAddTraits(singleElement ? .isButton : [])
        .accessibilityAction {
            if singleElement { Task { await performCardAction(offer) } }
        }
        .accessibilityActions {
            if singleElement { accessibleActions }
        }
    }

    /// The names of the actions VoiceOver offers for one story, in the order it reads them.
    static func accessibilityActionTitles(
        isBookmarked: Bool, pageTitle: String?, hasSource: Bool, hasCollection: Bool, hasImage: Bool,
        hasURL: Bool, outsideOffers: [String]
    ) -> [String] {
        var titles = [isBookmarked ? String(localized: "Remove") : String(localized: "Save to Favorites")]
        if let pageTitle { titles.append(pageTitle) }
        if hasSource { titles.append(String(localized: "View Source")) }
        if hasCollection { titles.append(String(localized: "Add Source to Collection")) }
        titles.append(String(localized: "Copy Link"))
        if hasImage { titles.append(String(localized: "Share as Image")) }
        if hasURL { titles.append(String(localized: "Share Link")) }
        titles += outsideOffers
        return titles
    }

    /// What the context menu offers, named for VoiceOver when the story is one element.
    @ViewBuilder
    private var accessibleActions: some View {
        Button(card.isBookmarked ? String(localized: "Remove") : String(localized: "Save to Favorites")) {
            runtime.toggleBookmark(itemID: item.id)
        }
        if let page = episodePage, let opensEpisodePage {
            Button(page.actionName, action: opensEpisodePage)
        }
        if let onViewSource {
            Button(String(localized: "View Source")) { onViewSource() }
        }
        if let onAddSourceToCollection {
            Button(String(localized: "Add Source to Collection")) { onAddSourceToCollection() }
        }
        Button(String(localized: "Copy Link")) {
            UIPasteboard.general.url = URL(string: item.url)
            onCopy?()
        }
        Button(String(localized: "Share as Image")) {
            if let image = renderCardAsImage(item: item) { ShareSheet.present([image]) }
        }
        if let url = URL(string: item.url) {
            Button(String(localized: "Share Link")) { ShareSheet.present([url]) }
        }
        ForEach(item.outsideOffers, id: \.app) { offer in
            Button(offer.app.actionName) {
                Task { if await item.open(offer) { runtime.opened(itemID: item.id) } }
            }
        }
    }

    /// On a page the story is one element, so it says by itself all that is drawn of it.
    static func spoken(_ item: FeedItem, _ card: CardPresentation, day: String?) -> String {
        [
            String(localized: "\(item.title) from \(item.sourceTitle)"),
            card.isBookmarked ? String(localized: "bookmarked") : nil, card.affordances.playing, day,
        ].compactMap { $0 }.joined(separator: ", ")
    }

    /// Row-layout context menu, functionally equivalent to the card's own menu.
    /// Cards use FeedItemCardView.cardContextMenu instead; an outer menu on the
    /// shared area would be shadowed by the inner one (see the row-branch note).
    @ViewBuilder
    private var contextMenuContent: some View {
        BookmarkBoxContextMenu(itemID: item.id)

        if let page = episodePage, let opensEpisodePage {
            Button(action: opensEpisodePage) { Label(page.actionName, systemImage: "doc.text") }
        }

        if let onViewSource {
            Button(action: onViewSource) {
                Label("View Source", systemImage: "rectangle.stack")
            }
        }

        if let onAddSourceToCollection {
            Button(action: onAddSourceToCollection) {
                Label("Add Source to Collection", systemImage: "rectangle.stack.badge.plus")
            }
        }

        Button {
            UIPasteboard.general.url = URL(string: item.url)
            onCopy?()
        } label: {
            Label("Copy Link", systemImage: "doc.on.doc")
        }
        OutsideOffersMenu(item: item)
        Button {
            if let image = renderCardAsImage(item: item) {
                ShareSheet.present([image])
            }
        } label: {
            Label("Share as Image", systemImage: "photo.artframe")
        }

        ShareLink(item: URL(string: item.url) ?? URL(string: "https://feedmine.app")!) {
            Label("Share Link", systemImage: "link")
        }
    }

    /// The card's published action, built once per render (ADR-001 D16: the handle is frozen at
    /// publication and the renderer holds it).
    ///
    /// Built here rather than at tap time on purpose: the capability the offer carries is the one the
    /// surface granted when this card was rendered, and the tap compares it with what the surface
    /// grants *then*. A card whose surface moved on in between is refused instead of executing against
    /// the surface the reader is now on.
    private var presentedAction: ActionOffer? {
        guard let edition = actionEdition else { return nil }
        return try? CardActionBridge.offer(
            item: item,
            card: card,
            editionID: edition,
            capabilityGeneration: Int(edition.rawValue)
        )
    }

    /// The identity of the surface this card is drawn on. The Main Feed's is the edition of the page
    /// it came from; a surface with no runtime publication is given one per (surface, scope).
    private var actionEdition: EditionID? {
        if actionSurface == .main, actionScopeKey.isEmpty {
            return runtime.presentation.currentEdition
        }
        return runtime.surfaceContexts.materializationEdition(
            surface: actionSurface,
            scopeKey: effectiveActionScopeKey
        )
    }

    private var effectiveActionScopeKey: String {
        actionScopeKey.isEmpty
            ? runtime.surfaceContexts.scopeKey(loader: loader)
            : actionScopeKey
    }

    /// Performs the card's published action through the Interaction boundary (plan §14 PR-14 item 4).
    ///
    /// This view decides nothing: the offer arrives from `presentedAction`, the coordinator validates
    /// the capability and the resource, and the two effects below are all this view owns. A refusal is
    /// logged — a tap that silently does nothing is indistinguishable from a broken renderer.
    private func performCardAction(_ offer: ActionOffer?) async {
        guard let offer else {
            Log.ui.info("card tap has no published action id=\(item.id) affordance=\(String(describing: card.affordances.tap))")
            return
        }
        let capabilities = CardActionCapabilities(generation: Int((actionEdition ?? offer.editionID).rawValue))
        let outcome = await CardActionBridge.perform(
            offer,
            capabilities: capabilities,
            resources: CardActionResources(hasPlaybackMaterial: item.audioPlaybackURL != nil),
            effect: { action in
                switch action {
                case .mediaPlayback:
                    openOutside(orElse: playPodcastAudio)
                    return "audio"
                case .externalURL, .localContentDetail:
                    // `.openReaderOrPlayAudioFromMedia` plays audio from the media slot and opens the
                    // reader from the text area; the published action for that affordance is the
                    // playback when the card has an enclosure, and this branch otherwise.
                    openOutside {
                        runtime.opened(itemID: item.id)
                        onOpen?()
                    }
                    return "reader"
                case .thread, .connectorAction:
                    return "unhandled"
                }
            }
        )
        if let rejection = outcome.rejection {
            Log.ui.error("card action rejected id=\(item.id) reason=\(String(describing: rejection))")
            // A refused playback keeps the signal the legacy path gave the reader: the card said it
            // plays and there is nothing the player can take, so the honest outcome is the same toast
            // the failed `playPodcastAudio()` produced, not silence.
            if case .resourceUnavailable(.publishedMedia, _) = rejection, offer.action.kind == .mediaPlayback {
                onPlaybackFailed?()
            }
        }
    }

    /// In the app the reader chose for this kind of story; here, when none was chosen or it did not open.
    private func openOutside(orElse openHere: @escaping () -> Void) {
        guard let offer = item.chosenOutside else { return openHere() }
        Task {
            if await item.open(offer, orElseHere: true) { runtime.opened(itemID: item.id) } else { openHere() }
        }
    }

    private func playPodcastAudio() {
        let plays = AudioPlayerManager.shared.play(item: item, artwork: mediaSlot.localImage?.image)
        FeedHealth.shared.opened(.audio, succeeded: plays)
        if plays {
            runtime.opened(itemID: item.id)
        } else {
            onPlaybackFailed?()
        }
    }
}
