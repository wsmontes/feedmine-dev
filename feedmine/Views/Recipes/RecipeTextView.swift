import FeedDomain
import SwiftUI
import UniformTypeIdentifiers

struct RecipeEntry: Identifiable {
    enum Start {
        case file(URL), paste, edit(FeedRecipe), answer(String), create, mix
    }
    let id = UUID()
    let start: Start
    init(_ start: Start) { self.start = start }
}

struct RecipeActions: View {
    @Environment(FeedLoader.self) private var loader

    var body: some View {
        Button { loader.pickingRecipe = true } label: {
            Label("Open recipe…", systemImage: "doc")
        }
        Button { loader.incomingRecipe = RecipeEntry(.paste) } label: {
            Label("Paste recipe", systemImage: "doc.on.clipboard")
        }
        .accessibilityIdentifier("recipe-paste")
        Button { loader.incomingRecipe = RecipeEntry(.create) } label: {
            Label("Create with AI", systemImage: "sparkles")
        }
        .accessibilityIdentifier("recipe-create-ai")
        Button { loader.incomingRecipe = RecipeEntry(.mix) } label: {
            Label("Mix feeds", systemImage: "slider.horizontal.3")
        }
        .accessibilityIdentifier("recipe-mix")
        if let recipe = loader.activeRecipe {
            Button { loader.incomingRecipe = RecipeEntry(.edit(recipe)) } label: {
                Label("Edit JSON as a copy", systemImage: "curlybraces")
            }
        }
    }
}

struct RecipeSheet: ViewModifier {
    @Environment(FeedLoader.self) private var loader

    func body(content: Content) -> some View {
        @Bindable var model = loader
        content.sheet(item: $model.incomingRecipe) { entry in
            NavigationStack {
                switch entry.start {
                case .create: CreateWithAIView()
                case .mix: CombineRecipesView()
                default: RecipeTextView(start: entry.start)
                }
            }
            .id(entry.id)
        }
        .fileImporter(isPresented: $model.pickingRecipe, allowedContentTypes: [
            UTType(exportedAs: "com.feedmine.recipe", conformingTo: .json), .json
        ]) { result in
            if case .success(let url) = result { loader.requestIncomingRecipe(RecipeEntry(.file(url))) }
        }
    }
}

struct RecipeTextView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(FeedLoader.self) private var loader
    let start: RecipeEntry.Start
    @State private var text = ""
    @State private var revision = 0
    @State private var issue: RecipeProblems?
    @State private var ready: FeedRecipe?
    @State private var preview: FeedRecipe?
    @State private var checking = false
    @State private var copied = false
    @State private var failed = false
    @State private var reading = false
    @State private var showAutomatically = false
    @State private var started = false

    var body: some View {
        Form {
            Section {
                PasteButton(payloadType: String.self) { values in
                    receive(values.joined(separator: "\n"))
                }
                .accessibilityIdentifier("recipe-receive")
                TextEditor(text: Binding(get: { text }, set: { replace($0, automatically: false) }))
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 220)
                    .accessibilityLabel("Recipe JSON")
                    .accessibilityIdentifier("recipe-json")
            } header: { Text("Recipe JSON") }
            if reading || checking { ProgressView() }
            if failed { Text("Could not read this recipe.").foregroundStyle(.red) }
            if let issue {
                Section {
                    Label(issue.localizedTitle, systemImage: "exclamationmark.triangle")
                    Text(verbatim: issue.text).font(.callout).textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = RecipeRequest.correction(for: issue)
                        copied = true
                    } label: {
                        Label("Copy for AI", systemImage: "doc.on.doc")
                    }
                    if copied { Text("Copied").foregroundStyle(.secondary) }
                }
            }
            Button("Preview recipe") { preview = ready }
                .disabled(ready == nil || checking)
                .accessibilityIdentifier("recipe-preview")
        }
        .navigationTitle("Recipe")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            loader.recipeEditorDirty = false
            loader.pendingIncomingRecipe = nil
        }
        .alert(
            "Replace unsaved recipe?",
            isPresented: Binding(
                get: { loader.pendingIncomingRecipe != nil },
                set: { if !$0 { loader.declinePendingIncomingRecipe() } }
            )
        ) {
            Button("Replace", role: .destructive) { loader.acceptPendingIncomingRecipe() }
            Button("Cancel", role: .cancel) { loader.declinePendingIncomingRecipe() }
        } message: {
            Text("Opening this file replaces the text you have not saved.")
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        .navigationDestination(item: $preview) { recipe in
            RecipePreviewView(recipe: recipe) {
                preview = nil
                replace(recipe.text, automatically: false)
            }
        }
        .task {
            guard !started else { return }
            started = true
            switch start {
            case .paste, .create, .mix: break
            case .answer(let text): receive(text)
            case .edit(let recipe): replace(recipe.text, automatically: false)
            case .file(let url):
                reading = true
                defer { reading = false }
                do {
                    let value = try await Self.fileText(url)
                    if text.isEmpty { receive(value) }
                } catch let problem as RecipeProblems { issue = problem }
                catch { failed = true }
            }
        }
        .task(id: revision) {
            let input = text
            guard !input.isEmpty, checking else { return }
            do {
                try await Task.sleep(for: .milliseconds(220))
                let pasted = showAutomatically
                let recipe = try await Task.detached(priority: .userInitiated) {
                    guard let vocabulary = OPMLParser.recipeVocabulary else { throw CuratedFeedError.invalidDefinition }
                    if pasted { return try RecipeInbox.read(input, vocabulary: vocabulary) }
                    return try RecipeReader.read(Data(input.utf8), vocabulary: vocabulary)
                }.value
                try Task.checkCancellation()
                guard input == text else { return }
                ready = recipe
                if pasted { preview = recipe }
            } catch is CancellationError { return }
            catch let problems as RecipeProblems {
                guard !Task.isCancelled, input == text else { return }
                issue = problems
            } catch {
                guard !Task.isCancelled, input == text else { return }
                failed = true
            }
            checking = false
        }
    }

    private func receive(_ input: String) {
        if input.utf8.count > 1 << 20 {
            replace("", automatically: false)
            issue = RecipeProblems(all: [], kind: .tooLarge)
        } else if input == text, let ready {
            preview = ready
        } else {
            replace(input, automatically: true)
        }
    }

    private func replace(_ input: String, automatically: Bool) {
        ready = nil
        failed = false
        copied = false
        issue = nil
        checking = !input.isEmpty
        showAutomatically = automatically
        text = input
        revision += 1
        loader.recipeEditorDirty = !input.isEmpty
    }

    private nonisolated static func fileText(_ url: URL) async throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 1 << 20
        var data = Data()
        while let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            if data.count > limit { throw RecipeProblems(all: [], kind: .tooLarge) }
        }
        guard !data.isEmpty, let input = String(data: data, encoding: .utf8) else {
            throw RecipeProblems(all: [], kind: .brokenJSON)
        }
        return input
    }
}

extension RecipeProblems {
    var localizedTitle: String {
        switch kind {
        case .noRecipe: String(localized: "No FeedMine recipe found.")
        case .cutAnswer: String(localized: "The answer ends before the recipe is complete.")
        case .newerVersion: String(localized: "This recipe needs a newer version of FeedMine.")
        case .tooLarge: String(localized: "The recipe exceeds 1 MB.")
        case .brokenJSON: String(localized: "Check the JSON syntax.")
        case .invalidFields: String(localized: "Check these recipe fields.")
        }
    }
}
