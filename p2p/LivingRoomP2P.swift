import AppKit
import Darwin
import Foundation
import Network

// LivingRoomP2P: Apple Native Peer-to-Peer (AWDL / Wi-Fi Direct) transparent bridge.
// Allows iPhone to connect directly to Mac even on hotel Wi-Fi with AP/Client Isolation
// or with no router Wi-Fi at all, bridging:
//   - AWDL TCP (_livingroom-p2p._tcp) -> 127.0.0.1:47831 (HTTP / WebSocket / 60fps Screen Sharing)
//   - AWDL UDP (published in TXT udp=<port>) -> 127.0.0.1:47832 (120Hz binary pointer datagrams)

private let localTCPPort: UInt16 = 47831
private let localUDPPort: UInt16 = 47832
private let preferredP2PUDPPort: UInt16 = 47834

private let bridgeQueue = DispatchQueue(label: "livingroom.p2p.bridge", qos: .userInteractive)

private func emitJSON(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj),
          let str = String(data: data, encoding: .utf8) else { return }
    print(str)
    fflush(stdout)
}

/// Fast non-blocking BSD UDP forwarder into local 127.0.0.1:47832 UDPPointerServer.
private final class LocalUDPForwarder {
    private let fd: Int32
    private var addr: sockaddr_in

    init(port: UInt16) {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        addr = a
    }

    deinit {
        if fd >= 0 { close(fd) }
    }

    func forward(_ data: Data) {
        guard fd >= 0, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            withUnsafePointer(to: &addr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    _ = sendto(fd, ptr, data.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    /// Sends an authenticated 17-byte UDP PING (opcode 0) to 127.0.0.1:47832 and returns
    /// the echoed 17-byte PONG from Living Room, proving the full AWDL -> helper -> Go UDP path works.
    func probeRoundTrip(_ ping: Data) -> Data? {
        guard ping.count >= 17 else { return nil }
        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard sock >= 0 else { return nil }
        defer { close(sock) }

        var tv = timeval(tv_sec: 0, tv_usec: 350_000)
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var target = addr
        let sent: ssize_t = ping.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return -1 }
            return withUnsafePointer(to: &target) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(sock, ptr, 17, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == 17 else { return nil }

        var buf = [UInt8](repeating: 0, count: 32)
        let n = recv(sock, &buf, buf.count, 0)
        guard n == 17 else { return nil }
        return Data(buf.prefix(17))
    }
}

/// Transparent bidirectional TCP pipe: AWDL peer NWConnection <-> 127.0.0.1:47831.
private final class TCPTunnelPair {
    private let peer: NWConnection
    private let local: NWConnection
    private let lock = NSLock()
    private var closed = false
    private var onClose: (() -> Void)?

    init(peer: NWConnection, onClose: @escaping () -> Void) {
        self.peer = peer
        self.onClose = onClose

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        self.local = NWConnection(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: localTCPPort)!,
            using: params
        )
    }

    func start() {
        peer.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled:
                self?.closeBoth()
            default:
                break
            }
        }
        local.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.pump(from: self.peer, to: self.local)
                self.pump(from: self.local, to: self.peer)
            case .failed, .cancelled:
                self.closeBoth()
            default:
                break
            }
        }
        peer.start(queue: bridgeQueue)
        local.start(queue: bridgeQueue)
    }

    private func pump(from src: NWConnection, to dst: NWConnection) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                dst.send(content: data, completion: .contentProcessed { [weak self] sendErr in
                    if sendErr != nil {
                        self?.closeBoth()
                        return
                    }
                    if isComplete || error != nil {
                        self?.closeBoth()
                    } else {
                        self?.pump(from: src, to: dst)
                    }
                })
                return
            }
            if isComplete || error != nil {
                self.closeBoth()
            } else {
                self.pump(from: src, to: dst)
            }
        }
    }

    func closeBoth() {
        let shouldFinish: Bool = lock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        guard shouldFinish else { return }
        peer.cancel()
        local.cancel()
        onClose?()
        onClose = nil
    }
}

final class P2PBridgeServer {
    private let udpForwarder = LocalUDPForwarder(port: localUDPPort)
    private var udpListener: NWListener?
    private var tcpListener: NWListener?
    private var activePairs: [ObjectIdentifier: TCPTunnelPair] = [:]
    private var activeUDPPeers: [ObjectIdentifier: NWConnection] = [:]
    private let lock = NSLock()
    private var udpBoundPort: UInt16 = 0
    private var tcpBoundPort: UInt16 = 0
    private var startedTCP = false

    func start() {
        startUDPListener(port: preferredP2PUDPPort)
    }

    private func startUDPListener(port: UInt16?) {
        let params = NWParameters.udp
        params.includePeerToPeer = true
        // Benchmarked on cross-Wi-Fi AWDL: .interactiveVideo cuts median RTT in half vs .interactiveVoice
        // (6.5ms vs 12.2ms) and avoids WMM AC_VO double-superframe 330ms spikes.
        params.serviceClass = .interactiveVideo
        params.allowLocalEndpointReuse = true

        let listener: NWListener
        do {
            if let p = port, let nwPort = NWEndpoint.Port(rawValue: p) {
                listener = try NWListener(using: params, on: nwPort)
            } else {
                listener = try NWListener(using: params)
            }
        } catch {
            if port != nil {
                startUDPListener(port: nil)
            } else {
                startTCPListener(udpPort: 0)
            }
            return
        }

        listener.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                let actual = listener.port?.rawValue ?? 0
                self.udpBoundPort = actual
                if !self.startedTCP {
                    self.startedTCP = true
                    self.startTCPListener(udpPort: actual)
                }
            case .failed:
                listener.cancel()
                if port != nil && !self.startedTCP {
                    self.startUDPListener(port: nil)
                }
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleUDPPeer(conn)
        }
        self.udpListener = listener
        listener.start(queue: bridgeQueue)
    }

    private func handleUDPPeer(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        lock.withLock { activeUDPPeers[id] = conn }
        conn.stateUpdateHandler = { [weak self] st in
            if case .failed = st {
                self?.removeUDPPeer(id, conn)
            } else if case .cancelled = st {
                self?.removeUDPPeer(id, conn)
            }
        }
        conn.start(queue: bridgeQueue)
        receiveUDPLoop(conn: conn, id: id)
    }

    private func receiveUDPLoop(conn: NWConnection, id: ObjectIdentifier) {
        conn.receiveMessage { [weak self] content, _, _, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                if content.count >= 17 && content[content.startIndex + 8] == 0 {
                    // Opcode 0: authenticated UDP liveness probe -> verify full round-trip through Living Room 47832.
                    let ping = Data(content.prefix(17))
                    DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                        if let pong = self?.udpForwarder.probeRoundTrip(ping) {
                            conn.send(content: pong, completion: .idempotent)
                        }
                    }
                } else {
                    self.udpForwarder.forward(content)
                }
            }
            if error != nil {
                self.removeUDPPeer(id, conn)
                return
            }
            self.receiveUDPLoop(conn: conn, id: id)
        }
    }

    private func removeUDPPeer(_ id: ObjectIdentifier, _ conn: NWConnection) {
        conn.cancel()
        lock.withLock { _ = activeUDPPeers.removeValue(forKey: id) }
    }

    private func startTCPListener(udpPort: UInt16) {
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVoice
        params.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: params) else {
            emitJSON(["type": "error", "message": "failed to create AWDL TCP listener"])
            return
        }

        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        let serviceName = host.isEmpty ? "Living Room" : "Living Room (\(host))"
        var txt = NWTXTRecord()
        txt["v"] = "3"
        if udpPort > 0 {
            txt["udp"] = "\(udpPort)"
        }
        listener.service = NWListener.Service(name: serviceName, type: "_livingroom-p2p._tcp", txtRecord: txt)
        listener.serviceRegistrationUpdateHandler = { change in
            switch change {
            case .add(let endpoint):
                emitJSON(["type": "registered", "endpoint": "\(endpoint)"])
            case .remove(let endpoint):
                emitJSON(["type": "unregistered", "endpoint": "\(endpoint)"])
            @unknown default:
                break
            }
        }

        listener.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.tcpBoundPort = listener.port?.rawValue ?? 0
                emitJSON([
                    "type": "ready",
                    "tcpPort": self.tcpBoundPort,
                    "udpPort": self.udpBoundPort,
                    "service": "_livingroom-p2p._tcp",
                ])
            case .failed(let err):
                emitJSON(["type": "error", "message": err.localizedDescription])
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] peerConn in
            guard let self else { return }
            var pairRef: TCPTunnelPair?
            let pair = TCPTunnelPair(peer: peerConn) { [weak self] in
                if let p = pairRef {
                    let pid = ObjectIdentifier(p)
                    self?.lock.withLock { _ = self?.activePairs.removeValue(forKey: pid) }
                }
            }
            pairRef = pair
            let pid = ObjectIdentifier(pair)
            self.lock.withLock { self.activePairs[pid] = pair }
            pair.start()
        }

        self.tcpListener = listener
        listener.start(queue: bridgeQueue)
    }

    func stop() {
        tcpListener?.cancel()
        udpListener?.cancel()
        let pairs: [TCPTunnelPair] = lock.withLock {
            let v = Array(activePairs.values)
            activePairs.removeAll()
            return v
        }
        pairs.forEach { $0.closeBoth() }
        let udps: [NWConnection] = lock.withLock {
            let v = Array(activeUDPPeers.values)
            activeUDPPeers.removeAll()
            return v
        }
        udps.forEach { $0.cancel() }
    }
}

signal(SIGPIPE, SIG_IGN)
// Stay completely hidden from macOS Dock & Cmd+Tab switcher
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

// Prevent macOS App Nap & timer coalescing on this hidden AWDL helper while still allowing idle system sleep.
let appNapActivity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
    reason: "Low-latency Apple AWDL peer-to-peer remote control bridge"
)

let server = P2PBridgeServer()
server.start()

// Exit cleanly when parent Living Room closes stdin pipe
DispatchQueue.global(qos: .utility).async {
    while let _ = readLine() {}
    server.stop()
    ProcessInfo.processInfo.endActivity(appNapActivity)
    Darwin.exit(0)
}

app.run()
