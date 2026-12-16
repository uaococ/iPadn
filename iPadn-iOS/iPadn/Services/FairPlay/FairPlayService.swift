import Foundation
import Combine
import UIKit

/// 4Hz-throttled FairPlay progress channel isolated from `FairPlayService` so
/// progress ticks only re-render `DecryptLiveSummary` and `DecryptDetailView`.
@MainActor
final class FairPlayLiveProgress: ObservableObject {
    @Published private(set) var fraction: Double = 0
    @Published private(set) var detail = ""
    private var lastPublishedAt: TimeInterval = 0

    func update(fraction nextFraction: Double, detail nextDetail: String, force: Bool = false) {
        let clamped = min(max(nextFraction, 0), 1)
        let now = ProcessInfo.processInfo.systemUptime
        let meaningful = abs(clamped - fraction) > 0.004 || nextDetail != detail
        guard force || (meaningful && (clamped >= 1 || now - lastPublishedAt >= 0.25)) else { return }
        lastPublishedAt = now
        if fraction != clamped { fraction = clamped }
        if detail != nextDetail { detail = nextDetail }
    }

    func reset() {
        lastPublishedAt = 0
        if fraction != 0 { fraction = 0 }
        if !detail.isEmpty { detail = "" }
    }
}

/// 200ms batched FairPlay log buffer isolated from `FairPlayService` so per-line
/// C-core logs only invalidate `DecryptLogView`, never `PackagesView` or `DownloadsView`.
@MainActor
final class FairPlayLogBuffer: ObservableObject {
    @Published private(set) var lines: [FairPlayLine] = []
    private var pending: [FairPlayLine] = []
    private var flushTask: Task<Void, Never>?

    func enqueue(_ line: FairPlayLine) {
        pending.append(line)
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.flushNow()
        }
    }

    func flushNow() {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        var next = lines
        next.append(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
        if next.count > 400 { next.removeFirst(next.count - 400) }
        lines = next
    }

    func replace(with snapshot: [FairPlayLine]) {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll(keepingCapacity: true)
        let trimmed = Array(snapshot.suffix(400))
        if trimmed.count != lines.count || trimmed.last?.rendered != lines.last?.rendered {
            lines = trimmed
        }
    }

    func reset() {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll(keepingCapacity: true)
        if !lines.isEmpty { lines = [] }
    }
}

/// Drives one "decrypt and export" run for the UI: phases, progress, log tail,
/// cancellation and the verification report of the exported IPA.
@MainActor
final class FairPlayService: ObservableObject {

    enum Phase: String {
        case idle, running, finished, failed, cancelled
    }

    let liveProgress = FairPlayLiveProgress()
    let logBuffer = FairPlayLogBuffer()

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var step = ""
    var fraction: Double { liveProgress.fraction }
    var detail: String { liveProgress.detail }
    var lines: [FairPlayLine] { logBuffer.lines }
    @Published private(set) var resultURL: URL?
    @Published private(set) var verification: FairPlayVerification?
    @Published private(set) var errorText: String?
    /// Structured version of `errorText`: title, reason, advice and a collapsed
    /// technical detail, so the UI never has to parse prose.
    @Published private(set) var failure: DecryptFailure?
    @Published private(set) var sourceName = ""
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var counts: (decrypted: Int, plain: Int, failed: Int) = (0, 0, 0)
    /// Record of the current run, created up-front so the workbench can show it
    /// immediately even before the first progress callback arrives.
    @Published private(set) var activeRecordID: UUID?

    /// Strip `META-INF`, `iTunesMetadata.plist` (which carries the buyer's Apple ID),
    /// `_MASReceipt`, and (on clean decrypts) `SC_Info` when repacking decrypted IPAs.
    @Published var stripStoreMetadata: Bool {
        didSet { UserDefaults.standard.set(stripStoreMetadata, forKey: Self.stripMetadataKey) }
    }

    private static let stripMetadataKey = "fairplay.stripStoreMetadata"
    private var cancelFlag = CancelFlag()
    private var runID = UUID()
    private var task: Task<Void, Never>?
    init() {
        // 34(3): always strip store/account metadata after decrypt; no toggle.
        stripStoreMetadata = true
    }

    var isRunning: Bool { phase == .running }

    /// Starts a run; ignored while another one is in flight.
    func start(source: URL, displayName: String,
               appName: String? = nil, jobID: UUID? = nil,
               origin: DecryptRecord.Origin = .manual) {
        guard !isRunning else { return }
        reset()
        phase = .running
        sourceName = displayName
        step = "准备中"
        liveProgress.update(fraction: 0, detail: source.path, force: true)

        // Record first: the workbench reads records, so it must exist before the
        // first progress tick, not after the run finishes.
        let bytes = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.intValue ?? 0
        let shouldStripStoreMetadata = stripStoreMetadata
        let record = DecryptRecord(sourceJobID: jobID,
                                   sourceName: source.lastPathComponent,
                                   sourceBytes: bytes,
                                   appName: appName ?? displayName,
                                   strippedStoreMetadata: shouldStripStoreMetadata,
                                   state: .running,
                                   origin: origin)
        DecryptRecordStore.shared.upsert(record)
        activeRecordID = record.id

        let flag = CancelFlag()
        cancelFlag = flag
        let currentRunID = UUID()
        runID = currentRunID
        let started = Date()

        final class LineBuffer: @unchecked Sendable {
            private let lock = NSLock()
            private var collected: [FairPlayLine] = []
            func append(_ line: FairPlayLine) {
                lock.lock(); collected.append(line); lock.unlock()
            }
            func snapshot() -> [FairPlayLine] {
                lock.lock(); defer { lock.unlock() }
                return collected
            }
        }
        let logBufferCollector = LineBuffer()

        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "FairPlay decrypt") {
            flag.cancel()
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }

        task = Task { [weak self] in
            defer {
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }
            let outcome: Result<FairPlayDecryptor.Outcome, Error> = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let value = try FairPlayDecryptor.decrypt(
                            ipaURL: source,
                            allowBundleStaging: false,
                            stripStoreMetadata: shouldStripStoreMetadata,
                            isCancelled: { flag.isCancelled },
                            report: { progress in
                                Task { @MainActor [weak self] in self?.apply(progress, runID: currentRunID) }
                            },
                            log: { line in
                                logBufferCollector.append(line)
                                Task { @MainActor [weak self] in self?.enqueueLogLine(line, runID: currentRunID) }
                            }
                        )
                        continuation.resume(returning: .success(value))
                    } catch {
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
            guard let self, self.runID == currentRunID else { return }
            self.elapsed = Date().timeIntervalSince(started)
            let recordedLines = logBufferCollector.snapshot()
            self.logBuffer.replace(with: recordedLines)
            let allLogTexts = recordedLines.map(\.text)
            switch outcome {
            case .success(let value):
                self.resultURL = value.outputURL
                self.verification = value.verification
                self.counts = (value.decrypted, value.plain, value.failed)
                self.liveProgress.update(fraction: 1, detail: value.outputURL.lastPathComponent, force: true)
                self.step = "完成"
                let clean = value.verification?.isClean ?? false
                let untouched = value.decrypted == 0 && value.failed == 0
                self.phase = clean && !untouched ? .finished : (untouched ? .finished : .failed)
                if untouched {
                    self.failure = DecryptFailureMapper.alreadyPlain(details: value.verification?.summary)
                } else if !clean {
                    let summary = value.verification?.summary ?? "产物未通过校验"
                    self.failure = value.failed > 0
                        ? DecryptFailureMapper.partial(decrypted: value.decrypted,
                                                       failed: value.failed,
                                                       summary: summary,
                                                       heuristicRejected: value.heuristicRejected)
                        : DecryptFailureMapper.verificationFailure(summary: summary, details: nil)
                    self.errorText = self.failure?.reason
                }
                self.finishRecord(with: value, clean: clean, untouched: untouched)
                self.append(FairPlayLine(kind: clean ? .ok : .warn,
                    text: "done: decrypted=\(value.decrypted) plain=\(value.plain) failed=\(value.failed) "
                        + "machO=\(value.machO) in \(String(format: "%.1f", value.elapsed))s"))
            case .failure(let error):
                if let fpError = error as? FairPlayDecryptor.Failure, case .alreadyPlain = fpError {
                    let mapped = DecryptFailureMapper.alreadyPlain(details: nil)
                    self.phase = .finished
                    self.liveProgress.update(fraction: 1, detail: self.liveProgress.detail, force: true)
                    self.step = "完成"
                    self.failure = mapped
                    if let id = self.activeRecordID {
                        DecryptRecordStore.shared.update(id: id) { record in
                            record.verification = .none
                            record.failure = mapped
                            record.state = .plain
                            record.finishedAt = Date()
                        }
                    }
                    self.append(FairPlayLine(kind: .ok, text: "done: package is already unencrypted (plain)"))
                    return
                }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                let cancelled = flag.isCancelled
                    || (error as? FairPlayDecryptor.Failure).map { if case .cancelled = $0 { return true } else { return false } } == true
                let mapped = DecryptFailureMapper.map(error: error, logLines: allLogTexts)
                if cancelled {
                    self.phase = .cancelled
                    self.step = "已取消"
                } else {
                    self.phase = .failed
                    self.errorText = message
                    self.step = "失败"
                }
                self.failure = mapped
                self.failRecord(reason: mapped, cancelled: cancelled)
                self.append(FairPlayLine(kind: .fail, text: message))
            }
        }
    }

    func cancel() {
        cancelFlag.cancel()
        step = "正在取消…"
    }

    func reset() {
        cancelFlag.cancel()
        task?.cancel()
        task = nil
        cancelFlag = CancelFlag()
        runID = UUID()
        phase = .idle
        step = ""
        liveProgress.reset()
        logBuffer.reset()
        resultURL = nil
        verification = nil
        errorText = nil
        failure = nil
        activeRecordID = nil
        elapsed = 0
        counts = (0, 0, 0)
    }

    // MARK: - records

    private func finishRecord(with value: FairPlayDecryptor.Outcome, clean: Bool, untouched: Bool) {
        guard let id = activeRecordID else { return }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: value.outputURL.path)[.size] as? NSNumber)?.intValue
        DecryptRecordStore.shared.update(id: id) { record in
            record.outputName = value.outputURL.lastPathComponent
            record.outputBytes = bytes
            record.counts = DecryptCounts(decrypted: value.decrypted, plain: value.plain,
                                          failed: value.failed, machO: value.machO)
            record.verification = untouched ? .none : (clean ? .clean : (value.failed > 0 ? .partial : .failed))
            record.verificationSummary = value.verification?.summary
            record.failure = self.failure
            record.state = untouched ? .plain : (clean ? .finished : .failed)
            record.finishedAt = Date()
        }
    }

    private func failRecord(reason: DecryptFailure, cancelled: Bool) {
        guard let id = activeRecordID else { return }
        DecryptRecordStore.shared.update(id: id) { record in
            record.state = cancelled ? .cancelled : .failed
            record.failure = reason
            record.finishedAt = Date()
        }
    }

    // MARK: - updates

    private func apply(_ progress: FairPlayProgress, runID: UUID) {
        guard self.runID == runID, isRunning else { return }
        let phaseChanged = progress.phase != step
        if phaseChanged { step = progress.phase }
        liveProgress.update(fraction: progress.fraction, detail: progress.detail, force: phaseChanged)
    }

    private func enqueueLogLine(_ line: FairPlayLine, runID: UUID? = nil) {
        if let runID, self.runID != runID { return }
        logBuffer.enqueue(line)
    }

    private func append(_ line: FairPlayLine, runID: UUID? = nil) {
        if let runID, self.runID != runID { return }
        logBuffer.enqueue(line)
        logBuffer.flushNow()
    }
}

/// Locked boolean shared with the worker queue.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    func reset() {
        lock.lock(); cancelled = false; lock.unlock()
    }
}
