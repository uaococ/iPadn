import ActivityKit
import BackgroundTasks
import Combine
import Foundation
import OSLog
import UIKit
#if canImport(TestFlightKit)
import TestFlightKit
#endif

private let activityLog = Logger(subsystem: "app.local.iPadn", category: "LiveActivity")

/// Keeps the download Live Activity in step with the download list
/// (Settings › Downloads › Live Activity).
@MainActor
final class DownloadActivity {
    static let shared = DownloadActivity()

    private weak var manager: DownloadManager?
    private var enabled = false
    private var preferContinuedTask = true
    private var activity: Any?
    private var activityStartedAt = Date.distantPast
    private var continuedDriverStorage: Any?
    private var finishingActivity: Any?
    private var finishingTask: Task<Void, Never>?
    private var subscription: AnyCancellable?
    private var lifecycleObserver: NSObjectProtocol?
    private var timer: Timer?
    private var lastSent: Any?
    private var lastSentAt = Date.distantPast
    private var lastBgLogAt = Date.distantPast
    private var refreshScheduled = false
    private var requestInFlight = false
    private var preparingEntries: [(token: UUID, name: String)] = []
    /// The downloads the activity was showing at the last refresh.
    private var shownKeys = Set<String>()
    private var shownAutoInstallID: UUID?
    private var silentWaitStartedAt: Date?
    private var silentWaitWatchdogTask: Task<Void, Never>?

    private func resetSilentWaitWatchdog() {
        silentWaitStartedAt = nil
        silentWaitWatchdogTask?.cancel()
        silentWaitWatchdogTask = nil
    }

    static var supportsContinuedProcessingTask: Bool {
        guard #available(iOS 26.0, *), !LocalResources.isPreview, !InstallLog.insideLiveContainer else { return false }
        return DownloadContinuedTaskDriver.permittedWildcardPrefix != nil
    }

    var hasContinuedProcessingTask: Bool {
        guard #available(iOS 26.0, *), enabled,
              let driver = continuedDriverStorage as? DownloadContinuedTaskDriver else { return false }
        return driver.isActiveOrPending
    }

    private var isFinishingContinuedTask: Bool {
        guard #available(iOS 26.0, *),
              let driver = continuedDriverStorage as? DownloadContinuedTaskDriver else { return false }
        return driver.isFinishing
    }

    var hasPreparingDownload: Bool {
        !preparingEntries.isEmpty
    }

    /// Registers a download that is still negotiating with Apple (`buyProduct` / `downloaddispatch`)
    /// so the Live Activity and foreground keep-alive start immediately before the user swipes Home.
    func beginPreparing(token: UUID, name: String) {
        guard #available(iOS 16.2, *), !LocalResources.isPreview, !InstallLog.insideLiveContainer else { return }
        guard !preparingEntries.contains(where: { $0.token == token }) else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        preparingEntries.append((token, clean.isEmpty ? AppText.text("下载") : clean))
        refresh()
    }

    func endPreparing(token: UUID) {
        guard #available(iOS 16.2, *), !LocalResources.isPreview, !InstallLog.insideLiveContainer else { return }
        let before = preparingEntries.count
        preparingEntries.removeAll { $0.token == token }
        if preparingEntries.count != before {
            scheduleRefresh()
        }
    }

    /// Event-driven progress nudge from `URLSession` `didWriteData` so background Live Activity
    /// updates never wait on a coalesced `RunLoop.main` timer.
    func noteProgressTick() {
        guard #available(iOS 16.2, *), enabled, !LocalResources.isPreview, !InstallLog.insideLiveContainer else { return }
        guard activity != nil || requestInFlight || hasContinuedProcessingTask else { return }
        let now = Date()
        let inBackground = UIApplication.shared.applicationState != .active
        if inBackground || now.timeIntervalSince(lastSentAt) >= 0.9 {
            refresh()
        }
    }

    struct ActivityTaskSnapshot: Equatable {
        enum Phase: Equatable { case running, processing, queued, pausing, paused, completed, failed }
        let key: String
        let name: String
        let phase: Phase
        let written: Int64
        let expected: Int64
        let speed: Double
        let waitsForSilentInstall: Bool
    }

    func attach(_ manager: DownloadManager, enabled: Bool, preferContinuedTask: Bool = true) {
        guard #available(iOS 16.2, *), !LocalResources.isPreview, !InstallLog.insideLiveContainer else { return }
        self.enabled = enabled
        let styleChanged = self.preferContinuedTask != preferContinuedTask
        self.preferContinuedTask = preferContinuedTask
        if styleChanged {
            if !preferContinuedTask {
                completeContinuedTask(success: true)
            } else if let current = activity as? Activity<DownloadActivityAttributes> {
                activity = nil
                lastSent = nil
                pendingUpdate = nil
                Task { await current.end(nil, dismissalPolicy: .immediate) }
            }
        }
        if self.manager !== manager {
            self.manager = manager
            // One left from an earlier run is picked up rather than duplicated.
            let existing = Activity<DownloadActivityAttributes>.activities
            activity = existing.first
            for old in existing.dropFirst() { Task { await old.end(nil, dismissalPolicy: .immediate) } }
            let publishers: [AnyPublisher<Void, Never>] = [
                manager.$jobs.map { _ in () }.eraseToAnyPublisher(),
                manager.$autoInstalling.map { _ in () }.eraseToAnyPublisher(),
                manager.$autoInstalled.map { _ in () }.eraseToAnyPublisher(),
                manager.$autoInstallFailed.map { _ in () }.eraseToAnyPublisher(),
                manager.$autoInstallCancelled.map { _ in () }.eraseToAnyPublisher(),
                manager.$silentInstallSignal.map { _ in () }.eraseToAnyPublisher(),
                manager.$waitingForWiFi.map { _ in () }.eraseToAnyPublisher(),
                manager.$isLoaded.map { _ in () }.eraseToAnyPublisher(),
            ]
            subscription = Publishers.MergeMany(publishers)
                .sink { [weak self] _ in self?.scheduleRefresh() }
            if lifecycleObserver == nil {
                lifecycleObserver = NotificationCenter.default.addObserver(
                    forName: UIApplication.willResignActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.refresh()
                    }
                }
            }
        }
        scheduleRefresh()
    }

    func sync() {
        guard #available(iOS 16.2, *), !LocalResources.isPreview, !InstallLog.insideLiveContainer else { return }
        refresh()
    }

    func scheduleRefresh() {
        guard #available(iOS 16.2, *), !LocalResources.isPreview, !InstallLog.insideLiveContainer else { return }
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // @Published fires on willSet; scheduling onto the next main turn reads
        // committed state immediately without 300ms debounce lag.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    private func adoptFinishingActivity() {
        guard #available(iOS 16.2, *), activity == nil, let pending = finishingActivity as? Activity<DownloadActivityAttributes> else {
            finishingTask?.cancel(); finishingTask = nil; finishingActivity = nil
            return
        }
        finishingTask?.cancel(); finishingTask = nil; finishingActivity = nil
        if pending.activityState == .active { activity = pending }
    }

    private func endFinishingImmediately() {
        guard #available(iOS 16.2, *) else { return }
        finishingTask?.cancel(); finishingTask = nil
        if let pending = finishingActivity as? Activity<DownloadActivityAttributes> {
            finishingActivity = nil
            Task { await pending.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private func collectSnapshots(manager: DownloadManager, uptime: TimeInterval) -> [ActivityTaskSnapshot] {
        var result: [ActivityTaskSnapshot] = []
        result.reserveCapacity(16)
        for job in manager.jobs {
            let phase: ActivityTaskSnapshot.Phase
            switch job.status {
            case .running: phase = .running
            case .processing: phase = .processing
            case .queued: phase = .queued
            case .pausing: phase = .pausing
            case .paused: phase = .paused
            case .completed: phase = .completed
            case .failed: phase = .failed
            }
            let key = "job:" + job.id.uuidString
            let waitsSilent = manager.waitsForSilentInstall(job.id)
            // Only collect active downloads, items currently tracked by the Live Activity,
            // or finished downloads waiting for silent install; skip historical rows.
            let isActive = phase == .running || phase == .processing || phase == .queued || phase == .pausing
            if !isActive && !shownKeys.contains(key) && !waitsSilent {
                continue
            }
            let bytes = manager.currentProgress(for: job.id)
            let written = bytes?.written ?? job.downloaded
            let liveExpected = bytes?.expected ?? 0
            let expected = liveExpected > 0 ? liveExpected : (job.expected > 0 ? job.expected : job.app.size)
            let speed = phase == .running ? (manager.metrics(for: job.id)?.rate(at: uptime) ?? 0) : 0
            result.append(ActivityTaskSnapshot(
                key: key,
                name: job.app.name,
                phase: phase,
                written: written,
                expected: expected,
                speed: speed,
                waitsForSilentInstall: waitsSilent
            ))
        }
        if result.allSatisfy({ ![.running, .processing, .queued, .pausing].contains($0.phase) }) {
            for prep in preparingEntries {
                result.append(ActivityTaskSnapshot(
                    key: "prep:" + prep.token.uuidString,
                    name: prep.name,
                    phase: .queued,
                    written: 0,
                    expected: 0,
                    speed: 0,
                    waitsForSilentInstall: false
                ))
            }
        }
        return result
    }

    private func refresh() {
        guard #available(iOS 16.2, *), let manager else { return }
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let allSnapshots = collectSnapshots(manager: manager, uptime: uptime)
        let active = allSnapshots.filter { [.running, .pausing, .queued, .processing].contains($0.phase) }
        if !enabled {
            stopTimer()
            resetSilentWaitWatchdog()
            endFinishingImmediately()
            completeContinuedTask(success: true)
            lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
            if let current = activity as? Activity<DownloadActivityAttributes> {
                activity = nil
                Task { await current.end(nil, dismissalPolicy: .immediate) }
            }
            manager.syncLiveActivityKeepAlive()
            return
        }
        if !active.isEmpty || manager.autoInstalling != nil { adoptFinishingActivity() }
        if let existing = activity as? Activity<DownloadActivityAttributes>, existing.activityState != .active {
            activity = nil
            lastSent = nil
            shownAutoInstallID = nil
            pendingUpdate = nil
            resetSilentWaitWatchdog()
            manager.syncLiveActivityKeepAlive()
        }
        let current = activity as? Activity<DownloadActivityAttributes>

        // Installing automatically after the download: the same activity follows it.
        if active.isEmpty, let install = manager.autoInstalling {
            resetSilentWaitWatchdog()
            shownAutoInstallID = install.id
            let state = Self.autoInstallState(for: install, now: now)
            if hasContinuedProcessingTask {
                updateContinuedTask(with: state)
                manager.syncLiveActivityKeepAlive()
            } else if let current {
                send(state, to: current)
            } else if UIApplication.shared.applicationState == .active {
                if !startContinuedTask(with: state, manager: manager) {
                    requestActivityAsync(state: state, now: now, manager: manager)
                }
            }
            startTimer()
            return
        }
        let shownSnapshots = allSnapshots.filter { shownKeys.contains($0.key) }
        let matchesAutoInstallEvent: Bool = {
            if let eventJobID = manager.autoInstallEventJobID {
                if shownAutoInstallID == eventJobID { return true }
                let jobKey = "job:" + eventJobID.uuidString
                if shownKeys.contains(jobKey) || shownSnapshots.contains(where: { $0.key == jobKey }) {
                    return true
                }
            }
            return false
        }()
        if active.isEmpty, manager.autoInstallCancelled != nil, matchesAutoInstallEvent {
            if hasContinuedProcessingTask {
                stopTimer()
                resetSilentWaitWatchdog()
                completeContinuedTask(success: true)
                lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                manager.syncLiveActivityKeepAlive()
                return
            }
            if let current,
               (lastSent as? DownloadActivityAttributes.ContentState)?.phase == 4 || current.content.state.phase == 4 {
                stopTimer()
                resetSilentWaitWatchdog()
                activity = nil; lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                manager.syncLiveActivityKeepAlive()
                Task { await current.end(nil, dismissalPolicy: .immediate) }
                return
            }
        }
        // The install did not finish: say so and end with it, rather than stay on "Installing".
        if active.isEmpty, let failed = manager.autoInstallFailed, matchesAutoInstallEvent {
            if hasContinuedProcessingTask {
                stopTimer()
                resetSilentWaitWatchdog()
                let failState = DownloadActivityAttributes.ContentState(
                    phase: 6, name: failed, count: 0, written: 0, expected: 0,
                    updated: now, estimatedEnd: nil, speed: 0
                )
                lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                finishContinuedTask(with: failState, success: false, manager: manager)
                return
            }
            if let current,
               (lastSent as? DownloadActivityAttributes.ContentState)?.phase == 4 || current.content.state.phase == 4 {
                stopTimer()
                resetSilentWaitWatchdog()
                activity = nil; lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                manager.syncLiveActivityKeepAlive()
                finish(current, with: DownloadActivityAttributes.ContentState(phase: 6, name: failed, count: 0, written: 0, expected: 0,
                                                                              updated: now, estimatedEnd: nil, speed: 0))
                return
            }
        }
        if active.isEmpty, let installed = manager.autoInstalled, matchesAutoInstallEvent {
            if hasContinuedProcessingTask {
                stopTimer()
                resetSilentWaitWatchdog()
                let done = DownloadActivityAttributes.ContentState(
                    phase: 5, name: installed, count: 0, written: 1000, expected: 1000,
                    updated: now, estimatedEnd: nil, speed: 0
                )
                lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                finishContinuedTask(with: done, success: true, manager: manager)
                return
            }
            if let current,
               ((lastSent as? DownloadActivityAttributes.ContentState)?.phase == 4 || current.content.state.phase == 4
                || shownSnapshots.contains(where: \.waitsForSilentInstall)) {
                stopTimer()
                resetSilentWaitWatchdog()
                activity = nil; lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                manager.syncLiveActivityKeepAlive()
                let done = DownloadActivityAttributes.ContentState(phase: 5, name: installed, count: 0, written: 1000, expected: 1000,
                                                                   updated: now, estimatedEnd: nil, speed: 0)
                finish(current, with: done)
                return
            }
        }
        if active.isEmpty, !manager.isLoaded {
            if let current, current.content.state.phase == 4 {
                // Clean up an orphaned phase-4 crash/termination leftover immediately on relaunch.
                stopTimer()
                resetSilentWaitWatchdog()
                activity = nil; lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                manager.syncLiveActivityKeepAlive()
                Task { await current.end(nil, dismissalPolicy: .immediate) }
            }
            return
        }
        // Downloaded and about to install silently: keep the activity for the install
        // up to a bounded watchdog window so it can never remain stuck indefinitely.
        if active.isEmpty, (activity != nil || hasContinuedProcessingTask), shownSnapshots.contains(where: \.waitsForSilentInstall) {
            stopTimer()
            if hasContinuedProcessingTask,
               let lead = shownSnapshots.first(where: \.waitsForSilentInstall) {
                let prepInstall = DownloadActivityAttributes.ContentState(
                    phase: 4, name: lead.name, count: 1, written: 0, expected: 0,
                    updated: now, estimatedEnd: nil, speed: 0
                )
                updateContinuedTask(with: prepInstall)
            }
            let started = silentWaitStartedAt ?? now
            silentWaitStartedAt = started
            let remaining = 60 - now.timeIntervalSince(started)
            if remaining > 0 {
                if silentWaitWatchdogTask == nil {
                    silentWaitWatchdogTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(max(1, remaining) * 1_000_000_000))
                        guard !Task.isCancelled, let self else { return }
                        self.silentWaitWatchdogTask = nil
                        self.refresh()
                    }
                }
                return
            }
            resetSilentWaitWatchdog()
        } else {
            resetSilentWaitWatchdog()
        }
        if active.isEmpty {
            stopTimer()
            if isFinishingContinuedTask { return }
            if hasContinuedProcessingTask {
                let paused = shownSnapshots.filter { $0.phase == .paused }
                let finished = !shownSnapshots.isEmpty && shownSnapshots.allSatisfy { $0.phase == .completed }
                lastSent = nil; shownKeys = []; shownAutoInstallID = nil; pendingUpdate = nil
                if finished, let lead = shownSnapshots.first {
                    let done = DownloadActivityAttributes.ContentState(
                        phase: 2, name: lead.name, count: 0, written: max(lead.written, lead.expected),
                        expected: max(lead.written, lead.expected), updated: now, estimatedEnd: nil, speed: 0
                    )
                    finishContinuedTask(with: done, success: true, manager: manager)
                } else if let failedItem = shownSnapshots.first(where: { $0.phase == .failed }) {
                    let failState = DownloadActivityAttributes.ContentState(
                        phase: 8, name: failedItem.name, count: shownSnapshots.filter { $0.phase == .failed }.count,
                        written: 0, expected: 0, updated: now, estimatedEnd: nil, speed: 0
                    )
                    finishContinuedTask(with: failState, success: false, manager: manager)
                } else {
                    completeContinuedTask(success: !paused.isEmpty)
                    manager.syncLiveActivityKeepAlive()
                }
                return
            }
            guard let current else { shownKeys = []; shownAutoInstallID = nil; return }
            let paused = shownSnapshots.filter { $0.phase == .paused }
            if !paused.isEmpty {
                // Keep the activity alive in paused phase so resuming (even in background) updates smoothly.
                let pausedState = Self.computePausedSnapshotState(paused: paused, now: now)
                send(pausedState, to: current)
                manager.syncLiveActivityKeepAlive()
                return
            }
            activity = nil
            lastSent = nil
            shownKeys = []
            shownAutoInstallID = nil
            pendingUpdate = nil
            manager.syncLiveActivityKeepAlive()
            let finished = !shownSnapshots.isEmpty && shownSnapshots.allSatisfy { $0.phase == .completed }
            if finished {
                var done = current.content.state
                done.phase = 2; done.count = 0; done.written = max(done.written, done.expected)
                done.updated = now; done.estimatedEnd = nil; done.speed = 0
                finish(current, with: done)
            } else if let failedItem = shownSnapshots.first(where: { $0.phase == .failed }) {
                let failState = DownloadActivityAttributes.ContentState(
                    phase: 8, name: failedItem.name, count: shownSnapshots.filter { $0.phase == .failed }.count,
                    written: 0, expected: 0, updated: now, estimatedEnd: nil, speed: 0)
                finish(current, with: failState)
            } else {
                Task { await current.end(nil, dismissalPolicy: .immediate) }
            }
            return
        }
        shownAutoInstallID = nil
        let state = Self.computeSnapshotState(active: active, now: now)
        shownKeys = Set(active.map(\.key))
        if hasContinuedProcessingTask {
            updateContinuedTask(with: state)
            manager.syncLiveActivityKeepAlive()
        } else if let current {
            send(state, to: current)
            manager.syncLiveActivityKeepAlive()
        } else if !active.isEmpty,
                  UIApplication.shared.applicationState != .background {
            if startContinuedTask(with: state, manager: manager) {
                manager.syncLiveActivityKeepAlive()
            } else {
                // Fallback path (iOS 16–25 or custom re-signed bundle ID): start keep-alive
                // immediately while still in foreground so AVAudioSession never gets rejected.
                manager.syncLiveActivityKeepAlive()
                requestActivityAsync(state: state, now: now, manager: manager)
            }
        }
        if state.phase == 7 { stopTimer() } else { startTimer() }
    }

    @available(iOS 16.2, *)
    private func requestActivityAsync(
        state: DownloadActivityAttributes.ContentState,
        now: Date,
        manager: DownloadManager
    ) {
        guard !requestInFlight, activity == nil else { return }
        requestInFlight = true
        let stale = Self.staleDate(state)
        let owner = self
        Task.detached(priority: .userInitiated) {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else {
                await MainActor.run { owner.requestInFlight = false }
                return
            }
            let created: Activity<DownloadActivityAttributes>?
            do {
                created = try Activity.request(
                    attributes: DownloadActivityAttributes(),
                    content: ActivityContent(state: state, staleDate: stale)
                )
            } catch {
                activityLog.error("LA request failed: \(error.localizedDescription, privacy: .public)")
                created = nil
            }
            await MainActor.run {
                owner.requestInFlight = false
                guard let created else { return }
                guard owner.enabled, owner.activity == nil, !owner.hasContinuedProcessingTask else {
                    Task { await created.end(nil, dismissalPolicy: .immediate) }
                    return
                }
                owner.activity = created
                owner.activityStartedAt = now
                owner.lastSent = state
                owner.lastSentAt = now
                manager.syncLiveActivityKeepAlive()
                owner.startTimer()
                owner.scheduleRefresh()
            }
        }
    }

    @available(iOS 16.1, *)
    nonisolated static func computeSnapshotState(
        active: [ActivityTaskSnapshot],
        now: Date = Date()
    ) -> DownloadActivityAttributes.ContentState {
        let running = active.filter { $0.phase == .running }
        let processing = active.filter { $0.phase == .processing }
        let queued = active.filter { $0.phase == .queued }
        let pausing = active.filter { $0.phase == .pausing }
        let phase: Int
        let cohort: [ActivityTaskSnapshot]
        if !running.isEmpty {
            phase = 0; cohort = running
        } else if !processing.isEmpty {
            phase = 1; cohort = processing
        } else if !queued.isEmpty {
            phase = 3; cohort = queued
        } else {
            phase = 7; cohort = pausing
        }
        var written: Int64 = 0, expected: Int64 = 0, speed = 0.0
        for item in cohort {
            written += item.written
            expected += item.expected
            if phase == 0 { speed += item.speed }
        }
        guard let lead = cohort.first else {
            return .init(phase: phase, name: "", count: active.count,
                         written: written, expected: expected, updated: now, estimatedEnd: nil, speed: 0)
        }
        let left = Double(max(0, expected - written))
        let end = phase == 0 && speed > 1024 && left > 0 ? now.addingTimeInterval(left / speed) : nil
        let speedBytes = phase == 0 && speed > 0 ? Int64(min(speed.rounded(), Double(Int64.max / 2))) : 0
        return .init(phase: phase, name: lead.name, count: active.count,
                     written: written, expected: expected, updated: now, estimatedEnd: end, speed: speedBytes)
    }

    @available(iOS 16.1, *)
    nonisolated static func computePausedSnapshotState(
        paused: [ActivityTaskSnapshot],
        now: Date = Date()
    ) -> DownloadActivityAttributes.ContentState {
        var written: Int64 = 0, expected: Int64 = 0
        for item in paused {
            written += item.written
            expected += item.expected
        }
        return .init(phase: 7, name: paused.first?.name ?? "", count: paused.count,
                     written: written, expected: expected, updated: now, estimatedEnd: nil, speed: 0)
    }

    @available(iOS 16.1, *)
    nonisolated static func computeState(
        active: [DownloadJob],
        progress: (DownloadJob) -> (written: Int64, expected: Int64),
        rate: (UUID) -> Double,
        now: Date = Date()
    ) -> DownloadActivityAttributes.ContentState {
        let snapshots = active.map { job -> ActivityTaskSnapshot in
            let p = progress(job)
            let phase: ActivityTaskSnapshot.Phase = switch job.status {
            case .running: .running
            case .processing: .processing
            case .queued: .queued
            case .pausing: .pausing
            case .paused: .paused
            case .completed: .completed
            case .failed: .failed
            }
            return ActivityTaskSnapshot(
                key: "job:" + job.id.uuidString,
                name: job.app.name,
                phase: phase,
                written: p.written,
                expected: p.expected,
                speed: phase == .running ? rate(job.id) : 0,
                waitsForSilentInstall: false
            )
        }
        return computeSnapshotState(active: snapshots, now: now)
    }

    @available(iOS 16.1, *)
    nonisolated static func computePausedState(
        paused: [DownloadJob],
        progress: (UUID) -> (written: Int64, expected: Int64),
        now: Date = Date()
    ) -> DownloadActivityAttributes.ContentState {
        let snapshots = paused.map { job -> ActivityTaskSnapshot in
            let p = progress(job.id)
            return ActivityTaskSnapshot(
                key: "job:" + job.id.uuidString,
                name: job.app.name,
                phase: .paused,
                written: p.written,
                expected: p.expected,
                speed: 0,
                waitsForSilentInstall: false
            )
        }
        return computePausedSnapshotState(paused: snapshots, now: now)
    }

    @available(iOS 16.1, *)
    nonisolated static func autoInstallState(
        for install: DownloadManager.AutoInstallProgress,
        now: Date = Date()
    ) -> DownloadActivityAttributes.ContentState {
        let speedStage: Int64 = install.stage == .installing || !install.canCancel ? 2 : install.stage == .uploading ? 1 : 0
        guard install.hasProgress || speedStage == 2 else {
            return .init(phase: 4, name: install.name, count: 1, written: 0, expected: 0,
                         updated: now, estimatedEnd: nil, speed: speedStage)
        }
        let scaled = Int64((install.fraction * 1000).rounded())
        let written = speedStage == 2 ? min(1000, max(700, scaled)) : min(1000, max(10, scaled))
        return .init(phase: 4, name: install.name, count: 1, written: written, expected: 1000,
                     updated: now, estimatedEnd: nil, speed: speedStage)
    }

    @available(iOS 16.1, *)
    nonisolated static func shouldSend(
        _ state: DownloadActivityAttributes.ContentState,
        after last: DownloadActivityAttributes.ContentState?,
        elapsed: TimeInterval,
        inBackground: Bool = false
    ) -> Bool {
        guard let last else { return true }
        let changed = last.phase != state.phase
            || last.name != state.name
            || last.count != state.count
            || (state.phase == 4 && (last.speed != state.speed || (last.expected > 0) != (state.expected > 0)))
        if changed { return true }
        let lastPercent = last.expected > 0
            ? Int((min(1, max(0, Double(last.written) / Double(last.expected))) * 100).rounded())
            : -1
        let nextPercent = state.expected > 0
            ? Int((min(1, max(0, Double(state.written) / Double(state.expected))) * 100).rounded())
            : -1
        let percentDelta = abs(nextPercent - lastPercent)
        if inBackground {
            if percentDelta >= 3 && elapsed >= 0.7 { return true }
            if nextPercent != lastPercent && elapsed >= 0.9 { return true }
            if state.phase == 4 && elapsed >= 60 { return true }
            if (last.written != state.written || last.expected != state.expected) && elapsed >= 2.9 {
                return true
            }
            return false
        }
        if percentDelta >= 3 && elapsed >= 0.7 { return true }
        guard elapsed >= 0.9 else { return false }
        let moved = last.written != state.written || last.expected != state.expected
        if moved { return true }
        if state.phase == 4 && elapsed >= 60 { return true }
        if abs(state.speed - last.speed) >= max(32_768, last.speed / 4) {
            return true
        }
        return false
    }

    @available(iOS 16.2, *)
    private struct PendingUpdate {
        let activity: Activity<DownloadActivityAttributes>
        let state: DownloadActivityAttributes.ContentState
        let alert: AlertConfiguration?
    }

    private var updatePumpTask: Task<Void, Never>?
    private var pendingUpdate: Any?

    /// Changes of phase, app, count or ETA availability go out at once; progress coalesces cleanly.
    @available(iOS 16.2, *)
    private func send(_ state: DownloadActivityAttributes.ContentState, to activity: Activity<DownloadActivityAttributes>) {
        let last = lastSent as? DownloadActivityAttributes.ContentState
        let now = Date()
        let inBackground = UIApplication.shared.applicationState != .active
        guard Self.shouldSend(state, after: last, elapsed: now.timeIntervalSince(lastSentAt), inBackground: inBackground) else { return }
        var stabilized = state
        // Keep estimatedEnd steady unless ETA drifts >= 6s so SpringBoard does not
        // restart timerInterval animations on every progress push.
        if stabilized.phase == 0,
           let prevEnd = last?.estimatedEnd,
           let nextEnd = stabilized.estimatedEnd,
           last?.phase == 0,
           last?.name == stabilized.name,
           prevEnd > now,
           abs(nextEnd.timeIntervalSince(prevEnd)) < 6 {
            stabilized.estimatedEnd = prevEnd
        }
        let phaseChanged = last == nil || last!.phase != stabilized.phase || last!.name != stabilized.name || last!.count != stabilized.count
        lastSent = stabilized; lastSentAt = now
        if phaseChanged {
            activityLog.notice("LA update phase \(stabilized.phase) \(stabilized.name, privacy: .public) bg=\(inBackground)")
        } else if inBackground, now.timeIntervalSince(lastBgLogAt) >= 5 {
            lastBgLogAt = now
            let pct = stabilized.expected > 0 ? Int((min(1, max(0, Double(stabilized.written) / Double(stabilized.expected))) * 100).rounded()) : 0
            activityLog.notice("LA bg progress phase=\(stabilized.phase) pct=\(pct)% \(stabilized.written)/\(stabilized.expected) state=\(String(describing: activity.activityState), privacy: .public)")
        }
        // Starting to install: the Dynamic Island opens briefly to say so.
        let alert = phaseChanged && stabilized.phase == 4 && last?.phase != 4 ? Self.alert(stabilized) : nil
        let priorAlert = (pendingUpdate as? PendingUpdate)?.alert
        pendingUpdate = PendingUpdate(activity: activity, state: stabilized, alert: alert ?? priorAlert)
        startUpdatePumpIfNeeded()
    }

    @available(iOS 16.2, *)
    private func startUpdatePumpIfNeeded() {
        guard updatePumpTask == nil else { return }
        updatePumpTask = Task { @MainActor [weak self] in
            defer { self?.updatePumpTask = nil }
            while let self, let next = self.pendingUpdate as? PendingUpdate {
                self.pendingUpdate = nil
                guard next.activity.activityState == .active else { continue }
                await next.activity.update(
                    ActivityContent(state: next.state, staleDate: Self.staleDate(next.state)),
                    alertConfiguration: next.alert
                )
            }
        }
    }

    /// Shows the final state (downloaded, installed, failed) for a
    /// moment, then ends the activity together with the task.
    @available(iOS 16.2, *)
    private func finish(_ activity: Activity<DownloadActivityAttributes>, with state: DownloadActivityAttributes.ContentState) {
        finishingTask?.cancel()
        pendingUpdate = nil
        let priorPump = updatePumpTask
        let startedAt = activityStartedAt
        finishingActivity = activity
        let task = BackgroundTime()
        let inBackground = UIApplication.shared.applicationState != .active
        let shouldAlert = inBackground && [2, 5, 6, 8].contains(state.phase)
        let completionAlert = shouldAlert ? Self.alert(state) : nil
        activityLog.notice("LA finish phase \(state.phase) bg=\(inBackground) alert=\(shouldAlert)")
        finishingTask = Task { [weak self] in
            defer { task.end() }
            await priorPump?.value
            if inBackground, let manager = self?.manager {
                await manager.waitUntilDownloadActivityAlertPermitted(activityStartedAt: startedAt)
            }
            guard !Task.isCancelled else { return }
            await activity.update(
                ActivityContent(state: state, staleDate: nil),
                alertConfiguration: completionAlert
            )
            do { try await Task.sleep(nanoseconds: shouldAlert ? 4_000_000_000 : 2_000_000_000) }
            catch { return }
            guard !Task.isCancelled else { return }
            if (self?.finishingActivity as? Activity<DownloadActivityAttributes>)?.id == activity.id {
                self?.finishingActivity = nil
                self?.finishingTask = nil
            }
            await activity.end(ActivityContent(state: state, staleDate: nil), dismissalPolicy: .immediate)
        }
    }

    // MARK: iOS 26+ BGContinuedProcessingTask integration

    private static let continuedByteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    @available(iOS 16.2, *)
    private static func continuedDisplay(for state: DownloadActivityAttributes.ContentState) -> (title: String, subtitle: String, fraction: Double) {
        let fraction: Double
        if state.expected > 0 {
            fraction = min(1, max(0, Double(state.written) / Double(state.expected)))
        } else {
            fraction = (state.phase == 2 || state.phase == 5) ? 1 : 0
        }
        let cleanName = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        let baseSubtitle: String
        switch state.phase {
        case 0:
            title = cleanName.isEmpty ? AppText.text("正在下载") : cleanName
            if state.expected > 0 {
                let pct = Int((fraction * 100).rounded())
                let vol = continuedByteFormatter.string(fromByteCount: state.written) + " / " + continuedByteFormatter.string(fromByteCount: state.expected)
                baseSubtitle = "\(pct)% · \(vol)"
            } else if state.written > 0 {
                let vol = continuedByteFormatter.string(fromByteCount: state.written)
                if state.speed > 0 {
                    baseSubtitle = vol + " · " + continuedByteFormatter.string(fromByteCount: state.speed) + "/s"
                } else {
                    baseSubtitle = vol
                }
            } else {
                baseSubtitle = AppText.text("正在下载")
            }
        case 1:
            title = cleanName.isEmpty ? AppText.text("正在准备安装包") : cleanName
            baseSubtitle = AppText.text("正在准备安装包")
        case 2:
            title = cleanName.isEmpty ? AppText.text("下载完成") : cleanName
            baseSubtitle = AppText.text("下载完成")
        case 4:
            title = cleanName.isEmpty ? AppText.text("正在安装") : cleanName
            if state.expected <= 0 || state.written <= 0 {
                baseSubtitle = state.speed == 1 ? AppText.text("准备传输安装") : AppText.text("正在准备安装")
            } else {
                let pct = Int((fraction * 100).rounded())
                let step = state.speed == 2 ? AppText.text("系统正在安装") : AppText.text("正在传输安装包")
                baseSubtitle = "\(pct)% · \(step)"
            }
        case 5:
            title = cleanName.isEmpty ? AppText.text("已安装") : cleanName
            baseSubtitle = AppText.text("已安装")
        case 6:
            title = cleanName.isEmpty ? AppText.text("安装未完成") : cleanName
            baseSubtitle = AppText.text("安装未完成")
        case 8:
            title = cleanName.isEmpty ? AppText.text("下载失败") : cleanName
            baseSubtitle = AppText.text("下载失败")
        default:
            title = cleanName.isEmpty ? AppText.text("等待下载") : cleanName
            baseSubtitle = AppText.text("等待下载")
        }
        let effectiveFraction: Double = (state.phase == 4 && (state.expected <= 0 || state.written <= 0)) ? 0.02 : fraction
        let subtitle: String
        if state.count > 1 {
            subtitle = baseSubtitle + " · +\(state.count - 1)"
        } else {
            subtitle = baseSubtitle
        }
        return (title, subtitle, effectiveFraction)
    }

    @available(iOS 16.2, *)
    private func startContinuedTask(with state: DownloadActivityAttributes.ContentState, manager: DownloadManager) -> Bool {
        guard #available(iOS 26.0, *), preferContinuedTask else { return false }
        let driver: DownloadContinuedTaskDriver
        if let existing = continuedDriverStorage as? DownloadContinuedTaskDriver {
            driver = existing
        } else {
            driver = DownloadContinuedTaskDriver()
            continuedDriverStorage = driver
        }
        let display = Self.continuedDisplay(for: state)
        return driver.start(title: display.title, subtitle: display.subtitle, fraction: display.fraction) { [weak self, weak manager] in
            Task { @MainActor in
                manager?.syncLiveActivityKeepAlive()
                self?.scheduleRefresh()
            }
        }
    }

    @available(iOS 16.2, *)
    private func updateContinuedTask(with state: DownloadActivityAttributes.ContentState) {
        guard #available(iOS 26.0, *),
              let driver = continuedDriverStorage as? DownloadContinuedTaskDriver else { return }
        let display = Self.continuedDisplay(for: state)
        let inBackground = UIApplication.shared.applicationState != .active
        let now = Date()
        if inBackground, now.timeIntervalSince(lastBgLogAt) >= 5 {
            lastBgLogAt = now
            let pct = Int((display.fraction * 100).rounded())
            activityLog.notice("LA continued bg pct=\(pct)% \(state.written)/\(state.expected) active=\(driver.hasLiveTask)")
        }
        driver.update(title: display.title, subtitle: display.subtitle, fraction: display.fraction)
    }

    private func completeContinuedTask(success: Bool) {
        guard #available(iOS 26.0, *),
              let driver = continuedDriverStorage as? DownloadContinuedTaskDriver else { return }
        driver.complete(success: success)
    }

    @available(iOS 16.2, *)
    private func finishContinuedTask(
        with state: DownloadActivityAttributes.ContentState,
        success: Bool,
        manager: DownloadManager
    ) {
        guard #available(iOS 26.0, *),
              let driver = continuedDriverStorage as? DownloadContinuedTaskDriver else { return }
        let display = Self.continuedDisplay(for: state)
        driver.finish(
            title: display.title,
            subtitle: display.subtitle,
            fraction: display.fraction,
            success: success,
            holdSeconds: 2.5
        ) { [weak manager] in
            Task { @MainActor in
                manager?.syncLiveActivityKeepAlive()
            }
        }
    }

    /// Updates come every few seconds while iPadn runs; much later, it no longer does.
    @available(iOS 16.2, *)
    private static func staleDate(_ state: DownloadActivityAttributes.ContentState) -> Date? {
        if state.phase == 4 { return Date().addingTimeInterval(180) }
        return [0, 1, 3].contains(state.phase) ? Date().addingTimeInterval(180) : nil
    }

    @available(iOS 16.2, *)
    private static func alert(_ state: DownloadActivityAttributes.ContentState) -> AlertConfiguration {
        let title: LocalizedStringResource = switch state.phase {
        case 2: "下载完成"
        case 4: "正在安装"
        case 6: "安装未完成"
        case 8: "下载失败"
        default: "已安装"
        }
        return AlertConfiguration(title: title, body: LocalizedStringResource(String.LocalizationValue(state.name)), sound: .default)
    }

    private func startTimer() {
        guard (activity != nil || hasContinuedProcessingTask), timer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if UIApplication.shared.applicationState != .active {
                    self.manager?.pollBackgroundTaskProgress()
                    #if canImport(TestFlightKit)
                    TFTransfer.pollActiveProgress()
                    #endif
                }
                self.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() { timer?.invalidate(); timer = nil }
}


/// iOS 26+ official `BGContinuedProcessingTask` driver for real-time background downloads.
/// Provides an official system background execution assertion and system Live Activity
/// with zero `MediaPlayback` / `ActivityKit` 30-second blocking; seamlessly returns `false`
/// on custom re-signed bundle IDs or ineligible conditions so `DownloadActivity` falls back
/// to `Activity<DownloadActivityAttributes>`.
@available(iOS 26.0, *)
@MainActor
private final class DownloadContinuedTaskDriver {
    private var activeTask: BGContinuedProcessingTask?
    private var pendingID: String?
    private var startupWatchdog: Task<Void, Never>?
    private var finishingHoldTask: Task<Void, Never>?
    private var disabledForLaunch = false
    private var latestTitle = ""
    private var latestSubtitle = ""
    private var latestFraction: Double = 0
    private var lastAppliedTitle = ""
    private var lastAppliedSubtitle = ""
    private var lastAppliedUnits: Int64 = -1

    var isActiveOrPending: Bool { activeTask != nil || pendingID != nil }
    var hasLiveTask: Bool { activeTask != nil }
    var isFinishing: Bool { finishingHoldTask != nil }

    static var permittedWildcardPrefix: String? {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return nil }
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        let preferred = "\(bundleID).download.*"
        if permitted.contains(preferred) {
            return "\(bundleID).download."
        }
        if let match = permitted.first(where: { $0.hasPrefix(bundleID + ".") && $0.hasSuffix(".*") }) {
            return String(match.dropLast(1))
        }
        return nil
    }

    func start(
        title: String,
        subtitle: String,
        fraction: Double,
        onStateChange: @escaping @Sendable () -> Void
    ) -> Bool {
        finishingHoldTask?.cancel()
        finishingHoldTask = nil
        latestTitle = title
        latestSubtitle = subtitle
        latestFraction = fraction
        if isActiveOrPending {
            applyLatestIfActive()
            return true
        }
        guard !disabledForLaunch, let prefix = Self.permittedWildcardPrefix else {
            return false
        }
        let taskID = prefix + UUID().uuidString.prefix(8).lowercased()
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { [weak self] rawTask in
            guard let continued = rawTask as? BGContinuedProcessingTask else {
                rawTask.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor [weak self] in
                guard let self, self.pendingID == taskID else {
                    continued.setTaskCompleted(success: true)
                    return
                }
                self.startupWatchdog?.cancel()
                self.startupWatchdog = nil
                self.pendingID = nil
                self.activeTask = continued
                self.lastAppliedTitle = ""
                self.lastAppliedSubtitle = ""
                self.lastAppliedUnits = -1
                continued.expirationHandler = { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeTask === continued else { return }
                        activityLog.notice("BGContinuedProcessingTask expired by system")
                        self.activeTask = nil
                        continued.setTaskCompleted(success: false)
                        onStateChange()
                    }
                }
                continued.progress.totalUnitCount = 1000
                self.applyLatestIfActive()
                activityLog.notice("BGContinuedProcessingTask started: \(taskID, privacy: .public)")
                onStateChange()
            }
        }
        guard registered else {
            disabledForLaunch = true
            activityLog.notice("BGContinuedProcessingTask register rejected for \(taskID, privacy: .public)")
            return false
        }
        let request = BGContinuedProcessingTaskRequest(identifier: taskID, title: title, subtitle: subtitle)
        request.strategy = .fail
        request.requiredResources = []
        pendingID = taskID
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            pendingID = nil
            let ns = error as NSError
            activityLog.notice("BGContinuedProcessingTask submit failed (\(ns.code)): \(error.localizedDescription, privacy: .public)")
            if ns.domain == BGTaskScheduler.errorDomain,
               (ns.code == BGTaskScheduler.Error.notPermitted.rawValue || ns.code == BGTaskScheduler.Error.unavailable.rawValue) {
                disabledForLaunch = true
            }
            return false
        }
        startupWatchdog?.cancel()
        startupWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled, let self, self.pendingID == taskID, self.activeTask == nil else { return }
            activityLog.notice("BGContinuedProcessingTask launch timed out; falling back to ActivityKit")
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskID)
            self.pendingID = nil
            self.startupWatchdog = nil
            onStateChange()
        }
        return true
    }

    func update(title: String, subtitle: String, fraction: Double) {
        finishingHoldTask?.cancel()
        finishingHoldTask = nil
        latestTitle = title
        latestSubtitle = subtitle
        latestFraction = fraction
        applyLatestIfActive()
    }

    func finish(
        title: String,
        subtitle: String,
        fraction: Double,
        success: Bool,
        holdSeconds: TimeInterval,
        onFinished: @escaping @Sendable () -> Void
    ) {
        finishingHoldTask?.cancel()
        finishingHoldTask = nil
        guard activeTask != nil else {
            complete(success: success)
            onFinished()
            return
        }
        latestTitle = title
        latestSubtitle = subtitle
        latestFraction = fraction
        applyLatestIfActive()
        finishingHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(holdSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.finishingHoldTask = nil
            self.complete(success: success)
            onFinished()
        }
    }

    func complete(success: Bool) {
        finishingHoldTask?.cancel()
        finishingHoldTask = nil
        startupWatchdog?.cancel()
        startupWatchdog = nil
        if let pending = pendingID {
            pendingID = nil
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: pending)
        }
        if let task = activeTask {
            activeTask = nil
            task.expirationHandler = nil
            if success {
                task.progress.totalUnitCount = 1000
                task.progress.completedUnitCount = 1000
            }
            activityLog.notice("BGContinuedProcessingTask completed success=\(success)")
            task.setTaskCompleted(success: success)
        }
        lastAppliedTitle = ""
        lastAppliedSubtitle = ""
        lastAppliedUnits = -1
    }

    private func applyLatestIfActive() {
        guard let task = activeTask else { return }
        let clamped = min(1.0, max(0.0, latestFraction))
        let units = Int64((clamped * 1000).rounded())
        if task.progress.totalUnitCount != 1000 {
            task.progress.totalUnitCount = 1000
        }
        if units != lastAppliedUnits {
            task.progress.completedUnitCount = units
            lastAppliedUnits = units
        }
        if latestTitle != lastAppliedTitle || latestSubtitle != lastAppliedSubtitle {
            task.updateTitle(latestTitle, subtitle: latestSubtitle)
            lastAppliedTitle = latestTitle
            lastAppliedSubtitle = latestSubtitle
        }
    }
}


/// A little time in the background to finish what was started.
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid
    init() { id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() } }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id); id = .invalid
    }
}
