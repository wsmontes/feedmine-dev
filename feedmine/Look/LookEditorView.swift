import FeedDomain
import SwiftUI

/// A live drawing of the stories on hand under a look, for the editor and the invitation.
struct LookPreview: View {
    let rows: [MainFeedRow]
    let look: FeedLook
    var maxPages = 6
    var width: CGFloat = 390

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(Self.pages(rows: rows, look: look, maxPages: maxPages).enumerated()), id: \.offset) { _, page in
                LookPagePreview(page: page, width: width)
            }
        }
        .frame(width: width, alignment: .leading)
        .accessibilityIdentifier("look-preview")
    }

    /// The pages the composer lays for these stories under this look.
    static func pages(rows: [MainFeedRow], look: FeedLook, maxPages: Int) -> [MainFeedPageRow] {
        guard !rows.isEmpty, maxPages > 0 else { return [] }
        let stories = rows.enumerated().map { index, row in
            StoryFacts(
                id: Int64(index),
                source: row.item.sourceURL.isEmpty ? row.item.sourceTitle : row.item.sourceURL,
                topic: nil, media: media(of: row.item), title: row.item.title, text: row.item.excerpt,
                minutes: row.item.duration.map { Int($0 / 60) }, date: row.card.publishedAt,
                picture: row.facts, pictureIsUnread: row.facts == nil && row.card.media != .none,
                look: look
            )
        }
        let laid = PageComposer.compose(stories, after: [], screensRead: 0, limit: rows.count, seed: 7)
        var result: [MainFeedPageRow] = []
        var start = 0
        var screens = 0.0
        for page in laid.prefix(maxPages) {
            let made = page.stories.enumerated().compactMap { slot, storyID -> MainFeedRow? in
                let index = Int(storyID)
                guard rows.indices.contains(index) else { return nil }
                return previewRow(rows[index], index: index, slot: slot, start: start, form: page.form, screens: screens)
            }
            if let first = made.first {
                result.append(MainFeedPageRow(id: first.id, form: page.form, rows: made))
            }
            start += page.stories.count
            screens += page.form.height
        }
        return result
    }

    private static func media(of item: FeedItem) -> String {
        if item.isPodcast || item.duration != nil { return "audio" }
        return item.isYouTube ? "video" : "text"
    }

    private static func previewRow(
        _ row: MainFeedRow, index: Int, slot: Int, start: Int, form: PageForm, screens: Double
    ) -> MainFeedRow {
        let facts = row.facts
        let hasPicture = row.card.page?.picture != nil || row.mediaSlot.localImage != nil || facts != nil
        let picture = PublishedMediaRef(
            contentDigest: row.card.page?.picture?.contentDigest ?? "preview-\(index)", recipeVersion: 1,
            pixelWidth: facts?.width ?? row.card.page?.picture?.pixelWidth,
            pixelHeight: facts?.height ?? row.card.page?.picture?.pixelHeight, mimeType: "image/jpeg"
        )
        let page = CardPage(
            layout: PublishedLayout(pageStart: start, slot: slot, form: form, screensAbove: screens),
            picture: hasPicture ? picture : nil
        )
        let card = CardPresentation(
            id: row.card.id, absoluteOrdinal: row.card.absoluteOrdinal, title: row.card.title,
            subtitle: row.card.subtitle, media: row.card.media, layout: row.card.layout,
            isBookmarked: row.card.isBookmarked, isRead: row.card.isRead, affordances: row.card.affordances,
            publishedAt: row.card.publishedAt, sourceTitle: row.card.sourceTitle, link: row.card.link, page: page
        )
        return MainFeedRow(card: card, mediaSlot: row.mediaSlot, item: row.item, savedID: row.savedID, facts: row.facts)
    }
}

/// One composed page, drawn as the magazine draws it.
struct LookPagePreview: View {
    let page: MainFeedPageRow
    var width: CGFloat = 390

    var body: some View {
        if let custom = page.form?.custom {
            PiecesView(form: custom, rows: page.rows, width: width) { _, drawing in drawing }
        } else if let form = page.form, HouseForms.form(for: form.key) != nil {
            HouseFormView(form: form, rows: page.rows, width: width) { _, drawing in drawing }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(page.rows) { row in
                    Text(row.item.title).font(.headline)
                    Text(row.item.sourceTitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(18)
            .frame(width: width, alignment: .leading)
        }
    }
}

/// Chooses a ready look, turns the six controls, and shows the feed's own stories as they would look.
struct LookEditorView: View {
    @Environment(FeedLoader.self) private var loader
    @State private var current: FeedLook
    @State private var followingApp = false
    @State private var rows: [MainFeedRow] = []
    private let inherited: FeedLook
    @State private var editingText = false
    @State private var text = ""
    @State private var problems: RecipeProblems?
    let allowsFollowApp: Bool
    let onApply: (FeedLook?) -> Void

    init(look: FeedLook?, allowsFollowApp: Bool = false, onApply: @escaping (FeedLook?) -> Void) {
        let appLook = LookSettings.shared.appLook
        inherited = appLook
        self.allowsFollowApp = allowsFollowApp
        self.onApply = onApply
        if allowsFollowApp {
            _current = State(initialValue: look ?? FeedLook())
            _followingApp = State(initialValue: look == nil)
        } else {
            _current = State(initialValue: look ?? appLook)
        }
    }

    /// What the reader sees: a feed's own fields over the app's; for the app look, itself.
    private var effective: FeedLook { current.filled(over: inherited) }

    var body: some View {
        Form {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(LookSettings.ready, id: \.id) { ready in
                            readyButton(ready.id, ready.look)
                        }
                    }
                    .padding(.vertical, 4)
                }
            } header: {
                Text("Appearance")
            }

            Section {
                slider("Image weight") { effective.image ?? 0.6 } set: { current.image = $0; followingApp = false }
                slider("Stories per screen") { effective.density ?? 0.5 } set: { current.density = $0; followingApp = false }
                slider("Boldness") { effective.boldness ?? 0.6 } set: { current.boldness = $0; followingApp = false }
                slider("Variety") { effective.variety ?? 0.8 } set: { current.variety = $0; followingApp = false }
                slider("Opening strength") { effective.rhythm.opening ?? 1 } set: {
                    current.rhythm.opening = $0; followingApp = false
                }
                slider("Middle strength") { effective.rhythm.rest ?? 0.4 } set: {
                    current.rhythm.rest = $0; followingApp = false
                }
                Button("Edit JSON") { openText() }
                    .accessibilityIdentifier("look-edit-json")
            }
            .disabled(current.base == .cards)

            let notices = LookSettings.summary(of: effective)
            if !notices.isEmpty {
                Section {
                    ForEach(notices) { notice in
                        Label(notice.text, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                    }
                }
            }

            Section("Preview") {
                ScrollView {
                    LookPreview(
                        rows: rows, look: effective, maxPages: 6,
                        width: min(UIScreen.main.bounds.width - 80, 420)
                    )
                    .frame(maxWidth: .infinity)
                }
                .frame(height: 360)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("look-preview-scroll")
            }

            if allowsFollowApp {
                Section {
                    Button("Default") {
                        followingApp = true
                        current = FeedLook()
                    }
                    .accessibilityAddTraits(followingApp ? .isSelected : [])
                    .accessibilityIdentifier("look-follow-app")
                }
            }
        }
        .onDisappear {
            if allowsFollowApp {
                onApply(followingApp ? nil : current)
            } else {
                onApply(current)
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if rows.isEmpty { rows = Array((loader.runtimePage?() ?? []).suffix(60)) }
        }
        .sheet(isPresented: $editingText) {
            NavigationStack {
                Form {
                    Section("Edit JSON") {
                        TextEditor(text: $text)
                            .font(.system(.caption, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(minHeight: 260)
                            .accessibilityIdentifier("look-json")
                    }
                    if let problems {
                        Section {
                            Text(verbatim: problems.text).font(.callout).foregroundStyle(.red)
                        }
                    }
                }
                .navigationTitle("Edit JSON")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { editingText = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") { applyText() }
                            .accessibilityIdentifier("look-json-apply")
                    }
                }
            }
        }
    }

    private func readyButton(_ id: String, _ look: FeedLook) -> some View {
        let selected = current == look && !followingApp
        return Button {
            // A ready look replaces the whole look; it does not inherit the old rules or bans.
            followingApp = false
            current = look
        } label: {
            VStack(spacing: 6) {
                LookPreview(rows: Array(rows.prefix(12)), look: look, maxPages: 1)
                    .scaleEffect(0.28, anchor: .topLeading)
                    .frame(width: 109, height: 132, alignment: .topLeading)
                    .clipped()
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                Text(readyName(id))
                    .font(.caption)
                    .fontWeight(selected ? .bold : .regular)
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(Text(readyName(id)))
        .accessibilityIdentifier("look-ready-\(id)")
    }

    private func readyName(_ id: String) -> LocalizedStringKey {
        switch id {
        case "magazine": "Magazine"
        case "cards": "Cards"
        case "calm": "Calm"
        case "compact": "Compact"
        default: "Pictures"
        }
    }

    private func slider(
        _ title: LocalizedStringKey, get: @escaping () -> Double, set: @escaping (Double) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(get(), format: .percent.precision(.fractionLength(0)))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: Binding(get: get, set: set), in: 0...1, step: 0.05)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(get(), format: .percent.precision(.fractionLength(0))))
        }
    }

    private func openText() {
        text = current.text
        problems = nil
        editingText = true
    }

    private func applyText() {
        do {
            let parsed = try LookSettings.look(fromText: text)
            current = parsed
            followingApp = false
            problems = nil
            editingText = false
        } catch let failure as RecipeProblems {
            problems = failure
        } catch {
            problems = RecipeProblems(all: [RecipeProblem(path: "look", message: "could not read this look")])
        }
    }
}
