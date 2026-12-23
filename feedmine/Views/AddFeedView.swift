import SwiftUI

struct AddFeedView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.dismiss) private var dismiss
    let targetCollectionID: Int64?
    let targetCollectionName: String?
    @State private var engine = CircadianEngine.shared
    @State private var input = ""
    @State private var parsedURLs: [ClassifiedURL] = []
    @State private var collections: [SourceCollection] = []
    @State private var selectedCollectionID: Int64?
    @State private var newCollectionName = ""
    @State private var showNewCollection = false
    @State private var isResolving = false
    @State private var result: ImportResult?
    @State private var filedSourceCount = 0
    @State private var errorMessage: String?
    @State private var isCollectionsLoading = false
    @State private var resolvedCount = 0
    @State private var totalToResolve = 0
    @State private var importTask: Task<Void, Never>?
    @State private var parseDebounceTask: Task<Void, Never>?
    @FocusState private var inputFocused: Bool

    init(targetCollectionID: Int64? = nil, targetCollectionName: String? = nil) {
        self.targetCollectionID = targetCollectionID
        self.targetCollectionName = targetCollectionName
        _selectedCollectionID = State(initialValue: targetCollectionID)
    }

    private var selectedCollectionName: String? {
        guard let selectedCollectionID else { return nil }
        return collections.first { $0.id == selectedCollectionID }?.name
    }

    var body: some View {
        NavigationStack {
            Form {
                // MARK: - Input
                Section {
                    TextField("Paste URLs, links, or website addresses…",
                              text: $input, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($inputFocused)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()

                    if !input.isEmpty {
                        HStack {
                            Image(systemName: "link")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text("\(parsedURLs.count) URL\(parsedURLs.count == 1 ? "" : "s") detected")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            if parsedURLs.contains(where: { $0.kind == .youtube }) {
                                Label("\(parsedURLs.filter { $0.kind == .youtube }.count)", systemImage: "play.rectangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                            }
                            if parsedURLs.contains(where: { $0.kind == .github }) {
                                Label("\(parsedURLs.filter { $0.kind == .github }.count)", systemImage: "chevron.left.forwardslash.chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.purple)
                            }
                        }
                    }
                } header: {
                    Text("Add Feeds")
                } footer: {
                    Text("Paste any link — websites, YouTube channels, GitHub repos, podcasts, or direct feed URLs. We'll find the feeds automatically.")
                }

                // Under the field, where the reader is looking: further down the sheet does not show it.
                if !resolvedFeeds.isEmpty && result == nil {
                    Section("Preview (\(resolvedFeeds.count) feeds)") {
                        ForEach(resolvedFeeds.prefix(20), id: \.feedURL) { feed in
                            HStack(spacing: 8) {
                                Image(systemName: mediaIcon(feed.mediaKind))
                                    .font(.caption)
                                    .foregroundStyle(mediaColor(feed.mediaKind))
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(feed.title ?? ImportPipeline.titleFromURL(feed.feedURL))
                                        .font(.caption)
                                        .lineLimit(1)
                                    Text(feed.feedURL)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        if resolvedFeeds.count > 20 {
                            Text("+\(resolvedFeeds.count - 20) more…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let result {
                    Section("Result") {
                        if result.importedCount > 0 {
                            Label("\(result.importedCount) imported", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        if result.duplicateCount > 0 {
                            Label("\(result.duplicateCount) already in Sources", systemImage: "arrow.triangle.2.circlepath")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                        if filedSourceCount > 0, let selectedCollectionName {
                            Label("\(filedSourceCount) saved to \(selectedCollectionName)", systemImage: "folder.fill")
                                .foregroundStyle(engine.ink)
                                .font(.caption)
                        }
                        if result.unreachableCount > 0 {
                            Label("\(result.unreachableCount) unreachable", systemImage: "wifi.slash")
                                .foregroundStyle(.orange)
                                .font(.caption)
                        }
                        if result.invalidCount > 0 {
                            Label("\(result.invalidCount) invalid", systemImage: "xmark.circle")
                                .foregroundStyle(.red)
                                .font(.caption)
                        }
                    }
                }

                // MARK: - Personal Collection Picker
                Section {
                    Picker("Add to", selection: $selectedCollectionID) {
                        Text("No Collection").tag(nil as Int64?)
                        ForEach(collections) { collection in
                            Text(collection.name).tag(collection.id as Int64?)
                        }
                    }
                    .accessibilityIdentifier("add-feed-collection-picker")

                    Button {
                        showNewCollection = true
                    } label: {
                        Label("New Collection…", systemImage: "folder.badge.plus")
                            .foregroundStyle(engine.ink)
                    }
                    .accessibilityIdentifier("add-feed-new-collection")
                } header: {
                    Text("Personal Collection")
                } footer: {
                    if isCollectionsLoading {
                        HStack(spacing: 4) {
                            ProgressView().scaleEffect(0.7)
                            Text("Loading collections…").font(.caption)
                        }
                    } else {
                        Text("Personal collections are the folders shown under Source Collections. Catalog categories are kept separate.")
                    }
                }

                // MARK: - Clipboard
                Section {
                    Button {
                        pasteFromClipboard()
                    } label: {
                        Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
                    }
                }
            }
            .navigationTitle(targetCollectionName.map { "Add to \($0)" } ?? "Add Feeds")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        importTask?.cancel()
                        importTask = Task { await importFeeds() }
                    } label: {
                        if isResolving {
                            ProgressView()
                        } else {
                            Text("Add")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(input.isEmpty || isResolving || isCollectionsLoading)
                }
            }
            .alert("New Collection", isPresented: $showNewCollection) {
                TextField("Collection name", text: $newCollectionName)
                Button("Create") {
                    Task { await createCollection() }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Import \(resolvedFeeds.count) feeds?",
                isPresented: $showConfirmation,
                titleVisibility: .visible
            ) {
                Button("Import All (\(resolvedFeeds.count))") {
                    Task { await confirmImport() }
                }
                Button("Cancel", role: .cancel) {
                    resolvedFeeds = []
                    pendingOPMLs = []
                }
            } message: {
                let types = feedTypeSummary()
                if let selectedCollectionName {
                    Text("Found \(resolvedFeeds.count) feeds\(types.isEmpty ? "" : ": \(types)"). Save them to \"\(selectedCollectionName)\"?")
                } else {
                    Text("Found \(resolvedFeeds.count) feeds\(types.isEmpty ? "" : ": \(types)"). Import them without adding them to a personal collection?")
                }
            }
            .onAppear { inputFocused = true }
            .task { await reloadCollections() }
            .onDisappear {
                importTask?.cancel()
                parseDebounceTask?.cancel()
            }
            .onChange(of: input) { _, newValue in
                parseDebounceTask?.cancel()
                guard !newValue.isEmpty else {
                    parsedURLs = []
                    return
                }
                let captured = newValue
                parseDebounceTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    parsedURLs = InputParser.parse(captured)
                }
            }
            .alert("Could not update collection", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "Unknown error")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(uiColor: .systemBackground))
    }

    // MARK: - State for preview/confirm step
    /// The addresses no feed was found at.
    @State private var notFound: [ImportItemResult] = []
    @State private var resolvedFeeds: [ResolvedFeed] = []
    @State private var showConfirmation = false
    @State private var pendingOPMLs: [ClassifiedURL] = []

    // MARK: - Actions

    private func pasteFromClipboard() {
        if let string = UIPasteboard.general.string, !string.isEmpty {
            if input.isEmpty {
                input = string
            } else {
                input += "\n" + string
            }
        }
    }

    private func importFeeds() async {
        // The result is shown below the field, where the keyboard was.
        inputFocused = false
        isResolving = true
        defer { isResolving = false }
        result = nil
        filedSourceCount = 0
        resolvedFeeds = []

        // 1. Parse input
        let classified = InputParser.parse(input)
        guard !classified.isEmpty else { return }

        // 2. Separate OPMLs from regular URLs
        pendingOPMLs = classified.filter { $0.kind == .opml }
        let feedURLs = classified.filter { $0.kind != .opml }

        // 3. Resolve regular URLs to feed URLs
        let resolver = URLResolver()
        let resolved = await resolver.resolveAll(feedURLs)
        guard !Task.isCancelled else { return }

        // 4. Collect resolved feeds (deduplicate by channel for YouTube)
        var feeds: [ResolvedFeed] = []
        var seenChannels = Set<String>()
        for r in resolved {
            for feed in r.feeds {
                if feed.mediaKind == .video {
                    let normalized = feed.feedURL.lowercased()
                    guard seenChannels.insert(normalized).inserted else { continue }
                }
                feeds.append(feed)
            }
        }
        resolvedFeeds = feeds
        notFound = resolved.filter { $0.feeds.isEmpty }.map { result in
            ImportItemResult(
                url: result.source.raw, title: nil,
                status: result.error == .unreachable ? .unreachable : .invalid("No feed found")
            )
        }
        guard !Task.isCancelled else { return }

        // 5. If >5 feeds, show confirmation. Otherwise import directly.
        let totalCount = feeds.count + pendingOPMLs.count
        if totalCount > 5 {
            showConfirmation = true
        } else {
            await confirmImport()
        }
    }

    /// Perform the actual import after preview/confirmation.
    private func confirmImport() async {
        isResolving = true
        defer { isResolving = false }
        let feedURLs = resolvedFeeds.map(\.feedURL)

        // Import resolved feeds
        let importResult = await loader.importFeeds(
            urls: feedURLs,
            category: "Imported"
        )
        guard !Task.isCancelled else { return }

        // Import OPMLs
        var opmlErrors = 0
        var opmlItems: [ImportItemResult] = []
        for opml in pendingOPMLs {
            if let opmlResult = await loader.importOPML(url: opml.url, validate: false) {
                opmlItems += opmlResult.items
            } else {
                opmlErrors += 1
            }
        }
        guard !Task.isCancelled else { return }

        // Combine results
        let allItems = importResult.items + opmlItems + notFound
        result = ImportResult(items: allItems)

        if let selectedCollectionID {
            let sourceURLs = allItems.compactMap { item -> String? in
                switch item.status {
                case .imported, .duplicate: return item.url
                case .invalid, .unreachable: return nil
                }
            }
            do {
                filedSourceCount = try await loader.addSourceURLs(
                    sourceURLs,
                    toCollectionID: selectedCollectionID
                )
                await reloadCollections()
            } catch {
                errorMessage = "The feeds were imported, but could not be saved to the collection: \(error.localizedDescription)"
            }
        }

        // An address that gave nothing stays in the field, to be corrected.
        input = notFound.map(\.url).joined(separator: "\n")
        notFound = []
        resolvedFeeds = []
        pendingOPMLs = []

        // Post toast notification for FeedScreen
        if let r = result, r.importedCount > 0 || filedSourceCount > 0 {
            var message: String
            if filedSourceCount > 0, let selectedCollectionName {
                message = String(localized: "\(filedSourceCount) saved to \(selectedCollectionName)")
            } else {
                message = String(localized: "\(r.importedCount) imported")
            }
            if opmlErrors > 0 {
                message += " · " + String(localized: "\(opmlErrors) unreachable")
            }
            NotificationCenter.default.post(
                name: .feedImportCompleted,
                object: nil,
                userInfo: ["message": message]
            )
        }
    }

    // MARK: - Helpers

    private func reloadCollections() async {
        isCollectionsLoading = true
        defer { isCollectionsLoading = false }
        do {
            collections = try await loader.loadSourceCollections()
            if let selectedCollectionID,
               !collections.contains(where: { $0.id == selectedCollectionID }) {
                self.selectedCollectionID = nil
            }
        } catch {
            collections = []
            selectedCollectionID = nil
            errorMessage = error.localizedDescription
        }
    }

    private func createCollection() async {
        let name = newCollectionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            newCollectionName = ""
            errorMessage = "Collection name cannot be empty."
            return
        }
        do {
            let id = try await loader.createSourceCollection(name: name)
            newCollectionName = ""
            await reloadCollections()
            selectedCollectionID = id
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func feedTypeSummary() -> String {
        let video = resolvedFeeds.filter { $0.mediaKind == .video }.count
        let audio = resolvedFeeds.filter { $0.mediaKind == .audio }.count
        let text = resolvedFeeds.filter { $0.mediaKind == .text }.count
        var parts: [String] = []
        if text > 0 { parts.append("\(text) articles") }
        if video > 0 { parts.append("\(video) YouTube") }
        if audio > 0 { parts.append("\(audio) podcasts") }
        return parts.joined(separator: ", ")
    }

    private func mediaIcon(_ kind: MediaKind) -> String {
        switch kind {
        case .text: return "doc.text"
        case .video: return "play.rectangle.fill"
        case .audio: return "headphones"
        case .forum: return "bubble.left.and.bubble.right.fill"
        }
    }

    private func mediaColor(_ kind: MediaKind) -> Color {
        switch kind {
        case .text: return .blue
        case .video: return .red
        case .audio: return .purple
        case .forum: return .orange
        }
    }
}

// MARK: - Notification

extension Notification.Name {
    static let feedImportCompleted = Notification.Name("feedImportCompleted")
    static let openSourceView = Notification.Name("openSourceView")
}
