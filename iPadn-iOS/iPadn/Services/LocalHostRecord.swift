import Foundation
import CFNetwork
import UIKit
import dnssd

/// Makes `ipadn.local` answer 127.0.0.1 for programs on this device only.
///
/// With a proxy or VPN on, a public name such as ipadn.localtest.me is sent
/// through the proxy (or answered with a stand-in address), so the installer
/// never reaches this device. Proxy apps leave `*.local` alone, and a
/// local-only multicast DNS record never leaves the device, so the installer
/// connects straight to the server on 127.0.0.1.
final class LocalHostRecord: @unchecked Sendable {
    static let shared = LocalHostRecord()
    static let host = "ipadn.local"
    private let queue = DispatchQueue(label: "iPadn.local-host-record")
    private var connection: DNSServiceRef?
    private var record: DNSRecordRef?
    private var callbackBox: Unmanaged<CallbackBox>?
    private var observers: [NSObjectProtocol] = []

    private final class CallbackBox {
        weak var owner: LocalHostRecord?
        init(_ owner: LocalHostRecord) { self.owner = owner }
    }

    private init() {
        let names: [Notification.Name] = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willEnterForegroundNotification
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.invalidate()
            }
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let connection {
            DNSServiceRefDeallocate(connection)
        }
        callbackBox?.release()
    }

    /// Tears down any existing mDNSResponder registration so the next `publish()`
    /// creates a fresh connection.
    func invalidate() {
        queue.async { [weak self] in
            self?.clearLocked(matchingAddress: nil)
        }
    }

    private func clearLocked(matchingAddress targetAddress: UInt?) {
        guard let existing = connection else { return }
        if let targetAddress, UInt(bitPattern: existing) != targetAddress { return }
        connection = nil
        record = nil
        DNSServiceRefDeallocate(existing)
        callbackBox?.release()
        callbackBox = nil
    }

    /// Registers the record if needed; false when the system refused it.
    func publish() -> Bool {
        queue.sync {
            if connection != nil { return true }
            var newConnection: DNSServiceRef?
            guard DNSServiceCreateConnection(&newConnection) == DNSServiceErrorType(kDNSServiceErr_NoError),
                  let newConnection else {
                return false
            }
            let box = Unmanaged.passRetained(CallbackBox(self))
            var newRecord: DNSRecordRef?
            let address: [UInt8] = [127, 0, 0, 1]
            let status = address.withUnsafeBytes { bytes in
                DNSServiceRegisterRecord(newConnection, &newRecord, DNSServiceFlags(kDNSServiceFlagsShared),
                                         UInt32.max, // kDNSServiceInterfaceIndexLocalOnly: this device only
                                         Self.host + ".", UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN),
                                         UInt16(bytes.count), bytes.baseAddress, 60,
                                         { sdRef, _, _, error, context in
                                             if error != DNSServiceErrorType(kDNSServiceErr_NoError) {
                                                 guard let context else { return }
                                                 let owner = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue().owner
                                                 let refAddress = sdRef.map { UInt(bitPattern: $0) }
                                                 owner?.queue.async {
                                                     owner?.clearLocked(matchingAddress: refAddress)
                                                 }
                                             }
                                         }, box.toOpaque())
            }
            guard status == DNSServiceErrorType(kDNSServiceErr_NoError) else {
                DNSServiceRefDeallocate(newConnection)
                box.release()
                return false
            }
            let queueStatus = DNSServiceSetDispatchQueue(newConnection, queue)
            guard queueStatus == DNSServiceErrorType(kDNSServiceErr_NoError) else {
                DNSServiceRefDeallocate(newConnection)
                box.release()
                return false
            }
            self.connection = newConnection
            self.record = newRecord
            self.callbackBox = box
            return true
        }
    }

    /// Whether traffic may be going through a proxy or VPN app right now.
    static var proxyOrVPNActive: Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
        if (settings["HTTPEnable"] as? Int) == 1 || (settings["HTTPSEnable"] as? Int) == 1 || (settings["ProxyAutoConfigEnable"] as? Int) == 1 {
            return true
        }
        let scoped = (settings["__SCOPED__"] as? [String: Any]).map { Array($0.keys) } ?? []
        return scoped.contains { name in ["utun", "tun", "tap", "ppp", "ipsec"].contains { name.hasPrefix($0) } }
    }
}
