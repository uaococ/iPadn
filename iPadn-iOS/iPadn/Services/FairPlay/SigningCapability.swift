import Foundation

/// Which App Group this build may actually use, resolved once per process.
///
/// FairPlay only reads packages staged inside a shared container, so a re-sign without
/// `com.apple.security.application-groups` (AltStore, free personal team) has no place to
/// stage at all — the capability does not exist, which is a state, not an error code.
///
/// Sources, in order:
/// 1. `Info.plist` `FairPlayAppGroup` (an explicit override for self-built signing);
/// 2. the signed Mach-O `LC_CODE_SIGNATURE` embedded entitlements XML of the running binary
///    (truth even when AltStore/SideStore rewrites entitlements separately from the profile);
/// 3. the entitlements inside `embedded.mobileprovision`;
/// 4. `Info.plist` `ALTAppGroups` (written by AltStore / SideStore);
/// 5. deduplicated single-TeamID variants when a signer mistakenly doubles `.<TEAMID>.<TEAMID>`;
/// 6. the identifiers used by the research builds, kept only as a last resort.
///
/// Every candidate must then pass a real writability probe: `containerURL` returning non-nil
/// is necessary but not sufficient (a container can exist without being usable), so each one
/// gets a directory-creation attempt. No `SecTask*` API is involved: that family is
/// undocumented and would put unrelated review risk on every build.
public enum SigningCapability {

    public struct Resolution: Equatable {
        public let url: URL
        public let identifier: String
    }

    public enum State: Equatable {
        case available(Resolution)
        case unavailable

        public var isAvailable: Bool {
            if case .available = self { return true }
            return false
        }
    }

    public struct Diagnostic: Equatable {
        public let hasEmbeddedProfile: Bool
        public let binaryEntitlementGroups: [String]
        public let profileGroups: [String]
        public let altInfoGroups: [String]
        public let detectedDoubleTeamIDSuffix: Bool
        public let probeLog: [String]

        public var summaryLines: [String] {
            var lines: [String] = []
            lines.append("embedded.mobileprovision: \(hasEmbeddedProfile ? "present" : "missing")")
            lines.append("binary entitlements groups: \(binaryEntitlementGroups.isEmpty ? "none" : binaryEntitlementGroups.joined(separator: ", "))")
            lines.append("profile groups: \(profileGroups.isEmpty ? "none" : profileGroups.joined(separator: ", "))")
            if !altInfoGroups.isEmpty {
                lines.append("ALTAppGroups: \(altInfoGroups.joined(separator: ", "))")
            }
            if detectedDoubleTeamIDSuffix {
                lines.append("double TeamID suffix detected in App Group entitlement (SideStore/AltStore re-sign issue)")
            }
            for entry in probeLog {
                lines.append("probe: \(entry)")
            }
            return lines
        }
    }

    /// Candidates after the source merge, before probing.
    public static func groups() -> [String] {
        #if DEBUG
        // Simulates "this signing profile grants nothing" without re-signing anything.
        if ProcessInfo.processInfo.arguments.contains("--fp-no-group") { return [] }
        #endif
        return candidates
    }

    private static let candidates: [String] = {
        var values: [String] = []
        if let configured = Bundle.main.object(forInfoDictionaryKey: "FairPlayAppGroup") as? String,
           !configured.isEmpty {
            values.append(configured)
        }
        values.append(contentsOf: binaryEntitlementGroups)
        values.append(contentsOf: profileGroups)
        values.append(contentsOf: altInfoGroups)
        // SideStore/AltStore occasionally appends `.<TEAMID>` twice to App Group identifiers
        // (e.g. `group.foo.ABCDE12345.ABCDE12345`); also probe the single-suffix variant.
        let repaired = values.compactMap(Self.deduplicatedTeamIDSuffix(from:))
        values.append(contentsOf: repaired)
        values.append(contentsOf: researchGroups)
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }()

    /// Detects `.<10-char TeamID>.<same 10-char TeamID>` and returns the single-suffix form.
    static func deduplicatedTeamIDSuffix(from identifier: String) -> String? {
        let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 4 else { return nil }
        let last = String(parts[parts.count - 1])
        let prev = String(parts[parts.count - 2])
        guard last == prev, last.count == 10,
              last.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
            return nil
        }
        return parts.dropLast().joined(separator: ".")
    }

    /// App Groups declared directly in `Info.plist`'s `ALTAppGroups` (AltStore / SideStore).
    static let altInfoGroups: [String] = {
        guard let groups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] else {
            return []
        }
        return groups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }()

    /// App Groups extracted from the running executable's `LC_CODE_SIGNATURE` embedded
    /// entitlements XML blob (`CSMAGIC_EMBEDDED_ENTITLEMENTS`). Pure file read, no private APIs.
    static let binaryEntitlementGroups: [String] = {
        guard let executableURL = Bundle.main.executableURL,
              let xmlData = extractEmbeddedEntitlementsXML(from: executableURL),
              let plist = try? PropertyListSerialization.propertyList(from: xmlData, format: nil),
              let dictionary = plist as? [String: Any],
              let groups = dictionary["com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }()

    /// App Groups granted by the provisioning profile embedded at signing time.
    static let profileGroups: [String] = {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url),
              let start = raw.range(of: Data("<?xml".utf8)),
              let end = raw.range(of: Data("</plist>".utf8), options: .backwards),
              start.lowerBound < end.upperBound,
              let plist = try? PropertyListSerialization.propertyList(
                from: raw.subdata(in: start.lowerBound..<end.upperBound), format: nil),
              let dictionary = plist as? [String: Any],
              let entitlements = dictionary["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }()

    /// Identifiers of the research builds. Last resort only: a build without the entitlement
    /// still fails the probe below, so this cannot fake capability.
    static let researchGroups = [
        "group.b049540b2af108ef.1",
        "group.b049540b2af108ef.2",
        "group.b049540b2af108ef.3",
        "group.b049540b2af108ef.4",
        "group.b049540b2af108ef.5",
    ]

    private static let evaluation: (state: State, diagnostic: Diagnostic) = {
        let hasProfile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") != nil
        let rawSources = binaryEntitlementGroups + profileGroups + altInfoGroups
        let hasDoubleTeamID = rawSources.contains { deduplicatedTeamIDSuffix(from: $0) != nil }
        var probeLog: [String] = []
        var resolvedState: State = .unavailable

        #if canImport(Darwin)
        let manager = FileManager.default
        for identifier in groups() {
            guard let container = manager.containerURL(forSecurityApplicationGroupIdentifier: identifier) else {
                probeLog.append("\(identifier) -> containerURL=nil")
                continue
            }
            // Existence is not usability: prove we can create a directory inside it.
            let probe = container.appendingPathComponent(".probe-\(UUID().uuidString)", isDirectory: true)
            do {
                try manager.createDirectory(at: probe, withIntermediateDirectories: false)
                try? manager.removeItem(at: probe)
            } catch {
                let ns = error as NSError
                probeLog.append("\(identifier) -> mkdir failed (\(ns.domain):\(ns.code))")
                continue
            }
            probeLog.append("\(identifier) -> OK")
            resolvedState = .available(Resolution(url: container, identifier: identifier))
            break
        }
        #endif

        let diagnostic = Diagnostic(
            hasEmbeddedProfile: hasProfile,
            binaryEntitlementGroups: binaryEntitlementGroups,
            profileGroups: profileGroups,
            altInfoGroups: altInfoGroups,
            detectedDoubleTeamIDSuffix: hasDoubleTeamID,
            probeLog: probeLog
        )
        return (resolvedState, diagnostic)
    }()

    /// Resolved once per process: parsing the profile on every decrypt run would be waste,
    /// and the answer cannot change while the app is running.
    public static var state: State { evaluation.state }

    /// Diagnostic trail explaining every candidate discovered and probed on this install.
    public static var diagnostic: Diagnostic { evaluation.diagnostic }

    public static var resolved: Resolution? {
        if case let .available(value) = state { return value }
        return nil
    }

    // MARK: - Built-in Loopback (NetworkExtension Packet Tunnel) Capability

    public struct LoopbackCapability: Equatable {
        public let isAvailable: Bool
        public let extensionBundleID: String?
    }

    /// Evaluates once per process whether this signed install genuinely bundles
    /// `PlugIns/iPadnLoopback.appex` AND carries the `packet-tunnel-provider`
    /// Network Extension entitlement on both the host app and the extension.
    /// Lite builds, LiveContainer installs, and free/non-NE certs resolve to `false`
    /// so the UI hides the optional built-in loopback cleanly with zero errors.
    public static let loopbackCapability: LoopbackCapability = {
        #if targetEnvironment(simulator)
        return LoopbackCapability(isAvailable: false, extensionBundleID: nil)
        #else
        if ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil {
            return LoopbackCapability(isAvailable: false, extensionBundleID: nil)
        }
        guard let pluginsURL = Bundle.main.builtInPlugInsURL else {
            return LoopbackCapability(isAvailable: false, extensionBundleID: nil)
        }
        let appexURL = pluginsURL.appendingPathComponent("iPadnLoopback.appex", isDirectory: true)
        guard let extBundle = Bundle(url: appexURL),
              let extBundleID = extBundle.bundleIdentifier, !extBundleID.isEmpty,
              let mainExec = Bundle.main.executableURL,
              let extExec = extBundle.executableURL else {
            return LoopbackCapability(isAvailable: false, extensionBundleID: nil)
        }
        let mainID = Bundle.main.bundleIdentifier ?? ""
        guard !mainID.isEmpty, extBundleID.hasPrefix(mainID + ".") else {
            return LoopbackCapability(isAvailable: false, extensionBundleID: nil)
        }
        let mainHasNE = hasPacketTunnelEntitlement(executableURL: mainExec, bundle: Bundle.main)
        let extHasNE = hasPacketTunnelEntitlement(executableURL: extExec, bundle: extBundle)
        return LoopbackCapability(isAvailable: mainHasNE && extHasNE, extensionBundleID: extBundleID)
        #endif
    }()

    public static var supportsBuiltInLoopback: Bool { loopbackCapability.isAvailable }
    public static var loopbackExtensionBundleID: String? { loopbackCapability.extensionBundleID }

    private static func hasPacketTunnelEntitlement(executableURL: URL, bundle: Bundle) -> Bool {
        var binaryResult: Bool? = nil
        if let xmlData = extractEmbeddedEntitlementsXML(from: executableURL),
           let dict = try? PropertyListSerialization.propertyList(from: xmlData, format: nil) as? [String: Any] {
            binaryResult = entitlementsGrantPacketTunnel(dict)
        }
        var profileResult: Bool? = nil
        if let profileURL = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
           let raw = try? Data(contentsOf: profileURL),
           let start = raw.range(of: Data("<?xml".utf8)),
           let end = raw.range(of: Data("</plist>".utf8), options: .backwards),
           start.lowerBound < end.upperBound,
           let plist = try? PropertyListSerialization.propertyList(
                from: raw.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any],
           let entitlements = plist["Entitlements"] as? [String: Any] {
            profileResult = entitlementsGrantPacketTunnel(entitlements)
        }
        switch (binaryResult, profileResult) {
        case let (.some(bin), .some(prof)): return bin && prof
        case let (.some(bin), .none): return bin
        case let (.none, .some(prof)): return prof
        case (.none, .none): return false
        }
    }

    private static func entitlementsGrantPacketTunnel(_ entitlements: [String: Any]) -> Bool {
        guard let ne = entitlements["com.apple.developer.networking.networkextension"] as? [String] else {
            return false
        }
        return ne.contains("packet-tunnel-provider")
    }

    // MARK: - Mach-O LC_CODE_SIGNATURE embedded entitlements parser

    private static func extractEmbeddedEntitlementsXML(from executableURL: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: executableURL) else { return nil }
        defer { try? handle.close() }

        guard let head = try? handle.read(upToCount: 4096), head.count >= 32 else { return nil }
        let magicLE = readUInt32LE(head, at: 0)
        var sliceOffset: UInt64 = 0

        // Universal (fat) Mach-O: 32-bit 0xCAFEBABE (0xBEBAFECA LE) or 64-bit 0xCAFEBABF (0xBFBAFECA LE).
        if magicLE == 0xBEBA_FECA || magicLE == 0xBFBA_FECA {
            let isFat64 = (magicLE == 0xBFBA_FECA)
            let entryStride = isFat64 ? 32 : 20
            let nfat = Int(readUInt32BE(head, at: 4))
            var fallbackOffset: UInt64?
            for index in 0..<min(nfat, 16) {
                let base = 8 + index * entryStride
                guard base + entryStride <= head.count else { break }
                let cpuType = readUInt32BE(head, at: base)
                let offset: UInt64 = isFat64
                    ? readUInt64BE(head, at: base + 8)
                    : UInt64(readUInt32BE(head, at: base + 8))
                if fallbackOffset == nil { fallbackOffset = offset }
                // CPU_TYPE_ARM64 = 0x0100000C
                if cpuType == 0x0100_000C {
                    sliceOffset = offset
                    break
                }
            }
            if sliceOffset == 0, let fallbackOffset { sliceOffset = fallbackOffset }
        }

        guard (try? handle.seek(toOffset: sliceOffset)) != nil else { return nil }
        guard let mhHeader = try? handle.read(upToCount: 32), mhHeader.count == 32 else { return nil }
        let sliceMagic = readUInt32LE(mhHeader, at: 0)
        let headerSize: UInt64
        switch sliceMagic {
        case 0xFEED_FACF: headerSize = 32 // MH_MAGIC_64
        case 0xFEED_FACE: headerSize = 28 // MH_MAGIC
        default: return nil
        }

        let ncmds = Int(readUInt32LE(mhHeader, at: 16))
        let sizeofcmds = Int(readUInt32LE(mhHeader, at: 20))
        guard ncmds > 0, ncmds < 4096, sizeofcmds > 0, sizeofcmds <= 2 * 1024 * 1024 else { return nil }

        let (cmdsOffset, cmdsOverflow) = sliceOffset.addingReportingOverflow(headerSize)
        guard !cmdsOverflow, (try? handle.seek(toOffset: cmdsOffset)) != nil else { return nil }
        guard let cmds = try? handle.read(upToCount: sizeofcmds), cmds.count == sizeofcmds else { return nil }

        var cursor = 0
        var sigDataOff: UInt32 = 0
        var sigDataSize: UInt32 = 0
        for _ in 0..<ncmds {
            guard cursor + 8 <= cmds.count else { break }
            let cmd = readUInt32LE(cmds, at: cursor)
            let cmdSize = Int(readUInt32LE(cmds, at: cursor + 4))
            guard cmdSize >= 8, cursor + cmdSize <= cmds.count else { break }
            // LC_CODE_SIGNATURE = 0x1D
            if cmd == 0x1D, cmdSize >= 16 {
                sigDataOff = readUInt32LE(cmds, at: cursor + 8)
                sigDataSize = readUInt32LE(cmds, at: cursor + 12)
                break
            }
            cursor += cmdSize
        }

        guard sigDataSize >= 12, sigDataSize <= 4 * 1024 * 1024 else { return nil }
        let (sigOffset, sigOverflow) = sliceOffset.addingReportingOverflow(UInt64(sigDataOff))
        guard !sigOverflow, (try? handle.seek(toOffset: sigOffset)) != nil else { return nil }
        guard let sigBlob = try? handle.read(upToCount: Int(sigDataSize)), sigBlob.count >= 12 else { return nil }

        // CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0 (big-endian)
        guard readUInt32BE(sigBlob, at: 0) == 0xFADE_0CC0 else { return nil }
        let blobCount = Int(readUInt32BE(sigBlob, at: 8))
        for index in 0..<min(blobCount, 64) {
            let entryOffset = 12 + index * 8
            guard entryOffset + 8 <= sigBlob.count else { break }
            let blobOffset = Int(readUInt32BE(sigBlob, at: entryOffset + 4))
            guard blobOffset >= 0, blobOffset + 8 <= sigBlob.count else { continue }
            let blobMagic = readUInt32BE(sigBlob, at: blobOffset)
            let blobLength = Int(readUInt32BE(sigBlob, at: blobOffset + 4))
            // CSMAGIC_EMBEDDED_ENTITLEMENTS = 0xFADE7171
            if blobMagic == 0xFADE_7171, blobLength > 8, blobOffset + blobLength <= sigBlob.count {
                return sigBlob.subdata(in: (blobOffset + 8)..<(blobOffset + blobLength))
            }
        }
        return nil
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, at: offset))
        let lo = UInt64(readUInt32BE(data, at: offset + 4))
        return (hi << 32) | lo
    }
}
