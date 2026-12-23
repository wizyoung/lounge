import AVFoundation
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

enum ScreenControlMode: String {
    case directTouch
    case trackpad

    var title: String {
        switch self {
        case .directTouch: return "触屏直点"
        case .trackpad: return "触控板"
        }
    }

    var icon: String {
        switch self {
        case .directTouch: return "hand.tap.fill"
        case .trackpad: return "rectangle.and.hand.point.up.left.filled"
        }
    }
}

private final class AppIconCache {
    static let shared = AppIconCache()
    private let cache = NSCache<NSString, UIImage>()

    func image(for dataURI: String?) -> UIImage? {
        guard let raw = dataURI, !raw.isEmpty else { return nil }
        let key = raw as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        let b64: String
        if let comma = raw.firstIndex(of: ",") {
            b64 = String(raw[raw.index(after: comma)...])
        } else {
            b64 = raw
        }
        guard let data = Data(base64Encoded: b64), let img = UIImage(data: data) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }
}

/// Isolated 1Hz status pill so FPS updates NEVER re-render ScreenShareView or flicker open Menus!
private struct StreamLiveStatusPill: View {
    @ObservedObject var stats: StreamLiveStats
    let status: ScreenStreamStatus
    let videoSize: CGSize
    let statusDotColor: Color
    let showStreamStats: Bool
    let accentColor: Color
    let onTap: () -> Void

    private var compactText: String {
        switch status {
        case .streaming:
            let w = Int(videoSize.width)
            let h = Int(videoSize.height)
            let longEdge = max(w, h)
            let resTag: String
            if longEdge >= 3200 {
                resTag = "4K"
            } else if longEdge >= 2200 {
                resTag = "2K"
            } else if longEdge >= 1600 {
                resTag = "HD"
            } else {
                resTag = "SD"
            }
            return stats.liveFPS > 0 ? "\(stats.liveFPS)fps · \(resTag)" : resTag
        case .connecting: return "连接中"
        case .reconnecting: return "重连中"
        case .permissionDenied: return "需权限"
        case .screenLocked: return "已锁屏"
        case .error: return "连接失败"
        case .idle: return "准备中"
        }
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6.5, height: 6.5)
                Text(compactText)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.white.opacity(showStreamStats ? 0.18 : 0.09), in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    showStreamStats ? accentColor.opacity(0.75) : .white.opacity(0.12),
                    lineWidth: 0.8
                )
            )
        }
    }
}

private struct LandscapeLiveFPSBadge: View {
    @ObservedObject var stats: StreamLiveStats
    let statusDotColor: Color
    let showStreamStats: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 2) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(stats.liveFPS > 0 ? "\(stats.liveFPS)" : "--")
                    .font(.system(size: 9, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.8))
            }
            .frame(width: 34, height: 34)
            .background(Color.white.opacity(showStreamStats ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}

private struct StreamLiveMetricRows: View {
    @ObservedObject var stats: StreamLiveStats
    let targetFPS: Int
    let maxMbps: Double

    var body: some View {
        Group {
            row("实时帧率", "\(stats.liveFPS) fps / 目标 \(targetFPS) fps")
            row("实时码率", String(format: "%.2f Mbps（上限 %.1f Mbps）", stats.liveMbps, maxMbps))
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@MainActor
final class LocalCursorTracker {
    private(set) var normPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    private var observers: [UUID: (CGPoint) -> Void] = [:]

    @discardableResult
    func addObserver(_ handler: @escaping (CGPoint) -> Void) -> UUID {
        let id = UUID()
        observers[id] = handler
        handler(normPoint)
        return id
    }

    func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    func setNormalized(_ pt: CGPoint) {
        let clamped = CGPoint(
            x: max(0.0, min(1.0, pt.x)),
            y: max(0.0, min(1.0, pt.y))
        )
        normPoint = clamped
        for cb in observers.values {
            cb(clamped)
        }
    }

    func macPoint(in displayFrame: CGRect) -> CGPoint {
        let maxW = max(0.0, displayFrame.size.width - 1.0)
        let maxH = max(0.0, displayFrame.size.height - 1.0)
        return CGPoint(
            x: displayFrame.origin.x + normPoint.x * maxW,
            y: displayFrame.origin.y + normPoint.y * maxH
        )
    }

    func nudgeByMacDelta(dx: Double, dy: Double, displayFrame: CGRect) -> CGPoint {
        let w = max(1.0, Double(displayFrame.size.width))
        let h = max(1.0, Double(displayFrame.size.height))
        let next = CGPoint(
            x: normPoint.x + CGFloat(dx / w),
            y: normPoint.y + CGFloat(dy / h)
        )
        setNormalized(next)
        return macPoint(in: displayFrame)
    }

    #if !targetEnvironment(macCatalyst)
    weak var activeCoordinator: ScreenVideoCanvas.Coordinator?

    func bindCoordinator(_ coord: ScreenVideoCanvas.Coordinator) {
        activeCoordinator = coord
    }

    func unbindCoordinator(_ coord: ScreenVideoCanvas.Coordinator) {
        if activeCoordinator === coord {
            activeCoordinator = nil
        }
    }
    #endif
}

struct ScreenShareView: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var initialAudioEnabled: Bool = false

    @AppStorage("lr.screenShareDisplayID") private var savedScreenDisplayID: Int = 0
    @AppStorage("lr.screenShareVirtualDisplayBeta") private var virtualDisplayBetaDefault: Bool = false
    @AppStorage("lr.screenShareLocalCursor") private var localCursorEnabled: Bool = true
    @AppStorage("lr.screenShareMouseDockMode") private var mouseDockMode: String = "trackpad"
    @StateObject private var stream = ScreenStreamClient()
    @State private var cursorTracker = LocalCursorTracker()
    @State private var controlMode: ScreenControlMode = .directTouch
    @State private var zoomScale: CGFloat = 1.0
    @State private var mouseDockOffset: CGSize = .zero
    @State private var liveStageSize: CGSize = .zero
    @State private var virtualResizeTask: Task<Void, Never>? = nil
    @State private var streamStartTask: Task<Void, Never>? = nil
    @State private var hasStartedStream: Bool = false
    @State private var measuredPortraitStage: CGSize = .zero
    @State private var measuredLandscapeStage: CGSize = .zero
    @State private var resetZoomTick: Int = 0
    @State private var hudVisible: Bool = true
    @State private var showRunningAppsTray: Bool = false
    @State private var isLandscape: Bool = false
    @State private var isDismissing: Bool = false
    @State private var didInvokeDismiss: Bool = false
    @State private var dismissTask: Task<Void, Never>? = nil
    #if !targetEnvironment(macCatalyst)
    @State private var rotationBridge = RotationTransitionBridge()
    #endif
    @State private var inlineKeyboardActive: Bool = false
    @State private var inlineComposing: String = ""
    @State private var inlineLiveController = LiveMacTextController()
    @State private var stickyCtrl: Bool = false
    @State private var stickyOpt: Bool = false
    @State private var stickyShift: Bool = false
    @State private var stickyCmd: Bool = false
    @State private var showBatchKeyboardSheet: Bool = false
    @State private var showUnlockSheet: Bool = false
    @State private var showStreamStats: Bool = false
    @State private var macKeyboardCapture: Bool = true
    @State private var appPollTask: Task<Void, Never>? = nil

    private var accentColor: Color {
        if let src = client.state.activeSource {
            return Color(hex: src.color)
        }
        return Color(hex: "#fb7299")
    }

    private var isStreamingLive: Bool {
        if case .streaming = stream.status { return true }
        return false
    }

    private var macResponderShouldCapture: Bool {
        !inlineKeyboardActive && !showBatchKeyboardSheet && !showUnlockSheet
    }

    private var macDirectInputActive: Bool {
        macResponderShouldCapture && macKeyboardCapture && !client.selfLoopbackProtected && isStreamingLive
    }

    private var macPointerInputActive: Bool {
        !client.selfLoopbackProtected && isStreamingLive
    }

    private var effectiveHideCursor: Bool {
        #if targetEnvironment(macCatalyst)
        return localCursorEnabled && !client.selfLoopbackProtected
        #else
        return localCursorEnabled
        #endif
    }

    private var isMouseDockVisible: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        guard !inlineKeyboardActive, isStreamingLive else { return false }
        switch mouseDockMode {
        case "always": return true
        case "off": return false
        default: return controlMode == .trackpad
        }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private func clampedDockOffset(_ proposed: CGSize, in stage: CGSize) -> CGSize {
        let maxX = max(0, (stage.width - 216) * 0.5)
        let maxUp = max(0, stage.height - 92)
        return CGSize(
            width: max(-maxX, min(maxX, proposed.width)),
            height: max(-maxUp, min(0, proposed.height))
        )
    }
    #endif

    private var hasAnyStickyModifier: Bool {
        stickyCtrl || stickyOpt || stickyShift || stickyCmd
    }

    private var activeRunningApp: MacRunningApp? {
        client.runningApps.first(where: { $0.active }) ?? client.runningApps.first
    }

    var body: some View {
        ZStack {
            Color(hex: "#05060a").ignoresSafeArea()

            // Unified structural container: keeps `videoStageView` (ScreenVideoCanvas + AVSampleBufferDisplayLayer)
            // at ONE permanent SwiftUI identity across Portrait <-> Landscape so rotating NEVER destroys the
            // video layer or triggers a black keyframe wait!
            unifiedLayout
        }
        #if !targetEnvironment(macCatalyst)
        .background(
            RotationTransitionObserverView(bridge: rotationBridge)
                .allowsHitTesting(false)
        )
        #endif
        .preferredColorScheme(.dark)
        .statusBarHidden(isLandscape || !hudVisible)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            isDismissing = false
            didInvokeDismiss = false
            dismissTask?.cancel()
            dismissTask = nil
            #if !targetEnvironment(macCatalyst)
            rotationBridge.onTransitionCompleted = nil
            UIApplication.shared.isIdleTimerDisabled = true
            OrientationLock.shared.unlockForScreenShare()
            updateIsLandscapeFlag()
            #endif
            hasStartedStream = false
            startAppPolling()
            if !virtualDisplayBetaDefault {
                beginInitialStream()
            } else {
                // Wait briefly for GeometryReader to report the exact settled stage dimensions (typically 16-60ms)
                // so the Virtual Display is created ONCE at the exact final aspect ratio (zero jitter/re-creation!).
                streamStartTask?.cancel()
                streamStartTask = Task {
                    try? await Task.sleep(for: .milliseconds(160))
                    guard !Task.isCancelled else { return }
                    beginInitialStream()
                }
            }
        }
        .onDisappear {
            didInvokeDismiss = true
            dismissTask?.cancel()
            dismissTask = nil
            #if !targetEnvironment(macCatalyst)
            rotationBridge.onTransitionCompleted = nil
            #endif
            streamStartTask?.cancel()
            streamStartTask = nil
            hasStartedStream = false
            virtualResizeTask?.cancel()
            virtualResizeTask = nil
            appPollTask?.cancel()
            appPollTask = nil
            inlineKeyboardActive = false
            clearStickyModifiers()
            client.setLockedPointerDisplay(0)
            stream.stop()
            #if !targetEnvironment(macCatalyst)
            UIApplication.shared.isIdleTimerDisabled = false
            if OrientationLock.shared.supportedMask != .portrait {
                OrientationLock.shared.lockPortrait()
            }
            #endif
        }
        .onChange(of: stream.activeDisplayID) { _, newID in
            if newID > 0 {
                client.setLockedPointerDisplay(newID)
            }
            cursorTracker.setNormalized(CGPoint(x: 0.5, y: 0.5))
            if zoomScale > 1.01 {
                resetZoomTick += 1
                zoomScale = 1.0
            }
        }
        .onChange(of: stream.displayFrame) { _, _ in
            // Refresh Mac server's display bounds cache whenever Virtual Display resizes
            // (fixed serialNum preserves activeDisplayID across Portrait <-> Landscape).
            if stream.activeDisplayID > 0 {
                client.setLockedPointerDisplay(stream.activeDisplayID)
            }
        }
        .onChange(of: effectiveHideCursor) { _, hidden in
            stream.setHideCursorEnabled(hidden)
        }
        .onChange(of: stream.virtualDisplayActive) { _, active in
            if zoomScale > 1.01 {
                resetZoomTick += 1
                zoomScale = 1.0
            }
            if active {
                Task { await client.fetchRunningApps() }
            }
        }
        .onChange(of: stream.status) { _, newStatus in
            if case .streaming = newStatus, stream.activeDisplayID > 0 {
                client.setLockedPointerDisplay(stream.activeDisplayID)
            }
        }
        .onChange(of: controlMode) { _, _ in
            if stream.activeDisplayID > 0 {
                client.setLockedPointerDisplay(stream.activeDisplayID)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                client.handleForegroundResume()
                stream.handleForegroundResume()
                if stream.activeDisplayID > 0 {
                    client.setLockedPointerDisplay(stream.activeDisplayID)
                }
                Task { await client.fetchRunningApps() }
            } else if phase == .background {
                stream.handleBackgroundTransition()
                client.handleBackgroundTransition()
            }
        }
        .onChange(of: client.activeRouteKey) { _, _ in
            let targetHost = client.activeHost.isEmpty ? client.host : client.activeHost
            let targetPort = client.activePort > 0 ? client.activePort : client.tcpPort
            stream.switchTransport(host: targetHost, port: targetPort)
        }
        .onChange(of: client.state.screenLocked) { _, locked in
            if locked == false {
                if case .screenLocked = stream.status {
                    stream.reconnectNow()
                }
            } else if locked == true {
                if case .streaming = stream.status {
                    stream.status = .screenLocked("Mac 已锁屏，解锁后自动恢复实时画面。")
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            updateIsLandscapeFlag()
            DispatchQueue.main.async {
                updateIsLandscapeFlag()
            }
        }
        .onChange(of: isLandscape) { _, landscape in
            showRunningAppsTray = false
            mouseDockOffset = .zero
            // Only resize Virtual Display on genuine Portrait <-> Landscape flips (never on toolbar/keyboard height ticks or dismissal!)
            guard !isDismissing, stream.virtualDisplayRequested else { return }
            virtualResizeTask?.cancel()
            virtualResizeTask = Task {
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled else { return }
                stream.updateVirtualDisplaySize(preferredVirtualLogicalSize(landscape: landscape))
            }
        }
        .onChange(of: stream.virtualDisplayNotice) { _, notice in
            if let notice, !notice.isEmpty {
                client.showToast(notice)
            }
        }
        .sheet(isPresented: $showBatchKeyboardSheet) {
            RemoteKeyboardSheet(initialTarget: client.interaction.input, onOpenSiteSearch: {
                showBatchKeyboardSheet = false
            })
            .environmentObject(client)
        }
        .sheet(isPresented: $showUnlockSheet, onDismiss: {
            if client.state.screenLocked != true {
                stream.reconnectNow()
            }
        }) {
            UnlockMacSheet()
                .environmentObject(client)
        }
    }

    // MARK: - Unified Zero-Obstruction Layout (Stable Video Layer Identity Across Rotation)

    private var unifiedLayout: some View {
        HStack(spacing: 0) {
            if isLandscape && hudVisible && !inlineKeyboardActive {
                landscapeLeftRail
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            VStack(spacing: 0) {
                if !isLandscape && hudVisible {
                    portraitTopBezelBar
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                videoStageView
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)

                if inlineKeyboardActive {
                    inlineKeyboardDock
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if !isLandscape && hudVisible {
                    portraitBottomBezelBar
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)

            if isLandscape && hudVisible && !inlineKeyboardActive {
                landscapeRightRail
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    private var videoStageView: some View {
        ZStack {
            ScreenVideoCanvas(
                stream: stream,
                client: client,
                cursorTracker: cursorTracker,
                controlMode: controlMode,
                localCursorEnabled: effectiveHideCursor,
                mouseDockVisible: isMouseDockVisible,
                keyboardActive: inlineKeyboardActive,
                isLandscape: isLandscape,
                macResponderActive: macResponderShouldCapture,
                macKeyboardCaptureEnabled: macDirectInputActive,
                macPointerCaptureEnabled: macPointerInputActive,
                accent: UIColor(accentColor),
                resetZoomTick: resetZoomTick,
                onZoomChanged: { scale in
                    zoomScale = scale
                },
                onExitScreenShare: {
                    closeScreenShare()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            liveStageSize = geo.size
                            updateIsLandscapeFlag()
                            recordMeasuredStageSize(geo.size)
                        }
                        .onChange(of: geo.size) { _, newSize in
                            liveStageSize = newSize
                            updateIsLandscapeFlag()
                            #if !targetEnvironment(macCatalyst)
                            mouseDockOffset = clampedDockOffset(mouseDockOffset, in: newSize)
                            #endif
                            recordMeasuredStageSize(newSize)
                        }
                }
            )

            overlayForStatus

            // Top-aligned floating telemetry / loopback banner / toast inside stage
            VStack(spacing: 8) {
                #if targetEnvironment(macCatalyst)
                if client.selfLoopbackProtected {
                    macLoopbackShieldBanner
                }
                #endif
                if showStreamStats {
                    HStack {
                        streamInspectorCard
                        Spacer()
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
                }
                if let toast = client.toast, !toast.isEmpty {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color(hex: "#161a26").opacity(0.92), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.8))
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .allowsHitTesting(showStreamStats || client.selfLoopbackProtected)

            // Clean, non-intrusive 1-tap Reset Zoom capsule (ONLY when locally zoomed in)
            if zoomScale > 1.05 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            Haptics.shared.tap()
                            resetZoomTick += 1
                            zoomScale = 1.0
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .font(.system(size: 10, weight: .bold))
                                Text(String(format: "%.1f× 复位", zoomScale))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.94), in: Capsule())
                            .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
                        }
                    }
                }
                .padding(.trailing, 12)
                .padding(.bottom, 12)
                .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .bottomTrailing)))
            }

            #if !targetEnvironment(macCatalyst)
            // One-hand floating mouse dock: L press-and-drag, hold-biased auto-scroll strip (tap=middle click), R tap/aim-and-right-click
            if isMouseDockVisible {
                VStack {
                    Spacer()
                    MobileMouseDockView(
                        sensitivity: client.trackpadSensitivity,
                        supportsMiddleClick: client.supportsExtendedMouseButtons,
                        onLeftClick: {
                            if let coord = cursorTracker.activeCoordinator {
                                coord.handleTrackpadTap()
                            } else {
                                Haptics.shared.click()
                                if stream.cursorState.serverCursorHidden {
                                    let mac = cursorTracker.macPoint(in: stream.displayFrame)
                                    client.sendPointerAbs(x: mac.x, y: mac.y, action: "left")
                                } else {
                                    client.sendPointerClick("left")
                                }
                            }
                        },
                        onLeftDragStart: {
                            cursorTracker.activeCoordinator?.handleTrackpadDragStart()
                            cursorTracker.activeCoordinator?.beginEdgePanInteraction()
                        },
                        onCursorMove: { dx, dy in
                            cursorTracker.activeCoordinator?.handleTrackpadMove(dx: dx, dy: dy)
                        },
                        onLeftDragEnd: {
                            if let coord = cursorTracker.activeCoordinator {
                                coord.endEdgePanInteraction()
                                coord.handleTrackpadDragEnd()
                            } else if stream.cursorState.serverCursorHidden {
                                let mac = cursorTracker.macPoint(in: stream.displayFrame)
                                client.sendPointerAbs(x: mac.x, y: mac.y, action: "drag-end")
                            } else {
                                client.sendPointerDragEnd()
                            }
                        },
                        onRightClick: {
                            Haptics.shared.rightClick()
                            sendCurrentRightClick()
                        },
                        onRightAimStart: {
                            Haptics.shared.tick()
                            cursorTracker.activeCoordinator?.beginEdgePanInteraction()
                        },
                        onRightAimEnd: { shouldClick in
                            cursorTracker.activeCoordinator?.endEdgePanInteraction()
                            if shouldClick {
                                Haptics.shared.rightClick()
                                sendCurrentRightClick()
                            }
                        },
                        onMiddleClick: {
                            guard client.supportsExtendedMouseButtons else { return }
                            Haptics.shared.click()
                            cursorTracker.activeCoordinator?.handleTrackpadMiddleClick()
                        },
                        onScrollBegan: {
                            cursorTracker.activeCoordinator?.syncCursorBeforeDockScroll()
                        },
                        onScroll: { dx, dy in
                            client.sendPointerScroll(dx: dx, dy: dy)
                        },
                        onScrollEnd: {
                            client.sendPointerScrollEnd()
                        },
                        onDockDragDelta: { dx, dy in
                            let next = CGSize(width: mouseDockOffset.width + dx, height: mouseDockOffset.height + dy)
                            mouseDockOffset = clampedDockOffset(next, in: liveStageSize)
                        }
                    )
                    .frame(width: 212, height: 44)
                    .offset(mouseDockOffset)
                }
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            #endif

            // Floating Vertical Running Apps Popover (unified Portrait & Landscape, never squeezes video!)
            if showRunningAppsTray && !inlineKeyboardActive {
                runningAppsPopoverOverlay
            }

            // Minimal restore handle when HUD is hidden
            if !hudVisible && !inlineKeyboardActive {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            Haptics.shared.tap()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                hudVisible = true
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(statusDotColor)
                                    .frame(width: 7, height: 7)
                                Image(systemName: "slider.horizontal.3")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.9))
                        }
                    }
                    Spacer()
                }
                .padding(.top, 10)
                .padding(.trailing, 12)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    // MARK: - Portrait Bezel Bars (Zero Overlap with Mac Menu Bar & Dock!)

    private var portraitTopBezelBar: some View {
        HStack(spacing: 5) {
            Button {
                Haptics.shared.tap()
                closeScreenShare()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Color.white.opacity(0.10), in: Circle())
            }

            // Isolated 1Hz telemetry pill (never triggers parent ScreenShareView re-renders or Menu flicker!)
            StreamLiveStatusPill(
                stats: stream.stats,
                status: stream.status,
                videoSize: stream.videoSize,
                statusDotColor: statusDotColor,
                showStreamStats: showStreamStats,
                accentColor: accentColor,
                onTap: {
                    Haptics.shared.tap()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showStreamStats.toggle()
                    }
                }
            )

            Spacer(minLength: 2)

            #if targetEnvironment(macCatalyst)
            Button {
                if client.selfLoopbackProtected {
                    client.allowSelfLoopbackOverride = true
                } else {
                    macKeyboardCapture.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: macDirectInputActive ? "keyboard.fill" : "keyboard")
                        .font(.caption2.weight(.semibold))
                    Text(client.selfLoopbackProtected ? "自环保护" : (macKeyboardCapture ? "直通" : "暂停"))
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(macDirectInputActive ? .black : .white)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(
                    client.selfLoopbackProtected
                        ? Color(hex: "#ff9f0a")
                        : (macDirectInputActive ? Color(hex: "#32d74b") : Color.white.opacity(0.10)),
                    in: Capsule()
                )
            }
            #else
            // Control mode toggle (Direct Touch <-> Trackpad)
            Button {
                Haptics.shared.click()
                withAnimation(.easeInOut(duration: 0.16)) {
                    controlMode = (controlMode == .directTouch) ? .trackpad : .directTouch
                }
            } label: {
                Image(systemName: controlMode.icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(controlMode == .trackpad ? .black : .white)
                    .frame(width: 30, height: 30)
                    .background(
                        controlMode == .trackpad ? Color.white : Color.white.opacity(0.10),
                        in: Circle()
                    )
            }
            .accessibilityLabel(controlMode.title)
            #endif

            // Prominent Display Picker pill (Physical Displays + Beta Virtual Display)
            displaySwitcherMenu(compact: false)

            // Bidirectional Clipboard Menu
            clipboardActionMenu(compact: true)

            // 1-tap Audio Routing Toggle
            Button {
                Haptics.shared.click()
                stream.setAudioEnabled(!stream.audioEnabled, muteMac: true)
            } label: {
                Image(systemName: "headphones")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(stream.audioEnabled ? .black : .white)
                    .frame(width: 30, height: 30)
                    .background(
                        stream.audioEnabled ? Color(hex: "#32d74b") : Color.white.opacity(0.10),
                        in: Circle()
                    )
            }
            .accessibilityLabel(stream.audioEnabled ? "关闭投屏音频" : "开启投屏音频")

            // More Actions Menu (Quality, Dock Summon, Privacy, Sensitivity, Rotate, Hide)
            moreSettingsMenu
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(hex: "#080a10"))
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
        }
    }

    private var portraitBottomBezelBar: some View {
        HStack(spacing: 4) {
            // Running Mac Apps Switcher Button (shows live active Mac app icon!)
            Button {
                Haptics.shared.tap()
                Task { await client.fetchRunningApps() }
                withAnimation(.easeOut(duration: 0.16)) {
                    showRunningAppsTray.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    macAppIconView(activeRunningApp, size: 22)
                    if showRunningAppsTray {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 36)
                .background(
                    showRunningAppsTray ? Color.white.opacity(0.18) : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
            }
            .accessibilityLabel("切换运行中的应用")

            Spacer(minLength: 2)

            bezelIconButton(systemName: "magnifyingglass", label: "聚焦搜索") {
                Haptics.shared.tap()
                client.sendKey("cmd+space")
            }

            windowLayoutMenu(compact: false)

            bezelIconButton(systemName: "rectangle.3.group", label: "调度中心") {
                Haptics.shared.tap()
                client.sendDockSwipeAction("up", onDisplayFrame: stream.displayFrame)
            }

            bezelIconButton(systemName: "chevron.left.square", label: "左桌面") {
                Haptics.shared.tap()
                client.sendDockSwipeAction("left", onDisplayFrame: stream.displayFrame)
            }

            bezelIconButton(systemName: "chevron.right.square", label: "右桌面") {
                Haptics.shared.tap()
                client.sendDockSwipeAction("right", onDisplayFrame: stream.displayFrame)
            }

            bezelIconButton(systemName: "cursorarrow.click.2", label: "右键") {
                Haptics.shared.rightClick()
                sendCurrentRightClick()
            }

            #if !targetEnvironment(macCatalyst)
            let hasInput = client.interaction.input != nil
            bezelIconButton(
                systemName: "keyboard",
                label: "键盘",
                highlighted: hasInput
            ) {
                Haptics.shared.tap()
                withAnimation(.easeInOut(duration: 0.2)) {
                    showStreamStats = false
                    showRunningAppsTray = false
                    inlineKeyboardActive = true
                }
            }
            #else
            bezelIconButton(systemName: "text.cursor", label: "整段粘贴") {
                showBatchKeyboardSheet = true
            }
            #endif
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(hex: "#080a10"))
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.08)).frame(height: 0.5)
        }
    }

    // MARK: - Landscape Side Rails (Yosei-Inspired Zero-Obstruction Bezel Controls)

    private var landscapeLeftRail: some View {
        GeometryReader { railGeo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 12) {
                    Button {
                        Haptics.shared.tap()
                        closeScreenShare()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.11), in: Circle())
                    }

                    LandscapeLiveFPSBadge(
                        stats: stream.stats,
                        statusDotColor: statusDotColor,
                        showStreamStats: showStreamStats,
                        onTap: {
                            Haptics.shared.tap()
                            withAnimation(.easeInOut(duration: 0.18)) {
                                showStreamStats.toggle()
                            }
                        }
                    )

                    #if !targetEnvironment(macCatalyst)
                    Button {
                        Haptics.shared.click()
                        withAnimation(.easeInOut(duration: 0.16)) {
                            controlMode = (controlMode == .directTouch) ? .trackpad : .directTouch
                        }
                    } label: {
                        Image(systemName: controlMode.icon)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(controlMode == .trackpad ? .black : .white)
                            .frame(width: 34, height: 34)
                            .background(controlMode == .trackpad ? Color.white : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    Button {
                        Haptics.shared.tap()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showStreamStats = false
                            showRunningAppsTray = false
                            inlineKeyboardActive.toggle()
                        }
                    } label: {
                        Image(systemName: "keyboard")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(inlineKeyboardActive ? .black : .white)
                            .frame(width: 34, height: 34)
                            .background(inlineKeyboardActive ? Color(hex: "#32d74b") : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    #endif

                    Spacer(minLength: 4)

                    // Active Mac App Switcher Button on bottom-left rail (opens unified vertical scrollable popover)
                    Button {
                        Haptics.shared.tap()
                        Task { await client.fetchRunningApps() }
                        withAnimation(.easeOut(duration: 0.16)) {
                            showRunningAppsTray.toggle()
                        }
                    } label: {
                        macAppIconView(activeRunningApp, size: 26)
                            .frame(width: 36, height: 36)
                            .background(
                                showRunningAppsTray ? Color.white.opacity(0.22) : Color.white.opacity(0.09),
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(showRunningAppsTray ? accentColor.opacity(0.85) : .clear, lineWidth: 1)
                            )
                    }
                    .accessibilityLabel("切换运行中的应用")
                }
                .padding(.vertical, 10)
                .frame(width: 48)
                .frame(minHeight: railGeo.size.height)
            }
        }
        .frame(width: 48)
        .frame(maxHeight: .infinity)
        .clipped()
        .background(Color(hex: "#080a10"))
        .overlay(alignment: .trailing) {
            Rectangle().fill(.white.opacity(0.08)).frame(width: 0.5)
        }
    }

    private var landscapeRightRail: some View {
        GeometryReader { railGeo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 12) {
                    clipboardActionMenu(compact: true)

                    displaySwitcherMenu(compact: true)

                    Button {
                        Haptics.shared.click()
                        stream.setAudioEnabled(!stream.audioEnabled, muteMac: true)
                    } label: {
                        Image(systemName: "headphones")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(stream.audioEnabled ? .black : .white)
                            .frame(width: 34, height: 34)
                            .background(stream.audioEnabled ? Color(hex: "#32d74b") : Color.white.opacity(0.10), in: Circle())
                    }

                    moreSettingsMenu

                    Spacer(minLength: 4)

                    bezelIconButton(systemName: "magnifyingglass", label: "聚焦搜索") {
                        Haptics.shared.tap()
                        client.sendKey("cmd+space")
                    }

                    windowLayoutMenu(compact: true)

                    bezelIconButton(systemName: "rectangle.3.group", label: "调度中心") {
                        Haptics.shared.tap()
                        client.sendDockSwipeAction("up", onDisplayFrame: stream.displayFrame)
                    }

                    Menu {
                        Button {
                            Haptics.shared.tap()
                            client.sendDockSwipeAction("left", onDisplayFrame: stream.displayFrame)
                        } label: {
                            Label("向左切换桌面", systemImage: "arrow.left.square")
                        }
                        Button {
                            Haptics.shared.tap()
                            client.sendDockSwipeAction("right", onDisplayFrame: stream.displayFrame)
                        } label: {
                            Label("向右切换桌面", systemImage: "arrow.right.square")
                        }
                        Divider()
                        Button {
                            Haptics.shared.click()
                            client.summonMacDock(onDisplayID: stream.activeDisplayID)
                            client.showToast("正在将 Dock 栏拉回当前屏…")
                        } label: {
                            Label("拉回 Dock 栏到当前屏", systemImage: "dock.rectangle")
                        }
                        Button {
                            Haptics.shared.rightClick()
                            sendCurrentRightClick()
                        } label: {
                            Label("发送右键点击", systemImage: "cursorarrow.click.2")
                        }
                        Button {
                            Haptics.shared.tap()
                            client.sendKey("escape")
                        } label: {
                            Label("发送 Esc", systemImage: "escape")
                        }
                    } label: {
                        Image(systemName: "command")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .padding(.vertical, 10)
                .frame(width: 48)
                .frame(minHeight: railGeo.size.height)
            }
        }
        .frame(width: 48)
        .frame(maxHeight: .infinity)
        .clipped()
        .background(Color(hex: "#080a10"))
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.08)).frame(width: 0.5)
        }
    }

    // MARK: - Shared Controls (Vertical Running Apps Popover, Clipboard, Display Switcher, More Menu)

    private var runningAppsPopoverOverlay: some View {
        let stageW = liveStageSize.width > 120 ? liveStageSize.width : 360
        let stageH = liveStageSize.height > 120 ? liveStageSize.height : 500
        let cardW = min(max(220, stageW - 24), isLandscape ? 268 : 260)
        let maxListH = max(116, min(isLandscape ? stageH - 82 : stageH * 0.56, isLandscape ? 248 : 344))
        let rowHeight: CGFloat = 46
        let contentH = CGFloat(max(1, client.runningApps.count)) * rowHeight + 8
        let listH = min(maxListH, max(56, contentH))
        let isScrollable = contentH > maxListH + 4
        let canPullToPhysical = !stream.virtualDisplayActive && stream.activeDisplayID > 0 && stream.displays.count > 1

        return ZStack(alignment: .bottomLeading) {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.16)) {
                        showRunningAppsTray = false
                    }
                }

            VStack(spacing: 0) {
                // Header
                HStack(spacing: 7) {
                    Text("运行中的应用")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                    if !client.runningApps.isEmpty {
                        Text("\(client.runningApps.count)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.10), in: Capsule())
                    }
                    if stream.virtualDisplayActive {
                        Text("点击拉入虚拟屏")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(hex: "#64d2ff"))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button {
                        Haptics.shared.tap()
                        Task { await client.fetchRunningApps() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(width: 26, height: 26)
                            .background(Color.white.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("刷新应用列表")

                    Button {
                        Haptics.shared.tap()
                        withAnimation(.easeOut(duration: 0.16)) {
                            showRunningAppsTray = false
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.78))
                            .frame(width: 26, height: 26)
                            .background(Color.white.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("收起应用列表")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                Rectangle()
                    .fill(.white.opacity(0.10))
                    .frame(height: 0.5)

                // Vertical scrollable stack of running Mac apps
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 4) {
                        if client.runningApps.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white.opacity(0.75))
                                Text("正在读取 Mac 运行中的应用…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44)
                        } else {
                            ForEach(client.runningApps) { app in
                                HStack(spacing: 6) {
                                    Button {
                                        Haptics.shared.tap()
                                        let targetVirtual = stream.virtualDisplayActive && stream.virtualDisplayID > 0
                                            ? stream.virtualDisplayID
                                            : nil
                                        withAnimation(.easeOut(duration: 0.16)) {
                                            showRunningAppsTray = false
                                        }
                                        Task { await client.activateRunningApp(app, moveToDisplayID: targetVirtual) }
                                    } label: {
                                        HStack(spacing: 10) {
                                            macAppIconView(app, size: 26)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(app.name)
                                                    .font(.subheadline.weight(app.active ? .semibold : .medium))
                                                    .foregroundStyle(.white)
                                                    .lineLimit(1)
                                                if app.active {
                                                    Text("当前前台")
                                                        .font(.system(size: 10, weight: .medium))
                                                        .foregroundStyle(accentColor)
                                                }
                                            }
                                            Spacer(minLength: 2)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if canPullToPhysical {
                                        Button {
                                            Haptics.shared.click()
                                            let targetID = stream.activeDisplayID
                                            withAnimation(.easeOut(duration: 0.16)) {
                                                showRunningAppsTray = false
                                            }
                                            Task { await client.activateRunningApp(app, moveToDisplayID: targetID) }
                                        } label: {
                                            Image(systemName: "rectangle.portrait.and.arrow.right")
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.78))
                                                .frame(width: 30, height: 30)
                                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("将「\(app.name)」移到当前屏幕")
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minHeight: 42)
                                .background(
                                    app.active ? accentColor.opacity(0.22) : Color.white.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(
                                            app.active ? accentColor.opacity(0.72) : .white.opacity(0.08),
                                            lineWidth: 0.8
                                        )
                                )
                                .contextMenu {
                                    Button {
                                        withAnimation(.easeOut(duration: 0.16)) {
                                            showRunningAppsTray = false
                                        }
                                        Task { await client.activateRunningApp(app) }
                                    } label: {
                                        Label("切换到「\(app.name)」", systemImage: "macwindow")
                                    }
                                    if stream.activeDisplayID > 0 {
                                        Button {
                                            let targetID = stream.activeDisplayID
                                            withAnimation(.easeOut(duration: 0.16)) {
                                                showRunningAppsTray = false
                                            }
                                            Task { await client.activateRunningApp(app, moveToDisplayID: targetID) }
                                        } label: {
                                            Label("移到当前屏幕", systemImage: "rectangle.portrait.and.arrow.right")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .frame(height: listH)

                if isScrollable {
                    Rectangle()
                        .fill(.white.opacity(0.08))
                        .frame(height: 0.5)
                    Text("上下滑动查看全部 \(client.runningApps.count) 个应用")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.48))
                        .padding(.vertical, 5)
                }
            }
            .frame(width: cardW)
            .background(Color(hex: "#10131d").opacity(0.96), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(.white.opacity(0.14), lineWidth: 0.9)
            )
            .shadow(color: .black.opacity(0.58), radius: 20, y: 8)
            .padding(.leading, 10)
            .padding(.bottom, 10)
            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottomLeading)))
        }
        .zIndex(25)
    }

    @ViewBuilder
    private func macAppIconView(_ app: MacRunningApp?, size: CGFloat) -> some View {
        if let app, let img = AppIconCache.shared.image(for: app.icon) {
            Image(uiImage: img)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: size * 0.62, weight: .semibold))
                .foregroundStyle(.white.opacity(0.86))
                .frame(width: size, height: size)
        }
    }

    private func bezelIconButton(
        systemName: String,
        label: String,
        highlighted: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(highlighted ? .black : .white.opacity(0.9))
                .frame(width: 34, height: 34)
                .background(
                    highlighted ? Color(hex: "#32d74b") : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        }
        .accessibilityLabel(label)
    }

    private func displaySwitcherMenu(compact: Bool) -> some View {
        let physicalDisplays = stream.displays.filter { $0.isVirtual != true }
        let showBetaVirtual = virtualDisplayBetaDefault || stream.virtualDisplayActive
        return Menu {
            Section("实体显示器") {
                ForEach(physicalDisplays) { d in
                    Button {
                        Haptics.shared.tap()
                        savedScreenDisplayID = d.id
                        stream.switchDisplay(d.id)
                    } label: {
                        HStack {
                            Image(systemName: d.isBuiltIn ? "laptopcomputer" : "tv")
                            Text("\(displayDisplayName(d)) (\(d.width)×\(d.height))")
                            if !stream.virtualDisplayActive && d.id == stream.activeDisplayID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            if showBetaVirtual {
                Section("实验功能") {
                    Button {
                        Haptics.shared.click()
                        if stream.virtualDisplayActive {
                            let fallbackID = physicalDisplays.first(where: { $0.isBuiltIn })?.id ?? physicalDisplays.first?.id ?? 0
                            stream.switchDisplay(fallbackID)
                        } else {
                            stream.setVirtualDisplay(enabled: true, viewportSize: preferredVirtualLogicalSize(landscape: isLandscape))
                        }
                    } label: {
                        HStack {
                            Image(systemName: "iphone.gen3")
                            Text("手机专属虚拟屏 · BETA")
                            if stream.virtualDisplayActive {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            if compact {
                Image(systemName: stream.virtualDisplayActive ? "iphone.gen3" : (activeStreamDisplay?.isBuiltIn == true ? "laptopcomputer" : "tv"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(stream.virtualDisplayActive ? .black : .white)
                    .frame(width: 34, height: 34)
                    .background(stream.virtualDisplayActive ? Color(hex: "#64d2ff") : Color.white.opacity(0.10), in: Circle())
            } else {
                HStack(spacing: 4) {
                    Image(systemName: stream.virtualDisplayActive ? "iphone.gen3" : (activeStreamDisplay?.isBuiltIn == true ? "laptopcomputer" : "tv"))
                        .font(.system(size: 11, weight: .semibold))
                    Text(stream.virtualDisplayActive ? "虚拟屏" : activeStreamDisplayShortTitle)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(stream.virtualDisplayActive ? Color.black.opacity(0.65) : .secondary)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(stream.virtualDisplayActive ? .black : .white)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 6)
                .background(stream.virtualDisplayActive ? Color(hex: "#64d2ff") : Color.white.opacity(0.10), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(stream.virtualDisplayActive ? 0.0 : 0.14), lineWidth: 0.7))
            }
        }
        .accessibilityLabel("切换显示器")
    }

    private func computeVirtualLogicalSize(forStage stage: CGSize) -> CGSize {
        let wIn = max(120, stage.width)
        let hIn = max(120, stage.height)
        // Use 720pt minimum short edge so Chrome/Sublime/Finder toolbars fit cleanly while preserving
        // the EXACT live videoStageView aspect ratio (0px black bars in both Portrait AND Landscape!).
        let minShort: CGFloat = 720
        let maxLong: CGFloat = 1920
        var w = wIn
        var h = hIn
        let shortEdge = min(w, h)
        if shortEdge < minShort {
            let factor = minShort / shortEdge
            w *= factor
            h *= factor
        }
        let longEdge = max(w, h)
        if longEdge > maxLong {
            let factor = maxLong / longEdge
            w *= factor
            h *= factor
        }
        let evenW = max(320, Int(w.rounded()) / 2 * 2)
        let evenH = max(320, Int(h.rounded()) / 2 * 2)
        return CGSize(width: CGFloat(evenW), height: CGFloat(evenH))
    }

    private func beginInitialStream() {
        guard !hasStartedStream else { return }
        hasStartedStream = true
        streamStartTask?.cancel()
        streamStartTask = nil
        let targetHost = client.activeHost.isEmpty ? client.host : client.activeHost
        let targetPort = client.activePort > 0 ? client.activePort : client.tcpPort
        let initialDisplayID = resolveInitialScreenDisplayID()
        let initialVirtualSize = preferredVirtualLogicalSize()
        stream.start(
            host: targetHost,
            port: targetPort,
            token: client.token,
            isPonte: client.activeTransport == .ponte,
            displayID: initialDisplayID,
            audio: initialAudioEnabled,
            audioOnly: false,
            hideCursor: effectiveHideCursor,
            virtualDisplay: virtualDisplayBetaDefault,
            virtualSize: initialVirtualSize
        )
    }

    private func sendCurrentRightClick() {
        #if !targetEnvironment(macCatalyst)
        if stream.cursorState.serverCursorHidden {
            let pt = cursorTracker.macPoint(in: stream.displayFrame)
            client.sendPointerAbs(x: pt.x, y: pt.y, action: "right")
            return
        }
        #endif
        client.sendPointerClick("right")
    }

    private func recordMeasuredStageSize(_ size: CGSize) {
        guard size.width >= 180, size.height >= 180 else { return }
        // Ignore temporary height reductions while keyboard or running-apps strip is open
        guard !isDismissing, !inlineKeyboardActive, !showRunningAppsTray, hudVisible else { return }
        let stageIsLand = size.width > size.height
        if stageIsLand {
            guard abs(size.width - measuredLandscapeStage.width) >= 6 || abs(size.height - measuredLandscapeStage.height) >= 6 else { return }
            measuredLandscapeStage = size
        } else {
            guard abs(size.width - measuredPortraitStage.width) >= 6 || abs(size.height - measuredPortraitStage.height) >= 6 else { return }
            measuredPortraitStage = size
        }

        // Before initial stream launch (Virtual Display mode): wait 65ms for fullScreenCover animation to settle,
        // then start ONCE with the exact measured stage dimensions (zero aspect-ratio flicker on open!).
        if !hasStartedStream && virtualDisplayBetaDefault {
            streamStartTask?.cancel()
            streamStartTask = Task {
                try? await Task.sleep(for: .milliseconds(65))
                guard !Task.isCancelled else { return }
                beginInitialStream()
            }
            return
        }

        // Once running, NEVER resize/recreate the Virtual Display for minor same-orientation jitters —
        // only resize if the orientation actually flipped and the geometry changed substantially!
        guard hasStartedStream, stream.virtualDisplayRequested, stageIsLand == isLandscape else { return }
        let desired = computeVirtualLogicalSize(forStage: size)
        let cur = stream.virtualLogicalSize
        let orientationChanged = (cur.width > cur.height) != (desired.width > desired.height)
        guard orientationChanged else { return }
        virtualResizeTask?.cancel()
        virtualResizeTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            stream.updateVirtualDisplaySize(desired)
        }
    }

    private func preferredVirtualLogicalSize(landscape: Bool? = nil) -> CGSize {
        let isLand = landscape ?? isLandscape
        let measured = isLand ? measuredLandscapeStage : measuredPortraitStage
        if measured.width >= 180, measured.height >= 180 {
            return computeVirtualLogicalSize(forStage: measured)
        }
        // First-frame estimate using real window safeAreaInsets + exact bezel bar dimensions
        let bounds = UIScreen.main.bounds.size
        let insets: UIEdgeInsets = {
            let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
            return scene?.windows.first(where: { $0.isKeyWindow })?.safeAreaInsets
                ?? scene?.windows.first?.safeAreaInsets
                ?? .zero
        }()
        let longSide = max(bounds.width, bounds.height)
        let shortSide = min(bounds.width, bounds.height)
        let estimatedStage: CGSize
        if isLand {
            let horizSafe = max(insets.left + insets.right, max(insets.top, insets.bottom) * 2)
            let bottomSafe = min(21, max(insets.bottom, 21))
            estimatedStage = CGSize(
                width: max(300, longSide - horizSafe - 96),
                height: max(220, shortSide - bottomSafe)
            )
        } else {
            let vertSafe = insets.top + insets.bottom
            estimatedStage = CGSize(
                width: max(260, shortSide),
                height: max(300, longSide - vertSafe - 94)
            )
        }
        return computeVirtualLogicalSize(forStage: estimatedStage)
    }

    private func windowLayoutMenu(compact: Bool) -> some View {
        let isPortraitDisplay = stream.displayFrame.height > stream.displayFrame.width
        return Menu {
            Section("快捷缩放") {
                Button {
                    Haptics.shared.click()
                    client.sendWindowLayout("compact", onDisplayID: stream.activeDisplayID)
                } label: {
                    Label("缩小成居中浮窗", systemImage: "rectangle.compress.vertical")
                }
                Button {
                    Haptics.shared.tap()
                    client.sendWindowLayout("shrink", onDisplayID: stream.activeDisplayID)
                } label: {
                    Label("缩小一档 (-15%)", systemImage: "minus.magnifyingglass")
                }
                Button {
                    Haptics.shared.tap()
                    client.sendWindowLayout("grow", onDisplayID: stream.activeDisplayID)
                } label: {
                    Label("放大一档 (+15%)", systemImage: "plus.magnifyingglass")
                }
                Button {
                    Haptics.shared.click()
                    client.sendWindowLayout("fill", onDisplayID: stream.activeDisplayID)
                } label: {
                    Label("铺满当前屏", systemImage: "arrow.up.left.and.arrow.down.right")
                }
            }

            Section("一键分屏") {
                if isPortraitDisplay {
                    Button {
                        Haptics.shared.click()
                        client.sendWindowLayout("top", onDisplayID: stream.activeDisplayID)
                    } label: {
                        Label("上半屏", systemImage: "rectangle.tophalf.inset.filled")
                    }
                    Button {
                        Haptics.shared.click()
                        client.sendWindowLayout("bottom", onDisplayID: stream.activeDisplayID)
                    } label: {
                        Label("下半屏", systemImage: "rectangle.bottomhalf.inset.filled")
                    }
                } else {
                    Button {
                        Haptics.shared.click()
                        client.sendWindowLayout("left", onDisplayID: stream.activeDisplayID)
                    } label: {
                        Label("左半屏", systemImage: "rectangle.lefthalf.inset.filled")
                    }
                    Button {
                        Haptics.shared.click()
                        client.sendWindowLayout("right", onDisplayID: stream.activeDisplayID)
                    } label: {
                        Label("右半屏", systemImage: "rectangle.righthalf.inset.filled")
                    }
                    Button {
                        Haptics.shared.click()
                        client.sendWindowLayout("top", onDisplayID: stream.activeDisplayID)
                    } label: {
                        Label("上半屏", systemImage: "rectangle.tophalf.inset.filled")
                    }
                    Button {
                        Haptics.shared.click()
                        client.sendWindowLayout("bottom", onDisplayID: stream.activeDisplayID)
                    } label: {
                        Label("下半屏", systemImage: "rectangle.bottomhalf.inset.filled")
                    }
                }
            }

            Section("窗口操作") {
                Button {
                    Haptics.shared.click()
                    client.sendWindowLayout("pull-all", onDisplayID: stream.activeDisplayID)
                } label: {
                    Label("拉回该应用所有窗口", systemImage: "rectangle.stack.badge.plus")
                }
                if !client.state.isHeadlessMode {
                    Button {
                        Haptics.shared.click()
                        client.sendWindowLayout("restore-lounge", onDisplayID: stream.activeDisplayID)
                        client.showToast("已恢复电视端 Lounge 主屏")
                    } label: {
                        Label("恢复电视端 Lounge", systemImage: "tv.fill")
                    }
                }
                Button {
                    Haptics.shared.click()
                    client.sendWindowLayout("minimize", onDisplayID: stream.activeDisplayID)
                } label: {
                    Label("最小化到程序坞 (⌘M)", systemImage: "minus.circle")
                }
                Button(role: .destructive) {
                    Haptics.shared.click()
                    client.sendWindowLayout("close", onDisplayID: stream.activeDisplayID)
                } label: {
                    Label("关闭当前窗口 (⌘W)", systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: compact ? 13.5 : 13.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .accessibilityLabel("窗口缩放与分屏")
    }

    private func clipboardActionMenu(compact: Bool) -> some View {
        Menu {
            Button {
                Haptics.shared.tap()
                Task { await client.pushPhoneClipboardToMac() }
            } label: {
                Label("发送手机剪贴板 → Mac", systemImage: "arrow.up.doc")
            }
            Button {
                Haptics.shared.tap()
                Task {
                    await client.pushPhoneClipboardToMac()
                    try? await Task.sleep(for: .milliseconds(80))
                    client.sendKey("cmd+v")
                }
            } label: {
                Label("发送并直接粘贴到 Mac (⌘V)", systemImage: "doc.on.clipboard.fill")
            }
            Divider()
            Button {
                Haptics.shared.tap()
                Task { await client.pullMacClipboardToPhone() }
            } label: {
                Label("读取 Mac 剪贴板 → 手机", systemImage: "arrow.down.doc")
            }
        } label: {
            Image(systemName: "doc.on.clipboard")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: compact ? 32 : 34, height: compact ? 32 : 34)
                .background(Color.white.opacity(0.10), in: Circle())
        }
        .accessibilityLabel("双向剪贴板")
    }

    private var moreSettingsMenu: some View {
        Menu {
            Menu {
                ForEach(StreamQuality.allCases) { q in
                    Button {
                        Haptics.shared.tap()
                        stream.switchQuality(q)
                    } label: {
                        HStack {
                            Text("\(q.title) · \(q.detail)")
                            if q == stream.quality {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("画质：\(stream.quality.title)", systemImage: "sparkles.tv")
            }

            Button {
                Haptics.shared.click()
                client.summonMacDock(onDisplayID: stream.activeDisplayID)
                client.showToast("正在将 Dock 栏拉回当前屏…")
            } label: {
                Label("拉回 Dock 栏到当前屏", systemImage: "dock.rectangle")
            }

            if !client.state.isHeadlessMode {
                Button {
                    Haptics.shared.click()
                    client.sendWindowLayout("restore-lounge", onDisplayID: stream.activeDisplayID)
                    client.showToast("已恢复电视端 Lounge 主屏")
                } label: {
                    Label("恢复电视端 Lounge", systemImage: "tv.fill")
                }
            }

            Button {
                Haptics.shared.click()
                stream.setPrivacyEnabled(!stream.privacyEnabled)
            } label: {
                Label(
                    stream.privacyEnabled ? "关闭隐私黑屏" : "开启隐私黑屏",
                    systemImage: stream.privacyEnabled ? "eye.fill" : "eye.slash"
                )
            }

            Button {
                Haptics.shared.click()
                localCursorEnabled.toggle()
                client.showToast(localCursorEnabled ? "已开启零延迟本地光标" : "已切换为 Mac 端画面光标")
            } label: {
                Label(
                    localCursorEnabled ? "关闭零延迟本地光标" : "开启零延迟本地光标",
                    systemImage: localCursorEnabled ? "cursorarrow.motionlines" : "cursorarrow"
                )
            }

            #if !targetEnvironment(macCatalyst)
            Menu {
                ForEach([("trackpad", "触控板模式自动显示（默认）"), ("always", "始终显示（含直点模式）"), ("off", "隐藏")], id: \.0) { item in
                    Button {
                        Haptics.shared.tap()
                        mouseDockMode = item.0
                    } label: {
                        HStack {
                            Text(item.1)
                            if mouseDockMode == item.0 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("单手鼠标浮条", systemImage: "computermouse")
            }

            Menu {
                let presets: [(String, Double)] = [
                    ("0.8x · 精细慢速", 0.8),
                    ("1.1x · 标准", 1.1),
                    ("1.45x · 推荐", 1.45),
                    ("1.85x · 快捷", 1.85),
                    ("2.4x · 极速大屏", 2.4),
                ]
                ForEach(presets, id: \.1) { item in
                    Button {
                        Haptics.shared.tap()
                        client.trackpadSensitivity = item.1
                    } label: {
                        HStack {
                            Text(item.0)
                            if abs(client.trackpadSensitivity - item.1) < 0.08 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label(String(format: "触控板灵敏度 %.1fx", client.trackpadSensitivity), systemImage: "cursorarrow.motionlines")
            }

            Menu {
                ForEach([("auto", "自动（智能切换）"), ("off", "直通（1:1 零阻尼）"), ("on", "平滑（高抖动抗卡顿）")], id: \.0) { item in
                    Button {
                        Haptics.shared.tap()
                        client.setPointerSmoothMode(item.0)
                    } label: {
                        HStack {
                            Text(item.1)
                            if (client.state.pointerSmooth ?? "auto") == item.0 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("指针平滑", systemImage: "waveform.path")
            }

            Divider()

            Button {
                Haptics.shared.click()
                toggleOrientation()
            } label: {
                Label(isLandscape ? "切换为竖屏" : "切换为横屏", systemImage: isLandscape ? "rectangle.portrait.rotate" : "rectangle.landscape.rotate")
            }
            #endif

            Button {
                Haptics.shared.tap()
                withAnimation(.easeInOut(duration: 0.2)) {
                    showStreamStats = false
                    showRunningAppsTray = false
                    hudVisible = false
                }
            } label: {
                Label("隐藏工具栏（沉浸模式）", systemImage: "rectangle.dashed")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Color.white.opacity(0.10), in: Circle())
        }
        .accessibilityLabel("更多投屏选项")
    }

    private func startAppPolling() {
        appPollTask?.cancel()
        appPollTask = Task {
            await client.fetchRunningApps()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { break }
                await client.fetchRunningApps()
            }
        }
    }

    private func clearStickyModifiers() {
        stickyCtrl = false
        stickyOpt = false
        stickyShift = false
        stickyCmd = false
    }

    private func sendKeyWithStickyModifiers(_ baseKey: String) {
        var parts: [String] = []
        if stickyCtrl { parts.append("ctrl") }
        if stickyOpt { parts.append("opt") }
        if stickyShift { parts.append("shift") }
        if stickyCmd { parts.append("cmd") }
        parts.append(baseKey)
        client.sendKey(parts.joined(separator: "+"))
        if hasAnyStickyModifier {
            clearStickyModifiers()
        }
    }

    private func mappedSingleCharKeyName(_ ch: Character) -> String? {
        let s = String(ch).lowercased()
        if s.count == 1, let scalar = s.unicodeScalars.first {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                return s
            }
        }
        switch ch {
        case " ": return "space"
        case "-": return "minus"
        case "=": return "equal"
        case "[": return "leftbracket"
        case "]": return "rightbracket"
        case "\\": return "backslash"
        case ";": return "semicolon"
        case "'": return "quote"
        case "`": return "grave"
        case ",": return "comma"
        case ".": return "period"
        case "/": return "slash"
        default: return nil
        }
    }

    #if targetEnvironment(macCatalyst)
    private var macLoopbackShieldBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                .foregroundStyle(Color(hex: "#ff9f0a"))
            Text("本机自环保护中：已暂停鼠标/键盘回授以防光标鬼畜（当前仅画面预览 · 按 Esc 退出）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
            Spacer()
            Button("临时允许") {
                client.allowSelfLoopbackOverride = true
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(hex: "#ff9f0a"), in: Capsule())
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(hex: "#ff9f0a").opacity(0.45), lineWidth: 1)
        )
    }
    #endif

    // MARK: - Tap-to-Expand Stream Codec & Telemetry Inspector Card

    private var streamInspectorCard: some View {
        let vw = Int(stream.videoSize.width)
        let vh = Int(stream.videoSize.height)
        let dw = Int(stream.displayFrame.width)
        let dh = Int(stream.displayFrame.height)
        let maxMbps = Double(stream.quality.bitrate) / 1_000_000.0

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("串流实时详情", systemImage: "waveform.path.ecg")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    Haptics.shared.tap()
                    stream.requestKeyframe()
                } label: {
                    Text("刷新关键帧")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(.white, in: Capsule())
                }
            }

            Divider().overlay(.white.opacity(0.12))

            VStack(spacing: 5) {
                statRow("视频编码", "\(stream.codecLabel) 硬件编解码 (Apple Media Engine)")
                StreamLiveMetricRows(stats: stream.stats, targetFPS: stream.quality.fps, maxMbps: maxMbps)
                statRow("视频分辨率", "\(vw) × \(vh)（逻辑屏 \(dw) × \(dh)）")
                statRow("音频投屏", stream.audioEnabled ? "48kHz AAC 手机发声 · 音画同步（Mac 已静音）" : "未开启（Mac 扬声器发声）")
                statRow("连接通道", transportInspectorText)
                if stream.virtualDisplayActive {
                    statRow("虚拟扩展屏", "已启用 BETA（720pt HiDPI，退出自动还原窗口）")
                }
                if stream.privacyEnabled {
                    statRow("隐私黑屏", "已开启（Mac 实体屏已黑屏，断开自动锁屏）")
                }
                if client.clamshellKeepaliveActive {
                    statRow("合盖保活", "5900 零画面共享保活中（防合盖息屏重锁）")
                }
            }
        }
        .padding(13)
        .frame(maxWidth: 310)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    private var transportInspectorText: String {
        switch client.activeTransport {
        case .usb:
            return client.activeTransport.detailText
        case .p2pUDP, .p2pWS:
            return client.p2pPeerName.isEmpty
                ? client.activeTransport.detailText
                : "\(client.activeTransport.detailText) · \(client.p2pPeerName)"
        case .lanUDP, .lanWS, .tailscale, .tunnel, .ponte:
            let shownHost = client.activeHost.isEmpty ? client.host : client.activeHost
            return "\(client.activeTransport.detailText) (\(shownHost))"
        case .offline:
            return client.isPonteHost ? "Surge Ponte 远程 (\(client.host))" : "局域网直连 (\(client.host))"
        }
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(.caption2.weight(.medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.92))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Non-Blocking Ultra-Slim Inline Keyboard Dock with Sticky Modifiers

    private var inlineLiveInputField: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hasAnyStickyModifier ? Color(hex: "#ffd60a").opacity(0.8) : Color(hex: "#32d74b").opacity(0.45),
                            lineWidth: 0.9
                        )
                )

            if inlineComposing.isEmpty {
                Text(hasAnyStickyModifier ? "已锁定修饰键" : (isLandscape ? "实时输入 / 语音" : "实时打字 / 拼音 / 点键盘麦克风语音输入"))
                    .font(.caption)
                    .foregroundStyle(hasAnyStickyModifier ? Color(hex: "#ffd60a") : .white.opacity(0.45))
                    .padding(.horizontal, 10)
                    .lineLimit(1)
                    .allowsHitTesting(false)
            } else {
                Text(inlineComposing)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color(hex: "#32d74b"))
                    .underline()
                    .padding(.horizontal, 10)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .allowsHitTesting(false)
            }

            LiveMacTextView(
                shouldFocus: inlineKeyboardActive,
                hasStickyModifier: hasAnyStickyModifier,
                controller: inlineLiveController,
                onCommitDiff: { deleteBack, committed in
                    inlineComposing = ""
                    if deleteBack == 0, hasAnyStickyModifier, committed.count == 1, let ch = committed.first,
                       let keyName = mappedSingleCharKeyName(ch) {
                        Haptics.shared.click()
                        sendKeyWithStickyModifiers(keyName)
                    } else {
                        clearStickyModifiers()
                        client.sendTypeText(committed, submit: false, directKeys: false, deleteBack: deleteBack)
                    }
                },
                onBackspace: {
                    Haptics.shared.tick()
                    sendKeyWithStickyModifiers("backspace")
                },
                onReturn: {
                    Haptics.shared.tap()
                    sendKeyWithStickyModifiers("return")
                },
                onComposingChange: { marked in
                    inlineComposing = marked
                },
                onDismissRequested: {
                    if inlineKeyboardActive {
                        inlineLiveController.reset()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            inlineKeyboardActive = false
                            inlineComposing = ""
                            clearStickyModifiers()
                        }
                    }
                }
            )
            .opacity(0.02)
        }
        .frame(height: isLandscape ? 32 : 36)
    }

    private var inlineModifierRibbon: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                inlineDynamicKey("Esc", baseKey: "escape")
                inlineDynamicKey("⇥", baseKey: "tab")

                Divider().frame(height: 18).overlay(.white.opacity(0.18))

                stickyModifierButton("⌃", isOn: $stickyCtrl)
                stickyModifierButton("⌥", isOn: $stickyOpt)
                stickyModifierButton("⇧", isOn: $stickyShift)
                stickyModifierButton("⌘", isOn: $stickyCmd)

                Divider().frame(height: 18).overlay(.white.opacity(0.18))

                inlineDynamicKey("←", baseKey: "left")
                inlineDynamicKey("↑", baseKey: "up")
                inlineDynamicKey("↓", baseKey: "down")
                inlineDynamicKey("→", baseKey: "right")

                Divider().frame(height: 18).overlay(.white.opacity(0.18))

                inlineShortcutKey("⌘Space", combo: "cmd+space")
                inlineShortcutKey("⌘C", combo: "cmd+c")
                inlineShortcutKey("⌘V", combo: "cmd+v")
                inlineShortcutKey("⌘Z", combo: "cmd+z")
                inlineShortcutKey("⌘A", combo: "cmd+a")
                inlineShortcutKey("⌘Tab", combo: "cmd+tab")
                inlineShortcutKey("⌘W", combo: "cmd+w")
            }
        }
    }

    private var inlineKeyboardDock: some View {
        Group {
            if isLandscape {
                // Ultra-slim single-row landscape dock (~42pt total) to maximize visible Mac viewport above keyboard!
                HStack(spacing: 6) {
                    inlineLiveInputField
                        .frame(width: 156)

                    inlineMiniButton("⌫", compact: true) {
                        Haptics.shared.tick()
                        inlineLiveController.flush()
                        sendKeyWithStickyModifiers("backspace")
                    }

                    inlineMiniButton("⏎", accent: true, compact: true) {
                        Haptics.shared.tap()
                        inlineLiveController.reset()
                        sendKeyWithStickyModifiers("return")
                    }

                    inlineModifierRibbon
                        .frame(maxWidth: .infinity)

                    Button {
                        Haptics.shared.tap()
                        inlineLiveController.reset()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            inlineKeyboardActive = false
                            inlineComposing = ""
                            clearStickyModifiers()
                        }
                    } label: {
                        Image(systemName: "keyboard.chevron.compact.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 32)
                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
            } else {
                VStack(spacing: 6) {
                    // Row 1: Compact live input strip (see live Mac screen directly above!)
                    HStack(spacing: 6) {
                        inlineLiveInputField

                        inlineMiniButton("⌫") {
                            Haptics.shared.tick()
                            inlineLiveController.flush()
                            sendKeyWithStickyModifiers("backspace")
                        }

                        inlineMiniButton("⏎", accent: true) {
                            Haptics.shared.tap()
                            inlineLiveController.reset()
                            sendKeyWithStickyModifiers("return")
                        }

                        inlineMiniButton("整段") {
                            Haptics.shared.tap()
                            inlineLiveController.reset()
                            inlineKeyboardActive = false
                            clearStickyModifiers()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                showBatchKeyboardSheet = true
                            }
                        }

                        Button {
                            Haptics.shared.tap()
                            inlineLiveController.reset()
                            withAnimation(.easeInOut(duration: 0.18)) {
                                inlineKeyboardActive = false
                                inlineComposing = ""
                                clearStickyModifiers()
                            }
                        } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }

                    // Row 2: Yosei-grade Sticky Modifier Bar (Esc · ⇥ · ⌃ ⌥ ⇧ ⌘ · ← ↑ ↓ → · Shortcuts)
                    inlineModifierRibbon
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
        }
        .background(Color(hex: "#0e1018").opacity(0.98))
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.12)).frame(height: 0.6)
        }
    }

    private func stickyModifierButton(_ symbol: String, isOn: Binding<Bool>) -> some View {
        Button {
            Haptics.shared.tick()
            isOn.wrappedValue.toggle()
        } label: {
            Text(symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(isOn.wrappedValue ? .black : .white.opacity(0.92))
                .frame(minWidth: 34, minHeight: 30)
                .background(
                    isOn.wrappedValue ? Color(hex: "#32d74b") : Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
        }
    }

    private func inlineDynamicKey(_ title: String, baseKey: String) -> some View {
        Button {
            Haptics.shared.tick()
            inlineLiveController.flush()
            sendKeyWithStickyModifiers(baseKey)
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func inlineMiniButton(_ title: String, accent: Bool = false, compact: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent ? .black : .white)
                .padding(.horizontal, compact ? 9 : 10)
                .frame(height: compact ? 32 : 36)
                .background(
                    accent ? Color(hex: "#32d74b") : Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: compact ? 9 : 10, style: .continuous)
                )
        }
    }

    private func inlineShortcutKey(_ title: String, combo: String) -> some View {
        Button {
            Haptics.shared.tick()
            client.sendKey(combo)
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func hudPill(
        icon: String,
        title: String,
        tint: Color? = nil,
        darkText: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(darkText ? .black : .white)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background {
                if let tint {
                    Capsule().fill(tint)
                } else {
                    Capsule().fill(.ultraThinMaterial)
                }
            }
            .overlay(Capsule().strokeBorder(.white.opacity(tint != nil ? 0.0 : 0.16), lineWidth: 0.8))
        }
    }

    // MARK: - Status Overlays

    @ViewBuilder
    private var overlayForStatus: some View {
        switch stream.status {
        case .idle, .connecting:
            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.15)
                Text("正在启动 60fps H.265 屏幕串流…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.88))
                Text("\(stream.quality.title) · \(stream.quality.detail)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1))

        case .reconnecting:
            VStack(spacing: 10) {
                ProgressView()
                    .tint(Color(hex: "#ffd60a"))
                Text("连接中断，正在自动重连…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                if let detail = stream.lastErrorDetail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: 260)
                }
                Button("立即重连") {
                    Haptics.shared.tap()
                    stream.reconnectNow()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.white, in: Capsule())
            }
            .padding(20)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

        case .permissionDenied(let msg):
            VStack(spacing: 16) {
                Image(systemName: "rectangle.dashed.badge.record")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(Color(hex: "#ff9f0a"))
                Text("需要 Mac「录屏权限」")
                    .font(.headline)
                Text(msg)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button {
                        Haptics.shared.click()
                        client.sendCommand(RemoteCommand(kind: "screen-settings"))
                    } label: {
                        Label("打开 Mac 设置", systemImage: "gearshape.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(Color(hex: "#ff9f0a"), in: Capsule())
                    }
                    Button {
                        Haptics.shared.tap()
                        stream.reconnectNow()
                    } label: {
                        Text("已勾选，重试")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(Color.white.opacity(0.14), in: Capsule())
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(.white.opacity(0.16), lineWidth: 1))

        case .screenLocked(let msg):
            VStack(spacing: 16) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(Color(hex: "#32d74b"))
                Text("Mac 当前已锁屏")
                    .font(.headline)
                Text(msg)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    Haptics.shared.click()
                    showUnlockSheet = true
                } label: {
                    #if targetEnvironment(macCatalyst)
                    Label("解锁 \(client.activeDeviceDisplayName)", systemImage: "touchid")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Color(hex: "#32d74b"), in: Capsule())
                    #else
                    Label("面容 ID 解锁 Mac", systemImage: "faceid")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(Color(hex: "#32d74b"), in: Capsule())
                    #endif
                }
            }
            .padding(24)
            .frame(maxWidth: 320)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Color(hex: "#32d74b").opacity(0.35), lineWidth: 1))

        case .error(let msg):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(Color(hex: "#ff453a"))
                Text("屏幕共享暂时不可用")
                    .font(.headline)
                Text(msg)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    Haptics.shared.tap()
                    stream.reconnectNow()
                } label: {
                    Text("重新连接")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(.white, in: Capsule())
                }
            }
            .padding(24)
            .frame(maxWidth: 320)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))

        case .streaming:
            EmptyView()
        }
    }

    private var statusDotColor: Color {
        switch stream.status {
        case .streaming: return Color(hex: "#32d74b")
        case .connecting, .reconnecting: return Color(hex: "#ffd60a")
        case .permissionDenied, .screenLocked: return Color(hex: "#ff9f0a")
        case .error, .idle: return Color(hex: "#ff453a")
        }
    }

    private var activeStreamDisplay: StreamDisplayInfo? {
        stream.displays.first(where: { $0.id == stream.activeDisplayID }) ?? stream.displays.first
    }

    private func displayDisplayName(_ d: StreamDisplayInfo) -> String {
        if let known = client.state.displays.first(where: { Int($0.id) == d.id }), !known.label.isEmpty {
            return d.isBuiltIn ? "Mac 内屏" : known.label
        }
        return d.isBuiltIn ? "Mac 内屏" : d.label
    }

    private var activeStreamDisplayShortTitle: String {
        guard let d = activeStreamDisplay else { return "切屏" }
        if d.isBuiltIn { return "内屏" }
        let name = displayDisplayName(d)
        return name.count > 6 ? String(name.prefix(6)) : name
    }

    private func resolveInitialScreenDisplayID() -> Int {
        let online = client.state.displays
        if savedScreenDisplayID > 0, online.contains(where: { Int($0.id) == savedScreenDisplayID }) {
            return savedScreenDisplayID
        }
        // Prefer Mac Built-in work display by default on multi-display setups so Screen Share opens
        // directly on the user's desktop instead of showing the TV's fullscreen Lounge home UI.
        if let builtIn = online.first(where: { $0.internalDisplay }) {
            return Int(builtIn.id)
        }
        return Int(client.state.displayId)
    }

    private func finishDismissIfNeeded() {
        guard !didInvokeDismiss else { return }
        didInvokeDismiss = true
        dismissTask?.cancel()
        dismissTask = nil
        #if !targetEnvironment(macCatalyst)
        rotationBridge.onTransitionCompleted = nil
        #endif
        dismiss()
    }

    private func closeScreenShare() {
        guard !isDismissing else { return }
        isDismissing = true
        didInvokeDismiss = false
        let hadInlineKeyboard = inlineKeyboardActive
        inlineKeyboardActive = false
        showRunningAppsTray = false
        showStreamStats = false
        clearStickyModifiers()
        streamStartTask?.cancel()
        streamStartTask = nil
        virtualResizeTask?.cancel()
        virtualResizeTask = nil
        appPollTask?.cancel()
        appPollTask = nil
        client.setLockedPointerDisplay(0)
        stream.stop()
        #if !targetEnvironment(macCatalyst)
        UIApplication.shared.isIdleTimerDisabled = false
        if hadInlineKeyboard {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        let shouldWaitForPortrait = OrientationLock.shared.isCurrentlyLandscape
        if shouldWaitForPortrait {
            // Wait for UIKit's real `viewWillTransition(to:with:)` rotation animation completion
            // before dismissing fullScreenCover so the cover never races with orientation rotation.
            rotationBridge.onTransitionCompleted = { size in
                if size.height > size.width || !OrientationLock.shared.isCurrentlyLandscape {
                    finishDismissIfNeeded()
                }
            }
            dismissTask?.cancel()
            dismissTask = Task { @MainActor in
                // Safety fallback if the OS neither rotates nor rejects (e.g. multitasking Split View).
                try? await Task.sleep(for: .milliseconds(650))
                guard !Task.isCancelled else { return }
                finishDismissIfNeeded()
            }
            OrientationLock.shared.lockPortrait {
                // If geometry update is rejected (e.g. iPad multitasking staying landscape), dismiss immediately.
                finishDismissIfNeeded()
            }
        } else {
            OrientationLock.shared.lockPortrait()
            if hadInlineKeyboard {
                dismissTask?.cancel()
                dismissTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(45))
                    guard !Task.isCancelled else { return }
                    finishDismissIfNeeded()
                }
            } else {
                finishDismissIfNeeded()
            }
        }
        #else
        finishDismissIfNeeded()
        #endif
    }

    private func updateIsLandscapeFlag() {
        #if !targetEnvironment(macCatalyst)
        guard !isDismissing else { return }
        if let scene = OrientationLock.shared.primaryWindowScene {
            let next = scene.interfaceOrientation.isLandscape
            if isLandscape != next {
                isLandscape = next
            }
        }
        #endif
    }

    private func toggleOrientation() {
        #if !targetEnvironment(macCatalyst)
        if isLandscape {
            OrientationLock.shared.forcePortrait()
            isLandscape = false
        } else {
            OrientationLock.shared.forceLandscape()
            isLandscape = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            updateIsLandscapeFlag()
        }
        #endif
    }
}

// MARK: - UIKit Rotation Transition Observer (Exact Post-Rotation Completion Hook)

#if !targetEnvironment(macCatalyst)
private final class RotationTransitionBridge {
    var onTransitionCompleted: ((CGSize) -> Void)?
}

private struct RotationTransitionObserverView: UIViewControllerRepresentable {
    let bridge: RotationTransitionBridge

    func makeUIViewController(context: Context) -> ObserverVC {
        let vc = ObserverVC()
        vc.bridge = bridge
        return vc
    }

    func updateUIViewController(_ uiViewController: ObserverVC, context: Context) {
        uiViewController.bridge = bridge
    }

    final class ObserverVC: UIViewController {
        weak var bridge: RotationTransitionBridge?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
            super.viewWillTransition(to: size, with: coordinator)
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                self?.bridge?.onTransitionCompleted?(size)
            }
        }
    }
}
#endif

// MARK: - Hardware Display Layer View

final class SampleDisplayView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

// MARK: - Zoomable, Interactive Screen Video Canvas

struct ScreenVideoCanvas: UIViewRepresentable {
    @ObservedObject var stream: ScreenStreamClient
    var client: RemoteClient
    var cursorTracker: LocalCursorTracker
    var controlMode: ScreenControlMode
    var localCursorEnabled: Bool
    var mouseDockVisible: Bool
    var keyboardActive: Bool
    var isLandscape: Bool
    var macResponderActive: Bool
    var macKeyboardCaptureEnabled: Bool
    var macPointerCaptureEnabled: Bool
    var accent: UIColor
    var resetZoomTick: Int
    var onZoomChanged: (CGFloat) -> Void
    var onExitScreenShare: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> ScreenZoomContainerView {
        let view = ScreenZoomContainerView()
        view.coordinator = context.coordinator
        context.coordinator.container = view
        stream.attachDisplayLayer(view.videoView.displayLayer)
        view.configureGestures(target: context.coordinator)
        view.updateVideoAspect(videoSize: stream.videoSize)
        view.updateGestureEnablement(controlMode: controlMode)
        context.coordinator.attachCursorObservers()
        #if targetEnvironment(macCatalyst)
        view.updateMacInputState(
            responderActive: macResponderActive,
            keyboardPassthrough: macKeyboardCaptureEnabled,
            pointerPassthrough: macPointerCaptureEnabled
        )
        #else
        cursorTracker.bindCoordinator(context.coordinator)
        view.onEdgeAutoPanNormalizedCursor = { [weak coord = context.coordinator] norm in
            coord?.handleEdgeAutoPanNormalizedCursor(norm)
        }
        view.setInterfaceLandscape(isLandscape)
        view.setKeyboardActive(keyboardActive, cursorNorm: cursorTracker.normPoint)
        #endif
        context.coordinator.syncCursorPresentation()
        return view
    }

    func updateUIView(_ uiView: ScreenZoomContainerView, context: Context) {
        let modeChanged = context.coordinator.parent.controlMode != controlMode
        context.coordinator.parent = self
        uiView.updateVideoAspect(videoSize: stream.videoSize)
        #if !targetEnvironment(macCatalyst)
        if modeChanged {
            context.coordinator.releaseAnyActiveTouchDrag()
        }
        #endif
        uiView.updateGestureEnablement(controlMode: controlMode)
        #if targetEnvironment(macCatalyst)
        uiView.updateMacInputState(
            responderActive: macResponderActive,
            keyboardPassthrough: macKeyboardCaptureEnabled,
            pointerPassthrough: macPointerCaptureEnabled
        )
        #else
        cursorTracker.bindCoordinator(context.coordinator)
        uiView.setInterfaceLandscape(isLandscape)
        uiView.setKeyboardActive(keyboardActive, cursorNorm: cursorTracker.normPoint)
        #endif
        context.coordinator.syncCursorPresentation()
        if context.coordinator.lastResetTick != resetZoomTick {
            context.coordinator.lastResetTick = resetZoomTick
            uiView.resetZoomAnimated()
        }
    }

    static func dismantleUIView(_ uiView: ScreenZoomContainerView, coordinator: Coordinator) {
        coordinator.detachCursorObservers()
        #if targetEnvironment(macCatalyst)
        MacCatalystCursorBridge.reset()
        uiView.removeMacOtherMouseMonitor()
        #else
        coordinator.releaseAnyActiveTouchDrag()
        coordinator.parent.cursorTracker.unbindCoordinator(coordinator)
        uiView.endEdgePanTracking()
        uiView.cancelDirectTouchCursorFade()
        #endif
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
        var parent: ScreenVideoCanvas
        weak var container: ScreenZoomContainerView?
        var lastResetTick: Int = 0
        private var lastReportedZoomScale: CGFloat = 1.0

        private var cursorStateObserverID: UUID?
        private var cursorPosObserverID: UUID?
        private var currentCursorShape: String = "default"
        private var serverCursorHidden: Bool = false

        private var lastDirectDragSendTime: TimeInterval = 0
        private var directDragging: Bool = false
        private var directDragStartedOnMac: Bool = false
        private var longPressArmed: Bool = false
        private var longPressStartedDrag: Bool = false
        private var longPressOriginInVideo: CGPoint = .zero
        private var longPressOriginInContainer: CGPoint = .zero
        private var longPressOriginMac: CGPoint = .zero
        private var lastLongPressDragSendTime: TimeInterval = 0

        private var pinchStartScale: CGFloat = 1.0
        private var pinchAnchorInVideo: CGPoint = .zero
        private var pinchStartOffset: CGPoint = .zero

        private var threeFingerOrigin: CGPoint = .zero
        private var threeFingerAxis: Int = 0
        private var threeFingerOffset: Double = 0
        private var threeFingerStartTime: TimeInterval = 0
        private var lastDockSendTime: TimeInterval = 0

        #if targetEnvironment(macCatalyst)
        private var lastMacHoverSendTime: TimeInterval = 0
        var isMacPrimaryDragging: Bool = false
        var isMacHoverInside: Bool = false
        var lastMacHoverPoint: CGPoint? = nil
        private var lastMacOtherButtonTimes: [String: TimeInterval] = [:]
        private var didMacScroll: Bool = false
        private var lastMacLocalCursorActive: Bool = false
        #else
        private var lastTrackpadAbsSendTime: TimeInterval = 0
        private var lastIOSHoverSendTime: TimeInterval = 0
        private var lastIOSPointerHiddenState: Bool = false
        private var trackpadDragUsedAbs: Bool? = nil
        #endif

        init(parent: ScreenVideoCanvas) {
            self.parent = parent
        }

        func attachCursorObservers() {
            detachCursorObservers()
            cursorStateObserverID = parent.stream.cursorState.addObserver { [weak self] shape, hidden in
                guard let self else { return }
                self.currentCursorShape = shape
                self.serverCursorHidden = hidden
                self.syncCursorPresentation()
            }
            #if !targetEnvironment(macCatalyst)
            cursorPosObserverID = parent.cursorTracker.addObserver { [weak self] norm in
                self?.container?.updateLocalCursorNormalizedPoint(norm)
            }
            #endif
        }

        func detachCursorObservers() {
            if let id = cursorStateObserverID {
                parent.stream.cursorState.removeObserver(id)
                cursorStateObserverID = nil
            }
            if let id = cursorPosObserverID {
                parent.cursorTracker.removeObserver(id)
                cursorPosObserverID = nil
            }
        }

        #if targetEnvironment(macCatalyst)
        // Server's confirmed `serverCursorHidden` is the single source of truth so client and
        // server can NEVER both hide the cursor during toggles, reconnects, or hot-update failures.
        var isMacLocalCursorActive: Bool {
            parent.macPointerCaptureEnabled && serverCursorHidden
        }
        #else
        // Single source of truth: show local overlay whenever the Mac stream actually omitted the cursor.
        var isIOSLocalCursorActive: Bool {
            serverCursorHidden
        }

        private var shouldHideIOSHardwarePointer: Bool {
            if case .streaming = parent.stream.status {
                return true
            }
            return serverCursorHidden
        }
        #endif

        func syncCursorPresentation() {
            #if targetEnvironment(macCatalyst)
            let active = isMacLocalCursorActive
            if active != lastMacLocalCursorActive {
                lastMacLocalCursorActive = active
                container?.invalidateMacPointerInteraction()
                if !active {
                    MacCatalystCursorBridge.reset()
                }
            }
            if active && isMacHoverInside {
                MacCatalystCursorBridge.apply(shape: currentCursorShape)
            }
            #else
            let active = isIOSLocalCursorActive
            container?.updateLocalCursorAppearance(
                visible: active,
                shape: currentCursorShape,
                controlMode: parent.controlMode,
                mouseDockVisible: parent.mouseDockVisible
            )
            if active {
                container?.updateLocalCursorNormalizedPoint(parent.cursorTracker.normPoint)
            }
            let hideHardwarePointer = shouldHideIOSHardwarePointer
            if hideHardwarePointer != lastIOSPointerHiddenState {
                lastIOSPointerHiddenState = hideHardwarePointer
                container?.invalidateIOSPointerInteraction()
            }
            #endif
        }

        // MARK: UIScrollViewDelegate

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            container?.videoView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            container?.centerVideoInScrollView()
            container?.updateGestureEnablement(controlMode: parent.controlMode)
            #if !targetEnvironment(macCatalyst)
            container?.repositionLocalCursorView()
            #endif
            reportZoomScaleIfChanged(scrollView.zoomScale)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            #if !targetEnvironment(macCatalyst)
            container?.repositionLocalCursorView()
            #endif
        }

        func reportZoomScaleIfChanged(_ scale: CGFloat) {
            let crossedResetThreshold = (scale > 1.05) != (lastReportedZoomScale > 1.05)
            guard crossedResetThreshold || abs(scale - lastReportedZoomScale) >= 0.05 else { return }
            lastReportedZoomScale = scale
            DispatchQueue.main.async { [weak self] in
                self?.parent.onZoomChanged(scale)
            }
        }

        // MARK: Coordinate Mapping (Video View -> Mac Quartz Point)

        func normalizedPoint(fromVideoPoint pt: CGPoint) -> CGPoint? {
            guard let container else { return nil }
            let bounds = container.videoView.bounds
            guard bounds.width > 1, bounds.height > 1 else { return nil }
            let u = max(0.0, min(1.0, pt.x / bounds.width))
            let v = max(0.0, min(1.0, pt.y / bounds.height))
            return CGPoint(x: u, y: v)
        }

        func macPoint(fromVideoPoint pt: CGPoint) -> CGPoint? {
            guard let norm = normalizedPoint(fromVideoPoint: pt) else { return nil }
            let df = parent.stream.displayFrame
            let mx = df.origin.x + norm.x * max(0.0, df.size.width - 1.0)
            let my = df.origin.y + norm.y * max(0.0, df.size.height - 1.0)
            return CGPoint(x: mx, y: my)
        }

        private func macPoint(from gesture: UIGestureRecognizer) -> (mac: CGPoint, viewPt: CGPoint, norm: CGPoint)? {
            guard let container else { return nil }
            let pt = gesture.location(in: container.videoView)
            guard let norm = normalizedPoint(fromVideoPoint: pt) else { return nil }
            let df = parent.stream.displayFrame
            let mac = CGPoint(
                x: df.origin.x + norm.x * max(0.0, df.size.width - 1.0),
                y: df.origin.y + norm.y * max(0.0, df.size.height - 1.0)
            )
            return (mac, pt, norm)
        }

        #if targetEnvironment(macCatalyst)
        // MARK: Mac Catalyst Physical Mouse / Trackpad / Keyboard Handlers

        @objc func handleMacHover(_ g: UIHoverGestureRecognizer) {
            switch g.state {
            case .ended, .cancelled, .failed:
                isMacHoverInside = false
                MacCatalystCursorBridge.reset()
                return
            case .began, .changed:
                isMacHoverInside = true
            default:
                return
            }
            guard parent.macPointerCaptureEnabled else { return }
            if isMacLocalCursorActive {
                MacCatalystCursorBridge.apply(shape: currentCursorShape)
            }
            guard let mapped = macPoint(from: g) else { return }
            lastMacHoverPoint = mapped.mac
            guard !isMacPrimaryDragging else { return }
            let now = CACurrentMediaTime()
            guard now - lastMacHoverSendTime >= 0.008 else { return }
            lastMacHoverSendTime = now
            parent.client.sendPointerAbsHover(x: mapped.mac.x, y: mapped.mac.y)
        }

        func handleMacOtherButtonClick(action: String, atVideoPoint pt: CGPoint? = nil) {
            container?.ensureMacFirstResponder()
            guard parent.macPointerCaptureEnabled,
                  parent.client.supportsExtendedMouseButtons else { return }
            let now = CACurrentMediaTime()
            // Deduplicate per-button if both UIKit gesture recognizer and AppKit NSEvent monitor observe the same physical press.
            if let prev = lastMacOtherButtonTimes[action], now - prev < 0.055 {
                return
            }
            let mac: CGPoint?
            if let pt {
                mac = macPoint(fromVideoPoint: pt)
            } else {
                mac = lastMacHoverPoint
            }
            guard let targetPt = mac else { return }
            lastMacOtherButtonTimes[action] = now
            parent.client.sendPointerAbs(x: targetPt.x, y: targetPt.y, action: action)
        }

        @objc func handleMacSecondaryClick(_ g: UITapGestureRecognizer) {
            guard g.state == .ended else { return }
            container?.ensureMacFirstResponder()
            guard parent.macPointerCaptureEnabled else { return }
            guard let mapped = macPoint(from: g) else { return }
            parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "right")
        }

        @objc func handleMacScrollPan(_ g: UIPanGestureRecognizer) {
            guard parent.macPointerCaptureEnabled else { return }
            guard let container else { return }
            switch g.state {
            case .began:
                didMacScroll = false
                g.setTranslation(.zero, in: container)
            case .changed:
                let delta = g.translation(in: container)
                g.setTranslation(.zero, in: container)
                let dx = Double(delta.x) * 1.45
                let dy = Double(delta.y) * 1.45
                if hypot(dx, dy) > 0.25 {
                    didMacScroll = true
                    parent.client.sendPointerScroll(dx: dx, dy: dy)
                }
            case .ended, .cancelled, .failed:
                if didMacScroll {
                    didMacScroll = false
                    parent.client.sendPointerScrollEnd()
                }
            default:
                break
            }
        }

        func sendMacKeyCombo(_ combo: String) {
            parent.client.sendKey(combo)
        }

        func requestExitScreenShare() {
            parent.onExitScreenShare()
        }

        // When Zero-Latency Local Cursor is active (confirmed server-hidden), keep Mac A's native
        // hardware cursor visible at 0ms latency while dynamically syncing its NSCursor shape to Mac B.
        // Otherwise hide Mac A's cursor over the canvas so only Mac B's baked cursor is shown (zero double cursor).
        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            if parent.macPointerCaptureEnabled {
                return isMacLocalCursorActive ? nil : .hidden()
            }
            return nil
        }
        #else
        func handleTrackpadMove(dx: Double, dy: Double) {
            let useAbs = trackpadDragUsedAbs ?? isIOSLocalCursorActive
            if useAbs {
                let mac = parent.cursorTracker.nudgeByMacDelta(dx: dx, dy: dy, displayFrame: parent.stream.displayFrame)
                container?.keepLocalCursorVisible()
                container?.beginOrUpdateEdgePanTracking()
                let now = CACurrentMediaTime()
                if now - lastTrackpadAbsSendTime >= 0.007 {
                    lastTrackpadAbsSendTime = now
                    parent.client.sendPointerAbsHover(x: mac.x, y: mac.y)
                }
            } else {
                parent.client.sendPointerMove(dx: dx, dy: dy)
            }
        }

        func handleTrackpadTap() {
            Haptics.shared.click()
            if isIOSLocalCursorActive {
                let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "left")
            } else {
                parent.client.sendPointerClick("left")
            }
        }

        func handleTrackpadMiddleClick() {
            guard parent.client.supportsExtendedMouseButtons else { return }
            if isIOSLocalCursorActive {
                let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "middle")
            } else {
                parent.client.sendPointerClick("middle")
            }
        }

        func syncCursorBeforeDockScroll() {
            if isIOSLocalCursorActive {
                let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                parent.client.sendPointerAbsHover(x: mac.x, y: mac.y)
            }
        }

        func handleTrackpadLongPressArmed() {
            Haptics.shared.click()
            container?.keepLocalCursorVisible()
        }

        func handleTrackpadLongPressRightClick() {
            Haptics.shared.rightClick()
            if isIOSLocalCursorActive {
                let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "right")
            } else {
                parent.client.sendPointerClick("right")
            }
        }

        func handleTrackpadDragStart() {
            Haptics.shared.tick()
            container?.keepLocalCursorVisible()
            if isIOSLocalCursorActive {
                trackpadDragUsedAbs = true
                let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "drag-start")
            } else {
                trackpadDragUsedAbs = false
                parent.client.sendPointerDragStart()
            }
        }

        func releaseAnyActiveTouchDrag() {
            container?.abortActiveTrackpadDrag()
            var shouldSendAbsDragEnd = false
            if directDragging {
                let hadStarted = directDragStartedOnMac
                directDragging = false
                directDragStartedOnMac = false
                container?.pulseDirectTouchCursor(holdOpen: false)
                if hadStarted {
                    shouldSendAbsDragEnd = true
                }
            }
            if longPressArmed || longPressStartedDrag {
                let hadDrag = longPressStartedDrag
                longPressArmed = false
                longPressStartedDrag = false
                container?.endEdgePanTracking()
                container?.pulseDirectTouchCursor(holdOpen: false)
                if hadDrag {
                    shouldSendAbsDragEnd = true
                }
            }
            if shouldSendAbsDragEnd {
                sendReliableAbsDragEnd()
            }
        }

        func handleTrackpadDragEnd() {
            container?.endEdgePanTracking()
            let usedAbs = trackpadDragUsedAbs ?? isIOSLocalCursorActive
            trackpadDragUsedAbs = nil
            if usedAbs {
                sendReliableAbsDragEnd()
            } else {
                parent.client.sendPointerDragEnd()
            }
        }

        func beginEdgePanInteraction() {
            guard isIOSLocalCursorActive else { return }
            container?.beginOrUpdateEdgePanTracking()
        }

        func endEdgePanInteraction() {
            container?.endEdgePanTracking()
        }

        func handleEdgeAutoPanNormalizedCursor(_ norm: CGPoint) {
            guard (trackpadDragUsedAbs ?? isIOSLocalCursorActive) || longPressStartedDrag else {
                container?.endEdgePanTracking()
                return
            }
            parent.cursorTracker.setNormalized(norm)
            let now = CACurrentMediaTime()
            guard now - lastTrackpadAbsSendTime >= 0.008 else { return }
            lastTrackpadAbsSendTime = now
            let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
            parent.client.sendPointerAbsHover(x: mac.x, y: mac.y)
        }

        // iPadOS external mouse / Magic Keyboard trackpad hover + system pointer hiding so iPadOS
        // never shows a duplicate circular system pointer alongside our crisp vector/Mac cursor.
        @objc func handleIOSHover(_ g: UIHoverGestureRecognizer) {
            guard g.state == .began || g.state == .changed else { return }
            guard case .streaming = parent.stream.status else { return }
            guard let mapped = macPoint(from: g) else { return }
            container?.markExternalPointerActive()
            parent.cursorTracker.setNormalized(mapped.norm)
            let now = CACurrentMediaTime()
            guard now - lastIOSHoverSendTime >= 0.008 else { return }
            lastIOSHoverSendTime = now
            parent.client.sendPointerAbsHover(x: mapped.mac.x, y: mapped.mac.y)
        }

        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            if shouldHideIOSHardwarePointer {
                return .hidden()
            }
            return nil
        }
        #endif

        // MARK: Gesture Actions

        private func sendReliableAbsDragEnd(at mac: CGPoint? = nil) {
            let target = mac ?? parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
            parent.client.sendPointerAbs(x: target.x, y: target.y, action: "drag-end")
        }

        @objc func handleSingleTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended else { return }
            Haptics.shared.click()
            switch parent.controlMode {
            case .directTouch:
                guard let mapped = macPoint(from: g) else { return }
                parent.cursorTracker.setNormalized(mapped.norm)
                #if !targetEnvironment(macCatalyst)
                container?.pulseDirectTouchCursor(holdOpen: false)
                #endif
                container?.showTouchRipple(at: mapped.viewPt, color: parent.accent)
                parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "left")
            case .trackpad:
                #if !targetEnvironment(macCatalyst)
                if isIOSLocalCursorActive {
                    let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                    parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "left")
                    return
                }
                #endif
                parent.client.sendPointerClick("left")
            }
        }

        @objc func handleTwoFingerTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended else { return }
            Haptics.shared.rightClick()
            switch parent.controlMode {
            case .directTouch:
                guard let mapped = macPoint(from: g) else { return }
                parent.cursorTracker.setNormalized(mapped.norm)
                #if !targetEnvironment(macCatalyst)
                container?.pulseDirectTouchCursor(holdOpen: false)
                #endif
                container?.showTouchRipple(at: mapped.viewPt, color: .systemOrange)
                parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "right")
            case .trackpad:
                #if !targetEnvironment(macCatalyst)
                if isIOSLocalCursorActive {
                    let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                    parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "right")
                    return
                }
                #endif
                parent.client.sendPointerClick("right")
            }
        }

        @objc func handleLongPress(_ g: UILongPressGestureRecognizer) {
            guard parent.controlMode == .directTouch else { return }
            guard let container else { return }
            switch g.state {
            case .began:
                guard !directDragging else { return }
                guard let mapped = macPoint(from: g) else { return }
                // Prevent UIScrollView 1-finger pan (when zoomed) or directDragGR from stealing this held drag.
                container.cancelOneFingerPanForTwoFinger()
                longPressArmed = true
                longPressStartedDrag = false
                longPressOriginInVideo = mapped.viewPt
                longPressOriginInContainer = g.location(in: container)
                longPressOriginMac = mapped.mac
                lastLongPressDragSendTime = 0
                parent.cursorTracker.setNormalized(mapped.norm)
                #if !targetEnvironment(macCatalyst)
                container.pulseDirectTouchCursor(holdOpen: true)
                #endif
                container.showTouchRipple(at: mapped.viewPt, color: parent.accent)
                Haptics.shared.click()

            case .changed:
                guard longPressArmed else { return }
                let curInContainer = g.location(in: container)
                let fingerDist = hypot(
                    curInContainer.x - longPressOriginInContainer.x,
                    curInContainer.y - longPressOriginInContainer.y
                )
                guard let mapped = macPoint(from: g) else { return }
                if !longPressStartedDrag {
                    guard fingerDist >= 5.0 else { return }
                    longPressStartedDrag = true
                    lastLongPressDragSendTime = CACurrentMediaTime()
                    parent.cursorTracker.setNormalized(mapped.norm)
                    parent.client.sendPointerAbs(x: longPressOriginMac.x, y: longPressOriginMac.y, action: "drag-start")
                    parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "move")
                    #if !targetEnvironment(macCatalyst)
                    container.beginOrUpdateEdgePanTracking()
                    #endif
                    return
                }
                parent.cursorTracker.setNormalized(mapped.norm)
                #if !targetEnvironment(macCatalyst)
                container.beginOrUpdateEdgePanTracking()
                #endif
                let now = CACurrentMediaTime()
                guard now - lastLongPressDragSendTime >= 0.008 else { return }
                lastLongPressDragSendTime = now
                parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "move")

            case .ended:
                guard longPressArmed else { return }
                let wasDragging = longPressStartedDrag
                let originViewPt = longPressOriginInVideo
                let originMac = longPressOriginMac
                longPressArmed = false
                longPressStartedDrag = false
                #if !targetEnvironment(macCatalyst)
                container.endEdgePanTracking()
                container.pulseDirectTouchCursor(holdOpen: false)
                #endif
                if wasDragging {
                    if let mapped = macPoint(from: g) {
                        parent.cursorTracker.setNormalized(mapped.norm)
                        sendReliableAbsDragEnd(at: mapped.mac)
                    } else {
                        sendReliableAbsDragEnd()
                    }
                } else {
                    // Long-press and lift without sliding -> preserve intuitive right-click!
                    Haptics.shared.rightClick()
                    container.showTouchRipple(at: originViewPt, color: .systemOrange)
                    parent.client.sendPointerAbs(x: originMac.x, y: originMac.y, action: "right")
                }

            case .cancelled, .failed:
                guard longPressArmed || longPressStartedDrag else { return }
                let wasDragging = longPressStartedDrag
                longPressArmed = false
                longPressStartedDrag = false
                #if !targetEnvironment(macCatalyst)
                container.endEdgePanTracking()
                container.pulseDirectTouchCursor(holdOpen: false)
                #endif
                if wasDragging {
                    sendReliableAbsDragEnd()
                }

            default:
                break
            }
        }

        func handleRawDirectDragStart(videoOrigin: CGPoint) {
            guard parent.controlMode == .directTouch, !longPressArmed else { return }
            guard let norm = normalizedPoint(fromVideoPoint: videoOrigin),
                  let startMac = macPoint(fromVideoPoint: videoOrigin) else { return }
            #if !targetEnvironment(macCatalyst)
            container?.cancelLongPressForDirectDrag()
            #endif
            parent.cursorTracker.setNormalized(norm)
            #if !targetEnvironment(macCatalyst)
            container?.pulseDirectTouchCursor(holdOpen: true)
            #endif
            directDragging = true
            directDragStartedOnMac = true
            lastDirectDragSendTime = CACurrentMediaTime()
            Haptics.shared.tick()
            parent.client.sendPointerAbs(x: startMac.x, y: startMac.y, action: "drag-start")
        }

        func handleRawDirectDragMove(videoPoint: CGPoint) {
            guard directDragging, directDragStartedOnMac, parent.controlMode == .directTouch else { return }
            if let norm = normalizedPoint(fromVideoPoint: videoPoint) {
                parent.cursorTracker.setNormalized(norm)
            }
            let now = CACurrentMediaTime()
            guard now - lastDirectDragSendTime >= 0.008, let mac = macPoint(fromVideoPoint: videoPoint) else { return }
            lastDirectDragSendTime = now
            parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "move")
        }

        func handleRawDirectDragEnd(videoPoint: CGPoint?) {
            guard directDragging else { return }
            let hadStarted = directDragStartedOnMac
            directDragging = false
            directDragStartedOnMac = false
            #if !targetEnvironment(macCatalyst)
            container?.pulseDirectTouchCursor(holdOpen: false)
            #endif
            guard hadStarted else { return }
            if let pt = videoPoint, let mac = macPoint(fromVideoPoint: pt) {
                if let norm = normalizedPoint(fromVideoPoint: pt) {
                    parent.cursorTracker.setNormalized(norm)
                }
                sendReliableAbsDragEnd(at: mac)
            } else {
                sendReliableAbsDragEnd()
            }
        }

        func cancelCompetingOneFingerGesturesForTwoFinger() {
            var shouldSendAbsDragEnd = false
            if directDragging {
                let hadStarted = directDragStartedOnMac
                directDragging = false
                directDragStartedOnMac = false
                #if !targetEnvironment(macCatalyst)
                container?.pulseDirectTouchCursor(holdOpen: false)
                #endif
                if hadStarted {
                    shouldSendAbsDragEnd = true
                }
            }
            if longPressArmed || longPressStartedDrag {
                let hadDrag = longPressStartedDrag
                longPressArmed = false
                longPressStartedDrag = false
                #if !targetEnvironment(macCatalyst)
                container?.endEdgePanTracking()
                container?.pulseDirectTouchCursor(holdOpen: false)
                #endif
                if hadDrag {
                    shouldSendAbsDragEnd = true
                }
            }
            if shouldSendAbsDragEnd {
                sendReliableAbsDragEnd()
            }
            container?.cancelOneFingerPanForTwoFinger()
            #if !targetEnvironment(macCatalyst)
            container?.cancelLongPressForDirectDrag()
            #endif
        }

        func handleTwoFingerScrollBegan(midpointInContainer: CGPoint) {
            cancelCompetingOneFingerGesturesForTwoFinger()
            guard let container else { return }
            if parent.controlMode == .directTouch {
                let ptInVideo = container.convert(midpointInContainer, to: container.videoView)
                if let norm = normalizedPoint(fromVideoPoint: ptInVideo) {
                    parent.cursorTracker.setNormalized(norm)
                }
                if let mac = macPoint(fromVideoPoint: ptInVideo) {
                    parent.client.sendPointerAbsHover(x: Double(mac.x), y: Double(mac.y))
                }
            } else {
                #if !targetEnvironment(macCatalyst)
                if isIOSLocalCursorActive {
                    let mac = parent.cursorTracker.macPoint(in: parent.stream.displayFrame)
                    parent.client.sendPointerAbsHover(x: Double(mac.x), y: Double(mac.y))
                }
                #endif
            }
        }

        func handleTwoFingerPinchBegan(midpointInContainer: CGPoint) {
            cancelCompetingOneFingerGesturesForTwoFinger()
            guard let container else { return }
            #if !targetEnvironment(macCatalyst)
            container.clearPendingKeyboardRestore()
            #endif
            let sv = container.scrollView
            pinchStartScale = sv.zoomScale
            pinchStartOffset = sv.contentOffset
            let ptInVideo = container.convert(midpointInContainer, to: container.videoView)
            pinchAnchorInVideo = ptInVideo
        }

        func handleTwoFingerPinchChanged(scaleFactor: CGFloat, midpointInContainer: CGPoint) {
            guard let container else { return }
            let sv = container.scrollView
            let nextScale = max(sv.minimumZoomScale, min(sv.maximumZoomScale, pinchStartScale * scaleFactor))
            sv.zoomScale = nextScale
            container.centerVideoInScrollView()
            // Keep the pinched point anchored smoothly under the user's fingers
            if nextScale > 1.01 {
                let targetX = pinchAnchorInVideo.x * nextScale - midpointInContainer.x
                let targetY = pinchAnchorInVideo.y * nextScale - midpointInContainer.y
                let maxOffX = max(0, sv.contentSize.width - sv.bounds.width)
                let maxOffY = max(0, sv.contentSize.height - sv.bounds.height)
                sv.contentOffset = CGPoint(
                    x: max(-sv.contentInset.left, min(maxOffX - sv.contentInset.right, targetX)),
                    y: max(-sv.contentInset.top, min(maxOffY - sv.contentInset.bottom, targetY))
                )
            } else {
                sv.contentOffset = CGPoint(x: -sv.contentInset.left, y: -sv.contentInset.top)
            }
            reportZoomScaleIfChanged(nextScale)
        }

        func handleTwoFingerPinchEnded() {
            guard let container else { return }
            let sv = container.scrollView
            // Snap tiny accidental <1.06x micro-zooms cleanly back to exact 1.00x so edges never stay silently cropped!
            if sv.zoomScale < 1.06 {
                sv.setZoomScale(1.0, animated: true)
                container.centerVideoInScrollView()
                sv.contentOffset = CGPoint(x: -sv.contentInset.left, y: -sv.contentInset.top)
                reportZoomScaleIfChanged(1.0)
                return
            }
            reportZoomScaleIfChanged(sv.zoomScale)
        }

        @objc func handleThreeFingerPan(_ g: UIPanGestureRecognizer) {
            guard let container else { return }
            let pt = g.location(in: container)
            let now = CACurrentMediaTime()
            switch g.state {
            case .began:
                threeFingerOrigin = pt
                threeFingerAxis = 0
                threeFingerOffset = 0
                threeFingerStartTime = now
                lastDockSendTime = 0
            case .changed:
                let dx = Double(pt.x - threeFingerOrigin.x)
                let dy = Double(pt.y - threeFingerOrigin.y)
                if threeFingerAxis == 0 {
                    if hypot(dx, dy) >= 12.0 {
                        threeFingerAxis = abs(dx) >= abs(dy) ? 1 : 2
                        lastDockSendTime = now
                        Haptics.shared.tick()
                        // Align macOS cursor to the viewed display so Spaces/Mission Control acts on THIS display
                        let df = parent.stream.displayFrame
                        if df.width > 1, df.height > 1 {
                            parent.client.sendPointerAbsHover(x: Double(df.midX), y: Double(df.midY))
                        }
                        parent.client.sendDockSwipe(offset: 0, axis: threeFingerAxis, phase: 1)
                    }
                }
                if threeFingerAxis != 0 {
                    let offset: Double
                    if threeFingerAxis == 1 {
                        let span = max(150.0, Double(container.bounds.width) * 0.45)
                        offset = max(-1.25, min(1.25, -dx / span))
                    } else {
                        let span = max(130.0, Double(container.bounds.height) * 0.40)
                        offset = max(-1.25, min(1.25, -dy / span))
                    }
                    threeFingerOffset = offset
                    if now - lastDockSendTime >= 0.012 {
                        lastDockSendTime = now
                        parent.client.sendDockSwipe(offset: offset, axis: threeFingerAxis, phase: 2)
                    }
                }
            case .ended, .cancelled, .failed:
                guard threeFingerAxis != 0 else { return }
                let axis = threeFingerAxis
                let offset = threeFingerOffset
                let elapsed = now - threeFingerStartTime
                threeFingerAxis = 0
                threeFingerOffset = 0
                let cancelled = (g.state != .ended)
                let quickFlick = !cancelled && elapsed < 0.30 && abs(offset) >= 0.09
                let commit = !cancelled && (abs(offset) >= 0.16 || quickFlick)
                if commit {
                    let boosted = (offset >= 0 ? 1.0 : -1.0) * max(abs(offset), 0.48)
                    Haptics.shared.click()
                    parent.client.sendDockSwipe(offset: boosted, axis: axis, phase: 4)
                } else {
                    parent.client.sendDockSwipe(offset: offset, axis: axis, phase: 8)
                }
            default:
                break
            }
        }

        // MARK: UIGestureRecognizerDelegate

        #if !targetEnvironment(macCatalyst)
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            if touch.type == .indirectPointer {
                container?.markExternalPointerActive()
            } else if touch.type == .direct || touch.type == .pencil {
                container?.markDirectTouchInput()
            }
            return true
        }
        #endif

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer is UIHoverGestureRecognizer || otherGestureRecognizer is UIHoverGestureRecognizer {
                return true
            }
            // Allow ScreenTwoFingerGestureRecognizer to coexist with ALL 1-finger pan/trackpad/scrollView
            // recognizers during initial touchdown so two fingers landing slightly apart NEVER get blocked!
            if gestureRecognizer is ScreenTwoFingerGestureRecognizer || otherGestureRecognizer is ScreenTwoFingerGestureRecognizer {
                let other = (gestureRecognizer is ScreenTwoFingerGestureRecognizer) ? otherGestureRecognizer : gestureRecognizer
                if other is RawScreenTrackpadGestureRecognizer || other is RawDirectDragGestureRecognizer || other is UIPanGestureRecognizer {
                    return true
                }
            }
            return false
        }
    }
}

final class ScreenZoomContainerView: UIView {
    let scrollView = UIScrollView()
    let videoView = SampleDisplayView()
    weak var coordinator: ScreenVideoCanvas.Coordinator?

    private var videoAspect: CGFloat = 16.0 / 9.0
    private var lastLayoutSize: CGSize = .zero

    private var singleTapGR: UITapGestureRecognizer?
    private var twoFingerTapGR: UITapGestureRecognizer?
    private var longPressGR: UILongPressGestureRecognizer?
    private var directDragGR: RawDirectDragGestureRecognizer?
    private var rawTrackpadGR: RawScreenTrackpadGestureRecognizer?
    private var twoFingerSmartGR: ScreenTwoFingerGestureRecognizer?
    private var threeFingerPanGR: UIPanGestureRecognizer?

    #if !targetEnvironment(macCatalyst)
    private let localCursorView = LocalCursorOverlayView()
    private var localCursorNormPoint: CGPoint = CGPoint(x: 0.5, y: 0.5)
    private var iosHoverGR: UIHoverGestureRecognizer?
    private var iosPointerInteraction: UIPointerInteraction?
    private var lastCursorControlMode: ScreenControlMode = .directTouch
    private var mouseDockVisible: Bool = false
    private var externalPointerActive: Bool = false
    private var directTouchCursorFadeWork: DispatchWorkItem?

    // Soft-keyboard cursor avoidance & restore state
    private var interfaceLandscape: Bool = false
    private var hasRecordedInterfaceOrientation: Bool = false
    private var keyboardActive: Bool = false
    private var savedPreKeyboardZoomScale: CGFloat? = nil
    private var savedPreKeyboardFocusNorm: CGPoint? = nil
    private var postKeyboardRestoreUntil: CFTimeInterval = 0
    private var hasAppliedPostKeyboardRestore: Bool = false

    // Zoomed edge auto-pan CADisplayLink state (weak proxy prevents retain cycle)
    private var edgePanLink: CADisplayLink?
    private var edgePanVelocity: CGPoint = .zero
    private var edgePanLastTimestamp: CFTimeInterval = 0
    private var isEdgePanInteractionActive: Bool = false
    var onEdgeAutoPanNormalizedCursor: ((CGPoint) -> Void)?

    deinit {
        edgePanLink?.invalidate()
        directTouchCursorFadeWork?.cancel()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            endEdgePanTracking()
            cancelDirectTouchCursorFade()
        }
    }
    #endif

    #if targetEnvironment(macCatalyst)
    private var macResponderActive: Bool = true
    private var macKeyboardCaptureEnabled: Bool = true
    private var macPointerCaptureEnabled: Bool = true
    private var lastDispatchedMacKeyCombo: String = ""
    private var lastDispatchedMacKeyTime: TimeInterval = 0
    private var lastMacEscapeTime: TimeInterval = 0
    private var lastMacCapsLockTime: TimeInterval = 0
    private var macHoverGR: UIHoverGestureRecognizer?
    private var macDirectMouseGR: MacDirectMouseGestureRecognizer?
    private var macSecondaryTapGR: UITapGestureRecognizer?
    private var macScrollPanGR: UIPanGestureRecognizer?
    private var macPointerInteraction: UIPointerInteraction?
    private var macOtherMouseMonitor: AnyObject?

    private lazy var macExitOnlyKeyCommands: [UIKeyCommand] = {
        let forceExit = UIKeyCommand(
            title: "",
            action: #selector(handleMacForceExitCommand(_:)),
            input: UIKeyCommand.inputEscape,
            modifierFlags: [.control, .alternate]
        )
        forceExit.wantsPriorityOverSystemBehavior = true

        let singleEsc = UIKeyCommand(
            title: "",
            action: #selector(handleMacEscapeCommand(_:)),
            input: UIKeyCommand.inputEscape,
            modifierFlags: []
        )
        singleEsc.wantsPriorityOverSystemBehavior = true
        return [forceExit, singleEsc]
    }()

    private lazy var macPriorityKeyCommands: [UIKeyCommand] = {
        var cmds: [UIKeyCommand] = macExitOnlyKeyCommands
        func add(_ input: String, _ mods: UIKeyModifierFlags, _ combo: String) {
            let cmd = UIKeyCommand(
                title: "",
                action: #selector(handleMacKeyCommand(_:)),
                input: input,
                modifierFlags: mods,
                propertyList: combo
            )
            cmd.wantsPriorityOverSystemBehavior = true
            cmds.append(cmd)
        }

        // Common Mac Cmd shortcuts that Mac Catalyst's default Menu Bar would otherwise eat
        // (intentionally excluding Cmd+Q, Cmd+H, Cmd+M so local Mac A window quit/hide/minimize still work)
        let cmdLetters = ["a", "b", "c", "d", "e", "f", "g", "i", "j", "k", "l", "n", "o", "p", "r", "s", "t", "u", "v", "w", "x", "y", "z"]
        for ch in cmdLetters {
            add(ch, .command, "cmd+\(ch)")
            add(ch, [.command, .shift], "cmd+shift+\(ch)")
        }
        // Terminal / Emacs / IDE Ctrl shortcuts (prevents Mac Catalyst / Cocoa from swallowing Ctrl+A/E/K/D/C/Z/etc.)
        let ctrlLetters = ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z"]
        for ch in ctrlLetters {
            add(ch, .control, "ctrl+\(ch)")
        }
        add(" ", .control, "ctrl+space")
        for digit in ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"] {
            add(digit, .command, "cmd+\(digit)")
        }
        add("-", .command, "cmd+minus")
        add("=", .command, "cmd+equal")
        add("[", .command, "cmd+leftbracket")
        add("]", .command, "cmd+rightbracket")
        add(",", .command, "cmd+comma")
        add(".", .command, "cmd+period")
        add("/", .command, "cmd+slash")
        add("`", .command, "cmd+grave")
        add("\r", .command, "cmd+return")
        add("\u{8}", .command, "cmd+backspace")
        add("\u{8}", .alternate, "opt+backspace")
        add(UIKeyCommand.inputLeftArrow, .command, "cmd+left")
        add(UIKeyCommand.inputRightArrow, .command, "cmd+right")
        add(UIKeyCommand.inputUpArrow, .command, "cmd+up")
        add(UIKeyCommand.inputDownArrow, .command, "cmd+down")
        add(UIKeyCommand.inputLeftArrow, .alternate, "opt+left")
        add(UIKeyCommand.inputRightArrow, .alternate, "opt+right")
        add(UIKeyCommand.inputUpArrow, .alternate, "opt+up")
        add(UIKeyCommand.inputDownArrow, .alternate, "opt+down")
        add("\t", [], "tab")
        add("\t", .shift, "shift+tab")
        return cmds
    }()

    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        guard macResponderActive else { return nil }
        return macKeyboardCaptureEnabled ? macPriorityKeyCommands : macExitOnlyKeyCommands
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            installMacOtherMouseMonitorIfNeeded()
            if macResponderActive {
                ensureMacFirstResponder()
            }
        } else {
            MacCatalystCursorBridge.reset()
            removeMacOtherMouseMonitor()
        }
    }

    func invalidateMacPointerInteraction() {
        macPointerInteraction?.invalidate()
    }

    private func installMacOtherMouseMonitorIfNeeded() {
        guard macOtherMouseMonitor == nil else { return }
        guard let nsEventCls: AnyClass = NSClassFromString("NSEvent") else { return }
        let addSel = sel_registerName("addLocalMonitorForEventsMatchingMask:handler:")
        guard let addMethod = class_getClassMethod(nsEventCls, addSel) else { return }
        typealias MonitorBlock = @convention(block) (AnyObject) -> AnyObject?
        typealias AddMonitorIMP = @convention(c) (AnyClass, Selector, UInt64, MonitorBlock) -> AnyObject?
        typealias ButtonNumberIMP = @convention(c) (AnyObject, Selector) -> Int
        let addFn = unsafeBitCast(method_getImplementation(addMethod), to: AddMonitorIMP.self)
        let btnSel = sel_registerName("buttonNumber")
        let mask: UInt64 = 1 << 25 // NSEventMaskOtherMouseDown

        let handler: MonitorBlock = { [weak self] event in
            guard let self,
                  self.window?.isKeyWindow == true,
                  self.macPointerCaptureEnabled,
                  let coord = self.coordinator,
                  coord.isMacHoverInside,
                  coord.parent.client.supportsExtendedMouseButtons else {
                return event
            }
            guard let cls: AnyClass = object_getClass(event),
                  let btnMethod = class_getInstanceMethod(cls, btnSel) else {
                return event
            }
            let getBtn = unsafeBitCast(method_getImplementation(btnMethod), to: ButtonNumberIMP.self)
            let btnNum = getBtn(event, btnSel)
            let action: String
            switch btnNum {
            case 2: action = "middle"
            case 3: action = "back"
            case 4: action = "forward"
            default: return event
            }
            coord.handleMacOtherButtonClick(action: action)
            return nil
        }
        macOtherMouseMonitor = addFn(nsEventCls, addSel, mask, handler)
    }

    func removeMacOtherMouseMonitor() {
        guard let monitor = macOtherMouseMonitor else { return }
        macOtherMouseMonitor = nil
        guard let nsEventCls: AnyClass = NSClassFromString("NSEvent") else { return }
        let remSel = sel_registerName("removeMonitor:")
        guard let remMethod = class_getClassMethod(nsEventCls, remSel) else { return }
        typealias RemoveMonitorIMP = @convention(c) (AnyClass, Selector, AnyObject) -> Void
        let remFn = unsafeBitCast(method_getImplementation(remMethod), to: RemoveMonitorIMP.self)
        remFn(nsEventCls, remSel, monitor)
    }

    func ensureMacFirstResponder() {
        guard macResponderActive, window != nil else { return }
        if !isFirstResponder {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.macResponderActive, self.window != nil else { return }
                _ = self.becomeFirstResponder()
            }
        }
    }

    func updateMacInputState(responderActive: Bool, keyboardPassthrough: Bool, pointerPassthrough: Bool) {
        let pointerChanged = (macPointerCaptureEnabled != pointerPassthrough)
        macResponderActive = responderActive
        macKeyboardCaptureEnabled = keyboardPassthrough
        macPointerCaptureEnabled = pointerPassthrough
        macHoverGR?.isEnabled = pointerPassthrough
        macDirectMouseGR?.isEnabled = pointerPassthrough
        macSecondaryTapGR?.isEnabled = pointerPassthrough
        macScrollPanGR?.isEnabled = pointerPassthrough
        if pointerChanged {
            macPointerInteraction?.invalidate()
        }
        if responderActive {
            ensureMacFirstResponder()
        } else if isFirstResponder {
            DispatchQueue.main.async { [weak self] in
                _ = self?.resignFirstResponder()
            }
        }
    }

    @objc private func handleMacForceExitCommand(_ cmd: UIKeyCommand) {
        lastMacEscapeTime = 0
        coordinator?.requestExitScreenShare()
    }

    @objc private func handleMacEscapeCommand(_ cmd: UIKeyCommand) {
        handleMacEscapeAction()
    }

    /// Plan A Escape behavior on Mac Catalyst:
    /// - When keyboard passthrough is paused, loopback-protected, or not streaming: single Esc exits Screen Share immediately.
    /// - When keyboard passthrough is active on remote Mac B: 1st Esc forwards to Mac B; rapid double-Esc (<=0.38s) exits Screen Share!
    private func handleMacEscapeAction() {
        let now = CACurrentMediaTime()
        if !macKeyboardCaptureEnabled {
            lastMacEscapeTime = 0
            coordinator?.requestExitScreenShare()
            return
        }
        // Dedup duplicate delivery from UIKeyCommand + pressesBegan within 12ms
        if now - lastMacEscapeTime < 0.015 {
            return
        }
        if now - lastMacEscapeTime <= 0.38 {
            lastMacEscapeTime = 0
            coordinator?.requestExitScreenShare()
            return
        }
        lastMacEscapeTime = now
        dispatchMacKeyCombo("escape")
    }

    @objc private func handleMacKeyCommand(_ cmd: UIKeyCommand) {
        guard macKeyboardCaptureEnabled, let combo = cmd.propertyList as? String else { return }
        dispatchMacKeyCombo(combo)
    }

    private func dispatchMacKeyCombo(_ combo: String) {
        let now = CACurrentMediaTime()
        if combo == lastDispatchedMacKeyCombo && (now - lastDispatchedMacKeyTime) < 0.012 {
            return
        }
        lastDispatchedMacKeyCombo = combo
        lastDispatchedMacKeyTime = now
        coordinator?.sendMacKeyCombo(combo)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard macResponderActive else {
            super.pressesBegan(presses, with: event)
            return
        }
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else {
                unhandled.insert(press)
                continue
            }
            let mods = key.modifierFlags
            // Ctrl+Option+Esc ALWAYS exits Screen Share immediately
            if key.keyCode == .keyboardEscape && mods.contains(.control) && mods.contains(.alternate) {
                lastMacEscapeTime = 0
                coordinator?.requestExitScreenShare()
                continue
            }
            // Plain Escape follows Plan A (single exit when paused/loopback, double-Esc exit when streaming remote)
            if key.keyCode == .keyboardEscape && mods.intersection([.command, .control, .alternate, .shift]).isEmpty {
                handleMacEscapeAction()
                continue
            }
            guard macKeyboardCaptureEnabled else {
                unhandled.insert(press)
                continue
            }
            if key.keyCode == .keyboardCapsLock || key.keyCode == .keyboardLockingCapsLock {
                dispatchMacCapsLock()
                continue
            }
            // Keep local Cmd+Q (Quit), Cmd+H (Hide), Cmd+M (Minimize) on Mac A
            let onlyCmd = mods.contains(.command) && !mods.contains(.control) && !mods.contains(.alternate) && !mods.contains(.shift)
            if onlyCmd && (key.keyCode == .keyboardQ || key.keyCode == .keyboardH || key.keyCode == .keyboardM) {
                unhandled.insert(press)
                continue
            }
            if let combo = Self.mapUIKeyToCombo(key) {
                dispatchMacKeyCombo(combo)
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard macResponderActive && macKeyboardCaptureEnabled else {
            super.pressesEnded(presses, with: event)
            return
        }
        // On some macOS versions with "Use Caps Lock to switch ABC", short-tap Caps Lock emits only on release.
        for press in presses {
            if let code = press.key?.keyCode,
               code == .keyboardCapsLock || code == .keyboardLockingCapsLock {
                dispatchMacCapsLock()
            }
        }
        super.pressesEnded(presses, with: event)
    }

    private func dispatchMacCapsLock() {
        let now = CACurrentMediaTime()
        if now - lastMacCapsLockTime < 0.18 { return }
        lastMacCapsLockTime = now
        coordinator?.sendMacKeyCombo("capslock")
    }

    private static func mapUIKeyToCombo(_ key: UIKey) -> String? {
        guard let base = keyName(for: key.keyCode) else { return nil }
        var parts: [String] = []
        let mods = key.modifierFlags
        if mods.contains(.control) { parts.append("ctrl") }
        if mods.contains(.alternate) { parts.append("opt") }
        if mods.contains(.shift) { parts.append("shift") }
        if mods.contains(.command) { parts.append("cmd") }
        parts.append(base)
        return parts.joined(separator: "+")
    }

    private static func keyName(for code: UIKeyboardHIDUsage) -> String? {
        switch code {
        case .keyboardA: return "a"
        case .keyboardB: return "b"
        case .keyboardC: return "c"
        case .keyboardD: return "d"
        case .keyboardE: return "e"
        case .keyboardF: return "f"
        case .keyboardG: return "g"
        case .keyboardH: return "h"
        case .keyboardI: return "i"
        case .keyboardJ: return "j"
        case .keyboardK: return "k"
        case .keyboardL: return "l"
        case .keyboardM: return "m"
        case .keyboardN: return "n"
        case .keyboardO: return "o"
        case .keyboardP: return "p"
        case .keyboardQ: return "q"
        case .keyboardR: return "r"
        case .keyboardS: return "s"
        case .keyboardT: return "t"
        case .keyboardU: return "u"
        case .keyboardV: return "v"
        case .keyboardW: return "w"
        case .keyboardX: return "x"
        case .keyboardY: return "y"
        case .keyboardZ: return "z"
        case .keyboard0, .keypad0: return "0"
        case .keyboard1, .keypad1: return "1"
        case .keyboard2, .keypad2: return "2"
        case .keyboard3, .keypad3: return "3"
        case .keyboard4, .keypad4: return "4"
        case .keyboard5, .keypad5: return "5"
        case .keyboard6, .keypad6: return "6"
        case .keyboard7, .keypad7: return "7"
        case .keyboard8, .keypad8: return "8"
        case .keyboard9, .keypad9: return "9"
        case .keyboardReturnOrEnter, .keypadEnter: return "return"
        case .keyboardEscape: return "escape"
        case .keyboardDeleteOrBackspace: return "backspace"
        case .keyboardDeleteForward: return "forwarddelete"
        case .keyboardTab: return "tab"
        case .keyboardSpacebar: return "space"
        case .keyboardHyphen, .keypadHyphen: return "minus"
        case .keyboardEqualSign, .keypadEqualSign: return "equal"
        case .keyboardOpenBracket: return "leftbracket"
        case .keyboardCloseBracket: return "rightbracket"
        case .keyboardBackslash: return "backslash"
        case .keyboardSemicolon: return "semicolon"
        case .keyboardQuote: return "quote"
        case .keyboardGraveAccentAndTilde: return "grave"
        case .keyboardComma: return "comma"
        case .keyboardPeriod, .keypadPeriod: return "period"
        case .keyboardSlash, .keypadSlash: return "slash"
        case .keyboardLeftArrow: return "left"
        case .keyboardRightArrow: return "right"
        case .keyboardUpArrow: return "up"
        case .keyboardDownArrow: return "down"
        case .keyboardHome: return "home"
        case .keyboardEnd: return "end"
        case .keyboardPageUp: return "pageup"
        case .keyboardPageDown: return "pagedown"
        case .keyboardF1: return "f1"
        case .keyboardF2: return "f2"
        case .keyboardF3: return "f3"
        case .keyboardF4: return "f4"
        case .keyboardF5: return "f5"
        case .keyboardF6: return "f6"
        case .keyboardF7: return "f7"
        case .keyboardF8: return "f8"
        case .keyboardF9: return "f9"
        case .keyboardF10: return "f10"
        case .keyboardF11: return "f11"
        case .keyboardF12: return "f12"
        case .keyboardCapsLock, .keyboardLockingCapsLock: return "capslock"
        case .keyboardNonUSBackslash: return "grave"
        default: return nil
        }
    }
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black

        scrollView.backgroundColor = .black
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.5
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.decelerationRate = .fast
        addSubview(scrollView)

        scrollView.addSubview(videoView)

        #if !targetEnvironment(macCatalyst)
        localCursorView.isHidden = true
        localCursorView.alpha = 0.0
        addSubview(localCursorView)
        #endif
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configureGestures(target: ScreenVideoCanvas.Coordinator) {
        scrollView.delegate = target

        #if targetEnvironment(macCatalyst)
        // Native Mac Catalyst physical mouse & Magic Trackpad direct control (0ms clicks, 120Hz hover/drag, smooth 2-finger scroll)
        scrollView.isScrollEnabled = false
        scrollView.pinchGestureRecognizer?.isEnabled = false

        let hover = UIHoverGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleMacHover(_:)))
        hover.delegate = target
        videoView.addGestureRecognizer(hover)
        macHoverGR = hover

        let directMouse = MacDirectMouseGestureRecognizer()
        directMouse.cancelsTouchesInView = false
        directMouse.onFocusRequested = { [weak self] in
            self?.ensureMacFirstResponder()
        }
        directMouse.onPrimaryDown = { [weak target] pt in
            guard let mac = target?.macPoint(fromVideoPoint: pt) else { return }
            target?.isMacPrimaryDragging = true
            target?.parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "drag-start")
        }
        directMouse.onPrimaryDrag = { [weak target] pt in
            guard let mac = target?.macPoint(fromVideoPoint: pt) else { return }
            target?.parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "move")
        }
        directMouse.onPrimaryUp = { [weak target] pt in
            target?.isMacPrimaryDragging = false
            if let mac = target?.macPoint(fromVideoPoint: pt) {
                target?.parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "drag-end")
            } else {
                target?.parent.client.sendPointerDragEnd()
            }
        }
        directMouse.onRightClick = { [weak target] pt in
            guard let mac = target?.macPoint(fromVideoPoint: pt) else { return }
            target?.parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "right")
        }
        directMouse.onOtherClick = { [weak target] pt, action in
            target?.handleMacOtherButtonClick(action: action, atVideoPoint: pt)
        }
        videoView.addGestureRecognizer(directMouse)
        macDirectMouseGR = directMouse

        let secondaryTap = UITapGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleMacSecondaryClick(_:)))
        secondaryTap.numberOfTapsRequired = 1
        secondaryTap.buttonMaskRequired = .secondary
        videoView.addGestureRecognizer(secondaryTap)
        macSecondaryTapGR = secondaryTap

        let scrollPan = UIPanGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleMacScrollPan(_:)))
        scrollPan.allowedScrollTypesMask = .all
        scrollPan.allowedTouchTypes = []
        videoView.addGestureRecognizer(scrollPan)
        macScrollPanGR = scrollPan

        let pointerInteraction = UIPointerInteraction(delegate: target)
        videoView.addInteraction(pointerInteraction)
        macPointerInteraction = pointerInteraction
        #else
        let tap = UITapGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleSingleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.numberOfTouchesRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = target
        videoView.addGestureRecognizer(tap)
        singleTapGR = tap

        let iosHover = UIHoverGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleIOSHover(_:)))
        iosHover.delegate = target
        videoView.addGestureRecognizer(iosHover)
        iosHoverGR = iosHover

        let iosPtrInteraction = UIPointerInteraction(delegate: target)
        videoView.addInteraction(iosPtrInteraction)
        iosPointerInteraction = iosPtrInteraction

        let twoTap = UITapGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleTwoFingerTap(_:)))
        twoTap.numberOfTapsRequired = 1
        twoTap.numberOfTouchesRequired = 2
        twoTap.delegate = target
        videoView.addGestureRecognizer(twoTap)
        twoFingerTapGR = twoTap

        let lp = UILongPressGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleLongPress(_:)))
        lp.minimumPressDuration = 0.38
        // Keep allowableMovement below directDrag's 7.5pt threshold so fast immediate drags
        // never compete with smart long-press, while deliberate 0.38s holds work at 1x AND zoomed!
        lp.allowableMovement = 7.0
        lp.delegate = target
        videoView.addGestureRecognizer(lp)
        longPressGR = lp

        // Exact-touchdown 1-finger drag recognizer (0pt touchdown offset so window borders, titlebars,
        // and scrollbars grab at the EXACT pixel the finger touched, not 10pt away!).
        let directDrag = RawDirectDragGestureRecognizer()
        directDrag.cancelsTouchesInView = false
        directDrag.delegate = target
        directDrag.onDragStart = { [weak target] originInVideo in
            target?.handleRawDirectDragStart(videoOrigin: originInVideo)
        }
        directDrag.onDragMove = { [weak target] ptInVideo in
            target?.handleRawDirectDragMove(videoPoint: ptInVideo)
        }
        directDrag.onDragEnd = { [weak target] ptInVideo in
            target?.handleRawDirectDragEnd(videoPoint: ptInVideo)
        }
        videoView.addGestureRecognizer(directDrag)
        directDragGR = directDrag

        let rawTrackpad = RawScreenTrackpadGestureRecognizer()
        rawTrackpad.cancelsTouchesInView = false
        rawTrackpad.delegate = target
        rawTrackpad.sensitivityProvider = { [weak target] in
            target?.parent.client.trackpadSensitivity ?? 1.45
        }
        rawTrackpad.onMove = { [weak target] dx, dy in
            target?.handleTrackpadMove(dx: dx, dy: dy)
        }
        rawTrackpad.onTap = { [weak target] in
            target?.handleTrackpadTap()
        }
        rawTrackpad.onDragStart = { [weak target] in
            target?.handleTrackpadDragStart()
        }
        rawTrackpad.onDragEnd = { [weak target] in
            target?.handleTrackpadDragEnd()
        }
        rawTrackpad.onLongPressArmed = { [weak target] in
            target?.handleTrackpadLongPressArmed()
        }
        rawTrackpad.onLongPressRightClick = { [weak target] in
            target?.handleTrackpadLongPressRightClick()
        }
        rawTrackpad.onTouchEndedOrCancelled = { [weak target] in
            target?.endEdgePanInteraction()
        }
        addGestureRecognizer(rawTrackpad)
        rawTrackpadGR = rawTrackpad

        // Unified 2-finger smart recognizer: prioritizes 120Hz Mac scrolling EVEN WHEN ZOOMED IN,
        // and only triggers viewport pinch-zoom on intentional finger spread/pinch (>= 22pt separation delta).
        scrollView.pinchGestureRecognizer?.isEnabled = false
        let twoSmart = ScreenTwoFingerGestureRecognizer()
        twoSmart.cancelsTouchesInView = false
        twoSmart.delegate = target
        twoSmart.onScrollBegan = { [weak target] mid in
            target?.handleTwoFingerScrollBegan(midpointInContainer: mid)
        }
        twoSmart.onScroll = { [weak target] dx, dy in
            target?.parent.client.sendPointerScroll(dx: dx, dy: dy)
        }
        twoSmart.onScrollEnd = { [weak target] in
            target?.parent.client.sendPointerScrollEnd()
        }
        twoSmart.onPinchBegan = { [weak target] mid in
            target?.handleTwoFingerPinchBegan(midpointInContainer: mid)
        }
        twoSmart.onPinchChanged = { [weak target] scale, mid in
            target?.handleTwoFingerPinchChanged(scaleFactor: scale, midpointInContainer: mid)
        }
        twoSmart.onPinchEnded = { [weak target] in
            target?.handleTwoFingerPinchEnded()
        }
        addGestureRecognizer(twoSmart)
        twoFingerSmartGR = twoSmart

        let threePan = UIPanGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleThreeFingerPan(_:)))
        threePan.minimumNumberOfTouches = 3
        threePan.maximumNumberOfTouches = 3
        threePan.delegate = target
        addGestureRecognizer(threePan)
        threeFingerPanGR = threePan

        tap.require(toFail: lp)
        tap.require(toFail: twoTap)
        tap.require(toFail: directDrag)
        #endif
    }

    func cancelOneFingerPanForTwoFinger() {
        if let drag = directDragGR, drag.state == .began || drag.state == .changed {
            drag.isEnabled = false
            drag.isEnabled = true
        }
        let svPan = scrollView.panGestureRecognizer
        if svPan.state == .began || svPan.state == .changed {
            svPan.isEnabled = false
            svPan.isEnabled = true
        }
    }

    func cancelLongPressForDirectDrag() {
        #if !targetEnvironment(macCatalyst)
        if let lp = longPressGR, lp.state == .began || lp.state == .changed {
            lp.isEnabled = false
            lp.isEnabled = true
        }
        #endif
    }

    func abortActiveTrackpadDrag() {
        #if !targetEnvironment(macCatalyst)
        rawTrackpadGR?.cancelActiveDragIfNeeded()
        #endif
    }

    func updateVideoAspect(videoSize: CGSize) {
        guard videoSize.width > 10, videoSize.height > 10 else { return }
        let nextAspect = videoSize.width / videoSize.height
        if abs(nextAspect - videoAspect) > 0.005 {
            videoAspect = nextAspect
            layoutVideoBaseFrame(resetZoom: true)
        }
    }

    func updateGestureEnablement(controlMode: ScreenControlMode) {
        #if targetEnvironment(macCatalyst)
        scrollView.panGestureRecognizer.isEnabled = false
        #else
        let zoomed = scrollView.zoomScale > 1.03
        switch controlMode {
        case .directTouch:
            singleTapGR?.isEnabled = true
            longPressGR?.isEnabled = true
            directDragGR?.isEnabled = !zoomed
            rawTrackpadGR?.isEnabled = false
            twoFingerSmartGR?.isEnabled = true
            scrollView.panGestureRecognizer.isEnabled = zoomed
            scrollView.panGestureRecognizer.minimumNumberOfTouches = 1
            scrollView.panGestureRecognizer.maximumNumberOfTouches = 1
        case .trackpad:
            singleTapGR?.isEnabled = false
            // Trackpad mode uses RawScreenTrackpadGestureRecognizer's built-in smart long-press
            // (0.38s hold + slide = drag anywhere on screen, hold + lift = right-click).
            longPressGR?.isEnabled = false
            directDragGR?.isEnabled = false
            rawTrackpadGR?.isEnabled = true
            twoFingerSmartGR?.isEnabled = true
            // Keep 2-finger scroll 100% dedicated to Mac scrolling even when zoomed in!
            scrollView.panGestureRecognizer.isEnabled = false
        }
        #endif
    }

    func resetZoomAnimated() {
        #if !targetEnvironment(macCatalyst)
        endEdgePanTracking()
        clearPendingKeyboardRestore()
        #endif
        scrollView.setZoomScale(1.0, animated: true)
        centerVideoInScrollView()
        #if !targetEnvironment(macCatalyst)
        repositionLocalCursorView()
        #endif
        if let coord = coordinator {
            updateGestureEnablement(controlMode: coord.parent.controlMode)
            coord.reportZoomScaleIfChanged(scrollView.zoomScale)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollView.frame = bounds
        if bounds.size != lastLayoutSize {
            let aspectFlipped = lastLayoutSize.width > 1 && lastLayoutSize.height > 1
                && ((bounds.width > bounds.height) != (lastLayoutSize.width > lastLayoutSize.height))
            let hugeResize = abs(bounds.width - lastLayoutSize.width) > 80 || abs(bounds.height - lastLayoutSize.height) > 80
            lastLayoutSize = bounds.size
            #if !targetEnvironment(macCatalyst)
            let now = CACurrentMediaTime()
            if keyboardActive {
                layoutVideoBaseFrameForKeyboard(cursorNorm: localCursorNormPoint)
            } else if now <= postKeyboardRestoreUntil && savedPreKeyboardZoomScale != nil {
                applyPostKeyboardRestoreLayout()
            } else {
                if savedPreKeyboardZoomScale != nil && now > postKeyboardRestoreUntil {
                    clearPendingKeyboardRestore()
                }
                // Never unexpectedly snap user's deliberate zoom back to 1.0x when toggling a small bar/toast!
                layoutVideoBaseFrame(resetZoom: hugeResize || scrollView.zoomScale <= 1.05)
            }
            #else
            layoutVideoBaseFrame(resetZoom: aspectFlipped || hugeResize || scrollView.zoomScale <= 1.05)
            #endif
        }
        #if !targetEnvironment(macCatalyst)
        repositionLocalCursorView()
        #endif
        CATransaction.commit()
    }

    #if !targetEnvironment(macCatalyst)
    func setInterfaceLandscape(_ landscape: Bool) {
        if hasRecordedInterfaceOrientation && interfaceLandscape != landscape {
            clearPendingKeyboardRestore()
            endEdgePanTracking()
        }
        hasRecordedInterfaceOrientation = true
        interfaceLandscape = landscape
    }

    func clearPendingKeyboardRestore() {
        savedPreKeyboardZoomScale = nil
        savedPreKeyboardFocusNorm = nil
        postKeyboardRestoreUntil = 0
        hasAppliedPostKeyboardRestore = false
    }

    func setKeyboardActive(_ active: Bool, cursorNorm: CGPoint) {
        guard active != keyboardActive else { return }
        localCursorNormPoint = cursorNorm
        let now = CACurrentMediaTime()
        if active {
            // Preserve the original pre-keyboard snapshot if user reopens keyboard mid-dismiss animation.
            if savedPreKeyboardZoomScale == nil || now > postKeyboardRestoreUntil {
                let preScale = scrollView.zoomScale
                savedPreKeyboardZoomScale = preScale
                if preScale > 1.05 && scrollView.contentSize.width > 1 && scrollView.contentSize.height > 1 {
                    let cx = scrollView.contentOffset.x + scrollView.bounds.width * 0.5
                    let cy = scrollView.contentOffset.y + scrollView.bounds.height * 0.5
                    savedPreKeyboardFocusNorm = CGPoint(
                        x: max(0.0, min(1.0, cx / scrollView.contentSize.width)),
                        y: max(0.0, min(1.0, cy / scrollView.contentSize.height))
                    )
                } else {
                    savedPreKeyboardFocusNorm = CGPoint(x: 0.5, y: 0.5)
                }
            }
            postKeyboardRestoreUntil = 0
            hasAppliedPostKeyboardRestore = false
            keyboardActive = true
            endEdgePanTracking()
            // While typing in Direct Touch mode (without persistent dock or external pointer),
            // immediately fade local cursor so it never blocks the text caret!
            if !shouldPersistLocalCursor {
                cancelDirectTouchCursorFade()
                localCursorView.alpha = 0.0
            }
            // Only re-frame immediately if user was already zoomed in (e.g. hardware keyboard won't shrink bounds);
            // otherwise wait cleanly for SwiftUI/UIKit keyboard bounds resize in layoutSubviews() without premature zooming!
            if (savedPreKeyboardZoomScale ?? 1.0) > 1.05 && bounds.width > 1 && bounds.height > 1 {
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.layoutVideoBaseFrameForKeyboard(cursorNorm: cursorNorm)
                }
            }
        } else {
            keyboardActive = false
            // Keep restore snapshot active across multi-stage iOS dock + system keyboard dismissal passes.
            let restoreDeadline = now + 0.65
            postKeyboardRestoreUntil = restoreDeadline
            hasAppliedPostKeyboardRestore = false
            // Fallback restore if bounds do not change on dismiss (e.g. hardware keyboard or zero-height transition).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self,
                      !self.keyboardActive,
                      !self.hasAppliedPostKeyboardRestore,
                      self.postKeyboardRestoreUntil == restoreDeadline,
                      self.savedPreKeyboardZoomScale != nil else { return }
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                    self.applyPostKeyboardRestoreLayout()
                }
            }
        }
    }

    private func layoutVideoBaseFrameForKeyboard(cursorNorm: CGPoint) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        let viewW = bounds.width
        let viewH = bounds.height
        let viewAspect = viewW / viewH
        let fitSize: CGSize
        if videoAspect > viewAspect {
            fitSize = CGSize(width: viewW, height: viewW / videoAspect)
        } else {
            fitSize = CGSize(width: viewH * videoAspect, height: viewH)
        }

        scrollView.zoomScale = 1.0
        videoView.transform = .identity
        videoView.bounds = CGRect(origin: .zero, size: fitSize)
        videoView.center = CGPoint(x: fitSize.width * 0.5, y: fitSize.height * 0.5)
        scrollView.contentSize = fitSize

        // On-demand readability framing: ONLY zoom up when the shorter keyboard viewport shrank
        // the video narrower than screen width (e.g. landscape 16:9 or portrait virtual display),
        // or preserve user's existing zoom — NEVER force arbitrary zoom when full width already fits!
        let preScale = savedPreKeyboardZoomScale ?? 1.0
        let widthFillScale = fitSize.width > 1 ? min(2.2, max(1.0, viewW / fitSize.width)) : 1.0
        let targetScale = min(scrollView.maximumZoomScale, max(preScale, widthFillScale))
        scrollView.zoomScale = targetScale
        centerVideoInScrollView()

        let minOffX = -scrollView.contentInset.left
        let maxOffX = max(minOffX, scrollView.contentSize.width - viewW + scrollView.contentInset.right)
        let minOffY = -scrollView.contentInset.top
        let maxOffY = max(minOffY, scrollView.contentSize.height - viewH + scrollView.contentInset.bottom)

        // Keep top inputs (e.g. Chrome address bar) cleanly anchored at top (minOffY = 0),
        // and bottom inputs (e.g. WeChat / Terminal) lifted comfortably above the keyboard dock.
        let anchorFracY: CGFloat = cursorNorm.y < 0.35 ? 0.35 : (cursorNorm.y > 0.65 ? 0.62 : 0.50)
        let targetX = cursorNorm.x * scrollView.contentSize.width - viewW * 0.5
        let targetY = cursorNorm.y * scrollView.contentSize.height - viewH * anchorFracY
        scrollView.contentOffset = CGPoint(
            x: max(minOffX, min(maxOffX, targetX)),
            y: max(minOffY, min(maxOffY, targetY))
        )
        repositionLocalCursorView()
        if let coord = coordinator {
            updateGestureEnablement(controlMode: coord.parent.controlMode)
            coord.reportZoomScaleIfChanged(scrollView.zoomScale)
        }
    }

    private func applyPostKeyboardRestoreLayout() {
        hasAppliedPostKeyboardRestore = true
        let restoreScale = savedPreKeyboardZoomScale ?? 1.0
        let restoreFocus = savedPreKeyboardFocusNorm ?? CGPoint(x: 0.5, y: 0.5)

        guard bounds.width > 1, bounds.height > 1 else { return }
        let viewW = bounds.width
        let viewH = bounds.height
        let viewAspect = viewW / viewH
        let fitSize: CGSize
        if videoAspect > viewAspect {
            fitSize = CGSize(width: viewW, height: viewW / videoAspect)
        } else {
            fitSize = CGSize(width: viewH * videoAspect, height: viewH)
        }

        scrollView.zoomScale = 1.0
        videoView.transform = .identity
        videoView.bounds = CGRect(origin: .zero, size: fitSize)
        videoView.center = CGPoint(x: fitSize.width * 0.5, y: fitSize.height * 0.5)
        scrollView.contentSize = fitSize

        if restoreScale > 1.05 {
            scrollView.zoomScale = min(scrollView.maximumZoomScale, restoreScale)
            centerVideoInScrollView()
            let minOffX = -scrollView.contentInset.left
            let maxOffX = max(minOffX, scrollView.contentSize.width - viewW + scrollView.contentInset.right)
            let minOffY = -scrollView.contentInset.top
            let maxOffY = max(minOffY, scrollView.contentSize.height - viewH + scrollView.contentInset.bottom)
            let targetX = restoreFocus.x * scrollView.contentSize.width - viewW * 0.5
            let targetY = restoreFocus.y * scrollView.contentSize.height - viewH * 0.5
            scrollView.contentOffset = CGPoint(
                x: max(minOffX, min(maxOffX, targetX)),
                y: max(minOffY, min(maxOffY, targetY))
            )
        } else {
            centerVideoInScrollView()
            scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
        }
        repositionLocalCursorView()
        if let coord = coordinator {
            updateGestureEnablement(controlMode: coord.parent.controlMode)
            coord.reportZoomScaleIfChanged(scrollView.zoomScale)
        }
    }

    func beginOrUpdateEdgePanTracking() {
        isEdgePanInteractionActive = true
        updateEdgePanVelocity()
    }

    func endEdgePanTracking() {
        isEdgePanInteractionActive = false
        stopEdgePanLink()
    }

    private func stopEdgePanLink() {
        edgePanVelocity = .zero
        edgePanLastTimestamp = 0
        edgePanLink?.invalidate()
        edgePanLink = nil
    }

    private func updateEdgePanVelocity() {
        guard isEdgePanInteractionActive,
              window != nil,
              scrollView.zoomScale > 1.03,
              bounds.width > 80,
              bounds.height > 80,
              videoView.bounds.width > 1,
              videoView.bounds.height > 1 else {
            stopEdgePanLink()
            return
        }

        let vb = videoView.bounds
        let ptInVideo = CGPoint(x: localCursorNormPoint.x * vb.width, y: localCursorNormPoint.y * vb.height)
        let ptInSelf = videoView.convert(ptInVideo, to: self)
        let margin = min(40.0, min(bounds.width, bounds.height) * 0.14)
        let maxSpeed: CGFloat = 340.0

        let minOffX = -scrollView.contentInset.left
        let maxOffX = max(minOffX, scrollView.contentSize.width - scrollView.bounds.width + scrollView.contentInset.right)
        let minOffY = -scrollView.contentInset.top
        let maxOffY = max(minOffY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)
        let curOff = scrollView.contentOffset

        var vx: CGFloat = 0
        if ptInSelf.x < margin && curOff.x > minOffX + 0.5 {
            let t = max(0, min(1, (margin - ptInSelf.x) / margin))
            vx = -(0.22 + 0.78 * t * t) * maxSpeed
        } else if ptInSelf.x > bounds.width - margin && curOff.x < maxOffX - 0.5 {
            let t = max(0, min(1, (ptInSelf.x - (bounds.width - margin)) / margin))
            vx = (0.22 + 0.78 * t * t) * maxSpeed
        }

        var vy: CGFloat = 0
        if ptInSelf.y < margin && curOff.y > minOffY + 0.5 {
            let t = max(0, min(1, (margin - ptInSelf.y) / margin))
            vy = -(0.22 + 0.78 * t * t) * maxSpeed
        } else if ptInSelf.y > bounds.height - margin && curOff.y < maxOffY - 0.5 {
            let t = max(0, min(1, (ptInSelf.y - (bounds.height - margin)) / margin))
            vy = (0.22 + 0.78 * t * t) * maxSpeed
        }

        edgePanVelocity = CGPoint(x: vx, y: vy)
        if vx == 0 && vy == 0 {
            stopEdgePanLink()
            return
        }
        if edgePanLink == nil {
            edgePanLastTimestamp = 0
            let proxy = DisplayLinkProxy { [weak self] link in
                self?.handleEdgePanTick(link)
            }
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
            link.add(to: .main, forMode: .common)
            edgePanLink = link
        }
    }

    private func handleEdgePanTick(_ link: CADisplayLink) {
        guard isEdgePanInteractionActive,
              window != nil,
              scrollView.zoomScale > 1.03,
              scrollView.contentSize.width > 1,
              scrollView.contentSize.height > 1 else {
            stopEdgePanLink()
            return
        }
        let dt: CGFloat
        if edgePanLastTimestamp > 0 {
            dt = CGFloat(min(0.05, max(0.001, link.timestamp - edgePanLastTimestamp)))
        } else {
            dt = 1.0 / 60.0
        }
        edgePanLastTimestamp = link.timestamp

        let oldOff = scrollView.contentOffset
        let minOffX = -scrollView.contentInset.left
        let maxOffX = max(minOffX, scrollView.contentSize.width - scrollView.bounds.width + scrollView.contentInset.right)
        let minOffY = -scrollView.contentInset.top
        let maxOffY = max(minOffY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.contentInset.bottom)

        let nextOff = CGPoint(
            x: max(minOffX, min(maxOffX, oldOff.x + edgePanVelocity.x * dt)),
            y: max(minOffY, min(maxOffY, oldOff.y + edgePanVelocity.y * dt))
        )
        let appliedDX = nextOff.x - oldOff.x
        let appliedDY = nextOff.y - oldOff.y
        guard abs(appliedDX) >= 0.05 || abs(appliedDY) >= 0.05 else {
            stopEdgePanLink()
            return
        }

        scrollView.contentOffset = nextOff

        // If the cursor had overshot outside the visible viewport, let the viewport pan catch up
        // to bring the cursor back into view BEFORE advancing the cursor alongside the pan!
        let vb = videoView.bounds
        let ptAfterPan = videoView.convert(
            CGPoint(x: localCursorNormPoint.x * vb.width, y: localCursorNormPoint.y * vb.height),
            to: self
        )
        let visibleInset: CGFloat = 14.0
        var normStepX: CGFloat = 0
        if (appliedDX < 0 && ptAfterPan.x >= visibleInset) || (appliedDX > 0 && ptAfterPan.x <= bounds.width - visibleInset) {
            normStepX = appliedDX / scrollView.contentSize.width
        }
        var normStepY: CGFloat = 0
        if (appliedDY < 0 && ptAfterPan.y >= visibleInset) || (appliedDY > 0 && ptAfterPan.y <= bounds.height - visibleInset) {
            normStepY = appliedDY / scrollView.contentSize.height
        }

        let nextNorm = CGPoint(
            x: max(0.0, min(1.0, localCursorNormPoint.x + normStepX)),
            y: max(0.0, min(1.0, localCursorNormPoint.y + normStepY))
        )
        let cursorChanged = nextNorm != localCursorNormPoint
        localCursorNormPoint = nextNorm
        repositionLocalCursorView()
        if cursorChanged {
            onEdgeAutoPanNormalizedCursor?(nextNorm)
        }
        updateEdgePanVelocity()
    }

    func invalidateIOSPointerInteraction() {
        iosPointerInteraction?.invalidate()
    }

    func cancelDirectTouchCursorFade() {
        directTouchCursorFadeWork?.cancel()
        directTouchCursorFadeWork = nil
    }

    private var shouldPersistLocalCursor: Bool {
        lastCursorControlMode == .trackpad || mouseDockVisible || externalPointerActive
    }

    func markExternalPointerActive() {
        externalPointerActive = true
        keepLocalCursorVisible()
    }

    func markDirectTouchInput() {
        guard externalPointerActive else { return }
        externalPointerActive = false
        if !shouldPersistLocalCursor {
            pulseDirectTouchCursor(holdOpen: false)
        }
    }

    func keepLocalCursorVisible() {
        cancelDirectTouchCursorFade()
        if localCursorView.alpha < 0.99 {
            localCursorView.alpha = 1.0
        }
    }

    func pulseDirectTouchCursor(holdOpen: Bool) {
        if shouldPersistLocalCursor {
            keepLocalCursorVisible()
            return
        }
        cancelDirectTouchCursorFade()
        if keyboardActive && !holdOpen {
            localCursorView.alpha = 0.0
            return
        }
        localCursorView.alpha = 1.0
        guard !holdOpen else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.shouldPersistLocalCursor else { return }
            UIView.animate(withDuration: 0.25) {
                self.localCursorView.alpha = 0.0
            }
        }
        directTouchCursorFadeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.35, execute: work)
    }

    func updateLocalCursorAppearance(
        visible: Bool,
        shape: String,
        controlMode: ScreenControlMode,
        mouseDockVisible: Bool
    ) {
        let wasPersistent = shouldPersistLocalCursor
        let modeChanged = (lastCursorControlMode != controlMode)
        lastCursorControlMode = controlMode
        self.mouseDockVisible = mouseDockVisible
        let isPersistent = shouldPersistLocalCursor

        localCursorView.isHidden = !visible
        localCursorView.shape = shape
        if !visible {
            cancelDirectTouchCursorFade()
            return
        }
        if isPersistent {
            keepLocalCursorVisible()
        } else if modeChanged || wasPersistent || keyboardActive {
            cancelDirectTouchCursorFade()
            localCursorView.alpha = 0.0
        }
        repositionLocalCursorView()
    }

    func updateLocalCursorNormalizedPoint(_ norm: CGPoint) {
        localCursorNormPoint = norm
        repositionLocalCursorView()
    }

    func repositionLocalCursorView() {
        guard !localCursorView.isHidden else { return }
        let vb = videoView.bounds
        guard vb.width > 1, vb.height > 1 else { return }

        // Proportionally scale vector cursor to match the shrunk Mac desktop on phone screens
        // (~9.5-12pt tall at 1x landscape, scaling gracefully up to ~17pt when zoomed in — never oversized!)
        let renderedVideoH = vb.height * scrollView.zoomScale
        let macLogicalH = max(480.0, coordinator?.parent.stream.displayFrame.height ?? 1080.0)
        let idealScale = max(0.45, min(0.86, (renderedVideoH / macLogicalH) * 1.25))
        localCursorView.cursorScale = idealScale

        let ptInVideo = CGPoint(x: localCursorNormPoint.x * vb.width, y: localCursorNormPoint.y * vb.height)
        let ptInSelf = videoView.convert(ptInVideo, to: self)
        let hotspot = localCursorView.scaledHotspotOffset
        let size = localCursorView.scaledCanvasSize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        localCursorView.frame = CGRect(
            x: ptInSelf.x - hotspot.x,
            y: ptInSelf.y - hotspot.y,
            width: size.width,
            height: size.height
        )
        CATransaction.commit()
    }
    #endif

    private func layoutVideoBaseFrame(resetZoom: Bool) {
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let prevScale = scrollView.zoomScale
        // Preserve normalized viewport focus point if keeping a deliberate user zoom across minor bar toggles
        var focusNorm = CGPoint(x: 0.5, y: 0.5)
        if !resetZoom && prevScale > 1.05 && scrollView.contentSize.width > 1 && scrollView.contentSize.height > 1 {
            let visCenterX = scrollView.contentOffset.x + scrollView.bounds.width * 0.5
            let visCenterY = scrollView.contentOffset.y + scrollView.bounds.height * 0.5
            focusNorm = CGPoint(
                x: max(0.0, min(1.0, visCenterX / scrollView.contentSize.width)),
                y: max(0.0, min(1.0, visCenterY / scrollView.contentSize.height))
            )
        }

        let viewW = bounds.width
        let viewH = bounds.height
        let viewAspect = viewW / viewH

        let fitSize: CGSize
        if videoAspect > viewAspect {
            fitSize = CGSize(width: viewW, height: viewW / videoAspect)
        } else {
            fitSize = CGSize(width: viewH * videoAspect, height: viewH)
        }

        scrollView.zoomScale = 1.0
        videoView.transform = .identity
        videoView.bounds = CGRect(origin: .zero, size: fitSize)
        videoView.center = CGPoint(x: fitSize.width * 0.5, y: fitSize.height * 0.5)
        scrollView.contentSize = fitSize

        if !resetZoom && prevScale > 1.05 {
            scrollView.zoomScale = prevScale
            centerVideoInScrollView()
            let maxOffX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
            let maxOffY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            let targetX = focusNorm.x * scrollView.contentSize.width - scrollView.bounds.width * 0.5
            let targetY = focusNorm.y * scrollView.contentSize.height - scrollView.bounds.height * 0.5
            scrollView.contentOffset = CGPoint(
                x: max(-scrollView.contentInset.left, min(maxOffX - scrollView.contentInset.right, targetX)),
                y: max(-scrollView.contentInset.top, min(maxOffY - scrollView.contentInset.bottom, targetY))
            )
        } else {
            centerVideoInScrollView()
            scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
        }
        #if !targetEnvironment(macCatalyst)
        repositionLocalCursorView()
        #endif
        if let coord = coordinator {
            updateGestureEnablement(controlMode: coord.parent.controlMode)
            coord.reportZoomScaleIfChanged(scrollView.zoomScale)
        }
    }

    func centerVideoInScrollView() {
        let svSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let insetX = max(0, (svSize.width - contentSize.width) * 0.5)
        let insetY = max(0, (svSize.height - contentSize.height) * 0.5)
        scrollView.contentInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
    }

    func showTouchRipple(at pointInVideo: CGPoint, color: UIColor) {
        let radius: CGFloat = 18
        let ring = CAShapeLayer()
        ring.path = UIBezierPath(ovalIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)).cgPath
        ring.position = pointInVideo
        ring.fillColor = color.withAlphaComponent(0.22).cgColor
        ring.strokeColor = color.withAlphaComponent(0.92).cgColor
        ring.lineWidth = 2.0
        videoView.layer.addSublayer(ring)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.45
        scaleAnim.toValue = 1.45

        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = 1.0
        fadeAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, fadeAnim]
        group.duration = 0.28
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "ripple")

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30) {
            ring.removeFromSuperlayer()
        }
    }
}

/// Exact-touchdown 1-finger direct drag recognizer for ScreenShareView `.directTouch` mode.
/// Captures the exact pixel in `videoView` on `touchesBegan` (0pt offset — unlike UIPanGestureRecognizer's ~10pt delay!),
/// so dragging macOS window titlebars, resize borders, scrollbars, and text starts at the EXACT finger touchdown point,
/// while immediately yielding whenever a 2nd finger lands for 2-finger scroll or pinch-zoom.
final class RawDirectDragGestureRecognizer: UIGestureRecognizer {
    var onDragStart: ((CGPoint) -> Void)?
    var onDragMove: ((CGPoint) -> Void)?
    var onDragEnd: ((CGPoint?) -> Void)?

    private var activeTouch: UITouch?
    private var touchOrigin: CGPoint = .zero
    private var didStartDrag: Bool = false
    private let dragThresholdPt: CGFloat = 7.5

    override func reset() {
        super.reset()
        activeTouch = nil
        didStartDrag = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let total = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if total > 1 || activeTouch != nil {
            if didStartDrag {
                didStartDrag = false
                onDragEnd?(nil)
            }
            activeTouch = nil
            state = (state == .began || state == .changed) ? .cancelled : .failed
            return
        }
        guard let t = touches.first, let v = view else { return }
        activeTouch = t
        touchOrigin = t.preciseLocation(in: v)
        didStartDrag = false
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        let total = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if total > 1 {
            if didStartDrag {
                didStartDrag = false
                onDragEnd?(nil)
            }
            activeTouch = nil
            state = (state == .began || state == .changed) ? .cancelled : .failed
            return
        }
        guard let tracked = activeTouch, touches.contains(tracked), let v = view else { return }
        let pt = tracked.preciseLocation(in: v)
        if !didStartDrag {
            guard hypot(pt.x - touchOrigin.x, pt.y - touchOrigin.y) >= dragThresholdPt else { return }
            didStartDrag = true
            state = .began
            onDragStart?(touchOrigin)
            onDragMove?(pt)
            return
        }
        onDragMove?(pt)
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let tracked = activeTouch, touches.contains(tracked) else { return }
        let endPt = view.map { tracked.preciseLocation(in: $0) }
        activeTouch = nil
        if didStartDrag {
            didStartDrag = false
            onDragEnd?(endPt)
            state = .ended
        } else {
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        activeTouch = nil
        if didStartDrag {
            didStartDrag = false
            onDragEnd?(nil)
            state = .cancelled
        } else {
            state = .failed
        }
    }
}

/// Zero-deadzone 120Hz raw-touch trackpad gesture for ScreenShareView `.trackpad` mode.
/// Matches `TrackpadUIView`'s exact 2.2pt touch-down anchor, hardware `UITouch.timestamp` dt,
/// Apple-style velocity curve, zero peel-off lift jitter, instant 0ms tap click,
/// Apple-style double-tap-and-hold drag, AND smart 0.38s long-press (slide to drag, lift for right-click).
final class RawScreenTrackpadGestureRecognizer: UIGestureRecognizer {
    var sensitivityProvider: (() -> Double)?
    var onMove: ((Double, Double) -> Void)?
    var onTap: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragEnd: (() -> Void)?
    var onLongPressArmed: (() -> Void)?
    var onLongPressRightClick: (() -> Void)?
    var onTouchEndedOrCancelled: (() -> Void)?

    private var activeTouch: UITouch?
    private var touchOrigin: CGPoint = .zero
    private var lastPoint: CGPoint = .zero
    private var longPressAnchor: CGPoint = .zero
    private var lastTimestamp: TimeInterval = 0
    private var startWallTime: TimeInterval = 0
    private var lastTapEndTime: TimeInterval = 0
    private var moveUnlocked: Bool = false
    private var isDragging: Bool = false
    private var dragArmedFromTap: Bool = false
    private var longPressArmed: Bool = false
    private var longPressWork: DispatchWorkItem?
    private var smoothSpeed: Double = 0
    private let anchorThresholdPt: CGFloat = 2.2
    private let longPressHoldSec: TimeInterval = 0.38
    private let longPressDragThresholdPt: CGFloat = 3.0

    deinit {
        longPressWork?.cancel()
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                cancelActiveDragIfNeeded()
            }
        }
    }

    func cancelActiveDragIfNeeded() {
        cancelLongPressTimer()
        longPressArmed = false
        dragArmedFromTap = false
        if isDragging {
            isDragging = false
            onTouchEndedOrCancelled?()
            onDragEnd?()
        }
    }

    private func cancelLongPressTimer() {
        longPressWork?.cancel()
        longPressWork = nil
    }

    private func scheduleLongPressTimer(for touch: UITouch) {
        cancelLongPressTimer()
        let work = DispatchWorkItem { [weak self, weak touch] in
            guard let self, let touch else { return }
            guard self.isEnabled,
                  self.activeTouch === touch,
                  !self.moveUnlocked,
                  !self.isDragging,
                  !self.longPressArmed else { return }
            self.longPressWork = nil
            self.dragArmedFromTap = false
            self.longPressArmed = true
            self.longPressAnchor = self.lastPoint
            self.onLongPressArmed?()
        }
        longPressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + longPressHoldSec, execute: work)
    }

    override func reset() {
        super.reset()
        cancelActiveDragIfNeeded()
        activeTouch = nil
        moveUnlocked = false
        smoothSpeed = 0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let total = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if total > 1 || activeTouch != nil {
            cancelLongPressTimer()
            longPressArmed = false
            if isDragging {
                isDragging = false
                onDragEnd?()
            }
            onTouchEndedOrCancelled?()
            activeTouch = nil
            moveUnlocked = false
            dragArmedFromTap = false
            state = (state == .began || state == .changed) ? .cancelled : .failed
            return
        }
        guard let t = touches.first, let v = view else { return }
        let pt = t.preciseLocation(in: v)
        let now = CACurrentMediaTime()
        activeTouch = t
        touchOrigin = pt
        lastPoint = pt
        longPressAnchor = pt
        lastTimestamp = t.timestamp
        startWallTime = now
        moveUnlocked = false
        isDragging = false
        longPressArmed = false
        dragArmedFromTap = (now - lastTapEndTime) < 0.28
        smoothSpeed = 0
        scheduleLongPressTimer(for: t)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let tracked = activeTouch, touches.contains(tracked), let v = view else { return }
        let samples = event.coalescedTouches(for: tracked) ?? [tracked]
        let sens = sensitivityProvider?() ?? 1.45
        var accumX: Double = 0
        var accumY: Double = 0

        for sample in samples {
            let pt = sample.preciseLocation(in: v)
            let ts = sample.timestamp
            if longPressArmed {
                if hypot(pt.x - longPressAnchor.x, pt.y - longPressAnchor.y) < longPressDragThresholdPt {
                    lastPoint = pt
                    lastTimestamp = ts
                    continue
                }
                longPressArmed = false
                moveUnlocked = true
                isDragging = true
                lastPoint = pt
                lastTimestamp = ts
                smoothSpeed = 0
                state = .began
                onDragStart?()
                continue
            }
            if !moveUnlocked {
                if hypot(pt.x - touchOrigin.x, pt.y - touchOrigin.y) < anchorThresholdPt {
                    lastPoint = pt
                    lastTimestamp = ts
                    continue
                }
                cancelLongPressTimer()
                moveUnlocked = true
                lastPoint = pt
                lastTimestamp = ts
                smoothSpeed = 0
                state = .began
                if dragArmedFromTap {
                    dragArmedFromTap = false
                    isDragging = true
                    onDragStart?()
                }
                continue
            }

            let rawDx = Double(pt.x - lastPoint.x)
            let rawDy = Double(pt.y - lastPoint.y)
            let dt = max(6.0, min(40.0, (ts - lastTimestamp) * 1000.0))
            let dist = hypot(rawDx, rawDy)
            lastPoint = pt
            lastTimestamp = ts

            guard dist > 0.001, dist < 120.0 else { continue }
            let instSpeed = min(4.2, dist / dt)
            smoothSpeed = smoothSpeed * 0.80 + instSpeed * 0.20
            let curve = 0.72 + 1.55 * pow(smoothSpeed, 1.25) + 0.65 * smoothSpeed
            let gain = min(7.2, curve * sens)
            accumX += rawDx * gain
            accumY += rawDy * gain
        }

        if abs(accumX) > 0.01 || abs(accumY) > 0.01 {
            onMove?(accumX, accumY)
            if state == .began || state == .changed {
                state = .changed
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let tracked = activeTouch, touches.contains(tracked) else { return }
        cancelLongPressTimer()
        let now = CACurrentMediaTime()
        let elapsed = now - startWallTime
        let wasUnlocked = moveUnlocked
        let wasDragging = isDragging
        let wasLongPressArmed = longPressArmed
        activeTouch = nil
        moveUnlocked = false
        isDragging = false
        dragArmedFromTap = false
        longPressArmed = false
        onTouchEndedOrCancelled?()
        if wasDragging {
            onDragEnd?()
            state = .ended
            return
        }
        if wasLongPressArmed {
            onLongPressRightClick?()
            state = .ended
            return
        }
        if !wasUnlocked && elapsed < 0.28 {
            lastTapEndTime = now
            onTap?()
            state = .failed
        } else {
            state = (state == .began || state == .changed) ? .ended : .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        cancelLongPressTimer()
        let wasDragging = isDragging
        activeTouch = nil
        moveUnlocked = false
        isDragging = false
        dragArmedFromTap = false
        longPressArmed = false
        onTouchEndedOrCancelled?()
        if wasDragging {
            onDragEnd?()
        }
        state = (state == .began || state == .changed) ? .cancelled : .failed
    }
}

/// Unified 2-finger smart gesture recognizer for ScreenShareView:
/// - Parallel two-finger swipes ALWAYS scroll the remote Mac (even while zoomed in!).
/// - Intentional finger spread / pinch (>= 22pt distance change exceeding parallel motion)
///   smoothly zooms the local viewport without false-triggering during vertical scrolling.
final class ScreenTwoFingerGestureRecognizer: UIGestureRecognizer {
    var onScrollBegan: ((CGPoint) -> Void)?
    var onScroll: ((Double, Double) -> Void)?
    var onScrollEnd: (() -> Void)?
    var onPinchBegan: ((CGPoint) -> Void)?
    var onPinchChanged: ((CGFloat, CGPoint) -> Void)?
    var onPinchEnded: (() -> Void)?

    private enum Mode { case undecided, scroll, pinch }
    private var mode: Mode = .undecided
    private var trackedTouches: [UITouch] = []
    private var originMid: CGPoint = .zero
    private var lastMid: CGPoint = .zero
    private var originDist: CGFloat = 0
    private var pinchBaseDist: CGFloat = 1
    private var didEmitScroll: Bool = false

    override func reset() {
        super.reset()
        mode = .undecided
        trackedTouches.removeAll()
        didEmitScroll = false
        originDist = 0
        pinchBaseDist = 1
    }

    private func activePair(from event: UIEvent) -> [UITouch]? {
        let active = (event.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
        guard active.count == 2 else { return nil }
        return Array(active)
    }

    private func pairMetrics(_ pair: [UITouch], in view: UIView) -> (mid: CGPoint, dist: CGFloat) {
        let p0 = pair[0].preciseLocation(in: view)
        let p1 = pair[1].preciseLocation(in: view)
        let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        let dist = max(1.0, hypot(p1.x - p0.x, p1.y - p0.y))
        return (mid, dist)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let activeCount = (event.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }.count
        if activeCount > 2 {
            finishAndCleanup(cancelled: true)
            return
        }
        guard activeCount == 2, let v = view, let pair = activePair(from: event) else { return }
        trackedTouches = pair
        let m = pairMetrics(pair, in: v)
        originMid = m.mid
        lastMid = m.mid
        originDist = m.dist
        mode = .undecided
        didEmitScroll = false
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        let activeCount = (event.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }.count
        if activeCount > 2 {
            finishAndCleanup(cancelled: true)
            return
        }
        guard activeCount == 2, let v = view, let pair = activePair(from: event) else { return }
        if trackedTouches.count != 2 {
            trackedTouches = pair
            let m = pairMetrics(pair, in: v)
            originMid = m.mid
            lastMid = m.mid
            originDist = m.dist
            mode = .undecided
            didEmitScroll = false
            return
        }

        let m = pairMetrics(pair, in: v)
        let totalPan = hypot(m.mid.x - originMid.x, m.mid.y - originMid.y)
        let distDelta = abs(m.dist - originDist)

        if mode == .undecided {
            // Require clear deliberate pinch/spread (>= 22pt and dominating pan) before zooming;
            // otherwise commit immediately to buttery 120Hz Mac scrolling!
            if distDelta >= 22.0 && distDelta > totalPan * 1.15 {
                mode = .pinch
                pinchBaseDist = max(1.0, m.dist)
                state = .began
                onPinchBegan?(m.mid)
            } else if totalPan >= 5.5 {
                mode = .scroll
                state = .began
                onScrollBegan?(m.mid)
                let dx = Double(m.mid.x - lastMid.x)
                let dy = Double(m.mid.y - lastMid.y)
                lastMid = m.mid
                if hypot(dx, dy) > 0.2 {
                    didEmitScroll = true
                    onScroll?(dx * 2.35, dy * 2.35)
                }
            }
            return
        }

        switch mode {
        case .scroll:
            let dx = Double(m.mid.x - lastMid.x)
            let dy = Double(m.mid.y - lastMid.y)
            lastMid = m.mid
            if hypot(dx, dy) > 0.2 {
                didEmitScroll = true
                onScroll?(dx * 2.35, dy * 2.35)
            }
            state = .changed
        case .pinch:
            let scale = m.dist / max(1.0, pinchBaseDist)
            onPinchChanged?(scale, m.mid)
            state = .changed
        case .undecided:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        let remaining = (event.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }.count
        if remaining < 2 {
            finishAndCleanup(cancelled: false)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        finishAndCleanup(cancelled: true)
    }

    private func finishAndCleanup(cancelled: Bool) {
        let wasPinch = (mode == .pinch)
        if didEmitScroll {
            didEmitScroll = false
            onScrollEnd?()
        }
        if wasPinch {
            onPinchEnded?()
        }
        trackedTouches.removeAll()
        if state == .began || state == .changed {
            state = cancelled ? .cancelled : .ended
        } else {
            state = .failed
        }
        mode = .undecided
    }
}

#if targetEnvironment(macCatalyst)
/// Direct 0ms-latency physical mouse & Magic Trackpad click/drag recognizer for Mac Catalyst.
/// Immediately emits mouse-down on press, 125Hz drag moves while held, and mouse-up on release
/// (paired with macOS server-side clickState tracking for native single/double/triple click & drag).
final class MacDirectMouseGestureRecognizer: UIGestureRecognizer {
    var onFocusRequested: (() -> Void)?
    var onPrimaryDown: ((CGPoint) -> Void)?
    var onPrimaryDrag: ((CGPoint) -> Void)?
    var onPrimaryUp: ((CGPoint) -> Void)?
    var onRightClick: ((CGPoint) -> Void)?
    var onOtherClick: ((CGPoint, String) -> Void)?

    private var primaryDown = false
    private var lastDragSendTime: TimeInterval = 0

    override func reset() {
        super.reset()
        primaryDown = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        onFocusRequested?()
        guard let v = view, let t = touches.first else { return }
        let pt = t.location(in: v)
        let rawMask = event.buttonMask.rawValue
        if (rawMask & (1 << 2)) != 0 {
            onOtherClick?(pt, "middle")
            state = .ended
            return
        }
        if (rawMask & (1 << 3)) != 0 {
            onOtherClick?(pt, "back")
            state = .ended
            return
        }
        if (rawMask & (1 << 4)) != 0 {
            onOtherClick?(pt, "forward")
            state = .ended
            return
        }
        if event.buttonMask.contains(.secondary) {
            onRightClick?(pt)
            state = .ended
            return
        }
        primaryDown = true
        lastDragSendTime = CACurrentMediaTime()
        onPrimaryDown?(pt)
        state = .began
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard primaryDown, let v = view, let t = touches.first else { return }
        let now = CACurrentMediaTime()
        guard now - lastDragSendTime >= 0.008 else { return }
        lastDragSendTime = now
        onPrimaryDrag?(t.location(in: v))
        state = .changed
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard primaryDown else {
            state = .ended
            return
        }
        primaryDown = false
        if let v = view, let t = touches.first {
            onPrimaryUp?(t.location(in: v))
        } else {
            onPrimaryUp?(.zero)
        }
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        if primaryDown {
            primaryDown = false
            onPrimaryUp?(.zero)
        }
        state = .cancelled
    }
}

/// Bridges Mac Catalyst to AppKit's live `NSCursor` so Mac A's 0ms hardware cursor dynamically
/// reflects Mac B's real system cursor shape (arrow, I-beam, pointing hand, resize, grab, etc.).
@MainActor
private enum MacCatalystCursorBridge {
    private typealias GetCursorIMP = @convention(c) (AnyClass, Selector) -> AnyObject?
    private typealias SetCursorIMP = @convention(c) (AnyObject, Selector) -> Void

    private static func selectorName(for shape: String) -> String {
        switch shape {
        case "text": return "IBeamCursor"
        case "pointer": return "pointingHandCursor"
        case "grab": return "openHandCursor"
        case "grabbing": return "closedHandCursor"
        case "ew-resize": return "resizeLeftRightCursor"
        case "ns-resize": return "resizeUpDownCursor"
        case "crosshair": return "crosshairCursor"
        case "not-allowed": return "operationNotAllowedCursor"
        default: return "arrowCursor"
        }
    }

    static func apply(shape: String) {
        guard let cls: AnyClass = NSClassFromString("NSCursor") else { return }
        let getSel = sel_registerName(selectorName(for: shape))
        let setSel = sel_registerName("set")
        guard let getMethod = class_getClassMethod(cls, getSel),
              let cursor = unsafeBitCast(method_getImplementation(getMethod), to: GetCursorIMP.self)(cls, getSel),
              let instCls: AnyClass = object_getClass(cursor),
              let setMethod = class_getInstanceMethod(instCls, setSel) else {
            return
        }
        unsafeBitCast(method_getImplementation(setMethod), to: SetCursorIMP.self)(cursor, setSel)
    }

    static func reset() {
        apply(shape: "default")
    }
}
#else
/// Razor-sharp 120Hz local cursor rendered in constant 1:1 physical point size above `scrollView`
/// (stays crisp even at 4.5x zoom) and morphs live to match Mac B's reported system cursor shape.
final class LocalCursorOverlayView: UIView {
    static let baseCanvasSize = CGSize(width: 36, height: 36)

    var shape: String = "default" {
        didSet {
            if oldValue != shape {
                setNeedsDisplay()
            }
        }
    }

    var cursorScale: CGFloat = 0.52 {
        didSet {
            if abs(oldValue - cursorScale) >= 0.03 {
                setNeedsDisplay()
            }
        }
    }

    var scaledCanvasSize: CGSize {
        CGSize(width: Self.baseCanvasSize.width * cursorScale, height: Self.baseCanvasSize.height * cursorScale)
    }

    var scaledHotspotOffset: CGPoint {
        let base: CGPoint
        switch shape {
        case "default": base = CGPoint(x: 8, y: 6)
        case "pointer": base = CGPoint(x: 15, y: 7)
        default: base = CGPoint(x: 18, y: 18)
        }
        return CGPoint(x: base.x * cursorScale, y: base.y * cursorScale)
    }

    override init(frame: CGRect) {
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: 20, height: 20)))
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        contentScaleFactor = UIScreen.main.scale
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.clear(rect)
        let sx = rect.width / Self.baseCanvasSize.width
        let sy = rect.height / Self.baseCanvasSize.height
        ctx.saveGState()
        ctx.scaleBy(x: sx, y: sy)
        ctx.setShadow(offset: CGSize(width: 0, height: 1.0), blur: 2.0, color: UIColor.black.withAlphaComponent(0.50).cgColor)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)

        switch shape {
        case "text":
            drawIBeam(in: ctx)
        case "pointer":
            drawPointerHand(in: ctx)
        case "grab", "grabbing":
            drawGrabHand(in: ctx, closed: shape == "grabbing")
        case "ew-resize":
            drawResizeArrow(in: ctx, horizontal: true)
        case "ns-resize":
            drawResizeArrow(in: ctx, horizontal: false)
        case "crosshair":
            drawCrosshair(in: ctx)
        case "not-allowed":
            drawNotAllowed(in: ctx)
        default:
            drawMacArrow(in: ctx)
        }
        ctx.restoreGState()
    }

    private func drawMacArrow(in ctx: CGContext) {
        let p = UIBezierPath()
        p.move(to: CGPoint(x: 8, y: 6))
        p.addLine(to: CGPoint(x: 8, y: 24.5))
        p.addLine(to: CGPoint(x: 12.6, y: 20.1))
        p.addLine(to: CGPoint(x: 15.6, y: 26.8))
        p.addLine(to: CGPoint(x: 18.4, y: 25.5))
        p.addLine(to: CGPoint(x: 15.3, y: 18.9))
        p.addLine(to: CGPoint(x: 21.2, y: 18.9))
        p.close()
        ctx.addPath(p.cgPath)
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(1.8)
        ctx.drawPath(using: .fillStroke)
    }

    private func drawIBeam(in ctx: CGContext) {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 14, y: 8.5))
        path.addLine(to: CGPoint(x: 22, y: 8.5))
        path.move(to: CGPoint(x: 18, y: 8.5))
        path.addLine(to: CGPoint(x: 18, y: 27.5))
        path.move(to: CGPoint(x: 14, y: 27.5))
        path.addLine(to: CGPoint(x: 22, y: 27.5))
        ctx.addPath(path)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(3.6)
        ctx.strokePath()
        ctx.addPath(path)
        ctx.setStrokeColor(UIColor.black.cgColor)
        ctx.setLineWidth(1.6)
        ctx.strokePath()
    }

    private func drawPointerHand(in ctx: CGContext) {
        let p = UIBezierPath()
        p.move(to: CGPoint(x: 15, y: 7))
        p.addLine(to: CGPoint(x: 15, y: 17))
        p.addLine(to: CGPoint(x: 11.5, y: 14.5))
        p.addQuadCurve(to: CGPoint(x: 10.2, y: 17.5), controlPoint: CGPoint(x: 9.8, y: 15.5))
        p.addLine(to: CGPoint(x: 14.8, y: 25.5))
        p.addQuadCurve(to: CGPoint(x: 24.5, y: 25.5), controlPoint: CGPoint(x: 19.5, y: 28.2))
        p.addLine(to: CGPoint(x: 25.8, y: 17.2))
        p.addQuadCurve(to: CGPoint(x: 23.0, y: 14.6), controlPoint: CGPoint(x: 25.6, y: 14.8))
        p.addLine(to: CGPoint(x: 18.0, y: 14.0))
        p.addLine(to: CGPoint(x: 18.0, y: 7.0))
        p.addQuadCurve(to: CGPoint(x: 15.0, y: 7.0), controlPoint: CGPoint(x: 16.5, y: 5.4))
        p.close()
        ctx.addPath(p.cgPath)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.setStrokeColor(UIColor.black.cgColor)
        ctx.setLineWidth(1.6)
        ctx.drawPath(using: .fillStroke)
    }

    private func drawGrabHand(in ctx: CGContext, closed: Bool) {
        let rect = closed
            ? CGRect(x: 11.5, y: 12.5, width: 13, height: 11.5)
            : CGRect(x: 10, y: 10, width: 16, height: 15.5)
        let p = UIBezierPath(roundedRect: rect, cornerRadius: closed ? 5.5 : 6.5)
        ctx.addPath(p.cgPath)
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.setStrokeColor(UIColor.black.cgColor)
        ctx.setLineWidth(1.6)
        ctx.drawPath(using: .fillStroke)
        if !closed {
            let fingers = CGMutablePath()
            for x in [14.0, 18.0, 22.0] {
                fingers.move(to: CGPoint(x: x, y: 10.5))
                fingers.addLine(to: CGPoint(x: x, y: 16.5))
            }
            ctx.addPath(fingers)
            ctx.setStrokeColor(UIColor.black.cgColor)
            ctx.setLineWidth(1.2)
            ctx.strokePath()
        }
    }

    private func drawResizeArrow(in ctx: CGContext, horizontal: Bool) {
        let p = UIBezierPath()
        if horizontal {
            p.move(to: CGPoint(x: 6.5, y: 18))
            p.addLine(to: CGPoint(x: 12.5, y: 13))
            p.addLine(to: CGPoint(x: 12.5, y: 16))
            p.addLine(to: CGPoint(x: 23.5, y: 16))
            p.addLine(to: CGPoint(x: 23.5, y: 13))
            p.addLine(to: CGPoint(x: 29.5, y: 18))
            p.addLine(to: CGPoint(x: 23.5, y: 23))
            p.addLine(to: CGPoint(x: 23.5, y: 20))
            p.addLine(to: CGPoint(x: 12.5, y: 20))
            p.addLine(to: CGPoint(x: 12.5, y: 23))
            p.close()
        } else {
            p.move(to: CGPoint(x: 18, y: 6.5))
            p.addLine(to: CGPoint(x: 23, y: 12.5))
            p.addLine(to: CGPoint(x: 20, y: 12.5))
            p.addLine(to: CGPoint(x: 20, y: 23.5))
            p.addLine(to: CGPoint(x: 23, y: 23.5))
            p.addLine(to: CGPoint(x: 18, y: 29.5))
            p.addLine(to: CGPoint(x: 13, y: 23.5))
            p.addLine(to: CGPoint(x: 16, y: 23.5))
            p.addLine(to: CGPoint(x: 16, y: 12.5))
            p.addLine(to: CGPoint(x: 13, y: 12.5))
            p.close()
        }
        ctx.addPath(p.cgPath)
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(1.5)
        ctx.drawPath(using: .fillStroke)
    }

    private func drawCrosshair(in ctx: CGContext) {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 18, y: 8))
        path.addLine(to: CGPoint(x: 18, y: 28))
        path.move(to: CGPoint(x: 8, y: 18))
        path.addLine(to: CGPoint(x: 28, y: 18))
        ctx.addPath(path)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(3.4)
        ctx.strokePath()
        ctx.addPath(path)
        ctx.setStrokeColor(UIColor.black.cgColor)
        ctx.setLineWidth(1.4)
        ctx.strokePath()
    }

    private func drawNotAllowed(in ctx: CGContext) {
        let circle = UIBezierPath(ovalIn: CGRect(x: 9.5, y: 9.5, width: 17, height: 17))
        ctx.addPath(circle.cgPath)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(3.8)
        ctx.strokePath()
        ctx.addPath(circle.cgPath)
        ctx.setStrokeColor(UIColor.systemRed.cgColor)
        ctx.setLineWidth(2.2)
        ctx.strokePath()

        let slash = CGMutablePath()
        slash.move(to: CGPoint(x: 12.5, y: 12.5))
        slash.addLine(to: CGPoint(x: 23.5, y: 23.5))
        ctx.addPath(slash)
        ctx.setStrokeColor(UIColor.white.cgColor)
        ctx.setLineWidth(3.4)
        ctx.strokePath()
        ctx.addPath(slash)
        ctx.setStrokeColor(UIColor.systemRed.cgColor)
        ctx.setLineWidth(2.0)
        ctx.strokePath()
    }
}

/// Breaks CADisplayLink's strong target retention so views can always deallocate cleanly.
private final class DisplayLinkProxy: NSObject {
    private let onTick: (CADisplayLink) -> Void

    init(_ onTick: @escaping (CADisplayLink) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        onTick(link)
    }
}

/// Compact one-hand floating mouse dock for iOS Screen Share:
/// - Left grip: reposition dock anywhere on stage
/// - Left button: tap = left click; press-and-slide (or hold) = one-hand Mac drag + edge auto-pan
/// - Center strip: tap = middle click (when server supports it); swipe = 1:1 scroll; hold-biased = smooth auto-scroll
/// - Right button: tap = right click; press-and-slide = aim cursor & right-click on release
struct MobileMouseDockView: UIViewRepresentable {
    var sensitivity: Double
    var supportsMiddleClick: Bool
    var onLeftClick: () -> Void
    var onLeftDragStart: () -> Void
    var onCursorMove: (Double, Double) -> Void
    var onLeftDragEnd: () -> Void
    var onRightClick: () -> Void
    var onRightAimStart: () -> Void
    var onRightAimEnd: (Bool) -> Void
    var onMiddleClick: () -> Void
    var onScrollBegan: () -> Void
    var onScroll: (Double, Double) -> Void
    var onScrollEnd: () -> Void
    var onDockDragDelta: (CGFloat, CGFloat) -> Void

    func makeUIView(context: Context) -> MobileMouseDockUIView {
        let view = MobileMouseDockUIView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: MobileMouseDockUIView, context: Context) {
        apply(to: uiView)
    }

    static func dismantleUIView(_ uiView: MobileMouseDockUIView, coordinator: ()) {
        uiView.cancelActiveInteraction()
    }

    private func apply(to view: MobileMouseDockUIView) {
        view.sensitivity = sensitivity
        view.supportsMiddleClick = supportsMiddleClick
        view.onLeftClick = onLeftClick
        view.onLeftDragStart = onLeftDragStart
        view.onCursorMove = onCursorMove
        view.onLeftDragEnd = onLeftDragEnd
        view.onRightClick = onRightClick
        view.onRightAimStart = onRightAimStart
        view.onRightAimEnd = onRightAimEnd
        view.onMiddleClick = onMiddleClick
        view.onScrollBegan = onScrollBegan
        view.onScroll = onScroll
        view.onScrollEnd = onScrollEnd
        view.onDockDragDelta = onDockDragDelta
    }
}

final class MobileMouseDockUIView: UIView {
    var sensitivity: Double = 1.45
    var supportsMiddleClick: Bool = false
    var onLeftClick: (() -> Void)?
    var onLeftDragStart: (() -> Void)?
    var onCursorMove: ((Double, Double) -> Void)?
    var onLeftDragEnd: (() -> Void)?
    var onRightClick: (() -> Void)?
    var onRightAimStart: (() -> Void)?
    var onRightAimEnd: ((Bool) -> Void)?
    var onMiddleClick: (() -> Void)?
    var onScrollBegan: (() -> Void)?
    var onScroll: ((Double, Double) -> Void)?
    var onScrollEnd: (() -> Void)?
    var onDockDragDelta: ((CGFloat, CGFloat) -> Void)?

    private enum ActiveZone {
        case none, grip, left, scroll, right
    }

    private var activeTouch: UITouch?
    private var activeZone: ActiveZone = .none
    private var touchStartTime: TimeInterval = 0
    private var originWindowPt: CGPoint = .zero
    private var lastWindowPt: CGPoint = .zero
    private var lastTimestamp: TimeInterval = 0
    private var smoothSpeed: Double = 0

    private var leftDragging: Bool = false
    private var leftHoldWork: DispatchWorkItem?
    private var rightAiming: Bool = false
    private var scrollActive: Bool = false
    private var lastDirectScrollTime: TimeInterval = 0
    private var autoScrollLink: CADisplayLink?
    private var autoScrollLastTimestamp: CFTimeInterval = 0

    private let gripWidth: CGFloat = 24
    private let leftWidth: CGFloat = 66
    private let scrollWidth: CGFloat = 56

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = false
        isExclusiveTouch = true
        isOpaque = false
        backgroundColor = .clear
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.45
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        leftHoldWork?.cancel()
        autoScrollLink?.invalidate()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            cancelActiveInteraction()
        }
    }

    func cancelActiveInteraction() {
        leftHoldWork?.cancel()
        leftHoldWork = nil
        stopAutoScrollLink()
        let wasLeftDrag = leftDragging
        let wasRightAim = rightAiming
        let wasScroll = scrollActive
        activeTouch = nil
        activeZone = .none
        leftDragging = false
        rightAiming = false
        scrollActive = false
        setNeedsDisplay()
        if wasLeftDrag {
            onLeftDragEnd?()
        }
        if wasRightAim {
            onRightAimEnd?(false)
        }
        if wasScroll {
            onScrollEnd?()
        }
    }

    private func stopAutoScrollLink() {
        autoScrollLastTimestamp = 0
        autoScrollLink?.invalidate()
        autoScrollLink = nil
    }

    private func startAutoScrollLinkIfNeeded() {
        guard autoScrollLink == nil, window != nil else { return }
        autoScrollLastTimestamp = 0
        let proxy = DisplayLinkProxy { [weak self] link in
            self?.handleAutoScrollTick(link)
        }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        autoScrollLink = link
    }

    private func handleAutoScrollTick(_ link: CADisplayLink) {
        guard activeZone == .scroll, activeTouch != nil, window != nil else {
            stopAutoScrollLink()
            return
        }
        let now = CACurrentMediaTime()
        // Wait 45ms after active thumb movement so hold-biased glide never fights direct 1:1 finger swiping.
        guard now - lastDirectScrollTime >= 0.045 else {
            autoScrollLastTimestamp = link.timestamp
            return
        }
        let bias = lastWindowPt.y - originWindowPt.y
        let deadzone: CGFloat = 9.0
        guard abs(bias) >= deadzone else {
            autoScrollLastTimestamp = link.timestamp
            return
        }
        let dt: Double
        if autoScrollLastTimestamp > 0 {
            dt = min(0.05, max(0.001, link.timestamp - autoScrollLastTimestamp))
        } else {
            dt = 1.0 / 60.0
        }
        autoScrollLastTimestamp = link.timestamp

        let norm = min(1.8, Double((abs(bias) - deadzone) / 26.0))
        let speedPtsPerSec = 95.0 + 460.0 * pow(norm, 1.35)
        let sign: Double = bias > 0 ? 1.0 : -1.0
        if !scrollActive {
            scrollActive = true
            onScrollBegan?()
        }
        onScroll?(0, sign * speedPtsPerSec * dt)
    }

    private func zone(for point: CGPoint) -> ActiveZone {
        if point.x < gripWidth {
            return .grip
        } else if point.x < gripWidth + leftWidth {
            return .left
        } else if point.x < gripWidth + leftWidth + scrollWidth {
            return .scroll
        } else {
            return .right
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let t = touches.first else { return }
        let localPt = t.location(in: self)
        let winPt = t.location(in: window)
        activeTouch = t
        activeZone = zone(for: localPt)
        touchStartTime = CACurrentMediaTime()
        originWindowPt = winPt
        lastWindowPt = winPt
        lastTimestamp = t.timestamp
        smoothSpeed = 0
        leftDragging = false
        rightAiming = false
        scrollActive = false
        leftHoldWork?.cancel()
        leftHoldWork = nil

        if activeZone == .left {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.activeZone == .left, self.activeTouch != nil, !self.leftDragging else { return }
                self.leftDragging = true
                self.onLeftDragStart?()
                self.setNeedsDisplay()
            }
            leftHoldWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24, execute: work)
        } else if activeZone == .scroll {
            lastDirectScrollTime = touchStartTime
        }
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let tracked = activeTouch, touches.contains(tracked) else { return }
        let winPt = tracked.location(in: window)
        let ts = tracked.timestamp
        let dxWin = winPt.x - lastWindowPt.x
        let dyWin = winPt.y - lastWindowPt.y
        let totalTravel = hypot(winPt.x - originWindowPt.x, winPt.y - originWindowPt.y)

        switch activeZone {
        case .grip:
            lastWindowPt = winPt
            lastTimestamp = ts
            onDockDragDelta?(dxWin, dyWin)

        case .left:
            if !leftDragging && totalTravel >= 5.5 {
                leftHoldWork?.cancel()
                leftHoldWork = nil
                leftDragging = true
                lastWindowPt = winPt
                lastTimestamp = ts
                smoothSpeed = 0
                onLeftDragStart?()
                setNeedsDisplay()
                return
            }
            if leftDragging {
                let (mx, my) = scaledCursorDelta(dx: Double(dxWin), dy: Double(dyWin), dtMs: max(6.0, min(40.0, (ts - lastTimestamp) * 1000.0)))
                lastWindowPt = winPt
                lastTimestamp = ts
                if abs(mx) > 0.01 || abs(my) > 0.01 {
                    onCursorMove?(mx, my)
                }
            } else {
                lastWindowPt = winPt
                lastTimestamp = ts
            }

        case .scroll:
            let vertTravel = abs(winPt.y - originWindowPt.y)
            if !scrollActive && vertTravel >= 4.5 {
                scrollActive = true
                onScrollBegan?()
                setNeedsDisplay()
            }
            lastWindowPt = winPt
            lastTimestamp = ts
            if scrollActive {
                if abs(dyWin) >= 0.4 {
                    lastDirectScrollTime = CACurrentMediaTime()
                    onScroll?(0, Double(dyWin) * 1.45)
                }
                if abs(winPt.y - originWindowPt.y) >= 9.0 {
                    startAutoScrollLinkIfNeeded()
                } else {
                    stopAutoScrollLink()
                }
            }

        case .right:
            if !rightAiming && totalTravel >= 6.0 {
                rightAiming = true
                lastWindowPt = winPt
                lastTimestamp = ts
                smoothSpeed = 0
                onRightAimStart?()
                setNeedsDisplay()
                return
            }
            if rightAiming {
                let (mx, my) = scaledCursorDelta(dx: Double(dxWin), dy: Double(dyWin), dtMs: max(6.0, min(40.0, (ts - lastTimestamp) * 1000.0)))
                lastWindowPt = winPt
                lastTimestamp = ts
                if abs(mx) > 0.01 || abs(my) > 0.01 {
                    onCursorMove?(mx, my)
                }
            } else {
                lastWindowPt = winPt
                lastTimestamp = ts
            }

        case .none:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let tracked = activeTouch, touches.contains(tracked) else { return }
        let elapsed = CACurrentMediaTime() - touchStartTime
        let zoneEnded = activeZone
        let wasLeftDrag = leftDragging
        let wasRightAim = rightAiming
        let wasScroll = scrollActive

        leftHoldWork?.cancel()
        leftHoldWork = nil
        stopAutoScrollLink()
        activeTouch = nil
        activeZone = .none
        leftDragging = false
        rightAiming = false
        scrollActive = false
        setNeedsDisplay()

        switch zoneEnded {
        case .left:
            if wasLeftDrag {
                onLeftDragEnd?()
            } else if elapsed < 0.30 {
                onLeftClick?()
            }
        case .scroll:
            if wasScroll {
                onScrollEnd?()
            } else if elapsed < 0.25 && supportsMiddleClick {
                onMiddleClick?()
            }
        case .right:
            if wasRightAim {
                onRightAimEnd?(true)
            } else if elapsed < 0.35 {
                onRightClick?()
            }
        case .grip, .none:
            break
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelActiveInteraction()
    }

    private func scaledCursorDelta(dx: Double, dy: Double, dtMs: Double) -> (Double, Double) {
        let dist = hypot(dx, dy)
        guard dist > 0.001, dist < 120.0 else { return (0, 0) }
        let instSpeed = min(4.2, dist / dtMs)
        smoothSpeed = smoothSpeed * 0.80 + instSpeed * 0.20
        let curve = 0.72 + 1.55 * pow(smoothSpeed, 1.25) + 0.65 * smoothSpeed
        let gain = min(7.2, curve * sensitivity)
        return (dx * gain, dy * gain)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let radius = rect.height * 0.5
        let pill = UIBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: radius)

        ctx.saveGState()
        pill.addClip()

        // Translucent dark glass base
        UIColor(red: 0.08, green: 0.09, blue: 0.14, alpha: 0.88).setFill()
        ctx.fill(rect)

        let leftRect = CGRect(x: gripWidth, y: 0, width: leftWidth, height: rect.height)
        let scrollRect = CGRect(x: gripWidth + leftWidth, y: 0, width: scrollWidth, height: rect.height)
        let rightRect = CGRect(x: gripWidth + leftWidth + scrollWidth, y: 0, width: rect.width - gripWidth - leftWidth - scrollWidth, height: rect.height)

        // Active zone highlight fills
        if activeZone == .left {
            let color = leftDragging
                ? UIColor(red: 0.20, green: 0.84, blue: 0.29, alpha: 0.34)
                : UIColor.white.withAlphaComponent(0.16)
            color.setFill()
            ctx.fill(leftRect)
        } else if activeZone == .scroll {
            let color = scrollActive
                ? UIColor(red: 0.39, green: 0.82, blue: 1.0, alpha: 0.28)
                : UIColor.white.withAlphaComponent(0.14)
            color.setFill()
            ctx.fill(scrollRect)
        } else if activeZone == .right {
            let color = rightAiming
                ? UIColor(red: 1.0, green: 0.62, blue: 0.04, alpha: 0.32)
                : UIColor.white.withAlphaComponent(0.16)
            color.setFill()
            ctx.fill(rightRect)
        }

        // Segment dividers
        UIColor.white.withAlphaComponent(0.14).setFill()
        for divX in [gripWidth, gripWidth + leftWidth, gripWidth + leftWidth + scrollWidth] {
            ctx.fill(CGRect(x: divX, y: 8, width: 0.7, height: rect.height - 16))
        }

        // Grip dots (2x3)
        let dotColor = (activeZone == .grip ? UIColor.white : UIColor.white.withAlphaComponent(0.45))
        dotColor.setFill()
        for col in 0..<2 {
            for row in 0..<3 {
                let cx = 9.0 + CGFloat(col) * 5.5
                let cy = rect.midY - 6.0 + CGFloat(row) * 6.0
                ctx.fillEllipse(in: CGRect(x: cx - 1.3, y: cy - 1.3, width: 2.6, height: 2.6))
            }
        }

        // Left button label
        let leftTitle = leftDragging ? "拖动中" : "左键"
        drawCenteredLabel(
            leftTitle,
            in: leftRect,
            color: leftDragging ? UIColor(red: 0.30, green: 0.92, blue: 0.42, alpha: 1.0) : UIColor.white.withAlphaComponent(0.92),
            font: .systemFont(ofSize: 12, weight: .semibold)
        )

        // Center scroll ridges
        let ridgeColor = scrollActive
            ? UIColor(red: 0.42, green: 0.85, blue: 1.0, alpha: 0.95)
            : UIColor.white.withAlphaComponent(0.58)
        ridgeColor.setFill()
        let ridgeW: CGFloat = 18
        for i in -2...2 {
            let y = rect.midY + CGFloat(i) * 4.5 - 0.8
            let ridge = UIBezierPath(roundedRect: CGRect(x: scrollRect.midX - ridgeW * 0.5, y: y, width: ridgeW, height: 1.6), cornerRadius: 0.8)
            ridge.fill()
        }

        // Right button label
        let rightTitle = rightAiming ? "松手右点" : "右键"
        drawCenteredLabel(
            rightTitle,
            in: rightRect,
            color: rightAiming ? UIColor(red: 1.0, green: 0.72, blue: 0.20, alpha: 1.0) : UIColor.white.withAlphaComponent(0.92),
            font: .systemFont(ofSize: 12, weight: .semibold)
        )

        ctx.restoreGState()

        // Outer hairline border
        let borderColor: UIColor
        if leftDragging {
            borderColor = UIColor(red: 0.20, green: 0.84, blue: 0.29, alpha: 0.78)
        } else if rightAiming {
            borderColor = UIColor(red: 1.0, green: 0.62, blue: 0.04, alpha: 0.78)
        } else if scrollActive {
            borderColor = UIColor(red: 0.39, green: 0.82, blue: 1.0, alpha: 0.75)
        } else {
            borderColor = UIColor.white.withAlphaComponent(0.20)
        }
        borderColor.setStroke()
        pill.lineWidth = 0.9
        pill.stroke()
    }

    private func drawCenteredLabel(_ text: String, in rect: CGRect, color: UIColor, font: UIFont) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let sz = (text as NSString).size(withAttributes: attrs)
        let origin = CGPoint(x: rect.midX - sz.width * 0.5, y: rect.midY - sz.height * 0.5)
        (text as NSString).draw(at: origin, withAttributes: attrs)
    }
}
#endif
