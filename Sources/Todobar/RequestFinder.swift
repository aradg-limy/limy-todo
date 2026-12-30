import Foundation
import Observation
import TodoCore

@Observable
final class RequestFinder {
    private(set) var found = FoundRequests()
    private(set) var isBusy = false
    private(set) var problem: String?
    private(set) var isOverdue = false

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored var onNew: (([NewAsk]) -> Void)?
    @ObservationIgnored var onTrouble: ((String) -> Void)?
    @ObservationIgnored var patience = 1800.0
    @ObservationIgnored private let store: TodoStore
    @ObservationIgnored private let detector: any RequestDetector
    @ObservationIgnored private var job: AskFinder?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var sleeper: Task<Void, Never>?
    @ObservationIgnored private var pokes = 0
    @ObservationIgnored private var nextCatchUp = Date.distantPast
    @ObservationIgnored private var blockedUntil = Date.distantPast
    @ObservationIgnored private var failingSince: SuspendingClock.Instant?
    @ObservationIgnored private var fresh: [NewAsk] = []

    init(store: TodoStore, detector: any RequestDetector) {
        self.store = store
        self.detector = detector
    }

    var isOn: Bool { found.watch.is_on }
    var isActive: Bool { isOn || found.watch.isLoadingTrial || found.waiting > 0 }
    var toReview: [FoundRequest] { found.items.filter { $0.state == .ask } }
    var failed: [FoundRequest] { found.items.filter { $0.state == .failed } }
    var skipped: [FoundRequest] {
        found.items.filter { $0.state == .skip || $0.state == .no || $0.state == .followup }
    }
    var needsAttention: Bool { isActive && isOverdue }

    var summary: String {
        if let problem, isActive { return problem }
        if found.watch.isLoadingTrial { return "Reading the last 3 days" }
        if found.waiting > 0, isBusy { return "Checking, \(found.waiting) messages left" }
        if !toReview.isEmpty { return "\(toReview.count) to review" }
        return isOn ? "On" : "Off"
    }

    func attach(_ client: SlackClient, me: String) {
        let previous = loop
        previous?.cancel()
        sleeper?.cancel()
        let job = AskFinder(client: client, store: store, me: me, detector: detector)
        self.job = job
        nextCatchUp = .distantPast
        blockedUntil = .distantPast
        loop = Task { [weak self] in
            await previous?.value
            while !Task.isCancelled {
                guard let self else { return }
                let seen = self.pokes
                guard await self.step(job) else { return }
                await self.rest(since: seen)
            }
        }
    }

    func stop() async {
        let running = loop
        running?.cancel()
        sleeper?.cancel()
        await running?.value
        job = nil
        isBusy = false
    }

    func reload() async {
        guard let loaded = try? await store.foundRequests(), loaded != found else { return }
        found = loaded
    }

    func show(_ requests: FoundRequests) { found = requests }

    func connected() {
        nextCatchUp = .now
        poke()
    }

    func received(_ post: SlackPost) async throws {
        guard let job, try await store.watch().is_on else { return }
        if try await job.receive(post) { poke() }
    }

    func startTrial() async { await change { try await $0.startTrial() } }
    func setOn(_ isOn: Bool) async {
        nextCatchUp = .now
        await change { try await $0.setWatching(isOn) }
    }
    func answer(_ request: FoundRequest, isRequest: Bool) async {
        await change { try await $0.answer(request, isRequest: isRequest) }
    }
    func checkFailedAgain() async { await change { try await $0.checkFailedAgain() } }
    func mute(_ todo: UUID) async { await change { try await $0.mute(todo) } }
    func unmute(_ mute: SlackMute) async { await change { try await $0.unmute(mute) } }

    private func change(_ work: (TodoStore) async throws -> Void) async {
        do {
            try await work(store)
        } catch {
            problem = "That change wasn't saved. Try again."
        }
        await reload()
        onChange?()
        blockedUntil = .distantPast
        poke()
    }

    private func poke() {
        pokes += 1
        sleeper?.cancel()
    }

    private func step(_ job: AskFinder) async -> Bool {
        guard Date.now >= blockedUntil else { return true }
        do {
            await reload()
            let watch = try await store.watch()
            if watch.isLoadingTrial, let from = watch.trial_from {
                isBusy = true
                let start = Date.now
                try await job.catchUp(from: from, isTrial: true)
                try await store.finishLoadingTrial(startedAt: start)
                await reload()
            }
            if watch.is_on, Date.now >= nextCatchUp {
                isBusy = true
                let start = Date.now
                nextCatchUp = .distantFuture
                let from = max(
                    (watch.caught_up_to ?? start.timeIntervalSince1970) - 900,
                    start.timeIntervalSince1970 - 7 * 86400)
                try await job.catchUp(from: from, isTrial: false)
                try await store.setCaughtUp(to: start.timeIntervalSince1970)
                nextCatchUp = min(nextCatchUp, .now.addingTimeInterval(3600))
            }
            while !Task.isCancelled, let added = try await job.checkNext() {
                isBusy = true
                fresh += added
                worked()
                await reload()
                if !added.isEmpty { onChange?() }
            }
            announce()
            worked()
        } catch is CancellationError {
            isBusy = false
            return false
        } catch SlackError.unauthorized {
            isBusy = false
            return false
        } catch SlackError.rateLimited(let seconds) {
            pause(seconds)
        } catch let error as DetectorError {
            switch error {
            case .notInstalled: failed("Claude Code isn't installed on this Mac", 300)
            case .loggedOut: failed("Claude Code needs you to log in again", 120)
            case .usageLimit: failed("Your Claude usage limit is reached", 600)
            case .dailyLimit: failed("Today's limit of Claude checks is reached", 1800)
            case .unreachable, .unreadable: failed("Claude can't be reached", 60)
            }
        } catch {
            guard !Task.isCancelled else { return false }
            failed("Slack messages can't be checked right now", 30)
        }
        isBusy = false
        await reload()
        return true
    }

    private func announce() {
        guard !fresh.isEmpty else { return }
        onNew?(fresh)
        fresh = []
    }

    private func worked() {
        problem = nil
        failingSince = nil
        isOverdue = false
    }

    private func pause(_ seconds: Double) {
        blockedUntil = .now.addingTimeInterval(seconds)
        nextCatchUp = min(nextCatchUp, blockedUntil)
    }

    private func failed(_ text: String, _ seconds: Double) {
        announce()
        problem = text
        pause(seconds)
        if failingSince == nil { failingSince = .now }
        guard let failingSince, !isOverdue, isActive,
            failingSince.duration(to: .now) > .seconds(patience)
        else { return }
        isOverdue = true
        onTrouble?(text)
    }

    private func rest(since seen: Int) async {
        let due = (try? await store.nextCheck()) ?? nil
        let next = max(min(isOn ? nextCatchUp : .distantFuture, due ?? .distantFuture), blockedUntil)
        let wait = min(max(next.timeIntervalSinceNow, 0.2), 3600)
        guard !Task.isCancelled, seen == pokes else { return }
        let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(min(wait / 10, 5))) }
        sleeper = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
    }
}
