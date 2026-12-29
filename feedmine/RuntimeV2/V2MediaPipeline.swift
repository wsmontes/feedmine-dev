import CoreGraphics
import FeedDomain
import FeedMedia
import FeedRuntime
import FeedStorage
import Foundation
import UIKit

/// The app-layer bridge across the three package boundaries involved in one published visual.
///
/// FeedRuntime only knows `FeedCompositionMediaPreparing`; FeedStorage owns canonical candidate URLs;
/// FeedMedia owns transport/decode/content-addressed bytes. This file is deliberately in the app
/// composition layer so none of those packages has to import a sibling in the wrong direction.
struct V2MediaPipeline: Sendable {
    let assets: LocalAssetStore
    let cache: DecodedImageCache
    let broker: ImageBroker
    let governor: ResourceGovernor
    let preparer: V2MediaPreparer
    private let drawn = DrawnImages()

    /// The widest a card draws, in pixels: a cover published at 3000 is never decoded at 3000.
    static let targetWidth = MediaCandidateSnapshot.drawnWidth
    /// What the images of published cards may occupy on the device.
    static let diskBudgetBytes = 256 * 1024 * 1024

    init(
        database: RuntimeDatabase,
        transport: any HTTPTransport,
        rootDirectory: URL,
        clock: any EditorialClock,
        readsPictures: @escaping @Sendable () -> Bool = { false },
        getsPicturesAhead: @escaping @Sendable () -> Bool = { true }
    ) {
        let assets = LocalAssetStore(rootDirectory: rootDirectory)
        let cache = DecodedImageCache(
            limits: MediaCacheLimits(
                decodedBytes: 32 * 1024 * 1024,
                unpublishedBytes: 64 * 1024 * 1024,
                unpublishedMaxAge: 60 * 60
            ),
            clock: clock,
            reclaim: { await assets.reclaim($0) }
        )
        let pressure = MediaCachePressureHandlers(
            discardDecodedMaterial: {
                await cache.discardDecodedCache().freedBytes
            },
            trimUnpublishedDownloads: {
                await cache.trimUnpublishedDownloads().freedBytes
            },
            runRetentionCollection: { now in
                let expired = await cache.evictExpired(asOf: now)
                let unpinned = await cache.collectUnpinnedEntries()
                return expired.freedBytes + unpinned.freedBytes
            }
        )
        let governor = ResourceGovernor(
            limits: ResourceLimits(
                // A page opens with five pictures, each from a site of its own: two at a time, the last one waited
                // for all the others.
                downloadConcurrency: 6,
                decodeConcurrency: 3,
                pressureDownloadConcurrency: 1,
                pressureDecodeConcurrency: 1,
                diskBudgetBytes: Self.diskBudgetBytes
            ),
            clock: clock,
            mediaCache: pressure
        )
        let limiter = V2MediaWorkLimiter(governor: governor)
        let preparation = MediaPreparation(
            transport: transport,
            budget: .current,
            decoder: ImageIODecoder(),
            store: assets,
            cache: cache,
            clock: clock,
            limiter: limiter
        )

        self.assets = assets
        self.cache = cache
        self.governor = governor
        self.broker = ImageBroker(preparation: preparation, cache: cache)
        let readings = PictureReadings(
            store: PictureFactsStore(database: database), assets: assets, enabled: readsPictures
        )
        #if INSTRUMENTATION
        readings.measure()
        #endif
        self.preparer = V2MediaPreparer(
            readings: readings,
            candidates: MediaCandidateRepository(database: database),
            publication: PublicationRepository(database: database),
            preparation: preparation,
            assets: assets,
            clock: clock,
            getsAhead: getsPicturesAhead
        )
    }

    /// What retention may ask of this pipeline: the files it decided to release.
    var retention: MediaRetentionCollector { MediaRetentionCollector(cache: cache, assets: assets) }

    /// Turns one frozen media identity into pixels before the snapshot is exposed to SwiftUI.
    ///
    /// The broker can only use memory/disk here. A missing/corrupt asset returns nil and the published
    /// placeholder remains the renderer's deterministic fallback.
    func prewarm(card: PublishedCardRecord) async -> RenderImage? {
        guard let media = card.payload.media.shown else { return nil }
        // The very instance on screen: another one with the same pixels would redraw the card.
        if let image = drawn[media.reference] { return RenderImage(cacheKey: media.reference, image: image) }
        guard let digest = try? LocalAssetStore.digest(hex: media.contentDigest),
              let recipe = try? MediaRecipeVersion(media.recipeVersion)
        else { return nil }

        let identity = MediaAssetIdentity(
            assetVersionID: AssetVersionID(contentDigest: digest, recipeVersion: recipe),
            pixelWidth: media.pixelWidth,
            pixelHeight: media.pixelHeight,
            mimeType: media.mimeType
        )
        let materialized = await broker.prewarmLocal(identity, targetWidth: Self.targetWidth)
        guard let decoded = materialized.decodedImage,
              let bitmap = Self.uiImage(decoded)
        else { return nil }
        // In the screen's own format already: the conversion would otherwise wait for the main thread to draw it.
        let image = drawn.keep(bitmap.preparingForDisplay() ?? bitmap, for: media.reference)

        await broker.markPublished(
            identity.assetVersionID,
            pinnedBy: MediaPinOwner(kind: .edition, ownerID: card.payload.editionID.description)
        )
        await cache.releaseDecoded(identity.assetVersionID)
        return RenderImage(cacheKey: media.reference, image: image)
    }

    private static func uiImage(_ decoded: DecodedImage) -> UIImage? {
        guard let provider = CGDataProvider(data: decoded.pixels as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let image = CGImage(
            width: decoded.pixelWidth,
            height: decoded.pixelHeight,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: decoded.bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// The photos the cards on screen hold, each for as long as a card holds it.
private final class DrawnImages: @unchecked Sendable {
    private let lock = NSLock()
    private let images = NSMapTable<NSString, UIImage>.strongToWeakObjects()

    subscript(reference: String) -> UIImage? {
        lock.withLock { images.object(forKey: reference as NSString) }
    }

    /// The first one kept stays: two cards may show the same photo.
    func keep(_ image: UIImage, for reference: String) -> UIImage {
        lock.withLock {
            if let kept = images.object(forKey: reference as NSString) { return kept }
            images.setObject(image, forKey: reference as NSString)
            return image
        }
    }
}

/// The pictures the opening read without asking what they show, or did not read in time.
private final class HalfReadPictures: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [AssetVersionID] = []
    private var openings = 0
    private var isOver = true

    /// Another opening waits for its pictures.
    func begin() {
        lock.withLock {
            openings += 1
            isOver = false
        }
    }
    var opening: Int { lock.withLock { openings } }
    /// Unless another began meanwhile.
    func end(_ opening: Int) { lock.withLock { if opening == openings { isOver = true } } }
    var isOpeningOver: Bool { lock.withLock { isOver } }

    func add(_ id: AssetVersionID) { lock.withLock { ids.append(id) } }
    func take() -> [AssetVersionID] {
        lock.withLock {
            defer { ids = [] }
            return ids
        }
    }
}

/// Only identities wait here, not a second copy of a download queue's worth of images.
/// Keep the work serial even when two screens prepare their pages at the same time.
private struct PictureReadings: Sendable {
    private static let queue = DispatchQueue(label: "feedmine.picture-reading", qos: .utility)
    let store: PictureFactsStore
    let assets: LocalAssetStore
    let enabled: @Sendable () -> Bool
    private let halfRead = HalfReadPictures()

    init(store: PictureFactsStore, assets: LocalAssetStore, enabled: @escaping @Sendable () -> Bool) {
        self.store = store
        self.assets = assets
        self.enabled = enabled
    }

    /// Asks of the pictures of the opening what was left for later: until then a rule on food or animals does not
    /// know them. After what the next cards need.
    func complete() {
        guard enabled() else { return }
        // Asked in the queue, so that an opening still being read is not missed.
        Self.queue.async {
            for id in halfRead.take() { offer(id, classify: true) }
        }
    }

    func beginOpening() { if enabled() { halfRead.begin() } }

    /// Waits for the pictures of the opening. After `deadline` those not read yet are left to `complete`, for the next
    /// cards are the ones that wait.
    func finishOpening(until deadline: ContinuousClock.Instant) async {
        guard enabled() else { return }
        let opening = halfRead.opening
        let clock = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            halfRead.end(opening)
        }
        // The reader looks at an empty screen meanwhile.
        await withCheckedContinuation { done in Self.queue.async(qos: .userInitiated) { done.resume() } }
        clock.cancel()
        halfRead.end(opening)
    }

    /// - Parameter story: whose picture it is. The next pages find what is measured here by it.
    func offer(_ id: AssetVersionID, of story: OriginRevisionID? = nil, classify: Bool) {
        guard enabled() else { return }
        Self.queue.async {
            autoreleasepool {
                guard enabled() else { return }
                if let story { try? store.link(story, to: id.contentDigest.hex) }
                if !classify, halfRead.isOpeningOver { return halfRead.add(id) }
                _ = self.readNow(id, classify: classify)
            }
        }
    }

    /// The picture of this story is only an icon.
    func dismiss(_ story: OriginRevisionID) {
        guard enabled() else { return }
        Self.queue.async { try? store.link(story, to: nil) }
    }

    /// Waits for what the serial queue is doing, then reads or returns what is already stored.
    func read(_ id: AssetVersionID, classify: Bool) async -> PictureFacts? {
        guard enabled() else { return nil }
        return await withCheckedContinuation { continuation in
            Self.queue.async {
                continuation.resume(returning: self.readNow(id, classify: classify))
            }
        }
    }

    private func readNow(_ id: AssetVersionID, classify: Bool) -> PictureFacts? {
        let digest = id.contentDigest.hex
        do {
            let cached = try store.facts(for: [digest])[digest]
            if let cached, !(classify && cached.classificationPending == true) {
                if cached.classificationPending == true { halfRead.add(id) }
                return cached
            }
            guard let bytes = try assets.storedBytes(for: id) else { return nil }
            let facts = try PictureReader().read(bytes, classify: classify)
            try store.save(facts, digest: digest)
            if facts.classificationPending == true { halfRead.add(id) }
            return facts
        } catch {
            // The image can still be drawn whole. A later preparation can try again.
            FeedMetrics.event("PictureReadingFailed")
            return nil
        }
    }

    #if INSTRUMENTATION
    /// Exercise the same reader on local feed photos without adding observations to the reader's database.
    func measure() {
        let arguments = ProcessInfo.processInfo.arguments
        let count = arguments.contains("-measure-100") ? 100 : arguments.contains("-measure-opening") ? 5 : 0
        let classify = count > 5 && !arguments.contains("-measure-quick")
        guard count > 0 else { return }
        Self.queue.async {
            let meter = ContinuousClock()
            var times: [Double] = []
            var high = FeedMetrics.physicalFootprintMegabytes() ?? 0
            var seen = Set<String>()
            let folder = arguments.contains("-measure-sample")
                ? URL.cachesDirectory.appending(path: "feedmine-measure-photos") : assets.rootDirectory
            guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else {
                FeedMetrics.stopwatch("pictures unavailable")
                return
            }
            for case let url as URL in files {
                let name = url.lastPathComponent
                guard name.contains("_r") || url.pathExtension == "jpg",
                      seen.insert(String(name.prefix(64))).inserted else { continue }
                autoreleasepool {
                    guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
                    let start = meter.now
                    guard (try? PictureReader().read(bytes, classify: classify)) != nil else { return }
                    let elapsed = (meter.now - start).components
                    let ms = Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                    high = max(high, FeedMetrics.physicalFootprintMegabytes() ?? 0)
                    times.append(ms)
                    FeedMetrics.stopwatch("picture ms \(ms)")
                }
                if times.count == count { break }
            }
            let sorted = times.sorted(), n = sorted.count
            let median = n == 0 ? -1 : (sorted[(n - 1) / 2] + sorted[n / 2]) / 2
            FeedMetrics.stopwatch("pictures count \(n) median \(median) maxMB \(high)")
        }
    }
    #endif
}

/// Adapts FeedRuntime's governor to FeedMedia without creating a forbidden package dependency.
private struct V2MediaWorkLimiter: MediaWorkLimiter {
    let governor: ResourceGovernor

    func withDownloadPermit<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try await governor.withDownloadPermit(body)
    }

    func withDecodePermit<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        try await governor.withDecodePermit(body)
    }
}

/// The pictures got ready for cards no page has asked for yet, each until one does.
private actor PicturesAhead {
    private struct Entry {
        let number: Int
        let task: Task<PublishedCardMediaPlan, Never>
        /// Once it is here.
        var plan: PublishedCardMediaPlan?
    }

    private var entries: [OriginRevisionID: Entry] = [:]
    private var order: [OriginRevisionID] = []
    private var last = 0
    /// The first cards of each filter, twice over.
    static let ofEachFilter = 40
    /// All that two batches of a feed of pages look at.
    static let ofThePages = 120

    private let limit: Int
    private let isStillStored: @Sendable (PublishedCardMediaPlan) -> Bool

    init(limit: Int, isStillStored: @escaping @Sendable (PublishedCardMediaPlan) -> Bool) {
        self.limit = limit
        self.isStillStored = isStillStored
    }

    /// The one on its way or already here, or another when that one is of no use any more: a site that failed once
    /// is asked again.
    @discardableResult
    func start(
        _ revision: OriginRevisionID, _ work: @escaping @Sendable () async -> PublishedCardMediaPlan
    ) -> Task<PublishedCardMediaPlan, Never> {
        if let known = known(revision) { return known }
        let task = begin(revision, priority: .utility, work)
        order.append(revision)
        while order.count > limit { entries.removeValue(forKey: order.removeFirst())?.task.cancel() }
        return task
    }

    /// For a card of the page itself: joins what is on its way, or gets it. Whoever wants the same picture meanwhile
    /// finds it here, and nobody after that.
    func get(
        _ revision: OriginRevisionID, _ work: @escaping @Sendable () async -> PublishedCardMediaPlan
    ) async -> PublishedCardMediaPlan {
        order.removeAll { $0 == revision }
        if let known = known(revision) {
            let plan = await known.value
            if isStillStored(plan) || Task.isCancelled {
                entries[revision] = nil
                return plan
            }
        }
        // One that another card began after the failure is joined, and not doubted again.
        if let known = known(revision) { return await known.value }
        let task = begin(revision, priority: nil, work)
        let plan = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        entries[revision] = nil
        return plan
    }

    /// Waits for one still on its way.
    func take(_ revision: OriginRevisionID) async -> PublishedCardMediaPlan? {
        guard let entry = entries.removeValue(forKey: revision) else { return nil }
        order.removeAll { $0 == revision }
        return await entry.task.value
    }

    func settle() async {
        for entry in Array(entries.values) { _ = await entry.task.value }
    }

    private func known(_ revision: OriginRevisionID) -> Task<PublishedCardMediaPlan, Never>? {
        guard let entry = entries[revision] else { return nil }
        if let plan = entry.plan, !isStillStored(plan) {
            entries[revision] = nil
            order.removeAll { $0 == revision }
            return nil
        }
        return entry.task
    }

    private func begin(
        _ revision: OriginRevisionID, priority: TaskPriority?,
        _ work: @escaping @Sendable () async -> PublishedCardMediaPlan
    ) -> Task<PublishedCardMediaPlan, Never> {
        last += 1
        let number = last
        let task = Task(priority: priority) {
            let plan = await work()
            finished(revision, number, with: plan)
            return plan
        }
        entries[revision] = Entry(number: number, task: task)
        return task
    }

    private func finished(_ revision: OriginRevisionID, _ number: Int, with plan: PublishedCardMediaPlan) {
        if entries[revision]?.number == number { entries[revision]?.plan = plan }
    }
}

/// Media plans for the exact cards Selection chose.
///
/// Only one renderable representation is fetched per card. All other media remains explicit
/// `.noMedia`, and a failed preferred candidate becomes a deterministic placeholder. This keeps
/// bootstrap bounded while guaranteeing that publication never asks the renderer to fetch.
struct V2MediaPreparer: FeedCompositionMediaPreparing {
    private let candidates: MediaCandidateRepository
    private let publication: PublicationRepository
    private let preparation: MediaPreparation
    private let assets: LocalAssetStore
    private let clock: any EditorialClock
    private let ahead: PicturesAhead
    /// Those the pages looked at to choose among them, and those of the cards being got ready.
    private let nearby: PicturesAhead
    /// Fewer than the downloads allowed at once, so that the cards of the page itself never wait behind these.
    private let errands = PictureErrands(together: 4)
    private let readings: PictureReadings
    private let getsAhead: @Sendable () -> Bool

    /// How long one page may wait for its pictures.
    private static let timeAllowed: TimeInterval = 6
    /// A guess may land on a photographer's original, too heavy to be worth a card's time.
    private static let largerPictureByteLimit = 3 * 1024 * 1024
    /// Narrower than this is an icon, not a photo.
    private static let smallestPhotoWidth = 100

    fileprivate init(
        readings: PictureReadings,
        candidates: MediaCandidateRepository,
        publication: PublicationRepository,
        preparation: MediaPreparation,
        assets: LocalAssetStore,
        clock: any EditorialClock,
        getsAhead: @escaping @Sendable () -> Bool
    ) {
        let isStillStored: @Sendable (PublishedCardMediaPlan) -> Bool = { Self.isStillStored($0, in: assets) }
        ahead = PicturesAhead(limit: PicturesAhead.ofEachFilter, isStillStored: isStillStored)
        nearby = PicturesAhead(limit: PicturesAhead.ofThePages, isStillStored: isStillStored)
        self.getsAhead = getsAhead
        self.readings = readings
        self.candidates = candidates
        self.publication = publication
        self.preparation = preparation
        self.assets = assets
        self.clock = clock
    }

    func prepareMedia(
        for sequence: EditorialSequence,
        at: Date
    ) async -> [PublishedCardMediaPlan] {
        // Counted from here and not from `at`, the start of the composition: fetching the feeds comes in
        // between, and a slow feed would leave its cards no time and the stand-in artwork for good.
        let deadline = clock.now.addingTimeInterval(Self.timeAllowed)
        let classify = !sequence.isOpening
        if sequence.isOpening {
            await errands.leaveAll()
            readings.beginOpening()
        } else {
            await errands.leave(sequence.cards.map(\.choice.originRevisionID))
        }
        FeedMetrics.stopwatch("photos begin")
        defer {
            FeedMetrics.stopwatch("photos end")
            if classify { readings.complete() }
        }
        return await withTaskGroup(of: (Int, PublishedCardMediaPlan).self) { group in
            for card in sequence.cards {
                group.addTask {
                    let revision = card.choice.originRevisionID
                    if let ready = await ahead.take(revision), Self.isStillStored(ready, in: assets) {
                        return (card.ordinal, ready)
                    }
                    return (card.ordinal, await nearby.get(revision) {
                        await plan(revision: revision, deadline: deadline, classify: classify)
                    })
                }
            }

            var ordered: [(Int, PublishedCardMediaPlan)] = []
            ordered.reserveCapacity(sequence.cards.count)
            for await value in group { ordered.append(value) }
            return ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// Reads what a page is about to be made of, preparing the missing pictures first. Only the batches outside the
    /// opening call this. What is not ready in time goes on, and is there for the batch after it.
    func readPictures(
        for ids: [OriginRevisionID], until deadline: ContinuousClock.Instant
    ) async -> [OriginRevisionID: PictureFacts] {
        guard readings.enabled() else { return [:] }
        // The answer still has to get there.
        return await errands.read(ids, until: deadline - .milliseconds(20)) { await read($0) }
    }

    func startReading(_ ids: [OriginRevisionID]) async {
        guard readings.enabled() else { return }
        await errands.start(ids) { await read($0) }
    }

    func finishReading(until deadline: ContinuousClock.Instant) async {
        await readings.finishOpening(until: deadline)
    }

    func getsPicturesAhead() async -> Bool { getsAhead() }

    private func read(_ revision: OriginRevisionID) async -> PictureFacts? {
        guard readings.enabled() else { return nil }
        let end = clock.now.addingTimeInterval(Self.timeAllowed)
        // The very picture the card is published with, if it is.
        let ready = await nearby.start(revision) {
            await plan(revision: revision, deadline: end, classify: true)
        }.value
        guard let asset = ready.entries.lazy.compactMap({ entry -> PublishedAssetRequest? in
            if case .prepared(let asset) = entry { asset } else { nil }
        }).first,
            let digest = try? LocalAssetStore.digest(hex: asset.contentDigest),
            let recipe = try? MediaRecipeVersion(asset.recipeVersion)
        else { return nil }
        return await readings.read(AssetVersionID(contentDigest: digest, recipeVersion: recipe), classify: true)
    }

    func prepareAhead(for sequence: EditorialSequence) async {
        let deadline = clock.now.addingTimeInterval(Self.timeAllowed)
        for card in sequence.cards {
            let revision = card.choice.originRevisionID
            await ahead.start(revision) { await plan(revision: revision, deadline: deadline, classify: true) }
        }
        await ahead.settle()
    }

    /// A picture nobody showed may be cleared before its card comes.
    private static func isStillStored(_ plan: PublishedCardMediaPlan, in assets: LocalAssetStore) -> Bool {
        plan.entries.allSatisfy { entry in
            switch entry {
            case .noMedia: return true
            case .placeholder: return false
            case .prepared(let asset):
                guard let digest = try? LocalAssetStore.digest(hex: asset.contentDigest),
                      let recipe = try? MediaRecipeVersion(asset.recipeVersion) else { return false }
                return (try? assets.storedBytes(
                    for: AssetVersionID(contentDigest: digest, recipeVersion: recipe)
                )) != nil
            }
        }
    }

    private func plan(
        revision: OriginRevisionID,
        deadline: Date,
        classify: Bool
    ) async -> PublishedCardMediaPlan {
        guard let declared = try? candidates.candidates(originRevisionID: revision),
              !declared.isEmpty
        else {
            return PublishedCardMediaPlan(originRevisionID: revision, entries: [])
        }

        let preferred = MediaCandidateSnapshot.preferredIndex(in: declared)
        var entries: [PublishedCardMediaPlan.Entry] = []
        entries.reserveCapacity(declared.count)

        for (index, candidate) in declared.enumerated() {
            guard PublishedMediaPlacement.isRenderable(candidate.role) else {
                entries.append(.noMedia(candidateKey: candidate.candidateKey, role: candidate.role))
                continue
            }
            guard index == preferred else {
                entries.append(.noMedia(candidateKey: candidate.candidateKey, role: candidate.role))
                continue
            }

            if let reused = reusable(candidate, classify: classify) {
                entries.append(.prepared(reused))
                continue
            }

            // The system refuses plain HTTP, and nearly every image declared that way is served both ways.
            let address = candidate.resourceURL.replacing(#/^http:/#.ignoresCase(), with: "https:")
            guard let url = URL(string: address), url.scheme != nil else {
                entries.append(placeholder(candidate))
                continue
            }

            do {
                let prepared = try await prepare(candidate, declaredAt: url, deadline: deadline)
                if let width = prepared.descriptor.pixelWidth, width < Self.smallestPhotoWidth {
                    // A logo or an icon: the card reads better as text than with it stretched across.
                    readings.dismiss(revision)
                    entries.append(.noMedia(candidateKey: candidate.candidateKey, role: candidate.role))
                    continue
                }
                guard let bytes = try assets.storedBytes(for: prepared.descriptor.assetVersionID) else {
                    entries.append(placeholder(candidate))
                    continue
                }
                readings.offer(prepared.descriptor.assetVersionID, of: revision, classify: classify)
                entries.append(.prepared(try PublishedAssetRequest(
                    candidateKey: candidate.candidateKey,
                    role: candidate.role,
                    bytes: bytes,
                    contentDigest: prepared.descriptor.contentDigest.hex,
                    recipeVersion: prepared.descriptor.recipeVersion.rawValue,
                    mimeType: prepared.descriptor.mimeType ?? candidate.mediaTypeHint ?? "application/octet-stream",
                    pixelWidth: prepared.descriptor.pixelWidth,
                    pixelHeight: prepared.descriptor.pixelHeight
                )))
            } catch {
                entries.append(placeholder(candidate))
            }
        }

        return PublishedCardMediaPlan(originRevisionID: revision, entries: entries)
    }

    /// The largest version the site serves, or the declared picture when there is no larger one.
    private func prepare(
        _ candidate: MediaCandidateSnapshot, declaredAt url: URL, deadline: Date
    ) async throws -> PreparedMedia {
        func request(_ url: URL, byteLimit: Int? = nil, deadline: Date) -> MediaCandidatePreparationRequest {
            MediaCandidatePreparationRequest(
                url: url, role: candidate.role, targetWidth: V2MediaPipeline.targetWidth,
                mediaTypeHint: candidate.mediaTypeHint, byteLimit: byteLimit, deadline: deadline
            )
        }
        for larger in LargerPicture.addresses(for: url) {
            // A guess leaves half the time to the address that is known to exist.
            if let prepared = try? await preparation.prepareCandidate(request(
                larger, byteLimit: Self.largerPictureByteLimit, deadline: deadline - Self.timeAllowed / 2
            )), (prepared.descriptor.pixelWidth ?? 0) > (candidate.pixelWidth ?? 0) {
                return prepared
            }
        }
        return try await preparation.prepareCandidate(request(url, deadline: deadline))
    }

    private func reusable(_ candidate: MediaCandidateSnapshot, classify: Bool) -> PublishedAssetRequest? {
        guard let rows = try? publication.mediaPreparations(originRevisionID: candidate.originRevisionID),
              let row = rows.first(where: {
                  $0.candidateKey == candidate.candidateKey
                      && $0.role == candidate.role
                      && $0.state == .prepared
              }),
              let digestText = row.contentDigest,
              let recipeValue = row.recipeVersion,
              let asset = try? publication.assetVersion(
                  contentDigest: digestText,
                  recipeVersion: recipeValue
              ),
              (asset.pixelWidth ?? Self.smallestPhotoWidth) >= Self.smallestPhotoWidth,
              let digest = try? LocalAssetStore.digest(hex: digestText),
              let recipe = try? MediaRecipeVersion(recipeValue),
              let bytes = try? assets.storedBytes(
                  for: AssetVersionID(contentDigest: digest, recipeVersion: recipe)
              )
        else {
            return nil
        }

        readings.offer(
            AssetVersionID(contentDigest: digest, recipeVersion: recipe), of: candidate.originRevisionID,
            classify: classify
        )
        return try? PublishedAssetRequest(
            candidateKey: candidate.candidateKey,
            role: candidate.role,
            bytes: bytes,
            contentDigest: digestText,
            recipeVersion: recipeValue,
            mimeType: asset.mimeType,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight
        )
    }

    private func placeholder(_ candidate: MediaCandidateSnapshot) -> PublishedCardMediaPlan.Entry {
        .placeholder(
            candidateKey: candidate.candidateKey,
            role: candidate.role,
            declaredAspectRatio: candidate.declaredAspectRatio
        )
    }
}
