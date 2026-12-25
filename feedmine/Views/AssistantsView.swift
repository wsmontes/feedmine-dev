import AppIntents
import SwiftUI

/// "Talk to your news": what Siri already answers, and the ready-made shortcuts for the reader's assistants.
struct AssistantsView: View {
    /// A shortcut in the app's bundle, signed for anyone to add. Its name is what the reader says to Siri.
    private struct Assistant: Identifiable {
        let name: String
        var id: String { name }
        var shortcut: String { "FeedMine \(name)" }
        var file: URL? { Bundle.main.url(forResource: shortcut, withExtension: "shortcut") }
    }

    private let assistants = [Assistant(name: "Claude"), Assistant(name: "ChatGPT")]

    var body: some View {
        List {
            Section {
                SiriTipView(intent: TodayStoriesIntent())
                SiriTipView(intent: StoriesAboutIntent())
                SiriTipView(intent: SavedStoriesIntent())
                SiriTipView(intent: OpenedStoriesIntent())
            } header: {
                Text("Siri and Spotlight").foregroundStyle(.quiet)
            } footer: {
                Text("Ready to use. Nothing to set up.").foregroundStyle(.quiet)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            Section {
                ForEach(assistants) { assistant in
                    if let file = assistant.file {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(verbatim: assistant.name).font(.headline)
                                Spacer()
                                ShareLink(item: file) { Text("Add shortcut") }
                                    .buttonStyle(.bordered)
                                    .accessibilityIdentifier("add-shortcut-\(assistant.name)")
                            }
                            Text("Then say “Siri, \(assistant.shortcut)” and ask your question.")
                                .font(.footnote).foregroundStyle(.quiet)
                        }
                        .padding(.vertical, 4)
                    }
                }
            } header: {
                Text("Assistants").foregroundStyle(.quiet)
            } footer: {
                Text("Your question and up to 12 stories about it go to the assistant you choose. Its app must be on this iPhone.")
                    .foregroundStyle(.quiet)
            }
        }
        .navigationTitle("Talk to your news")
        .navigationBarTitleDisplayMode(.inline)
    }
}
