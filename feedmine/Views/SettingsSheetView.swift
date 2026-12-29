import SwiftUI

struct SettingsSheetView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.dismiss) private var dismiss
    @Environment(LocaleManager.self) private var localeManager
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = true
    @AppStorage("nightMode") private var nightMode = false
    @AppStorage("filterAutoExpire") private var filterAutoExpire = false
    @AppStorage(Keys.opensPodcastsOutside) private var opensPodcastsOutside = false
    @AppStorage(Keys.opensVideosOutside) private var opensVideosOutside = false
    @AppStorage(Keys.opensArticlesOutside) private var opensArticlesOutside = false
    @AppStorage("fontSize") private var fontSize = FontSize.medium.rawValue
    @AppStorage("circadianPaletteOn") private var circadianPaletteOn = true
    @AppStorage("paletteFamily") private var paletteFamilyRaw = PaletteFamily.warmEarth.rawValue
    @AppStorage("circadianTypographyOn") private var circadianTypographyOn = true
    @AppStorage("fontStyle") private var fontStyleRaw = FontStyle.system.rawValue

    @State private var showClearReadConfirmation = false
    @State private var showClearBookmarksConfirmation = false
    @State private var showResetConfirmation = false
    @State private var showPalettePicker = false
    @State private var showFontStylePicker = false
    @State private var showRestartAlert = false

    @State private var stats = FeedStore.ReadingStats()

    enum FontSize: String, CaseIterable { case small, medium, large }

    private var selectedPalette: PaletteFamily {
        PaletteFamily(rawValue: paletteFamilyRaw) ?? .warmEarth
    }

    private var selectedFontStyle: FontStyle {
        FontStyle(rawValue: fontStyleRaw) ?? .system
    }

    var body: some View {
        NavigationStack {
            Form {
                // MARK: - Appearance
                Section(quiet: "Appearance") {
                    SpreadRow {
                        Text("Font Size")
                    } value: {
                        Picker("", selection: $fontSize) {
                            Text("Small").tag(FontSize.small.rawValue)
                            Text("Medium").tag(FontSize.medium.rawValue)
                            Text("Large").tag(FontSize.large.rawValue)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 200)
                    }
                    NavigationLink {
                        LookEditorView(look: LookSettings.shared.appLook) { look in
                            guard let look else { return }
                            _ = LookSettings.shared.apply(text: look.text)
                        }
                    } label: {
                        Label("Appearance", systemImage: "rectangle.3.group")
                    }
                    .accessibilityIdentifier("settings.look")
                }

                // MARK: - Language
                Section {
                    NavigationLink {
                        languagePickerView
                    } label: {
                        SpreadRow {
                            Text("Language")
                        } value: {
                            Text(localeManager.selectedLanguage.displayName)
                                .foregroundStyle(.quiet)
                        }
                    }
                } header: {
                    Text("Language")
                        .foregroundStyle(.quiet)
                } footer: {
                    Text("Changing the language requires restarting the app.")
                        .foregroundStyle(.quiet)
                }

                // MARK: - Circadian Design
                Section {
                    Toggle("Adaptive Palette", systemImage: "paintpalette.fill", isOn: $circadianPaletteOn)
                        .tint(CircadianEngine.shared.accent)

                    if circadianPaletteOn {
                        Button {
                            showPalettePicker = true
                        } label: {
                            SpreadRow {
                                Text("Palette Family")
                                    .foregroundStyle(Color.primary)
                            } value: {
                                HStack {
                                    Text(selectedPalette.label)
                                    Image(systemName: "chevron.right").font(.caption)
                                }
                                .foregroundStyle(.quiet)
                            }
                        }
                    }

                    Toggle("Adaptive Typography", systemImage: "textformat.size", isOn: $circadianTypographyOn)
                        .tint(CircadianEngine.shared.accent)

                    Button {
                        showFontStylePicker = true
                    } label: {
                        SpreadRow {
                            Text("Font Style")
                        } value: {
                            HStack {
                                Text(selectedFontStyle.label)
                                Image(systemName: "chevron.right").font(.caption)
                            }
                            .foregroundStyle(.quiet)
                        }
                    }
                } header: {
                    Text("Circadian Design")
                        .foregroundStyle(.quiet)
                } footer: {
                    Group {
                        if circadianPaletteOn {
                            Text("Colors and typography shift subtly with the time of day. ")
                                + Text("\(CircadianEngine.shared.period.emoji) \(CircadianEngine.shared.period.label) now")
                                .foregroundStyle(CircadianEngine.shared.ink)
                        }
                    }
                    .foregroundStyle(.quiet)
                }

                Section {
                    Toggle("Night Mode", systemImage: "moon.stars.fill", isOn: $nightMode)
                        .tint(.orange)
                    Toggle("Auto-clear Filters", systemImage: "clock.arrow.2.circlepath", isOn: $filterAutoExpire)
                        .tint(.blue)
                    NavigationLink {
                        ContentFilterView()
                    } label: {
                        SpreadRow {
                            Label("Content Filters", systemImage: "eye.slash.fill")
                        } value: {
                            let count = ContentFilterStore.shared.activeFilters.count
                            if count > 0 {
                                Text("\(count) active")
                                    .font(.caption)
                                    .foregroundStyle(.quiet)
                            }
                        }
                    }
                } header: {
                    Text("Reading")
                        .foregroundStyle(.quiet)
                } footer: {
                    Group {
                        if filterAutoExpire {
                            Text("Category and content type filters reset after 4 hours away so you never open to an empty feed.")
                        }
                    }
                    .foregroundStyle(.quiet)
                }

                // MARK: - Other apps
                Section {
                    Toggle("Podcasts", systemImage: OutsideApp.podcasts.symbol, isOn: $opensPodcastsOutside)
                        .accessibilityIdentifier("settings.outside.podcasts")
                    Toggle("Videos", systemImage: OutsideApp.youTube.symbol, isOn: $opensVideosOutside)
                        .accessibilityIdentifier("settings.outside.videos")
                    Toggle("Articles", systemImage: OutsideApp.browser.symbol, isOn: $opensArticlesOutside)
                        .accessibilityIdentifier("settings.outside.articles")
                } header: {
                    Text("Open in Other Apps")
                        .foregroundStyle(.quiet)
                } footer: {
                    Text("When on, a tap opens podcasts in Apple Podcasts, videos in YouTube and articles in your browser. To do it just once, touch and hold a story.")
                        .foregroundStyle(.quiet)
                }
                .tint(CircadianEngine.shared.accent)

                // MARK: - Assistants
                Section {
                    NavigationLink {
                        AssistantsView()
                    } label: {
                        Label("Talk to your news", systemImage: "bubble.left.and.text.bubble.right")
                    }
                } footer: {
                    Text("Use your favorite assistant to explore the stories on this device.").foregroundStyle(.quiet)
                }

                // MARK: - Reading Data
                Section(quiet: "Reading Data") {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("\(stats.read) articles read").font(.subheadline)
                            // A name and a number: "1 bookmarks" is wrong in most of the languages.
                            Text("\(String(localized: "Bookmarks")): \(loader.bookmarkedIDs.count)" as String)
                                .font(.caption).foregroundStyle(.quiet)
                        }
                        Spacer()
                    }

                    Button(role: .destructive) {
                        showClearReadConfirmation = true
                    } label: {
                        Label("Clear Read History", systemImage: "eye.slash")
                    }
                    .confirmationDialog("Clear all read history?", isPresented: $showClearReadConfirmation) {
                        Button("Clear All", role: .destructive) {
                            clearHistory()
                        }
                    }

                    Button(role: .destructive) {
                        showClearBookmarksConfirmation = true
                    } label: {
                        Label("Clear All Bookmarks", systemImage: "bookmark.slash")
                    }
                    .disabled(loader.bookmarkedIDs.isEmpty)
                    .confirmationDialog("Remove all bookmarks?", isPresented: $showClearBookmarksConfirmation) {
                        Button("Clear All", role: .destructive) {
                            Task { await loader.clearAllBookmarks() }
                        }
                    }
                }

                // MARK: - Data Management
                Section(quiet: "Storage") {
                    Button(role: .destructive) {
                        showResetConfirmation = true
                    } label: {
                        Label("Reset All Data", systemImage: "trash")
                    }
                    .confirmationDialog(
                        "This will delete all bookmarks, read history, and source configuration. This cannot be undone.",
                        isPresented: $showResetConfirmation
                    ) {
                        Button("Reset Everything", role: .destructive) {
                            clearHistory()
                            Task { await loader.clearAllBookmarks() }
                            loader.resetAllSourceToggles()
                            UserDefaults.standard.removeObject(forKey: "hasSeenOnboarding")
                            loader.clearAllFilters()
                            dismiss()
                        }
                    }

                    if let date = loader.lastRefreshDate {
                        HStack {
                            Text("Last saved")
                            Spacer()
                            Text(date, style: .relative).foregroundStyle(.quiet).font(.caption)
                        }
                    }
                }

                // MARK: - Share Stats
                Section {
                    Button {
                        let topCat = stats.topCategory ?? "—"
                        if let image = renderStatsCard(
                            readCount: stats.read,
                            bookmarkCount: loader.bookmarkedIDs.count,
                            streakCount: Settings.sessionStreak,
                            topCategory: topCat,
                            sourceCount: loader.sourceCount
                        ) {
                            ShareSheet.present([image])
                        }
                    } label: {
                        Label("Share My Stats", systemImage: "chart.bar.fill")
                    }
                } header: { Text("Share").foregroundStyle(.quiet) }

                // MARK: - About
                Section(quiet: "About") {
                    HStack {
                        Text("Version"); Spacer()
                        Text("\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"))")
                            .foregroundStyle(.quiet)
                    }
                    HStack {
                        Text("Sources"); Spacer()
                        Text("\(loader.sourceCount) feeds · \(loader.opmlFileCount) files").foregroundStyle(.quiet)
                    }
                    NavigationLink {
                        PrivacyPolicyView()
                    } label: {
                        Label("Privacy", systemImage: "hand.raised.fill")
                    }
                    Button {
                        // The introduction belongs to the feed: it opens there, under this sheet.
                        hasSeenOnboarding = false
                        dismiss()
                    } label: {
                        Label("Re-watch Intro", systemImage: "sparkles")
                    }
                }

                Section {
                    Link(destination: URL(string: "mailto:wawasoftbc@gmail.com?subject=Feedmine%20Feedback")!) {
                        Label("Send Feedback", systemImage: "envelope.fill")
                    }
                    Link(destination: URL(string: "https://github.com/nmdias/FeedKit")!) {
                        Label("FeedKit on GitHub", systemImage: "link")
                    }
                } header: { Text("Feedback").foregroundStyle(.quiet) } footer: {
                    Text("Feedmine is an independent, open-source RSS reader. No ads of ours, no accounts — just stories from around the world, on your terms.")
                        .foregroundStyle(.quiet)
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .navigationBarTitleDisplayMode(.inline)
            .task { stats = await loader.readingStats() }
            .sheet(isPresented: $showPalettePicker) {
                palettePickerSheet
            }
            .sheet(isPresented: $showFontStylePicker) {
                fontStylePickerSheet
            }
            .alert(String(localized: "Restart Required", comment: "Language change alert title"),
                   isPresented: $showRestartAlert) {
                Button(String(localized: "OK", comment: "Dismiss alert")) { }
            } message: {
                Text("Please restart FeedMine to apply the new language.")
            }
        }
        .sheetHeights([.medium, .large])
        .presentationBackground(Color(uiColor: .systemBackground))
    }

    private func clearHistory() {
        Task {
            await loader.clearReadHistory()
            stats = await loader.readingStats()
        }
    }

    // MARK: - Palette Picker Sheet

    private var palettePickerSheet: some View {
        NavigationStack {
            List {
                ForEach(PaletteFamily.allCases, id: \.rawValue) { family in
                    Button {
                        paletteFamilyRaw = family.rawValue
                        showPalettePicker = false
                    } label: {
                        HStack(spacing: 12) {
                            // Color swatches
                            HStack(spacing: 3) {
                                ForEach(CircadianPeriod.allCases, id: \.rawValue) { period in
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(family.accent(for: period))
                                        .frame(width: 10, height: 24)
                                }
                            }
                            VStack(alignment: .leading) {
                                Text(family.label)
                                    .foregroundStyle(.primary)
                                Text(family.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.quiet)
                            }
                            Spacer()
                            if family == selectedPalette {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(CircadianEngine.shared.ink)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Palette Family")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showPalettePicker = false }
                }
            }
        }
        .sheetHeights([.medium])
        .presentationBackground(Color(uiColor: .systemBackground))
    }

    // MARK: - Font Style Picker Sheet

    private var fontStylePickerSheet: some View {
        NavigationStack {
            List {
                ForEach(FontStyle.allCases, id: \.rawValue) { style in
                    Button {
                        fontStyleRaw = style.rawValue
                        showFontStylePicker = false
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(style.label)
                                    .font(style == .newYork
                                        ? .custom("New York", size: 17)
                                        : style == .sfMono
                                            ? .system(size: 17, design: .monospaced)
                                            : .system(size: 17))
                                    .foregroundStyle(.primary)
                                Text(styleDescription(style))
                                    .font(.caption)
                                    .foregroundStyle(.quiet)
                            }
                            Spacer()
                            if style == selectedFontStyle {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(CircadianEngine.shared.ink)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Font Style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showFontStylePicker = false }
                }
            }
        }
        .sheetHeights([.medium])
        .presentationBackground(Color(uiColor: .systemBackground))
    }

    private func styleDescription(_ style: FontStyle) -> String {
        switch style {
        case .system: return "San Francisco — weight shifts with time of day".shown
        case .newYork: return "New York — serif editorial, fixed".shown
        case .sfMono: return "SF Mono — technical, fixed".shown
        case .georgia: return "Georgia — serif headlines, SF body".shown
        }
    }

    // MARK: - Language Picker

    private var languagePickerView: some View {
        List {
            ForEach(LocaleManager.supportedLanguages) { language in
                Button {
                    if language.code != localeManager.selectedLanguage.code {
                        localeManager.selectLanguage(language)
                        showRestartAlert = true
                    }
                } label: {
                    HStack {
                        Text(language.displayName)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(language.code)
                            .font(.caption)
                            .foregroundStyle(.quiet)
                        if language.code == localeManager.selectedLanguage.code {
                            Image(systemName: "checkmark")
                                .foregroundStyle(CircadianEngine.shared.ink)
                        }
                    }
                }
            }
        }
        .navigationTitle(String(localized: "Language", comment: "Language picker title"))
    }
}

// MARK: - Public helpers for font size

extension SettingsSheetView.FontSize {
}

/// The privacy policy, readable without a connection. `docs/release/privacy-policy.md` is the same text for the
/// web page the App Store links to: change both together.
struct PrivacyPolicyView: View {
    var body: some View {
        List {
            Section {
                Text("FeedMine has no account, no ads of its own and no analytics. The developer receives nothing about you or what you read.")
            }
            Section(quiet: "Kept on this device") {
                Text("Your sources, filters, collections, bookmarks, reading history, and downloaded articles and images stay on this device and in your own device backups.")
            }
            Section(quiet: "Sent over the network") {
                Text("FeedMine downloads feeds, images, audio and pages directly from their publishers, including YouTube and podcast hosts. Like any browser, this shows them your IP address. Pages you open can set cookies, under their own policies.")
                Text("Publishers may show their own ads in their pages, episodes and videos.")
                Text("When you add an Apple Podcasts link, FeedMine asks Apple for that podcast’s feed address.")
                Text("When you open a podcast in Apple Podcasts, FeedMine asks Apple for its page by the podcast’s name.")
                Text("When you ask Claude or ChatGPT through a shortcut, your question and the stories about it go to that assistant.")
                Text("When the list of sources changes, FeedMine downloads it from GitHub.")
            }
            Section(quiet: "Deleting your data") {
                Text("Clear your reading history or bookmarks in Settings. Deleting the app removes everything it stored on this device.")
            }
            Section {
                Link(destination: URL(string: "https://wawasoft.net/privacy/")!) {
                    Label("Read the policy on the web", systemImage: "safari")
                }
                .accessibilityIdentifier("privacy-web")
            }
        }
        .navigationTitle("Privacy")
        .navigationBarTitleDisplayMode(.inline)
    }
}
