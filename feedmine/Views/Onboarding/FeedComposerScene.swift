import SwiftUI

/// The main Composer screen — preview cards above, editorial sheet below.
/// Controls update instantly; preview recomposition is coalesced at 100ms.
struct FeedComposerScene: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(CircadianEngine.self) private var engine
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding var recipe: FeedRecipeDefinition
    let onSave: () -> Void
    let onStartBroad: () -> Void
    let onReset: () -> Void

    @State private var previewCards: [MainFeedRow] = []
    @State private var previewTask: Task<Void, Never>?
    @State private var previewState: PreviewState = .preparing
    @State private var isRecomputing = false

    enum PreviewState: Equatable {
        case preparing
        case ready
        case noResults
        case error(String)
    }

    var body: some View {
        ZStack {
            engine.pageBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                // Preview zone
                previewZone
                    .frame(maxHeight: .infinity)

                // Editorial sheet
                editorialSheet
            }
        }
        .onAppear { requestPreview() }
        // Observe the recipe itself, not a version the local bindings bumped: Reset replaces the
        // recipe from outside this view (`CuratedOnboardingView.resetToNeutral`), and a version counter
        // only this file incremented never fired for it — the controls showed a neutral recipe while
        // the cards, and the saved profile, stayed on the previous one.
        .onChange(of: recipe) { _, _ in
            schedulePreviewUpdate()
        }
        // The first cards arrive while this screen is already up.
        .onChange(of: loader.runtimePage?().count) { _, _ in
            if previewCards.count < 3 { schedulePreviewUpdate() }
        }
        .onDisappear {
            previewTask?.cancel()
        }
    }

    // MARK: - Preview Zone

    private var previewZone: some View {
        VStack(spacing: 8) {
            switch previewState {
            case .preparing:
                previewPlaceholders
            case .ready:
                previewCardsView
            case .noResults:
                noResultsView
            case .error(let message):
                errorView(message)
            }

            // Subtle inline indicator while recomputing — the current cards
            // stay visible underneath; no flash of skeletons.
            if isRecomputing, previewState == .ready {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: 14)
                    .transition(.opacity)
                    .accessibilityLabel(String(localized: "Updating preview"))
            }
        }
        .padding(.top, 12)
    }

    private var previewCardsView: some View {
        // The cards keep the size they have in the feed: squeezed into the space left, a photo shrank to a stamp.
        ScrollView {
            VStack(spacing: 8) {
                ForEach(previewCards) { row in
                    FeedItemCardView(
                        item: row.item,
                        isRead: row.card.isRead,
                        isBookmarked: row.card.isBookmarked,
                        mediaSlot: row.mediaSlot,
                        affordances: row.card.affordances
                    )
                    .padding(.horizontal, 16)
                }
            }
        }
        .scrollIndicators(.visible)
        .transition(.opacity)
    }

    private var previewPlaceholders: some View {
        VStack(spacing: 8) {
            ForEach(0..<2, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 14)
                    .fill(.thinMaterial)
                    .frame(height: 120)
                    .padding(.horizontal, 16)
            }
        }
    }

    private var noResultsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "rectangle.stack")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(String(localized: "Your posts will load when you open the feed."))
                .font(.body)
                .multilineTextAlignment(.center)
            Text(String(localized: "This preview only shows what has already arrived."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 32)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text(message)
                .font(.body)
                .multilineTextAlignment(.center)
            Button(String(localized: "Retry")) { requestPreview() }
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 32)
    }

    // MARK: - Editorial Sheet

    private var editorialSheet: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Header
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "Shape your first feed"))
                            .font(.title.weight(.bold))
                            .fontDesign(.serif)

                        Text(String(localized: "Optional. Change anything later."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    // Languages
                    sectionLabel(String(localized: "Languages"))
                    LanguageSelectionControl(
                        selectedLanguages: Binding(
                            get: { Set(recipe.languages) },
                            set: { langs in
                                recipe.languages = Array(langs).sorted()
                            }
                        ),
                        availableLanguages: loader.availableLanguages,
                        accent: engine.ink
                    )

                    Divider()

                    // Discovery
                    DiscoverySlider(
                        value: Binding(
                            get: { recipe.discoveryLevel },
                            set: { val in
                                recipe.discoveryLevel = val
                            }
                        ),
                        accent: engine.ink
                    )

                    Divider()

                    // Source balance
                    EditorialBalanceControl(
                        preferences: Binding(
                            get: { recipe.editorialPreferences },
                            set: { prefs in
                                recipe.editorialPreferences = prefs
                            }
                        ),
                        accent: engine.ink
                    )

                    Divider()

                    // Topics
                    sectionLabel(String(localized: "Topics"))
                    ForEach(CuratedTopic.allCases) { topic in
                        TopicPreferenceRow(
                            topicKey: topic.featureKey,
                            topicName: topic.displayName.shown,
                            level: Binding(
                                get: {
                                    recipe.topicPreferences[topic.featureKey, default: .neutral]
                                },
                                set: { level in
                                    if level == .neutral {
                                        recipe.topicPreferences.removeValue(forKey: topic.featureKey)
                                    } else {
                                        recipe.topicPreferences[topic.featureKey] = level
                                    }
                                }
                            ),
                            accent: engine.ink
                        )
                        Divider().opacity(0.3)
                    }

                    Divider()

                    // Media types
                    MediaTypeToggles(
                        selected: Binding(
                            get: { recipe.mediaTypes },
                            set: { types in
                                recipe.mediaTypes = types
                            }
                        ),
                        accent: engine.ink
                    )
                }
                .padding(20)
            }

            // Pinned footer — always visible, never below the fold.
            VStack(spacing: 10) {
                // A way out and a way back to neutral, always reachable.
                HStack(spacing: 12) {
                    Button(action: onReset) {
                        Text(String(localized: "Reset"))
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(engine.ink)
                    .accessibilityIdentifier("composer-reset")

                    Button(action: onStartBroad) {
                        Text(String(localized: "Start broad"))
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)
                    .tint(engine.ink)
                    .accessibilityIdentifier("composer-start-broad")
                }

                Button(action: onSave) {
                    Text(String(localized: "Open my feed"))
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 16))
                .tint(engine.fill)
                .accessibilityIdentifier("composer-open-feed")
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 12)
        }
        // Solid: only the plain page is behind it, and secondary text vanished on a material here.
        .background(Color(.secondarySystemBackground))
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 20,
                topTrailingRadius: 20
            )
        )
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    // MARK: - Preview Scheduling

    /// Coalesce at 100ms — cancel previous task, schedule new one.
    private func schedulePreviewUpdate() {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            requestPreview()
        }
    }

    private func requestPreview() {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            // Keep the current preview visible while the next one is computed.
            // Only the very first load (or a non-ready state) shows skeletons.
            if previewState != .ready {
                previewState = .preparing
            } else {
                isRecomputing = true
            }

            let evidence = CuratedProfileDefinition(languages: recipe.languages)
            let cards = await loader.previewRows(
                recipe: recipe,
                evidence: evidence,
                limit: 3
            )

            // A superseded task returns here without touching isRecomputing —
            // the newer task owns the indicator state.
            guard !Task.isCancelled else { return }
            isRecomputing = false

            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                if cards.isEmpty {
                    previewCards = []
                    previewState = .noResults
                } else {
                    previewCards = cards
                    previewState = .ready
                }
            }
        }
    }
}
