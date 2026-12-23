import AVFoundation
import CoreMedia
import Foundation
import SwiftUI
import UIKit

enum StreamQuality: String, CaseIterable, Identifiable {
    case smooth
    case hd
    case ultra
    case uhd4k

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smooth: return "流畅"
        case .hd: return "高清"
        case .ultra: return "超清"
        case .uhd4k: return "4K"
        }
    }

    var detail: String {
        switch self {
        case .smooth: return "720p · 30fps（省流 / 远程推荐）"
        case .hd: return "1080p · 60fps（局域网推荐）"
        case .ultra: return "2K · 60fps（文字锐利）"
        case .uhd4k: return "最高 4K 原画 · 60fps（匹配目标屏最高物理分辨率）"
        }
    }

    var maxWidth: Int {
        switch self {
        case .smooth: return 1280
        case .hd: return 1920
        case .ultra: return 2560
        case .uhd4k: return 3840
        }
    }

    var fps: Int {
        switch self {
        case .smooth: return 30
        case .hd: return 60
        case .ultra: return 60
        case .uhd4k: return 60
        }
    }

    var bitrate: Int {
        switch self {
        case .smooth: return 1_800_000
        case .hd: return 4_500_000
        case .ultra: return 8_500_000
        case .uhd4k: return 18_000_000
        }
    }
}

struct StreamDisplayInfo: Identifiable, Codable, Equatable {
    let id: Int
    let label: String
    let width: Int
    let height: Int
    let x: Double
    let y: Double
    let isMain: Bool
    let isBuiltIn: Bool
    let isVirtual: Bool?
}

enum ScreenStreamStatus: Equatable {
    case idle
    case connecting
    case streaming
    case reconnecting
    case permissionDenied(String)
    case screenLocked(String)
    case error(String)
}

/// Thread-safe decode & RFC 3550 adaptive video pacing state accessed strictly on `decodeQueue`
/// (or guarded by `socketLock`).
private final class H264DecodeState: @unchecked Sendable {
    let socketLock = NSLock()
    var activeWS: URLSessionWebSocketTask?
    var activeAudioWS: URLSessionWebSocketTask?
    var isActiveFlag: Bool = false
    var isBackgrounded: Bool = false

    weak var displayLayer: AVSampleBufferDisplayLayer?
    var timebase: CMTimebase?
    var timebaseAnchored: Bool = false
    var formatDesc: CMVideoFormatDescription?
    var waitingForKeyframe: Bool = true
    var framesInWindow: Int = 0
    var bytesInWindow: Int = 0
    var streamingPublished: Bool = false

    // Network-agnostic RFC 3550 EWMA video arrival jitter estimator + smooth CMTimebase rate PLL
    var lastFrameArrivalUptime: TimeInterval = 0
    var lastFramePtsSec: Double = 0
    var videoJitterMs: Double = 0
    var targetCushionSec: Double = 0.018 // ~1 frame at 60fps: avoids late-frame drops on normal 8-12ms arrival jitter
    var currentRate: Double = 1.0
    var targetFPS: Int = 60
    var lastJitterSpikeUptime: TimeInterval = 0
    var audioSyncEnabled: Bool = false
    var smoothedAudioDelaySec: Double = 0
    var ackFramesSinceSend: Int = 0
    var lastAckSendUptime: TimeInterval = 0
    var waitingKeyframeSinceUptime: TimeInterval = 0
    var lastKeyframeWatchdogUptime: TimeInterval = 0

    func resetPacing() {
        timebaseAnchored = false
        lastFrameArrivalUptime = 0
        lastFramePtsSec = 0
        videoJitterMs = 0
        targetCushionSec = 0.018
        currentRate = 1.0
        lastJitterSpikeUptime = 0
        smoothedAudioDelaySec = 0
        ackFramesSinceSend = 0
        lastAckSendUptime = 0
        waitingKeyframeSinceUptime = ProcessInfo.processInfo.systemUptime
        if let tb = timebase {
            CMTimebaseSetRate(tb, rate: 1.0)
        }
    }
}

/// Isolated 1Hz stream telemetry so live FPS / bitrate ticks NEVER trigger parent SwiftUI
/// view-tree re-renders or flicker open Menus and toolbar buttons!
@MainActor
final class StreamLiveStats: ObservableObject {
    @Published var liveFPS: Int = 0
    @Published var liveMbps: Double = 0

    func update(fps: Int, mbps: Double) {
        if liveFPS != fps {
            liveFPS = fps
        }
        let rounded = (mbps * 20.0).rounded() / 20.0
        if abs(liveMbps - rounded) >= 0.04 {
            liveMbps = rounded
        }
    }

    func reset() {
        if liveFPS != 0 { liveFPS = 0 }
        if liveMbps != 0 { liveMbps = 0 }
    }
}

/// Isolated cursor shape & server-hidden state so 30Hz host cursor shape changes NEVER trigger
/// parent SwiftUI view-tree re-renders or flicker open Menus!
@MainActor
final class StreamCursorState: ObservableObject {
    @Published var shape: String = "default"
    @Published var serverCursorHidden: Bool = false

    private var observers: [UUID: (String, Bool) -> Void] = [:]

    @discardableResult
    func addObserver(_ handler: @escaping (String, Bool) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        handler(shape, serverCursorHidden)
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    func update(shape: String? = nil, serverHidden: Bool? = nil) {
        var changed = false
        if let s = shape, self.shape != s {
            self.shape = s
            changed = true
        }
        if let h = serverHidden, self.serverCursorHidden != h {
            self.serverCursorHidden = h
            changed = true
        }
        if changed {
            let curShape = self.shape
            let curHidden = self.serverCursorHidden
            for cb in observers.values {
                cb(curShape, curHidden)
            }
        }
    }

    func reset() {
        update(shape: "default", serverHidden: false)
    }
}

/// Hardware-accelerated H.264 screen stream receiver backed by AVSampleBufferDisplayLayer
/// (`sampleBufferRenderer` API for iOS 17 / 18 / 26+ forward compatibility, zero Annex-B copy).
@MainActor
final class ScreenStreamClient: ObservableObject {
    let stats = StreamLiveStats()
    let cursorState = StreamCursorState()

    @Published var status: ScreenStreamStatus = .idle
    @Published var quality: StreamQuality = .hd
    @Published var videoSize: CGSize = CGSize(width: 1920, height: 1080)
    @Published var displayFrame: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    @Published var activeDisplayID: Int = 0
    @Published var displays: [StreamDisplayInfo] = []
    @Published var codecLabel: String = "H.265"
    @Published var audioEnabled: Bool = false
    @Published var audioOnlyMode: Bool = false
    @Published var privacyEnabled: Bool = false
    @Published var hideCursorRequested: Bool = false
    @Published var virtualDisplayActive: Bool = false
    @Published var virtualDisplayID: Int = 0
    @Published var virtualDisplayRequested: Bool = false
    @Published var virtualDisplayNotice: String? = nil
    @Published var lastErrorDetail: String? = nil

    private(set) var virtualLogicalSize: CGSize = CGSize(width: 720, height: 1440)
    private var pendingVirtualSizeReconcile: Bool = false

    // Dedicated high-priority decode queue; never blocks SwiftUI main thread
    private let decodeQueue = DispatchQueue(label: "livingroom.screen.decode", qos: .userInteractive)
    private let decodeState = H264DecodeState()
    private let audioPlayer = AudioStreamPlayer()
    private weak var displayLayer: AVSampleBufferDisplayLayer?

    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var audioWSTask: URLSessionWebSocketTask?
    private var audioReconnectTask: Task<Void, Never>?
    private var streamSessionID: String = ""
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var statsTask: Task<Void, Never>?

    private var host: String = ""
    private var port: Int = 47831
    private var token: String = ""
    private var isActive: Bool = false
    private var reconnectAttempt: Int = 0

    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        if self.displayLayer === layer {
            return
        }
        self.displayLayer = layer
        let tb = ensureDisplayTimebase(for: layer)
        let state = decodeState
        let now = ProcessInfo.processInfo.systemUptime
        let shouldRequestKeyframe: Bool
        if case .streaming = status, !audioOnlyMode {
            shouldRequestKeyframe = true
        } else {
            shouldRequestKeyframe = false
        }
        decodeQueue.async {
            state.displayLayer = layer
            state.timebase = tb
            state.resetPacing()
            state.waitingForKeyframe = true
            state.waitingKeyframeSinceUptime = now
        }
        if shouldRequestKeyframe {
            requestKeyframe()
        }
    }

    /// Attaches a unified host-clock CMTimebase to the display layer so frame pacing can
    /// smoothly adapt between ~8ms (low-jitter LAN / LAN Ponte) and 35–55ms (jittery WAN)
    /// without ever tearing down the layer or mixing with `DisplayImmediately`.
    private func ensureDisplayTimebase(for layer: AVSampleBufferDisplayLayer) -> CMTimebase? {
        if let existing = layer.controlTimebase {
            CMTimebaseSetRate(existing, rate: 1.0)
            return existing
        }
        var tbOut: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &tbOut
        ) == noErr, let tb = tbOut {
            CMTimebaseSetRate(tb, rate: 1.0)
            layer.controlTimebase = tb
            return tb
        }
        return nil
    }

    func start(
        host: String,
        port: Int,
        token: String,
        isPonte: Bool,
        displayID: Int = 0,
        audio: Bool = false,
        audioOnly: Bool = false,
        hideCursor: Bool = false,
        virtualDisplay: Bool = false,
        virtualSize: CGSize = CGSize(width: 540, height: 1080)
    ) {
        stop()
        self.host = host
        self.port = port > 0 ? port : 47831
        self.token = token
        self.activeDisplayID = displayID
        self.quality = isPonte ? .smooth : .hd
        self.audioOnlyMode = audioOnly
        self.audioEnabled = audioOnly || audio
        self.hideCursorRequested = !audioOnly && hideCursor
        self.virtualDisplayRequested = !audioOnly && virtualDisplay
        if virtualSize.width >= 200 && virtualSize.height >= 200 {
            self.virtualLogicalSize = virtualSize
            if !audioOnly && virtualDisplay {
                // Pre-seed exact aspect ratio from frame 0 so the canvas never flashes 16:9 -> portrait!
                self.videoSize = CGSize(width: virtualSize.width * 2, height: virtualSize.height * 2)
            }
        }
        self.virtualDisplayNotice = nil
        self.pendingVirtualSizeReconcile = false
        self.isActive = true
        self.reconnectAttempt = 0
        self.lastErrorDetail = nil

        let layer = self.displayLayer
        let tb = layer.flatMap { ensureDisplayTimebase(for: $0) }
        let state = decodeState
        let syncAudio = self.audioEnabled && !audioOnly
        state.socketLock.withLock {
            state.isActiveFlag = true
            state.isBackgrounded = false
        }
        decodeQueue.async {
            state.displayLayer = layer
            state.timebase = tb
            state.audioSyncEnabled = syncAudio
            state.resetPacing()
            state.streamingPublished = false
        }

        if self.audioEnabled {
            audioPlayer.start()
        }
        startStatsLoop()
        connect()
    }

    /// Seamlessly moves an active video/audio stream to a newly promoted route
    /// (e.g., plugging/unplugging USB-C or failing over to AWDL) while preserving
    /// the user's selected quality, display, and audio routing state.
    func switchTransport(host: String, port: Int) {
        let nextPort = port > 0 ? port : 47831
        guard isActive, !host.isEmpty else { return }
        guard self.host != host || self.port != nextPort else { return }
        self.host = host
        self.port = nextPort
        self.reconnectAttempt = 0
        reconnectNow()
    }

    func setAudioEnabled(_ enabled: Bool, muteMac: Bool = true) {
        guard enabled != audioEnabled else { return }
        audioEnabled = enabled
        if enabled {
            audioPlayer.start()
        } else {
            audioPlayer.stop()
        }
        if case .streaming = status {
            let state = decodeState
            let syncAudio = enabled && !audioOnlyMode
            decodeQueue.async {
                state.audioSyncEnabled = syncAudio
                state.resetPacing()
                state.waitingForKeyframe = true
            }
            sendControl([
                "cmd": "audio",
                "enabled": enabled,
                "muteMac": muteMac,
            ])
            if enabled && !audioOnlyMode {
                connectAudioLane()
            } else {
                disconnectAudioLane()
            }
        } else if isActive {
            let state = decodeState
            let syncAudio = enabled && !audioOnlyMode
            decodeQueue.async {
                state.audioSyncEnabled = syncAudio
            }
            reconnectNow()
        }
    }

    func setPrivacyEnabled(_ enabled: Bool) {
        guard !audioOnlyMode, enabled != privacyEnabled else { return }
        privacyEnabled = enabled
        if case .streaming = status {
            sendControl([
                "cmd": "privacy",
                "enabled": enabled,
            ])
        }
    }

    func setHideCursorEnabled(_ enabled: Bool) {
        guard !audioOnlyMode, enabled != hideCursorRequested else { return }
        hideCursorRequested = enabled
        if case .streaming = status {
            sendControl([
                "cmd": "cursor",
                "hide": enabled,
            ])
        }
    }

    func reconnectNow() {
        guard isActive else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        disconnectSocketOnly()
        connect()
    }

    func stop() {
        isActive = false
        decodeState.socketLock.withLock {
            decodeState.isActiveFlag = false
            decodeState.activeWS = nil
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        statsTask?.cancel()
        statsTask = nil
        disconnectSocketOnly()
        audioPlayer.stop()
        audioEnabled = false
        audioOnlyMode = false
        privacyEnabled = false
        hideCursorRequested = false
        virtualDisplayActive = false
        virtualDisplayID = 0
        virtualDisplayRequested = false
        virtualDisplayNotice = nil
        pendingVirtualSizeReconcile = false
        cursorState.reset()
        let state = decodeState
        decodeQueue.async {
            state.formatDesc = nil
            state.audioSyncEnabled = false
            state.resetPacing()
            state.waitingForKeyframe = true
            state.framesInWindow = 0
            state.bytesInWindow = 0
            state.streamingPublished = false
        }
        if let layer = displayLayer {
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        }
        status = .idle
        stats.reset()
    }

    func handleBackgroundTransition() {
        guard isActive else { return }
        // Keep the WebSocket & Virtual Display 100% alive while briefly switched out (e.g. replying to a message),
        // but stop feeding VideoToolbox/AVSampleBufferDisplayLayer in background so iOS never errors the decoder!
        decodeState.socketLock.withLock {
            decodeState.isBackgrounded = true
        }
    }

    func handleForegroundResume() {
        guard isActive else { return }
        decodeState.socketLock.withLock {
            decodeState.isBackgrounded = false
        }
        if let layer = displayLayer {
            layer.sampleBufferRenderer.flush()
        }
        let state = decodeState
        decodeQueue.async {
            state.resetPacing()
            state.waitingForKeyframe = true
        }
        if case .streaming = status {
            sendControl(["cmd": "keyframe"])
        } else if case .reconnecting = status {
            reconnectNow()
        } else if case .error = status {
            reconnectNow()
        }
    }

    func switchQuality(_ next: StreamQuality) {
        guard next != quality else { return }
        quality = next
        if case .streaming = status {
            let state = decodeState
            decodeQueue.async {
                state.resetPacing()
                state.waitingForKeyframe = true
            }
            sendConfig()
        } else if isActive {
            reconnectNow()
        }
    }

    func switchDisplay(_ displayID: Int) {
        guard displayID != activeDisplayID || virtualDisplayRequested || virtualDisplayActive else { return }
        activeDisplayID = displayID
        if let known = displays.first(where: { $0.id == displayID }), known.width > 10, known.height > 10 {
            displayFrame = CGRect(x: known.x, y: known.y, width: Double(known.width), height: Double(known.height))
        }
        virtualDisplayRequested = false
        virtualDisplayActive = false
        virtualDisplayID = 0
        pendingVirtualSizeReconcile = false
        let state = decodeState
        if let layer = displayLayer {
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        }
        decodeQueue.async {
            state.resetPacing()
            state.waitingForKeyframe = true
        }
        if case .streaming = status {
            sendConfig()
        } else if isActive {
            reconnectNow()
        }
    }

    /// Toggles the Beta Dynamic Virtual Display (`CGVirtualDisplay`) sized to match the phone's exact viewport.
    func setVirtualDisplay(enabled: Bool, viewportSize: CGSize) {
        guard !audioOnlyMode else { return }
        if viewportSize.width >= 200 && viewportSize.height >= 200 {
            virtualLogicalSize = viewportSize
        }
        virtualDisplayRequested = enabled
        virtualDisplayNotice = nil
        let state = decodeState
        if let layer = displayLayer {
            layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        }
        decodeQueue.async {
            state.resetPacing()
            state.waitingForKeyframe = true
        }
        if case .streaming = status {
            sendConfig()
        } else if isActive {
            reconnectNow()
        }
    }

    /// Updates virtual display orientation/dimensions dynamically (e.g., portrait <-> landscape rotation).
    func updateVirtualDisplaySize(_ viewportSize: CGSize) {
        guard virtualDisplayRequested, !audioOnlyMode, viewportSize.width >= 200, viewportSize.height >= 200 else { return }
        let oldW = Int(virtualLogicalSize.width.rounded())
        let oldH = Int(virtualLogicalSize.height.rounded())
        let newW = Int(viewportSize.width.rounded())
        let newH = Int(viewportSize.height.rounded())
        guard abs(oldW - newW) >= 12 || abs(oldH - newH) >= 12 else { return }
        virtualLogicalSize = viewportSize
        if case .streaming = status {
            pendingVirtualSizeReconcile = false
            let state = decodeState
            let now = ProcessInfo.processInfo.systemUptime
            decodeQueue.async {
                // Serialize flush() with waitingForKeyframe on decodeQueue so no queued P-frame can slip in after flush!
                state.displayLayer?.sampleBufferRenderer.flush()
                state.resetPacing()
                state.waitingForKeyframe = true
                state.waitingKeyframeSinceUptime = now
            }
            sendConfig()
        } else if isActive {
            // Rotated while connecting/reconnecting: reconcile to the updated virtual size once `ready` arrives.
            pendingVirtualSizeReconcile = true
        }
    }

    func requestKeyframe() {
        sendControl(["cmd": "keyframe"])
    }

    private func sendConfig() {
        pendingVirtualSizeReconcile = false
        var payload: [String: Any] = [
            "cmd": "config",
            "displayId": activeDisplayID,
            "maxWidth": quality.maxWidth,
            "fps": quality.fps,
            "bitrate": quality.bitrate,
            "audio": audioEnabled,
            "muteMac": audioEnabled,
            "privacy": privacyEnabled,
            "hideCursor": hideCursorRequested && !audioOnlyMode,
            "virtual": virtualDisplayRequested,
        ]
        if virtualDisplayRequested {
            payload["virtualWidth"] = max(320, min(2560, Int(virtualLogicalSize.width.rounded())))
            payload["virtualHeight"] = max(320, min(2560, Int(virtualLogicalSize.height.rounded())))
            payload["virtualScale"] = 2
        }
        sendControl(payload)
    }

    private func sendControl(_ obj: [String: Any]) {
        guard let ws = wsTask,
              let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        ws.send(.string(text)) { _ in }
    }

    private func disconnectAudioLane() {
        audioReconnectTask?.cancel()
        audioReconnectTask = nil
        decodeState.socketLock.withLock {
            decodeState.activeAudioWS = nil
        }
        if let aws = audioWSTask {
            aws.cancel(with: .goingAway, reason: nil)
            audioWSTask = nil
        }
    }

    private func disconnectSocketOnly() {
        pingTask?.cancel()
        pingTask = nil
        disconnectAudioLane()
        cursorState.reset()
        decodeState.socketLock.withLock {
            decodeState.activeWS = nil
        }
        if let ws = wsTask {
            ws.send(.string("{\"cmd\":\"stop\"}")) { _ in }
            ws.cancel(with: .goingAway, reason: nil)
            wsTask = nil
        }
        session?.invalidateAndCancel()
        session = nil
    }

    private func connect() {
        guard isActive, !host.isEmpty, !token.isEmpty else {
            status = .error("请先连接 Mac 电视端")
            return
        }

        status = reconnectAttempt == 0 ? .connecting : .reconnecting
        pendingVirtualSizeReconcile = false

        var comps = URLComponents()
        comps.scheme = "ws"
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.contains("://"), let parsed = URLComponents(string: trimmedHost) {
            comps.scheme = (parsed.scheme == "https" || parsed.scheme == "wss") ? "wss" : "ws"
            comps.host = parsed.host.map { RemoteClient.urlHostLiteral($0) }
            comps.port = parsed.port ?? port
        } else {
            comps.host = RemoteClient.urlHostLiteral(trimmedHost)
            comps.port = port
        }
        let sid = UUID().uuidString
        self.streamSessionID = sid
        comps.path = "/ws/screen"
        var qItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "sid", value: sid),
            URLQueryItem(name: "display", value: "\(activeDisplayID)"),
            URLQueryItem(name: "maxWidth", value: "\(quality.maxWidth)"),
            URLQueryItem(name: "fps", value: "\(quality.fps)"),
            URLQueryItem(name: "bitrate", value: "\(quality.bitrate)"),
        ]
        if audioEnabled {
            qItems.append(URLQueryItem(name: "audio", value: "1"))
            qItems.append(URLQueryItem(name: "muteMac", value: "1"))
        }
        if audioOnlyMode {
            qItems.append(URLQueryItem(name: "audioOnly", value: "1"))
        } else {
            if privacyEnabled {
                qItems.append(URLQueryItem(name: "privacy", value: "1"))
            }
            if hideCursorRequested {
                qItems.append(URLQueryItem(name: "hideCursor", value: "1"))
            }
            if virtualDisplayRequested {
                qItems.append(URLQueryItem(name: "virtual", value: "1"))
                qItems.append(URLQueryItem(name: "vw", value: "\(max(320, min(2560, Int(virtualLogicalSize.width.rounded()))))"))
                qItems.append(URLQueryItem(name: "vh", value: "\(max(320, min(2560, Int(virtualLogicalSize.height.rounded()))))"))
                qItems.append(URLQueryItem(name: "vs", value: "2"))
            }
        }
        comps.queryItems = qItems
        guard let url = comps.url else {
            status = .error("无法构建串流地址")
            return
        }

        let state = decodeState
        decodeQueue.async {
            state.formatDesc = nil
            state.resetPacing()
            state.waitingForKeyframe = true
            state.streamingPublished = false
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = 12
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        let sess = URLSession(configuration: cfg)
        let ws = sess.webSocketTask(with: url)
        ws.maximumMessageSize = 8 * 1024 * 1024
        self.session = sess
        self.wsTask = ws
        state.socketLock.withLock {
            state.activeWS = ws
            state.isActiveFlag = true
        }
        ws.resume()
        receiveLoop(for: ws)
        if audioEnabled && !audioOnlyMode {
            connectAudioLane()
        }
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, self.isActive, let current = self.wsTask, current === ws else { break }
                current.send(.string("{\"cmd\":\"ping\"}")) { _ in }
            }
        }
    }

    /// Opens a dedicated `/ws/audio` WebSocket paired with `streamSessionID` so 340-byte AAC
    /// audio packets NEVER wait behind 60fps H.265 keyframes in TCP send/receive buffers!
    private func connectAudioLane() {
        disconnectAudioLane()
        guard isActive, audioEnabled, !audioOnlyMode, !streamSessionID.isEmpty,
              let sess = session, !host.isEmpty, !token.isEmpty else {
            return
        }
        var comps = URLComponents()
        comps.scheme = "ws"
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedHost.contains("://"), let parsed = URLComponents(string: trimmedHost) {
            comps.scheme = (parsed.scheme == "https" || parsed.scheme == "wss") ? "wss" : "ws"
            comps.host = parsed.host.map { RemoteClient.urlHostLiteral($0) }
            comps.port = parsed.port ?? port
        } else {
            comps.host = RemoteClient.urlHostLiteral(trimmedHost)
            comps.port = port
        }
        comps.path = "/ws/audio"
        comps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "sid", value: streamSessionID),
        ]
        guard let url = comps.url else { return }

        let aws = sess.webSocketTask(with: url)
        aws.maximumMessageSize = 64 * 1024
        self.audioWSTask = aws
        decodeState.socketLock.withLock {
            decodeState.activeAudioWS = aws
        }
        aws.resume()
        receiveAudioLoop(for: aws)
    }

    nonisolated private func receiveAudioLoop(for ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            guard let self else { return }
            let stillActive: Bool = self.decodeState.socketLock.withLock {
                self.decodeState.isActiveFlag && self.decodeState.activeAudioWS === ws
            }
            guard stillActive else { return }

            switch result {
            case .success(let message):
                if case .data(let data) = message, let first = data.first, first == 0x05 {
                    if data.count > 9 {
                        let aacData = data.subdata(in: (data.startIndex + 9)..<data.endIndex)
                        // Direct handoff to audio decodeQueue — completely bypasses video decodeQueue!
                        self.audioPlayer.enqueueAAC(aacData)
                    } else if data.count == 9 {
                        self.audioPlayer.enterSilence()
                    }
                }
                self.receiveAudioLoop(for: ws)
            case .failure:
                // Main /ws/screen automatically takes over fallback audio delivery; retry dedicated lane quietly.
                Task { @MainActor in
                    guard self.audioWSTask === ws, self.isActive, self.audioEnabled, !self.audioOnlyMode else { return }
                    self.disconnectAudioLane()
                    self.audioReconnectTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(1.5))
                        guard let self, !Task.isCancelled, self.isActive, self.audioEnabled, !self.audioOnlyMode else { return }
                        self.connectAudioLane()
                    }
                }
            }
        }
    }

    /// Runs completely off `@MainActor` so SwiftUI rendering / touch gestures NEVER stall
    /// incoming 60fps video or 47fps audio WebSocket reads!
    nonisolated private func receiveLoop(for ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            guard let self else { return }
            let stillActive: Bool = self.decodeState.socketLock.withLock {
                self.decodeState.isActiveFlag && self.decodeState.activeWS === ws
            }
            guard stillActive else { return }

            switch result {
            case .success(let message):
                if case .data(let data) = message {
                    // Fast-path audio packets directly to AudioStreamPlayer (never queued behind 60fps H.265 video decode!)
                    if let first = data.first, first == 0x05 {
                        if data.count > 9 {
                            let aacData = data.subdata(in: (data.startIndex + 9)..<data.endIndex)
                            self.audioPlayer.enqueueAAC(aacData)
                        } else if data.count == 9 {
                            self.audioPlayer.enterSilence()
                        }
                    } else {
                        self.decodeQueue.async { [weak self] in
                            self?.handleBinaryPacket(data, from: ws)
                        }
                    }
                }
                self.receiveLoop(for: ws)
            case .failure(let err):
                Task { @MainActor in
                    guard self.wsTask === ws, self.isActive else { return }
                    self.handleDisconnect(err)
                }
            }
        }
    }

    private func handleDisconnect(_ error: Error) {
        // Don't overwrite explicit non-retryable permission / lock screen states
        switch status {
        case .permissionDenied, .screenLocked:
            return
        default:
            break
        }
        disconnectSocketOnly()
        lastErrorDetail = error.localizedDescription
        reconnectAttempt += 1
        status = .reconnecting
        let delaySec: Double = min(4.0, 0.9 + Double(reconnectAttempt - 1) * 0.8)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySec))
            guard let self, !Task.isCancelled, self.isActive else { return }
            self.connect()
        }
    }

    private func startStatsLoop() {
        statsTask?.cancel()
        let state = decodeState
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { break }
                self.decodeQueue.async { [weak self] in
                    let fps = state.framesInWindow
                    let bytes = state.bytesInWindow
                    state.framesInWindow = 0
                    state.bytesInWindow = 0
                    let mbps = (Double(bytes) * 8.0) / 1_000_000.0
                    let now = ProcessInfo.processInfo.systemUptime
                    var needKeyframeKick = false
                    if state.streamingPublished && state.waitingForKeyframe &&
                       state.waitingKeyframeSinceUptime > 0 &&
                       (now - state.waitingKeyframeSinceUptime) >= 2.0 &&
                       (now - state.lastKeyframeWatchdogUptime) >= 3.0 {
                        state.lastKeyframeWatchdogUptime = now
                        needKeyframeKick = true
                    }
                    Task { @MainActor in
                        guard let self else { return }
                        self.stats.update(fps: fps, mbps: mbps)
                        if needKeyframeKick, case .streaming = self.status, !self.audioOnlyMode {
                            self.requestKeyframe()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Binary Packet & Hardware H.264 Decoding (runs on decodeQueue)

    nonisolated private func handleBinaryPacket(_ data: Data, from ws: URLSessionWebSocketTask) {
        guard !data.isEmpty else { return }
        let packetType = data[data.startIndex]

        switch packetType {
        case 0x01:
            let jsonData = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
            handleControlJSON(jsonData, from: ws)

        case 0x02:
            handleH264CodecConfig(data)

        case 0x04:
            handleHEVCCodecConfig(data)

        case 0x03:
            handleVideoFrame(data)

        case 0x05:
            // [1B 0x05][8B ptsUs BE][raw AAC-LC access unit...] (0 AAC bytes = silence marker!)
            if data.count > 9 {
                let aacData = data.subdata(in: (data.startIndex + 9)..<data.endIndex)
                decodeState.bytesInWindow += data.count
                audioPlayer.enqueueAAC(aacData)
            } else if data.count == 9 {
                audioPlayer.enterSilence()
            }

        default:
            break
        }
    }

    nonisolated private func handleControlJSON(_ jsonData: Data, from ws: URLSessionWebSocketTask) {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let msgType = obj["type"] as? String else {
            return
        }

        if msgType == "ready" {
            let w = (obj["width"] as? NSNumber)?.doubleValue ?? 1920
            let h = (obj["height"] as? NSNumber)?.doubleValue ?? 1080
            let dx = (obj["displayX"] as? NSNumber)?.doubleValue ?? 0
            let dy = (obj["displayY"] as? NSNumber)?.doubleValue ?? 0
            let dw = (obj["displayW"] as? NSNumber)?.doubleValue ?? w
            let dh = (obj["displayH"] as? NSNumber)?.doubleValue ?? h
            let dID = (obj["displayId"] as? NSNumber)?.intValue ?? 0
            let fpsVal = (obj["fps"] as? NSNumber)?.intValue ?? 60
            let codecRaw = (obj["codec"] as? String)?.lowercased() ?? "hevc"
            let codecName = codecRaw == "hevc" ? "H.265" : "H.264"
            let privacyState = (obj["privacy"] as? Bool)
            let serverHideCursor = (obj["hideCursor"] as? Bool) ?? false
            let vActive = (obj["virtualDisplayActive"] as? Bool) ?? false
            let vID = (obj["virtualDisplayId"] as? NSNumber)?.intValue ?? 0
            decodeState.targetFPS = max(15, min(60, fpsVal))

            var parsedDisplays: [StreamDisplayInfo] = []
            if let rawDisplays = obj["displays"],
               let dBytes = try? JSONSerialization.data(withJSONObject: rawDisplays),
               let decoded = try? JSONDecoder().decode([StreamDisplayInfo].self, from: dBytes) {
                parsedDisplays = decoded
            }

            Task { @MainActor in
                guard self.isActive, self.wsTask === ws else { return }
                self.reconnectAttempt = 0
                self.codecLabel = codecName
                if let p = privacyState {
                    self.privacyEnabled = p
                }
                self.cursorState.update(
                    shape: serverHideCursor ? nil : "default",
                    serverHidden: serverHideCursor
                )
                let desiredHideCursor = self.hideCursorRequested && !self.audioOnlyMode
                if serverHideCursor != desiredHideCursor {
                    // Reconcile if user toggled local cursor while connecting/reconnecting
                    // (e.g. connect() sent hideCursor=1 before user turned it off).
                    self.sendControl([
                        "cmd": "cursor",
                        "hide": desiredHideCursor,
                    ])
                }
                self.virtualDisplayActive = vActive
                self.virtualDisplayID = vID
                if w > 10 && h > 10 {
                    self.videoSize = CGSize(width: w, height: h)
                }
                if dw > 10 && dh > 10 {
                    self.displayFrame = CGRect(x: dx, y: dy, width: dw, height: dh)
                }
                if dID != 0 {
                    self.activeDisplayID = dID
                }
                if !parsedDisplays.isEmpty {
                    self.displays = parsedDisplays
                }
                self.status = .streaming
                if self.pendingVirtualSizeReconcile && self.virtualDisplayRequested && vActive && !self.audioOnlyMode {
                    self.pendingVirtualSizeReconcile = false
                    let state = self.decodeState
                    let now = ProcessInfo.processInfo.systemUptime
                    self.decodeQueue.async {
                        state.displayLayer?.sampleBufferRenderer.flush()
                        state.resetPacing()
                        state.waitingForKeyframe = true
                        state.waitingKeyframeSinceUptime = now
                    }
                    self.sendConfig()
                }
            }
        } else if msgType == "virtual_notice" {
            let msg = (obj["message"] as? String) ?? ""
            Task { @MainActor in
                self.virtualDisplayActive = false
                self.virtualDisplayRequested = false
                if !msg.isEmpty {
                    self.virtualDisplayNotice = msg
                }
            }
        } else if msgType == "cursor" {
            let shape = (obj["shape"] as? String) ?? "default"
            Task { @MainActor in
                guard self.isActive, self.wsTask === ws else { return }
                self.cursorState.update(shape: shape)
            }
        } else if msgType == "cursor_mode" {
            if let hidden = obj["hidden"] as? Bool {
                Task { @MainActor in
                    guard self.isActive, self.wsTask === ws else { return }
                    self.cursorState.update(shape: hidden ? nil : "default", serverHidden: hidden)
                }
            }
        } else if msgType == "privacy" {
            if let enabled = obj["enabled"] as? Bool {
                Task { @MainActor in
                    self.privacyEnabled = enabled
                }
            }
        } else if msgType == "error" {
            let code = (obj["code"] as? String) ?? "error"
            let message = (obj["message"] as? String) ?? "屏幕共享连接失败"
            Task { @MainActor in
                switch code {
                case "permission_denied":
                    self.status = .permissionDenied(message)
                    self.disconnectSocketOnly()
                case "screen_locked":
                    self.status = .screenLocked(message)
                    self.disconnectSocketOnly()
                default:
                    self.status = .error(message)
                }
            }
        }
    }

    nonisolated private func handleHEVCCodecConfig(_ data: Data) {
        // [1B 0x04][2B w][2B h][1B count][2B len + psBytes]...
        guard data.count >= 8 else { return }
        let base = data.startIndex
        let w = Int(readUInt16BE(data, at: base + 1))
        let h = Int(readUInt16BE(data, at: base + 3))
        let count = Int(data[base + 5])
        guard count >= 3, count <= 16 else { return }

        var cursor = base + 6
        var paramSets: [[UInt8]] = []
        paramSets.reserveCapacity(count)
        for _ in 0..<count {
            guard cursor + 2 <= data.endIndex else { return }
            let len = Int(readUInt16BE(data, at: cursor))
            cursor += 2
            guard len > 0, cursor + len <= data.endIndex else { return }
            paramSets.append(Array(data[cursor..<(cursor + len)]))
            cursor += len
        }

        // Safely construct HEVC CMVideoFormatDescription from VPS/SPS/PPS arrays
        var descOut: CMVideoFormatDescription?
        let sizes = paramSets.map { $0.count }
        let buffers = paramSets.map { arr -> UnsafeMutablePointer<UInt8> in
            let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: arr.count)
            ptr.initialize(from: arr, count: arr.count)
            return ptr
        }
        defer {
            for (ptr, sz) in zip(buffers, sizes) {
                ptr.deinitialize(count: sz)
                ptr.deallocate()
            }
        }
        let constPtrs = buffers.map { UnsafePointer($0) }
        let status: OSStatus = constPtrs.withUnsafeBufferPointer { ptrArr in
            sizes.withUnsafeBufferPointer { sizeArr in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: count,
                    parameterSetPointers: ptrArr.baseAddress!,
                    parameterSetSizes: sizeArr.baseAddress!,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &descOut
                )
            }
        }
        guard status == noErr, let desc = descOut else { return }
        decodeState.formatDesc = desc

        if w > 10 && h > 10 {
            Task { @MainActor in
                let newSize = CGSize(width: w, height: h)
                if self.videoSize != newSize {
                    self.videoSize = newSize
                }
            }
        }
    }

    nonisolated private func handleH264CodecConfig(_ data: Data) {
        // [1B 0x02][2B w][2B h][2B spsLen][sps][2B ppsLen][pps]
        guard data.count >= 9 else { return }
        let base = data.startIndex
        let w = Int(readUInt16BE(data, at: base + 1))
        let h = Int(readUInt16BE(data, at: base + 3))
        let spsLen = Int(readUInt16BE(data, at: base + 5))
        let spsStart = base + 7
        let ppsLenOffset = spsStart + spsLen
        guard ppsLenOffset + 2 <= data.endIndex else { return }
        let ppsLen = Int(readUInt16BE(data, at: ppsLenOffset))
        let ppsStart = ppsLenOffset + 2
        guard ppsStart + ppsLen <= data.endIndex, spsLen > 0, ppsLen > 0 else { return }

        let sps = Array(data[spsStart..<(spsStart + spsLen)])
        let pps = Array(data[ppsStart..<(ppsStart + ppsLen)])

        var descOut: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBufferPointer { spsBuf in
            pps.withUnsafeBufferPointer { ppsBuf in
                guard let spsPtr = spsBuf.baseAddress, let ppsPtr = ppsBuf.baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [spsBuf.count, ppsBuf.count]
                return pointers.withUnsafeBufferPointer { ptrArr in
                    sizes.withUnsafeBufferPointer { sizeArr in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrArr.baseAddress!,
                            parameterSetSizes: sizeArr.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &descOut
                        )
                    }
                }
            }
        }

        guard status == noErr, let desc = descOut else { return }
        decodeState.formatDesc = desc

        if w > 10 && h > 10 {
            Task { @MainActor in
                let newSize = CGSize(width: w, height: h)
                if self.videoSize != newSize {
                    self.videoSize = newSize
                }
            }
        }
    }

    nonisolated private func handleVideoFrame(_ data: Data) {
        // [1B 0x03][1B flags][8B ptsUs BE][AVCC bytes...]
        guard data.count > 10 else { return }
        let base = data.startIndex
        let flags = data[base + 1]
        let isKeyframe = (flags & 0x01) != 0

        guard let fmtDesc = decodeState.formatDesc else {
            if isKeyframe {
                Task { @MainActor in self.requestKeyframe() }
            }
            return
        }

        if decodeState.waitingForKeyframe {
            guard isKeyframe else { return }
            decodeState.waitingForKeyframe = false
        }

        let ptsUs = readUInt64BE(data, at: base + 2)
        let naluLen = data.count - 10
        guard naluLen > 4 else { return }

        var blockBufferOut: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: naluLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: naluLen,
            flags: 0,
            blockBufferOut: &blockBufferOut
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer = blockBufferOut else { return }

        let copyStatus: OSStatus = data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: ptr.advanced(by: 10),
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: naluLen
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let frameDur = CMTime(value: 1, timescale: CMTimeScale(max(15, min(60, decodeState.targetFPS))))
        var timing = CMSampleTimingInfo(
            duration: frameDur,
            presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = naluLen
        var sampleBufferOut: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmtDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBufferOut
        )
        guard sbStatus == noErr, let sampleBuffer = sampleBufferOut else { return }

        let useTimebasePacing = decodeState.timebase != nil

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            if !useTimebasePacing {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isKeyframe ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }

        if useTimebasePacing, let tb = decodeState.timebase {
            let nowUptime = ProcessInfo.processInfo.systemUptime
            let ptsSec = Double(ptsUs) / 1_000_000.0

            // Measure real inter-arrival jitter vs hardware VSync PTS delta (works at any FPS & static screens!)
            if decodeState.lastFrameArrivalUptime > 0 {
                let dtArrive = nowUptime - decodeState.lastFrameArrivalUptime
                let dtPTS = ptsSec - decodeState.lastFramePtsSec
                if dtPTS > 0.002 && dtPTS < 0.5 && dtArrive >= 0 && dtArrive < 0.5 {
                    let transitDiffMs = abs(dtArrive - dtPTS) * 1000.0
                    decodeState.videoJitterMs += (transitDiffMs - decodeState.videoJitterMs) / 16.0
                    let burstClump = dtArrive < 0.004 && dtPTS > 0.012
                    if decodeState.videoJitterMs > 10.0 || burstClump {
                        let desired = min(0.075, max(0.036, 0.022 + decodeState.videoJitterMs * 0.0014))
                        if desired > decodeState.targetCushionSec {
                            decodeState.targetCushionSec = desired
                        }
                        decodeState.lastJitterSpikeUptime = nowUptime
                    } else if decodeState.targetCushionSec > 0.018 &&
                              decodeState.videoJitterMs < 5.5 &&
                              (nowUptime - decodeState.lastJitterSpikeUptime) >= 15.0 {
                        // Smoothly decay cushion back toward 18ms once link stays calm for 15s
                        decodeState.targetCushionSec = max(0.018, decodeState.targetCushionSec - 0.0004)
                    }
                }
            }
            decodeState.lastFrameArrivalUptime = nowUptime
            decodeState.lastFramePtsSec = ptsSec

            // True A/V lip-sync: when phone audio is playing, smoothly align video cushion with the
            // real audio jitter-buffer delay; when audio is off or silent, stay at ultra-low 18ms desktop latency!
            let rawAudioDelay = decodeState.audioSyncEnabled ? audioPlayer.estimatedBufferDelaySec : 0.0
            decodeState.smoothedAudioDelaySec += (rawAudioDelay - decodeState.smoothedAudioDelaySec) * 0.08
            let avSyncFloor = decodeState.audioSyncEnabled
                ? min(0.160, decodeState.smoothedAudioDelaySec * 0.85)
                : 0.0
            let cushion = max(decodeState.targetCushionSec, avSyncFloor)
            if !decodeState.timebaseAnchored {
                CMTimebaseSetTime(tb, time: CMTime(seconds: max(0, ptsSec - cushion), preferredTimescale: 1_000_000))
                CMTimebaseSetRate(tb, rate: 1.0)
                decodeState.currentRate = 1.0
                decodeState.timebaseAnchored = true
            } else {
                let nowTB = CMTimeGetSeconds(CMTimebaseGetTime(tb))
                let lead = ptsSec - nowTB
                let err = lead - cushion
                if lead < -0.150 || lead > 0.250 {
                    // Hard re-anchor ONLY after large drift (pause / reconnect / display switch)
                    CMTimebaseSetTime(tb, time: CMTime(seconds: max(0, ptsSec - cushion), preferredTimescale: 1_000_000))
                    CMTimebaseSetRate(tb, rate: 1.0)
                    decodeState.currentRate = 1.0
                } else {
                    // Smooth rate PLL (0.985...1.015): never jump the VSync clock per frame!
                    let desiredRate: Double = abs(err) < 0.004
                        ? 1.0
                        : max(0.985, min(1.015, 1.0 + err * 0.35))
                    if abs(desiredRate - decodeState.currentRate) >= 0.0015 {
                        CMTimebaseSetRate(tb, rate: desiredRate)
                        decodeState.currentRate = desiredRate
                    }
                }
            }
        }

        // End-to-End Frame ACK (coalesced every 4 frames or >=70ms, always on keyframes) so Mac
        // measures TRUE WAN/Surge Ponte queueing delay & caps in-flight bytes!
        let ackNow = ProcessInfo.processInfo.systemUptime
        decodeState.ackFramesSinceSend += 1
        if isKeyframe || decodeState.ackFramesSinceSend >= 4 || (ackNow - decodeState.lastAckSendUptime) >= 0.070 {
            decodeState.ackFramesSinceSend = 0
            decodeState.lastAckSendUptime = ackNow
            let wsOpt = decodeState.socketLock.withLock { decodeState.activeWS }
            if let ws = wsOpt {
                let atMs = Int64((ackNow * 1000.0).rounded())
                ws.send(.string("{\"cmd\":\"ack\",\"pts\":\(ptsUs),\"at\":\(atMs)}")) { _ in }
            }
        }

        decodeState.framesInWindow += 1
        decodeState.bytesInWindow += data.count

        // While app is briefly backgrounded (e.g. user swiped out to reply to a message),
        // keep ACKs flowing so the socket & Virtual Display stay alive, without crashing VideoToolbox!
        let bg = decodeState.socketLock.withLock { decodeState.isBackgrounded }
        if bg {
            decodeState.waitingForKeyframe = true
            return
        }

        guard let layer = decodeState.displayLayer else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            decodeState.resetPacing()
            decodeState.waitingForKeyframe = true
            Task { @MainActor [weak self] in
                self?.requestKeyframe()
            }
            return
        }
        // AVSampleBufferVideoRenderer.enqueue is thread-safe: enqueue directly on decodeQueue (zero MainActor hop!)
        renderer.enqueue(sampleBuffer)

        if !decodeState.streamingPublished {
            decodeState.streamingPublished = true
            Task { @MainActor [weak self] in
                if let self, self.status != .streaming {
                    self.status = .streaming
                }
            }
        }
    }

    nonisolated private func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    nonisolated private func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        var val: UInt64 = 0
        for i in 0..<8 {
            val = (val << 8) | UInt64(data[offset + i])
        }
        return val
    }
}
