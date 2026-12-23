import SwiftUI

struct SourceManagementView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.dismiss) private var dismiss
    @State private var showFileImporter = false
    @State private var importMessage: String?
    @State private var isImporting = false
    @State private var check: [String: Bool] = [:]
    @State private var isChecking = false
    @State private var checkTask: Task<Void, Never>?
    @State private var pendingCategoryIDs = Set<String>()
    @State private var enabledPendingCategoryIDs = Set<String>()

    var body: some View {
        let added = loader.addedSources
        let categories = Dictionary(grouping: loader.sources, by: \.category)
            .map { (name: $0.key, sources: $0.value) }.sorted { $0.name < $1.name }
        NavigationStack {
            List {
                if !added.isEmpty { addedSection(added) }

                Section {
                    Button { showFileImporter = true } label: {
                        HStack {
                            Label("Import OPML File", systemImage: "doc.badge.plus")
                            if isImporting { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(isImporting)
                    if let importMessage {
                        Text(importMessage).font(.caption).foregroundStyle(.quiet)
                    }
                    NavigationLink { ExportView() } label: {
                        Label("Export Sources", systemImage: "square.and.arrow.up")
                    }
                } header: {
                    Text("Import & Export")
                        .foregroundStyle(.quiet)
                } footer: {
                    Text("Import an OPML file or export in multiple formats (OPML, CSV, Markdown, HTML, JSON).")
                        .foregroundStyle(.quiet)
                }

                Section {
                    HStack {
                        Text("Enabled")
                        Spacer()
                        Text("\(loader.enabledSources.count) of \(loader.sources.count)")
                            .foregroundStyle(.quiet)
                    }
                } footer: {
                    Text("When you turn a source off, its posts leave the feed.")
                        .foregroundStyle(.quiet)
                }

                Section(quiet: "Categories") {
                    ForEach(categories, id: \.name) { category in
                        NavigationLink {
                            CategorySourcesView(name: category.name, sources: category.sources)
                        } label: {
                            HStack {
                                Label("\(category.name) (\(category.sources.count))", systemImage: icon(category.name))
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: {
                                        pendingCategoryIDs.contains(category.name)
                                            ? enabledPendingCategoryIDs.contains(category.name)
                                            : loader.isCategoryEnabled(category.name)
                                    },
                                    set: { setCategory(category.name, enabled: $0) }
                                ))
                                .labelsHidden()
                                .tint(.green)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Sources")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .sheetHeights([.medium, .large])
        .presentationBackground(Color(uiColor: .systemBackground))
        .onDisappear { checkTask?.cancel() }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.xml, .init(filenameExtension: "opml")!]
        ) { picked in
            switch picked {
            case .success(let url): Task { await importFile(url) }
            case .failure(let error): importMessage = error.localizedDescription
            }
        }
    }

    private func addedSection(_ added: [FeedSource]) -> some View {
        Section {
            ForEach(added, id: \.url) { source in
                HStack {
                    SourceToggleRow(source: source)
                    if let answers = check[source.url] {
                        Image(systemName: answers ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(answers ? .green : .red)
                            .accessibilityLabel(answers ? "OK" : "Failed")
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        Task { await loader.removeAddedSource(source.url) }
                    } label: { Label("Remove", systemImage: "trash") }
                }
            }
            Button {
                checkTask = Task { await checkAdded(added) }
            } label: {
                HStack {
                    Label("Test These Sources", systemImage: "checkmark.circle")
                    if isChecking { Spacer(); ProgressView() }
                }
            }
            .disabled(isChecking)
        } header: {
            Text("Added by You")
                .foregroundStyle(.quiet)
        } footer: {
            Text("Swipe a source to remove it.")
                .foregroundStyle(.quiet)
        }
    }

    private func importFile(_ url: URL) async {
        isImporting = true
        defer { isImporting = false }
        importMessage = await loader.importFile(url)
    }

    private func checkAdded(_ sources: [FeedSource]) async {
        isChecking = true
        defer { isChecking = false }
        check = [:]
        let resolver = URLResolver()
        await withTaskGroup(of: (String, Bool).self) { group in
            var waiting = sources.makeIterator()
            func next() {
                guard let source = waiting.next() else { return }
                group.addTask { (source.url, await resolver.answersWithAFeed(source.url)) }
            }
            for _ in 0..<5 { next() }
            while let (url, answers) = await group.next(), !Task.isCancelled {
                check[url] = answers
                next()
            }
            group.cancelAll()
        }
    }

    private func setCategory(_ category: String, enabled: Bool) {
        pendingCategoryIDs.insert(category)
        if enabled {
            enabledPendingCategoryIDs.insert(category)
        } else {
            enabledPendingCategoryIDs.remove(category)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        // The switch moves first: a category can hold thousands of sources.
        DispatchQueue.main.async {
            guard pendingCategoryIDs.contains(category), enabledPendingCategoryIDs.contains(category) == enabled else { return }
            loader.setCategoryEnabled(category, enabled: enabled)
            pendingCategoryIDs.remove(category)
        }
    }

    private func icon(_ category: String) -> String {
        switch category.lowercased() {
        case "tech": return "laptopcomputer"
        case "news": return "newspaper.fill"
        case "science": return "flask.fill"
        case "design": return "paintpalette.fill"
        case "culture": return "theatermasks.fill"
        default: return "dot.radiowaves.left.and.right"
        }
    }
}

private struct CategorySourcesView: View {
    let name: String
    let sources: [FeedSource]
    @State private var query = ""

    var body: some View {
        List(query.isEmpty ? sources : sources.filter { $0.title.localizedStandardContains(query) }, id: \.url) {
            SourceToggleRow(source: $0)
        }
        .searchable(text: $query)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SourceToggleRow: View {
    @Environment(FeedLoader.self) private var loader
    let source: FeedSource

    var body: some View {
        Toggle(isOn: Binding(
            get: { loader.isSourceEnabled(source.url) },
            set: { _ in loader.toggleSource(source.url) }
        )) {
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title).font(.subheadline)
                Text(source.url).font(.caption2).foregroundStyle(.quiet).lineLimit(1)
            }
        }
        .tint(.green)
    }
}
