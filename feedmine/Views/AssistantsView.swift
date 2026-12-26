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

    /// What leaves the phone is agreed to before the shortcut is handed over (App Review Guideline 5.1.2).
    @State private var asking: Assistant?

    private let assistants = [Assistant(name: "Claude"), Assistant(name: "ChatGPT")]

    var body: some View {
        List {
            Section {
                Label("“Siri, today’s news in FeedMine”", systemImage: "newspaper")
                Label("“Siri, find stories in FeedMine”", systemImage: "magnifyingglass")
                Label("“Siri, my saved stories in FeedMine”", systemImage: "bookmark")
                Label("“Siri, stories I opened in FeedMine”", systemImage: "clock")
            } header: {
                Text("Siri and Spotlight").foregroundStyle(.quiet)
            } footer: {
                Text("Ready to use. Nothing to set up.").foregroundStyle(.quiet)
            }

            Section {
                ForEach(assistants) { assistant in
                    if assistant.file != nil {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(verbatim: assistant.name).font(.headline)
                                Spacer()
                                Button("Add shortcut") { asking = assistant }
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
        .alert(
            asking?.name ?? "", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking
        ) { assistant in
            Button("Add shortcut") {
                guard let file = assistant.file else { return }
                // The alert has to be gone: nothing can be presented over one that is leaving.
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    ShareSheet.present([file])
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your question and up to 12 stories about it go to the assistant you choose. Its app must be on this iPhone.")
        }
        .navigationTitle("Talk to your news")
        .navigationBarTitleDisplayMode(.inline)
    }
}
