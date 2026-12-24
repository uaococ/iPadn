import Foundation
import Network

/// Live probe of the native-install pairings and channels, reported
/// separately per lane (BariStore pairing page): classic pairing +
/// Wi-Fi direct channel, remote pairing + local loopback channel.
/// Only a check that really passed is green; a file that could not
/// be checked is grey unverified, a refused check or no file orange.
/// Lanes run side by side and each row settles as its lane lands.
/// Importing, removing or tapping during a check makes that check's
/// results stale: they are discarded and one fresh check runs when
/// it ends (single-flight with pending recheck, BariStore).
@MainActor
final class LiveLoopbackMonitor: ObservableObject {
    static let shared = LiveLoopbackMonitor()

    enum PairingState: Equatable {
        case checking
        case verified
        case unverified
        case failed
        case none
    }

    enum ChannelState: Equatable {
        case checking
        case connected
        case disconnected
    }

    @Published private(set) var classicState: PairingState = .checking
    @Published private(set) var remoteState: PairingState = .checking
    @Published private(set) var directState: ChannelState = .checking
    @Published private(set) var loopbackState: ChannelState = .checking
    /// Persistent reason a stored file was refused; shown under its
    /// card and never auto-dismissed while the file stays.
    @Published private(set) var classicIssue: String?
    @Published private(set) var remoteIssue: String?
    @Published private(set) var isCellularOnly = false
    @Published private(set) var directViaHotspot = false

    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.local.iPadn.loopback-path-monitor")
    private var probeGeneration = 0
    private var probeRunning = false
    private var probeAgain = false
    private var monitorRefCount = 0

    private init() {}

    func startLiveMonitoring() {
        monitorRefCount += 1
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] _ in
                let cellularOnly = NativeInstaller.isCellularOnlyActive()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isCellularOnly != cellularOnly {
                        self.isCellularOnly = cellularOnly
                    }
                    self.scheduleRefresh()
                }
            }
            monitor.start(queue: monitorQueue)
            pathMonitor = monitor
        }
        scheduleRefresh()
    }

    func stopLiveMonitoring() {
        monitorRefCount = max(0, monitorRefCount - 1)
        guard monitorRefCount == 0 else { return }
        pathMonitor?.cancel()
        pathMonitor = nil
        probeGeneration += 1
        probeRunning = false
        probeAgain = false
    }

    /// Explicit recheck (page entry, import, removal, channel tap):
    /// rows go back to checking at once; if a round is running its
    /// results are stale and one fresh round runs when it ends.
    func beginLiveCheck() {
        classicState = .checking
        remoteState = .checking
        directState = .checking
        loopbackState = .checking
        if probeRunning {
            probeAgain = true
            probeGeneration += 1
            return
        }
        startRound()
    }

    /// Path changes refresh, but never cancel a running round by
    /// jitter: it settles first, then the pending round runs.
    func scheduleRefresh() {
        if probeRunning {
            probeAgain = true
            return
        }
        classicState = .checking
        remoteState = .checking
        directState = .checking
        loopbackState = .checking
        startRound()
    }

    private func startRound() {
        probeRunning = true
        probeGeneration += 1
        let generation = probeGeneration
        guard NativeInstaller.isSystemVersionSupported else {
            classicState = NativeInstaller.hasClassicPairingFile ? .unverified : .none
            remoteState = NativeInstaller.hasRemotePairingFile ? .unverified : .none
            directState = .disconnected
            loopbackState = .disconnected
            probeRunning = false
            return
        }
        isCellularOnly = NativeInstaller.isCellularOnlyActive()
        var settled = 0
        func laneSettled() {
            settled += 1
            guard settled == 3 else { return }
            probeRunning = false
            if probeAgain {
                probeAgain = false
                beginLiveCheck()
            }
        }
        // Classic lane: stored-file validation, direct probe, then a
        // full session verdict before the pairing row may go green.
        Task { @MainActor [weak self] in
            let validation = await Task.detached(priority: .utility) {
                NativeInstaller.storedPairingValidation(.classic)
            }.value
            guard let self, generation == self.probeGeneration else { laneSettled(); return }
            switch validation {
            case nil:
                self.classicIssue = nil
                self.classicState = .none
                self.directState = .disconnected
            case .invalid(let reason):
                self.classicIssue = reason
                self.classicState = .failed
                self.directState = .disconnected
            case .valid:
                self.classicIssue = nil
                if let target = await NativeInstaller.probeClassicDirectLockdown() {
                    guard generation == self.probeGeneration else { laneSettled(); return }
                    self.directState = .connected
                    self.directViaHotspot = target.isHotspot
                    let outcome = await NativeInstaller.verifyClassicPairing(target: target)
                    guard generation == self.probeGeneration else { laneSettled(); return }
                    self.classicState = outcome == .verified ? .verified
                        : outcome == .failed ? .failed : .unverified
                } else {
                    guard generation == self.probeGeneration else { laneSettled(); return }
                    self.directState = .disconnected
                    self.classicState = .unverified
                }
            }
            laneSettled()
        }
        // Loopback lane: echo token only, under a second.
        Task { @MainActor [weak self] in
            let ok = await NativeInstaller.probeLoopbackEcho()
            guard let self, generation == self.probeGeneration else { laneSettled(); return }
            self.loopbackState = ok ? .connected : .disconnected
            laneSettled()
        }
        // Remote lane: stored-file validation, then a bounded verify
        // only when the loopback actually echoes.
        Task { @MainActor [weak self] in
            let validation = await Task.detached(priority: .utility) {
                NativeInstaller.storedPairingValidation(.remote)
            }.value
            guard let self, generation == self.probeGeneration else { laneSettled(); return }
            switch validation {
            case nil:
                self.remoteIssue = nil
                self.remoteState = .none
            case .invalid(let reason):
                self.remoteIssue = reason
                self.remoteState = .failed
            case .valid:
                self.remoteIssue = nil
                let looped = await NativeInstaller.probeLoopbackEcho()
                guard generation == self.probeGeneration else { laneSettled(); return }
                if looped {
                    let outcome = await NativeInstaller.verifyRemotePairing()
                    guard generation == self.probeGeneration else { laneSettled(); return }
                    self.remoteState = outcome == .verified ? .verified
                        : outcome == .failed ? .failed : .unverified
                } else {
                    self.remoteState = .unverified
                }
            }
            laneSettled()
        }
    }
}
