import Foundation
import NetworkExtension

/// Minimal local-only Packet Tunnel provider exposing `10.7.0.1/32` as a virtual
/// loopback interface so iPadn's native installation & pairing channel can reach
/// this device's own `remoted` listener without routing or intercepting any
/// external network traffic or DNS queries.
@objc(PacketTunnelProvider)
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let flowQueue = DispatchQueue(label: "app.local.iPadn.loopback.flow")
    private var generation: UInt64 = 0

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let ipv4 = NEIPv4Settings(addresses: ["10.7.0.2"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: "10.7.0.1", subnetMask: "255.255.255.255")
        ]
        settings.ipv4Settings = ipv4
        settings.mtu = 1500

        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error {
                completionHandler(error)
                return
            }
            guard let self else {
                completionHandler(nil)
                return
            }
            self.flowQueue.async {
                self.generation &+= 1
                self.readNext(self.generation)
                completionHandler(nil)
            }
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        flowQueue.async {
            self.generation &+= 1
            completionHandler()
        }
    }

    // Only the local virtual interface and its single peer participate.
    // Exchanging the IPv4 addresses preserves the IP and TCP checksum sums.
    static func reflectedPacket(_ packet: Data) -> Data? {
        guard packet.count >= 20 else { return nil }
        let i = packet.startIndex
        let headerLength = Int(packet[i] & 15) * 4
        guard packet[i] >> 4 == 4, headerLength >= 20, headerLength <= packet.count,
              Int(packet[i+2]) * 256 + Int(packet[i+3]) == packet.count,
              packet[i+9] == 6,
              packet[(i+12)..<(i+20)].elementsEqual([10,7,0,2, 10,7,0,1]) else { return nil }
        var reply = packet
        reply.swapAt(i+15, i+19)
        return reply
    }

    private func readNext(_ token: UInt64) {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self, !packets.isEmpty else { return }
            self.flowQueue.async {
                guard token == self.generation else { return }
                let incoming = packets.compactMap(Self.reflectedPacket)
                if !incoming.isEmpty {
                    let protocols = Array(repeating: NSNumber(value: AF_INET), count: incoming.count)
                    self.packetFlow.writePackets(incoming, withProtocols: protocols)
                }
                self.readNext(token)
            }
        }
    }
}
