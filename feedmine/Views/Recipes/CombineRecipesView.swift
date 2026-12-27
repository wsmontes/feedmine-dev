import FeedDomain
import SwiftUI

extension RecipeCatalogue {
    /// Compile each lane with its own feed's defaults and no earlier lane to take sources away.
    nonisolated static func mix(
        _ parts: [(recipe: FeedRecipe, part: Double)], name: String, sources: [FeedSource]
    ) async throws -> FeedRecipe {
        let known = Self.sources(sources, withStyles: false)
        var widths: [[Int]] = []
        for part in parts {
            var row: [Int] = []
            for lane in part.recipe.lanes {
                try Task.checkCancellation()
                var alone = part.recipe
                alone.lanes = [lane]
                let compiled = CompiledRecipe(alone, sources: known, address: OPMLParser.normalizeURL)
                let only = compiled.lanes[0]
                row.append(only.whole.count + only.byStory.count)
            }
            widths.append(row)
        }
        return try FeedRecipe.combining(parts, name: name) { widths[$0][$1] }
    }
}

struct CombineRecipesView: View {
    @Environment(FeedLoader.self) private var loader
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [RecipeChoice] = []
    @State private var parts: [String: Int] = [:]
    @State private var name = ""
    @State private var loading = true
    @State private var mixing = false
    @State private var errorText: String?
    @State private var mixed: String?
    @State private var job: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                TextField("Feed name", text: $name)
                    .accessibilityIdentifier("recipe-mix-name")
            } footer: { Text("Choose two to five feeds. Their originals stay unchanged.") }
            if loading { ProgressView() }
            else if choices.count < 2 { Text("You need at least two feeds to make a mix.") }
            ForEach(choices) { choice in
                Section {
                    Toggle(isOn: Binding(
                        get: { parts[choice.id] != nil },
                        set: { parts[choice.id] = $0 ? 50 : nil }
                    )) { Text(verbatim: choice.recipe.name) }
                    .disabled(parts.count >= 5 && parts[choice.id] == nil)
                    if let part = parts[choice.id] {
                        let fraction = Double(part) / Double(max(1, parts.values.reduce(0, +)))
                        Stepper(value: Binding(
                            get: { parts[choice.id] ?? 50 },
                            set: { parts[choice.id] = $0 }
                        ), in: 1...100) {
                            VStack(alignment: .leading) {
                                Text("\(part) parts")
                                Text(fraction, format: .percent.precision(.fractionLength(0...1)))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(choice.notes, id: \.self) { Text(verbatim: $0).font(.footnote) }
                    }
                }
            }
            if let errorText { Text(verbatim: errorText).foregroundStyle(.red) }
            if mixing { ProgressView() }
            Button("Preview recipe") { mix() }
                .disabled(parts.count < 2 || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("recipe-mix-preview")
        }
        .disabled(mixing)
        .navigationTitle("Mix feeds")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        .navigationDestination(item: $mixed) { value in RecipeTextView(start: .answer(value)) }
        .task {
            guard loading else { return }
            defer { loading = false }
            do { choices = try await loader.recipeChoices() }
            catch { errorText = String(localized: "Could not load feeds.") }
        }
        .onDisappear { job?.cancel() }
    }

    private func mix() {
        guard !mixing else { return }
        let selected = choices.compactMap { choice in
            parts[choice.id].map { (recipe: choice.recipe, part: Double($0)) }
        }
        mixing = true
        errorText = nil
        job = Task {
            defer { mixing = false }
            do {
                let recipe = try await RecipeCatalogue.mix(
                    selected, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    sources: loader.sourceRegistry.sources
                )
                try Task.checkCancellation()
                mixed = recipe.text
            } catch is CancellationError { return }
            catch let problems as RecipeProblems { errorText = problems.localizedTitle + "\n" + problems.text }
            catch { errorText = String(localized: "Could not mix these feeds.") }
        }
    }
}
