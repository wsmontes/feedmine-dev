import Foundation
import FeedConnectorSyndication
import FeedDomain
import FeedRuntime

/// The production converter: one syndication answer becomes one acquisition pull.
///
/// `SyndicationConnector` already owns everything the wire needs — the conditional request, the byte
/// ceilings, the redirect ceiling, the translation, the proposed checkpoint — and it reports its own
/// outcome taxonomy. What it does not know is the acquisition layer's vocabulary: an opaque
/// `ConnectorCheckpoint` blob, the `AcquisitionSourceEvent` cases, and the stamps a batch must
/// carry. This type is that translation and nothing else:
///
/// * it decodes the durable checkpoint blob into the connector's own `SyndicationCheckpoint` and
///   encodes the proposed one back, so Admission is the only writer of the checkpoint and the runtime
///   never reads inside it (ADR-005 D11);
/// * it stamps the batch with the target generation, binding revision, lease epoch and checkpoint
///   revision the pull was made under, which is what Admission's compare-and-swap validates
///   (ADR-006 D1, D5);
/// * it maps the connector's non-batch outcomes onto the acquisition layer's: a `304` says the
///   checkpoint this pull resumed from is still current (nothing to admit, nothing to commit, and the
///   target stays eligible for a later demand instead of being reported as a stream that ended); a
///   transport failure is thrown so the coordinator reports it as one; and everything else —
///   throttling, policy refusal, a malformed document, an unhandled status, an exhausted deadline — is
///   a discontinuity that admits nothing and leaves the durable checkpoint as the resume point
///   (ADR-005 D8, D15).
///
/// It holds no canonical state and writes no database.
struct SyndicationAcquisitionSource: AcquisitionSource {
    /// Not every feed has a validator to say "nothing changed" with: YouTube's lists have none.
    var answersAtOnce: Bool { true }
    let ingredient: SyndicationAcquisitionIngredient
    /// The throttle the last pull learned, consulted and updated by the next one (ADR-005 D13).
    let hostGate: SyndicationHostGateStore
    /// Told what each answer brought: the page's fingerprint and how many items it holds.
    let onArrival: @Sendable (String, Int) -> Void
    /// Told whether the site answered, refused, or was not asked because it had asked for time.
    let onReply: @Sendable (SiteReply) async -> Void
    /// The fewest items one answer keeps, however few the page being made needs.
    let keepsAtLeast: Int

    init(
        ingredient: SyndicationAcquisitionIngredient,
        hostGate: SyndicationHostGateStore,
        keepsAtLeast: Int = 1,
        onReply: @escaping @Sendable (SiteReply) async -> Void = { _ in },
        onArrival: @escaping @Sendable (String, Int) -> Void = { _, _ in }
    ) {
        self.ingredient = ingredient
        self.hostGate = hostGate
        self.keepsAtLeast = keepsAtLeast
        self.onReply = onReply
        self.onArrival = onArrival
    }

    func pull(_ request: AcquisitionPull) async throws -> AcquisitionSourceEvent {
        let connector = ingredient.connector(gate: await hostGate.current())
        let outcome = try await connector.acquire(
            limit: AcquisitionLimit(
                maxItems: max(request.limit.maxItems, keepsAtLeast),
                maxBytes: request.limit.maxBytes,
                deadline: request.limit.deadline
            ),
            checkpoint: Self.checkpoint(from: request.checkpoint)
        )
        switch outcome {
        case .batch(let batch):
            await onReply(.answered)
            let stamped = try stamped(batch.batch, proposed: batch.proposedCheckpoint, request: request)
            onArrival(batch.batch.fingerprint, batch.batch.observations.count)
            return .batch(stamped)

        case .notModified:
            // The endpoint confirmed the baseline the conditional request was built on: no
            // representation changed and no batch may be admitted. The confirmed checkpoint is
            // byte-identical to the one Admission already holds, so there is nothing to commit either.
            //
            // It is not `.finished`: that event says the finite stream has no more work, and the
            // coordinator marks the target exhausted for the whole binding revision when it hears it —
            // which froze a renewable feed at its first `304` until the app was relaunched (V2-01).
            // This pull is over; the source is not.
            await onReply(.answered)
            return .upToDate

        case .transportFailure(let failureClass, let retryable, _):
            // A transport failure is retryable work, not a broken stream: the coordinator reports it as
            // one and the next demand decides (ADR-005 D8).
            throw SyndicationAcquisitionError.transport(
                failureClass: failureClass,
                retryable: retryable
            )

        case .throttled(let until, _, _):
            // The host asked us to come back later. Recording it is what keeps the next pull from
            // asking the same host again (ADR-005 D13); the batch that would have been produced is not
            // produced at all.
            await hostGate.record(ingredient.target.endpoint, until: until)
            await onReply(.refused(until: until))
            return .disconnected

        case .hostInBackoff(_, let until, _):
            await onReply(.notAsked(until: until))
            return .disconnected

        case .refused:
            return .disconnected

        case .parseFailure:
            return .disconnected

        case .unhandledStatus(let status, _):
            if (500...599).contains(status) { await onReply(.refused(until: nil)) }
            return .disconnected

        case .deadlineReached:
            return .disconnected
        }
    }

    /// The batch the acquisition layer admits, stamped with the pull it answers.
    private func stamped(
        _ batch: AcquisitionBatch,
        proposed: SyndicationCheckpoint,
        request: AcquisitionPull
    ) throws -> AcquisitionBatch {
        guard batch.targetID == request.targetID else {
            throw AcquisitionSourceError.targetMismatch(expected: request.targetID, received: batch.targetID)
        }
        guard batch.generation == request.generation else {
            throw AcquisitionSourceError.generationMismatch(
                expected: request.generation,
                received: batch.generation
            )
        }
        return AcquisitionBatch(
            // The ledger key is the content, its position and the lease epoch the batch was produced
            // under — and never the expected checkpoint revision, which the runtime advances as a
            // consequence of admitting the batch itself. Stamping the connector's own narrow id refused
            // every launch's re-delivery of an unchanged page as `batchConflict` (baseline §8.55).
            batchID: AcquisitionBatch.ledgerID(
                targetID: batch.targetID,
                generation: batch.generation,
                bindingRevision: request.bindingRevision,
                leaseEpoch: request.leaseEpoch,
                contentFingerprint: batch.fingerprint,
                observations: batch.observations,
                nextCheckpoint: try Self.connectorCheckpoint(proposed)
            ),
            fingerprint: batch.fingerprint,
            targetID: batch.targetID,
            generation: batch.generation,
            observations: batch.observations,
            evidence: batch.evidence,
            bindingRevision: request.bindingRevision,
            leaseEpoch: request.leaseEpoch,
            expectedCheckpointRevision: request.checkpointRevision,
            nextCheckpoint: try Self.connectorCheckpoint(proposed)
        )
    }

    /// The connector's checkpoint as the opaque payload Admission stores.
    ///
    /// A blob that cannot be encoded is refused rather than dropped: a batch admitted without its
    /// checkpoint would be re-fetched unconditionally forever, and the failure would be invisible.
    static func connectorCheckpoint(_ checkpoint: SyndicationCheckpoint) throws -> ConnectorCheckpoint {
        let blob = try checkpoint.encoded()
        return try ConnectorCheckpoint(
            blob: blob,
            serializationSchema: SyndicationCheckpoint.currentSchemaVersion,
            connectorVersion: SyndicationNamespace.connector.rawValue
        )
    }

    /// The connector's checkpoint from the durable one, or `nil` for an unconditional fetch.
    ///
    /// A blob this build cannot read — another schema version, another connector, or damaged bytes —
    /// is not guessed at: the fetch is unconditional, which is always safe because no validator is
    /// applied without a baseline (ADR-005 D12).
    static func checkpoint(from stored: ConnectorCheckpoint?) -> SyndicationCheckpoint? {
        guard let stored,
              stored.serializationSchema == SyndicationCheckpoint.currentSchemaVersion,
              stored.connectorVersion == SyndicationNamespace.connector.rawValue,
              let blob = stored.blob
        else { return nil }
        return try? SyndicationCheckpoint.decoded(from: blob)
    }
}

/// Everything one connector needs, minus the host gate the caller owns.
struct SyndicationAcquisitionIngredient: Sendable {
    let target: SyndicationTarget
    let transport: any HTTPTransport
    let enrollment: SyndicationSourceEnrollment?
    let limits: SyndicationHTTPLimits
    let backoff: SyndicationBackoffPolicy
    let clock: any EditorialClock

    func connector(gate: SyndicationHostGate) -> SyndicationConnector {
        SyndicationConnector(
            target: target,
            transport: transport,
            clock: clock,
            limits: limits,
            backoff: backoff,
            hostGate: gate,
            enrollment: enrollment
        )
    }
}

/// Per-host eligibility, kept beside the source that learned it (ADR-005 D13).
///
/// `SyndicationHostGate` is an immutable caller-owned value, so the state has to live somewhere: the
/// source reads it before a pull and records what a throttle told it. Without it, a `429` would be
/// followed by another request to the same host on the very next demand.
actor SyndicationHostGateStore {
    private var gate = SyndicationHostGate()

    init() {}

    func current() -> SyndicationHostGate { gate }

    func record(_ url: URL, until: Date) {
        gate = gate.recording(url: url, until: until)
    }
}

/// What one request says about the site it went to.
enum SiteReply: Equatable, Sendable {
    case answered
    /// The site could not or would not serve it, and may have said until when.
    case refused(until: Date?)
    /// The source is still inside the time its last refusal asked for.
    case notAsked(until: Date)
}

/// The sources a site refused, and the sites that refuse everybody.
///
/// A refused source comes back in minutes, later each time. A site that refuses several sources in a row is
/// down: two sources ask now and then whether it is back, and the others wait instead of wasting their turn.
/// Two, and soon, because a site can refuse nine requests in ten for days, as YouTube's channel lists did in
/// December 2026, and each answer is worth fifteen videos.
struct RefusedSources {
    private struct Refusal { var times: Int; var until: Date; let host: String; var isQueued = false }
    private struct Site { var refusedInARow: Int; var probes = 0; var nextProbe = Date.distantPast }

    private var refusals: [String: Refusal] = [:]
    private var sites: [String: Site] = [:]

    /// So many sources in a row are the site's trouble and not theirs.
    private static let refusalsOfASiteThatIsDown = 4
    static let probesAtATime = 2

    var concernsAnyone: Bool { !refusals.isEmpty || !sites.isEmpty }

    func isDown(_ host: String) -> Bool { sites[host].map { $0.refusedInARow >= Self.refusalsOfASiteThatIsDown } ?? false }
    var sitesDown: Set<String> { Set(sites.keys.filter(isDown)) }
    func mayProbe(_ host: String, at now: Date) -> Bool { sites[host].map { now >= $0.nextProbe } ?? true }

    func sitesToProbe(at now: Date) -> [String] { sites.keys.filter { isDown($0) && mayProbe($0, at: now) } }

    /// Records a reply. True when the site was down and has just come back.
    mutating func heard(_ reply: SiteReply, from source: String, host: String, at now: Date) -> Bool {
        switch reply {
        case .answered:
            refusals[source] = nil
            guard isDown(host) else { sites[host] = nil; return false }
            sites[host] = nil
            for (key, refusal) in refusals where refusal.host == host {
                refusals[key]?.until = now
                refusals[key]?.isQueued = false
            }
            return true
        case .refused(let asked):
            let times = (refusals[source]?.times ?? 0) + 1
            let wait = Self.wait(from: 120, times: times, atMost: 3600)
            refusals[source] = Refusal(times: times, until: max(now.addingTimeInterval(wait), asked ?? now), host: host)
            var site = sites[host] ?? Site(refusedInARow: 0)
            site.refusedInARow += 1
            // The ones already on their way when it went down are not probes.
            if site.refusedInARow >= Self.refusalsOfASiteThatIsDown, now >= site.nextProbe {
                site.probes += 1
                site.nextProbe = now.addingTimeInterval(Self.wait(from: 20, times: site.probes, atMost: 300))
            }
            sites[host] = site
            return false
        case .notAsked(let until):
            guard !isDown(host) else { return false }
            refusals[source] = Refusal(times: refusals[source]?.times ?? 1, until: until, host: host)
            return false
        }
    }

    /// The reader asked for news, or the network came back: worth asking a site that was down at once.
    mutating func probeNow() { for host in sites.keys { sites[host]?.nextProbe = .distantPast } }

    /// The refused sources whose wait is over, longest over first. Each is given once per refusal.
    mutating func takeDue(at now: Date, atMost count: Int) -> [String] {
        let due = refusals.filter { !isDown($0.value.host) && $0.value.until <= now && !$0.value.isQueued }
            .sorted { ($0.value.until, $0.key) < ($1.value.until, $1.key) }
            .prefix(count).map(\.key)
        for key in due { refusals[key]?.isQueued = true }
        return due
    }

    private static func wait(from first: TimeInterval, times: Int, atMost longest: TimeInterval) -> TimeInterval {
        min(first * pow(2, Double(min(times, 10) - 1)), longest)
    }
}

enum SyndicationAcquisitionError: Error, Equatable, Sendable {
    /// The transport could not complete the request. Never a message: a URL error's description can
    /// carry the URL, and a query string is personal data (ADR-005 D14).
    case transport(failureClass: SyndicationTransportFailureClass, retryable: Bool)
}
