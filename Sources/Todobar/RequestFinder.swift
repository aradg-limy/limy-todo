import Foundation
import Observation
import TodoCore

@Observable
final class RequestFinder {
    private(set) var found = FoundRequests()
    private(set) var isBusy = false
    private(set) var problem: String?
    private(set) var saveProblem: String?
    private(set) var isOverdue = false
    private(set) var isHeldBySlack = false
    private(set) var isLoaded = false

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
    @ObservationIgnored private var requestedAt = Date.distantPast
    @ObservationIgnored private var announcedAt = Date.distantPast
    @ObservationIgnored private var pass: Pass?
    @ObservationIgnored private var slackUntil = Date.distantPast
    @ObservationIgnored private var claudeUntil = Date.distantPast
    @ObservationIgnored private var catchUpProblem: String?
    @ObservationIgnored private var checkProblem: String?
    @ObservationIgnored private var unreadable = 0
    @ObservationIgnored private var failingSince: SuspendingClock.Instant?
    @ObservationIgnored private var fresh: [NewAsk] = []

    private struct Pass {
        let isTrial: Bool
        let startedAt = Date.now
        var hasSearched = false
        var retries = 0
    }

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

    var progress: String? {
        if let problem, isActive { return problem }
        let count = found.waiting
        if isHeldBySlack, isActive {
            return "Slack asked us to wait" + (count > 0 ? ", \(count) messages left" : "")
        }
        if found.watch.isLoadingTrial { return "Reading the last 3 days" }
        guard count > 0 else { return nil }
        return count == 1 ? "Checking 1 message" : "Checking \(count) messages"
    }

    var summary: String {
        progress ?? (toReview.isEmpty ? isOn ? "On" : "Off" : "\(toReview.count) to review")
    }

    func attach(_ client: SlackClient, me: String) {
        let previous = loop
        previous?.cancel()
        sleeper?.cancel()
        let job = AskFinder(client: client, store: store, me: me, detector: detector)
        self.job = job
        nextCatchUp = .distantPast
        pass = nil
        slackUntil = .distantPast
        claudeUntil = .distantPast
        loop = Task { [weak self] in
            await previous?.value
            while !Task.isCancelled {
                guard let self else { return }
                let seen = self.pokes
                await self.step(job)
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

    func reset() {
        found = FoundRequests()
        fresh = []
        pass = nil
        unreadable = 0
        saveProblem = nil
        isHeldBySlack = false
        (catchUpProblem, checkProblem) = (nil, nil)
        report()
    }

    func reload() async {
        guard let loaded = try? await store.foundRequests() else { return }
        if loaded != found { found = loaded }
        if !isLoaded { isLoaded = true }
    }

    func loadIfNeeded() async {
        if !isLoaded { await reload() }
    }

    func show(_ requests: FoundRequests) { found = requests }

    func connected() {
        requestCatchUp()
        poke()
    }

    private func requestCatchUp() {
        requestedAt = .now
        nextCatchUp = requestedAt
    }

    func received(_ post: SlackPost) async throws {
        guard let job, try await store.watch().is_on else { return }
        if try await job.receive(post) { poke() }
    }

    func startTrial() async {
        requestCatchUp()
        await change(retriesClaude: true) { try await $0.startTrial() }
    }
    func setOn(_ isOn: Bool) async {
        requestCatchUp()
        await change(retriesClaude: true) { try await $0.setWatching(isOn) }
    }
    func answer(_ request: FoundRequest, isRequest: Bool) async {
        await change { try await $0.answer(request, isRequest: isRequest) }
    }
    func checkFailedAgain() async {
        await change(retriesClaude: true) { try await $0.checkFailedAgain() }
    }
    func mute(_ todo: UUID) async { await change { try await $0.mute(todo) } }
    func unmute(_ mute: SlackMute) async { await change { try await $0.unmute(mute) } }

    private func change(
        retriesClaude: Bool = false, _ work: (TodoStore) async throws -> Void
    ) async {
        do {
            try await work(store)
            saveProblem = nil
        } catch {
            saveProblem = "That change wasn't saved. Try again."
        }
        await reload()
        onChange?()
        if retriesClaude { claudeUntil = .distantPast }
        poke()
    }

    private func poke() {
        pokes += 1
        sleeper?.cancel()
    }

    private func step(_ job: AskFinder) async {
        await reload()
        if Date.now >= slackUntil {
            isHeldBySlack = false
            await catchUp(job)
        }
        if Date.now >= max(slackUntil, claudeUntil), !Task.isCancelled { await check(job) }
        guard !Task.isCancelled else { return }
        isBusy = false
        await reload()
        report()
        announce()
    }

    private func catchUp(_ job: AskFinder) async {
        guard Date.now >= nextCatchUp else { return }
        do {
            let watch = try await store.watch()
            guard watch.isLoadingTrial || watch.is_on else {
                (pass, catchUpProblem) = (nil, nil)
                return
            }
            isBusy = true
            var current = pass.flatMap { $0.isTrial == watch.isLoadingTrial ? $0 : nil }
                ?? Pass(isTrial: watch.isLoadingTrial)
            let began = current.startedAt.timeIntervalSince1970
            let floor = (current.isTrial ? watch.trial_from : watch.watching_since) ?? began
            let start = current.isTrial ? floor
                : max((watch.caught_up_to ?? began) - 900, floor, began - 30 * 86400)
            pass = current
            if !current.hasSearched {
                try await job.search(from: start, isTrial: current.isTrial)
                current.hasSearched = true
                pass = current
            }
            let isComplete = try await job.readThreads(
                from: start, notBefore: floor, pass: began, isTrial: current.isTrial,
                skipsBroken: current.retries == 10)
            guard isComplete else {
                current.retries += 1
                pass = current
                nextCatchUp = .now.addingTimeInterval(60)
                return
            }
            if current.isTrial {
                try await store.finishLoadingTrial(startedAt: current.startedAt)
            } else {
                try await store.setCaughtUp(to: began)
            }
            pass = nil
            catchUpProblem = nil
            nextCatchUp = requestedAt > current.startedAt ? .now : .now.addingTimeInterval(3600)
        } catch SlackError.rateLimited(let seconds) {
            hold(seconds)
        } catch {
            guard !Task.isCancelled else { return }
            catchUpProblem = text(for: error)
            nextCatchUp = .now.addingTimeInterval(60)
        }
    }

    private func check(_ job: AskFinder) async {
        do {
            try await accept()
            while !Task.isCancelled {
                switch try await job.checkNext() {
                case .idle:
                    if found.waiting == 0 { checkProblem = nil }
                    return
                case .dropped: break
                case .answered:
                    isBusy = true
                    unreadable = 0
                    checkProblem = nil
                }
                try await accept()
                report()
                await reload()
            }
        } catch SlackError.rateLimited(let seconds) {
            hold(seconds)
        } catch let error as DetectorError {
            guard !Task.isCancelled else { return }
            let seconds: Double
            switch error {
            case .notInstalled: (checkProblem, seconds) = ("Claude Code isn't installed on this Mac", 300)
            case .loggedOut: (checkProblem, seconds) = ("Claude Code needs you to log in again", 120)
            case .usageLimit: (checkProblem, seconds) = ("Your Claude usage limit is reached", 600)
            case .dailyLimit: (checkProblem, seconds) = ("Today's limit of Claude checks is reached", 1800)
            case .unreachable: (checkProblem, seconds) = ("Claude can't be reached", 60)
            case .broken: (checkProblem, seconds) = ("Claude Code isn't working. Try updating it.", 300)
            case .unreadable:
                unreadable += 1
                seconds = unreadable < 3 ? 1 : 600
                if unreadable >= 3 { checkProblem = "Claude's answers can't be read" }
            }
            claudeUntil = .now.addingTimeInterval(seconds)
        } catch {
            guard !Task.isCancelled else { return }
            checkProblem = text(for: error)
            claudeUntil = .now.addingTimeInterval(30)
        }
    }

    private func accept() async throws {
        let added = try await store.acceptNew()
        if !added.isEmpty {
            fresh += added
            onChange?()
        }
        if Date.now.timeIntervalSince(announcedAt) > 60 { announce() }
    }

    private func text(for error: any Error) -> String {
        switch error {
        case SlackError.unauthorized: "Slack refused the user token"
        case SlackError.failed("missing_scope"): "The Slack token is missing a permission"
        case is SlackError, is URLError: "Slack can't be reached"
        default: "Slack messages can't be checked right now"
        }
    }

    private func hold(_ seconds: Double) {
        slackUntil = .now.addingTimeInterval(seconds)
        isHeldBySlack = true
    }

    private func report() {
        problem = checkProblem ?? catchUpProblem
        guard let problem else {
            failingSince = nil
            isOverdue = false
            return
        }
        guard isActive else {
            failingSince = nil
            isOverdue = false
            return
        }
        if failingSince == nil { failingSince = .now }
        guard let failingSince, !isOverdue,
            failingSince.duration(to: .now) > .seconds(patience)
        else { return }
        isOverdue = true
        onTrouble?(problem)
    }

    private func announce() {
        guard !fresh.isEmpty else { return }
        onNew?(fresh)
        fresh = []
        announcedAt = .now
    }

    private func rest(since seen: Int) async {
        let soon = Date.now.addingTimeInterval(15)
        var due: Date?
        do { due = try await store.nextCheck() } catch { due = soon }
        if !isLoaded { due = soon }
        if checkProblem != nil, claudeUntil > .now { due = min(due ?? claudeUntil, claudeUntil) }
        let catchUp = isOn || found.watch.isLoadingTrial ? max(nextCatchUp, slackUntil) : .distantFuture
        let next = min(catchUp, max(due ?? .distantFuture, slackUntil, claudeUntil))
        let wait = min(max(next.timeIntervalSinceNow, 0.2), 3600)
        guard !Task.isCancelled, seen == pokes else { return }
        let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(min(wait / 10, 5))) }
        sleeper = nap
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
    }
}
