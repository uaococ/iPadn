import CryptoKit
import Foundation
import Network
import Security
import UIKit
import ZIPFoundation

// Swift side of NativeInstall (Rust + idevice). It reaches this device's own
// installation service, the one desktop tools use over USB, either directly
// over Wi-Fi / Personal Hotspot with a classic lockdown pairing file
// (`::ffff:<en0|bridge100_ipv4>:62078`, no loopback) or through an external
// loopback tool (10.7.0.1) with a remote pairing file; direct is tried first
// and transport failures fall back to the loopback. Unlike an install link,
// the system keeps the package's App Store purchase record and replaces an App Store copy in place.
// Symbols are resolved at runtime: simulator builds and builds made without
// scripts/build_native_install.sh report the feature unavailable.
enum NativeInstaller {
    /// What the system has installed for one bundle ID.
    struct InstalledApp: Codable, Equatable {
        var installed = false
        var bundleID: String?
        var name: String?
        var version: String?
        var build: String?
        var signer: String?
        var placeholder: Bool?
        var demoted: Bool?
        var storeItemID: String?
        var storeVersionID: String?
        var hasPurchaseRecord: Bool?
        /// Installed from an install link, which the App Store does not recognise.
        var manifestInstall: Bool?
        private enum CodingKeys: String, CodingKey {
            case installed, version, build, signer, placeholder, demoted, name
            case bundleID = "bundle_id"
            case storeItemID = "store_item_id", storeVersionID = "store_version_id"
            case hasPurchaseRecord = "has_purchase_record", manifestInstall = "manifest_install"
        }
        /// The App Store can show "Open" and offer updates for this copy.
        var recognisedByAppStore: Bool { installed && storeItemID != nil && hasPurchaseRecord == true && manifestInstall != true }
        /// Installed with "Block App Store Updates".
        var updatesBlocked: Bool { storeVersionID == String(NativeInstaller.blockedVersionID) }
    }
    struct Outcome: Equatable {
        let upgraded: Bool
        let after: InstalledApp?
        var fallback: String? = nil
    }
    struct UninstallFailure: Codable, Equatable, Sendable {
        let bundleID: String
        let message: String
        private enum CodingKeys: String, CodingKey {
            case bundleID = "bundle_id", message
        }
    }
    struct UninstallOutcome: Equatable, Sendable {
        let removed: [String]
        let failed: [UninstallFailure]
    }
    enum Phase: Equatable {
        case connecting
        case uploading(Double)
        case installing(Double)

        var isCancellable: Bool {
            switch self {
            case .connecting, .uploading: return true
            case .installing: return false
            }
        }
    }
    /// Structured details extracted from an `IXErrorDomain Code=46` coordinator conflict.
    struct Code46Conflict: Equatable, Sendable {
        enum Creator: Equatable, Sendable {
            case appStore
            case mobileBackup
            case testFlight
            case other(String)
            case unknown
        }
        let creator: Creator
        let installed: Bool?
        let placeholder: Bool?
        let demoted: Bool?

        /// True whenever uninstalling to clear the conflict could remove preserved user data.
        /// Note: iOS can also temporarily report `IsPlaceholder=true, IsDemotedApp=false`
        /// during an in-progress App Store update of an already-installed app, so any
        /// non-fresh-install state is conservatively treated as potentially destructive.
        var mayEraseUserData: Bool {
            if installed == false { return false }
            return true
        }
    }

    /// Parses `IXErrorDomain Code=46` details (creator + pre-install state) so the UI
    /// can show targeted recovery actions instead of generic guidance.
    static func parseCode46Conflict(stage: String, detail: String) -> Code46Conflict? {
        guard stage == "install" else { return nil }
        let lowered = detail.lowercased()
        guard lowered.contains("coordinated app install already exists")
                || (lowered.contains("ixerrordomain") && lowered.contains("code=46")) else {
            return nil
        }
        let creator: Code46Conflict.Creator = {
            if let range = detail.range(of: #"\(creator\s+([^)\]]+)\)"#, options: [.regularExpression, .caseInsensitive]) {
                let matched = String(detail[range])
                let inner = matched
                    .replacingOccurrences(of: #"(?i)^\(creator\s+"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"\)$"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let norm = inner.lowercased()
                if norm.contains("app store") || norm.contains("appstored") {
                    return .appStore
                }
                if norm.contains("mobilebackup") || norm.contains("backup") {
                    return .mobileBackup
                }
                if norm.contains("testflight") {
                    return .testFlight
                }
                if !inner.isEmpty {
                    return .other(inner)
                }
            }
            return .unknown
        }()

        var installed: Bool?
        var placeholder: Bool?
        var demoted: Bool?
        if let range = detail.range(
            of: #"before:\s*installed=(true|false)\s+placeholder=(true|false)\s+demoted=(true|false)"#,
            options: [.regularExpression, .caseInsensitive]
        ) {
            let chunk = String(detail[range]).lowercased()
            installed = chunk.contains("installed=true")
            placeholder = chunk.contains("placeholder=true")
            demoted = chunk.contains("demoted=true")
        }
        return Code46Conflict(creator: creator, installed: installed, placeholder: placeholder, demoted: demoted)
    }

    /// A failure with the step it happened in, so the message can say what to fix.
    struct Failure: LocalizedError, Equatable {
        let stage: String
        let detail: String
        var bundleID: String? = nil
        /// Which channel failed, when the router knows it, so the message
        /// does not blame the loopback for a direct failure (or vice versa).
        var route: TransportRoute? = nil
        var code46Conflict: Code46Conflict? { NativeInstaller.parseCode46Conflict(stage: stage, detail: detail) }
        var errorDescription: String? { NativeInstaller.message(stage: stage, detail: detail, bundleID: bundleID, route: route) }
    }

    /// This device, as seen through the loopback VPN.
    static let deviceAddress = "10.7.0.1"
    /// Where the system listens when discovery finds nothing.
    static let fallbackPort: UInt16 = 49152
    /// Classic lockdownd port reached over IPv4-mapped IPv6
    /// (`::ffff:<en0|bridge100_ipv4>:62078`) for loopback-free direct.
    static let lockdownPort: UInt16 = 62078

    enum PairingKind: String, Equatable, Sendable {
        /// CoreDevice RPPairing file (`public_key`/`private_key`/`identifier`),
        /// used over the external `10.7.0.1` loopback on iOS 17.4+.
        case remote
        /// Classic lockdown pair record (`HostCertificate`/`HostPrivateKey`),
        /// used over Wi-Fi / Personal Hotspot direct (`::ffff:<ipv4>:62078`).
        case classic
    }

    struct DirectLockdownTarget: Equatable, Sendable {
        let interfaceName: String
        let ipv4: String
        /// Dial a probe proved (false plain, true lo0-bound); nil when
        /// no probe ran, so the session dials plain x3 then bound x1.
        var boundLoopback: Bool? = nil
        var isHotspot: Bool { interfaceName == "bridge100" }
    }

    enum TransportRoute: Equatable, Sendable {
        case classicDirect(hostIPv4: String, isHotspot: Bool = false, boundLoopback: Bool? = nil)
        case rsdLoopback

        var isDirect: Bool {
            if case .classicDirect = self { return true }
            return false
        }
    }
    /// Native installation requires iOS / iPadOS 17.4+ in this fork, for
    /// both channels: the loopback uses Apple's CoreDevice / RPPairing
    /// tunnel (introduced in 17.4), and the classic lockdown direct channel
    /// keeps the same floor instead of extending to older systems.
    static let minimumSystemVersion = OperatingSystemVersion(majorVersion: 17, minorVersion: 4, patchVersion: 0)

    static func isSystemVersionSupported(_ version: OperatingSystemVersion) -> Bool {
        if version.majorVersion != minimumSystemVersion.majorVersion {
            return version.majorVersion > minimumSystemVersion.majorVersion
        }
        if version.minorVersion != minimumSystemVersion.minorVersion {
            return version.minorVersion > minimumSystemVersion.minorVersion
        }
        return version.patchVersion >= minimumSystemVersion.patchVersion
    }

    static var isSystemVersionSupported: Bool {
        isSystemVersionSupported(ProcessInfo.processInfo.operatingSystemVersion)
    }

    private typealias ProgressFunction = @convention(c) (UnsafeMutableRawPointer?, Int32, UInt64, UInt64) -> Void
    private typealias InstallFunction = @convention(c) (UnsafePointer<CChar>, ProgressFunction?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?
    private typealias LookupFunction = @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias CancelFunction = @convention(c) () -> Void
    private typealias FreeFunction = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    private typealias EventFunction = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void
    private typealias PairFunction = @convention(c) (UnsafePointer<CChar>, EventFunction?, UnsafeMutableRawPointer?) -> UnsafeMutablePointer<CChar>?

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = dlopen(nil, RTLD_NOW), let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }
    private static let installFunction = symbol("iPadnNativeInstall", as: InstallFunction.self)
    private static let lookupFunction = symbol("iPadnNativeLookup", as: LookupFunction.self)
    private static let cancelFunction = symbol("iPadnNativeCancel", as: CancelFunction.self)
    private static let freeFunction = symbol("iPadnNativeFree", as: FreeFunction.self)
    private static let pairFunction = symbol("iPadnNativePair", as: PairFunction.self)
    private static let pairCancelFunction = symbol("iPadnNativePairCancel", as: CancelFunction.self)
    private static let listFunction = symbol("iPadnNativeList", as: LookupFunction.self)
    private static let uninstallFunction = symbol("iPadnNativeUninstall", as: LookupFunction.self)
    private static let verifyClassicSessionFunction = symbol("iPadnNativeVerifyClassicSession", as: LookupFunction.self)

    /// This build can list the apps installed on the device.
    static var listingIsAvailable: Bool { isAvailable && listFunction != nil }
    static var uninstallIsAvailable: Bool { isAvailable && uninstallFunction != nil }

    /// This build can create a pairing file on the device.
    static var pairingIsAvailable: Bool { isAvailable && pairFunction != nil && pairCancelFunction != nil }

    /// This build can create a pairing file on the device (iOS 27+).
    static var supportsOnDevicePairing: Bool {
        if #available(iOS 27.0, *) { return pairingIsAvailable }
        return false
    }

    static var isAvailable: Bool {
        installFunction != nil && lookupFunction != nil && cancelFunction != nil && freeFunction != nil
    }

    // MARK: Pairing file

    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LocalResources.isPreview ? "NativeInstallPreview" : "NativeInstall", isDirectory: true)
    }
    static var pairingFileURL: URL { directory.appendingPathComponent("pairing.plist") }
    static var classicPairingFileURL: URL { directory.appendingPathComponent("classic-pairing.plist") }

    enum PairingFileFormat: Equatable {
        case remotePairing
        case classicLockdown
    }

    /// Format of whatever sits at the legacy `pairing.plist` slot, cached by
    /// modification date + size: the slot normally holds the remote pairing,
    /// but a classic record left there (older layout) is read as classic.
    private static let pairingFormatLock = NSLock()
    private static var pairingFormatCache: (modified: Date?, size: Int, format: PairingFileFormat?)?
    private static var legacySlotFormat: PairingFileFormat? {
        let url = pairingFileURL
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let modified = attributes[.modificationDate] as? Date
        let size = (attributes[.size] as? NSNumber)?.intValue ?? -1
        pairingFormatLock.lock()
        if let cache = pairingFormatCache, cache.modified == modified, cache.size == size {
            pairingFormatLock.unlock()
            return cache.format
        }
        pairingFormatLock.unlock()
        let format = (try? Data(contentsOf: url)).flatMap { detectPairingFileFormat($0) }
        pairingFormatLock.lock()
        pairingFormatCache = (modified, size, format)
        pairingFormatLock.unlock()
        return format
    }
    private static func invalidatePairingFormatCache() {
        pairingFormatLock.lock()
        pairingFormatCache = nil
        pairingFormatLock.unlock()
    }

    /// Where the classic pairing is read from: its own slot, or the legacy
    /// `pairing.plist` slot when that is where a classic record sits.
    private static var resolvedClassicPairingFileURL: URL {
        if FileManager.default.fileExists(atPath: classicPairingFileURL.path) {
            return classicPairingFileURL
        }
        return pairingFileURL
    }
    static var hasRemotePairingFile: Bool {
        FileManager.default.fileExists(atPath: pairingFileURL.path)
            && legacySlotFormat != .classicLockdown
    }
    static var hasClassicPairingFile: Bool {
        FileManager.default.fileExists(atPath: classicPairingFileURL.path)
            || legacySlotFormat == .classicLockdown
    }
    static var hasPairingFile: Bool { hasRemotePairingFile || hasClassicPairingFile }

    static func hasPairingFile(of kind: PairingKind) -> Bool {
        switch kind {
        case .remote: return hasRemotePairingFile
        case .classic: return hasClassicPairingFile
        }
    }

    /// Why a stored/imported pairing file cannot be used, in words
    /// for the row's persistent reason line (BariStore honest states).
    enum PairingValidation: Equatable, Sendable {
        case valid
        case invalid(String)
    }

    private static func pemDecoded(_ data: Data) -> Data? {
        guard let text = String(data: data, encoding: .utf8),
              text.contains("-----BEGIN") else { return data }
        let body = text.components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") && !$0.contains(":") }
            .joined()
        return Data(base64Encoded: body)
    }

    private static func certificate(_ data: Data) -> SecCertificate? {
        guard let der = pemDecoded(data) else { return nil }
        return SecCertificateCreateWithData(nil, der as CFData)
    }

    /// Validity window parsed from the certificate DER itself
    /// (iOS has no SecCertificateCopyValues): Certificate SEQ ->
    /// TBSCertificate SEQ -> [0] version? serial, signature, issuer,
    /// validity SEQ { notBefore, notAfter } (UTCTime/GeneralizedTime).
    private static func certificateValidity(_ data: Data) -> (Date, Date)? {
        guard let der = pemDecoded(data) else { return nil }
        let bytes = [UInt8](der)
        func readLength(_ i: inout Int) -> Int? {
            guard i < bytes.count else { return nil }
            let first = Int(bytes[i]); i += 1
            if first < 0x80 { return first }
            let count = first & 0x7f
            guard count > 0, count <= 4, i + count <= bytes.count else { return nil }
            var value = 0
            for _ in 0..<count { value = (value << 8) | Int(bytes[i]); i += 1 }
            return value
        }
        func element(_ i: inout Int) -> (tag: UInt8, content: Range<Int>)? {
            guard i < bytes.count else { return nil }
            let tag = bytes[i]; i += 1
            guard let length = readLength(&i), i + length <= bytes.count else { return nil }
            let range = i..<(i + length); i += length
            return (tag, range)
        }
        func time(_ range: Range<Int>, generalized: Bool) -> Date? {
            guard let text = String(bytes: bytes[range], encoding: .ascii) else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = generalized ? "yyyyMMddHHmmss'Z'" : "yyMMddHHmmss'Z'"
            return formatter.date(from: text)
        }
        var i = 0
        guard let cert = element(&i), cert.tag == 0x30 else { return nil }
        i = cert.content.lowerBound
        guard let tbs = element(&i), tbs.tag == 0x30 else { return nil }
        i = tbs.content.lowerBound
        var field = element(&i)
        if field?.tag == 0xa0 { field = element(&i) }  // version
        guard field != nil, element(&i) != nil, element(&i) != nil,
              let validity = element(&i), validity.tag == 0x30 else { return nil }
        i = validity.content.lowerBound
        guard let before = element(&i), let after = element(&i),
              let start = time(before.content, generalized: before.tag == 0x18),
              let end = time(after.content, generalized: after.tag == 0x18)
        else { return nil }
        return (start, end)
    }

    /// Real private-key parse: RSA/EC, PKCS#1/PKCS#8/SEC1, PEM or DER.
    /// Returns the public key's external form for matching the host cert.
    private static func privateKeyPublicForm(_ data: Data) -> Data? {
        guard var der = pemDecoded(data) else { return nil }
        // PKCS#8 wraps the inner key; SecKey wants the inner form for
        // some types, so try as-is first, then unwrapped candidates.
        var candidates = [der]
        if let inner = pkcs8InnerKey(der) { candidates.append(inner) }
        der = candidates[0]
        _ = der
        for candidate in candidates {
            for type in [kSecAttrKeyTypeRSA, kSecAttrKeyTypeECSECPrimeRandom] {
                let attrs: [String: Any] = [
                    kSecAttrKeyType as String: type,
                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                ]
                var error: Unmanaged<CFError>?
                guard let key = SecKeyCreateWithData(candidate as CFData, attrs as CFDictionary, &error),
                      let pub = SecKeyCopyPublicKey(key),
                      let form = SecKeyCopyExternalRepresentation(pub, &error) as Data?
                else { continue }
                return form
            }
        }
        return nil
    }

    /// Minimal DER walk: PKCS#8 PrivateKeyInfo ::= SEQUENCE { version,
    /// algorithm, OCTET STRING privateKey } -> inner OCTET STRING bytes.
    private static func pkcs8InnerKey(_ der: Data) -> Data? {
        let bytes = [UInt8](der)
        func readLength(_ i: inout Int) -> Int? {
            guard i < bytes.count else { return nil }
            let first = Int(bytes[i]); i += 1
            if first < 0x80 { return first }
            let count = first & 0x7f
            guard count > 0, count <= 4, i + count <= bytes.count else { return nil }
            var value = 0
            for _ in 0..<count { value = (value << 8) | Int(bytes[i]); i += 1 }
            return value
        }
        func element(_ i: inout Int) -> (tag: UInt8, content: Range<Int>)? {
            guard i < bytes.count else { return nil }
            let tag = bytes[i]; i += 1
            guard let length = readLength(&i), i + length <= bytes.count else { return nil }
            let range = i..<(i + length); i += length
            return (tag, range)
        }
        var i = 0
        guard let outer = element(&i), outer.tag == 0x30 else { return nil }
        i = outer.content.lowerBound
        guard element(&i) != nil, element(&i) != nil,
              let octet = element(&i), octet.tag == 0x04 else { return nil }
        return Data(bytes[octet.content])
    }

    /// Classic record true validation (BariStore identity.py): six
    /// required fields, RootPrivateKey/WiFiMACAddress optional,
    /// HostID/SystemBUID opaque non-empty strings (no UUID format
    /// demand), certificates and host key really parsed, validity
    /// window checked, host cert/key match checked.
    static func validateClassicPairing(_ plist: [String: Any]) -> PairingValidation {
        let dataKeys = ["HostCertificate", "HostPrivateKey", "RootCertificate", "DeviceCertificate"]
        let textKeys = ["HostID", "SystemBUID"]
        for key in dataKeys + textKeys {
            if plist[key] == nil {
                return .invalid(AppText.text("经典配对文件缺少") + " " + key + AppText.text("，请重新从电脑导出完整的配对记录。"))
            }
        }
        for key in dataKeys {
            guard let value = plist[key] as? Data, !value.isEmpty else {
                return .invalid(AppText.text("经典配对文件的") + " " + key + " " + AppText.text("无法使用，请重新从电脑导出。"))
            }
        }
        for key in textKeys {
            guard let value = plist[key] as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .invalid(AppText.text("经典配对文件的") + " " + key + " " + AppText.text("无法使用，请重新从电脑导出。"))
            }
        }
        if let rootKey = plist["RootPrivateKey"], !(rootKey is NSNull) {
            guard let value = rootKey as? Data, !value.isEmpty, privateKeyPublicForm(value) != nil else {
                return .invalid(AppText.text("经典配对文件的 RootPrivateKey 无法使用，请重新从电脑导出。"))
            }
        }
        if let mac = plist["WiFiMACAddress"], !(mac is NSNull), !(mac is String) {
            return .invalid(AppText.text("经典配对文件的 WiFiMACAddress 无法使用，请重新从电脑导出。"))
        }
        let now = Date()
        var hostCert: SecCertificate?
        for key in ["HostCertificate", "RootCertificate", "DeviceCertificate"] {
            guard let cert = certificate(plist[key] as! Data) else {
                return .invalid(AppText.text("经典配对文件的") + " " + key + " " + AppText.text("无法使用，请重新从电脑导出。"))
            }
            if key == "HostCertificate" { hostCert = cert }
            guard let (before, after) = certificateValidity(plist[key] as! Data) else {
                return .invalid(AppText.text("经典配对文件的") + " " + key + " " + AppText.text("无法使用，请重新从电脑导出。"))
            }
            if now < before || now > after {
                return .invalid(AppText.text("经典配对文件的") + " " + key + " " + AppText.text("已过期，请重新从电脑导出。"))
            }
        }
        guard let keyForm = privateKeyPublicForm(plist["HostPrivateKey"] as! Data) else {
            return .invalid(AppText.text("经典配对文件的 HostPrivateKey 无法使用，请重新从电脑导出。"))
        }
        if let hostCert, let certKey = SecCertificateCopyKey(hostCert) {
            var error: Unmanaged<CFError>?
            if let certForm = SecKeyCopyExternalRepresentation(certKey, &error) as Data?,
               certForm != keyForm {
                return .invalid(AppText.text("经典配对文件的 HostCertificate 与 HostPrivateKey 不匹配，请重新从电脑导出。"))
            }
        }
        return .valid
    }

    /// Remote record true validation (BariStore identity.py).
    static func validateRemotePairing(_ plist: [String: Any]) -> PairingValidation {
        let classicKeys = ["HostCertificate", "HostPrivateKey", "RootCertificate", "DeviceCertificate", "SystemBUID"]
        if plist["private_key"] == nil, classicKeys.contains(where: { plist[$0] != nil }) {
            return .invalid(AppText.text("这是经典配对文件，不是远程配对文件。"))
        }
        for key in ["private_key", "identifier"] {
            if plist[key] == nil {
                return .invalid(AppText.text("远程配对文件缺少") + " " + key + "。")
            }
        }
        guard let seed = plist["private_key"] as? Data, seed.count == 32 else {
            return .invalid(AppText.text("远程配对文件的 private_key 无法使用。"))
        }
        guard let identifier = plist["identifier"] as? String,
              !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalid(AppText.text("远程配对文件的 identifier 无法使用。"))
        }
        if let alt = plist["alt_irk"], !(alt is NSNull) {
            guard let value = alt as? Data, value.count == 16 else {
                return .invalid(AppText.text("远程配对文件的 alt_irk 无法使用。"))
            }
        }
        if let pub = plist["public_key"], !(pub is NSNull) {
            guard let value = pub as? Data,
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
                  value == key.publicKey.rawRepresentation else {
                return .invalid(AppText.text("远程配对文件的 public_key 与 private_key 不匹配。"))
            }
        }
        return .valid
    }

    /// Stored file's validation verdict for the honest row state:
    /// nil when no file is stored for that kind.
    static func storedPairingValidation(_ kind: PairingKind) -> PairingValidation? {
        let url: URL
        switch kind {
        case .classic:
            guard hasClassicPairingFile else { return nil }
            url = resolvedClassicPairingFileURL
        case .remote:
            guard hasRemotePairingFile else { return nil }
            url = pairingFileURL
        }
        guard let data = try? Data(contentsOf: url), data.count <= 64 * 1024,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else {
            return .invalid(kind == .classic
                ? AppText.text("这不是有效的经典配对文件，请重新从电脑导出完整的配对记录。")
                : AppText.text("这不是有效的远程配对文件。"))
        }
        return kind == .classic ? validateClassicPairing(plist) : validateRemotePairing(plist)
    }

    /// Detects whether `data` is a Remote Pairing (`RPPairing`) file or a
    /// classic Lockdown pairing file (`HostCertificate` / `HostPrivateKey`).
    static func detectPairingFileFormat(_ data: Data) -> PairingFileFormat? {
        guard data.count <= 64 * 1024,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        if validateRemotePairing(plist) == .valid { return .remotePairing }
        if validateClassicPairing(plist) == .valid { return .classicLockdown }
        return nil
    }

    /// Validates either pairing kind and reports which one it is, so the
    /// import lands in that kind's own slot; the two coexist.
    @discardableResult
    static func validatePairingFile(_ data: Data, expectedKind: PairingKind? = nil) throws -> PairingKind {
        guard data.count <= 64 * 1024,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw ToolError.message(AppText.text("这不是有效的配对文件。"))
        }
        let looksClassic = ["HostCertificate", "HostPrivateKey", "RootCertificate", "DeviceCertificate", "SystemBUID"]
            .contains { plist[$0] != nil }
        let kind: PairingKind = expectedKind ?? (looksClassic ? .classic : .remote)
        // A file picked for one row that is plainly the other kind is
        // refused with that reason, never silently filed elsewhere.
        if kind == .remote, looksClassic, plist["private_key"] == nil {
            throw ToolError.message(AppText.text("这是经典配对文件，不是远程配对文件。"))
        }
        if kind == .classic, !looksClassic, plist["private_key"] != nil {
            throw ToolError.message(AppText.text("这是远程配对文件，不是经典配对文件。"))
        }
        let verdict = kind == .classic ? validateClassicPairing(plist) : validateRemotePairing(plist)
        if case .invalid(let reason) = verdict {
            throw ToolError.message(reason)
        }
        return kind
    }

    @discardableResult
    static func importPairingFile(_ data: Data, expectedKind: PairingKind? = nil) throws -> PairingKind {
        let kind = try validatePairingFile(data, expectedKind: expectedKind)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A classic record sitting in the legacy remote slot is moved to its
        // own slot first, so importing a remote pairing never destroys it.
        if kind == .remote, legacySlotFormat == .classicLockdown,
           !FileManager.default.fileExists(atPath: classicPairingFileURL.path),
           let legacy = try? Data(contentsOf: pairingFileURL) {
            try writePairingFile(legacy, to: classicPairingFileURL)
        }
        try writePairingFile(data, to: kind == .classic ? classicPairingFileURL : pairingFileURL)
        // Clean up a classic record left in the legacy remote slot.
        if kind == .classic, legacySlotFormat == .classicLockdown {
            try? FileManager.default.removeItem(at: pairingFileURL)
        }
        invalidatePairingFormatCache()
        return kind
    }

    private static func writePairingFile(_ data: Data, to url: URL) throws {
        // The file is a credential for this device: keep it out of backups
        // and unreadable while the device is locked.
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var target = url
        try? target.setResourceValues(values)
    }

    /// Imports pairing file(s) placed in iPadn's folder in the Files app
    /// (copied there from a computer or another app). Every valid one is
    /// imported into its kind's slot and removed from that folder, so a
    /// classic and a remote pairing dropped in together both land.
    /// Returns whether any was found.
    @discardableResult
    static func importPairingFileFromDocuments() throws -> Bool {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: documents.path)) ?? []
        let candidates = names.filter {
            let ext = ($0 as NSString).pathExtension.lowercased()
            return ["plist", "rppairing", "mobiledevicepairing", "pairing"].contains(ext)
        }.sorted()
        var imported = false
        var rejected: Error?
        for name in candidates {
            let url = documents.appendingPathComponent(name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1024,
                  let data = try? Data(contentsOf: url) else { continue }
            do {
                try importPairingFile(data)
                try? FileManager.default.removeItem(at: url)
                imported = true
            } catch { rejected = rejected ?? error }
        }
        if !imported, let rejected { throw rejected }
        return imported
    }

    /// Removes one kind's pairing file, or both when `kind` is nil.
    static func removePairingFile(_ kind: PairingKind? = nil) throws {
        switch kind {
        case .remote:
            if hasRemotePairingFile { try FileManager.default.removeItem(at: pairingFileURL) }
        case .classic:
            if FileManager.default.fileExists(atPath: classicPairingFileURL.path) {
                try FileManager.default.removeItem(at: classicPairingFileURL)
            }
            if legacySlotFormat == .classicLockdown {
                try FileManager.default.removeItem(at: pairingFileURL)
            }
        case nil:
            if FileManager.default.fileExists(atPath: pairingFileURL.path) {
                try FileManager.default.removeItem(at: pairingFileURL)
            }
            if FileManager.default.fileExists(atPath: classicPairingFileURL.path) {
                try FileManager.default.removeItem(at: classicPairingFileURL)
            }
        }
        invalidatePairingFormatCache()
    }

    // MARK: Requests

    /// One operation at a time: the library keeps one cancellation flag.
    private static let gate = NSLock()
    private static var running = false
    private static var activeToken: UUID?
    private static var cancellingToken: UUID?
    private static var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    private static func tryAcquireGate() -> UUID? {
        gate.lock(); defer { gate.unlock() }
        guard !running else { return nil }
        let token = UUID()
        running = true
        activeToken = token
        cancellingToken = nil
        return token
    }

    private static func isCancellingActiveRun() -> Bool {
        gate.lock(); defer { gate.unlock() }
        return running && cancellingToken != nil && cancellingToken == activeToken
    }

    private static func acquireGate(waitForCancelled: Bool = false) async throws -> UUID {
        try Task.checkCancellation()
        if let token = tryAcquireGate() { return token }
        if waitForCancelled && isCancellingActiveRun() {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                try Task.checkCancellation()
                if let token = tryAcquireGate() { return token }
                guard isCancellingActiveRun() else { break }
                let waiterID = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        gate.lock()
                        if !running {
                            gate.unlock()
                            continuation.resume()
                        } else {
                            waiters.append((waiterID, continuation))
                            gate.unlock()
                            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                                wakeWaiter(id: waiterID)
                            }
                        }
                    }
                } onCancel: {
                    wakeWaiter(id: waiterID)
                }
            }
            try Task.checkCancellation()
            if let token = tryAcquireGate() { return token }
        }
        throw ToolError.message(AppText.text("另一个安装正在进行，请稍候。"))
    }

    private static func wakeWaiter(id: UUID) {
        gate.lock()
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { gate.unlock(); return }
        let entry = waiters.remove(at: index)
        gate.unlock()
        entry.continuation.resume()
    }

    private static func end(token: UUID) {
        gate.lock()
        guard activeToken == token else { gate.unlock(); return }
        running = false
        activeToken = nil
        cancellingToken = nil
        let pending = waiters
        waiters.removeAll()
        gate.unlock()
        for entry in pending { entry.continuation.resume() }
    }

    private static func cancelIfActive(_ token: UUID) {
        gate.lock()
        let matches = running && activeToken == token
        if matches { cancellingToken = token }
        gate.unlock()
        if matches { cancelFunction?() }
    }

    /// The App Store compares this version ID in the installed purchase record
    /// with the newest release; one above every real ID reads as up to date.
    static let blockedVersionID = 2_000_000_000

    /// The package's purchase record with the version ID raised, for the
    /// system to keep instead of the package's own (issue #46). nil when the
    /// package has none.
    static func blockedMetadata(of package: URL) throws -> Data? {
        let limit = 4 * 1024 * 1024
        let archive = try Archive(url: package, accessMode: .read)
        guard let entry = archive["iTunesMetadata.plist"],
              entry.type == .file,
              entry.uncompressedSize < UInt64(limit) else { return nil }
        var data = Data()
        data.reserveCapacity(Int(entry.uncompressedSize))
        _ = try archive.extract(entry) { chunk in
            guard data.count + chunk.count <= limit else {
                throw ToolError.message(AppText.text("安装包元数据异常过大"))
            }
            data.append(chunk)
        }
        guard var record = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        record["softwareVersionExternalIdentifier"] = blockedVersionID
        return try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
    }

    private static func request(bundleID: String, package: URL?, route: TransportRoute, port: UInt16,
                                metadata: Data? = nil, extra: [String: Any] = [:]) throws -> String {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        guard !bundleID.isEmpty else { throw ToolError.message(AppText.text("安装包信息不完整，无法安装。")) }
        var body: [String: Any]
        switch route {
        case .classicDirect(let hostIPv4, _, let boundLoopback):
            guard hasClassicPairingFile else { throw ToolError.message(AppText.text("请先在安装方式中导入配对文件。")) }
            body = [
                "transport": "lockdown",
                "pairing_file": resolvedClassicPairingFileURL.path,
                "host": "::ffff:\(hostIPv4)",
                "port": Int(lockdownPort),
                "bundle_id": bundleID,
                "hostname": "iPadn"
            ]
            if let boundLoopback { body["bound_loopback"] = boundLoopback }
        case .rsdLoopback:
            guard hasRemotePairingFile else { throw ToolError.message(AppText.text("请先在安装方式中导入配对文件。")) }
            body = [
                "transport": "rsd",
                "pairing_file": pairingFileURL.path,
                "host": deviceAddress,
                "port": Int(port),
                "bundle_id": bundleID,
                "hostname": "iPadn"
            ]
        }
        if let package { body["ipa"] = package.path }
        if let metadata { body["metadata"] = metadata.base64EncodedString() }
        for (key, value) in extra { body[key] = value }
        return String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
    }

    private struct Reply: Decodable {
        let ok: Bool
        let stage: String?
        let message: String?
        let upgraded: Bool?
        let fallback: String?
        let app: InstalledApp?
        let after: InstalledApp?
        let apps: [InstalledApp]?
        let removed: [String]?
        let failed: [UninstallFailure]?
    }
    private static func decode(_ pointer: UnsafeMutablePointer<CChar>?) throws -> Reply {
        guard let pointer else { throw Failure(stage: "reply", detail: "no reply") }
        defer { freeFunction?(pointer) }
        return try parse(Data(String(cString: pointer).utf8))
    }
    private static func parse(_ data: Data) throws -> Reply {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            throw Failure(stage: "reply", detail: "unreadable reply")
        }
        if !reply.ok {
            if reply.stage == "cancelled" { throw CancellationError() }
            throw Failure(stage: reply.stage ?? "unknown", detail: reply.message ?? "")
        }
        return reply
    }
    private static let blockingStackSize = 4 * 1024 * 1024

    /// Runs blocking Rust/C tunnel FFI off the Swift cooperative thread pool
    /// (whose ~512 KB stack overflows inside userspace TCP tunnel setup).
    private static func runBlocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            thread.name = "iPadn.NativeInstaller"
            thread.qualityOfService = .userInitiated
            thread.stackSize = blockingStackSize
            thread.start()
        }
    }

    private static func shouldFallbackFromClassicDirect(_ error: Error) -> Bool {
        guard let failure = error as? Failure else { return false }
        return ["connect", "pairing", "pairing_file", "tunnel"].contains(failure.stage)
    }

    /// Dual-channel router: prefers classic lockdown direct
    /// (`::ffff:<en0|bridge100>:62078`, no loopback) when a classic pair
    /// record and a Wi-Fi (`en0`) or Personal Hotspot (`bridge100`) IPv4 are
    /// available, and falls back to the external `10.7.0.1` RSD loopback
    /// when the direct attempt fails while connecting or pairing and a
    /// remote pairing is present. Direct gets exactly one attempt; failures
    /// past pairing (upload, install, Code 46) never fall back, so an
    /// install is never silently repeated over the other channel. With no
    /// direct conditions the loopback is used directly; with neither, the
    /// error asks for Wi-Fi / Personal Hotspot or a remote pairing.
    private static func executeRouted<T>(work: (TransportRoute, UInt16) async throws -> T) async throws -> T {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        guard hasPairingFile else { throw ToolError.message(AppText.text("请先在安装方式中导入配对文件。")) }
        let canUseLoopback = hasRemotePairingFile

        if hasClassicPairingFile, let target = await probeClassicDirectLockdown() {
            let route = TransportRoute.classicDirect(hostIPv4: target.ipv4, isHotspot: target.isHotspot, boundLoopback: target.boundLoopback)
            do {
                return try await work(route, lockdownPort)
            } catch {
                if shouldFallbackFromClassicDirect(error) && canUseLoopback && !Task.isCancelled {
                    return try await runWithPortRetry { port in
                        try await work(.rsdLoopback, port)
                    }
                }
                if var failure = error as? Failure, failure.route == nil {
                    failure.route = route
                    throw failure
                }
                throw error
            }
        }

        if canUseLoopback {
            return try await runWithPortRetry { port in
                try await work(.rsdLoopback, port)
            }
        }

        throw Failure(stage: "classic_wifi", detail: "no en0 or bridge100 ipv4")
    }

    /// One lookup over one explicit route, for the connection diagnostic:
    /// verifies that channel alone, without routing or falling back.
    private static func lookupOnRoute(bundleID: String, route: TransportRoute) async throws -> InstalledApp {
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        do {
            let run = { (port: UInt16) async throws -> InstalledApp in
                try Task.checkCancellation()
                let body = try request(bundleID: bundleID, package: nil, route: route, port: port)
                return try await withTaskCancellationHandler {
                    try await runBlocking {
                        guard let lookupFunction else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
                        let reply = try decode(body.withCString { lookupFunction($0) })
                        guard let app = reply.app else { throw Failure(stage: "reply", detail: "missing app") }
                        return app
                    }
                } onCancel: {
                    cancelIfActive(token)
                }
            }
            if route.isDirect {
                return try await run(lockdownPort)
            }
            return try await runWithPortRetry(run)
        } catch {
            if var failure = error as? Failure, failure.route == nil {
                failure.route = route
                throw failure
            }
            throw error
        }
    }

    /// Reports what the system has installed for `bundleID`. Also the
    /// connection check: it goes through the direct channel or the loopback,
    /// the pairing and the tunnel.
    static func lookup(bundleID: String) async throws -> InstalledApp {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        do {
            return try await executeRouted { route, port in
                try Task.checkCancellation()
                let body = try request(bundleID: bundleID, package: nil, route: route, port: port)
                return try await withTaskCancellationHandler {
                    try await runBlocking {
                        guard let lookupFunction else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
                        let reply = try decode(body.withCString { lookupFunction($0) })
                        guard let app = reply.app else { throw Failure(stage: "reply", detail: "missing app") }
                        return app
                    }
                } onCancel: {
                    cancelIfActive(token)
                }
            }
        } catch {
            if let failure = error as? Failure {
            }
            throw error
        }
    }

    /// Every app the user installed on this device, read through the
    /// pairing channel (direct or loopback). Reads only;
    /// nothing changes. Restored from the original 2.4.2 listing
    /// (item 109): the 本机应用 page stays deleted, this only feeds
    /// the installed-state button labels.
    static func installedApps() async throws -> [InstalledApp] {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        do {
            return try await executeRouted { route, port in
                try Task.checkCancellation()
                let body = try request(bundleID: "*", package: nil, route: route, port: port)
                return try await withTaskCancellationHandler {
                    try await runBlocking {
                        guard let listFunction else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
                        let reply = try decode(body.withCString { listFunction($0) })
                        guard let apps = reply.apps else { throw Failure(stage: "reply", detail: "missing apps") }
                        return apps
                    }
                } onCancel: {
                    cancelIfActive(token)
                }
            }
        } catch {
            if let failure = error as? Failure {
            }
            throw error
        }
    }
    /// The parsed result of a list reply. Internal so tests can cover it.
    static func listResult(from data: Data) throws -> [InstalledApp] {
        guard let apps = try parse(data).apps else { throw Failure(stage: "reply", detail: "missing apps") }
        return apps
    }

    static func uninstallResult(from data: Data) throws -> UninstallOutcome {
        let reply = try parse(data)
        return UninstallOutcome(removed: reply.removed ?? [], failed: reply.failed ?? [])
    }

    /// Uninstalls one or more apps on this device through `installation_proxy`.
    /// Never permits uninstalling iPadn itself.
    static func uninstallApps(bundleIDs: [String]) async throws -> UninstallOutcome {
        guard uninstallIsAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生卸载组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let selfID = Bundle.main.bundleIdentifier?.lowercased()
        let filtered = Array(Set(bundleIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.lowercased() != selfID && $0.lowercased() != "app.local.ipadn" }))
            .sorted()
        guard !filtered.isEmpty else {
            throw ToolError.message(AppText.text("没有可卸载的应用（无法在应用内卸载 iPadn 自身）。"))
        }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        return try await executeRouted { route, port in
            try Task.checkCancellation()
            let body = try request(
                bundleID: filtered.first ?? "*",
                package: nil,
                route: route,
                port: port,
                extra: ["bundle_ids": filtered]
            )
            return try await withTaskCancellationHandler {
                try await runBlocking {
                    guard let uninstallFunction else { throw ToolError.message(AppText.text("当前版本不包含原生卸载组件。")) }
                    let reply = try decode(body.withCString { uninstallFunction($0) })
                    return UninstallOutcome(removed: reply.removed ?? [], failed: reply.failed ?? [])
                }
            } onCancel: {
                cancelIfActive(token)
            }
        }
    }

    private final class ProgressBox: @unchecked Sendable {
        let handler: @Sendable (Phase) -> Void
        init(_ handler: @escaping @Sendable (Phase) -> Void) { self.handler = handler }
    }

    private static func runWithPortRetry<T>(_ work: (UInt16) async throws -> T) async throws -> T {
        let resolved = await RemotePairingPort.resolveWithStatus()
        do {
            return try await work(resolved.port)
        } catch let failure as Failure where ["connect", "pairing", "tunnel"].contains(failure.stage) {
            RemotePairingPort.invalidateCache()
            guard resolved.fromCache, !Task.isCancelled else { throw failure }
            let fresh = await RemotePairingPort.resolve(forceRefresh: true)
            do {
                return try await work(fresh)
            } catch let retryFailure as Failure where ["connect", "pairing", "tunnel"].contains(retryFailure.stage) {
                RemotePairingPort.invalidateCache()
                throw retryFailure
            }
        }
    }

    /// Installs `package`, replacing an installed copy in place. The package
    /// stays on this device; it is handed to the system installer directly.
    static func install(package: URL, bundleID: String, blockUpdates: Bool = false,
                        progress: @escaping @Sendable (Phase) -> Void) async throws -> Outcome {
        guard isAvailable else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
        guard isSystemVersionSupported else { throw ToolError.message(AppText.text("原生安装需要 iOS 17.4 及以上系统。当前系统请改用「一键安装」或「本机证书」。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        var metadata: Data?
        if blockUpdates {
            guard let record = try blockedMetadata(of: package) else {
                throw ToolError.message(AppText.text("这个安装包没有购买记录，无法阻止 App Store 更新。"))
            }
            metadata = record
        }
        // Sending the package takes a while; keep running if the user leaves.
        final class BackgroundTokenBox: @unchecked Sendable {
            private let lock = NSLock()
            private var id: UIBackgroundTaskIdentifier = .invalid
            private var alreadyEnded = false
            func assign(_ value: UIBackgroundTaskIdentifier) {
                lock.lock()
                if alreadyEnded {
                    lock.unlock()
                    if value != .invalid {
                        if Thread.isMainThread {
                            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(value) }
                        } else {
                            DispatchQueue.main.async { MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(value) } }
                        }
                    }
                    return
                }
                id = value
                lock.unlock()
            }
            func endIfNeeded() {
                lock.lock()
                alreadyEnded = true
                let current = id
                id = .invalid
                lock.unlock()
                guard current != .invalid else { return }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(current) }
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(current) } }
                }
            }
        }
        let bgBox = BackgroundTokenBox()
        let startedID = await UIApplication.shared.beginBackgroundTask(withName: "iPadn native installation") {
            cancelIfActive(token)
            bgBox.endIfNeeded()
        }
        bgBox.assign(startedID)
        defer { bgBox.endIfNeeded() }
        do {
            let outcome = try await executeRouted { route, port in
                try Task.checkCancellation()
                let body = try request(bundleID: bundleID, package: package, route: route, port: port, metadata: metadata)
                return try await withTaskCancellationHandler {
                    try await runBlocking {
                        guard let installFunction else { throw ToolError.message(AppText.text("当前版本不包含原生安装组件。")) }
                        let box = Unmanaged.passRetained(ProgressBox(progress))
                        defer { box.release() }
                        let callback: ProgressFunction = { context, phase, done, total in
                            guard let context else { return }
                            let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
                            let handler = Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue().handler
                            switch phase {
                            case 1: handler(.uploading(fraction))
                            case 2: handler(.installing(fraction))
                            default: handler(.connecting)
                            }
                        }
                        let reply = try decode(body.withCString { installFunction($0, callback, box.toOpaque()) })
                        return Outcome(upgraded: reply.upgraded ?? false, after: reply.after, fallback: reply.fallback)
                    }
                } onCancel: {
                    cancelIfActive(token)
                }
            }
            return outcome
        } catch {
            if var failure = error as? Failure {
                failure.bundleID = bundleID
                throw failure
            }
            throw error
        }
    }

    /// Stops sending the package. An install the system already started continues.
    static func cancel() {
        gate.lock()
        let hasActive = running && activeToken != nil
        if hasActive { cancellingToken = activeToken }
        gate.unlock()
        cancelFunction?()
    }

    // MARK: On-device pairing

    enum PairingEvent: Equatable {
        /// Listening; advertise this port, service name and TXT record.
        case ready(port: Int, identifier: String, txt: [String: String])
        case connected
        case code(String)
    }
    private final class EventBox: @unchecked Sendable {
        let handler: @Sendable (PairingEvent) -> Void
        init(_ handler: @escaping @Sendable (PairingEvent) -> Void) { self.handler = handler }
    }
    /// Parses the ready event. Internal so tests can cover it.
    static func readyEvent(from data: Data) -> PairingEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = object["port"] as? Int, (1...65535).contains(port),
              let identifier = object["identifier"] as? String, !identifier.isEmpty,
              let txt = object["txt"] as? [String: String] else { return nil }
        return .ready(port: port, identifier: identifier, txt: txt)
    }
    /// The pairing file in a successful pair reply. Internal so tests can cover it.
    static func pairingFile(fromReply data: Data) throws -> Data {
        _ = try parse(data)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let encoded = object["pairing_file"] as? String, let file = Data(base64Encoded: encoded) else {
            throw Failure(stage: "reply", detail: "missing pairing file")
        }
        return file
    }

    /// Waits for the device to pair with iPadn and returns the new pairing
    /// file. Blocks until the user finishes in Settings, gives up or cancels.
    static func pair(name: String, events: @escaping @Sendable (PairingEvent) -> Void) async throws -> Data {
        guard pairingIsAvailable else { throw ToolError.message(AppText.text("当前版本不包含本机配对组件。")) }
        let token = try await acquireGate(waitForCancelled: true)
        defer { end(token: token) }
        let body = String(decoding: try JSONSerialization.data(withJSONObject: ["name": name]), as: UTF8.self)
        return try await withTaskCancellationHandler {
            try await runBlocking {
                guard let pairFunction, let freeFunction else { throw ToolError.message(AppText.text("当前版本不包含本机配对组件。")) }
                let box = Unmanaged.passRetained(EventBox(events))
                defer { box.release() }
                let callback: EventFunction = { context, kind, payload in
                    guard let context else { return }
                    let text = payload.map { String(cString: $0) } ?? ""
                    let handler = Unmanaged<EventBox>.fromOpaque(context).takeUnretainedValue().handler
                    switch kind {
                    case 0: if let event = NativeInstaller.readyEvent(from: Data(text.utf8)) { handler(event) }
                    case 1: handler(.connected)
                    case 2: handler(.code(text))
                    default: break
                    }
                }
                guard let reply = body.withCString({ pairFunction($0, callback, box.toOpaque()) }) else {
                    throw Failure(stage: "reply", detail: "no reply")
                }
                defer { freeFunction(reply) }
                return try pairingFile(fromReply: Data(String(cString: reply).utf8))
            }
        } onCancel: {
            cancelPairingIfActive(token)
        }
    }

    private static func cancelPairingIfActive(_ token: UUID) {
        gate.lock()
        let matches = running && activeToken == token
        if matches { cancellingToken = token }
        gate.unlock()
        if matches { pairCancelFunction?() }
    }

    static func cancelPairing() {
        gate.lock()
        let hasActive = running && activeToken != nil
        if hasActive { cancellingToken = activeToken }
        gate.unlock()
        pairCancelFunction?()
    }

    // MARK: Messages

    /// Recognizes proxy / VPN / loopback apps whose Network Extension gets killed by iOS
    /// mid-upgrade when overwriting the app over its own external `10.7.0.1` loopback.
    nonisolated static func isKnownLoopbackVPNApp(bundleID: String?, name: String? = nil) -> Bool {
        let bid = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let title = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let knownBundlePrefixes = [
            "com.nssurge.",
            "com.liguangming.shadowrocket",
            "ws.stash.",
            "com.ruikq.loon",
            "com.crossutility.quantumult",
            "com.egernapp.",
            "com.nebula.clashmi",
            "com.nebula.karing",
            "io.nekohasekai.sfa",
            "com.jkcoxson.localdevvpn",
            "com.sidestore.localdevvpn",
            "com.stossy11.stosvpn",
            "com.wireguard.ios",
            "com.metacubex.",
            "com.follow.clash",
            "com.west2online."
        ]
        if !bid.isEmpty {
            if knownBundlePrefixes.contains(where: { bid.hasPrefix($0) }) { return true }
            let bundleKeywords = [
                "shadowrocket", "quantumult", "localdevvpn", "stosvpn",
                "clashmi", "clashbox", "clashverge", "clash.meta", "mihomo",
                "sing-box", "singbox", "egern", "karing"
            ]
            if bundleKeywords.contains(where: { bid.contains($0) }) { return true }
        }

        if !title.isEmpty {
            // Avoid game false positives such as "Clash of Clans" / "Clash Royale".
            if title.contains("of clans") || title.contains("royale") { return false }
            let exactOrStrongKeywords = [
                "shadowrocket", "quantumult", "localdevvpn", "stosvpn",
                "clash mi", "clash -", "sing-box", "网络代理工具", "代理工具"
            ]
            if exactOrStrongKeywords.contains(where: { title.contains($0) }) { return true }
            let exactNames: Set<String> = ["surge", "surge 5", "surge 6", "stash", "loon", "egern", "karing", "clash", "wireguard"]
            if exactNames.contains(title) { return true }
        }
        return false
    }

    static func isPairingTransportFailure(_ detail: String) -> Bool {
        let lowered = detail.lowercased()
        let transportMarkers = [
            "timed out", "timeout", "eof", "broken pipe",
            "connection reset", "reset by peer", "connection refused",
            "connection closed", "connection aborted", "network is unreachable",
            "host is unreachable", "no route to host"
        ]
        return transportMarkers.contains { lowered.contains($0) }
    }

    static func message(stage: String, detail: String, bundleID: String? = nil, route: TransportRoute? = nil) -> String {
        let lowered = detail.lowercased()
        switch stage {
        case "classic_wifi":
            return AppText.text("免回环直连需要连接 Wi-Fi 或开启「个人热点」。请连接 Wi-Fi（无 Wi-Fi 时打开个人热点）后重试，或在「安装设置」中添加远程配对与本机回环。")
        case "connect" where route?.isDirect == true:
            return AppText.text("无法连接免回环直连通道。请确认已连接 Wi-Fi 或开启「个人热点」，并已允许 iPadn 访问「本地网络」，然后重试；也可添加远程配对改用 10.7.0.1 回环。")
        case "connect":
            if isCellularOnlyActive() {
                return AppText.text("当前正在使用蜂窝数据，系统会拦截 10.7.0.1 本机回环。无需开启飞行模式，先保持回环开启，再下拉控制中心临时关闭「蜂窝数据」即可继续原生安装，装完再打开蜂窝数据。")
            }
            return AppText.text("无法连接 10.7.0.1 本机回环。请先开启回环工具（如 Stash「设置 › 隧道」回环开关或 LocalDevVPN），并确保已连接 Wi-Fi；无 Wi-Fi 时可下完包后先开启回环，再临时关闭「蜂窝数据」安装（无需开飞行模式，不断电话与蓝牙）。")
        case "pairing_file":
            return AppText.text("无法读取当前配对凭证，请重新配对或重新导入。")
        case "pairing" where route?.isDirect == true && isPairingTransportFailure(detail):
            return AppText.text("免回环直连握手超时或连接被中断（经典配对凭证本身未必失效）。请确认已允许 iPadn 访问「本地网络」，保持 Wi-Fi 或个人热点开启后重试；也可添加远程配对改用 10.7.0.1 回环。")
        case "pairing" where isPairingTransportFailure(detail):
            return AppText.text("10.7.0.1 回环握手超时或连接被中断（配对凭证本身未失效，无需反复重新配对）。请确认已允许 iPadn 访问「本地网络」，并检查代理工具是否正确转发 10.7.0.1 回环流量，或改用 LocalDevVPN 后重试。")
        case "pairing" where lowered.contains("pair-verify") || lowered.contains("auth") || lowered.contains("srp"):
            return AppText.text("配对没有完成。请确认输入的配对码正确，然后重试。")
        case "pairing" where route?.isDirect == true:
            return AppText.text("系统没有接受当前经典配对凭证（常见于系统更新、修改锁屏密码或还原后）。请在电脑上重新导出经典配对文件并导入。")
        case "pairing":
            if supportsOnDevicePairing {
                return AppText.text("系统没有接受当前配对凭证（常见于系统更新、修改锁屏密码或还原后）。请点按「重新配对」在本机重新配对。")
            }
            return AppText.text("系统没有接受当前配对凭证（常见于系统更新、修改锁屏密码或还原后）。请在电脑上重新生成并导入。")
        case "tunnel":
            return AppText.text("已连接但无法建立安装通道。请确认设备已解锁，然后重试。")
        case "lookup":
            return AppText.text("无法读取设备上的应用信息，请重试。")
        case "listen", "accept":
            return AppText.text("无法开始配对，请确认已允许 iPadn 访问本地网络，然后重试。")
        case "timeout":
            return AppText.text("等待配对超时。请重新开始，并在 5 分钟内于「设置」中完成配对。")
        case "package":
            return AppText.text("无法读取安装包文件，请重新下载。")
        case "upload":
            if route?.isDirect == true && isPairingTransportFailure(detail) {
                return AppText.text("安装包传输中断，请保持 Wi-Fi 或个人热点开启后重试。")
            }
            if isKnownLoopbackVPNApp(bundleID: bundleID) && isPairingTransportFailure(detail) {
                return AppText.text("安装过程中 10.7.0.1 回环连接断开。若当前正通过此代理/VPN 应用提供回环，覆盖安装它自身时系统会先停止其网络扩展导致中断。请改用 LocalDevVPN 或其他回环工具后重试。")
            }
            return lowered.contains("nospace") || lowered.contains("no space") ? AppText.text("设备存储空间不足，无法安装。") : AppText.text("安装包传输中断，请保持 LocalDevVPN 连接后重试。")
        case "install":
            if let conflict = parseCode46Conflict(stage: stage, detail: detail) {
                switch conflict.creator {
                case .appStore:
                    return AppText.text("App Store 正在占用此应用的安装队列（Code 46），系统不允许其他通道同时安装。\n\n请按以下顺序处理：\n1. 点按下方「前往 App Store 查看」，取消正在等待或暂停的下载/更新（或等其完成），并检查「系统设置 › App › App Store › App 更新」是否已关闭；\n2. 若 App Store 与主屏幕均看不到进度，说明是 App Store 异常中断留下的残留队列，重启手机即可清空；\n3. 若无需保留该应用当前本地数据，也可以在下方选择清除冲突任务并重新安装。")
                case .mobileBackup:
                    return AppText.text("iCloud 云备份恢复正在占用此应用（Code 46），系统暂时锁定了该应用的安装通道。\n\n请前往「系统设置 › Apple 账户 › iCloud › iCloud 云备份」等待恢复完成或停止恢复后再试，或重启手机清空残留任务。")
                case .testFlight:
                    return AppText.text("官方 TestFlight 正在占用此应用的安装队列（Code 46）。请先打开官方 TestFlight 取消或等待该应用安装完成，或重启手机后再试。")
                case .other, .unknown:
                    return AppText.text("系统安装服务仍有此应用的未完成任务（Code 46），暂时无法重复发起。\n\n请按以下顺序排查：\n1. 打开 App Store 点右上角头像，检查此应用是否正处于等待/暂停更新队列（先取消或等其完成），并检查「系统设置 › App › App Store › App 更新」是否已关闭；\n2. 检查主屏幕或资源库是否有灰掉/带云朵的图标，并尝试重启手机清空系统安装队列；\n3. 若无需保留本地数据，也可在下方清除冲突任务后重试，或检查是否正通过该代理/VPN 应用自身提供 10.7.0.1 回环。")
                }
            }
            if isKnownLoopbackVPNApp(bundleID: bundleID) && isPairingTransportFailure(detail) {
                return AppText.text("安装过程中 10.7.0.1 回环连接断开。若当前正通过此代理/VPN 应用提供回环，覆盖安装它自身时系统会先停止其网络扩展导致中断。请改用 LocalDevVPN 或其他回环工具后重试。")
            }
            if lowered.contains("0xe8008015")
                || lowered.contains("0xe800801f")
                || lowered.contains("provisioning profile")
                || lowered.contains("beta profile") {
                return AppText.text("本机缺少该应用的有效描述文件（0xe8008015），系统无法验证签名。\n\n可对该包「解密导出」后用自签工具重签安装。")
            }
            if lowered.contains("applicationverificationfailed") || lowered.contains("verification") {
                // Apple's namespace also contains standalone apps like TestFlight.
                // Limit the system update advice to known built-in apps.
                if let id = bundleID?.lowercased(),
                   ["com.apple.music", "com.apple.mobilemail", "com.apple.mobilenotes",
                    "com.apple.mobilecal", "com.apple.maps", "com.apple.reminders",
                    "com.apple.weather", "com.apple.podcasts", "com.apple.stocks"].contains(id) {
                    return AppText.text("系统无法验证此内置应用。请从 App Store 恢复该应用，或在「设置」中检查系统更新。此版本可能与当前系统不兼容。")
                }
                return AppText.text("系统无法验证这个安装包。请确认它是用当前登录设备 App Store 的账号获取的，或重新下载。")
            }
            if lowered.contains("downgrade") { return AppText.text("设备上已安装更新的版本，系统不允许降级覆盖。") }
            if lowered.contains("notenoughspace") || lowered.contains("no space") { return AppText.text("设备存储空间不足，无法安装。") }
            return detail.isEmpty ? AppText.text("系统安装失败：未知错误")
                : AppText.text("系统安装失败：\(String(detail.prefix(160)))")
        default:
            return detail.isEmpty ? AppText.text("原生安装失败（\(stage)）")
                : AppText.text("原生安装失败（\(stage)）：\(String(detail.prefix(160)))")
        }
    }

    // MARK: Preflight Diagnostics

    struct ConnectionDiagnostic: Equatable, Sendable {
        enum Status: Equatable, Sendable {
            case ready(port: UInt16, discovered: Bool)
            case readyDirect(viaHotspot: Bool)
            case loopbackReadyNeedsPairing(port: UInt16, discovered: Bool)
            case loopbackUnreachable(port: UInt16, sawRemotePeersOnly: Bool)
            case directNeedsWiFi
            case directPairingInvalid
            case pairingInvalid
            case tunnelFailed
            case systemUnsupported
        }

        let status: Status
        let title: String
        let summary: String
        let advice: String

        var isHealthy: Bool {
            switch status {
            case .ready, .readyDirect: return true
            default: return false
            }
        }
    }

    private static let cachedPortLock = NSLock()
    private static var lastKnownLocalPort: UInt16?
    private static let persistedPortKey = "ipadn.nativeInstaller.remotedPort"
    private static let persistedBootTimeKey = "ipadn.nativeInstaller.remotedBootTime"

    /// Returns the kernel boot timestamp in seconds (`KERN_BOOTTIME`), stable across
    /// app relaunches within the same OS boot and automatically invalidated on reboot.
    private static func currentBootTimeSeconds() -> Int64? {
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        let rc = sysctl(&mib, UInt32(mib.count), &tv, &size, nil, 0)
        guard rc == 0, tv.tv_sec > 0 else { return nil }
        return Int64(tv.tv_sec)
    }

    static func rememberLocalPort(_ port: UInt16) {
        guard port > 0 else { return }
        cachedPortLock.lock()
        lastKnownLocalPort = port
        cachedPortLock.unlock()
        if port != fallbackPort, let bootTime = currentBootTimeSeconds() {
            let defaults = UserDefaults.standard
            defaults.set(Int(port), forKey: persistedPortKey)
            defaults.set(bootTime, forKey: persistedBootTimeKey)
        }
    }

    static func cachedLocalPort() -> UInt16? {
        cachedPortLock.lock()
        if let port = lastKnownLocalPort {
            cachedPortLock.unlock()
            return port
        }
        cachedPortLock.unlock()

        let defaults = UserDefaults.standard
        let storedPort = defaults.integer(forKey: persistedPortKey)
        guard storedPort > 0, storedPort <= Int(UInt16.max),
              let savedBoot = defaults.object(forKey: persistedBootTimeKey) as? Int64,
              let currentBoot = currentBootTimeSeconds(),
              abs(currentBoot - savedBoot) <= 3 else {
            return nil
        }
        let port = UInt16(storedPort)
        cachedPortLock.lock()
        if lastKnownLocalPort == nil {
            lastKnownLocalPort = port
        }
        let resolved = lastKnownLocalPort
        cachedPortLock.unlock()
        return resolved
    }

    /// Returns the active local IPv4 interface eligible for loopback-free
    /// IPv4-mapped IPv6 lockdown direct (`::ffff:<ip>:62078`), preferring
    /// Wi-Fi (`en0`, must be up and running) and falling back to Personal
    /// Hotspot (`bridge100`, e.g. `172.20.10.1`) when Wi-Fi has no address.
    /// Link-local `169.254.*` addresses never qualify, and pure cellular
    /// (`pdp_ip0`) is not a direct channel.
    static func directLockdownInterface() -> DirectLockdownTarget? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }

        var en0IP: String?
        var bridgeIP: String?
        let en0RequiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = ptr.pointee.ifa_flags
            guard (flags & UInt32(IFF_UP)) != 0,
                  (flags & UInt32(IFF_LOOPBACK)) == 0,
                  let sa = ptr.pointee.ifa_addr,
                  Int32(sa.pointee.sa_family) == AF_INET else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            guard name == "en0" || name == "bridge100" else { continue }
            if name == "en0", (flags & en0RequiredFlags) != en0RequiredFlags { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: host)
            guard !ip.isEmpty && !ip.hasPrefix("169.254.") && !ip.hasPrefix("10.7.") && !ip.hasPrefix("198.18.") && !ip.hasPrefix("198.19.") else { continue }
            if name == "en0" {
                en0IP = ip
            } else if name == "bridge100" {
                bridgeIP = ip
            }
        }
        if let en0IP { return DirectLockdownTarget(interfaceName: "en0", ipv4: en0IP) }
        if let bridgeIP { return DirectLockdownTarget(interfaceName: "bridge100", ipv4: bridgeIP) }
        return nil
    }

    /// Verifies the direct channel end to end at the lockdown layer: opens
    /// `::ffff:<en0|bridge100>:62078` on a raw `AF_INET6` socket (so the
    /// kernel keeps the IPv4-mapped form), sends a real lockdown
    /// `QueryType` request and checks the framed plist reply identifies as
    /// lockdownd. A bare TCP handshake is not enough: on iOS 27.2.1 the
    /// connection succeeds but lockdownd resets it when `QueryType` is
    /// sent, so only a verified reply may report the channel connected.
    /// This does not verify the classic pairing; the connection diagnostic
    /// and real operations do that with a full lookup.
    static func probeClassicDirectLockdown(timeout: TimeInterval = 3) async -> DirectLockdownTarget? {
        guard !Task.isCancelled else { return nil }
        return await Task.detached(priority: .utility) {
            guard let target = directLockdownInterface() else { return nil }
            // BariStore dial order (ucoooa, 2026-12-24): plain first,
            // retried twice, then one lo0-bound dial. Wi-Fi answers on
            // the first dial, so retries only cost time when the plain
            // route is broken (hotspot/VPN routing).
            for bound in [false, false, false, true] {
                if dialClassicDirect(target: target, bound: bound, timeout: timeout) {
                    var proven = target
                    proven.boundLoopback = bound
                    return proven
                }
            }
            return nil
        }.value
    }

    /// One direct dial: connect `::ffff:<ip>:62078`, send `QueryType`,
    /// require lockdownd's framed reply. `bound` pins the socket to
    /// lo0 with the interface address as source (local delivery when
    /// routing would otherwise send the packet out as cellular/VPN).
    private static func dialClassicDirect(target: DirectLockdownTarget, bound: Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = lockdownPort.bigEndian
        let mapped = "::ffff:\(target.ipv4)"
        let parsed = withUnsafeMutableBytes(of: &sin6.sin6_addr) {
            inet_pton(AF_INET6, mapped, $0.baseAddress)
        }
        guard parsed == 1 else { return false }

        let fd = socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        if bound {
            var ifIndex = if_nametoindex("lo0")
            _ = setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &ifIndex, socklen_t(MemoryLayout<UInt32>.size))
            var source = sin6
            source.sin6_port = 0
            let bindResult = withUnsafePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            guard bindResult == 0 else { return false }
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        func waitReady(_ events: Int32) -> Bool {
            while true {
                let remaining = deadline.timeIntervalSinceNow
                guard remaining > 0 else { return false }
                var pfd = pollfd(fd: fd, events: Int16(events), revents: 0)
                let ready = poll(&pfd, 1, Int32(max(1, remaining * 1000)))
                if ready > 0 {
                    return (Int32(pfd.revents) & (events | POLLERR | POLLHUP)) != 0
                }
                if ready < 0 && errno == EINTR { continue }
                return false
            }
        }

        let connectResult = withUnsafePointer(to: &sin6) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if connectResult != 0 {
            guard errno == EINPROGRESS, waitReady(POLLOUT) else { return false }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0, soError == 0 else {
                return false
            }
        }

        guard let body = try? PropertyListSerialization.data(
            fromPropertyList: ["Label": "iPadn", "Request": "QueryType"],
            format: .xml, options: 0
        ) else { return false }
        var frame = Data()
        var frameLength = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &frameLength) { frame.append(contentsOf: $0) }
        frame.append(body)

        var sent = 0
        while sent < frame.count {
            let written = frame.withUnsafeBytes { buffer in
                Darwin.send(fd, buffer.baseAddress!.advanced(by: sent), frame.count - sent, 0)
            }
            if written > 0 {
                sent += written
            } else if written < 0 && errno == EINTR {
                continue
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                guard waitReady(POLLOUT) else { return false }
            } else {
                return false
            }
        }

        func readExactly(_ count: Int) -> Data? {
            var data = Data()
            data.reserveCapacity(count)
            var chunk = [UInt8](repeating: 0, count: min(count, 4096))
            while data.count < count {
                let wanted = min(chunk.count, count - data.count)
                let received = Darwin.recv(fd, &chunk, wanted, 0)
                if received > 0 {
                    data.append(contentsOf: chunk[..<received])
                } else if received < 0 && errno == EINTR {
                    continue
                } else if received < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    guard waitReady(POLLIN) else { return nil }
                } else {
                    return nil
                }
            }
            return data
        }

        guard let header = readExactly(4) else { return false }
        let replyLength = (UInt32(header[0]) << 24) | (UInt32(header[1]) << 16)
            | (UInt32(header[2]) << 8) | UInt32(header[3])
        guard replyLength > 0, replyLength <= 1024 * 1024,
              let reply = readExactly(Int(replyLength)),
              let plist = try? PropertyListSerialization.propertyList(from: reply, options: [], format: nil) as? [String: Any]
        else { return false }
        let type = plist["Type"] as? String ?? ""
        let request = plist["Request"] as? String ?? ""
        return type.contains("lockdown") || request == "QueryType"
    }

    /// `probeClassicDirectLockdown` gated on a classic pairing being
    /// present, for the live status capsule.
    static func probeClassicDirectLockdownIfPaired(timeout: TimeInterval = 3) async -> DirectLockdownTarget? {
        guard hasClassicPairingFile else { return nil }
        return await probeClassicDirectLockdown(timeout: timeout)
    }

    private static func physicalNetworkSummary() -> (hasLAN: Bool, hasCellular: Bool) {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return (false, false) }
        defer { freeifaddrs(list) }

        var hasLAN = false
        var hasCellular = false
        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)

        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = ptr.pointee.ifa_flags
            guard (flags & requiredFlags) == requiredFlags,
                  let sa = ptr.pointee.ifa_addr else { continue }
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            // `en0` is Wi-Fi; `pdp_ip0` is cellular internet data (excluding `pdp_ip1` VoLTE/IMS
            // and USB debug interfaces like `en2`/`en3`).
            let isLAN = name == "en0"
            let isCell = name == "pdp_ip0"
            guard isLAN || isCell else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
                continue
            }
            let ip = String(cString: host).lowercased()
            if ip.hasPrefix("fe80:") || ip.hasPrefix("169.254.") { continue }
            if isLAN { hasLAN = true }
            if isCell { hasCellular = true }
            if hasLAN && hasCellular { break }
        }
        return (hasLAN, hasCellular)
    }

    /// Returns `true` when the device currently has an active cellular data interface
    /// (`pdp_ip0`) with no routable Wi-Fi (`en0`) IP address.
    /// In this state XNU marks third-party `utun` loopback tunnels as cellular-delegated
    /// and `remotepairingd` rejects inbound connections with `ECONNREFUSED`.
    static func isCellularOnlyActive() -> Bool {
        let net = physicalNetworkSummary()
        return net.hasCellular && !net.hasLAN
    }

    /// Lightweight live probe of `10.7.0.1` loopback reachability provided by
    /// external proxy/VPN tools such as Stash, Loon, Surge, or LocalDevVPN. Fast-paths the last known local `remoted` port (~5ms)
    /// before falling back to a full 2.2s Bonjour discovery so mDNS jitter never
    /// causes false-negative "Disconnected" flips.

    /// Loopback status check, BariStore-style echo probe: a random
    /// token is sent to `10.7.0.1` both as a UDP datagram and over a
    /// TCP connection to this app's own listener, in parallel; only
    /// the token coming back verbatim proves a loopback tool reflected
    /// the packet. A plain VPN TUN that merely accepts `10.7.0.1`
    /// connections never echoes, so it cannot fake connected (the
    /// hotspot + VPN false positive), and the answer lands in under a
    /// second instead of the install-grade RSD lookup's long timeouts.
    /// The full lookup still runs at install time, not for the row.
    static func probeLoopbackEcho(wait: TimeInterval = 0.8) async -> Bool {
        guard isSystemVersionSupported, !Task.isCancelled else { return false }
        let token = Data("iPadn \(UInt64.random(in: .min ... .max))".utf8)
        async let udp = Task.detached(priority: .utility) { udpEcho(token: token, wait: wait) }.value
        async let tcp = Task.detached(priority: .utility) { tcpEcho(token: token, wait: wait) }.value
        if await udp { return true }
        return await tcp
    }

    private static func loopbackAddress(port: UInt16) -> sockaddr_in {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        _ = "10.7.0.1".withCString { inet_pton(AF_INET, $0, &sin.sin_addr) }
        return sin
    }

    private static func bindRandomPort(_ fd: Int32) -> UInt16? {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_addr.s_addr = INADDR_ANY.bigEndian
        let result = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { return nil }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &length)
            }
        }
        guard named == 0 else { return nil }
        return UInt16(bigEndian: bound.sin_port)
    }

    private static func waitReadable(_ fd: Int32, deadline: Date) -> Bool {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return false }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(max(1, remaining * 1000)))
            if ready > 0 { return (Int32(pfd.revents) & (POLLIN | POLLERR | POLLHUP)) != 0 }
            if ready < 0 && errno == EINTR { continue }
            return false
        }
    }

    /// Datagram to `10.7.0.1:P` from port P comes back to the sender
    /// when a loopback tool reflects every packet (LocalDevVPN style).
    private static func udpEcho(token: Data, wait: TimeInterval) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let port = bindRandomPort(fd) else { return false }
        var target = loopbackAddress(port: port)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return false }
        let sent = token.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, token.count, 0) }
        guard sent == token.count else { return false }
        let deadline = Date().addingTimeInterval(wait)
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        while received.range(of: token) == nil {
            guard waitReadable(fd, deadline: deadline) else { return false }
            let count = Darwin.recv(fd, &chunk, chunk.count, 0)
            guard count > 0 else { return false }
            received.append(contentsOf: chunk[..<count])
        }
        return true
    }

    /// TCP connection to `10.7.0.1:P` reaches this app's own listener
    /// on P when a proxy loopback reflects TCP alone (sing-box/mihomo
    /// `loopback-address` style).
    private static func tcpEcho(token: Data, wait: TimeInterval) -> Bool {
        let server = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard server >= 0 else { return false }
        defer { close(server) }
        guard let port = bindRandomPort(server), listen(server, 1) == 0 else { return false }
        let deadline = Date().addingTimeInterval(wait)

        let client = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard client >= 0 else { return false }
        defer { close(client) }
        var timeout = timeval(tv_sec: Int(wait), tv_usec: Int32((wait - Double(Int(wait))) * 1_000_000))
        _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var target = loopbackAddress(port: port)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(client, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return false }
        let sent = token.withUnsafeBytes { Darwin.send(client, $0.baseAddress, token.count, 0) }
        guard sent == token.count else { return false }

        guard waitReadable(server, deadline: deadline) else { return false }
        let conn = accept(server, nil, nil)
        guard conn >= 0 else { return false }
        defer { close(conn) }
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 256)
        while received.range(of: token) == nil {
            guard waitReadable(conn, deadline: deadline) else { return false }
            let count = Darwin.recv(conn, &chunk, chunk.count, 0)
            guard count > 0 else { return false }
            received.append(contentsOf: chunk[..<count])
        }
        return true
    }

    private static func checkedLoopback() async -> (reachable: Bool, port: UInt16, fromDiscovery: Bool, rejectedRemotePeerCount: Int) {
        let cached = cachedLocalPort()
        if let cached, await probeLoopbackReachability(port: cached, timeout: 0.9) {
            if !Task.isCancelled { RemotePairingPort.rememberVerifiedPort(cached) }
            return (true, cached, false, 0)
        }
        guard !Task.isCancelled else { return (false, fallbackPort, false, 0) }
        let report = await RemotePairingPort.discoverReport(timeout: 2.2)
        guard !Task.isCancelled else { return (false, report.port, false, 0) }
        let ok = await probeLoopbackReachability(port: report.port, timeout: 1.6)
        if ok && !Task.isCancelled {
            rememberLocalPort(report.port)
            RemotePairingPort.rememberVerifiedPort(report.port)
        }
        return (ok, report.port, report.fromDiscovery, report.rejectedRemotePeerCount)
    }

    /// Lightweight TCP reachability check against the loopback address `10.7.0.1:<port>`.
    static func probeLoopbackReachability(port: UInt16, timeout: TimeInterval = 1.6) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        guard !Task.isCancelled else { return false }
        final class ProbeBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Bool, Never>?
            private var connection: NWConnection?
            private var finished = false

            func attach(_ connection: NWConnection, _ continuation: CheckedContinuation<Bool, Never>) {
                lock.lock()
                if finished {
                    lock.unlock()
                    connection.cancel()
                    continuation.resume(returning: false)
                    return
                }
                self.connection = connection
                self.continuation = continuation
                lock.unlock()
            }

            func complete(_ ok: Bool) {
                lock.lock()
                guard !finished else { lock.unlock(); return }
                finished = true
                let conn = connection
                let cont = continuation
                connection = nil
                continuation = nil
                lock.unlock()
                conn?.stateUpdateHandler = nil
                conn?.cancel()
                cont?.resume(returning: ok)
            }
        }
        let box = ProbeBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let queue = DispatchQueue(label: "app.local.iPadn.loopback-probe")
                let connection = NWConnection(host: NWEndpoint.Host(deviceAddress), port: nwPort, using: .tcp)
                box.attach(connection, continuation)
                if Task.isCancelled {
                    box.complete(false)
                    return
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        box.complete(true)
                    case .failed, .cancelled:
                        box.complete(false)
                    case .waiting(let error):
                        if case .posix(let code) = error,
                           code == .ENETUNREACH || code == .EHOSTUNREACH || code == .ENETDOWN {
                            box.complete(false)
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    box.complete(false)
                }
            }
        } onCancel: {
            box.complete(false)
        }
    }

    enum PairingVerifyOutcome: Equatable, Sendable {
        case verified, unverified, failed
    }

    /// Classic pairing verdict, BariStore-style: build the lockdown
    /// session only (dial, StartSession + TLS, heartbeat first
    /// Marco answered in Rust), then close — no installation_proxy,
    /// no app lookup, so the row lands in about a second on Wi-Fi.
    /// Installing still runs the full lookup. Bounded at 12 s like
    /// the remote verdict: a busy gate, a timeout or a channel that
    /// never answers is unverified, never failed; an explicit
    /// pairing refusal is failed.
    static func verifyClassicPairing(target: DirectLockdownTarget) async -> PairingVerifyOutcome {
        guard let verifyClassicSessionFunction else { return .unverified }
        let route = TransportRoute.classicDirect(hostIPv4: target.ipv4, isHotspot: target.isHotspot, boundLoopback: target.boundLoopback)
        return await withTaskGroup(of: PairingVerifyOutcome?.self) { group in
            group.addTask {
                guard let token = tryAcquireGate() else { return .unverified }
                defer { end(token: token) }
                do {
                    let body = try request(
                        bundleID: Bundle.main.bundleIdentifier ?? "app.local.iPadn",
                        package: nil, route: route, port: lockdownPort
                    )
                    _ = try await withTaskCancellationHandler {
                        try await runBlocking {
                            try decode(body.withCString { verifyClassicSessionFunction($0) })
                        }
                    } onCancel: {
                        cancelIfActive(token)
                    }
                    return .verified
                } catch let failure as Failure {
                    return ["pairing", "pairing_file"].contains(failure.stage) ? .failed : .unverified
                } catch {
                    return .unverified
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .unverified
        }
    }

    /// Remote pairing verdict over the loopback, bounded at 12 s
    /// (BariStore): explicit pairing refusal is failed, no answer
    /// is unverified.
    static func verifyRemotePairing() async -> PairingVerifyOutcome {
        gate.lock(); let busy = running; gate.unlock()
        guard !busy else { return .unverified }
        return await withTaskGroup(of: PairingVerifyOutcome?.self) { group in
            group.addTask {
                do {
                    _ = try await lookupOnRoute(bundleID: Bundle.main.bundleIdentifier ?? "app.local.iPadn", route: .rsdLoopback)
                    return .verified
                } catch let failure as Failure {
                    return failure.stage == "pairing" ? .failed : .unverified
                } catch {
                    return .unverified
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? .unverified
        }
    }

    /// Runs a staged preflight check. With a classic pairing it first
    /// verifies the direct channel for real (QueryType probe, then a full
    /// lookup over classic lockdown, no fallback inside the check); only
    /// when direct is unavailable and a remote pairing exists does it fall
    /// through to the loopback stages: 1) `10.7.0.1` unreachable vs
    /// 2) only remote LAN peers discovered vs 3) pairing invalid/mismatched.
    static func diagnoseConnection() async -> ConnectionDiagnostic {
        guard isSystemVersionSupported else {
            return ConnectionDiagnostic(
                status: .systemUnsupported,
                title: AppText.text("系统版本不支持原生安装"),
                summary: AppText.text("原生安装需要 iOS 17.4 及以上系统。"),
                advice: AppText.text("请改用「一键安装」或「本机证书」。")
            )
        }
        let selfBundle = Bundle.main.bundleIdentifier ?? "app.local.iPadn"
        let canFallbackToLoopback = hasRemotePairingFile
        // 2.5.6: with both pairings, keep the direct failure diagnostic
        // instead of letting an unreachable loopback mask it (an expired
        // classic pairing used to be misreported as cellular blocking).
        var directDiagnosticFailure: ConnectionDiagnostic?

        if hasClassicPairingFile {
            if let target = directLockdownInterface() {
                // Gate the full lookup on a verified QueryType reply, so a
                // channel lockdownd resets is reported as unavailable
                // instead of hanging in start_session or blaming the pairing.
                let probed = await probeClassicDirectLockdown()
                if Task.isCancelled {
                    return ConnectionDiagnostic(status: .tunnelFailed, title: "", summary: "", advice: "")
                }
                if probed != nil {
                    do {
                        _ = try await lookupOnRoute(
                            bundleID: selfBundle,
                            route: .classicDirect(hostIPv4: target.ipv4, isHotspot: target.isHotspot)
                        )
                        return ConnectionDiagnostic(
                            status: .readyDirect(viaHotspot: target.isHotspot),
                            title: target.isHotspot
                                ? AppText.text("连接正常（热点免回环直连）")
                                : AppText.text("连接正常（Wi-Fi 免回环直连）"),
                            summary: target.isHotspot
                                ? AppText.text("已通过个人热点免回环通道与经典配对凭证完成校验，无需开启 VPN 或回环即可原生安装。")
                                : AppText.text("已通过本机 Wi-Fi 直连通道与经典配对凭证完成校验，无需开启 VPN 或回环即可原生安装。"),
                            advice: ""
                        )
                    } catch let failure as Failure {
                        let diagnostic: ConnectionDiagnostic
                        if failure.stage == "pairing_file"
                            || (failure.stage == "pairing" && !isPairingTransportFailure(failure.detail)) {
                            let adviceText: String
                            if canFallbackToLoopback {
                                adviceText = AppText.text("请在电脑上重新导出经典配对文件导入；或先开启 10.7.0.1 本机回环改用现有远程配对。")
                            } else if supportsOnDevicePairing {
                                adviceText = AppText.text("请在电脑上重新导出经典配对文件导入，或使用「在本机配对」搭配回环。")
                            } else {
                                adviceText = AppText.text("请在电脑上重新导出这台设备的经典配对文件并导入。")
                            }
                            diagnostic = ConnectionDiagnostic(
                                status: .directPairingInvalid,
                                title: AppText.text("经典配对凭证已失效或不匹配"),
                                summary: AppText.text("免回环直连通道已连通，但系统拒绝了当前经典配对文件（常见于系统更新、修改锁屏密码或还原后）。"),
                                advice: adviceText
                            )
                        } else {
                            diagnostic = ConnectionDiagnostic(
                                status: .tunnelFailed,
                                title: AppText.text("无法建立免回环直连通道"),
                                summary: failure.localizedDescription,
                                advice: AppText.text("请确认设备已解锁，并保持 Wi-Fi 或个人热点开启后重试。")
                            )
                        }
                        if !canFallbackToLoopback {
                            return diagnostic
                        }
                        directDiagnosticFailure = diagnostic
                    } catch is CancellationError {
                        return ConnectionDiagnostic(status: .tunnelFailed, title: "", summary: "", advice: "")
                    } catch {
                        let diagnostic = ConnectionDiagnostic(
                            status: .tunnelFailed,
                            title: AppText.text("连接检查未完成"),
                            summary: error.localizedDescription,
                            advice: AppText.text("请保持设备解锁并保持 Wi-Fi 或个人热点开启后重试。")
                        )
                        if !canFallbackToLoopback {
                            return diagnostic
                        }
                        directDiagnosticFailure = diagnostic
                    }
                } else if !canFallbackToLoopback {
                    return ConnectionDiagnostic(
                        status: .tunnelFailed,
                        title: AppText.text("免回环直连暂不可用"),
                        summary: AppText.text("当前系统环境未响应免回环直连通道。"),
                        advice: AppText.text("可导入远程配对文件（或本机配对）并改用 10.7.0.1 本机回环。")
                    )
                }
            } else if !canFallbackToLoopback {
                return ConnectionDiagnostic(
                    status: .directNeedsWiFi,
                    title: AppText.text("需要连接 Wi-Fi 或开启个人热点"),
                    summary: AppText.text("当前已导入经典配对文件，但未检测到活跃的 Wi-Fi 或个人热点通道。"),
                    advice: AppText.text("请连接 Wi-Fi 或在蜂窝网络下开启「个人热点」后重试；也可补充远程配对改用回环。")
                )
            }
        }

        let report = await checkedLoopback()
        if Task.isCancelled {
            return ConnectionDiagnostic(status: .tunnelFailed, title: "", summary: "", advice: "")
        }
        let effectivePort = report.port
        if !report.reachable {
            if let directDiagnosticFailure {
                return directDiagnosticFailure
            }
            let cellularOnly = isCellularOnlyActive()
            let sawRemoteOnly = !report.fromDiscovery && report.rejectedRemotePeerCount > 0
            if cellularOnly {
                if !hasClassicPairingFile, directLockdownInterface()?.isHotspot == true {
                    return ConnectionDiagnostic(
                        status: .loopbackUnreachable(port: effectivePort, sawRemotePeersOnly: false),
                        title: AppText.text("已开个人热点，但缺少经典配对文件"),
                        summary: AppText.text("检测到个人热点已开启，但当前仅有远程配对（仅用于 10.7.0.1 回环），而蜂窝数据下系统会拦截回环连接。"),
                        advice: AppText.text("如需热点免回环直连，请用电脑 USB 导出一次经典配对文件并导入；若暂用现有远程配对，请先开启回环，再下拉控制中心临时关闭「蜂窝数据」即可安装（无需开飞行模式），装完再恢复。")
                    )
                }
                if hasClassicPairingFile {
                    return ConnectionDiagnostic(
                        status: .loopbackUnreachable(port: effectivePort, sawRemotePeersOnly: false),
                        title: AppText.text("蜂窝数据下回环被系统拦截"),
                        summary: AppText.text("当前为纯蜂窝网络且未开个人热点，免回环直连暂不可用，且系统会拦截发往 10.7.0.1:\(String(effectivePort)) 的本机回环连接。"),
                        advice: AppText.text("推荐直接开启「个人热点」即可免回环直连安装；若不开热点，可先开启回环再下拉控制中心临时关闭「蜂窝数据」安装（无需开飞行模式），装完再恢复。")
                    )
                }
                return ConnectionDiagnostic(
                    status: .loopbackUnreachable(port: effectivePort, sawRemotePeersOnly: false),
                    title: AppText.text("蜂窝数据下回环被系统拦截"),
                    summary: AppText.text("当前正在使用蜂窝数据且未连接 Wi-Fi，系统会拦截发往 10.7.0.1:\(String(effectivePort)) 的本机回环连接。"),
                    advice: AppText.text("无需开启飞行模式：先开启回环，再下拉控制中心临时关闭「蜂窝数据」即可原生安装（电话与蓝牙不受影响），装完再打开蜂窝数据。若已导入电脑导出的经典配对文件，也可在蜂窝下开启「个人热点」免回环直连。")
                )
            }
            if sawRemoteOnly {
                return ConnectionDiagnostic(
                    status: .loopbackUnreachable(port: effectivePort, sawRemotePeersOnly: true),
                    title: AppText.text("仅扫描到局域网其他设备"),
                    summary: AppText.text("附近发现了 \(report.rejectedRemotePeerCount) 台其他设备，但未发现本机端口且 10.7.0.1 无法连通。"),
                    advice: AppText.text("请确认本机回环已开启（如 Stash「设置 › 隧道」回环开关或 LocalDevVPN）；无 Wi-Fi 时先开启回环，再临时关闭「蜂窝数据」重试。")
                )
            }
            return ConnectionDiagnostic(
                status: .loopbackUnreachable(port: effectivePort, sawRemotePeersOnly: false),
                title: AppText.text("10.7.0.1 回环未连通"),
                summary: AppText.text("本机回环地址 10.7.0.1:\(String(effectivePort)) 暂无响应，安装服务无法到达这台设备。"),
                advice: hasClassicPairingFile
                    ? AppText.text("请先打开回环工具并连接（如 Stash「设置 › 隧道」回环开关或 LocalDevVPN），并确保连着 Wi-Fi；无 Wi-Fi 时可下完包后先开启回环，再临时关闭「蜂窝数据」安装（无需开飞行模式，不断电话与蓝牙）。")
                    : AppText.text("请先打开回环工具并连接（如 Stash「设置 › 隧道」回环开关或 LocalDevVPN），并确保连着 Wi-Fi；或用电脑 USB 导出经典配对文件导入，在 Wi-Fi / 个人热点下免回环直连。")
            )
        }
        guard hasRemotePairingFile else {
            return ConnectionDiagnostic(
                status: .loopbackReadyNeedsPairing(port: effectivePort, discovered: report.fromDiscovery),
                title: AppText.text("10.7.0.1 回环已连通，尚需完成配对"),
                summary: report.fromDiscovery
                    ? AppText.text("已成功探测到本机回环通道（端口 \(String(effectivePort))），但尚未导入本机配对凭证。")
                    : AppText.text("默认端口 \(String(effectivePort)) 有连接响应（未通过本地网络自动发现），且尚未导入本机配对凭证。"),
                advice: supportsOnDevicePairing
                    ? AppText.text("点按上方「在本机配对」完成一次配对即可使用原生安装。")
                    : AppText.text("请导入这台设备的远程配对文件后即可使用原生安装。")
            )
        }
        do {
            _ = try await lookupOnRoute(bundleID: selfBundle, route: .rsdLoopback)
            return ConnectionDiagnostic(
                status: .ready(port: effectivePort, discovered: report.fromDiscovery),
                title: AppText.text("连接正常，可以使用原生安装"),
                summary: AppText.text("本机回环（端口 \(String(effectivePort))）与配对凭证均已通过校验。"),
                advice: ""
            )
        } catch let failure as Failure {
            switch failure.stage {
            case "pairing" where isPairingTransportFailure(failure.detail):
                return ConnectionDiagnostic(
                    status: .tunnelFailed,
                    title: AppText.text("10.7.0.1 回环握手超时"),
                    summary: AppText.text("端口 \(String(effectivePort)) 虽有连接响应，但设备握手超时无返回。当前配对凭证未失效，无需反复重新配对。"),
                    advice: AppText.text("常见于代理工具仅放行了虚拟回环连接而未真正转发到本机，或未授予 iPadn「本地网络」权限。请确认「设置 › iPadn › 本地网络」已开启，检查代理回环配置，或改用 LocalDevVPN 后重试。")
                )
            case "pairing", "pairing_file":
                return ConnectionDiagnostic(
                    status: .pairingInvalid,
                    title: AppText.text("本机配对已失效或不匹配"),
                    summary: AppText.text("10.7.0.1 回环已连通，但系统拒绝了当前配对凭证（常见于系统升级、修改锁屏密码或还原后）。"),
                    advice: supportsOnDevicePairing
                        ? AppText.text("请直接点按上方「重新配对」生成新的本机配对。")
                        : AppText.text("请在电脑上重新生成这台设备的远程配对文件后导入。")
                )
            case "connect":
                return ConnectionDiagnostic(
                    status: .loopbackUnreachable(port: report.port, sawRemotePeersOnly: !report.fromDiscovery && report.rejectedRemotePeerCount > 0),
                    title: AppText.text("10.7.0.1 回环连接中断"),
                    summary: failure.localizedDescription,
                    advice: AppText.text("请重新开启回环连接后再点按检查。")
                )
            default:
                return ConnectionDiagnostic(
                    status: .tunnelFailed,
                    title: AppText.text("无法建立本机安装通道"),
                    summary: failure.localizedDescription,
                    advice: AppText.text("请保持设备处于解锁状态、确认回环稳定后重试。")
                )
            }
        } catch {
            return ConnectionDiagnostic(
                status: .tunnelFailed,
                title: AppText.text("连接检查未完成"),
                summary: error.localizedDescription,
                advice: AppText.text("请保持设备解锁并确认回环稳定后重试。")
            )
        }
    }
}

extension ToolSettings {
    /// Native installation is chosen and this build can do it.
    var usesNativeInstallation: Bool { nativeInstallation && NativeInstaller.isAvailable }
    var installationMethodTitle: String {
        usesNativeInstallation ? AppText.text("原生安装") : automaticInstallation ? AppText.text("一键安装")
            : localInstallation ? AppText.text("本机证书") : AppText.text("代理服务")
    }
}

/// Finds the port of this device's remote pairing service. The system picks it
/// at boot and advertises it over Bonjour; it is not fixed. Caches discovered
/// ports briefly and invalidates on network/foreground changes or connect failures.
enum RemotePairingPort {
    struct CachedEntry: Equatable {
        let port: UInt16
        let fromDiscovery: Bool
        let resolvedAt: Date
    }

    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: CachedEntry?
        private var inFlightID: UUID?
        private var inFlight: Task<(port: UInt16, fromCache: Bool), Never>?
        private let discoveryTTL: TimeInterval
        private let fallbackTTL: TimeInterval

        init(discoveryTTL: TimeInterval = 60, fallbackTTL: TimeInterval = 8) {
            self.discoveryTTL = discoveryTTL
            self.fallbackTTL = fallbackTTL
        }

        func freshEntry(now: Date = Date()) -> CachedEntry? {
            lock.lock(); defer { lock.unlock() }
            guard let entry else { return nil }
            let limit = entry.fromDiscovery ? discoveryTTL : fallbackTTL
            if now.timeIntervalSince(entry.resolvedAt) < limit { return entry }
            self.entry = nil
            return nil
        }

        func store(port: UInt16, fromDiscovery: Bool, now: Date = Date()) {
            lock.lock(); defer { lock.unlock() }
            entry = CachedEntry(port: port, fromDiscovery: fromDiscovery, resolvedAt: now)
        }

        func invalidate() {
            lock.lock(); defer { lock.unlock() }
            entry = nil
        }

        func existingTask() -> Task<(port: UInt16, fromCache: Bool), Never>? {
            lock.lock(); defer { lock.unlock() }
            return inFlight
        }

        func setTask(_ task: Task<(port: UInt16, fromCache: Bool), Never>?) {
            lock.lock(); defer { lock.unlock() }
            inFlightID = task == nil ? nil : UUID()
            inFlight = task
        }

        func getOrCreateTask(forceRefresh: Bool, create: (UUID) -> Task<(port: UInt16, fromCache: Bool), Never>) -> Task<(port: UInt16, fromCache: Bool), Never> {
            lock.lock(); defer { lock.unlock() }
            if !forceRefresh, let existing = inFlight { return existing }
            let id = UUID()
            let created = create(id)
            inFlightID = id
            inFlight = created
            return created
        }

        func clearTask(id: UUID) {
            lock.lock(); defer { lock.unlock() }
            if inFlightID == id {
                inFlightID = nil
                inFlight = nil
            }
        }
    }

    private static let cache: Cache = {
        let store = Cache()
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in
            store.invalidate()
        }
        return store
    }()

    static func invalidateCache() { cache.invalidate() }

    static func rememberVerifiedPort(_ port: UInt16) {
        cache.store(port: port, fromDiscovery: port != NativeInstaller.fallbackPort)
    }

    static func normalizedAddress(_ raw: String) -> String {
        var candidate = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if candidate.hasPrefix("::ffff:") {
            candidate = String(candidate.dropFirst(7))
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, candidate, &v4) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &v4, &buffer, socklen_t(buffer.count)) != nil {
                return String(cString: buffer)
            }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, candidate, &v6) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil {
                let canonical = String(cString: buffer).lowercased()
                if canonical.hasPrefix("::ffff:") {
                    return String(canonical.dropFirst(7))
                }
                return canonical
            }
        }
        return candidate
    }

    static func localInterfaceAddresses() -> Set<String> {
        var result: Set<String> = ["127.0.0.1", "::1"]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let normalized = normalizedAddress(String(cString: host))
                if !normalized.isEmpty { result.insert(normalized) }
            }
        }
        return result
    }

    static func isLocalAddress(_ host: String, localAddresses: Set<String>) -> Bool {
        let normalized = normalizedAddress(host)
        guard !normalized.isEmpty else { return false }
        if normalized == "127.0.0.1" || normalized == "::1" || normalized == "localhost" {
            return true
        }
        if normalized.hasPrefix("127.") { return true }
        return localAddresses.contains(normalized)
    }

    private static func hostAddress(from host: NWEndpoint.Host) -> String? {
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return "\(address)"
        case .name(let name, _): return name
        @unknown default: return nil
        }
    }

    struct DiscoveryReport: Equatable, Sendable {
        let port: UInt16
        let fromDiscovery: Bool
        let rejectedRemotePeerCount: Int
    }

    private final class Search: @unchecked Sendable {
        private let queue = DispatchQueue(label: "app.local.iPadn.remote-pairing-port")
        private let localAddresses = RemotePairingPort.localInterfaceAddresses()
        private var browser: NWBrowser?
        private var connection: NWConnection?
        private var probeParameters: NWParameters = {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            return parameters
        }()
        private var lastResults: [NWBrowser.Result] = []
        private var activeEndpointKey: String?
        private var rejectedEndpoints: Set<String> = []
        private var loggedRejectedPeer = false
        private var continuation: CheckedContinuation<DiscoveryReport, Never>?
        private var cancelled = false
        private var finished = false
        private var loopbackChosen = false

        func runReport(timeout: TimeInterval) async -> DiscoveryReport {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    queue.async {
                        if self.cancelled {
                            continuation.resume(returning: DiscoveryReport(
                                port: NativeInstaller.fallbackPort,
                                fromDiscovery: false,
                                rejectedRemotePeerCount: self.rejectedEndpoints.count
                            ))
                            return
                        }
                        self.continuation = continuation
                        self.start()
                        self.queue.asyncAfter(deadline: .now() + timeout) { self.finish(nil) }
                    }
                }
            } onCancel: {
                queue.async {
                    self.cancelled = true
                    self.finish(nil)
                }
            }
        }

        func run(timeout: TimeInterval) async -> UInt16? {
            let report = await runReport(timeout: timeout)
            return report.fromDiscovery ? report.port : nil
        }
        private func start() {
            let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: probeParameters)
            self.browser = browser
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, self.continuation != nil else { return }
                self.lastResults = Array(results)
                self.probeNextCandidate()
            }
            browser.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.finish(nil) }
            }
            browser.start(queue: queue)
        }
        private func probeNextCandidate() {
            guard continuation != nil, !finished else { return }
            // Other devices on the network advertise the same service;
            // this device's own record is the one seen on loopback (or
            // resolving to one of this device's own local addresses).
            let services = lastResults.filter { if case .service = $0.endpoint { return true }; return false }
            let own = services.first {
                !rejectedEndpoints.contains(String(describing: $0.endpoint)) &&
                $0.interfaces.contains { $0.type == .loopback || $0.name.hasPrefix("lo") }
            }
            let nonRejected = services
                .filter { !rejectedEndpoints.contains(String(describing: $0.endpoint)) }
                .sorted { String(describing: $0.endpoint) < String(describing: $1.endpoint) }
            let fallback = nonRejected.first
            guard let chosen = own ?? fallback,
                  self.connection == nil || (own != nil && !self.loopbackChosen) else { return }
            self.loopbackChosen = own != nil
            self.activeEndpointKey = String(describing: chosen.endpoint)
            self.connection?.cancel()
            let connection = NWConnection(to: chosen.endpoint, using: probeParameters)
            self.connection = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, self.connection === connection else { return }
                switch state {
                case .ready, .waiting, .preparing:
                    self.handleResolvedEndpoint(connection.currentPath?.remoteEndpoint, connection: connection)
                case .failed:
                    self.rejectActiveConnection(connection, loggedPort: nil)
                default: break
                }
            }
            connection.pathUpdateHandler = { [weak self, weak connection] path in
                guard let self, let connection, self.connection === connection else { return }
                self.handleResolvedEndpoint(path.remoteEndpoint, connection: connection)
            }
            connection.start(queue: self.queue)
        }
        private func rejectActiveConnection(_ connection: NWConnection, loggedPort: UInt16?) {
            if let key = activeEndpointKey {
                rejectedEndpoints.insert(key)
            }
            activeEndpointKey = nil
            connection.cancel()
            if self.connection === connection {
                self.connection = nil
                self.loopbackChosen = false
            }
            if let loggedPort, !loggedRejectedPeer {
                loggedRejectedPeer = true
            }
            probeNextCandidate()
        }
        private func handleResolvedEndpoint(_ endpoint: NWEndpoint?, connection: NWConnection) {
            guard case .hostPort(let host, let port) = endpoint, port.rawValue != 0 else { return }
            if loopbackChosen {
                finish(port.rawValue)
                return
            }
            if let address = RemotePairingPort.hostAddress(from: host),
               RemotePairingPort.isLocalAddress(address, localAddresses: localAddresses) {
                finish(port.rawValue)
                return
            }
            rejectActiveConnection(connection, loggedPort: port.rawValue)
        }
        private func finish(_ port: UInt16?) {
            guard !finished else { return }
            finished = true
            let pending = continuation
            self.continuation = nil
            let rejectedCount = rejectedEndpoints.count
            browser?.cancel(); connection?.cancel()
            pending?.resume(returning: DiscoveryReport(
                port: port ?? NativeInstaller.fallbackPort,
                fromDiscovery: port != nil,
                rejectedRemotePeerCount: rejectedCount
            ))
        }
    }

    static func discoverReport(timeout: TimeInterval = 2.5) async -> DiscoveryReport {
        cache.invalidate()
        let report = await Search().runReport(timeout: timeout)
        if !Task.isCancelled {
            if report.fromDiscovery {
                NativeInstaller.rememberLocalPort(report.port)
                cache.store(port: report.port, fromDiscovery: true)
                return report
            }
            if let persisted = NativeInstaller.cachedLocalPort() {
                cache.store(port: persisted, fromDiscovery: false)
                return DiscoveryReport(
                    port: persisted,
                    fromDiscovery: false,
                    rejectedRemotePeerCount: report.rejectedRemotePeerCount
                )
            }
            cache.store(port: report.port, fromDiscovery: false)
        }
        return report
    }

    static func resolveWithStatus(timeout: TimeInterval = 2.5, forceRefresh: Bool = false) async -> (port: UInt16, fromCache: Bool) {
        if !forceRefresh, let cached = cache.freshEntry() {
            return (cached.port, true)
        }
        let task = cache.getOrCreateTask(forceRefresh: forceRefresh) { taskID in
            Task<(port: UInt16, fromCache: Bool), Never> {
                defer { cache.clearTask(id: taskID) }
                let found = await Search().run(timeout: timeout)
                guard !Task.isCancelled else { return (NativeInstaller.cachedLocalPort() ?? NativeInstaller.fallbackPort, false) }
                if let found {
                    NativeInstaller.rememberLocalPort(found)
                    cache.store(port: found, fromDiscovery: true)
                    return (found, false)
                }
                if let persisted = NativeInstaller.cachedLocalPort() {
                    cache.store(port: persisted, fromDiscovery: false)
                    return (persisted, false)
                }
                cache.store(port: NativeInstaller.fallbackPort, fromDiscovery: false)
                return (NativeInstaller.fallbackPort, false)
            }
        }
        return await task.value
    }

    static func resolve(timeout: TimeInterval = 2.5, forceRefresh: Bool = false) async -> UInt16 {
        await resolveWithStatus(timeout: timeout, forceRefresh: forceRefresh).port
    }
}

extension Notification.Name {
    /// Posted after a native installation completes, so the installed
    /// list (item 109) can be re-queried in the background.
    static let iPadnInstallCompleted = Notification.Name("iPadnInstallCompleted")
}
