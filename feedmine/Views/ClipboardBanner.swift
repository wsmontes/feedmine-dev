import SwiftUI
import UIKit

/// Banner that appears when the app detects a URL in the clipboard.
/// Non-invasive: shows once per clipboard content, dismissable.
struct ClipboardBanner: View {
    @Environment(FeedLoader.self) private var loader
    @State private var engine = CircadianEngine.shared
    @State private var clipboardURL: String?
    @State private var dismissed = false
    @State private var importing = false

    var body: some View {
        if let url = clipboardURL, !dismissed, !importing {
            HStack(spacing: 10) {
                Image(systemName: "doc.on.clipboard")
                    .font(.caption)
                    .foregroundStyle(engine.ink)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Add from clipboard?")
                        .font(.caption)
                        .fontWeight(.medium)
                    Text(displayURL(url))
                        .font(.caption2)
                        .foregroundStyle(.quiet)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    importing = true
                    Task {
                        let result = await loader.importFeeds(urls: [url])
                        NotificationCenter.default.post(
                            name: .feedImportCompleted,
                            object: nil,
                            userInfo: ["message": result.importedCount > 0
                                ? String(localized: "\(result.importedCount) imported") : String(localized: "Could not import feed")]
                        )
                        importing = false
                        dismissed = true
                    }
                } label: {
                    Text("Add")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(engine.fill, in: Capsule())
                }

                Button {
                    withAnimation(.easeOut(duration: 0.2)) { dismissed = true }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                        .foregroundStyle(.quiet)
                }
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func displayURL(_ url: String) -> String {
        guard let parsed = URL(string: url) else { return url }
        let host = parsed.host?.replacingOccurrences(of: "www.", with: "") ?? url
        return host
    }
}

extension ClipboardBanner {
}
