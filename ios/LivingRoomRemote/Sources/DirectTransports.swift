import CryptoKit
import Darwin
import Foundation
import Network

// MARK: - Native USB Direct Bridge (Apple usbmuxd Reverse-Tunnel)
// Listens on TCP 47835 for Mac's /var/run/usbmuxd connection and exposes a local
// loopback proxy on 127.0.0.1:<ephemeralPort> so URLSession (Control WS, 60fps Screen Sharing,
// 48kHz Audio, REST) and <1ms 120Hz binary pointer datagrams all ride over the USB-C wire!

final class USBDirectBridge: @unchecked Sendable {
    private static let usbListenPort: UInt16 = 47835
    private static let frameHello: UInt8 = 0x01
    private static let frameOpen: UInt8 = 0x02
    private static let frameData: UInt8 = 0x03
    private static let frameClose: UInt8 = 0x04
    private static let framePointer: UInt8 = 0x05
    private static let framePing: UInt8 = 0x06
    private static let framePong: UInt8 = 0x07

    private let queue = DispatchQueue(label: "livingroom.usb.bridge", qos: .userInteractive)
    private let stateLock = NSLock()

    private var tokenTag8 = Data(count: 8)
    private var currentToken: String = ""
    private var hasToken = false

    private var usbListener: NWListener?
    private var localListener: NWListener?
    private var localPort: Int = 0

    private var activeMuxConn: NWConnection?
    private var isAuthenticated = false
    private var nextStreamID: UInt32 = 1
    private var localStreams: [UInt32: NWConnection] = [:]

    /// (connected, localPort, forToken)
    var onStateChanged: ((Bool, Int, String) -> Void)?

    func updateToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = Data(SHA256.hash(data: Data(trimmed.utf8)).prefix(8))
        queue.async { [weak self] in
            guard let self else { return }
            let changed = self.stateLock.withLock { () -> Bool in
                let diff = self.currentToken != trimmed || self.tokenTag8 != digest || self.hasToken != !trimmed.isEmpty
                self.currentToken = trimmed
                self.tokenTag8 = digest
                self.hasToken = !trimmed.isEmpty
                return diff
            }
            if changed {
                self.teardownMuxConnection()
            }
        }
    }

    func start() {
        queue.async { [weak self] in
            self?.ensureListenersLocked()
        }
    }

    func handleForegroundResume() {
        queue.async { [weak self] in
            self?.ensureListenersLocked()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownMuxConnection()
            self.usbListener?.cancel()
            self.usbListener = nil
            self.localListener?.cancel()
            self.localListener = nil
            self.localPort = 0
        }
    }

    /// Sends a 17-byte binary pointer datagram directly on the USB TCP_NODELAY wire (<0.5ms).
    func sendPointerPacket(_ packet17: Data) -> Bool {
        let conn: NWConnection? = stateLock.withLock {
            isAuthenticated ? activeMuxConn : nil
        }
        guard let conn else { return false }
        writeMuxFrame(conn: conn, type: Self.framePointer, streamID: 0, payload: packet17)
        return true
    }

    private func ensureListenersLocked() {
        if localListener == nil {
            let tcpOpts = NWProtocolTCP.Options()
            tcpOpts.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOpts)
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            if let listener = try? NWListener(using: params) {
                listener.stateUpdateHandler = { [weak self] st in
                    guard let self else { return }
                    switch st {
                    case .ready:
                        self.localPort = Int(listener.port?.rawValue ?? 0)
                        let (ready, tok) = self.stateLock.withLock { (self.isAuthenticated, self.currentToken) }
                        if ready && self.localPort > 0 {
                            self.notifyState(connected: true, port: self.localPort, forToken: tok)
                        }
                    case .failed:
                        listener.cancel()
                        if self.localListener === listener {
                            self.localListener = nil
                            self.localPort = 0
                        }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in
                    self?.handleNewLocalClient(conn)
                }
                localListener = listener
                listener.start(queue: queue)
            }
        }

        if usbListener == nil {
            let tcpOpts = NWProtocolTCP.Options()
            tcpOpts.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOpts)
            params.allowLocalEndpointReuse = true
            if let port = NWEndpoint.Port(rawValue: Self.usbListenPort),
               let listener = try? NWListener(using: params, on: port) {
                listener.stateUpdateHandler = { [weak self] st in
                    guard let self else { return }
                    if case .failed = st {
                        listener.cancel()
                        if self.usbListener === listener {
                            self.usbListener = nil
                        }
                        self.queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                            self?.ensureListenersLocked()
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in
                    self?.handleIncomingUSBMux(conn)
                }
                usbListener = listener
                listener.start(queue: queue)
            }
        }
    }

    private func handleIncomingUSBMux(_ conn: NWConnection) {
        let hasTok = stateLock.withLock { hasToken }
        guard hasTok else {
            conn.cancel()
            return
        }

        teardownMuxConnection()
        stateLock.withLock {
            activeMuxConn = conn
            isAuthenticated = false
        }

        conn.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.readMuxHeader(conn: conn)
            case .failed, .cancelled:
                let isCurrent = self.stateLock.withLock { self.activeMuxConn === conn }
                if isCurrent {
                    self.teardownMuxConnection()
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func readMuxHeader(conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 9, maximumLength: 9) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let isCurrent = self.stateLock.withLock { self.activeMuxConn === conn }
            guard isCurrent else { return }
            guard let data, data.count == 9, error == nil else {
                self.teardownMuxConnection()
                return
            }

            let ftype = data[data.startIndex]
            let sid = self.readUInt32BE(data, at: data.startIndex + 1)
            let length = Int(self.readUInt32BE(data, at: data.startIndex + 5))
            guard length <= 8 * 1024 * 1024 else {
                self.teardownMuxConnection()
                return
            }

            if length == 0 {
                self.handleMuxFrame(conn: conn, type: ftype, streamID: sid, payload: Data())
                if isComplete {
                    self.teardownMuxConnection()
                } else {
                    self.readMuxHeader(conn: conn)
                }
            } else {
                self.readMuxBody(conn: conn, type: ftype, streamID: sid, remaining: length, acc: Data(capacity: length))
            }
        }
    }

    private func readMuxBody(conn: NWConnection, type: UInt8, streamID: UInt32, remaining: Int, acc: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let isCurrent = self.stateLock.withLock { self.activeMuxConn === conn }
            guard isCurrent else { return }
            guard let data, !data.isEmpty, error == nil else {
                self.teardownMuxConnection()
                return
            }

            var buf = acc
            buf.append(data)
            let left = remaining - data.count
            if left > 0 {
                if isComplete {
                    self.teardownMuxConnection()
                } else {
                    self.readMuxBody(conn: conn, type: type, streamID: streamID, remaining: left, acc: buf)
                }
            } else {
                self.handleMuxFrame(conn: conn, type: type, streamID: streamID, payload: buf)
                if isComplete {
                    self.teardownMuxConnection()
                } else {
                    self.readMuxHeader(conn: conn)
                }
            }
        }
    }

    private func handleMuxFrame(conn: NWConnection, type: UInt8, streamID: UInt32, payload: Data) {
        switch type {
        case Self.frameHello:
            let (expected, tok) = stateLock.withLock { (tokenTag8, currentToken) }
            guard payload.count >= 8, payload.prefix(8) == expected else {
                teardownMuxConnection()
                return
            }
            writeMuxFrame(conn: conn, type: Self.frameHello, streamID: 0, payload: expected)
            stateLock.withLock { isAuthenticated = true }
            if localPort > 0 {
                notifyState(connected: true, port: localPort, forToken: tok)
            }

        case Self.frameData:
            if let local = localStreams[streamID], !payload.isEmpty {
                local.send(content: payload, completion: .contentProcessed { _ in })
            }

        case Self.frameClose:
            if let local = localStreams.removeValue(forKey: streamID) {
                local.cancel()
            }

        case Self.framePing:
            writeMuxFrame(conn: conn, type: Self.framePong, streamID: 0, payload: Data())

        case Self.framePong:
            break

        default:
            break
        }
    }

    private func handleNewLocalClient(_ localConn: NWConnection) {
        let mux: NWConnection? = stateLock.withLock {
            isAuthenticated ? activeMuxConn : nil
        }
        guard let mux else {
            localConn.cancel()
            return
        }

        let sid = nextStreamID
        nextStreamID &+= 1
        if nextStreamID == 0 { nextStreamID = 1 }
        localStreams[sid] = localConn

        localConn.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.writeMuxFrame(conn: mux, type: Self.frameOpen, streamID: sid, payload: Data())
                self.pumpLocalClient(localConn: localConn, streamID: sid, mux: mux)
            case .failed, .cancelled:
                if self.localStreams.removeValue(forKey: sid) != nil {
                    self.writeMuxFrame(conn: mux, type: Self.frameClose, streamID: sid, payload: Data())
                }
            default:
                break
            }
        }
        localConn.start(queue: queue)
    }

    private func pumpLocalClient(localConn: NWConnection, streamID: UInt32, mux: NWConnection) {
        localConn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.writeMuxFrame(conn: mux, type: Self.frameData, streamID: streamID, payload: data)
            }
            if isComplete || error != nil {
                if self.localStreams.removeValue(forKey: streamID) != nil {
                    self.writeMuxFrame(conn: mux, type: Self.frameClose, streamID: streamID, payload: Data())
                }
                localConn.cancel()
                return
            }
            self.pumpLocalClient(localConn: localConn, streamID: streamID, mux: mux)
        }
    }

    private func writeMuxFrame(conn: NWConnection, type: UInt8, streamID: UInt32, payload: Data) {
        var packet = Data(capacity: 9 + payload.count)
        packet.append(type)
        var sidBE = streamID.bigEndian
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &sidBE) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenBE) { packet.append(contentsOf: $0) }
        if !payload.isEmpty {
            packet.append(payload)
        }
        conn.send(content: packet, completion: .idempotent)
    }

    private func teardownMuxConnection() {
        let (oldConn, wasAuthed, tok): (NWConnection?, Bool, String) = stateLock.withLock {
            let c = activeMuxConn
            let a = isAuthenticated
            let t = currentToken
            activeMuxConn = nil
            isAuthenticated = false
            return (c, a, t)
        }
        oldConn?.cancel()
        for (_, st) in localStreams {
            st.cancel()
        }
        localStreams.removeAll()
        if wasAuthed {
            notifyState(connected: false, port: 0, forToken: tok)
        }
    }

    private func notifyState(connected: Bool, port: Int, forToken: String) {
        let cb = onStateChanged
        DispatchQueue.main.async {
            cb?(connected, port, forToken)
        }
    }

    private func readUInt32BE(_ data: Data, at idx: Int) -> UInt32 {
        (UInt32(data[idx]) << 24)
            | (UInt32(data[idx + 1]) << 16)
            | (UInt32(data[idx + 2]) << 8)
            | UInt32(data[idx + 3])
    }
}

// MARK: - Apple Native Peer-to-Peer AWDL Bridge (includePeerToPeer = true)
// Discovers Mac's `_livingroom-p2p._tcp` Bonjour service directly over Apple AWDL (AirDrop/Sidecar
// Wi-Fi Direct), verifies the pairing token before promoting, and exposes:
//   - Local loopback proxy `127.0.0.1:<localPort>` -> AWDL TCP (HTTP / WS / 60fps Screen Sharing)
//   - Direct AWDL UDP channel -> Mac's P2P UDP forwarder (120Hz binary trackpad datagrams)

final class P2PDirectBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "livingroom.p2p.ios", qos: .userInteractive)
    private let stateLock = NSLock()

    private var token: String = ""
    private var tokenDigest8: Data = Data(count: 8)
    private var browser: NWBrowser?
    private var localListener: NWListener?
    private var localPort: Int = 0

    private var verifiedEndpoint: NWEndpoint?
    private var verifiedName: String = ""
    private var verifiedUDPPort: UInt16 = 0
    private var udpConn: NWConnection?
    private var udpReady = false
    private var udpTargetHostKey: String = ""
    private var udpLastHost: NWEndpoint.Host?
    private var udpPendingProbes: [Data] = []
    private var lastUDPPingSentAt: TimeInterval = 0
    private var udpGeneration: UInt64 = 0
    private var udpLivenessWork: DispatchWorkItem?
    private var udpRetryWorkItems: [DispatchWorkItem] = []
    private var udpPendingRetryCount: Int = 0
    private var lastDiscoveryKickAt: TimeInterval = 0
    private var probingNames: Set<String> = []
    private var rejectedTokenNames: Set<String> = []
    private var latestResults: Set<NWBrowser.Result> = []
    private var knownResultNames: Set<String> = []
    private var probeRetryCount: Int = 0
    private let maxProbeRetries: Int = 2
    private var hadRetryableFailureInRound: Bool = false
    private var retryWorkItem: DispatchWorkItem?
    private var probeGeneration: UInt64 = 0
    private var activePairs: [ObjectIdentifier: LocalToP2PPair] = [:]

    /// (ready, localPort, peerName, udpOK, forToken)
    var onStateChanged: ((Bool, Int, String, Bool, String) -> Void)?

    func updateToken(_ newToken: String) {
        let trimmed = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = Data(SHA256.hash(data: Data(trimmed.utf8)).prefix(8))
        queue.async { [weak self] in
            guard let self else { return }
            let changed = self.token != trimmed
            self.token = trimmed
            self.tokenDigest8 = digest
            if changed {
                self.probeGeneration &+= 1
                self.cancelRetryLocked()
                self.clearVerifiedPeerLocked()
                self.probingNames.removeAll()
                self.rejectedTokenNames.removeAll()
                self.latestResults.removeAll()
                self.knownResultNames.removeAll()
                self.probeRetryCount = 0
                self.hadRetryableFailureInRound = false
                if !trimmed.isEmpty {
                    self.restartBrowserLocked()
                }
            }
        }
    }

    func start() {
        queue.async { [weak self] in
            self?.ensureStartedLocked()
        }
    }

    func handleForegroundResume() {
        queue.async { [weak self] in
            guard let self else { return }
            self.ensureStartedLocked()
            guard !self.token.isEmpty else { return }
            if self.verifiedEndpoint == nil {
                self.probeRetryCount = 0
                self.cancelRetryLocked()
                if self.hasProbeableCandidatesLocked() {
                    self.probeUnverifiedResultsLocked()
                } else if self.latestResults.isEmpty {
                    // Re-kick Bonjour AWDL discovery cleanly after iOS background suspension.
                    self.restartBrowserLocked()
                }
            } else if let conn = self.udpConn {
                // Re-verify AWDL UDP liveness on resume; if dead (e.g. interface changed while asleep),
                // drop back to WebSocket immediately so mouse input can NEVER blackhole.
                self.sendAWDLUDPPingLocked(conn: conn, gen: self.udpGeneration, enforceTimeout: true)
            }
        }
    }

    /// Re-kicks AWDL discovery/probing when the Mac switched Wi-Fi or after temporary cold-start
    /// probe exhaustion, throttled so it never creates background chatter.
    func kickDiscoveryIfUnverified(force: Bool = false) {
        queue.async { [weak self] in
            guard let self, !self.token.isEmpty else { return }
            guard self.verifiedEndpoint == nil else {
                // Peer is verified, but if UDP is still unready (or tore down after an error), gently recover it.
                let isReady = self.stateLock.withLock { self.udpReady }
                if !isReady {
                    let now = ProcessInfo.processInfo.systemUptime
                    if let conn = self.udpConn {
                        if force || now - self.lastUDPPingSentAt >= 3.0 {
                            self.sendAWDLUDPPingLocked(conn: conn, gen: self.udpGeneration, enforceTimeout: false)
                        }
                    } else if let host = self.udpLastHost, self.verifiedUDPPort > 0, (force || now - self.lastUDPPingSentAt >= 3.0) {
                        self.setupAWDLUDPLocked(host: host, port: self.verifiedUDPPort)
                    }
                }
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard force || (now - self.lastDiscoveryKickAt >= 8.0) else { return }
            self.lastDiscoveryKickAt = now
            self.ensureStartedLocked()
            self.probeRetryCount = 0
            self.cancelRetryLocked()
            if self.hasProbeableCandidatesLocked() {
                self.probeUnverifiedResultsLocked()
            } else {
                self.restartBrowserLocked()
            }
        }
    }

    /// Invoked when an active AWDL WebSocket tunnel failed or timed out so stale `verifiedEndpoint`
    /// never keeps preempting a healthy Tailscale/Ponte connection. Re-probes asynchronously and
    /// only re-promotes once a fresh end-to-end `/api/debug` HTTP 200 succeeds.
    func invalidateVerifiedAndReprobe() {
        queue.async { [weak self] in
            guard let self else { return }
            self.probeGeneration &+= 1
            self.cancelRetryLocked()
            self.clearVerifiedPeerLocked()
            self.probingNames.removeAll()
            self.probeRetryCount = 0
            self.hadRetryableFailureInRound = false
            guard !self.token.isEmpty else { return }
            self.lastDiscoveryKickAt = ProcessInfo.processInfo.systemUptime
            if self.hasProbeableCandidatesLocked() {
                self.probeUnverifiedResultsLocked()
            } else {
                self.restartBrowserLocked()
            }
        }
    }

    /// Resets transient probe budgets when physical Wi-Fi / cellular state changes on the client.
    func handleNetworkChange() {
        queue.async { [weak self] in
            guard let self, !self.token.isEmpty else { return }
            self.probeRetryCount = 0
            self.cancelRetryLocked()
            if self.verifiedEndpoint == nil {
                self.lastDiscoveryKickAt = ProcessInfo.processInfo.systemUptime
                if self.hasProbeableCandidatesLocked() {
                    self.probeUnverifiedResultsLocked()
                } else {
                    self.restartBrowserLocked()
                }
            } else if let conn = self.udpConn {
                self.sendAWDLUDPPingLocked(conn: conn, gen: self.udpGeneration, enforceTimeout: true)
            } else if let host = self.udpLastHost, self.verifiedUDPPort > 0 {
                self.setupAWDLUDPLocked(host: host, port: self.verifiedUDPPort)
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.probeGeneration &+= 1
            self.cancelRetryLocked()
            self.browser?.cancel()
            self.browser = nil
            self.latestResults.removeAll()
            self.knownResultNames.removeAll()
            self.probingNames.removeAll()
            self.rejectedTokenNames.removeAll()
            self.probeRetryCount = 0
            self.clearVerifiedPeerLocked()
            self.localListener?.cancel()
            self.localListener = nil
            self.localPort = 0
        }
    }

    private func cancelRetryLocked() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
    }

    private func hasProbeableCandidatesLocked() -> Bool {
        latestResults.contains { res in
            guard case let .service(name, _, _, _) = res.endpoint else { return false }
            return !rejectedTokenNames.contains(name)
        }
    }

    func sendUDP(_ packet17: Data) -> Bool {
        let conn: NWConnection? = stateLock.withLock {
            udpReady ? udpConn : nil
        }
        guard let conn else { return false }
        conn.send(content: packet17, completion: .idempotent)
        return true
    }

    private func ensureStartedLocked() {
        if localListener == nil {
            let tcpOpts = NWProtocolTCP.Options()
            tcpOpts.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOpts)
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            if let listener = try? NWListener(using: params) {
                listener.stateUpdateHandler = { [weak self] st in
                    guard let self else { return }
                    switch st {
                    case .ready:
                        self.localPort = Int(listener.port?.rawValue ?? 0)
                        if self.verifiedEndpoint != nil && self.localPort > 0 {
                            self.notifyState(ready: true, port: self.localPort, name: self.verifiedName, udp: self.udpReady, forToken: self.token)
                        }
                    case .failed:
                        listener.cancel()
                        if self.localListener === listener {
                            self.localListener = nil
                            self.localPort = 0
                        }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] conn in
                    self?.handleLocalClientLocked(conn)
                }
                localListener = listener
                listener.start(queue: queue)
            }
        }

        if browser == nil {
            restartBrowserLocked()
        }
    }

    private func restartBrowserLocked() {
        browser?.cancel()
        browser = nil

        let browseParams = NWParameters()
        browseParams.includePeerToPeer = true
        let desc = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_livingroom-p2p._tcp", domain: nil)
        let b = NWBrowser(for: desc, using: browseParams)

        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.browser === b else { return }
            self.handleBrowseResultsLocked(results)
        }
        b.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            if case .failed = st {
                b.cancel()
                if self.browser === b { self.browser = nil }
                self.queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.ensureStartedLocked()
                }
            }
        }
        browser = b
        b.start(queue: queue)
    }

    private func handleBrowseResultsLocked(_ results: Set<NWBrowser.Result>) {
        latestResults = results
        let currentNames: Set<String> = Set(results.compactMap { res in
            if case let .service(name, _, _, _) = res.endpoint { return name }
            return nil
        })

        // Check if currently verified peer disappeared
        if let current = verifiedEndpoint {
            let stillPresent = results.contains(where: { $0.endpoint == current })
            if !stillPresent {
                clearVerifiedPeerLocked()
                probeRetryCount = 0
            }
        }

        // Only reset bounded retry budget when a new Bonjour peer appears
        if !currentNames.subtracting(knownResultNames).isEmpty {
            probeRetryCount = 0
            cancelRetryLocked()
        }
        knownResultNames = currentNames

        guard verifiedEndpoint == nil, !token.isEmpty else { return }
        probeUnverifiedResultsLocked()
    }

    private func probeUnverifiedResultsLocked() {
        guard verifiedEndpoint == nil, !token.isEmpty else { return }
        if probingNames.isEmpty { hadRetryableFailureInRound = false }
        let generation = probeGeneration
        for res in latestResults {
            guard case let .service(name, _, _, _) = res.endpoint else { continue }
            if probingNames.contains(name) || rejectedTokenNames.contains(name) { continue }
            var udpPort: UInt16 = 0
            if case let .bonjour(txt) = res.metadata, let raw = txt["udp"], let p = UInt16(raw) {
                udpPort = p
            }
            probingNames.insert(name)
            probePeerTokenLocked(endpoint: res.endpoint, name: name, udpPort: udpPort, token: token, generation: generation)
        }
    }

    /// Probes `/api/debug` with Bearer token asynchronously over AWDL (never blocks LAN/Tailscale startup)
    /// to ensure we ONLY auto-connect to our own paired Mac. Uses a 6.0s timeout + at most 2 bounded
    /// retries on transient cold-start wakeups (zero permanent background polling).
    private func probePeerTokenLocked(endpoint: NWEndpoint, name: String, udpPort: UInt16, token: String, generation: UInt64) {
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVoice
        let conn = NWConnection(to: endpoint, using: params)

        var finished = false
        let finishProbe: (Bool, NWEndpoint?, Bool) -> Void = { [weak self] ok, resolvedPeer, retryable in
            guard let self, !finished else { return }
            finished = true
            conn.cancel()
            guard generation == self.probeGeneration, self.token == token else { return }
            self.probingNames.remove(name)
            guard self.verifiedEndpoint == nil else { return }
            guard self.latestResults.contains(where: { $0.endpoint == endpoint }) else {
                self.probeUnverifiedResultsLocked()
                return
            }

            if ok {
                self.cancelRetryLocked()
                self.probeRetryCount = 0
                self.hadRetryableFailureInRound = false
                self.verifiedEndpoint = endpoint
                self.verifiedName = name
                self.verifiedUDPPort = udpPort
                if udpPort > 0, case let .hostPort(host, _) = resolvedPeer {
                    self.setupAWDLUDPLocked(host: host, port: udpPort)
                }
                if self.localPort > 0 {
                    self.notifyState(ready: true, port: self.localPort, name: name, udp: self.udpReady, forToken: token)
                }
                return
            }

            if retryable {
                self.hadRetryableFailureInRound = true
            } else {
                self.rejectedTokenNames.insert(name)
            }

            // Bounded cold-start retry (max 2 retries, 3s apart) when AWDL radio woke slowly — never polls forever.
            if self.hadRetryableFailureInRound
                && self.probingNames.isEmpty
                && self.retryWorkItem == nil
                && self.probeRetryCount < self.maxProbeRetries
                && self.hasProbeableCandidatesLocked() {
                self.hadRetryableFailureInRound = false
                self.probeRetryCount += 1
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.retryWorkItem = nil
                    guard self.probeGeneration == generation,
                          self.verifiedEndpoint == nil,
                          !self.token.isEmpty else { return }
                    self.probeUnverifiedResultsLocked()
                }
                self.retryWorkItem = work
                self.queue.asyncAfter(deadline: .now() + 3.0, execute: work)
            }
        }

        queue.asyncAfter(deadline: .now() + 6.0) {
            finishProbe(false, nil, true)
        }

        conn.stateUpdateHandler = { st in
            switch st {
            case .ready:
                let req = "GET /api/debug HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                    if err != nil {
                        finishProbe(false, nil, true)
                        return
                    }
                    conn.receive(minimumIncompleteLength: 12, maximumLength: 512) { data, _, _, rerr in
                        if rerr == nil, let data, let text = String(data: data, encoding: .utf8) {
                            if text.hasPrefix("HTTP/1.1 200") || text.hasPrefix("HTTP/1.0 200") {
                                finishProbe(true, conn.currentPath?.remoteEndpoint, false)
                            } else if text.hasPrefix("HTTP/1.1 401") || text.hasPrefix("HTTP/1.0 401")
                                || text.hasPrefix("HTTP/1.1 403") || text.hasPrefix("HTTP/1.0 403") {
                                // Different Mac (token mismatch): never waste retries on it.
                                finishProbe(false, nil, false)
                            } else {
                                finishProbe(false, nil, true)
                            }
                        } else {
                            finishProbe(false, nil, true)
                        }
                    }
                })
            case .failed, .cancelled:
                finishProbe(false, nil, true)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func makeUDPPingPacketLocked() -> Data {
        var pkt = Data(capacity: 17)
        pkt.append(tokenDigest8)
        pkt.append(0) // opcode 0 = authenticated UDP PING
        var nonce = UInt64.random(in: 1...UInt64.max).bigEndian
        withUnsafeBytes(of: &nonce) { pkt.append(contentsOf: $0) }
        return pkt
    }

    private func setUDPReadyLocked(_ ready: Bool) {
        let changed: Bool = stateLock.withLock {
            let diff = udpReady != ready
            udpReady = ready
            return diff
        }
        if changed && verifiedEndpoint != nil && localPort > 0 {
            notifyState(ready: true, port: localPort, name: verifiedName, udp: ready, forToken: token)
        }
    }

    private func cancelUDPRetriesLocked() {
        udpRetryWorkItems.forEach { $0.cancel() }
        udpRetryWorkItems.removeAll()
        udpPendingRetryCount = 0
    }

    private func scheduleUDPRetriesLocked(conn: NWConnection, gen: UInt64, delays: [TimeInterval]) {
        cancelUDPRetriesLocked()
        udpPendingRetryCount = delays.count
        for delay in delays {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.udpGeneration == gen else { return }
                self.udpPendingRetryCount = max(0, self.udpPendingRetryCount - 1)
                if self.udpPendingRetryCount == 0 {
                    self.udpRetryWorkItems.removeAll()
                }
                let alreadyReady = self.stateLock.withLock { self.udpReady }
                guard !alreadyReady else { return }
                self.sendAWDLUDPPingLocked(conn: conn, gen: gen, enforceTimeout: false)
            }
            udpRetryWorkItems.append(work)
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Re-binds AWDL UDP whenever a live TCP tunnel resolves a different peer host/interface
    /// (e.g. unplugging USB moves the Bonjour peer from `fe80::...%en10` to `fe80::...%awdl0`,
    /// or macOS rotates AWDL's link-local IPv6 address).
    private func refreshAWDLUDPTargetLocked(resolvedPeer: NWEndpoint?) {
        guard verifiedEndpoint != nil, verifiedUDPPort > 0,
              case let .hostPort(host, _) = resolvedPeer else { return }
        let hostKey = "\(host)"
        if hostKey != udpTargetHostKey || udpConn == nil {
            setupAWDLUDPLocked(host: host, port: verifiedUDPPort)
        } else {
            let isReady = stateLock.withLock { udpReady }
            if !isReady, let conn = udpConn {
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastUDPPingSentAt >= 0.25 {
                    sendAWDLUDPPingLocked(conn: conn, gen: udpGeneration, enforceTimeout: false)
                    if udpPendingRetryCount == 0 {
                        scheduleUDPRetriesLocked(conn: conn, gen: udpGeneration, delays: [1.0, 2.5])
                    }
                }
            }
        }
    }

    private func setupAWDLUDPLocked(host: NWEndpoint.Host, port: UInt16) {
        udpLivenessWork?.cancel()
        udpLivenessWork = nil
        cancelUDPRetriesLocked()
        udpGeneration &+= 1
        let gen = udpGeneration
        udpTargetHostKey = "\(host)"
        udpLastHost = host
        udpPendingProbes.removeAll()
        lastUDPPingSentAt = 0

        udpConn?.cancel()
        stateLock.withLock {
            udpConn = nil
            udpReady = false
        }
        if verifiedEndpoint != nil && localPort > 0 {
            notifyState(ready: true, port: localPort, name: verifiedName, udp: false, forToken: token)
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let params = NWParameters.udp
        params.includePeerToPeer = true
        // Benchmarked on cross-Wi-Fi AWDL: .interactiveVideo avoids WMM AC_VO 330ms double-spikes
        // and cuts median RTT from ~12.2ms to ~6.5ms with far less reordering.
        params.serviceClass = .interactiveVideo
        let conn = NWConnection(host: host, port: nwPort, using: params)

        conn.viabilityUpdateHandler = { [weak self] isViable in
            guard let self, self.udpGeneration == gen else { return }
            if !isViable {
                self.udpLivenessWork?.cancel()
                self.udpLivenessWork = nil
                self.cancelUDPRetriesLocked()
                self.udpPendingProbes.removeAll()
                self.setUDPReadyLocked(false)
            } else {
                let isReady = self.stateLock.withLock { self.udpReady }
                let now = ProcessInfo.processInfo.systemUptime
                // Avoid colliding with the immediate .ready PING (<1ms earlier) and avoid redundant probes when ready.
                if !isReady && (now - self.lastUDPPingSentAt) >= 0.15 {
                    self.sendAWDLUDPPingLocked(conn: conn, gen: gen, enforceTimeout: false)
                }
            }
        }

        conn.stateUpdateHandler = { [weak self] st in
            guard let self, self.udpGeneration == gen else { return }
            switch st {
            case .ready:
                // NEVER trust NWConnection.ready alone for UDP (it goes .ready without any handshake).
                // Only promote udpReady = true after receiving a real end-to-end authenticated PONG!
                self.receiveUDPPongLoopLocked(conn: conn, gen: gen)
                self.sendAWDLUDPPingLocked(conn: conn, gen: gen, enforceTimeout: false)
                // Bounded retries spanning cross-Wi-Fi AWDL channel-hop wakeups (cancelled on first PONG).
                self.scheduleUDPRetriesLocked(conn: conn, gen: gen, delays: [0.6, 1.8, 4.0])
            case .failed, .cancelled:
                self.udpLivenessWork?.cancel()
                self.udpLivenessWork = nil
                self.cancelUDPRetriesLocked()
                self.udpTargetHostKey = ""
                self.udpPendingProbes.removeAll()
                self.stateLock.withLock {
                    if self.udpConn === conn { self.udpConn = nil }
                }
                self.setUDPReadyLocked(false)
            default:
                break
            }
        }
        stateLock.withLock { udpConn = conn }
        conn.start(queue: queue)
    }

    private func sendAWDLUDPPingLocked(conn: NWConnection, gen: UInt64, enforceTimeout: Bool) {
        guard udpGeneration == gen, !token.isEmpty else { return }
        if enforceTimeout {
            // Fresh liveness verification (e.g. after resume or network change): invalidate all
            // prior pre-change nonces so a delayed stale PONG can never cancel the new timeout.
            udpPendingProbes.removeAll()
        }
        let ping = makeUDPPingPacketLocked()
        udpPendingProbes.append(ping)
        if udpPendingProbes.count > 8 {
            udpPendingProbes.removeFirst(udpPendingProbes.count - 8)
        }
        lastUDPPingSentAt = ProcessInfo.processInfo.systemUptime
        conn.send(content: ping, completion: .idempotent)

        if enforceTimeout {
            udpLivenessWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.udpGeneration == gen else { return }
                self.udpLivenessWork = nil
                // Discard expired probes so a late PONG after timeout cannot falsely re-enable dead UDP.
                self.udpPendingProbes.removeAll()
                self.setUDPReadyLocked(false)
            }
            udpLivenessWork = work
            queue.asyncAfter(deadline: .now() + 1.2, execute: work)
        }
    }

    private func receiveUDPPongLoopLocked(conn: NWConnection, gen: UInt64) {
        conn.receiveMessage { [weak self] content, _, _, error in
            guard let self, self.udpGeneration == gen else { return }
            if let content, content.count == 17, self.udpPendingProbes.contains(content) {
                self.udpLivenessWork?.cancel()
                self.udpLivenessWork = nil
                self.cancelUDPRetriesLocked()
                self.udpPendingProbes.removeAll()
                self.setUDPReadyLocked(true)
            }
            if error != nil {
                // Tear down the dead UDP connection cleanly so future TCP/recovery hooks recreate it with a fresh reader.
                self.udpLivenessWork?.cancel()
                self.udpLivenessWork = nil
                self.cancelUDPRetriesLocked()
                self.udpPendingProbes.removeAll()
                self.udpTargetHostKey = ""
                conn.cancel()
                self.stateLock.withLock {
                    if self.udpConn === conn { self.udpConn = nil }
                }
                self.setUDPReadyLocked(false)
                return
            }
            self.receiveUDPPongLoopLocked(conn: conn, gen: gen)
        }
    }

    private func handleLocalClientLocked(_ localConn: NWConnection) {
        guard let peerEndpoint = verifiedEndpoint else {
            localConn.cancel()
            return
        }
        var pairRef: LocalToP2PPair?
        let pair = LocalToP2PPair(
            local: localConn,
            peerEndpoint: peerEndpoint,
            queue: queue,
            onRemoteReady: { [weak self] resolvedPeer in
                self?.refreshAWDLUDPTargetLocked(resolvedPeer: resolvedPeer)
            },
            onClose: { [weak self] in
                if let p = pairRef {
                    self?.activePairs.removeValue(forKey: ObjectIdentifier(p))
                }
            }
        )
        pairRef = pair
        activePairs[ObjectIdentifier(pair)] = pair
        pair.start()
    }

    private func clearVerifiedPeerLocked() {
        let had = verifiedEndpoint != nil
        verifiedEndpoint = nil
        verifiedName = ""
        verifiedUDPPort = 0
        udpGeneration &+= 1
        udpLivenessWork?.cancel()
        udpLivenessWork = nil
        cancelUDPRetriesLocked()
        udpTargetHostKey = ""
        udpLastHost = nil
        udpPendingProbes.removeAll()
        lastUDPPingSentAt = 0
        udpConn?.cancel()
        stateLock.withLock {
            udpConn = nil
            udpReady = false
        }
        let pairs = Array(activePairs.values)
        activePairs.removeAll()
        pairs.forEach { $0.closeBoth() }
        if had {
            notifyState(ready: false, port: 0, name: "", udp: false, forToken: token)
        }
    }

    private func notifyState(ready: Bool, port: Int, name: String, udp: Bool, forToken: String) {
        let cb = onStateChanged
        DispatchQueue.main.async {
            cb?(ready, port, name, udp, forToken)
        }
    }
}

// MARK: - Bonjour LAN Auto-Discovery & Token Verifier (_livingroom._tcp)
// Single shared `_livingroom._tcp` browser that both populates the manual device picker AND
// asynchronously verifies paired Macs with the active Bearer token to auto-promote dynamic
// DHCP LAN IPv4 addresses to Tier 2 (direct LAN Wi-Fi + 120Hz UDP) even if the saved profile
// only stored a Tailscale IP or an office-network IP.

final class BonjourLANBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "livingroom.lan.bonjour", qos: .utility)

    private var token: String = ""
    private var browser: NWBrowser?
    private var latestResults: Set<NWBrowser.Result> = []
    private var knownResultNames: Set<String> = []
    private var probingNames: Set<String> = []
    private var rejectedTokenNames: Set<String> = []

    private var verifiedEndpoint: NWEndpoint?
    private var verifiedHost: String = ""
    private var verifiedPort: Int = 0
    private var verifiedName: String = ""

    private var probeRetryCount: Int = 0
    private let maxProbeRetries: Int = 2
    private var hadRetryableFailureInRound: Bool = false
    private var retryWorkItem: DispatchWorkItem?
    private var probeGeneration: UInt64 = 0
    private var networkEpoch: UInt64 = 0

    var onDiscoveredChanged: (([DiscoveredMac]) -> Void)?
    /// (ready, ipv4Host, port, peerName, forToken, networkEpoch)
    var onVerifiedChanged: ((Bool, String, Int, String, String, UInt64) -> Void)?

    func updateToken(_ newToken: String) {
        let trimmed = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async { [weak self] in
            guard let self else { return }
            let changed = self.token != trimmed
            self.token = trimmed
            if changed {
                self.probeGeneration &+= 1
                self.cancelRetryLocked()
                self.clearVerifiedPeerLocked(emit: false)
                self.probingNames.removeAll()
                self.rejectedTokenNames.removeAll()
                self.probeRetryCount = 0
                self.hadRetryableFailureInRound = false
                if !trimmed.isEmpty {
                    if self.browser == nil {
                        self.restartBrowserLocked()
                    } else if !self.latestResults.isEmpty {
                        self.probeUnverifiedResultsLocked()
                    }
                }
            }
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.browser == nil {
                self.restartBrowserLocked()
            } else if self.verifiedEndpoint == nil && !self.token.isEmpty {
                self.probeRetryCount = 0
                self.cancelRetryLocked()
                if self.hasProbeableCandidatesLocked() {
                    self.probeUnverifiedResultsLocked()
                }
            }
        }
    }

    func handleForegroundResume() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.browser == nil {
                self.restartBrowserLocked()
                return
            }
            guard !self.token.isEmpty else { return }
            if self.verifiedEndpoint == nil {
                self.probeRetryCount = 0
                self.cancelRetryLocked()
                if self.hasProbeableCandidatesLocked() {
                    self.probeUnverifiedResultsLocked()
                } else if self.latestResults.isEmpty {
                    self.restartBrowserLocked()
                }
            }
        }
    }

    /// Invoked when physical Wi-Fi / subnet changes so any stale DHCP IP from the previous network
    /// is discarded immediately and Bonjour resolves fresh IPv4 endpoints on the new LAN.
    func handleNetworkChange(epoch: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            self.networkEpoch = epoch
            self.probeGeneration &+= 1
            self.cancelRetryLocked()
            self.clearVerifiedPeerLocked(emit: false)
            self.probingNames.removeAll()
            self.rejectedTokenNames.removeAll()
            self.latestResults.removeAll()
            self.knownResultNames.removeAll()
            self.probeRetryCount = 0
            self.hadRetryableFailureInRound = false
            self.restartBrowserLocked()
        }
    }

    /// Invoked when the verified Bonjour LAN IP failed to connect (e.g., router reassigned DHCP IP).
    func invalidateVerifiedAndReprobe() {
        queue.async { [weak self] in
            guard let self else { return }
            self.probeGeneration &+= 1
            self.cancelRetryLocked()
            self.clearVerifiedPeerLocked(emit: true)
            self.probingNames.removeAll()
            self.probeRetryCount = 0
            self.hadRetryableFailureInRound = false
            guard !self.token.isEmpty else { return }
            if self.hasProbeableCandidatesLocked() {
                self.probeUnverifiedResultsLocked()
            } else {
                self.restartBrowserLocked()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.probeGeneration &+= 1
            self.cancelRetryLocked()
            self.browser?.cancel()
            self.browser = nil
            self.latestResults.removeAll()
            self.knownResultNames.removeAll()
            self.probingNames.removeAll()
            self.rejectedTokenNames.removeAll()
            self.probeRetryCount = 0
            self.clearVerifiedPeerLocked(emit: false)
        }
    }

    private func cancelRetryLocked() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
    }

    private func hasProbeableCandidatesLocked() -> Bool {
        latestResults.contains { res in
            guard case let .service(name, _, _, _) = res.endpoint else { return false }
            return !rejectedTokenNames.contains(name)
        }
    }

    private func restartBrowserLocked() {
        browser?.cancel()
        browser = nil

        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: "_livingroom._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.browser === b else { return }
            self.handleBrowseResultsLocked(results)
        }
        b.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            if case .failed = st {
                b.cancel()
                if self.browser === b { self.browser = nil }
                self.queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.start()
                }
            }
        }
        browser = b
        b.start(queue: queue)
    }

    private func handleBrowseResultsLocked(_ results: Set<NWBrowser.Result>) {
        latestResults = results
        let found: [DiscoveredMac] = results.compactMap { res in
            if case let .service(name, _, _, _) = res.endpoint {
                return DiscoveredMac(name: name, endpoint: res.endpoint)
            }
            return nil
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let discCb = onDiscoveredChanged
        DispatchQueue.main.async {
            discCb?(found)
        }

        let currentNames = Set(found.map(\.name))
        if let current = verifiedEndpoint {
            let stillPresent = results.contains(where: { $0.endpoint == current })
            if !stillPresent {
                clearVerifiedPeerLocked(emit: true)
                probeRetryCount = 0
            }
        }

        if !currentNames.subtracting(knownResultNames).isEmpty {
            probeRetryCount = 0
            cancelRetryLocked()
        }
        knownResultNames = currentNames

        guard verifiedEndpoint == nil, !token.isEmpty else { return }
        probeUnverifiedResultsLocked()
    }

    private func probeUnverifiedResultsLocked() {
        guard verifiedEndpoint == nil, !token.isEmpty else { return }
        if probingNames.isEmpty { hadRetryableFailureInRound = false }
        let generation = probeGeneration
        let epoch = networkEpoch
        for res in latestResults {
            guard case let .service(name, _, _, _) = res.endpoint else { continue }
            if probingNames.contains(name) || rejectedTokenNames.contains(name) { continue }
            probingNames.insert(name)
            probePeerTokenLocked(endpoint: res.endpoint, name: name, token: token, generation: generation, epoch: epoch)
        }
    }

    private static func validLANIPv4(from endpoint: NWEndpoint?) -> (String, Int)? {
        guard case let .hostPort(host, port) = endpoint else { return nil }
        let portInt = Int(port.rawValue)
        guard portInt > 0 else { return nil }
        let rawHost = "\(host)".components(separatedBy: "%").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawHost.isEmpty else { return nil }
        var addr = in_addr()
        guard inet_pton(AF_INET, rawHost, &addr) == 1 else { return nil }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        let o1 = (hostOrder >> 24) & 0xFF
        let o2 = (hostOrder >> 16) & 0xFF
        // Exclude unspecified, loopback (127.0.0.0/8), and CGNAT/Tailscale (100.64.0.0/10)
        if o1 == 0 || o1 == 127 || (o1 == 100 && (o2 & 0xC0) == 64) {
            return nil
        }
        return (rawHost, portInt)
    }

    private func probePeerTokenLocked(endpoint: NWEndpoint, name: String, token: String, generation: UInt64, epoch: UInt64) {
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        params.includePeerToPeer = false
        if let ipOpts = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ipOpts.version = .v4
        }
        let conn = NWConnection(to: endpoint, using: params)

        var finished = false
        let finishProbe: (Bool, String, Int, Bool) -> Void = { [weak self] ok, resolvedHost, resolvedPort, retryable in
            guard let self, !finished else { return }
            finished = true
            conn.cancel()
            guard generation == self.probeGeneration, epoch == self.networkEpoch, self.token == token else { return }
            self.probingNames.remove(name)
            guard self.verifiedEndpoint == nil else { return }
            guard self.latestResults.contains(where: { $0.endpoint == endpoint }) else {
                self.probeUnverifiedResultsLocked()
                return
            }

            if ok && !resolvedHost.isEmpty && resolvedPort > 0 {
                self.cancelRetryLocked()
                self.probeRetryCount = 0
                self.hadRetryableFailureInRound = false
                self.verifiedEndpoint = endpoint
                self.verifiedHost = resolvedHost
                self.verifiedPort = resolvedPort
                self.verifiedName = name
                self.notifyVerified(ready: true, host: resolvedHost, port: resolvedPort, name: name, forToken: token, epoch: epoch)
                return
            }

            if retryable {
                self.hadRetryableFailureInRound = true
            } else {
                self.rejectedTokenNames.insert(name)
            }

            if self.hadRetryableFailureInRound
                && self.probingNames.isEmpty
                && self.retryWorkItem == nil
                && self.probeRetryCount < self.maxProbeRetries
                && self.hasProbeableCandidatesLocked() {
                self.hadRetryableFailureInRound = false
                self.probeRetryCount += 1
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.retryWorkItem = nil
                    guard self.probeGeneration == generation,
                          self.verifiedEndpoint == nil,
                          !self.token.isEmpty else { return }
                    self.probeUnverifiedResultsLocked()
                }
                self.retryWorkItem = work
                self.queue.asyncAfter(deadline: .now() + 2.5, execute: work)
            }
        }

        queue.asyncAfter(deadline: .now() + 4.0) {
            finishProbe(false, "", 0, true)
        }

        conn.stateUpdateHandler = { st in
            switch st {
            case .ready:
                guard let (ip, port) = Self.validLANIPv4(from: conn.currentPath?.remoteEndpoint) else {
                    finishProbe(false, "", 0, true)
                    return
                }
                let req = "GET /api/debug HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(req.utf8), completion: .contentProcessed { err in
                    if err != nil {
                        finishProbe(false, "", 0, true)
                        return
                    }
                    conn.receive(minimumIncompleteLength: 12, maximumLength: 512) { data, _, _, rerr in
                        if rerr == nil, let data, let text = String(data: data, encoding: .utf8) {
                            if text.hasPrefix("HTTP/1.1 200") || text.hasPrefix("HTTP/1.0 200") {
                                finishProbe(true, ip, port, false)
                            } else if text.hasPrefix("HTTP/1.1 401") || text.hasPrefix("HTTP/1.0 401")
                                || text.hasPrefix("HTTP/1.1 403") || text.hasPrefix("HTTP/1.0 403") {
                                finishProbe(false, "", 0, false)
                            } else {
                                finishProbe(false, "", 0, true)
                            }
                        } else {
                            finishProbe(false, "", 0, true)
                        }
                    }
                })
            case .failed, .cancelled:
                finishProbe(false, "", 0, true)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func clearVerifiedPeerLocked(emit: Bool) {
        let had = verifiedEndpoint != nil || !verifiedHost.isEmpty
        verifiedEndpoint = nil
        verifiedHost = ""
        verifiedPort = 0
        verifiedName = ""
        if emit && had {
            notifyVerified(ready: false, host: "", port: 0, name: "", forToken: token, epoch: networkEpoch)
        }
    }

    private func notifyVerified(ready: Bool, host: String, port: Int, name: String, forToken: String, epoch: UInt64) {
        let cb = onVerifiedChanged
        DispatchQueue.main.async {
            cb?(ready, host, port, name, forToken, epoch)
        }
    }
}

private final class LocalToP2PPair {
    private let local: NWConnection
    private let remote: NWConnection
    private let queue: DispatchQueue
    private var closed = false
    private var onRemoteReady: ((NWEndpoint?) -> Void)?
    private var onClose: (() -> Void)?

    init(
        local: NWConnection,
        peerEndpoint: NWEndpoint,
        queue: DispatchQueue,
        onRemoteReady: @escaping (NWEndpoint?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.local = local
        self.queue = queue
        self.onRemoteReady = onRemoteReady
        self.onClose = onClose
        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOpts)
        params.includePeerToPeer = true
        params.serviceClass = .interactiveVoice
        self.remote = NWConnection(to: peerEndpoint, using: params)
    }

    func start() {
        local.stateUpdateHandler = { [weak self] st in
            if case .failed = st { self?.closeBoth() }
            else if case .cancelled = st { self?.closeBoth() }
        }
        remote.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.onRemoteReady?(self.remote.currentPath?.remoteEndpoint)
                self.onRemoteReady = nil
                self.pump(from: self.local, to: self.remote)
                self.pump(from: self.remote, to: self.local)
            case .failed, .cancelled:
                self.closeBoth()
            default:
                break
            }
        }
        local.start(queue: queue)
        remote.start(queue: queue)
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
        guard !closed else { return }
        closed = true
        local.cancel()
        remote.cancel()
        onClose?()
        onClose = nil
    }
}
