import FeedDomain
import SwiftUI

struct RecipePreviewView: View {
    @Environment(FeedLoader.self) private var loader
    let recipe: FeedRecipe
    let edit: () -> Void
    @State private var result: RecipePreview?
    @State private var accepted: Set<String> = []
    @State private var saving = false
    @State private var saved: CuratedFeed?
    @State private var failed: String?

    var body: some View {
        Group {
            if let saved {
                ContentUnavailableView {
                    Label(saved.name, systemImage: "checkmark.circle")
                } description: {
                    Text("Saved as a new feed. Learning is off.")
                } actions: {
                    Button("Open now") {
                        loader.setActivePreset(.curatedFeed(curatedFeedID: saved.id, curatedFeedName: saved.name))
                        loader.incomingRecipe = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recipe-open-now")
                    Button("Done") { loader.incomingRecipe = nil }
                }
            } else if let result {
                Form {
                    Section {
                        Text(verbatim: recipe.name).font(.title2.bold())
                        if recipe.look != nil {
                            Label("This feed brings its own look.", systemImage: "paintpalette")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(result.lanes) { lane in
                            laneRow(lane)
                        }
                        if result.incomplete { Text("Some saved stories could not be checked.") }
                    }
                    preferences
                    warnings(result)
                    if !result.unknownSources.isEmpty { approvals(result.unknownSources) }
                    Section {
                        if result.rows.isEmpty {
                            Text("No matching stories on the current page. You can still save this feed.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(result.rows) { row in
                            FeedItemCardView(
                                item: row.item, isRead: row.card.isRead, isBookmarked: row.card.isBookmarked,
                                mediaSlot: row.mediaSlot, affordances: row.card.affordances
                            )
                            .allowsHitTesting(false)
                        }
                    } header: { Text("Examples") }
                    Section {
                        if let failed { Text(verbatim: failed).foregroundStyle(.red) }
                        if saving { ProgressView() }
                        Button("Save as new feed") { save() }
                            .accessibilityIdentifier("recipe-save")
                        Button("Edit JSON", action: edit)
                    }
                }
                .disabled(saving)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Preview recipe")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(saving || saved != nil)
        .interactiveDismissDisabled(saving)
        .task(id: loader.sourceRegistry.sourceRevision) {
            guard saved == nil else { return }
            let next = await loader.previewRecipe(recipe)
            guard !Task.isCancelled else { return }
            result = next
            accepted.formIntersection(next.unknownSources)
        }
    }

    private func laneRow(_ lane: RecipePreview.Lane) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(lane.share, format: .percent.precision(.fractionLength(0...2)))
                .font(.headline.monospacedDigit())
            Text(verbatim: lane.name).font(.headline)
            if lane.sources == 0 || (lane.readsStories && lane.stories == 0) {
                Label("Nothing found for this lane", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if lane.readsStories {
                Text("\(lane.stories) saved stories")
            } else {
                Text("\(lane.sources) sources")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("recipe-lane-\(lane.id)")
    }

    @ViewBuilder private var preferences: some View {
        ForEach(recipe.lanes.indices, id: \.self) { index in
            let lane = recipe.lanes[index]
            let weights = recipe.prefer.merging(lane.prefer, uniquingKeysWith: +).filter { $0.value != 0 }
            if !weights.isEmpty {
                Section {
                    ForEach(weights.keys.sorted(), id: \.self) { key in
                        let weight = weights[key] ?? 0
                        Label {
                            Text(verbatim: key + "  " + weight.formatted())
                        } icon: {
                            Image(systemName: weight > 0 ? "hand.thumbsup" : "hand.thumbsdown")
                        }
                    }
                } header: { Text(verbatim: lane.name) }
            }
        }
    }

    @ViewBuilder private func warnings(_ preview: RecipePreview) -> some View {
        if !preview.missingNames.isEmpty {
            Section("Names not found") {
                ForEach(preview.missingNames, id: \.self) { Text(verbatim: $0) }
            }
        }
        if !preview.unknownPreferences.isEmpty {
            Section("Preferences without matching sources") {
                ForEach(preview.unknownPreferences, id: \.self) { Text(verbatim: $0) }
            }
        }
    }

    private func approvals(_ addresses: [String]) -> some View {
        Section {
            Button("Accept all") { accepted = Set(addresses) }
            ForEach(addresses, id: \.self) { address in
                Toggle(isOn: Binding(
                    get: { accepted.contains(address) },
                    set: { if $0 { accepted.insert(address) } else { accepted.remove(address) } }
                )) { Text(verbatim: address).font(.callout) }
            }
        } header: { Text("New sources") }
        footer: { Text("Only selected addresses will be checked and added when you save.") }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        failed = nil
        Task {
            defer { saving = false }
            do { saved = try await loader.saveRecipe(recipe, adding: Array(accepted)) }
            catch let error as RecipeSourceFailure {
                failed = String(localized: "Could not verify these sources. Deselect them to save without adding them.")
                    + "\n" + error.addresses.joined(separator: "\n")
            } catch let error as RecipeProblems {
                failed = error.localizedTitle + "\n" + error.text
            } catch {
                failed = String(localized: "Could not save this feed.")
            }
        }
    }
}
