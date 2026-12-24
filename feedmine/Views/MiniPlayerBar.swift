import SwiftUI

struct MiniPlayerBar: View {
    @State private var player = AudioPlayerManager.shared
    @State private var showFullPlayer = false
    @State private var artworkFailed = false

    var body: some View {
        if let item = player.currentItem {
            VStack(spacing: 0) {
                // Progress bar
                GeometryReader { geo in
                    Capsule()
                        .fill(CircadianEngine.shared.ink.opacity(0.25))
                        .frame(height: 3)
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(CircadianEngine.shared.accent)
                                .frame(width: geo.size.width * player.progress, height: 3)
                                .animation(.smooth(duration: 0.5), value: player.progress)
                        }
                }
                .frame(height: 3)

                HStack(spacing: 12) {
                    // Artwork
                    if let artwork = player.artwork {
                        Image(uiImage: artwork)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .accessibilityHidden(true)
                    } else if !artworkFailed,
                       let url = item.bestImageURL ?? item.imageURL,
                       let imageURL = URL(string: url) {
                        CachedAsyncImage(url: imageURL, onResult: { success in
                            if !success { artworkFailed = true }
                        })
                            .scaledToFill()
                            .frame(width: 40, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(.systemGray5))
                            .frame(width: 40, height: 40)
                            .overlay(Image(systemName: "waveform").font(.caption).foregroundStyle(.quiet))
                    }

                    // Title + source
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.subheadline)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Text(item.sourceTitle)
                            .font(.caption)
                            .foregroundStyle(.quiet)
                    }

                    Spacer()

                    // Time
                    Text(player.currentTimeFormatted)
                        .font(.caption2)
                        .foregroundStyle(.quiet)
                        .monospacedDigit()

                    // Play/Pause
                    Button {
                        let impact = UIImpactFeedbackGenerator(style: .light)
                        impact.impactOccurred()
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 36, height: 36)
                    }

                    // Close
                    Button {
                        let impact = UIImpactFeedbackGenerator(style: .light)
                        impact.impactOccurred()
                        player.stop()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.quiet)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            // The empty space between the title and the time opens the player too.
            .contentShape(Rectangle())
            .onTapGesture { showFullPlayer = true }
            .sheet(isPresented: $showFullPlayer) {
                FullPlayerView()
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: player.currentItem != nil)
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: player.currentItem?.id)
            .onChange(of: player.currentItem?.id) { _, _ in
                artworkFailed = false
            }
        }
    }
}

// MARK: - Full Player Sheet

struct FullPlayerView: View {
    @State private var player = AudioPlayerManager.shared
    @State private var artworkFailed = false
    @State private var selectedSource: SourceReference?
    @State private var sourceToCollect: SourceReference?
    @State private var pageItem: FeedItem?
    @Environment(\.dismiss) private var dismiss
    @Environment(FeedLoader.self) private var loader

    var body: some View {
        NavigationStack {
            VStack(spacing: 32) {
                Spacer()

                // Artwork — long press for context menu
                if let artwork = player.artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 280, height: 280)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .shadow(radius: 20)
                        .accessibilityHidden(true)
                        .contextMenu { playerContextMenu }
                } else if !artworkFailed,
                   let item = player.currentItem,
                   let url = item.bestImageURL ?? item.imageURL,
                   let imageURL = URL(string: url) {
                    CachedAsyncImage(url: imageURL, onResult: { success in
                        if !success { artworkFailed = true }
                    })
                        .scaledToFill()
                        .frame(width: 280, height: 280)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .shadow(radius: 20)
                        .contextMenu { playerContextMenu }
                } else {
                    RoundedRectangle(cornerRadius: 20)
                        .fill(Color(.systemGray5))
                        .frame(width: 280, height: 280)
                        .overlay(
                            Image(systemName: "waveform")
                                .font(.system(size: 60))
                                .foregroundStyle(.quiet)
                        )
                        .contextMenu { playerContextMenu }
                }

                // Title + source
                VStack(spacing: 4) {
                    Text(player.currentItem?.title ?? "")
                        .font(.title3)
                        .fontWeight(.bold)
                        .multilineTextAlignment(.center)
                    Text(player.currentItem?.sourceTitle ?? "")
                        .font(.subheadline)
                        .foregroundStyle(.quiet)
                }
                .padding(.horizontal, 32)

                // Scrubber
                VStack(spacing: 8) {
                    Slider(value: Binding(
                        get: { player.scrubTime },
                        set: { player.scrubTime = $0 }
                    ), in: 0...max(player.duration, 1), onEditingChanged: { editing in
                        if !editing { player.commitScrub() }
                    })
                    .tint(CircadianEngine.shared.ink)

                    HStack {
                        Text(player.currentTimeFormatted)
                            .font(.caption)
                            .foregroundStyle(.quiet)
                            .monospacedDigit()
                        Spacer()
                        Text(player.durationFormatted)
                            .font(.caption)
                            .foregroundStyle(.quiet)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, 32)

                // Controls
                HStack(spacing: 60) {
                    Button {
                        let impact = UIImpactFeedbackGenerator(style: .light)
                        impact.impactOccurred()
                        player.seekBackward(15)
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.title)
                    }

                    Button {
                        let impact = UIImpactFeedbackGenerator(style: .medium)
                        impact.impactOccurred()
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 64))
                            .foregroundStyle(CircadianEngine.shared.ink)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .animation(.interactiveSpring(response: 0.3, dampingFraction: 0.6), value: player.isPlaying)

                    Button {
                        let impact = UIImpactFeedbackGenerator(style: .light)
                        impact.impactOccurred()
                        player.seekForward(15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.title)
                    }
                }

                // More actions
                if let item = player.currentItem {
                    Menu {
                        playerContextMenu
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.title3)
                            .foregroundStyle(.quiet)
                            .frame(width: 32, height: 32)
                    }
                }

                Spacer()

                // Podcast badge
                if let dur = player.currentItem?.durationFormatted {
                    HStack(spacing: 4) {
                        Image(systemName: "headphones")
                            .font(.caption2)
                        Text("Podcast · \(dur)")
                            .font(.caption2)
                    }
                    .foregroundStyle(.quiet)
                    .padding(.bottom, 16)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        let impact = UIImpactFeedbackGenerator(style: .light)
                        impact.impactOccurred()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.large])
        .sheet(item: $selectedSource) { SourceFeedView(source: $0) }
        .sheet(item: $pageItem) { ArticleReaderView(item: $0) }
        .sheet(item: $sourceToCollect) { AddSourceToCollectionSheet(source: $0) }
        .onChange(of: player.currentItem?.id) { _, _ in
            artworkFailed = false
        }
    }

    @ViewBuilder
    private var playerContextMenu: some View {
        if let item = player.currentItem {
            BookmarkBoxContextMenu(itemID: item.id)

            if let page = loader.page(for: item) {
                Button { pageItem = item } label: { Label(page.actionName, systemImage: "doc.text") }
            }

            Button {
                selectedSource = loader.sourceReference(for: item)
            } label: {
                Label("View Source", systemImage: "rectangle.stack")
            }

            Button {
                sourceToCollect = loader.sourceReference(for: item)
            } label: {
                Label("Add Source to Collection", systemImage: "rectangle.stack.badge.plus")
            }

            Button {
                UIPasteboard.general.url = URL(string: item.url)
            } label: {
                Label("Copy Link", systemImage: "doc.on.doc")
            }

            ShareLink(item: URL(string: item.url) ?? URL(string: "https://feedmine.app")!) {
                Label("Share Link", systemImage: "link")
            }
        }
    }
}
