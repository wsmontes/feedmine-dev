import FeedDomain
import SwiftUI

/// The one-time invitation at the top of the feed for a reader who updated: three pages of their own feed.
struct LookInviteView: View {
    @Environment(FeedLoader.self) private var loader
    @State private var settings = LookSettings.shared
    @State private var rows: [MainFeedRow] = []

    var body: some View {
        if settings.showsInvite {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Try the magazine?")
                        .font(.headline)
                    Spacer()
                    Button("Close") { settings.dismissInvite() }
                        .font(.caption)
                        .accessibilityIdentifier("look-invite-close")
                }
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(LookPreview.pages(rows: Array(rows.prefix(12)), look: .magazine, maxPages: 3).enumerated()), id: \.offset) { _, page in
                        LookPagePreview(page: page, width: 390)
                            .scaleEffect(0.26, anchor: .topLeading)
                            .frame(width: 101, height: 128, alignment: .topLeading)
                            .clipped()
                            .background(Color(.secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .accessibilityHidden(true)
                    }
                }
                HStack(spacing: 10) {
                    Button("Try the magazine") { settings.acceptInvite() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("look-invite-magazine")
                    Button("Stay with cards") { settings.declineInvite() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("look-invite-cards")
                }
            }
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            .padding(.horizontal, 12)
            .task {
                if rows.isEmpty { rows = Array((loader.runtimePage?() ?? []).suffix(30)) }
            }
        }
    }
}
