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

struct ScreenShareView: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    var initialAudioEnabled: Bool = false

    @AppStorage("lr.screenShareDisplayID") private var savedScreenDisplayID: Int = 0
    @AppStorage("lr.screenShareVirtualDisplayBeta") private var virtualDisplayBetaDefault: Bool = false
    @StateObject private var stream = ScreenStreamClient()
    @State private var controlMode: ScreenControlMode = .directTouch
    @State private var zoomScale: CGFloat = 1.0
    @State private var virtualResizeTask: Task<Void, Never>? = nil
    @State private var streamStartTask: Task<Void, Never>? = nil
    @State private var hasStartedStream: Bool = false
    @State private var measuredPortraitStage: CGSize = .zero
    @State private var measuredLandscapeStage: CGSize = .zero
    @State private var resetZoomTick: Int = 0
    @State private var hudVisible: Bool = true
    @State private var showRunningAppsTray: Bool = false
    @State private var isLandscape: Bool = false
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

    private var hasAnyStickyModifier: Bool {
        stickyCtrl || stickyOpt || stickyShift || stickyCmd
    }

    private var activeRunningApp: MacRunningApp? {
        client.runningApps.first(where: { $0.active }) ?? client.runningApps.first
    }

    var body: some View {
        ZStack {
            Color(hex: "#05060a").ignoresSafeArea()

            if isLandscape {
                landscapeLayout
            } else {
                portraitLayout
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(isLandscape || !hudVisible)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            #if !targetEnvironment(macCatalyst)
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
            OrientationLock.shared.lockPortrait()
            #endif
        }
        .onChange(of: stream.activeDisplayID) { _, newID in
            if newID > 0 {
                client.setLockedPointerDisplay(newID)
            }
            if zoomScale > 1.01 {
                resetZoomTick += 1
                zoomScale = 1.0
            }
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
        }
        .onChange(of: isLandscape) { _, landscape in
            showRunningAppsTray = false
            // Only resize Virtual Display on genuine Portrait <-> Landscape flips (never on toolbar/keyboard height ticks!)
            guard stream.virtualDisplayRequested else { return }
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

    // MARK: - Zero-Obstruction Portrait & Landscape Layouts

    private var portraitLayout: some View {
        VStack(spacing: 0) {
            if hudVisible {
                portraitTopBezelBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            videoStageView

            if inlineKeyboardActive {
                inlineKeyboardDock
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if hudVisible {
                if showRunningAppsTray {
                    runningAppsStrip
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                portraitBottomBezelBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var landscapeLayout: some View {
        HStack(spacing: 0) {
            if hudVisible {
                landscapeLeftRail
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }

            VStack(spacing: 0) {
                videoStageView
                if inlineKeyboardActive {
                    inlineKeyboardDock
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if hudVisible {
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
                controlMode: controlMode,
                macResponderActive: macResponderShouldCapture,
                macKeyboardCaptureEnabled: macDirectInputActive,
                macPointerCaptureEnabled: macPointerInputActive,
                accent: UIColor(accentColor),
                resetZoomTick: resetZoomTick,
                onZoomChanged: { scale in
                    zoomScale = scale
                },
                onExitScreenShare: {
                    inlineKeyboardActive = false
                    dismiss()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            recordMeasuredStageSize(geo.size)
                        }
                        .onChange(of: geo.size) { _, newSize in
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
                inlineKeyboardActive = false
                dismiss()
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
                client.sendPointerClick("right")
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
        VStack(spacing: 12) {
            Button {
                Haptics.shared.tap()
                inlineKeyboardActive = false
                dismiss()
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

            // Active Mac App Switcher Menu on bottom-left rail
            Menu {
                Section("正在运行的 Mac 应用") {
                    ForEach(client.runningApps) { app in
                        Button {
                            Haptics.shared.tap()
                            Task { await client.activateRunningApp(app) }
                        } label: {
                            HStack {
                                Text(app.name)
                                if app.active {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                if stream.activeDisplayID > 0 && !client.runningApps.isEmpty {
                    Menu("移到当前显示的屏幕") {
                        ForEach(client.runningApps) { app in
                            Button("将「\(app.name)」移到此屏") {
                                Haptics.shared.click()
                                Task { await client.activateRunningApp(app, moveToDisplayID: stream.activeDisplayID) }
                            }
                        }
                    }
                }
                Button {
                    Task { await client.fetchRunningApps() }
                } label: {
                    Label("刷新应用列表", systemImage: "arrow.clockwise")
                }
            } label: {
                macAppIconView(activeRunningApp, size: 28)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(.vertical, 10)
        .frame(width: 48)
        .frame(maxHeight: .infinity)
        .background(Color(hex: "#080a10"))
        .overlay(alignment: .trailing) {
            Rectangle().fill(.white.opacity(0.08)).frame(width: 0.5)
        }
    }

    private var landscapeRightRail: some View {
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
                    client.sendPointerClick("right")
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
        .frame(maxHeight: .infinity)
        .background(Color(hex: "#080a10"))
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.08)).frame(width: 0.5)
        }
    }

    // MARK: - Shared Controls (Running Apps Strip, Clipboard, Display Switcher, More Menu, PiP Minimap)

    private var runningAppsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if client.runningApps.isEmpty {
                    Text("正在读取 Mac 运行中的应用…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                } else {
                    ForEach(client.runningApps) { app in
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
                            HStack(spacing: 6) {
                                macAppIconView(app, size: 22)
                                Text(app.name)
                                    .font(.caption.weight(app.active ? .bold : .medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                app.active ? accentColor.opacity(0.28) : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    app.active ? accentColor.opacity(0.8) : .white.opacity(0.12),
                                    lineWidth: 0.9
                                )
                            )
                        }
                        .contextMenu {
                            Button {
                                Task { await client.activateRunningApp(app) }
                            } label: {
                                Label("切换到「\(app.name)」", systemImage: "macwindow")
                            }
                            if stream.activeDisplayID > 0 {
                                Button {
                                    Task { await client.activateRunningApp(app, moveToDisplayID: stream.activeDisplayID) }
                                } label: {
                                    Label("移到当前屏幕", systemImage: "rectangle.portrait.and.arrow.right")
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(Color(hex: "#0d1018"))
        .overlay(alignment: .top) {
            Rectangle().fill(.white.opacity(0.10)).frame(height: 0.5)
        }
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
            virtualDisplay: virtualDisplayBetaDefault,
            virtualSize: initialVirtualSize
        )
    }

    private func recordMeasuredStageSize(_ size: CGSize) {
        guard size.width >= 180, size.height >= 180 else { return }
        // Ignore temporary height reductions while keyboard or running-apps strip is open
        guard !inlineKeyboardActive, !showRunningAppsTray, hudVisible else { return }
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
                Button {
                    Haptics.shared.click()
                    client.sendWindowLayout("restore-lounge", onDisplayID: stream.activeDisplayID)
                    client.showToast("已恢复电视端 Lounge 主屏")
                } label: {
                    Label("恢复电视端 Lounge", systemImage: "tv.fill")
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

            Button {
                Haptics.shared.click()
                client.sendWindowLayout("restore-lounge", onDisplayID: stream.activeDisplayID)
                client.showToast("已恢复电视端 Lounge 主屏")
            } label: {
                Label("恢复电视端 Lounge", systemImage: "tv.fill")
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

            #if !targetEnvironment(macCatalyst)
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
        case .p2p:
            return client.p2pPeerName.isEmpty
                ? client.activeTransport.detailText
                : "\(client.activeTransport.detailText) · \(client.p2pPeerName)"
        case .lanUDP, .lanWS, .tailscale, .ponte:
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

    private var inlineKeyboardDock: some View {
        VStack(spacing: 6) {
            // Row 1: Compact live input strip (see live Mac screen directly above!)
            HStack(spacing: 6) {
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
                        Text(hasAnyStickyModifier ? "已锁定修饰键，按下字母即发送快捷键" : "实时打字 / 拼音 / 点键盘麦克风语音输入")
                            .font(.caption)
                            .foregroundStyle(hasAnyStickyModifier ? Color(hex: "#ffd60a") : .white.opacity(0.45))
                            .padding(.horizontal, 10)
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
                        }
                    )
                    .opacity(0.02)
                }
                .frame(height: 36)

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
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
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

    private func inlineMiniButton(_ title: String, accent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent ? .black : .white)
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(
                    accent ? Color(hex: "#32d74b") : Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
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

    private func updateIsLandscapeFlag() {
        #if !targetEnvironment(macCatalyst)
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            isLandscape = scene.interfaceOrientation.isLandscape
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
    var controlMode: ScreenControlMode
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
        #if targetEnvironment(macCatalyst)
        view.updateMacInputState(
            responderActive: macResponderActive,
            keyboardPassthrough: macKeyboardCaptureEnabled,
            pointerPassthrough: macPointerCaptureEnabled
        )
        #endif
        return view
    }

    func updateUIView(_ uiView: ScreenZoomContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.updateVideoAspect(videoSize: stream.videoSize)
        uiView.updateGestureEnablement(controlMode: controlMode)
        #if targetEnvironment(macCatalyst)
        uiView.updateMacInputState(
            responderActive: macResponderActive,
            keyboardPassthrough: macKeyboardCaptureEnabled,
            pointerPassthrough: macPointerCaptureEnabled
        )
        #endif
        if context.coordinator.lastResetTick != resetZoomTick {
            context.coordinator.lastResetTick = resetZoomTick
            uiView.resetZoomAnimated()
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
        var parent: ScreenVideoCanvas
        weak var container: ScreenZoomContainerView?
        var lastResetTick: Int = 0
        private var lastReportedZoomScale: CGFloat = 1.0

        private var lastDirectDragSendTime: TimeInterval = 0
        private var directDragging: Bool = false
        private var directDragStartedOnMac: Bool = false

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
        private var didMacScroll: Bool = false
        #endif

        init(parent: ScreenVideoCanvas) {
            self.parent = parent
        }

        // MARK: UIScrollViewDelegate

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            container?.videoView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            container?.centerVideoInScrollView()
            container?.updateGestureEnablement(controlMode: parent.controlMode)
            reportZoomScaleIfChanged(scrollView.zoomScale)
        }

        private func reportZoomScaleIfChanged(_ scale: CGFloat) {
            let crossedResetThreshold = (scale > 1.05) != (lastReportedZoomScale > 1.05)
            guard crossedResetThreshold || abs(scale - lastReportedZoomScale) >= 0.05 else { return }
            lastReportedZoomScale = scale
            DispatchQueue.main.async { [weak self] in
                self?.parent.onZoomChanged(scale)
            }
        }

        // MARK: Coordinate Mapping (Video View -> Mac Quartz Point)

        func macPoint(fromVideoPoint pt: CGPoint) -> CGPoint? {
            guard let container else { return nil }
            let bounds = container.videoView.bounds
            guard bounds.width > 1, bounds.height > 1 else { return nil }
            let u = max(0.0, min(1.0, pt.x / bounds.width))
            let v = max(0.0, min(1.0, pt.y / bounds.height))
            let df = parent.stream.displayFrame
            let mx = df.origin.x + u * df.size.width
            let my = df.origin.y + v * df.size.height
            return CGPoint(x: mx, y: my)
        }

        private func macPoint(from gesture: UIGestureRecognizer) -> (mac: CGPoint, viewPt: CGPoint)? {
            guard let container else { return nil }
            let pt = gesture.location(in: container.videoView)
            guard let mac = macPoint(fromVideoPoint: pt) else { return nil }
            return (mac, pt)
        }

        #if targetEnvironment(macCatalyst)
        // MARK: Mac Catalyst Physical Mouse / Trackpad / Keyboard Handlers

        @objc func handleMacHover(_ g: UIHoverGestureRecognizer) {
            guard parent.macPointerCaptureEnabled else { return }
            guard !isMacPrimaryDragging else { return }
            guard g.state == .began || g.state == .changed else { return }
            let now = CACurrentMediaTime()
            guard now - lastMacHoverSendTime >= 0.008 else { return }
            guard let mapped = macPoint(from: g) else { return }
            lastMacHoverSendTime = now
            parent.client.sendPointerAbsHover(x: mapped.mac.x, y: mapped.mac.y)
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

        // Hide Mac A's local system cursor while hovering over Mac B's live video canvas so only
        // Mac B's authentic single cursor (with real resize arrows / I-beam / hand shapes) is visible!
        // Moving onto the top/bottom HUD toolbar or outside the window automatically restores Mac A's cursor.
        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
            if parent.macPointerCaptureEnabled {
                return .hidden()
            }
            return nil
        }
        #endif

        // MARK: Gesture Actions

        @objc func handleSingleTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended else { return }
            Haptics.shared.click()
            switch parent.controlMode {
            case .directTouch:
                guard let mapped = macPoint(from: g) else { return }
                container?.showTouchRipple(at: mapped.viewPt, color: parent.accent)
                parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "left")
            case .trackpad:
                parent.client.sendPointerClick("left")
            }
        }

        @objc func handleTwoFingerTap(_ g: UITapGestureRecognizer) {
            guard g.state == .ended else { return }
            Haptics.shared.rightClick()
            switch parent.controlMode {
            case .directTouch:
                guard let mapped = macPoint(from: g) else { return }
                container?.showTouchRipple(at: mapped.viewPt, color: .systemOrange)
                parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "right")
            case .trackpad:
                parent.client.sendPointerClick("right")
            }
        }

        @objc func handleLongPress(_ g: UILongPressGestureRecognizer) {
            guard g.state == .began else { return }
            Haptics.shared.rightClick()
            switch parent.controlMode {
            case .directTouch:
                guard let mapped = macPoint(from: g) else { return }
                container?.showTouchRipple(at: mapped.viewPt, color: .systemOrange)
                parent.client.sendPointerAbs(x: mapped.mac.x, y: mapped.mac.y, action: "right")
            case .trackpad:
                parent.client.sendPointerClick("right")
            }
        }

        func handleRawDirectDragStart(videoOrigin: CGPoint) {
            guard parent.controlMode == .directTouch else { return }
            guard let startMac = macPoint(fromVideoPoint: videoOrigin) else { return }
            directDragging = true
            directDragStartedOnMac = true
            lastDirectDragSendTime = CACurrentMediaTime()
            Haptics.shared.tick()
            parent.client.sendPointerAbs(x: startMac.x, y: startMac.y, action: "drag-start")
        }

        func handleRawDirectDragMove(videoPoint: CGPoint) {
            guard directDragging, directDragStartedOnMac, parent.controlMode == .directTouch else { return }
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
            guard hadStarted else { return }
            if let pt = videoPoint, let mac = macPoint(fromVideoPoint: pt) {
                parent.client.sendPointerAbs(x: mac.x, y: mac.y, action: "drag-end")
            } else {
                parent.client.sendPointerDragEnd()
            }
        }

        func cancelCompetingOneFingerGesturesForTwoFinger() {
            if directDragging {
                let hadStarted = directDragStartedOnMac
                directDragging = false
                directDragStartedOnMac = false
                if hadStarted {
                    parent.client.sendPointerDragEnd()
                }
            }
            container?.cancelOneFingerPanForTwoFinger()
        }

        func handleTwoFingerScrollBegan(midpointInContainer: CGPoint) {
            cancelCompetingOneFingerGesturesForTwoFinger()
            guard parent.controlMode == .directTouch, let container else { return }
            let ptInVideo = container.convert(midpointInContainer, to: container.videoView)
            if let mac = macPoint(fromVideoPoint: ptInVideo) {
                parent.client.sendPointerAbsHover(x: Double(mac.x), y: Double(mac.y))
            }
        }

        func handleTwoFingerPinchBegan(midpointInContainer: CGPoint) {
            cancelCompetingOneFingerGesturesForTwoFinger()
            guard let container else { return }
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

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            #if targetEnvironment(macCatalyst)
            if gestureRecognizer is UIHoverGestureRecognizer || otherGestureRecognizer is UIHoverGestureRecognizer {
                return true
            }
            #endif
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
        if window != nil && macResponderActive {
            ensureMacFirstResponder()
        }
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
        videoView.addGestureRecognizer(tap)
        singleTapGR = tap

        let twoTap = UITapGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleTwoFingerTap(_:)))
        twoTap.numberOfTapsRequired = 1
        twoTap.numberOfTouchesRequired = 2
        videoView.addGestureRecognizer(twoTap)
        twoFingerTapGR = twoTap

        let lp = UILongPressGestureRecognizer(target: target, action: #selector(ScreenVideoCanvas.Coordinator.handleLongPress(_:)))
        lp.minimumPressDuration = 0.38
        lp.allowableMovement = 14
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
            target?.parent.client.sendPointerMove(dx: dx, dy: dy)
        }
        rawTrackpad.onTap = { [weak target] in
            Haptics.shared.click()
            target?.parent.client.sendPointerClick("left")
        }
        rawTrackpad.onDragStart = { [weak target] in
            Haptics.shared.tick()
            target?.parent.client.sendPointerDragStart()
        }
        rawTrackpad.onDragEnd = { [weak target] in
            target?.parent.client.sendPointerDragEnd()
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
            directDragGR?.isEnabled = !zoomed
            rawTrackpadGR?.isEnabled = false
            twoFingerSmartGR?.isEnabled = true
            scrollView.panGestureRecognizer.isEnabled = zoomed
            scrollView.panGestureRecognizer.minimumNumberOfTouches = 1
            scrollView.panGestureRecognizer.maximumNumberOfTouches = 1
        case .trackpad:
            singleTapGR?.isEnabled = false
            directDragGR?.isEnabled = false
            rawTrackpadGR?.isEnabled = true
            twoFingerSmartGR?.isEnabled = true
            // Keep 2-finger scroll 100% dedicated to Mac scrolling even when zoomed in!
            scrollView.panGestureRecognizer.isEnabled = false
        }
        #endif
    }

    func resetZoomAnimated() {
        scrollView.setZoomScale(1.0, animated: true)
        centerVideoInScrollView()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollView.frame = bounds
        if bounds.size != lastLayoutSize {
            let orientationFlipped = lastLayoutSize.width > 1 && lastLayoutSize.height > 1
                && ((bounds.width > bounds.height) != (lastLayoutSize.width > lastLayoutSize.height))
            let hugeResize = abs(bounds.width - lastLayoutSize.width) > 80 || abs(bounds.height - lastLayoutSize.height) > 80
            lastLayoutSize = bounds.size
            // Never unexpectedly snap user's deliberate zoom back to 1.0x when toggling a small bar/toast!
            layoutVideoBaseFrame(resetZoom: orientationFlipped || hugeResize || scrollView.zoomScale <= 1.05)
        }
        CATransaction.commit()
    }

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
/// AND Apple-style double-tap-and-hold drag (for pixel-accurate window border resizing & dragging!).
final class RawScreenTrackpadGestureRecognizer: UIGestureRecognizer {
    var sensitivityProvider: (() -> Double)?
    var onMove: ((Double, Double) -> Void)?
    var onTap: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragEnd: (() -> Void)?

    private var activeTouch: UITouch?
    private var touchOrigin: CGPoint = .zero
    private var lastPoint: CGPoint = .zero
    private var lastTimestamp: TimeInterval = 0
    private var startWallTime: TimeInterval = 0
    private var lastTapEndTime: TimeInterval = 0
    private var moveUnlocked: Bool = false
    private var isDragging: Bool = false
    private var dragArmedFromTap: Bool = false
    private var smoothSpeed: Double = 0
    private let anchorThresholdPt: CGFloat = 2.2

    override func reset() {
        super.reset()
        activeTouch = nil
        moveUnlocked = false
        isDragging = false
        dragArmedFromTap = false
        smoothSpeed = 0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let total = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if total > 1 || activeTouch != nil {
            if isDragging {
                isDragging = false
                onDragEnd?()
            }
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
        lastTimestamp = t.timestamp
        startWallTime = now
        moveUnlocked = false
        isDragging = false
        dragArmedFromTap = (now - lastTapEndTime) < 0.28
        smoothSpeed = 0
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
            if !moveUnlocked {
                if hypot(pt.x - touchOrigin.x, pt.y - touchOrigin.y) < anchorThresholdPt {
                    lastPoint = pt
                    lastTimestamp = ts
                    continue
                }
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
        let now = CACurrentMediaTime()
        let elapsed = now - startWallTime
        let wasUnlocked = moveUnlocked
        let wasDragging = isDragging
        activeTouch = nil
        moveUnlocked = false
        isDragging = false
        dragArmedFromTap = false
        if wasDragging {
            onDragEnd?()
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
        let wasDragging = isDragging
        activeTouch = nil
        moveUnlocked = false
        isDragging = false
        dragArmedFromTap = false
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
#endif
