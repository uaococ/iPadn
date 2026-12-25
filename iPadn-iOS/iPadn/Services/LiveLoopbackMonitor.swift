import Foundation
import Network

/// Live probe of the native-install pairings and channels
/// (BariStore pairing page), three simple lanes:
///
/// - Classic + direct lane, in order: probe the Wi-Fi direct
///   channel and publish its row the moment the probe lands, then
///   verify the classic pairing on the current candidates,
///   each in turn under a 12 s cap (BariStore .21). The channel is probed for real even with
///   no classic pairing file imported.
/// - Loopback lane: echo token, settles the loopback row.
/// - Remote lane: stored-file validation, then a bounded verify
///   when the loopback echoes.
///
/// Lanes run side by side and each row settles as its lane lands.
/// Only a check that really passed is green; a file that could not
/// be checked is grey unverified, a refused check or no file orange.
///
/// No rounds, no stale-result discarding, no queued rechecks
/// (ucoooa, 2026-12-25): every trigger simply starts its lanes
/// again, results publish as they return, and a later result
/// overwrites an earlier one. Path-monitor callbacks recheck only
/// when the network signature actually changed, debounced.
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

    enum Lane: Hashable {
        case classicDirect
        case loopback
        case remote

        static let all: Set<Lane> = [.classicDirect, .loopback, .remote]
    }

    @Published private(set) var classicState: PairingState = .checking
    @Published private(set) var remoteState: PairingState = .checking
    @Published private(set) var directState: ChannelState = .checking
    @Published private(set) var loopbackState: ChannelState = .checking
    /// Persistent reason a stored file was refused; shown under its
    /// card and never auto-dismissed while the file stays.
    @Published private(set) var classicIssue: String?
    @Published private(set) var remoteIssue: String?
    /// Developer Mode as last asked over a live classic session;
    /// nil = not asked / device did not say.
    @Published private(set) var developerMode: Bool?
    @Published private(set) var isCellularOnly = false
    @Published private(set) var directViaHotspot = false

    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "app.local.iPadn.loopback-path-monitor")
    private var monitorRefCount = 0

    private var laneTasks: [Task<Void, Never>] = []
    /// Single-flight per lane (ucoooa, 2026-12-25): a lane already
    /// running is not started again; its result settles the row.
    /// No stale-result discarding, no queued rechecks.
    private var runningLanes: Set<Lane> = []

    /// Last network signature the path monitor reported; the first
    /// callback only records it (page entry already checks), later
    /// callbacks recheck only on a real change.
    private var lastPathSignature: PathSignature?
    private var pathDebounceTask: Task<Void, Never>?

    private struct PathSignature: Equatable {
        var status: NWPath.Status
        var interfaceNames: [String]
        var isExpensive: Bool
        var isConstrained: Bool
        var cellularOnly: Bool
        var directInterface: String?
    }

    private init() {}

    // MARK: - Lifecycle

    func startLiveMonitoring() {
        monitorRefCount += 1
        if pathMonitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                let signature = PathSignature(
                    status: path.status,
                    interfaceNames: path.availableInterfaces.map(\.name).sorted(),
                    isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained,
                    cellularOnly: NativeInstaller.isCellularOnlyActive(),
                    directInterface: NativeInstaller.directLockdownInterface()
                        .map { "\($0.interfaceName)/\($0.ipv4)" }
                )
                Task { @MainActor [weak self] in
                    self?.pathChanged(signature)
                }
            }
            monitor.start(queue: monitorQueue)
            pathMonitor = monitor
        }
    }

    func stopLiveMonitoring() {
        monitorRefCount = max(0, monitorRefCount - 1)
        guard monitorRefCount == 0 else { return }
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSignature = nil
        pathDebounceTask?.cancel()
        pathDebounceTask = nil
        laneTasks.forEach { $0.cancel() }
        laneTasks.removeAll()
        runningLanes.removeAll()
    }

    // MARK: - Triggers

    /// Every trigger (page entry, channel row tap, pairing import
    /// or removal) checks every lane again, BariStore style: all
    /// four capsules go back to checking first, then each lane
    /// settles its own capsule as it lands. No previous result is
    /// kept on screen.
    func beginLiveCheck() {
        startLanes(Lane.all)
    }

    private func pathChanged(_ signature: PathSignature) {
        isCellularOnly = signature.cellularOnly
        guard let last = lastPathSignature else {
            // Initial callback: record only, entry already checks.
            lastPathSignature = signature
            return
        }
        guard signature != last else { return }
        lastPathSignature = signature
        // Debounce bursts (Wi-Fi/VPN flapping) into one recheck.
        pathDebounceTask?.cancel()
        pathDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            self.beginLiveCheck()
        }
    }

    // MARK: - Lane scheduling

    private func startLanes(_ lanes: Set<Lane>) {
        isCellularOnly = NativeInstaller.isCellularOnlyActive()
        // All four capsules back to checking up front, before any
        // lane starts, so no stale result stays visible.
        classicState = .checking
        directState = .checking
        remoteState = .checking
        loopbackState = .checking
        classicIssue = nil
        remoteIssue = nil
        for lane in lanes {
            guard NativeInstaller.isSystemVersionSupported else {
                settleUnsupported(lane)
                continue
            }
            guard !runningLanes.contains(lane) else { continue }
            runningLanes.insert(lane)
            laneTasks.append(Task { @MainActor [weak self] in
                await self?.runLane(lane)
                self?.runningLanes.remove(lane)
            })
        }
    }


    private func settleUnsupported(_ lane: Lane) {
        switch lane {
        case .classicDirect:
            classicState = NativeInstaller.hasClassicPairingFile ? .unverified : .none
            directState = .disconnected
        case .loopback:
            loopbackState = .disconnected
        case .remote:
            remoteState = NativeInstaller.hasRemotePairingFile ? .unverified : .none
        }
    }

    // MARK: - Lanes

    private func runLane(_ lane: Lane) async {
        switch lane {
        case .classicDirect: await runClassicDirectLane()
        case .loopback: await runLoopbackLane()
        case .remote: await runRemoteLane()
        }
    }

    /// Direct channel first, classic verification after, one dial:
    /// the probe settles the channel row as soon as it lands, then
    /// the session verdict reuses that same host and dial. With no
    /// classic file the channel still shows its real state and the
    /// pairing row settles as none.
    private func runClassicDirectLane() async {
        let target = await NativeInstaller.probeClassicDirectLockdown()
        if let target {
            directState = .connected
            directViaHotspot = target.isHotspot
        } else {
            directState = .disconnected
        }

        let validation = await Task.detached(priority: .utility) {
            NativeInstaller.storedPairingValidation(.classic)
        }.value
        switch validation {
        case nil:
            classicIssue = nil
            classicState = .none
        case .invalid(let reason):
            classicIssue = reason
            classicState = .failed
        case .valid:
            classicIssue = nil
            // BariStore .21: verification takes the current
            // candidates itself and tries each in turn under a
            // 12 s cap; no candidate at all is unverified.
            let outcome = await NativeInstaller.verifyClassicPairing()
            switch outcome {
            case .verified(let mode):
                developerMode = mode
                classicState = .verified
            case .failed: classicState = .failed
            case .unverified: classicState = .unverified
            }
        }
    }

    /// Echo token only, under a second.
    private func runLoopbackLane() async {
        let ok = await NativeInstaller.probeLoopbackEcho()
        loopbackState = ok ? .connected : .disconnected
    }

    /// Stored-file validation, then a bounded verify only when the
    /// loopback actually echoes.
    private func runRemoteLane() async {
        let validation = await Task.detached(priority: .utility) {
            NativeInstaller.storedPairingValidation(.remote)
        }.value
        switch validation {
        case nil:
            remoteIssue = nil
            remoteState = .none
        case .invalid(let reason):
            remoteIssue = reason
            remoteState = .failed
        case .valid:
            remoteIssue = nil
            let looped = await NativeInstaller.probeLoopbackEcho()
            if looped {
                let outcome = await NativeInstaller.verifyRemotePairing()
                switch outcome {
                case .verified: remoteState = .verified
                case .failed: remoteState = .failed
                case .unverified: remoteState = .unverified
                }
            } else {
                remoteState = .unverified
            }
        }
    }
}
