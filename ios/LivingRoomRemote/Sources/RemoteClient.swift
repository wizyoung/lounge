import Combine
import CryptoKit
import Darwin
import Foundation
import Network
import UIKit

struct DiscoveredMac: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var endpoint: NWEndpoint
}

enum ActiveTransport: Equatable {
    case usb       // Native Apple usbmuxd USB-C reverse tunnel (<1ms)
    case lanUDP    // Direct LAN Wi-Fi + 120Hz UDP pointer
    case p2pUDP    // Apple AWDL Peer-to-Peer + 120Hz UDP pointer
    case p2pWS     // Apple AWDL Peer-to-Peer TCP/WS fallback
    case lanWS     // Direct LAN Wi-Fi TCP/WS
    case tailscale // Tailscale mesh tunnel
    case tunnel    // Off-LAN private subnet tunnel (non-Tailscale)
    case ponte     // Surge Ponte remote mesh
    case offline

    var badgeText: String {
        switch self {
        case .usb: return "USB"
        case .lanUDP: return "局域网"
        case .p2pUDP: return "AWDL 隔空"
        case .p2pWS: return "AWDL WS"
        case .lanWS: return "局域网 WS"
        case .tailscale: return "Tailscale"
        case .tunnel: return "内网隧道"
        case .ponte: return "Surge Ponte"
        case .offline: return "重连中"
        }
    }

    var detailText: String {
        switch self {
        case .usb: return "USB-C 有线直连（<1ms）"
        case .lanUDP: return "局域网直连（UDP 120Hz）"
        case .p2pUDP: return "隔空点对点直连（AWDL UDP 120Hz）"
        case .p2pWS: return "隔空点对点直连（AWDL WebSocket）"
        case .lanWS: return "局域网直连（WebSocket）"
        case .tailscale: return "Tailscale 隧道直连"
        case .tunnel: return "内网隧道直连"
        case .ponte: return "Surge Ponte 远程通道"
        case .offline: return "等待连接"
        }
    }
}

enum ManualRouteSelection: Equatable, Hashable {
    case usb
    case lan(host: String, port: Int)
    case awdl
    case tailscale(host: String, port: Int)
    case ponte(host: String, port: Int)

    var displayName: String {
        switch self {
        case .usb: return "USB 有线"
        case .lan: return "局域网"
        case .awdl: return "AWDL 隔空"
        case .tailscale(let host, _):
            return RemoteClient.isExplicitTailscaleAddress(host) ? "Tailscale" : "内网隧道"
        case .ponte: return "Surge Ponte"
        }
    }

    var systemImage: String {
        switch self {
        case .usb: return "cable.connector"
        case .lan: return "wifi"
        case .awdl: return "dot.radiowaves.left.and.right"
        case .tailscale: return "network"
        case .ponte: return "globe.asia.australia.fill"
        }
    }
}

struct SelectableRouteOption: Identifiable, Equatable {
    let selection: ManualRouteSelection
    let title: String
    let subtitle: String
    let systemImage: String
    let isReady: Bool
    let isCurrentlyActive: Bool
    var id: ManualRouteSelection { selection }
}

@MainActor
final class RemoteClient: ObservableObject {
    @Published var state = TVState()
    @Published var interaction = InteractionInfo()
    @Published var connected = false
    @Published var udpActive = false
    @Published var lastError: String? = nil
    @Published var toast: String? = nil
    @Published var discovered: [DiscoveredMac] = []

    // Auto-priority direct transports (Priority: USB > LAN UDP > AWDL P2P > Surge Ponte)
    @Published var usbConnected = false
    @Published var usbLocalPort = 0
    @Published var p2pAvailable = false
    @Published var p2pLocalPort = 0
    @Published var p2pPeerName = ""
    @Published var p2pUDPActive = false
    @Published var bonjourLANHost = ""
    @Published var bonjourLANPort = 0
    @Published var bonjourLANPeerName = ""
    @Published var activeTransport: ActiveTransport = .offline
    @Published var activeHost: String = ""
    @Published var activePort: Int = 47831
    @Published var activeRouteKey: String = ""
    @Published private(set) var manualRouteSelection: ManualRouteSelection? = nil
    @Published private(set) var isSearchingManualAWDL: Bool = false
    @Published var clamshellKeepaliveActive: Bool = false
    @Published var isManuallyDisconnected: Bool = false

    var isRouteManuallyPinned: Bool { manualRouteSelection != nil }
    var manualRouteDisplayLabel: String { manualRouteSelection?.displayName ?? "自动优选" }

    // Multi-Mac device profiles (supports switching seamlessly between 2+ Macs)
    @Published var profiles: [SavedMacProfile] = []
    @Published var activeProfileID: String = ""
    @Published var runningApps: [MacRunningApp] = []

    #if targetEnvironment(macCatalyst)
    @Published var allowSelfLoopbackOverride: Bool = false

    private static let localMachineNames: Set<String> = {
        var names = Set<String>()
        func addName(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !clean.isEmpty else { return }
            names.insert(clean)
            if clean.hasSuffix(".local") {
                names.insert(String(clean.dropLast(".local".count)))
            }
        }
        addName(ProcessInfo.processInfo.hostName)
        var buf = [CChar](repeating: 0, count: 256)
        if gethostname(&buf, buf.count) == 0 {
            addName(String(cString: buf))
        }
        return names
    }()

    private static func currentLocalIPv4Addresses() -> Set<String> {
        var result = Set<String>(["127.0.0.1", "localhost", "::1"])
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    result.insert(String(cString: hostBuf))
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return result
    }

    /// True when the Mac Catalyst remote client is pointing back at the SAME Mac running it
    /// (which would cause a cursor feedback loop / jitter if pointer injection were active).
    var isSelfLoopback: Bool {
        let localIPs = Self.currentLocalIPv4Addresses()
        let checkHosts = activeHost.isEmpty || activeHost == "127.0.0.1"
            ? configuredHosts
            : [activeHost]
        for h in checkHosts {
            let cleanHost = Self.splitHostPort(h, defaultPort: tcpPort).host.lowercased()
            if cleanHost.isEmpty { continue }
            if localIPs.contains(cleanHost) {
                return true
            }
            let strippedLocal = cleanHost.hasSuffix(".local") ? String(cleanHost.dropLast(".local".count)) : cleanHost
            let strippedPonte = cleanHost.hasSuffix(".sgponte") ? String(cleanHost.dropLast(".sgponte".count)) : cleanHost
            if Self.localMachineNames.contains(cleanHost)
                || Self.localMachineNames.contains(strippedLocal)
                || Self.localMachineNames.contains(strippedPonte) {
                return true
            }
        }
        if let remoteHost = state.hostName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !remoteHost.isEmpty {
            let stripped = remoteHost.hasSuffix(".local") ? String(remoteHost.dropLast(".local".count)) : remoteHost
            if Self.localMachineNames.contains(remoteHost) || Self.localMachineNames.contains(stripped) {
                return true
            }
        }
        return false
    }

    var selfLoopbackProtected: Bool {
        isSelfLoopback && !allowSelfLoopbackOverride
    }
    #else
    var isSelfLoopback: Bool { false }
    var selfLoopbackProtected: Bool { false }
    #endif

    var activeProfile: SavedMacProfile? {
        profiles.first(where: { $0.id == activeProfileID })
    }

    var activeDeviceDisplayName: String {
        if let p = activeProfile {
            return p.displayName
        }
        if let hn = state.hostName, !hn.isEmpty {
            return hn
        }
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanHost.isEmpty ? "Lounge" : cleanHost
    }

    private var isSwitchingProfile = false
    private static let profilesDefaultsKey = "lr.profiles.v1"
    private static let activeProfileDefaultsKey = "lr.activeProfileID"
    private static let legacyProfileDefaultsKey = "lr.legacyProfileID"

    var isPonteHost: Bool {
        let target = activeHost.isEmpty ? host : activeHost
        return Self.isPonteAddress(target)
    }

    nonisolated static func isPonteAddress(_ rawHost: String) -> Bool {
        splitHostPort(rawHost, defaultPort: 47831).host.lowercased().hasSuffix(".sgponte")
    }

    nonisolated static func urlHostLiteral(_ rawHost: String) -> String {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") && !trimmed.hasPrefix("[") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    nonisolated static func isExplicitTailscaleAddress(_ rawHost: String) -> Bool {
        let clean = splitHostPort(rawHost, defaultPort: 47831).host.lowercased()
        if clean.hasSuffix(".ts.net") || clean.hasPrefix("fd7a:115c:a1e0:") {
            return true
        }
        var targetAddr = in_addr()
        guard inet_pton(AF_INET, clean, &targetAddr) == 1 else { return false }
        let val = UInt32(bigEndian: targetAddr.s_addr)
        let o1 = (val >> 24) & 0xFF
        let o2 = (val >> 16) & 0xFF
        return o1 == 100 && (o2 & 0xC0) == 64
    }

    /// Parses optional `host:port` (preserving bare IPv6 literals) cleanly without breaking hostnames.
    nonisolated static func splitHostPort(_ raw: String, defaultPort: Int) -> (host: String, port: Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", defaultPort) }
        if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
            let h = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let rest = trimmed[trimmed.index(after: closeIdx)...]
            if rest.hasPrefix(":"), let p = Int(rest.dropFirst()), p > 0 {
                return (h, p)
            }
            return (h, defaultPort)
        }
        if let colon = trimmed.firstIndex(of: ":"),
           trimmed.lastIndex(of: ":") == colon,
           let p = Int(trimmed[trimmed.index(after: colon)...]),
           p > 0 {
            return (String(trimmed[..<colon]), p)
        }
        return (trimmed, defaultPort)
    }

    /// Human-readable address kind label for the multi-address editor UI.
    static func addressKindTag(for rawHost: String) -> String {
        let h = splitHostPort(rawHost, defaultPort: 47831).host.lowercased()
        if h.hasSuffix(".sgponte") { return "Surge Ponte" }
        if h.hasSuffix(".ts.net") || h.hasPrefix("fd7a:115c:a1e0:") { return "Tailscale" }
        var addr = in_addr()
        if inet_pton(AF_INET, h, &addr) == 1 {
            let val = UInt32(bigEndian: addr.s_addr)
            let o1 = (val >> 24) & 0xFF
            let o2 = (val >> 16) & 0xFF
            if o1 == 100 && (o2 & 0xC0) == 64 { return "Tailscale" }
            if o1 == 10 || (o1 == 172 && (16...31).contains(o2)) || (o1 == 192 && o2 == 168) {
                return "局域网 / Tailscale"
            }
        }
        return "直连"
    }

    /// All configured addresses for the active Mac (primary + optional backup addresses), deduplicated.
    var configuredHosts: [String] {
        SavedMacProfile.normalizeHostList([host] + extraHosts)
    }

    /// Best host to reach Apple Screen Sharing (port 5900) for unlocking Mac lock screen.
    var unlockTargetHost: String {
        if !activeHost.isEmpty && activeHost != "127.0.0.1" {
            return Self.splitHostPort(activeHost, defaultPort: tcpPort).host
        }
        if let first = configuredHosts.first {
            return Self.splitHostPort(first, defaultPort: tcpPort).host
        }
        return host
    }

    // Persisted connection settings (fixed ports: TCP 47831, UDP 47832; works on LAN, USB, AWDL, Tailscale & Surge Ponte)
    @Published var host: String {
        didSet {
            UserDefaults.standard.set(host, forKey: "lr.host")
            routeCooldownUntil.removeAll()
            if oldValue != host {
                releaseClamshellKeepalive()
                #if targetEnvironment(macCatalyst)
                allowSelfLoopbackOverride = false
                #endif
            }
        }
    }
    @Published var extraHosts: [String] = []
    @Published var tcpPort: Int {
        didSet { UserDefaults.standard.set(tcpPort, forKey: "lr.tcpPort") }
    }
    @Published var udpPort: Int {
        didSet { UserDefaults.standard.set(udpPort, forKey: "lr.udpPort") }
    }
    private var normalizedToken: String {
        token.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Published var token: String {
        didSet {
            let trimmedOld = oldValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedNew = normalizedToken
            UserDefaults.standard.set(trimmedNew, forKey: "lr.token")
            tokenDigest8 = Self.computeTag(trimmedNew)
            if trimmedOld != trimmedNew {
                // Synchronously clear previous Mac's dynamic direct routes before connect() runs
                // so stale AWDL/USB/Bonjour routes from another Mac never get attempted and
                // poisoned into a 30s route cooldown.
                usbConnected = false
                usbLocalPort = 0
                p2pAvailable = false
                p2pLocalPort = 0
                p2pPeerName = ""
                p2pUDPActive = false
                bonjourLANHost = ""
                bonjourLANPort = 0
                bonjourLANPeerName = ""
                lastVerifiedUSBPort = 0
                lastVerifiedP2PIdentity = ""
                lastVerifiedBonjourKey = ""
            }
            #if !targetEnvironment(macCatalyst)
            usbBridge.updateToken(trimmedNew)
            #endif
            p2pBridge.updateToken(trimmedNew)
            bonjourLANBridge.updateToken(trimmedNew)
        }
    }
    @Published var preferUDP: Bool {
        didSet {
            UserDefaults.standard.set(preferUDP, forKey: "lr.preferUDP")
            guard !isSwitchingProfile else { return }
            syncActiveProfileFlags()
            if preferUDP && currentRouteKind == .lan && !activeHost.isEmpty {
                setupUDP()
            } else {
                closeUDP()
            }
            refreshPublishedTransport()
        }
    }
    @Published var autoDirectTransport: Bool {
        didSet {
            UserDefaults.standard.set(autoDirectTransport, forKey: "lr.autoDirectTransport")
            guard !isSwitchingProfile else { return }
            syncActiveProfileFlags()
            if !autoDirectTransport, let pinned = manualRouteSelection, (pinned == .usb || pinned == .awdl) {
                clearManualRouteState()
            }
            routeCooldownUntil.removeAll()
            evaluatePreferredRoute(forceReconnect: true)
        }
    }
    @Published var trackpadSensitivity: Double {
        didSet {
            UserDefaults.standard.set(trackpadSensitivity, forKey: "lr.trackpadSensitivity")
        }
    }

    private let usbBridge = USBDirectBridge()
    private let p2pBridge = P2PDirectBridge()
    private let bonjourLANBridge = BonjourLANBridge()
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "lr.net.pathmonitor", qos: .utility)
    @Published private(set) var isCellularOnlyPath: Bool = false
    private var lastPhysicalENSignature: String = ""
    private var manualAWDLSearchTask: Task<Void, Never>?
    private var manualRouteFailureCount: Int = 0
    private var manualRouteEverConnected: Bool = false
    private var manualRouteConnectedAt: TimeInterval = 0
    private var pendingManualConnectToast: String? = nil
    private var clamshellKeepalive: RFBKeepaliveSession?
    private var clamshellKeepaliveAttachedAt: TimeInterval = 0
    private var clamshellBackgroundReleaseTask: Task<Void, Never>?
    #if !targetEnvironment(macCatalyst)
    private var backgroundKeepaliveTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif
    private var routeCooldownUntil: [String: TimeInterval] = [:]
    private let routeCooldownSec: TimeInterval = 30.0
    private var lastCooldownReset: TimeInterval = 0
    private var lastVerifiedUSBPort: Int = 0
    private var lastVerifiedP2PIdentity: String = ""
    private var lastVerifiedBonjourKey: String = ""
    private var bonjourNetworkEpoch: UInt64 = 0
    private var pointerAbsSeq: UInt32 = 0

    private func nextPointerAbsSeq() -> UInt32 {
        pointerAbsSeq &+= 1
        if pointerAbsSeq == 0 {
            pointerAbsSeq = 1
        }
        return pointerAbsSeq
    }

    private enum RouteKind: String {
        case usb, lan, p2p, ponte
    }
    private var currentRouteKind: RouteKind = .lan
    private var currentRouteTier: Int = 99

    private var tokenDigest8 = Data(count: 8)
    private var wsTask: URLSessionWebSocketTask?
    private var hasReceivedStateOnCurrentSocket = false
    private let session: URLSession
    private var udpConn: NWConnection?
    private let udpQueue = DispatchQueue(label: "lr.udp.pointer", qos: .userInteractive)
    private var udpProbeGeneration: UInt64 = 0
    private var udpExpectedPong: Data = Data()
    private var reconnectTask: Task<Void, Never>?
    private var routeFailoverTask: Task<Void, Never>?
    private var higherTierRecheckTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var lastWSVolumeSendTime: TimeInterval = 0
    private var pendingWSVolume: Int? = nil
    private var volumeFlushTask: Task<Void, Never>?
    private var wsMoveInFlight: Bool = false
    private var wsPendingMoveDX: Double = 0
    private var wsPendingMoveDY: Double = 0
    private var activeWSDrag: Bool = false

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)

        let savedHost = UserDefaults.standard.string(forKey: "lr.host") ?? ""
        let savedTCP = UserDefaults.standard.integer(forKey: "lr.tcpPort")
        let savedUDP = UserDefaults.standard.integer(forKey: "lr.udpPort")
        let savedToken = (UserDefaults.standard.string(forKey: "lr.token") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let savedPrefUDP = UserDefaults.standard.object(forKey: "lr.preferUDP") as? Bool ?? true
        let savedAutoDirect = UserDefaults.standard.object(forKey: "lr.autoDirectTransport") as? Bool ?? true
        let savedSens = UserDefaults.standard.object(forKey: "lr.trackpadSensitivity") as? Double ?? 1.45

        var loadedProfiles: [SavedMacProfile] = []
        if let rawData = UserDefaults.standard.data(forKey: Self.profilesDefaultsKey),
           let decoded = try? JSONDecoder().decode([SavedMacProfile].self, from: rawData) {
            loadedProfiles = decoded.map { p in
                var copy = p
                copy.token = p.token.trimmingCharacters(in: .whitespacesAndNewlines)
                return copy
            }
        }
        var loadedActiveID = UserDefaults.standard.string(forKey: Self.activeProfileDefaultsKey) ?? ""

        // Zero-loss automatic migration for existing single-Mac installations
        if loadedProfiles.isEmpty && !savedHost.isEmpty && !savedToken.isEmpty {
            let legacyUser = UserDefaults.standard.string(forKey: "lr.macUser") ?? ""
            let initialName = Self.defaultProfileName(for: savedHost)
            let migrated = SavedMacProfile(
                name: initialName,
                host: savedHost,
                tcpPort: savedTCP > 0 ? savedTCP : 47831,
                udpPort: savedUDP > 0 ? savedUDP : 47832,
                token: savedToken,
                username: legacyUser,
                preferUDP: savedPrefUDP,
                autoDirectTransport: savedAutoDirect
            )
            loadedProfiles = [migrated]
            loadedActiveID = migrated.id
            UserDefaults.standard.set(migrated.id, forKey: Self.legacyProfileDefaultsKey)
            if let enc = try? JSONEncoder().encode(loadedProfiles) {
                UserDefaults.standard.set(enc, forKey: Self.profilesDefaultsKey)
            }
            UserDefaults.standard.set(loadedActiveID, forKey: Self.activeProfileDefaultsKey)
        }

        let selectedProfile = loadedProfiles.first(where: { $0.id == loadedActiveID }) ?? loadedProfiles.first
        if let p = selectedProfile {
            loadedActiveID = p.id
            let list = p.allHosts
            self.host = list.first ?? p.host
            self.extraHosts = Array(list.dropFirst())
            self.tcpPort = p.tcpPort > 0 ? p.tcpPort : 47831
            self.udpPort = p.udpPort > 0 ? p.udpPort : 47832
            self.token = p.token.trimmingCharacters(in: .whitespacesAndNewlines)
            self.preferUDP = p.preferUDP
            self.autoDirectTransport = p.autoDirectTransport
        } else {
            self.host = savedHost
            self.extraHosts = []
            self.tcpPort = savedTCP > 0 ? savedTCP : 47831
            self.udpPort = savedUDP > 0 ? savedUDP : 47832
            self.token = savedToken
            self.preferUDP = savedPrefUDP
            self.autoDirectTransport = savedAutoDirect
        }

        self.profiles = loadedProfiles
        self.activeProfileID = loadedActiveID
        self.trackpadSensitivity = max(0.6, min(2.8, savedSens))
        self.tokenDigest8 = Self.computeTag(self.token)
        self.activeHost = self.host
        self.activePort = self.tcpPort

        setupDirectTransports()
        startBonjourDiscovery()
        if (!self.host.isEmpty || self.autoDirectTransport) && !self.token.isEmpty {
            evaluatePreferredRoute(forceReconnect: true)
        }
    }

    private func setupDirectTransports() {
        #if !targetEnvironment(macCatalyst)
        usbBridge.onStateChanged = { [weak self] isConn, port, forToken in
            Task { @MainActor [weak self] in
                guard let self, forToken == self.normalizedToken else { return }
                let wasUSB = self.usbConnected
                self.usbConnected = isConn && port > 0
                self.usbLocalPort = isConn ? port : 0
                if self.usbConnected {
                    if self.lastVerifiedUSBPort != port {
                        self.lastVerifiedUSBPort = port
                        self.clearCooldowns(withPrefix: "usb:")
                    }
                    if !wasUSB && self.autoDirectTransport {
                        Haptics.shared.success()
                    }
                }
                self.evaluatePreferredRoute(forceReconnect: false)
            }
        }
        usbBridge.updateToken(normalizedToken)
        usbBridge.start()
        #endif

        p2pBridge.onStateChanged = { [weak self] ready, port, name, udpOK, forToken in
            Task { @MainActor [weak self] in
                guard let self, forToken == self.normalizedToken else { return }
                self.p2pAvailable = ready && port > 0
                self.p2pLocalPort = ready ? port : 0
                self.p2pPeerName = ready ? name : ""
                self.p2pUDPActive = ready && udpOK
                if self.p2pAvailable {
                    let identity = "\(port)|\(name)"
                    if self.lastVerifiedP2PIdentity != identity {
                        // Freshly verified AWDL peer for the active Mac: clear stale cooldowns,
                        // while preserving active cooldown if the exact same peer just failed WS.
                        self.lastVerifiedP2PIdentity = identity
                        self.clearCooldowns(withPrefix: "p2p:")
                    }
                    if self.manualRouteSelection == .awdl && self.isSearchingManualAWDL {
                        self.manualAWDLSearchTask?.cancel()
                        self.manualAWDLSearchTask = nil
                        self.isSearchingManualAWDL = false
                        self.clearCooldowns(withPrefix: "p2p:")
                        self.evaluatePreferredRoute(forceReconnect: true)
                        return
                    }
                }
                self.evaluatePreferredRoute(forceReconnect: false)
            }
        }
        p2pBridge.updateToken(normalizedToken)
        p2pBridge.start()

        bonjourLANBridge.onDiscoveredChanged = { [weak self] found in
            Task { @MainActor [weak self] in
                self?.discovered = found
            }
        }
        bonjourLANBridge.onVerifiedChanged = { [weak self] ready, lanHost, lanPort, name, forToken, epoch in
            Task { @MainActor [weak self] in
                guard let self, forToken == self.normalizedToken, epoch == self.bonjourNetworkEpoch else { return }
                self.bonjourLANHost = ready ? lanHost : ""
                self.bonjourLANPort = ready ? lanPort : 0
                self.bonjourLANPeerName = ready ? name : ""
                if ready && !lanHost.isEmpty && lanPort > 0 {
                    let key = "lan:\(lanHost.lowercased()):\(lanPort)"
                    if self.lastVerifiedBonjourKey != key {
                        // Only clear cooldown when Bonjour resolved a NEW IP/port (e.g. DHCP changed
                        // or network/Mac switched), preventing HTTP-ok/WS-fail reconnect loops.
                        self.lastVerifiedBonjourKey = key
                        self.routeCooldownUntil.removeValue(forKey: key)
                    }
                }
                self.evaluatePreferredRoute(forceReconnect: false)
            }
        }
        bonjourLANBridge.updateToken(normalizedToken)
        bonjourLANBridge.start()

        lastPhysicalENSignature = Self.physicalENIPv4Signature()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let cellularOnly = path.usesInterfaceType(.cellular)
                && !path.usesInterfaceType(.wifi)
                && !path.usesInterfaceType(.wiredEthernet)
            let sig = Self.physicalENIPv4Signature()
            Task { @MainActor [weak self] in
                guard let self else { return }
                let cellularChanged = self.isCellularOnlyPath != cellularOnly
                let subnetChanged = self.lastPhysicalENSignature != sig
                self.isCellularOnlyPath = cellularOnly
                self.lastPhysicalENSignature = sig
                if cellularChanged || subnetChanged {
                    self.objectWillChange.send()
                    self.routeCooldownUntil.removeAll()
                    self.bonjourNetworkEpoch &+= 1
                    self.bonjourLANHost = ""
                    self.bonjourLANPort = 0
                    self.bonjourLANPeerName = ""
                    self.lastVerifiedBonjourKey = ""
                    self.bonjourLANBridge.handleNetworkChange(epoch: self.bonjourNetworkEpoch)
                    self.p2pBridge.handleNetworkChange()
                }
                self.evaluatePreferredRoute(forceReconnect: false)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    func handleForegroundResume() {
        #if !targetEnvironment(macCatalyst)
        endBackgroundKeepaliveTask()
        #endif
        clamshellBackgroundReleaseTask?.cancel()
        clamshellBackgroundReleaseTask = nil
        #if !targetEnvironment(macCatalyst)
        usbBridge.handleForegroundResume()
        #endif
        p2pBridge.handleForegroundResume()
        bonjourLANBridge.handleForegroundResume()
        // Allow retrying cooled-down routes on resume (e.g. returning home from cellular/hotel!)
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastCooldownReset > 15.0 {
            lastCooldownReset = now
            routeCooldownUntil.removeAll()
        }
        if !isManuallyDisconnected && !token.isEmpty {
            evaluatePreferredRoute(forceReconnect: !connected)
        } else {
            refreshPublishedTransport()
        }
    }

    /// Requests an Apple-sanctioned ~25-30s UIBackgroundTask grace window so quick app switches
    /// (e.g., swiping out to reply to a message and returning) keep WebSocket, AWDL, and Virtual Display
    /// 100% alive with instant 0ms resume — while still cleanly releasing resources once expired.
    func handleBackgroundTransition() {
        higherTierRecheckTask?.cancel()
        higherTierRecheckTask = nil
        if isSearchingManualAWDL {
            manualAWDLSearchTask?.cancel()
            manualAWDLSearchTask = nil
            isSearchingManualAWDL = false
            if manualRouteSelection == .awdl && !manualRouteEverConnected {
                manualRouteSelection = nil
                pendingManualConnectToast = nil
            }
        }
        #if !targetEnvironment(macCatalyst)
        beginBackgroundKeepaliveTask()
        #endif
        guard clamshellKeepalive != nil else { return }
        clamshellBackgroundReleaseTask?.cancel()
        clamshellBackgroundReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled else { return }
            self.releaseClamshellKeepalive()
        }
    }

    #if !targetEnvironment(macCatalyst)
    private func beginBackgroundKeepaliveTask() {
        guard backgroundKeepaliveTaskID == .invalid else { return }
        backgroundKeepaliveTaskID = UIApplication.shared.beginBackgroundTask(withName: "LoungeSessionKeepalive") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundKeepaliveTask()
            }
        }
    }

    private func endBackgroundKeepaliveTask() {
        guard backgroundKeepaliveTaskID != .invalid else { return }
        let id = backgroundKeepaliveTaskID
        backgroundKeepaliveTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
    #endif

    func attachClamshellKeepalive(_ session: RFBKeepaliveSession) {
        clamshellBackgroundReleaseTask?.cancel()
        clamshellBackgroundReleaseTask = nil
        if let old = clamshellKeepalive, old !== session {
            clamshellKeepalive = nil
            old.stop()
        }
        clamshellKeepalive = session
        clamshellKeepaliveAttachedAt = ProcessInfo.processInfo.systemUptime
        clamshellKeepaliveActive = true
        session.start { [weak self, weak session] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.clamshellKeepalive === session {
                    self.clamshellKeepalive = nil
                    self.clamshellKeepaliveActive = false
                }
            }
        }
    }

    func releaseClamshellKeepalive() {
        clamshellBackgroundReleaseTask?.cancel()
        clamshellBackgroundReleaseTask = nil
        if let current = clamshellKeepalive {
            clamshellKeepalive = nil
            current.stop()
        }
        clamshellKeepaliveActive = false
    }

    private struct RouteCandidate {
        let kind: RouteKind
        let host: String
        let port: Int
        let tier: Int // 1=USB, 2=True LAN, 3=AWDL, 4=Tailscale, 5=Surge Ponte
        var key: String { "\(kind.rawValue):\(host.lowercased()):\(port)" }
    }

    /// Auto-tiers every available path for the active Mac with zero hardcoding:
    ///   Tier 1: USB Direct (<1ms)
    ///   Tier 2: True Local LAN Wi-Fi (same subnet as physical en*)
    ///   Tier 3: Apple AWDL Peer-to-Peer (AirDrop protocol, token-verified)
    ///   Tier 4: Tailscale / Off-LAN Subnet Tunnel
    ///   Tier 5: Surge Ponte (*.sgponte)
    private func rankedRoutes() -> [RouteCandidate] {
        guard !token.isEmpty else { return [] }
        var localLAN: [RouteCandidate] = []
        var tailscale: [RouteCandidate] = []
        var ponte: [RouteCandidate] = []
        var seenKeys = Set<String>()

        for raw in configuredHosts {
            let hp = Self.splitHostPort(raw, defaultPort: tcpPort)
            guard !hp.host.isEmpty else { continue }
            if Self.isPonteAddress(hp.host) {
                let cand = RouteCandidate(kind: .ponte, host: hp.host, port: hp.port, tier: 5)
                if seenKeys.insert(cand.key).inserted { ponte.append(cand) }
            } else if Self.isTailscaleOrOffLanTunnel(host: hp.host, isCellularOnly: isCellularOnlyPath) {
                let cand = RouteCandidate(kind: .lan, host: hp.host, port: hp.port, tier: 4)
                if seenKeys.insert(cand.key).inserted { tailscale.append(cand) }
            } else {
                let cand = RouteCandidate(kind: .lan, host: hp.host, port: hp.port, tier: 2)
                if seenKeys.insert(cand.key).inserted { localLAN.append(cand) }
            }
        }

        if autoDirectTransport && !bonjourLANHost.isEmpty && bonjourLANPort > 0
            && !Self.isTailscaleOrOffLanTunnel(host: bonjourLANHost, isCellularOnly: isCellularOnlyPath) {
            let bonjourCand = RouteCandidate(kind: .lan, host: bonjourLANHost, port: bonjourLANPort, tier: 2)
            localLAN.removeAll { $0.key == bonjourCand.key }
            localLAN.insert(bonjourCand, at: 0)
        }

        var out: [RouteCandidate] = []
        if autoDirectTransport && usbConnected && usbLocalPort > 0 {
            out.append(RouteCandidate(kind: .usb, host: "127.0.0.1", port: usbLocalPort, tier: 1))
        }
        out.append(contentsOf: localLAN)
        if autoDirectTransport && p2pAvailable && p2pLocalPort > 0 {
            out.append(RouteCandidate(kind: .p2p, host: "127.0.0.1", port: p2pLocalPort, tier: 3))
        }
        out.append(contentsOf: tailscale)
        out.append(contentsOf: ponte)
        return out
    }

    var availableRouteOptions: [SelectableRouteOption] {
        guard !token.isEmpty else { return [] }
        let candidates = rankedRoutes()
        var options: [SelectableRouteOption] = []

        if let usb = candidates.first(where: { $0.kind == .usb }) {
            options.append(SelectableRouteOption(
                selection: .usb,
                title: "USB 有线",
                subtitle: "<1ms 有线直连",
                systemImage: "cable.connector",
                isReady: true,
                isCurrentlyActive: connected && activeRouteKey == usb.key
            ))
        }

        for lan in candidates where lan.kind == .lan && lan.tier == 2 {
            let isBonjour = !bonjourLANHost.isEmpty
                && lan.host.lowercased() == bonjourLANHost.lowercased()
                && lan.port == bonjourLANPort
            let addrLabel = lan.port == 47831 ? lan.host : "\(lan.host):\(lan.port)"
            options.append(SelectableRouteOption(
                selection: .lan(host: lan.host.lowercased(), port: lan.port),
                title: "局域网",
                subtitle: isBonjour ? "\(addrLabel) · Bonjour" : addrLabel,
                systemImage: "wifi",
                isReady: true,
                isCurrentlyActive: connected && currentRouteTier == 2 && activeRouteKey == lan.key
            ))
        }

        if autoDirectTransport {
            let p2pCand = candidates.first(where: { $0.kind == .p2p })
            let awdlSubtitle: String
            if p2pCand != nil {
                awdlSubtitle = p2pUDPActive ? "附近就绪 · UDP 120Hz" : "附近就绪"
            } else if isSearchingManualAWDL {
                awdlSubtitle = "正在搜索附近设备…"
            } else {
                awdlSubtitle = "未发现（点击尝试搜索）"
            }
            options.append(SelectableRouteOption(
                selection: .awdl,
                title: "AWDL 隔空",
                subtitle: awdlSubtitle,
                systemImage: "dot.radiowaves.left.and.right",
                isReady: p2pCand != nil,
                isCurrentlyActive: connected && currentRouteKind == .p2p
            ))
        }

        for ts in candidates where ts.kind == .lan && ts.tier == 4 {
            let sel = ManualRouteSelection.tailscale(host: ts.host.lowercased(), port: ts.port)
            let addrLabel = ts.port == 47831 ? ts.host : "\(ts.host):\(ts.port)"
            options.append(SelectableRouteOption(
                selection: sel,
                title: sel.displayName,
                subtitle: addrLabel,
                systemImage: "network",
                isReady: true,
                isCurrentlyActive: connected && currentRouteTier == 4 && activeRouteKey == ts.key
            ))
        }

        for ponte in candidates where ponte.kind == .ponte {
            let addrLabel = ponte.port == 47831 ? ponte.host : "\(ponte.host):\(ponte.port)"
            options.append(SelectableRouteOption(
                selection: .ponte(host: ponte.host.lowercased(), port: ponte.port),
                title: "Surge Ponte",
                subtitle: addrLabel,
                systemImage: "globe.asia.australia.fill",
                isReady: true,
                isCurrentlyActive: connected && currentRouteKind == .ponte && activeRouteKey == ponte.key
            ))
        }

        return options
    }

    private func candidateMatches(_ cand: RouteCandidate, selection: ManualRouteSelection) -> Bool {
        switch selection {
        case .usb:
            return cand.kind == .usb
        case .lan(let h, let p):
            return cand.kind == .lan && cand.tier == 2 && cand.host.lowercased() == h.lowercased() && cand.port == p
        case .awdl:
            return cand.kind == .p2p
        case .tailscale(let h, let p):
            return cand.kind == .lan && cand.tier == 4 && cand.host.lowercased() == h.lowercased() && cand.port == p
        case .ponte(let h, let p):
            return cand.kind == .ponte && cand.host.lowercased() == h.lowercased() && cand.port == p
        }
    }

    private func routeKeyMatchesSelection(key: String, kind: RouteKind, tier: Int, selection: ManualRouteSelection) -> Bool {
        switch selection {
        case .usb:
            return kind == .usb
        case .lan(let h, let p):
            return kind == .lan && tier == 2 && key == "lan:\(h.lowercased()):\(p)"
        case .awdl:
            return kind == .p2p
        case .tailscale(let h, let p):
            return kind == .lan && tier == 4 && key == "lan:\(h.lowercased()):\(p)"
        case .ponte(let h, let p):
            return kind == .ponte && key == "ponte:\(h.lowercased()):\(p)"
        }
    }

    private func clearManualRouteState() {
        manualAWDLSearchTask?.cancel()
        manualAWDLSearchTask = nil
        isSearchingManualAWDL = false
        manualRouteSelection = nil
        manualRouteFailureCount = 0
        manualRouteEverConnected = false
        manualRouteConnectedAt = 0
        pendingManualConnectToast = nil
    }

    /// Temporarily pins the active Mac session to a specific route (in-memory only).
    /// Automatically falls back to Auto priority if the pinned route fails or disappears.
    func selectManualRoute(_ selection: ManualRouteSelection) {
        guard !token.isEmpty else { return }
        manualAWDLSearchTask?.cancel()
        manualAWDLSearchTask = nil
        isSearchingManualAWDL = false
        isManuallyDisconnected = false
        manualRouteFailureCount = 0

        if selection == .awdl && (!p2pAvailable || p2pLocalPort <= 0) {
            guard autoDirectTransport else {
                clearManualRouteState()
                Haptics.shared.error()
                showToast("请先在设备设置中开启「自动优选直连」")
                return
            }
            manualRouteSelection = .awdl
            manualRouteEverConnected = false
            isSearchingManualAWDL = true
            pendingManualConnectToast = "已切换至 AWDL 隔空"
            showToast("正在搜索附近的 AWDL 隔空…")
            p2pBridge.kickDiscoveryIfUnverified(force: true)
            manualAWDLSearchTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(6500))
                guard let self, !Task.isCancelled else { return }
                guard self.manualRouteSelection == .awdl && self.isSearchingManualAWDL else { return }
                self.isSearchingManualAWDL = false
                self.manualAWDLSearchTask = nil
                self.manualRouteSelection = nil
                self.pendingManualConnectToast = nil
                Haptics.shared.error()
                self.showToast("未发现附近的 AWDL 隔空，已恢复自动优选")
                self.evaluatePreferredRoute(forceReconnect: !self.connected)
            }
            return
        }

        let candidates = rankedRoutes()
        guard let target = candidates.first(where: { candidateMatches($0, selection: selection) }) else {
            clearManualRouteState()
            Haptics.shared.error()
            showToast("\(selection.displayName) 当前不可用，已保持自动优选")
            evaluatePreferredRoute(forceReconnect: !connected)
            return
        }

        manualRouteSelection = selection
        routeCooldownUntil.removeValue(forKey: target.key)

        if connected && activeRouteKey == target.key && currentRouteTier == target.tier {
            manualRouteEverConnected = true
            manualRouteConnectedAt = ProcessInfo.processInfo.systemUptime
            pendingManualConnectToast = nil
            higherTierRecheckTask?.cancel()
            higherTierRecheckTask = nil
            refreshPublishedTransport()
            Haptics.shared.success()
            showToast("已临时锁定 \(selection.displayName)")
            return
        }

        manualRouteEverConnected = false
        manualRouteConnectedAt = 0
        pendingManualConnectToast = "已切换至 \(selection.displayName)"
        showToast("正在切换至 \(selection.displayName)…")
        evaluatePreferredRoute(forceReconnect: true)
    }

    func selectAutoRoute() {
        let wasPinned = manualRouteSelection != nil
        clearManualRouteState()
        routeCooldownUntil.removeAll()
        if isManuallyDisconnected {
            isManuallyDisconnected = false
            evaluatePreferredRoute(forceReconnect: true)
        } else {
            evaluatePreferredRoute(forceReconnect: !connected)
        }
        Haptics.shared.success()
        showToast(wasPinned ? "已恢复自动优选" : "当前已是自动优选")
    }

    private func handlePinnedRouteFailure(pinned: ManualRouteSelection, failedKey: String, wasTimeout: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if manualRouteEverConnected && manualRouteConnectedAt > 0 && (now - manualRouteConnectedAt) >= 10.0 {
            manualRouteFailureCount = 0
        }
        manualRouteConnectedAt = 0
        let stillAvailable = rankedRoutes().contains { candidateMatches($0, selection: pinned) }
        if manualRouteEverConnected && !wasTimeout && stillAvailable && manualRouteFailureCount < 1 {
            manualRouteFailureCount += 1
            routeCooldownUntil.removeValue(forKey: failedKey)
            scheduleReconnect(fastFailover: true)
            return
        }
        let wasConnectedBefore = manualRouteEverConnected
        clearManualRouteState()
        Haptics.shared.error()
        showToast(wasConnectedBefore
            ? "\(pinned.displayName) 已断开，已切回自动优选"
            : "\(pinned.displayName) 连接失败，已切回自动优选")
        if wasTimeout {
            evaluatePreferredRoute(forceReconnect: true)
        } else {
            let hasBackupReady = rankedRoutes().contains {
                $0.key != failedKey && (routeCooldownUntil[$0.key] ?? 0) <= now
            }
            scheduleReconnect(fastFailover: hasBackupReady)
        }
    }

    private func clearCooldowns(withPrefix prefix: String) {
        routeCooldownUntil = routeCooldownUntil.filter { !$0.key.hasPrefix(prefix) }
    }

    /// Schedules a single wake-up check when a strictly higher-priority tier (e.g. LAN or AWDL)
    /// is temporarily cooling down while we fell back to Tailscale / Ponte, so the session
    /// automatically promotes back instead of staying stuck on Tailscale forever.
    private func scheduleHigherTierPromotionCheckIfNeeded() {
        higherTierRecheckTask?.cancel()
        higherTierRecheckTask = nil
        guard connected, !isManuallyDisconnected, manualRouteSelection == nil else { return }

        let now = ProcessInfo.processInfo.systemUptime
        routeCooldownUntil = routeCooldownUntil.filter { $0.value > now }

        let candidates = rankedRoutes()
        var hasReadyHigherTier = false
        var earliestExpiry: TimeInterval? = nil
        for cand in candidates where cand.tier < currentRouteTier {
            if let until = routeCooldownUntil[cand.key], until > now {
                if earliestExpiry == nil || until < earliestExpiry! {
                    earliestExpiry = until
                }
            } else {
                hasReadyHigherTier = true
                break
            }
        }

        let waitSec: TimeInterval
        if hasReadyHigherTier {
            // A strictly higher tier finished cooling down while our fallback WS was shaking hands.
            waitSec = 0.05
        } else if let expiry = earliestExpiry {
            waitSec = max(0.3, (expiry - now) + 0.25)
        } else if currentRouteTier >= 4 && autoDirectTransport && !isCellularOnlyPath {
            // While connected over Tailscale / Ponte on Wi-Fi, gently re-kick AWDL discovery
            // so a Mac that switched Wi-Fi recovers back to direct AWDL without restarting the app.
            p2pBridge.kickDiscoveryIfUnverified()
            waitSec = 15.0
        } else {
            return
        }

        higherTierRecheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(waitSec))
            guard let self, !Task.isCancelled else { return }
            self.higherTierRecheckTask = nil
            if self.connected && !self.isManuallyDisconnected {
                if self.currentRouteTier >= 4 && self.autoDirectTransport && !self.isCellularOnlyPath {
                    self.p2pBridge.kickDiscoveryIfUnverified()
                }
                self.evaluatePreferredRoute(forceReconnect: false)
            }
        }
    }

    private func chooseRoute() -> RouteCandidate? {
        let candidates = rankedRoutes()
        guard !candidates.isEmpty else {
            if let pinned = manualRouteSelection, !isSearchingManualAWDL {
                clearManualRouteState()
                Haptics.shared.error()
                showToast("\(pinned.displayName) 不可用，已切回自动优选")
            }
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        routeCooldownUntil = routeCooldownUntil.filter { $0.value > now }

        if let pinned = manualRouteSelection, !isSearchingManualAWDL {
            if let matched = candidates.first(where: { candidateMatches($0, selection: pinned) }) {
                return matched
            }
            clearManualRouteState()
            Haptics.shared.error()
            showToast("\(pinned.displayName) 不可用，已切回自动优选")
        }

        if let best = candidates.first(where: { routeCooldownUntil[$0.key] == nil }) {
            return best
        }
        // Every candidate failed within the cooldown window: clear cooldowns and restart from top tier
        routeCooldownUntil.removeAll()
        return candidates.first
    }

    private func evaluatePreferredRoute(forceReconnect: Bool) {
        if isManuallyDisconnected {
            refreshPublishedTransport()
            return
        }
        guard let target = chooseRoute() else {
            refreshPublishedTransport()
            return
        }

        // Sticky session: while already connected, NEVER thrash between equal-tier addresses.
        // Only promote automatically when a strictly higher-priority tier becomes available
        // (unless the user explicitly pinned a route that differs from the current active route).
        if connected && !forceReconnect {
            if manualRouteSelection != nil && !isSearchingManualAWDL {
                if target.key == activeRouteKey {
                    currentRouteTier = target.tier
                    refreshPublishedTransport()
                    higherTierRecheckTask?.cancel()
                    higherTierRecheckTask = nil
                    return
                }
            } else {
                let liveCandidates = rankedRoutes()
                if let currentLive = liveCandidates.first(where: { $0.key == activeRouteKey }) {
                    currentRouteTier = currentLive.tier
                    if target.tier >= currentLive.tier {
                        refreshPublishedTransport()
                        scheduleHigherTierPromotionCheckIfNeeded()
                        return
                    }
                }
            }
        }

        if forceReconnect || target.key != activeRouteKey || (!connected && wsTask == nil && reconnectTask == nil) {
            currentRouteKind = target.kind
            currentRouteTier = target.tier
            activeHost = target.host
            activePort = target.port
            activeRouteKey = target.key
            connectToActiveRoute()
        } else {
            refreshPublishedTransport()
            scheduleHigherTierPromotionCheckIfNeeded()
        }
    }

    private func refreshPublishedTransport() {
        guard connected else {
            activeTransport = .offline
            return
        }
        switch currentRouteKind {
        case .usb:
            activeTransport = .usb
        case .p2p:
            activeTransport = (preferUDP && p2pUDPActive) ? .p2pUDP : .p2pWS
        case .ponte:
            activeTransport = .ponte
        case .lan:
            if Self.isTailscaleOrOffLanTunnel(host: activeHost, isCellularOnly: isCellularOnlyPath) {
                activeTransport = Self.isExplicitTailscaleAddress(activeHost) ? .tailscale : .tunnel
            } else {
                activeTransport = udpActive ? .lanUDP : .lanWS
            }
        }
    }

    /// Ultra-lightweight, zero-hardcoding check (no timers, no extra probes):
    /// 1) Tailscale MagicDNS (*.ts.net), CGNAT 100.64.0.0/10, or Tailscale IPv6 ULA fd7a:115c:a1e0::/48
    /// 2) RFC1918 private IPv4 reached over cellular (5G/4G) or outside every local en* interface subnet
    private static func isTailscaleOrOffLanTunnel(host rawHost: String, isCellularOnly: Bool) -> Bool {
        let clean = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return false }
        if clean.hasSuffix(".ts.net") || clean.hasPrefix("fd7a:115c:a1e0:") {
            return true
        }
        var targetAddr = in_addr()
        guard inet_pton(AF_INET, clean, &targetAddr) == 1 else {
            return false
        }
        let targetHostOrder = UInt32(bigEndian: targetAddr.s_addr)
        let o1 = (targetHostOrder >> 24) & 0xFF
        let o2 = (targetHostOrder >> 16) & 0xFF

        // RFC 6598 CGNAT 100.64.0.0/10 (standard Tailscale IPv4 range)
        if o1 == 100 && (o2 & 0xC0) == 64 {
            return true
        }

        // Only inspect LAN vs tunnel for RFC 1918 private IPv4 addresses
        let isRFC1918 = (o1 == 10)
            || (o1 == 172 && (16...31).contains(o2))
            || (o1 == 192 && o2 == 168)
        guard isRFC1918 else { return false }

        if isCellularOnly {
            return true
        }

        // Compare target against local physical en* IPv4 subnets (bitmask check via getifaddrs)
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return false }
        defer { freeifaddrs(ifaddrPtr) }

        var sawPhysicalEN = false
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let namePtr = cur.pointee.ifa_name,
               String(cString: namePtr).hasPrefix("en"),
               let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               let nm = cur.pointee.ifa_netmask, nm.pointee.sa_family == UInt8(AF_INET) {
                sawPhysicalEN = true
                let localIP = UInt32(bigEndian: sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                let mask = UInt32(bigEndian: nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr })
                if mask != 0 && (targetHostOrder & mask) == (localIP & mask) {
                    return false // Genuine same-subnet local LAN
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return sawPhysicalEN
    }

    nonisolated private static func physicalENIPv4Signature() -> String {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return "" }
        defer { freeifaddrs(ifaddrPtr) }

        var entries: [String] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let namePtr = cur.pointee.ifa_name,
               let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: namePtr)
                if name.hasPrefix("en") {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        entries.append("\(name)=\(String(cString: hostBuf))")
                    }
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return entries.sorted().joined(separator: ",")
    }

    private static func computeTag(_ token: String) -> Data {
        let digest = SHA256.hash(data: Data(token.utf8))
        return Data(digest.prefix(8))
    }

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.8))
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: - Multi-Mac Profile Management

    private static func defaultProfileName(for rawHost: String) -> String {
        let clean = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return "我的 Mac" }
        if clean.lowercased().hasSuffix(".sgponte") {
            let short = String(clean.dropLast(".sgponte".count))
            return short.isEmpty ? clean : short
        }
        return clean
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: Self.profilesDefaultsKey)
        }
        UserDefaults.standard.set(activeProfileID, forKey: Self.activeProfileDefaultsKey)
    }

    private func syncActiveProfileFlags() {
        guard let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        profiles[idx].preferUDP = preferUDP
        profiles[idx].autoDirectTransport = autoDirectTransport
        persistProfiles()
    }

    func isLegacyProfile(_ profileID: String?) -> Bool {
        guard let id = profileID, !id.isEmpty else { return false }
        return UserDefaults.standard.string(forKey: Self.legacyProfileDefaultsKey) == id
    }

    func pauseConnection() {
        isManuallyDisconnected = true
        clearManualRouteState()
        releaseClamshellKeepalive()
        disconnect(clearReconnect: true)
        lastError = nil
        showToast("已暂时断开「\(activeDeviceDisplayName)」")
    }

    func resumeConnection() {
        isManuallyDisconnected = false
        connect()
        showToast("正在重新连接「\(activeDeviceDisplayName)」")
    }

    func switchProfile(_ profile: SavedMacProfile) {
        isManuallyDisconnected = false
        clearManualRouteState()
        releaseClamshellKeepalive()
        disconnect(clearReconnect: true)

        state = TVState()
        interaction = InteractionInfo()
        lastError = nil
        activeRouteKey = ""
        #if targetEnvironment(macCatalyst)
        allowSelfLoopbackOverride = false
        #endif

        isSwitchingProfile = true
        activeProfileID = profile.id
        let list = profile.allHosts
        host = list.first ?? profile.host
        extraHosts = Array(list.dropFirst())
        tcpPort = profile.tcpPort > 0 ? profile.tcpPort : 47831
        udpPort = profile.udpPort > 0 ? profile.udpPort : 47832
        token = profile.token.trimmingCharacters(in: .whitespacesAndNewlines)
        preferUDP = profile.preferUDP
        autoDirectTransport = profile.autoDirectTransport
        isSwitchingProfile = false
        routeCooldownUntil.removeAll()

        persistProfiles()
        connect()
        Haptics.shared.success()
        showToast("已切换到「\(profile.displayName)」")
    }

    @discardableResult
    func upsertProfile(
        id: String? = nil,
        name: String,
        host: String,
        extraHosts: [String]? = nil,
        tcpPort: Int,
        udpPort: Int,
        token: String,
        username: String? = nil,
        preferUDP: Bool,
        autoDirectTransport: Bool,
        mergeHostIntoExisting: Bool = false,
        activate: Bool = true
    ) -> SavedMacProfile {
        let initialList = SavedMacProfile.normalizeHostList([host] + (extraHosts ?? []))
        let cleanHost = initialList.first ?? host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExtra = Array(initialList.dropFirst())
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = cleanName.isEmpty ? Self.defaultProfileName(for: cleanHost) : cleanName
        let safeTCP = tcpPort > 0 ? tcpPort : 47831
        let safeUDP = udpPort > 0 ? udpPort : 47832

        let targetIdx: Int?
        if let id, let idx = profiles.firstIndex(where: { $0.id == id }) {
            targetIdx = idx
        } else if id == nil, let idx = profiles.firstIndex(where: {
            !cleanToken.isEmpty && $0.token.trimmingCharacters(in: .whitespacesAndNewlines) == cleanToken
        }) {
            targetIdx = idx
        } else {
            targetIdx = nil
        }

        let result: SavedMacProfile
        if let idx = targetIdx {
            profiles[idx].name = resolvedName
            if mergeHostIntoExisting {
                let merged = SavedMacProfile.normalizeHostList([cleanHost] + cleanExtra + profiles[idx].allHosts)
                profiles[idx].host = merged.first ?? cleanHost
                let mergedExtra = Array(merged.dropFirst())
                profiles[idx].extraHosts = mergedExtra.isEmpty ? nil : mergedExtra
            } else {
                profiles[idx].host = cleanHost
                profiles[idx].extraHosts = cleanExtra.isEmpty ? nil : cleanExtra
            }
            profiles[idx].tcpPort = safeTCP
            profiles[idx].udpPort = safeUDP
            profiles[idx].token = cleanToken
            if let username, !username.isEmpty {
                profiles[idx].username = username
            }
            profiles[idx].preferUDP = preferUDP
            profiles[idx].autoDirectTransport = autoDirectTransport
            result = profiles[idx]
        } else {
            let created = SavedMacProfile(
                name: resolvedName,
                host: cleanHost,
                extraHosts: cleanExtra.isEmpty ? nil : cleanExtra,
                tcpPort: safeTCP,
                udpPort: safeUDP,
                token: cleanToken,
                username: username ?? "",
                preferUDP: preferUDP,
                autoDirectTransport: autoDirectTransport
            )
            profiles.append(created)
            result = created
        }

        persistProfiles()
        if activate {
            switchProfile(result)
        }
        return result
    }

    func renameProfile(id: String, name: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        profiles[idx].name = trimmed
        persistProfiles()
    }

    func updateActiveProfileUsername(_ username: String) {
        let clean = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        if profiles[idx].username != clean {
            profiles[idx].username = clean
            persistProfiles()
        }
    }

    func deleteProfile(id: String) {
        guard let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        let removed = profiles.remove(at: idx)
        if !removed.username.isEmpty {
            UnlockKeychain.delete(
                account: removed.username,
                profileID: removed.id,
                deleteLegacy: isLegacyProfile(removed.id)
            )
        }
        if activeProfileID == id {
            if let next = profiles.first {
                switchProfile(next)
            } else {
                clearManualRouteState()
                releaseClamshellKeepalive()
                disconnect(clearReconnect: true)
                state = TVState()
                interaction = InteractionInfo()
                activeProfileID = ""
                activeRouteKey = ""
                isSwitchingProfile = true
                host = ""
                extraHosts = []
                token = ""
                isSwitchingProfile = false
                persistProfiles()
            }
        } else {
            persistProfiles()
        }
        showToast("已移除「\(removed.displayName)」")
    }

    /// Accepts either a full QR pairing URL (`http://192.168.1.5:47831/remote#<token>`)
    /// or a manual Surge Ponte URL. Automatically adds a new device when scanning a different Mac!
    func applyPairingURL(_ raw: String, addAsNew: Bool = false) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let h = url.host, !h.isEmpty else {
            return false
        }
        let parsedPort = url.port ?? 47831
        let parsedToken = (url.fragment?.isEmpty == false) ? (url.fragment ?? "") : token

        // If the scanned Mac has a different token from our current Mac (or caller requested addAsNew),
        // create/match a dedicated profile instead of overwriting the existing Mac!
        let existingByToken = profiles.first(where: { !parsedToken.isEmpty && $0.token == parsedToken })
        let targetID: String?
        if let matched = existingByToken {
            targetID = matched.id
        } else if addAsNew || (!activeProfileID.isEmpty && !token.isEmpty && parsedToken != token) {
            targetID = nil
        } else {
            targetID = activeProfileID.isEmpty ? nil : activeProfileID
        }

        let existingName = targetID.flatMap { tid in profiles.first(where: { $0.id == tid })?.name } ?? ""
        upsertProfile(
            id: targetID,
            name: existingName,
            host: h,
            tcpPort: parsedPort,
            udpPort: 47832,
            token: parsedToken,
            preferUDP: preferUDP,
            autoDirectTransport: autoDirectTransport,
            mergeHostIntoExisting: targetID != nil,
            activate: true
        )
        return true
    }

    func connect() {
        isManuallyDisconnected = false
        clearManualRouteState()
        routeCooldownUntil.removeAll()
        evaluatePreferredRoute(forceReconnect: true)
    }

    private func connectToActiveRoute() {
        disconnect(clearReconnect: true)
        guard !activeHost.isEmpty, activePort > 0, !token.isEmpty else { return }

        var comps = URLComponents()
        comps.scheme = "ws"
        comps.host = Self.urlHostLiteral(activeHost)
        comps.port = activePort
        comps.path = "/ws"
        comps.queryItems = [URLQueryItem(name: "token", value: token)]
        guard let url = comps.url else {
            let failedKey = activeRouteKey
            let failedKind = currentRouteKind
            let failedTier = currentRouteTier
            lastError = "无效的连接地址：\(activeHost):\(activePort)"
            let now = ProcessInfo.processInfo.systemUptime
            if !failedKey.isEmpty {
                routeCooldownUntil[failedKey] = now + routeCooldownSec
            }
            if let pinned = manualRouteSelection,
               !isSearchingManualAWDL,
               routeKeyMatchesSelection(key: failedKey, kind: failedKind, tier: failedTier, selection: pinned) {
                handlePinnedRouteFailure(pinned: pinned, failedKey: failedKey, wasTimeout: false)
            } else {
                let otherCandidates = rankedRoutes().filter { $0.key != failedKey }
                if !otherCandidates.isEmpty {
                    let hasBackupReady = otherCandidates.contains { (routeCooldownUntil[$0.key] ?? 0) <= now }
                    if hasBackupReady {
                        scheduleReconnect(fastFailover: true)
                    } else {
                        let earliestExpiry = otherCandidates.compactMap { routeCooldownUntil[$0.key] }.min() ?? (now + 1.0)
                        let waitSec = max(0.5, (earliestExpiry - now) + 0.1)
                        reconnectTask?.cancel()
                        reconnectTask = Task { [weak self] in
                            try? await Task.sleep(for: .seconds(waitSec))
                            guard let self, !Task.isCancelled else { return }
                            self.reconnectTask = nil
                            self.evaluatePreferredRoute(forceReconnect: true)
                        }
                    }
                }
            }
            return
        }

        let task = session.webSocketTask(with: url)
        wsTask = task
        hasReceivedStateOnCurrentSocket = false
        lastError = nil
        task.resume()
        receiveLoop(for: task)

        // Direct LAN & Tailscale use raw UDP 47832; USB uses LRMUX fast-lane; AWDL uses P2P UDP; Ponte is TCP-only.
        if currentRouteKind == .lan && preferUDP && !activeHost.isEmpty {
            setupUDP()
        } else {
            closeUDP()
        }

        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, let current = self.wsTask else { break }
                current.send(.string("{\"type\":\"ping\"}")) { _ in }
            }
        }

        // Sequential fast failover: if current candidate hangs while another address/path exists,
        // cool down this route and advance seamlessly to the next tier (e.g. AWDL -> Tailscale -> Ponte).
        // Give cold AWDL radio wakeups 4.5s (vs 2.5s for static IP); if AWDL times out, invalidate
        // verifiedEndpoint and re-probe asynchronously so a broken AWDL peer never keeps interrupting Tailscale.
        routeFailoverTask?.cancel()
        routeFailoverTask = nil
        let attemptedKey = activeRouteKey
        let attemptedKind = currentRouteKind
        let attemptedTier = currentRouteTier
        let attemptedPinned = manualRouteSelection
        let candidateCount = rankedRoutes().count
        if candidateCount > 1 || (attemptedPinned != nil && !isSearchingManualAWDL) {
            let failoverMs: Int
            if attemptedKind == .ponte {
                failoverMs = attemptedPinned != nil ? 5000 : 3500
            } else if attemptedKind == .p2p {
                failoverMs = 4500
            } else {
                failoverMs = attemptedPinned != nil ? 3500 : 2500
            }
            routeFailoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(failoverMs))
                guard let self, !Task.isCancelled else { return }
                if self.activeRouteKey == attemptedKey && !self.connected && !self.isManuallyDisconnected {
                    self.routeCooldownUntil[attemptedKey] = ProcessInfo.processInfo.systemUptime + self.routeCooldownSec
                    if attemptedKind == .p2p {
                        self.p2pAvailable = false
                        self.p2pUDPActive = false
                        self.p2pBridge.invalidateVerifiedAndReprobe()
                    } else if !self.bonjourLANHost.isEmpty && attemptedKey == "lan:\(self.bonjourLANHost.lowercased()):\(self.bonjourLANPort)" {
                        self.bonjourLANBridge.invalidateVerifiedAndReprobe()
                    }
                    if let pinned = self.manualRouteSelection,
                       !self.isSearchingManualAWDL,
                       self.routeKeyMatchesSelection(key: attemptedKey, kind: attemptedKind, tier: attemptedTier, selection: pinned) {
                        self.handlePinnedRouteFailure(pinned: pinned, failedKey: attemptedKey, wasTimeout: true)
                    } else {
                        self.evaluatePreferredRoute(forceReconnect: true)
                    }
                }
            }
        }
    }

    func disconnect(clearReconnect: Bool = true) {
        if clearReconnect {
            reconnectTask?.cancel()
            reconnectTask = nil
        }
        routeFailoverTask?.cancel()
        routeFailoverTask = nil
        higherTierRecheckTask?.cancel()
        higherTierRecheckTask = nil
        pingTask?.cancel()
        pingTask = nil
        wsMoveInFlight = false
        wsPendingMoveDX = 0
        wsPendingMoveDY = 0
        activeWSDrag = false
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        connected = false
        activeTransport = .offline
        closeUDP()
    }

    private func friendlyConnectError(_ error: Error) -> String {
        let ns = error as NSError
        if currentRouteKind == .ponte {
            if ns.domain == NSURLErrorDomain && (ns.code == NSURLErrorCannotFindHost || ns.code == NSURLErrorDNSLookupFailed) {
                return "无法解析 \(activeHost)：请确认 iPhone 已开启 Surge（且与 Mac 登录同一 Apple ID / Ponte 网格）"
            }
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut {
                return "连接 \(activeHost):\(activePort) 超时：请检查 Surge Ponte 通道状态，或插入 USB-C 线直连"
            }
        }
        return "\(activeHost):\(activePort) 连接失败（\(ns.localizedDescription)）"
    }

    private func scheduleReconnect(fastFailover: Bool = false) {
        guard !isManuallyDisconnected else { return }
        reconnectTask?.cancel()
        let delayMs = fastFailover ? 300 : 1000
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.evaluatePreferredRoute(forceReconnect: true)
        }
    }

    private func receiveLoop(for task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.wsTask === task else { return }
                switch result {
                case .success(let message):
                    if !self.connected {
                        self.connected = true
                        self.lastError = nil
                        self.routeFailoverTask?.cancel()
                        self.routeFailoverTask = nil
                        self.routeCooldownUntil.removeValue(forKey: self.activeRouteKey)
                        if let pinned = self.manualRouteSelection,
                           !self.isSearchingManualAWDL,
                           self.routeKeyMatchesSelection(key: self.activeRouteKey, kind: self.currentRouteKind, tier: self.currentRouteTier, selection: pinned) {
                            self.manualRouteEverConnected = true
                            self.manualRouteConnectedAt = ProcessInfo.processInfo.systemUptime
                            if let toastMsg = self.pendingManualConnectToast {
                                self.pendingManualConnectToast = nil
                                Haptics.shared.success()
                                self.showToast(toastMsg)
                            }
                        }
                        self.refreshPublishedTransport()
                        self.scheduleHigherTierPromotionCheckIfNeeded()
                    }
                    if case .string(let text) = message, let data = text.data(using: .utf8) {
                        self.handleIncoming(data)
                    }
                    self.receiveLoop(for: task)
                case .failure(let err):
                    let failedKey = self.activeRouteKey
                    let failedKind = self.currentRouteKind
                    let failedTier = self.currentRouteTier
                    self.wsMoveInFlight = false
                    self.wsPendingMoveDX = 0
                    self.wsPendingMoveDY = 0
                    self.activeWSDrag = false
                    self.wsTask = nil
                    self.connected = false
                    self.activeTransport = .offline
                    self.routeFailoverTask?.cancel()
                    self.routeFailoverTask = nil
                    self.lastError = self.friendlyConnectError(err)
                    let now = ProcessInfo.processInfo.systemUptime
                    if !failedKey.isEmpty {
                        self.routeCooldownUntil[failedKey] = now + self.routeCooldownSec
                        if failedKind == .p2p {
                            self.p2pAvailable = false
                            self.p2pUDPActive = false
                            self.p2pBridge.invalidateVerifiedAndReprobe()
                        } else if !self.bonjourLANHost.isEmpty && failedKey == "lan:\(self.bonjourLANHost.lowercased()):\(self.bonjourLANPort)" {
                            self.bonjourLANBridge.invalidateVerifiedAndReprobe()
                        }
                    }
                    if failedKind != .p2p && !self.p2pAvailable && self.autoDirectTransport {
                        self.p2pBridge.kickDiscoveryIfUnverified()
                    }
                    self.closeUDP()
                    if let pinned = self.manualRouteSelection,
                       !self.isSearchingManualAWDL,
                       self.routeKeyMatchesSelection(key: failedKey, kind: failedKind, tier: failedTier, selection: pinned) {
                        self.handlePinnedRouteFailure(pinned: pinned, failedKey: failedKey, wasTimeout: false)
                        return
                    }
                    let hasBackupReady = self.rankedRoutes().contains {
                        $0.key != failedKey && (self.routeCooldownUntil[$0.key] ?? 0) <= now
                    }
                    self.scheduleReconnect(fastFailover: hasBackupReady)
                }
            }
        }
    }

    private func handleIncoming(_ data: Data) {
        guard let env = try? JSONDecoder().decode(WSEnvelope.self, from: data) else { return }
        switch env.type {
        case "state":
            if let s = env.state {
                // Always accept the first authoritative snapshot on a new WebSocket connection
                // (crucial when the Mac app restarts and resets revision back to 1!).
                if !hasReceivedStateOnCurrentSocket || s.revision >= state.revision || s.revision <= 2 || state.sources.isEmpty {
                    hasReceivedStateOnCurrentSocket = true
                    state = s
                    enrichActiveProfileFromState(s)
                    // Auto-release 5900 keepalive as soon as lid opens, external display connects, or Mac locks
                    // (skip stale pre-unlock WS snapshots during the first 3.5s after attaching).
                    if clamshellKeepalive != nil
                        && (ProcessInfo.processInfo.systemUptime - clamshellKeepaliveAttachedAt) > 3.5
                        && (s.clamshellClosed == false || s.screenLocked == true) {
                        releaseClamshellKeepalive()
                    }
                }
            }
        case "interaction":
            if let info = env.interaction {
                interaction = info
            }
        case "error":
            if let err = env.error, !err.isEmpty {
                showToast(err)
                Haptics.shared.error()
            }
        default:
            break
        }
    }

    // MARK: - Ultra-Low-Latency Raw UDP Pointer Channel (17-byte binary datagrams)

    private func setupUDP() {
        closeUDP()
        let udpHost = activeHost.isEmpty ? host : activeHost
        guard !udpHost.isEmpty, let port = NWEndpoint.Port(rawValue: UInt16(udpPort)) else { return }
        udpProbeGeneration &+= 1
        let gen = udpProbeGeneration
        let digest = tokenDigest8

        var ping = Data(capacity: 17)
        ping.append(digest)
        ping.append(0) // opcode 0 = authenticated UDP PING
        var nonce = UInt64.random(in: 1...UInt64.max).bigEndian
        withUnsafeBytes(of: &nonce) { ping.append(contentsOf: $0) }
        udpExpectedPong = ping

        let params = NWParameters.udp
        params.serviceClass = .interactiveVoice // Highest Wi-Fi WMM AC_VO priority, minimal jitter!
        let conn = NWConnection(host: NWEndpoint.Host(udpHost), port: port, using: params)

        conn.viabilityUpdateHandler = { [weak self] isViable in
            Task { @MainActor [weak self] in
                guard let self, self.udpProbeGeneration == gen else { return }
                if !isViable {
                    self.udpActive = false
                    self.refreshPublishedTransport()
                } else if !self.udpActive {
                    conn.send(content: ping, completion: .idempotent)
                }
            }
        }

        conn.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self, self.udpProbeGeneration == gen else { return }
                switch newState {
                case .ready:
                    // Verify real end-to-end UDP reachability (PING -> PONG) before activating UDP fast-lane!
                    // While unverified (or if firewall/VPN drops UDP), pointer moves cleanly use WebSocket TCP.
                    self.listenUDPPong(conn: conn, gen: gen, expected: ping)
                    conn.send(content: ping, completion: .idempotent)
                    self.udpQueue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, self.udpProbeGeneration == gen, !self.udpActive else { return }
                            conn.send(content: ping, completion: .idempotent)
                        }
                    }
                case .failed, .cancelled:
                    self.udpActive = false
                    self.refreshPublishedTransport()
                default:
                    break
                }
            }
        }
        udpConn = conn
        conn.start(queue: udpQueue)
    }

    private func listenUDPPong(conn: NWConnection, gen: UInt64, expected: Data) {
        conn.receiveMessage { [weak self] content, _, _, error in
            Task { @MainActor [weak self] in
                guard let self, self.udpProbeGeneration == gen else { return }
                if let content, content.count == 17, content == expected {
                    self.udpActive = true
                    self.refreshPublishedTransport()
                }
                if error != nil {
                    self.udpActive = false
                    self.refreshPublishedTransport()
                    return
                }
                self.listenUDPPong(conn: conn, gen: gen, expected: expected)
            }
        }
    }

    private func closeUDP() {
        udpProbeGeneration &+= 1
        udpExpectedPong = Data()
        udpConn?.cancel()
        udpConn = nil
        udpActive = false
    }

    private func sendUDP(opcode: UInt8, v1: Float, v2: Float, seq: UInt32? = nil) -> Bool {
        var packet = Data(capacity: seq == nil ? 17 : 21)
        packet.append(tokenDigest8)
        packet.append(opcode)
        var b1 = v1.bitPattern.bigEndian
        var b2 = v2.bitPattern.bigEndian
        withUnsafeBytes(of: &b1) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &b2) { packet.append(contentsOf: $0) }
        if let seq {
            var s = seq.bigEndian
            withUnsafeBytes(of: &s) { packet.append(contentsOf: $0) }
        }

        // Priority 1: Native USB wire fast-lane (<0.5ms, TCP_NODELAY, zero Wi-Fi jitter!)
        if currentRouteKind == .usb && usbBridge.sendPointerPacket(packet) {
            return true
        }
        // Priority 2: Apple AWDL Peer-to-Peer UDP fast-lane (works across isolated hotel Wi-Fi!)
        if currentRouteKind == .p2p && preferUDP && p2pBridge.sendUDP(packet) {
            return true
        }
        // Priority 3: Direct LAN UDP 120Hz channel
        guard preferUDP, udpActive, let conn = udpConn else { return false }
        conn.send(content: packet, completion: .idempotent)
        return true
    }

    private static let maxPointerStepPerPacket: Double = 1200.0
    private static let maxPendingWSMoveAxis: Double = 9600.0

    private func drainPendingWSMove() {
        guard !wsMoveInFlight, let task = wsTask else { return }
        let clampedX = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, wsPendingMoveDX))
        let clampedY = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, wsPendingMoveDY))
        // Truncate toward zero so |rx| <= |wsPendingMoveDX| strictly (prevents ±0.05 rounding oscillation).
        let rx = (clampedX * 10).rounded(.towardZero) / 10
        let ry = (clampedY * 10).rounded(.towardZero) / 10
        guard rx != 0 || ry != 0 else { return }
        wsPendingMoveDX -= rx
        wsPendingMoveDY -= ry
        wsMoveInFlight = true
        task.send(.string("{\"m\":[\(rx),\(ry)]}")) { [weak self] err in
            Task { @MainActor [weak self] in
                guard let self, self.wsTask === task else { return }
                self.wsMoveInFlight = false
                if err != nil {
                    self.wsPendingMoveDX = 0
                    self.wsPendingMoveDY = 0
                    return
                }
                self.drainPendingWSMove()
            }
        }
    }

    private func flushPendingWSMoveBeforeAction() {
        guard let task = wsTask else {
            wsPendingMoveDX = 0
            wsPendingMoveDY = 0
            return
        }
        var chunks = 0
        while chunks < 8 {
            let clampedX = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, wsPendingMoveDX))
            let clampedY = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, wsPendingMoveDY))
            let rx = (clampedX * 10).rounded(.towardZero) / 10
            let ry = (clampedY * 10).rounded(.towardZero) / 10
            guard rx != 0 || ry != 0 else { break }
            wsPendingMoveDX -= rx
            wsPendingMoveDY -= ry
            task.send(.string("{\"m\":[\(rx),\(ry)]}")) { _ in }
            chunks += 1
        }
        wsPendingMoveDX = 0
        wsPendingMoveDY = 0
    }

    func sendPointerMove(dx: Double, dy: Double) {
        let mergedDX = max(-Self.maxPendingWSMoveAxis, min(Self.maxPendingWSMoveAxis, dx + wsPendingMoveDX))
        let mergedDY = max(-Self.maxPendingWSMoveAxis, min(Self.maxPendingWSMoveAxis, dy + wsPendingMoveDY))
        // Keep an active WS drag strictly FIFO on WS until drag-end, and never overtake an in-flight WS move.
        if !activeWSDrag && !wsMoveInFlight {
            var remX = mergedDX
            var remY = mergedDY
            let firstX = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, remX))
            let firstY = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, remY))
            if sendUDP(opcode: 1, v1: Float(firstX), v2: Float(firstY)) {
                remX -= firstX
                remY -= firstY
                var extra = 0
                while extra < 7 && (abs(remX) > 0.01 || abs(remY) > 0.01) {
                    let stepX = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, remX))
                    let stepY = max(-Self.maxPointerStepPerPacket, min(Self.maxPointerStepPerPacket, remY))
                    guard sendUDP(opcode: 1, v1: Float(stepX), v2: Float(stepY)) else { break }
                    remX -= stepX
                    remY -= stepY
                    extra += 1
                }
                wsPendingMoveDX = 0
                wsPendingMoveDY = 0
                return
            }
        }
        guard wsTask != nil else { return }
        wsPendingMoveDX = mergedDX
        wsPendingMoveDY = mergedDY
        drainPendingWSMove()
    }

    func sendPointerScroll(dx: Double, dy: Double) {
        if sendUDP(opcode: 2, v1: Float(dx), v2: Float(dy)) { return }
        let rx = (dx * 10).rounded() / 10
        let ry = (dy * 10).rounded() / 10
        wsTask?.send(.string("{\"s\":[\(rx),\(ry)]}")) { _ in }
    }

    func sendPointerScrollEnd() {
        _ = sendUDP(opcode: 5, v1: 0, v2: 0)
    }

    func sendPointerDragStart() {
        // Stateful drag transitions MUST travel on a reliable FIFO channel (USB LRMUX TCP or WebSocket TCP)
        // so UDP<->WS transitions, UDP packet loss, or out-of-order HTTP fallback can NEVER stick LeftMouseDown.
        if currentRouteKind == .usb && !activeWSDrag && !wsMoveInFlight && wsPendingMoveDX == 0 && wsPendingMoveDY == 0 && sendUDP(opcode: 6, v1: 0, v2: 0) {
            return
        }
        guard wsTask != nil, connected else { return }
        activeWSDrag = true
        flushPendingWSMoveBeforeAction()
        sendCommand(RemoteCommand(kind: "pointer-drag-start"), allowHTTPFallback: false)
    }

    func sendPointerDragEnd() {
        if activeWSDrag {
            activeWSDrag = false
            flushPendingWSMoveBeforeAction()
            sendCommand(RemoteCommand(kind: "pointer-drag-end"), allowHTTPFallback: true)
            return
        }
        if currentRouteKind == .usb && sendUDP(opcode: 7, v1: 0, v2: 0) {
            return
        }
        flushPendingWSMoveBeforeAction()
        sendCommand(RemoteCommand(kind: "pointer-drag-end"), allowHTTPFallback: true)
    }

    func sendVolumeScrub(_ volume: Int) {
        let clamped = max(0, min(100, volume))
        if sendUDP(opcode: 8, v1: Float(clamped), v2: 0) { return }
        // Over WebSocket / Surge Ponte (no UDP): ALWAYS use fast `volume-scrub` (bypasses navMu!)
        // and coalesce rapid 1% steps into <=22Hz updates with trailing-edge flush so volume stops
        // INSTANTLY the moment fingers lift!
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastWSVolumeSendTime >= 0.045 {
            lastWSVolumeSendTime = now
            pendingWSVolume = nil
            volumeFlushTask?.cancel()
            volumeFlushTask = nil
            sendCommand(RemoteCommand(kind: "volume-scrub", dx: Double(clamped)))
        } else {
            pendingWSVolume = clamped
            if volumeFlushTask == nil {
                volumeFlushTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(45))
                    guard let self, !Task.isCancelled else { return }
                    self.volumeFlushTask = nil
                    if let target = self.pendingWSVolume {
                        self.pendingWSVolume = nil
                        self.lastWSVolumeSendTime = ProcessInfo.processInfo.systemUptime
                        self.sendCommand(RemoteCommand(kind: "volume-scrub", dx: Double(target)))
                    }
                }
            }
        }
    }

    /// mode: 0 = preview, 1 = commit, 2 = cancel
    func sendSeekScrub(delta: Double, mode: Int) {
        if sendUDP(opcode: 9, v1: Float(delta), v2: Float(mode)) { return }
        sendCommand(RemoteCommand(kind: "seek-scrub", dx: delta, dy: Double(mode)))
    }

    /// Real-time 3-finger macOS DockSwipe (Spaces & Mission Control).
    /// axis: 1 = horizontal (Space left/right), 2 = vertical (Mission Control / App Exposé)
    /// phase: 1 = began, 2 = changed, 4 = ended, 8 = cancelled
    func sendDockSwipe(offset: Double, axis: Int, phase: Int) {
        let packed = Float(axis * 10 + phase)
        if sendUDP(opcode: 10, v1: Float(offset), v2: packed) { return }
        sendCommand(RemoteCommand(kind: "dock-swipe", dx: offset, dy: Double(axis * 10 + phase)))
    }

    /// One-shot animated macOS Space / Mission Control swipe ("left" | "right" | "up" | "down").
    func sendDockSwipeAction(_ dir: String) {
        sendCommand(RemoteCommand(kind: "dock-swipe", value: dir))
    }

    /// Ensures the macOS cursor sits on `displayFrame` before firing Space/Mission Control swipe,
    /// because macOS applies Spaces & Mission Control strictly to whichever display holds the cursor.
    func sendDockSwipeAction(_ dir: String, onDisplayFrame displayFrame: CGRect) {
        if displayFrame.width > 1, displayFrame.height > 1 {
            sendPointerAbsHover(x: Double(displayFrame.midX), y: Double(displayFrame.midY))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                self?.sendDockSwipeAction(dir)
            }
        } else {
            sendDockSwipeAction(dir)
        }
    }

    /// Real-time 2-finger macOS Pinch-to-Zoom (Quartz Magnify gesture).
    /// phase: 1 = began, 2 = changed, 4 = ended, 8 = cancelled
    func sendPinchZoom(delta: Double, phase: Int) {
        if sendUDP(opcode: 11, v1: Float(delta), v2: Float(phase)) { return }
        sendCommand(RemoteCommand(kind: "pinch-zoom", dx: delta, dy: Double(phase)))
    }

    /// True when the connected Mac server advertises native middle/back/forward mouse button support.
    /// Prevents older Mac servers from misinterpreting extended buttons as accidental left-clicks.
    var supportsExtendedMouseButtons: Bool {
        state.extendedMouseButtons == true
    }

    private func isExtendedMouseButton(_ action: String) -> Bool {
        action == "middle" || action == "back" || action == "forward"
    }

    func sendPointerClick(_ button: String) {
        if isExtendedMouseButton(button) && !supportsExtendedMouseButtons {
            return
        }
        let code: Float
        switch button {
        case "right": code = 1
        case "double": code = 2
        case "middle": code = 3
        case "back": code = 4
        case "forward": code = 5
        default: code = 0
        }
        if !activeWSDrag && !wsMoveInFlight && wsPendingMoveDX == 0 && wsPendingMoveDY == 0 && sendUDP(opcode: 3, v1: code, v2: 0) {
            return
        }
        activeWSDrag = false
        flushPendingWSMoveBeforeAction()
        sendCommand(RemoteCommand(kind: "pointer-click", value: button))
    }

    /// Direct absolute Mac Quartz coordinate action for Screen Sharing direct-touch & Mac Catalyst mouse mode.
    /// action: "move" | "left" | "right" | "double" | "middle" | "back" | "forward" | "drag-start" | "drag-end"
    func sendPointerAbs(x: Double, y: Double, action: String) {
        if isExtendedMouseButton(action) && !supportsExtendedMouseButtons {
            return
        }
        let seq: UInt32? = supportsExtendedMouseButtons ? nextPointerAbsSeq() : nil
        sendCommand(RemoteCommand(kind: "pointer-abs", value: action, dx: x, dy: y, seq: seq))
    }

    /// Ultra-low-latency 120Hz UDP absolute cursor hover with monotonic uint32 seq (drops out-of-order WAN datagrams).
    func sendPointerAbsHover(x: Double, y: Double) {
        let seq: UInt32? = supportsExtendedMouseButtons ? nextPointerAbsSeq() : nil
        if sendUDP(opcode: 12, v1: Float(x), v2: Float(y), seq: seq) { return }
        sendCommand(RemoteCommand(kind: "pointer-abs", value: "move", dx: x, dy: y, seq: seq))
    }

    func sendPointerCenter() {
        if sendUDP(opcode: 4, v1: 0, v2: 0) { return }
        sendCommand(RemoteCommand(kind: "pointer-start"))
    }

    /// Warps the Mac cursor immediately to the center of the other online display (TV <-> Mac Built-in),
    /// or centers it on single-display setups.
    func sendPointerWarpDisplay() {
        sendCommand(RemoteCommand(kind: "pointer-warp-display"))
    }

    /// Locks Mac cursor movement, clicks, and scrolling strictly onto the display currently viewed
    /// in Screen Share (and immediately warps the cursor onto it if it was on another monitor).
    /// Pass 0 when closing Screen Share to unlock free multi-display movement.
    func setLockedPointerDisplay(_ displayID: Int) {
        sendCommand(RemoteCommand(kind: "pointer-lock-display", value: "\(max(0, displayID))"))
    }

    /// Relocates / summons macOS's System Dock onto the currently viewed Screen Share display
    /// by pushing downward pressure at its bottom center edge.
    func summonMacDock(onDisplayID displayID: Int) {
        sendCommand(RemoteCommand(kind: "pointer-summon-dock", value: "\(max(0, displayID))"))
    }

    /// Applies a 1-tap window layout / resize / minimize preset to the frontmost Mac window on the viewed display.
    func sendWindowLayout(_ preset: String, onDisplayID displayID: Int) {
        sendCommand(RemoteCommand(
            kind: "window-layout",
            value: preset,
            dx: Double(max(0, displayID))
        ))
    }

    /// Streams Unicode text (English, Chinese, Emoji, URLs) to whichever macOS app currently has focus.
    /// Optional `deleteBack` atomically deletes N trailing characters on Mac before inserting `text`
    /// (used for iOS voice dictation & autocorrect live diff updates without duplicating text).
    func sendTypeText(_ text: String, submit: Bool = false, directKeys: Bool = false, deleteBack: Int = 0) {
        sendCommand(RemoteCommand(
            kind: directKeys ? "type-keys" : "type-text",
            value: text,
            dx: deleteBack > 0 ? Double(deleteBack) : nil,
            submit: submit ? true : nil
        ))
    }

    /// Sends any Mac key or modifier shortcut (e.g. "backspace", "return", "cmd+space", "ctrl+left").
    func sendKey(_ combo: String) {
        sendCommand(RemoteCommand(kind: "key", value: combo))
    }

    /// Updates Mac-side pointer jitter smoothing mode ("auto" | "off" | "on").
    func setPointerSmoothMode(_ mode: String) {
        let normalized: String
        switch mode.lowercased() {
        case "off", "on": normalized = mode.lowercased()
        default: normalized = "auto"
        }
        state.pointerSmooth = normalized
        sendCommand(RemoteCommand(kind: "pointer-smooth", value: normalized))
    }

    func sendCommand(_ command: RemoteCommand, allowHTTPFallback: Bool = true) {
        if command.kind == "quit" || command.kind == "sleep" || command.kind == "lock"
            || command.kind == "lock-screen" || command.kind == "display-sleep"
            || (command.kind == "keep-awake" && command.value == "false") {
            releaseClamshellKeepalive()
        }
        struct Payload: Encodable {
            var type = "command"
            var command: RemoteCommand
        }
        guard let data = try? JSONEncoder().encode(Payload(command: command)),
              let text = String(data: data, encoding: .utf8) else { return }

        if let ws = wsTask, connected {
            ws.send(.string(text)) { [weak self] err in
                if err != nil && allowHTTPFallback {
                    Task { @MainActor [weak self] in
                        await self?.sendCommandHTTP(command)
                    }
                }
            }
        } else if allowHTTPFallback {
            Task { await sendCommandHTTP(command) }
        }
    }

    private func sendCommandHTTP(_ command: RemoteCommand) async {
        if (command.kind == "pointer-click" || command.kind == "pointer-abs") &&
            isExtendedMouseButton(command.value) && !supportsExtendedMouseButtons {
            return
        }
        let h = Self.urlHostLiteral(activeHost.isEmpty ? host : activeHost)
        let p = activePort > 0 ? activePort : tcpPort
        guard !h.isEmpty, let url = URL(string: "http://\(h):\(p)/api/command") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var wireCommand = command
        if !supportsExtendedMouseButtons {
            wireCommand.seq = nil
        }
        req.httpBody = try? JSONEncoder().encode(wireCommand)
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "操作失败"
                showToast(msg)
                Haptics.shared.error()
                return
            }
            if let updated = try? JSONDecoder().decode(TVState.self, from: data), !updated.sources.isEmpty {
                state = updated
            }
        } catch {
            showToast("无法连接电视")
        }
    }

    /// Queries Mac's real-time lock screen & clamshell state via `/api/debug`.
    func fetchMacWakeStatus() async -> MacWakeStatus {
        let h = Self.urlHostLiteral(activeHost.isEmpty ? host : activeHost)
        let p = activePort > 0 ? activePort : tcpPort
        guard !h.isEmpty, let url = URL(string: "http://\(h):\(p)/api/debug") else {
            return MacWakeStatus(screenLocked: nil, clamshellClosed: nil)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                return MacWakeStatus(screenLocked: nil, clamshellClosed: nil)
            }
            struct DebugResp: Decodable {
                var screenLocked: Bool?
                var clamshellClosed: Bool?
            }
            let decoded = try JSONDecoder().decode(DebugResp.self, from: data)
            return MacWakeStatus(screenLocked: decoded.screenLocked, clamshellClosed: decoded.clamshellClosed)
        } catch {
            return MacWakeStatus(screenLocked: nil, clamshellClosed: nil)
        }
    }

    /// Queries Mac's real-time lock screen state via CGSessionCopyCurrentDictionary.
    /// Returns true if locked, false if already unlocked, nil if unreachable.
    func fetchScreenLocked() async -> Bool? {
        await fetchMacWakeStatus().screenLocked
    }

    func fetchMeta(url rawURL: String) async throws -> SiteMeta {
        let h = Self.urlHostLiteral(activeHost.isEmpty ? host : activeHost)
        let p = activePort > 0 ? activePort : tcpPort
        guard !h.isEmpty, let url = URL(string: "http://\(h):\(p)/api/meta") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["url": rawURL])
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            let msg = String(data: data, encoding: .utf8) ?? "识别失败"
            throw NSError(domain: "LivingRoom", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return try JSONDecoder().decode(SiteMeta.self, from: data)
    }

    // MARK: - Mac Running Apps & Bidirectional Clipboard Sync

    func fetchRunningApps() async {
        let h = Self.urlHostLiteral(activeHost.isEmpty ? host : activeHost)
        let p = activePort > 0 ? activePort : tcpPort
        guard !h.isEmpty, let url = URL(string: "http://\(h):\(p)/api/apps") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            struct AppsResp: Decodable {
                var apps: [MacRunningApp]?
            }
            let decoded = try JSONDecoder().decode(AppsResp.self, from: data)
            if let apps = decoded.apps, self.runningApps != apps {
                self.runningApps = apps
            }
        } catch {}
    }

    func activateRunningApp(_ app: MacRunningApp, moveToDisplayID: Int? = nil) async {
        let h = Self.urlHostLiteral(activeHost.isEmpty ? host : activeHost)
        let p = activePort > 0 ? activePort : tcpPort
        guard !h.isEmpty, let url = URL(string: "http://\(h):\(p)/api/apps/activate") else { return }
        struct ReqBody: Encodable {
            var pid: Int32
            var bundleId: String
            var displayId: Int?
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.5
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(ReqBody(pid: app.pid, bundleId: app.bundleId, displayId: moveToDisplayID))
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
                let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "切换应用失败"
                showToast(msg)
                Haptics.shared.error()
                return
            }
            if moveToDisplayID != nil {
                showToast("已将「\(app.name)」移至当前屏")
            }
            await fetchRunningApps()
        } catch {
            showToast("无法切换应用")
        }
    }

    func pullMacClipboardToPhone() async {
        let h = Self.urlHostLiteral(activeHost.isEmpty ? host : activeHost)
        let p = activePort > 0 ? activePort : tcpPort
        guard !h.isEmpty, let url = URL(string: "http://\(h):\(p)/api/clipboard") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 3.0
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                showToast("读取 Mac 剪贴板失败")
                return
            }
            struct ClipResp: Decodable { var text: String }
            let decoded = try JSONDecoder().decode(ClipResp.self, from: data)
            let trimmed = decoded.text
            if trimmed.isEmpty {
                showToast("Mac 剪贴板为空")
                return
            }
            UIPasteboard.general.string = trimmed
            Haptics.shared.success()
            showToast("已复制到本机剪贴板")
        } catch {
            showToast("读取 Mac 剪贴板失败")
        }
    }

    func pushPhoneClipboardToMac() async {
        let text = UIPasteboard.general.string ?? ""
        if text.isEmpty {
            showToast("本机剪贴板为空")
            return
        }
        let h = Self.urlHostLiteral(activeHost.isEmpty ? host : activeHost)
        let p = activePort > 0 ? activePort : tcpPort
        guard !h.isEmpty, let url = URL(string: "http://\(h):\(p)/api/clipboard") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 3.0
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONEncoder().encode(["text": text])
        do {
            let (_, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                Haptics.shared.success()
                showToast("已发送到 Mac 剪贴板")
            } else {
                showToast("发送剪贴板失败")
            }
        } catch {
            showToast("发送剪贴板失败")
        }
    }

    // MARK: - Bonjour Zero-Config LAN Discovery

    func startBonjourDiscovery() {
        bonjourLANBridge.start()
    }

    private func enrichActiveProfileFromState(_ s: TVState) {
        guard let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        var changed = false
        if let hn = s.hostName?.trimmingCharacters(in: .whitespacesAndNewlines), !hn.isEmpty {
            let cur = profiles[idx].name.trimmingCharacters(in: .whitespacesAndNewlines)
            let defaultHostName = Self.defaultProfileName(for: profiles[idx].host)
            if cur.isEmpty || cur == "我的 Mac" || cur == profiles[idx].host || cur == defaultHostName {
                if cur != hn {
                    profiles[idx].name = hn
                    changed = true
                }
            }
        }
        if let u = s.macUsername?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
            if profiles[idx].username.isEmpty {
                profiles[idx].username = u
                changed = true
            }
        }
        if changed {
            persistProfiles()
        }
    }

    func resolveDiscovered(_ mac: DiscoveredMac, completion: @escaping @MainActor (String, Int) -> Void) {
        let probe = NWConnection(to: mac.endpoint, using: .tcp)
        probe.stateUpdateHandler = { st in
            if case .ready = st, let remote = probe.currentPath?.remoteEndpoint,
               case let .hostPort(h, p) = remote {
                let ipStr = "\(h)".components(separatedBy: "%").first ?? "\(h)"
                let portInt = Int(p.rawValue)
                probe.cancel()
                Task { @MainActor in
                    completion(ipStr, portInt)
                }
            } else if case .failed = st {
                probe.cancel()
            }
        }
        probe.start(queue: .main)
    }

    func selectDiscovered(_ mac: DiscoveredMac) {
        resolveDiscovered(mac) { [weak self] ipStr, portInt in
            guard let self else { return }
            self.host = ipStr
            self.tcpPort = portInt
            if !self.token.isEmpty {
                self.connect()
            }
            Haptics.shared.success()
        }
    }
}
