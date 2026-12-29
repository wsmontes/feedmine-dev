import FeedDomain
import SwiftUI

struct RecipeChoice: Identifiable {
    let id: String
    let recipe: FeedRecipe
    let notes: [String]
    let current: Bool
}

extension FeedLoader {
    func recipeChoices() async throws -> [RecipeChoice] {
        var choices = try await loadCuratedFeeds().map { feed in
            RecipeChoice(
                id: "feed-\(feed.id)", recipe: feed.recipe, notes: [],
                current: activePreset.curatedFeedID == feed.id
            )
        }
        for feed in try await loadSmartFeeds() {
            let export = try await exportedRecipe(smartFeedID: feed.id)
            choices.append(RecipeChoice(
                id: "smart-\(feed.id)", recipe: export.recipe,
                notes: RecipeExport.notes(leftOut: export.leftOut, added: 0),
                current: activePreset.smartFeedID == feed.id
            ))
        }
        return choices
    }
}

struct CreateWithAIView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [RecipeChoice] = []
    @State private var selected: Set<String> = []
    @State private var wish = ""
    @State private var answer: String?
    @State private var copied = false
    @State private var failed = false
    @State private var confirm = false
    @State private var ready = false

    private var inputs: [FeedRecipe] {
        choices.filter { selected.contains($0.id) }.map(\.recipe)
    }

    var body: some View {
        Form {
            Section("What would you like in your feed?") {
                TextField("Describe your feed", text: $wish, axis: .vertical)
                    .lineLimit(3...10)
                    .accessibilityIdentifier("recipe-wish")
            }
            Section {
                Button {
                    selected.removeAll()
                } label: {
                    Label("Start from scratch", systemImage: selected.isEmpty ? "checkmark.circle.fill" : "circle")
                }
                ForEach(choices) { choice in
                    let picked = selected.contains(choice.id)
                    Button {
                        if picked { selected.remove(choice.id) } else { selected.insert(choice.id) }
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(verbatim: choice.recipe.name)
                                if choice.current { Text("Start from this feed").font(.caption) }
                            }
                        } icon: { Image(systemName: picked ? "checkmark.circle.fill" : "circle") }
                    }
                    .disabled(!picked && selected.count == 2)
                    if picked {
                        ForEach(choice.notes, id: \.self) { Text(verbatim: $0).font(.footnote) }
                    }
                }
            } footer: {
                Text("Choose up to two feeds. The request includes their recipes and the complete schema.")
            }
            Section {
                Button("Copy request") {
                    if inputs.contains(where: { loader.addedAddresses(in: $0) > 0 }) { confirm = true }
                    else { copy() }
                }
                .disabled(!ready || (inputs.isEmpty && wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                .accessibilityIdentifier("recipe-copy-request")
                if copied { Text("Request copied").foregroundStyle(.secondary) }
                Text("Paste the request into your AI, then paste its reply here.")
                PasteButton(payloadType: String.self) { values in answer = values.joined(separator: "\n") }
                    .accessibilityLabel("Paste answer")
                    .accessibilityIdentifier("recipe-answer")
                if failed { Text("Could not prepare the request.").foregroundStyle(.red) }
            }
        }
        .navigationTitle("Create with AI")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        .navigationDestination(item: $answer) { value in RecipeTextView(start: .answer(value)) }
        .confirmationDialog("The request includes addresses you added. Check that they are not private.",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button("Copy request") { copy() }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: wish) { copied = false }
        .onChange(of: selected) { copied = false }
        .task {
            guard !ready else { return }
            do {
                choices = try await loader.recipeChoices()
                if let active = choices.first(where: \.current) { selected.insert(active.id) }
            } catch { failed = true }
            ready = true
        }
    }

    private func copy() {
        guard let url = Bundle.main.url(forResource: "recipe-1.schema", withExtension: "json"),
              let schema = try? String(contentsOf: url, encoding: .utf8) else { failed = true; return }
        UIPasteboard.general.string = RecipeRequest.text(wish: wish, startingFrom: inputs, schema: schema)
        copied = true
        failed = false
    }
}
