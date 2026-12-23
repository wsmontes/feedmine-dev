import AVFoundation
import MediaPlayer
import Observation

@MainActor
@Observable
final class AudioPlayerManager {
    static let shared = AudioPlayerManager()

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var lastSavedAt: TimeInterval = 0
    private var timeControlObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    /// Only the AVPlayer end event marks an episode as completed. This guard
    /// prevents queued time callbacks and stop() from recreating a position
    /// after completion without guessing that "near the end" means finished.
    private var completedItemID: String?
    /// Invalidates callbacks captured by a player/item that has since been
    /// replaced or stopped.
    private var playbackGeneration: UInt64 = 0

    private(set) var currentItem: FeedItem?
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    var scrubTime: TimeInterval = 0   // drag target; committed on release (#32)
    private(set) var lastPlaybackError: String?

    private let defaults = UserDefaults.standard
    private static let savedItemIDKey = "lastPodcastItemID"
    private static let savedPositionKey = "lastPodcastPosition"

    private init() {
        setupAudioSession()
        setupRemoteCommandCenter()
        observeAudioNotifications()
    }

    // MARK: - Audio Session (background playback)

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        } catch {
            Log.feed.error("AudioSession category failed: \(error)")
        }
    }

    private func activateSession() {
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            Log.feed.error("AudioSession activate failed: \(error)")
        }
    }

    // MARK: - Remote Command Center (lock screen / Control Center)

    private func setupRemoteCommandCenter() {
        let cc = MPRemoteCommandCenter.shared()
        // `@Sendable`: the system may call these on a queue of its own, where a main-actor closure traps.

        cc.playCommand.addTarget { @Sendable [weak self] _ in
            // A play order is not a toggle: one received while the episode is already playing must not
            // pause it. The lock screen can carry both, and the two used to fight over the same state (S11).
            Task { @MainActor [weak self] in
                guard let self, !self.isPlaying else { return }
                self.togglePlayPause()
            }
            return .success
        }
        cc.pauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.isPlaying == true { self?.togglePlayPause() }
            }
            return .success
        }
        cc.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }
        cc.skipForwardCommand.preferredIntervals = [15]
        cc.skipForwardCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in self?.seekForward(15) }
            return .success
        }
        cc.skipBackwardCommand.preferredIntervals = [15]
        cc.skipBackwardCommand.addTarget { @Sendable [weak self] _ in
            Task { @MainActor [weak self] in self?.seekBackward(15) }
            return .success
        }
        cc.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = e.positionTime
            Task { @MainActor [weak self] in self?.seek(to: position) }
            return .success
        }
        cc.nextTrackCommand.isEnabled = false
        cc.previousTrackCommand.isEnabled = false
    }

    // MARK: - Audio Notifications (interruption / route change)

    private func observeAudioNotifications() {
        let session = AVAudioSession.sharedInstance()

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated { self?.handleInterruption(typeRaw: typeRaw, optionRaw: optionRaw) }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated { self?.handleRouteChange(reasonRaw: reasonRaw) }
        }
    }

    private func handleInterruption(typeRaw: UInt?, optionRaw: UInt?) {
        guard let typeRaw,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }

        switch type {
        case .began:
            player?.pause()
            isPlaying = false
            updateNowPlaying()
        case .ended:
            if let optionRaw,
               AVAudioSession.InterruptionOptions(rawValue: optionRaw).contains(.shouldResume) {
                activateSession()
                player?.play()
                isPlaying = true
                updateNowPlaying()
            }
        @unknown default: break
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) {
        guard let reasonRaw,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }

        if reason == .oldDeviceUnavailable {
            player?.pause()
            isPlaying = false
            updateNowPlaying()
        }
    }

    /// The picture the card was showing. A card's photo is prepared for the feed and has no address the
    /// player could load it from.
    private(set) var artwork: UIImage?

    // MARK: - Now Playing Info

    /// The system asks for the picture on its own queue, so the closure must not belong to the main actor.
    private nonisolated static func lockScreenArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    /// Tells the system what is playing. Called when something changes and never on a tick: the system moves
    /// the clock by itself, and takes each publication as a new item, starting the lock screen's controls over.
    private func updateNowPlaying() {
        guard let item = currentItem else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        let episodeTitle = item.title
        let showTitle = item.sourceTitle
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episodeTitle,
            MPMediaItemPropertyArtist: showTitle,
            MPMediaItemPropertyAlbumTitle: "Feedmine",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: Double(player?.rate ?? 0),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            "feedmineItemID": item.id,  // guards against stale artwork from rapid skips
        ]
        // Unknown until the audio answers. A made-up length leaves the lock screen's bar at its end.
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        // Add excerpt as description for richer lock screen info
        if !item.excerpt.isEmpty {
            info[MPMediaItemPropertyComments] = item.excerpt
        }

        // Publish the basic metadata *now*, synchronously. The artwork branch below used to be the only
        // writer whenever an image was cached, and it publishes only while the lock screen already shows this
        // item — exactly the state a new episode is not in (after `stop` the dictionary is nil; after a
        // switch it still carries the previous id). The guard then discarded the new episode's metadata on
        // every tick, so the lock screen showed nothing or the previous episode until something else wrote it
        // (S11).
        let center = MPNowPlayingInfoCenter.default()
        // Reuse the artwork already published for this same item instead of re-reading its image data from
        // disk on every change: the artwork of an episode does not change while it plays.
        if let published = center.nowPlayingInfo,
           published["feedmineItemID"] as? String == item.id,
           let artwork = published[MPMediaItemPropertyArtwork] {
            info[MPMediaItemPropertyArtwork] = artwork
        } else if let artwork {
            info[MPMediaItemPropertyArtwork] = Self.lockScreenArtwork(artwork)
        }
        center.nowPlayingInfo = info

        // Enrich with artwork while the lock screen has none for this item. The MPMediaItemArtwork is created
        // off MainActor so the requestHandler closure doesn't inherit @MainActor isolation, and it is
        // published only if the now-playing item is still the one it captured.
        if info[MPMediaItemPropertyArtwork] == nil,
           let urlString = item.bestImageURL ?? item.imageURL,
           let url = URL(string: urlString),
           let data = ImageCache.shared.cachedImageData(for: url) {
            let capturedID = item.id  // guard against rapid episode switches
            Task.detached { [info] in
                let artwork = MPMediaItemArtwork(boundsSize: CGSize(width: 600, height: 600)) { _ in
                    UIImage(data: data) ?? UIImage()
                }
                var updated = info
                updated[MPMediaItemPropertyArtwork] = artwork
                // Only publish if the now-playing item hasn't changed since
                // we captured the ID. Otherwise a fast skip leaves stale
                // artwork on the lock screen for the new episode.
                if let nowPlayingID = MPNowPlayingInfoCenter.default().nowPlayingInfo?["feedmineItemID"] as? String,
                   nowPlayingID == capturedID {
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
                }
            }
        }
    }

    // MARK: - Position Persistence

    func savePosition() {
        guard let id = currentItem?.id,
              currentTime > 0,
              completedItemID != id else { return }
        defaults.set(id, forKey: Self.savedItemIDKey)
        // Per-episode position (#30): keyed by item ID so switching between
        // podcasts preserves position for each independently.
        defaults.set(currentTime, forKey: "\(Self.savedPositionKey).\(id)")
    }

    private func clearSavedPosition(for itemID: String) {
        defaults.removeObject(forKey: "\(Self.savedPositionKey).\(itemID)")
        if defaults.string(forKey: Self.savedItemIDKey) == itemID {
            defaults.removeObject(forKey: Self.savedItemIDKey)
        }
    }

    private func restorePositionIfNeeded(for item: FeedItem) {
        guard completedItemID != item.id else { return }
        let savedTime = defaults.double(forKey: "\(Self.savedPositionKey).\(item.id)")
        guard savedTime > 5 else { return }

        let generation = playbackGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self,
                  self.playbackGeneration == generation,
                  self.currentItem?.id == item.id,
                  self.completedItemID != item.id else { return }
            self.seek(to: savedTime)
        }
    }

    private func prepareCompletedItemForReplay() {
        guard let id = currentItem?.id, completedItemID == id else { return }
        completedItemID = nil
        clearSavedPosition(for: id)
        lastSavedAt = 0
        currentTime = 0
        scrubTime = 0
        player?.seek(to: .zero)
    }

    // MARK: - Playback

    @discardableResult
    func play(item: FeedItem, artwork: UIImage? = nil) -> Bool {
        lastPlaybackError = nil

        guard let url = item.audioPlaybackURL else {
            lastPlaybackError = "Audio unavailable".shown
            return false
        }
        start(item, from: url, artwork: artwork)
        return true
    }

    /// Plays `item` from `url`, the address its audio resolved to.
    func start(_ item: FeedItem, from url: URL, artwork: UIImage? = nil) {
        if currentItem?.id == item.id {
            prepareCompletedItemForReplay()
            activateSession()
            player?.play()
            isPlaying = true
            updateNowPlaying()
            return
        }

        stop()
        playbackGeneration &+= 1
        let generation = playbackGeneration
        completedItemID = nil
        lastSavedAt = 0
        activateSession()
        currentItem = item
        self.artwork = artwork
        duration = item.duration ?? 0

        let playerItem = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: playerItem)
        player = p

        // Observe timeControlStatus as primary playing-state source (#28)
        timeControlObserver = p.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] player, _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation,
                      self.currentItem?.id == item.id else { return }
                switch player.timeControlStatus {
                case .playing:
                    self.isPlaying = true
                case .paused:
                    self.isPlaying = false
                case .waitingToPlayAtSpecifiedRate:
                    break
                @unknown default:
                    break
                }
                self.updateNowPlaying()
            }
        }
        p.play()
        updateNowPlaying()

        // Restore saved position for this item
        restorePositionIfNeeded(for: item)

        // Surface load failures instead of sitting silently "playing".
        statusObserver = playerItem.observe(\.status, options: [.new]) { [weak self] playerItem, _ in
            let failed = playerItem.status == .failed
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation,
                      self.currentItem?.id == item.id else { return }
                if failed {
                    self.isPlaying = false
                    self.lastPlaybackError = "Audio unavailable".shown
                    self.updateNowPlaying()
                }
            }
        }

        // Completion is event-driven. Never infer completion from elapsed time:
        // pausing in the final seconds must keep the real resume position.
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation,
                      self.currentItem?.id == item.id else { return }
                self.completedItemID = item.id
                self.isPlaying = false
                if self.duration > 0 {
                    self.currentTime = self.duration
                    self.scrubTime = self.duration
                }
                self.lastSavedAt = self.currentTime
                self.clearSavedPosition(for: item.id)
                self.updateNowPlaying()
            }
        }

        // Periodic time observer
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self,
                      self.playbackGeneration == generation,
                      self.currentItem?.id == item.id,
                      self.completedItemID != item.id else { return }
                // AVPlayerItem.time is indefinite (NaN) before the item is ready and
                // around seeks; storing it would reach Int(_:) in formatTime and trap.
                if time.seconds.isFinite {
                    self.currentTime = time.seconds
                }
                // The audio's own length wins over the one the feed declared.
                if let dur = self.player?.currentItem?.duration.seconds,
                   dur.isFinite, dur > 0, abs(dur - self.duration) >= 1 {
                    self.duration = dur
                    self.updateNowPlaying()
                }
                // Persist position every ~5 seconds using elapsed check (#31)
                if self.currentTime - self.lastSavedAt >= 5, self.currentTime > 0 {
                    self.savePosition()
                    self.lastSavedAt = self.currentTime
                }
            }
        }
    }

    func togglePlayPause() {
        guard player != nil else { return }
        activateSession()
        if isPlaying {
            player?.pause()
            isPlaying = false
        } else {
            prepareCompletedItemForReplay()
            player?.play()
            isPlaying = true
        }
        updateNowPlaying()
    }

    func seek(to time: TimeInterval) {
        if let id = currentItem?.id,
           completedItemID == id,
           (duration <= 0 || time < max(0, duration - 0.5)) {
            completedItemID = nil
            clearSavedPosition(for: id)
            lastSavedAt = 0
        }
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 600))
        currentTime = time
        scrubTime = time
        updateNowPlaying()
    }

    /// Commit scrubber drag position — seek only on release (#32)
    func commitScrub() {
        guard abs(scrubTime - currentTime) > 0.5 else { return }
        seek(to: scrubTime)
    }

    func seekForward(_ seconds: Double = 15) {
        let new = duration > 0 ? min(currentTime + seconds, duration) : currentTime + seconds
        seek(to: new)
    }

    func seekBackward(_ seconds: Double = 15) {
        let new = max(currentTime - seconds, 0)
        seek(to: new)
    }

    func stop() {
        // savePosition() is deliberately a no-op for an item that emitted the
        // completion event, so stopping/switching cannot resurrect progress.
        savePosition()
        playbackGeneration &+= 1
        player?.pause()
        if let observer = timeObserver { player?.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        statusObserver?.invalidate()
        timeControlObserver?.invalidate()
        player = nil
        timeObserver = nil
        endObserver = nil
        statusObserver = nil
        timeControlObserver = nil
        currentItem = nil
        artwork = nil
        completedItemID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        scrubTime = 0
        lastSavedAt = 0
        updateNowPlaying()
    }

    func clearPlaybackError() {
        lastPlaybackError = nil
    }

    // MARK: - Helpers

    var progress: Double {
        guard duration > 0 else { return 0 }
        return currentTime / duration
    }

    var currentTimeFormatted: String { formatTime(currentTime) }
    var durationFormatted: String { formatTime(duration) }

    private func formatTime(_ t: TimeInterval) -> String {
        // Int(_:) traps on NaN/inf, and both duration and position come from
        // player metadata (AVPlayerItem, feed-supplied episode duration).
        guard t.isFinite else { return "0:00" }
        let mins = Int(t) / 60
        let secs = Int(t) % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
