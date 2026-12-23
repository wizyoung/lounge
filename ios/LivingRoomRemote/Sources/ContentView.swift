import SwiftUI
import UIKit

enum ActiveSheet: Identifiable {
    case channels
    case connection
    case search
    case keyboard(TextTarget?)
    case textInput(TextTarget)
    case more
    case siteManager
    case unlockMac
    case wallpapers

    var id: String {
        switch self {
        case .channels: return "channels"
        case .connection: return "connection"
        case .search: return "search"
        case .keyboard(let t): return "keyboard-\(t?.id ?? "any")"
        case .textInput(let t): return "text-\(t.id)"
        case .more: return "more"
        case .siteManager: return "siteManager"
        case .unlockMac: return "unlockMac"
        case .wallpapers: return "wallpapers"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: ActiveSheet? = nil
    @State private var lastPromptedInputID: String = ""
    @State private var showVolumeHUD = false
    @State private var volumeHUDTask: Task<Void, Never>? = nil
    @State private var dragLocked = false
    @State private var mediaGestureMode = false
    @State private var activeScrub: TrackpadTwoFingerScrub = .none
    @State private var showScreenShare = false
    @State private var handoffAudioToScreen = false
    @StateObject private var audioOnlyStream = ScreenStreamClient()

    private var accentColor: Color {
        if let src = client.state.activeSource {
            return Color(hex: src.color)
        }
        return Color(hex: "#fb7299")
    }

    private var accentUIColor: UIColor {
        UIColor(accentColor)
    }

    private var isConfigured: Bool {
        !client.token.isEmpty && (!client.host.isEmpty || client.autoDirectTransport || client.usbConnected || client.p2pAvailable)
    }

    private var isPlaybackScreen: Bool {
        client.state.screen == "site" || client.state.screen == "external"
    }

    private var activeTabLabel: String {
        if client.state.hidden { return "已退到后台" }
        if client.state.screen == "external" {
            return "Chrome · \(client.state.activeSource?.name ?? "浏览器")"
        }
        if client.state.screen == "site" {
            return client.state.activeSource?.name ?? "播放中"
        }
        return "Lounge"
    }

    var body: some View {
        ZStack {
            // Deep obsidian tvOS ambient backdrop
            Color(hex: "#07080d")
                .ignoresSafeArea()

            RadialGradient(
                colors: [accentColor.opacity(0.22), .clear],
                center: .top,
                startRadius: 10,
                endRadius: 340
            )
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.45), value: client.state.activeSourceId)

            VStack(spacing: 10) {
                topBar

                if !isConfigured {
                    unconfiguredCard
                } else {
                    #if targetEnvironment(macCatalyst)
                    if client.selfLoopbackProtected {
                        selfLoopbackBanner
                    } else {
                        macRemoteControlBanner
                    }
                    #endif
                    if client.state.screenLocked == true {
                        lockScreenBanner
                    } else if audioOnlyStream.audioEnabled {
                        privateAudioBanner
                    } else if client.state.hidden && !client.state.isHeadlessMode {
                        wakeBanner
                    } else if !client.state.pointerReady && !client.interaction.pointerReady {
                        accessibilityBanner
                    }

                    trackpadArea
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    VStack(spacing: 8) {
                        mediaRow
                        navRow
                        systemRow
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 12)
            .ignoresSafeArea(.keyboard)

            // Floating Volume HUD
            if showVolumeHUD {
                VStack {
                    HStack(spacing: 10) {
                        Image(systemName: client.state.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(client.state.muted ? .red : .white)
                        Text(client.state.muted ? "已静音" : "音量 \(client.state.volume)%")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        ProgressView(value: Double(client.state.muted ? 0 : client.state.volume), total: 100)
                            .tint(accentColor)
                            .frame(width: 90)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                    .padding(.top, 56)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .allowsHitTesting(false)
            }

            // Floating Toast
            if let toast = client.toast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.84), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                        .padding(.bottom, 76)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(item: $sheet) { active in
            switch active {
            case .channels:
                ChannelsSheet(onOpenManager: {
                    sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        sheet = .siteManager
                    }
                })
                .environmentObject(client)
            case .connection:
                ConnectionSheet()
                    .environmentObject(client)
            case .search:
                SearchSheet()
                    .environmentObject(client)
            case .keyboard(let target):
                RemoteKeyboardSheet(initialTarget: target, onOpenSiteSearch: {
                    sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        sheet = .search
                    }
                })
                .environmentObject(client)
            case .textInput(let target):
                TextInputSheet(target: target)
                    .environmentObject(client)
            case .more:
                MoreSheet(onOpenConnection: {
                    sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        sheet = .connection
                    }
                }, onOpenManager: {
                    sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        sheet = .siteManager
                    }
                }, onOpenUnlock: {
                    sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        sheet = .unlockMac
                    }
                }, onOpenScreenShare: {
                    sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        openScreenShare()
                    }
                }, onOpenWallpapers: {
                    sheet = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        sheet = .wallpapers
                    }
                }, isPhoneAudioActive: audioOnlyStream.audioEnabled, onTogglePhoneAudio: {
                    toggleStandalonePhoneAudio()
                })
                .environmentObject(client)
            case .siteManager:
                SiteManagerSheet()
                    .environmentObject(client)
            case .unlockMac:
                UnlockMacSheet()
                    .environmentObject(client)
            case .wallpapers:
                WallpaperPickerSheet()
                    .environmentObject(client)
            }
        }
        .fullScreenCover(isPresented: $showScreenShare, onDismiss: {
            handoffAudioToScreen = false
            #if !targetEnvironment(macCatalyst)
            OrientationLock.shared.ensurePortraitAfterCoverDismiss()
            #endif
        }) {
            ScreenShareView(initialAudioEnabled: handoffAudioToScreen)
                .environmentObject(client)
        }
        .onChange(of: client.interaction.input) { _, newInput in
            if let input = newInput, input.id != lastPromptedInputID {
                lastPromptedInputID = input.id
                // Only auto-open inside Living Room's built-in video site (avoid jarring popups
                // while casually clicking around macOS desktop/Chrome — the green 键盘 button lights up instead!).
                if sheet == nil && !input.id.hasPrefix("sys:") {
                    Haptics.shared.tap()
                    sheet = .keyboard(input)
                }
            } else if newInput == nil {
                lastPromptedInputID = ""
            }
        }
        .onChange(of: client.state.inVideoFullscreen) { _, isFS in
            // Auto-engage 2-finger Volume/Seek when video enters fullscreen; auto-exit when leaving
            withAnimation(.easeInOut(duration: 0.2)) {
                mediaGestureMode = isFS
            }
        }
        .onChange(of: client.state.screen) { _, newScreen in
            if newScreen == "home" {
                withAnimation(.easeInOut(duration: 0.2)) {
                    mediaGestureMode = false
                }
            }
        }
        .onChange(of: client.state.activeSourceId) { _, _ in
            if !client.state.inVideoFullscreen {
                withAnimation(.easeInOut(duration: 0.2)) {
                    mediaGestureMode = false
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                client.handleForegroundResume()
            } else if phase == .background {
                client.handleBackgroundTransition()
            }
        }
        .onChange(of: client.activeRouteKey) { _, _ in
            if audioOnlyStream.audioEnabled {
                let targetHost = client.activeHost.isEmpty ? client.host : client.activeHost
                let targetPort = client.activePort > 0 ? client.activePort : client.tcpPort
                audioOnlyStream.switchTransport(host: targetHost, port: targetPort)
            }
        }
        .onChange(of: client.activeProfileID) { _, _ in
            if audioOnlyStream.audioEnabled {
                audioOnlyStream.stop()
            }
        }
        .onAppear {
            mediaGestureMode = client.state.inVideoFullscreen
            if !isConfigured {
                sheet = .connection
            }
        }
        #if targetEnvironment(macCatalyst)
        .background {
            // Single Esc on Mac Catalyst main screen cleanly exits active modes/sheets/loopback override
            Button("") {
                handleMacMainEscape()
            }
            .keyboardShortcut(.escape, modifiers: [])
            .opacity(0.001)
            .allowsHitTesting(false)
        }
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private func handleMacMainEscape() {
        if sheet != nil {
            sheet = nil
            return
        }
        if dragLocked {
            dragLocked = false
            client.sendPointerDragEnd()
            client.showToast("已退出拖拽模式")
            return
        }
        if mediaGestureMode {
            withAnimation(.easeInOut(duration: 0.18)) {
                mediaGestureMode = false
            }
            return
        }
        if client.allowSelfLoopbackOverride {
            client.allowSelfLoopbackOverride = false
            client.showToast("已恢复本机自环防鬼畜保护")
            return
        }
        if audioOnlyStream.audioEnabled {
            audioOnlyStream.stop()
            client.showToast("已停止音频投送")
        }
    }
    #endif

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            // Compact TV / active site logo switcher (icon-only so it never truncates or crowds the device pill)
            Button {
                Haptics.shared.tap()
                sheet = .channels
            } label: {
                HStack(spacing: 5) {
                    if isPlaybackScreen, !client.state.hidden, let src = client.state.activeSource {
                        SiteLogoBadge(source: src, size: 20)
                    } else {
                        Image(systemName: client.state.hidden ? "desktopcomputer" : "tv.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(accentColor)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
            }
            .accessibilityLabel("切换频道")

            Spacer(minLength: 4)

            if !client.profiles.isEmpty {
                Menu {
                    Section("当前设备：\(client.activeDeviceDisplayName) · \(statusBadgeText)") {
                        ForEach(client.profiles) { profile in
                            Button {
                                if profile.id != client.activeProfileID {
                                    client.switchProfile(profile)
                                } else if client.isManuallyDisconnected {
                                    client.resumeConnection()
                                }
                            } label: {
                                if profile.id == client.activeProfileID {
                                    Label(
                                        "\(profile.displayName)（\(client.isManuallyDisconnected ? "已断开" : (client.connected ? "当前已连" : "重连中"))）",
                                        systemImage: client.isManuallyDisconnected ? "wifi.slash" : "checkmark"
                                    )
                                } else {
                                    Label(profile.displayName, systemImage: "laptopcomputer")
                                }
                            }
                        }
                    }

                    Divider()

                    if !client.availableRouteOptions.isEmpty || client.isRouteManuallyPinned {
                        Menu {
                            Button {
                                Haptics.shared.tap()
                                client.selectAutoRoute()
                            } label: {
                                Text(client.manualRouteSelection == nil ? "自动优选 · 当前" : "自动优选")
                                Text(client.manualRouteSelection == nil
                                    ? (client.connected ? "当前：\(client.activeTransport.badgeText)" : "按默认优先级自动选择")
                                    : "恢复默认优先级（USB > 局域网 > AWDL > Tailscale > Ponte）")
                                Image(systemName: client.manualRouteSelection == nil ? "checkmark" : "sparkles")
                            }

                            Divider()

                            ForEach(client.availableRouteOptions) { opt in
                                let isPinnedThis = client.manualRouteSelection == opt.selection
                                Button {
                                    Haptics.shared.click()
                                    client.selectManualRoute(opt.selection)
                                } label: {
                                    Text(isPinnedThis
                                        ? "\(opt.title) · 已锁定"
                                        : (opt.isCurrentlyActive && client.manualRouteSelection == nil ? "\(opt.title) · 当前" : opt.title))
                                    Text(opt.subtitle)
                                    Image(systemName: isPinnedThis ? "pin.fill" : opt.systemImage)
                                }
                            }
                        } label: {
                            Label(
                                client.isRouteManuallyPinned
                                    ? "连接方式：\(client.manualRouteDisplayLabel)（手动）"
                                    : "连接方式：\(client.connected ? client.activeTransport.badgeText : "自动优选")",
                                systemImage: client.isRouteManuallyPinned ? "pin.fill" : "arrow.triangle.branch"
                            )
                        }

                        Divider()
                    }

                    if client.isManuallyDisconnected {
                        Button {
                            client.resumeConnection()
                        } label: {
                            Label("重新连接「\(client.activeDeviceDisplayName)」", systemImage: "bolt.fill")
                        }
                    } else {
                        Button(role: .destructive) {
                            if audioOnlyStream.audioEnabled {
                                audioOnlyStream.stop()
                            }
                            client.pauseConnection()
                        } label: {
                            Label("暂时断开「\(client.activeDeviceDisplayName)」", systemImage: "wifi.slash")
                        }
                    }

                    Divider()

                    Button {
                        sheet = .connection
                    } label: {
                        Label("管理设备", systemImage: "gearshape")
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 0.5) {
                            Text(client.activeDeviceDisplayName)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(client.isManuallyDisconnected ? 0.55 : 1.0))
                                .lineLimit(1)
                            HStack(spacing: 3) {
                                if client.isRouteManuallyPinned && !client.isManuallyDisconnected {
                                    Image(systemName: client.isSearchingManualAWDL ? "magnifyingglass" : "pin.fill")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                Text(statusBadgeText)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(statusBadgeAccentColor)
                        }
                        .frame(maxWidth: 122, alignment: .leading)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                }
            } else {
                Button {
                    Haptics.shared.tap()
                    sheet = .connection
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                        Text(statusBadgeText)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(statusTextColor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.07), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.10), lineWidth: 1))
                }
            }

            if isConfigured {
                Button {
                    Haptics.shared.click()
                    toggleStandalonePhoneAudio()
                } label: {
                    Image(systemName: audioOnlyStream.audioEnabled ? "headphones" : "headphones")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(audioOnlyStream.audioEnabled ? .black : .white)
                        .frame(width: 34, height: 34)
                        .background(
                            audioOnlyStream.audioEnabled ? Color(hex: "#32d74b") : Color.white.opacity(0.08),
                            in: Circle()
                        )
                        .overlay(
                            Circle().strokeBorder(
                                audioOnlyStream.audioEnabled ? Color(hex: "#32d74b") : .white.opacity(0.12),
                                lineWidth: 1
                            )
                        )
                }
                .accessibilityLabel("电脑声音投到手机")

                Button {
                    Haptics.shared.click()
                    openScreenShare()
                } label: {
                    Image(systemName: "macwindow")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.08), in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                }
                .accessibilityLabel("屏幕共享")
            }

            Button {
                Haptics.shared.tap()
                sheet = .more
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.08), in: Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1))
            }
        }
    }

    private var statusDotColor: Color {
        if client.isManuallyDisconnected {
            return Color.white.opacity(0.35)
        }
        switch client.activeTransport {
        case .usb, .lanUDP:
            return Color(hex: "#32d74b")
        case .p2pUDP:
            return Color(hex: "#64d2ff")
        case .p2pWS:
            return Color(hex: "#0a84ff")
        case .tailscale, .tunnel:
            return Color(hex: "#38bdf8")
        case .lanWS:
            return Color(hex: "#0a84ff")
        case .ponte:
            return Color(hex: "#bf5af2")
        case .offline:
            return Color(hex: "#ff9f0a")
        }
    }

    private var statusBadgeAccentColor: Color {
        if client.isManuallyDisconnected {
            return Color.white.opacity(0.45)
        }
        if client.isSearchingManualAWDL {
            return Color(hex: "#64d2ff").opacity(0.95)
        }
        switch client.activeTransport {
        case .usb, .lanUDP, .lanWS:
            return Color.white.opacity(0.62)
        case .p2pUDP:
            return Color(hex: "#64d2ff").opacity(0.92)
        case .p2pWS:
            return Color(hex: "#64d2ff").opacity(0.75)
        case .tailscale, .tunnel:
            return Color(hex: "#38bdf8").opacity(0.95)
        case .ponte:
            return Color(hex: "#d896ff").opacity(0.95)
        case .offline:
            return Color(hex: "#ffd60a").opacity(0.9)
        }
    }

    private var statusBadgeText: String {
        if client.isManuallyDisconnected {
            return "已断开"
        }
        if client.isSearchingManualAWDL {
            return "搜索 AWDL…"
        }
        if client.activeTransport == .offline {
            return isConfigured ? "重连中" : "未配对"
        }
        return client.activeTransport.badgeText
    }

    private var statusTextColor: Color {
        if client.connected { return .white.opacity(0.88) }
        return Color(hex: "#ffd60a")
    }

    // MARK: - Banners & Empty State

    private var unconfiguredCard: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "tv.and.mediabox")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(accentColor)
            Text("连接 Lounge")
                .font(.title2.weight(.bold))
            Text("支持局域网 Bonjour 自动发现、扫码直连，或通过 Surge Ponte（如 your-mac.sgponte:47831）远程连接。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Button {
                Haptics.shared.click()
                sheet = .connection
            } label: {
                #if targetEnvironment(macCatalyst)
                Label("配置或粘贴配对链接", systemImage: "laptopcomputer.and.iphone")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                #else
                Label("扫码或配置连接", systemImage: "qrcode.viewfinder")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                #endif
            }
            .padding(.horizontal, 24)
            Spacer()
        }
    }

    #if targetEnvironment(macCatalyst)
    private var selfLoopbackBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "shield.lefthalf.filled.trianglebadge.exclamationmark")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color(hex: "#ff9f0a"))
            VStack(alignment: .leading, spacing: 2) {
                Text("本机自环保护已开启 · 当前连接的是本机（\(client.activeDeviceDisplayName)）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("为防止鼠标/触控板同机回授导致光标鬼畜，已自动暂停指针直控；切换到另一台 Mac 即可正常实体键鼠远控。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("切换 Mac") {
                sheet = .connection
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(Color(hex: "#ff9f0a"), in: Capsule())

            Button("仅预览画面") {
                openScreenShare()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.12), in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(Color(hex: "#ff9f0a").opacity(0.14), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(hex: "#ff9f0a").opacity(0.36), lineWidth: 1)
        )
    }

    private var macRemoteControlBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color(hex: "#32d74b"))
            VStack(alignment: .leading, spacing: 2) {
                Text("Mac 远控 · \(client.activeDeviceDisplayName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text("支持实体键盘直通、实体鼠标/触控板直控与 60fps H.265 音画同步（控屏时双击 Esc 或 ⌃⌥Esc 退出）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if client.isSelfLoopback && client.allowSelfLoopbackOverride {
                Button("恢复防鬼畜保护") {
                    client.allowSelfLoopbackOverride = false
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(hex: "#ff9f0a"))
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Color(hex: "#ff9f0a").opacity(0.16), in: Capsule())
            }
            Button {
                openScreenShare()
            } label: {
                Label("进入控屏（实体键鼠）", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Color(hex: "#32d74b"), in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(Color(hex: "#32d74b").opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color(hex: "#32d74b").opacity(0.32), lineWidth: 1)
        )
    }
    #endif

    private var lockScreenBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill")
                .foregroundStyle(Color(hex: "#32d74b"))
            Text("\(client.activeDeviceDisplayName) 已锁屏")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white)
            Spacer()
            Button {
                Haptics.shared.click()
                sheet = .unlockMac
            } label: {
                HStack(spacing: 5) {
                    #if targetEnvironment(macCatalyst)
                    Image(systemName: "touchid")
                        .font(.caption.weight(.bold))
                    Text("密码 / 触控 ID 解锁")
                        .font(.footnote.weight(.semibold))
                    #else
                    Image(systemName: "faceid")
                        .font(.caption.weight(.bold))
                    Text("面容 ID 解锁")
                        .font(.footnote.weight(.semibold))
                    #endif
                }
                .foregroundStyle(.black)
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(Color(hex: "#32d74b"), in: Capsule())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(hex: "#32d74b").opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(hex: "#32d74b").opacity(0.32), lineWidth: 1)
        )
    }

    private var privateAudioBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "headphones")
                .foregroundStyle(Color(hex: "#32d74b"))
            VStack(alignment: .leading, spacing: 1) {
                Text("手机发声中 · 电脑已静音")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                if case .connecting = audioOnlyStream.status {
                    Text("正在建立低延迟音频流…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if case .reconnecting = audioOnlyStream.status {
                    Text("音频重连中…")
                        .font(.caption2)
                        .foregroundStyle(Color(hex: "#ffd60a"))
                } else if case .permissionDenied = audioOnlyStream.status {
                    Text("请在 Mac 授予录屏与系统录音权限")
                        .font(.caption2)
                        .foregroundStyle(Color(hex: "#ff9f0a"))
                }
            }
            Spacer()
            Button("切回电脑") {
                Haptics.shared.tap()
                audioOnlyStream.stop()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(hex: "#32d74b"), in: Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(hex: "#32d74b").opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(hex: "#32d74b").opacity(0.32), lineWidth: 1)
        )
    }

    private func toggleStandalonePhoneAudio() {
        if audioOnlyStream.audioEnabled {
            audioOnlyStream.stop()
            client.showToast("已恢复电脑扬声器发声")
        } else {
            let targetHost = client.activeHost.isEmpty ? client.host : client.activeHost
            let targetPort = client.activePort > 0 ? client.activePort : client.tcpPort
            audioOnlyStream.start(
                host: targetHost,
                port: targetPort,
                token: client.token,
                isPonte: client.activeTransport == .ponte,
                displayID: Int(client.state.displayId),
                audio: true,
                audioOnly: true
            )
            client.showToast("电脑声音已投到手机（电脑静音）")
        }
    }

    private func openScreenShare() {
        if audioOnlyStream.audioEnabled {
            handoffAudioToScreen = true
            audioOnlyStream.stop()
        } else {
            handoffAudioToScreen = false
        }
        showScreenShare = true
    }

    private var wakeBanner: some View {
        HStack {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(Color(hex: "#32d74b"))
            Text("Mac 桌面遥控中 · 电视在后台")
                .font(.footnote.weight(.medium))
            Spacer()
            Button("唤起电视") {
                Haptics.shared.click()
                client.sendCommand(RemoteCommand(kind: "wake"))
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.white, in: Capsule())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color(hex: "#ff9f0a"))
            Text("请在 Mac 上授予辅助功能权限以控制指针")
                .font(.caption)
                .lineLimit(1)
            Spacer()
            Button("打开设置") {
                Haptics.shared.tap()
                client.sendCommand(RemoteCommand(kind: "pointer-settings"))
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(hex: "#ff9f0a"), in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(hex: "#ff9f0a").opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 120Hz Native Trackpad Hero

    private var trackpadArea: some View {
        ZStack {
            // Subtle dot grid + glass surface
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.075), Color.white.opacity(0.03)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            DotGridBackground()
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))

            VStack {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if !client.state.currentTitle.isEmpty && isPlaybackScreen {
                        Text(client.state.currentTitle)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 108)
                .padding(.top, 15)

                Spacer()
                HStack(spacing: 12) {
                    if dragLocked {
                        Label("拖拽中（拖动缩放/移动，松手放下）", systemImage: "hand.pinch.fill")
                            .foregroundStyle(Color(hex: "#ff9f0a"))
                    } else if mediaGestureMode {
                        Label("双指上下音量 · 左右进度 (±3分)", systemImage: "film.fill")
                            .foregroundStyle(accentColor.opacity(0.88))
                    } else {
                        #if targetEnvironment(macCatalyst)
                        Label("轻滑移动光标 · 单击左键", systemImage: "cursorarrow.motionlines")
                            .foregroundStyle(.white.opacity(0.32))
                        Label("双指滚屏 / 右键", systemImage: "hand.draw")
                            .foregroundStyle(.white.opacity(0.32))
                        Label("按住直接拖拽", systemImage: "hand.pinch")
                            .foregroundStyle(.white.opacity(0.32))
                        #else
                        Label("单指移动/长按拖拽", systemImage: "hand.point.up.left")
                            .foregroundStyle(.white.opacity(0.28))
                        Label("双指滚屏/缩放/右键", systemImage: "hand.draw")
                            .foregroundStyle(.white.opacity(0.28))
                        Label("三指切桌面", systemImage: "rectangle.3.group")
                            .foregroundStyle(.white.opacity(0.28))
                        #endif
                    }
                }
                .font(.caption2)
                .padding(.bottom, 12)
            }
            .allowsHitTesting(false)

            NativeTrackpadView(
                accent: dragLocked ? UIColor.systemOrange : accentUIColor,
                enabled: client.connected && !client.selfLoopbackProtected,
                mediaGestureMode: mediaGestureMode,
                currentVolume: client.state.volume,
                sensitivity: client.trackpadSensitivity,
                onMove: { dx, dy in
                    client.sendPointerMove(dx: dx, dy: dy)
                },
                onScroll: { dx, dy in
                    client.sendPointerScroll(dx: dx, dy: dy)
                },
                onScrollEnd: {
                    client.sendPointerScrollEnd()
                },
                onDragStart: {
                    dragLocked = true
                    client.sendPointerDragStart()
                },
                onDragEnd: {
                    dragLocked = false
                    client.sendPointerDragEnd()
                },
                onClick: { btn in
                    if dragLocked {
                        dragLocked = false
                        client.sendPointerDragEnd()
                    } else {
                        client.sendPointerClick(btn)
                    }
                },
                onVolumeScrub: { targetVol in
                    client.state.volume = targetVol
                    client.state.muted = false
                    client.sendVolumeScrub(targetVol)
                },
                onSeekScrub: { delta, mode in
                    client.sendSeekScrub(delta: delta, mode: mode)
                },
                onDockSwipe: { offset, axis, phase in
                    client.sendDockSwipe(offset: offset, axis: axis, phase: phase)
                },
                onPinchZoom: { delta, phase in
                    client.sendPinchZoom(delta: delta, phase: phase)
                },
                onScrubStateChange: { scrub in
                    withAnimation(.easeOut(duration: 0.12)) {
                        activeScrub = scrub
                    }
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))

            // On-trackpad live Volume / Seek preview overlay while 2-finger scrubbing
            if activeScrub != .none {
                trackpadScrubOverlay
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    .allowsHitTesting(false)
            }

            #if targetEnvironment(macCatalyst)
            if client.selfLoopbackProtected {
                VStack(spacing: 12) {
                    Image(systemName: "cursorarrow.slash")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Color(hex: "#ff9f0a"))
                    Text("本机触控板回授已拦截")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("你在同一台 Mac 上连接了自己，因此已屏蔽虚拟触控板以防光标鬼畜。\n下方主页/切台/音量按钮仍可直接控制；添加另一台 Mac 后即可全功能远控。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    HStack(spacing: 10) {
                        Button("添加 / 切换其他 Mac") {
                            sheet = .connection
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.white, in: Capsule())

                        Button("临时允许本机控制") {
                            client.allowSelfLoopbackOverride = true
                            client.showToast("已临时放开本机控制（按 Esc 可随时恢复保护）")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.10), in: Capsule())
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            }
            #endif

            // Top corner pills on trackpad:
            //   Left:  1-tap Warp Cursor to Other Screen (TV <-> Mac Built-in) / Center Cursor
            //   Right: 2-finger mode toggle (Scroll vs Media Volume/Seek)
            VStack {
                HStack(spacing: 8) {
                    Button {
                        Haptics.shared.click()
                        client.sendPointerWarpDisplay()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: client.state.displays.count > 1 ? "display.2" : "scope")
                                .font(.system(size: 10, weight: .semibold))
                            Text(client.state.displays.count > 1 ? "切屏找鼠标" : "鼠标居中")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.78))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.9))
                    }
                    .disabled(!client.connected)
                    .opacity(client.connected ? 1 : 0.4)
                    .padding(.top, 10)
                    .padding(.leading, 10)

                    Spacer()

                    Button {
                        Haptics.shared.tap()
                        withAnimation(.easeInOut(duration: 0.18)) {
                            mediaGestureMode.toggle()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: mediaGestureMode ? "film.fill" : "hand.draw")
                                .font(.system(size: 10, weight: .semibold))
                            Text(mediaGestureMode ? "观影手势" : "滚屏模式")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(mediaGestureMode ? .white : .white.opacity(0.62))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            mediaGestureMode ? accentColor.opacity(0.36) : Color.white.opacity(0.08),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                mediaGestureMode ? accentColor.opacity(0.75) : .white.opacity(0.12),
                                lineWidth: 0.9
                            )
                        )
                    }
                    .padding(.top, 10)
                    .padding(.trailing, 10)
                }
                Spacer()
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.22), .white.opacity(0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
    }

    // MARK: - Clean 3-Row Control Dock

    private var mediaRow: some View {
        HStack(spacing: 8) {
            compactPill(icon: "gobackward.10", title: "-10s", disabled: !client.connected) {
                Haptics.shared.tap()
                client.sendCommand(RemoteCommand(kind: "seek", value: "-10"))
            }

            // Hero single-line Play/Pause pill — generous width, never wraps to 2 lines!
            Button {
                Haptics.shared.click()
                client.sendCommand(RemoteCommand(kind: "play"))
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "playpause.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Text("播放 / 暂停")
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(
                    client.connected ? accentColor.opacity(0.34) : Color.white.opacity(0.06),
                    in: RoundedRectangle(cornerRadius: 15, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .strokeBorder(client.connected ? accentColor.opacity(0.60) : .white.opacity(0.08), lineWidth: 1)
                )
            }
            .disabled(!client.connected)
            .opacity(client.connected ? 1 : 0.45)

            compactPill(icon: "goforward.10", title: "+10s", disabled: !client.connected) {
                Haptics.shared.tap()
                client.sendCommand(RemoteCommand(kind: "seek", value: "10"))
            }

            compactPill(icon: "arrow.up.left.and.arrow.down.right", title: "全屏", disabled: !client.connected) {
                Haptics.shared.tap()
                if client.state.screen == "external" {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        mediaGestureMode.toggle()
                    }
                }
                client.sendCommand(RemoteCommand(kind: "video-fullscreen"))
            }
        }
    }

    private var navRow: some View {
        HStack(spacing: 8) {
            horizontalDockPill(icon: "chevron.backward", title: "返回") {
                Haptics.shared.tap()
                client.sendCommand(RemoteCommand(kind: "back"))
            }

            horizontalDockPill(icon: "arrow.clockwise", title: "刷新") {
                Haptics.shared.tap()
                client.sendCommand(RemoteCommand(kind: "reload"))
            }

            horizontalDockPill(icon: "escape", title: "Esc") {
                Haptics.shared.tap()
                if client.state.screen == "site" && client.state.inVideoFullscreen {
                    client.sendCommand(RemoteCommand(kind: "exit-fullscreen"))
                } else {
                    client.sendKey("escape")
                }
            }

            if client.state.isHeadlessMode {
                horizontalDockPill(icon: "magnifyingglass", title: "聚焦") {
                    Haptics.shared.click()
                    client.sendKey("cmd+space")
                }
            } else {
                horizontalDockPill(icon: "house.fill", title: "主页") {
                    Haptics.shared.click()
                    client.sendCommand(RemoteCommand(kind: "home"))
                }
            }
        }
    }

    private var systemRow: some View {
        let hasInput = client.interaction.input != nil
        let isMuted = client.state.muted
        let isHidden = client.state.hidden
        let closableTabID: String? = {
            if isPlaybackScreen {
                return client.state.activeSourceId.isEmpty ? client.state.openTabs.first?.sourceId : client.state.activeSourceId
            }
            return client.state.openTabs.first?.sourceId
        }()

        return HStack(spacing: 8) {
            horizontalDockPill(
                icon: "keyboard",
                title: hasInput ? "输入中" : "键盘",
                tintBg: hasInput ? Color(hex: "#32d74b") : nil,
                tintFg: hasInput ? .black : nil,
                tintBorder: hasInput ? Color(hex: "#32d74b") : nil
            ) {
                Haptics.shared.tap()
                sheet = .keyboard(client.interaction.input)
            }

            horizontalDockPill(
                icon: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                title: isMuted ? "已静音" : "音量 \(client.state.volume)%",
                tintBg: isMuted ? Color(hex: "#ff3b5c").opacity(0.24) : nil,
                tintFg: isMuted ? Color(hex: "#ff8c9b") : nil,
                tintBorder: isMuted ? Color(hex: "#ff3b5c").opacity(0.45) : nil
            ) {
                Haptics.shared.tap()
                triggerVolumeHUD()
                client.sendCommand(RemoteCommand(kind: "volume-mute"))
            }

            if let targetID = closableTabID {
                horizontalDockPill(
                    icon: "xmark.circle.fill",
                    title: isPlaybackScreen ? "关闭页" : "关后台",
                    tintBg: Color(hex: "#ff3b5c").opacity(0.18),
                    tintFg: Color(hex: "#ff8c9b"),
                    tintBorder: Color(hex: "#ff3b5c").opacity(0.38)
                ) {
                    Haptics.shared.rightClick()
                    client.sendCommand(RemoteCommand(kind: "close-tab", value: targetID))
                    client.showToast(isPlaybackScreen ? "已关闭当前页面并返回主页" : "已关闭后台播放页面")
                }
            }

            if client.state.isHeadlessMode {
                horizontalDockPill(
                    icon: "macwindow.on.rectangle",
                    title: "控屏",
                    tintBg: Color(hex: "#5e9eff").opacity(0.22),
                    tintFg: Color(hex: "#9cc2ff"),
                    tintBorder: Color(hex: "#5e9eff").opacity(0.42)
                ) {
                    Haptics.shared.click()
                    openScreenShare()
                }
            } else {
                horizontalDockPill(
                    icon: isHidden ? "tv.fill" : "rectangle.compress.vertical",
                    title: isHidden ? "唤起" : "后台"
                ) {
                    Haptics.shared.tap()
                    client.sendCommand(RemoteCommand(kind: isHidden ? "wake" : "hide"))
                }
            }
        }
    }

    private func compactPill(icon: String, title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.white.opacity(0.92))
            .frame(width: 56, height: 50)
            .background(Color.white.opacity(0.085), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
            )
        }
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1)
    }

    private func horizontalDockPill(
        icon: String,
        title: String,
        tintBg: Color? = nil,
        tintFg: Color? = nil,
        tintBorder: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .foregroundStyle(tintFg ?? .white.opacity(0.90))
            .frame(maxWidth: .infinity)
            .frame(height: 42)
            .background(tintBg ?? Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(tintBorder ?? .white.opacity(0.09), lineWidth: 0.8)
            )
        }
    }

    private func triggerVolumeHUD() {
        withAnimation(.easeOut(duration: 0.16)) {
            showVolumeHUD = true
        }
        volumeHUDTask?.cancel()
        volumeHUDTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeIn(duration: 0.22)) {
                        showVolumeHUD = false
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var trackpadScrubOverlay: some View {
        switch activeScrub {
        case .volume(let pct):
            HStack(spacing: 12) {
                Image(systemName: pct == 0 ? "speaker.slash.fill" : (pct < 35 ? "speaker.wave.1.fill" : (pct < 70 ? "speaker.wave.2.fill" : "speaker.wave.3.fill")))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule()
                            .fill(LinearGradient(colors: [accentColor, Color(hex: "#818cf8")], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(4, geo.size.width * CGFloat(pct) / 100.0))
                    }
                }
                .frame(width: 136, height: 5)
                Text("\(pct)%")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .frame(width: 42, alignment: .trailing)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 16, y: 6)

        case .seek(let delta):
            let rounded = Int(round(delta))
            let dur = client.state.videoDuration ?? 0
            let cur = client.state.videoCurrentTime ?? 0
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: rounded == 0 ? "minus.circle" : (rounded > 0 ? "forward.fill" : "backward.fill"))
                        .foregroundStyle(rounded == 0 ? Color.white.opacity(0.55) : (rounded > 0 ? accentColor : Color(hex: "#60a5fa")))
                    Text(formatSeekDelta(delta))
                        .font(.title3.weight(.bold).monospacedDigit())
                        .foregroundStyle(rounded == 0 ? Color.white.opacity(0.55) : Color.white)
                    Spacer()
                    if dur > 1 && client.state.screen == "site" {
                        let target = max(0, min(dur, cur + delta))
                        Text("\(formatClock(target)) / \(formatClock(dur))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                    } else {
                        Text(rounded == 0 ? "松手取消" : "松手跳转")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.68))
                    }
                }
                GeometryReader { geo in
                    let w = geo.size.width
                    let mid = w / 2.0
                    let frac = CGFloat(max(-1.0, min(1.0, delta / 180.0)))
                    let targetX = mid + frac * (mid - 4)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16)).frame(height: 4.5)
                        Rectangle().fill(Color.white.opacity(0.45)).frame(width: 2, height: 9).offset(x: mid - 1)
                        Capsule()
                            .fill(rounded < 0 ? Color(hex: "#60a5fa") : accentColor)
                            .frame(width: max(3, abs(targetX - mid)), height: 4.5)
                            .offset(x: min(mid, targetX))
                        Circle()
                            .fill(.white)
                            .frame(width: 10, height: 10)
                            .shadow(radius: 3)
                            .offset(x: targetX - 5)
                    }
                    .frame(height: 10)
                }
                .frame(height: 10)
                HStack {
                    Text("-3:00")
                    Spacer()
                    Text("0")
                    Spacer()
                    Text("+3:00")
                }
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.42))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(width: 268)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 18, y: 8)

        case .pinch(let scale):
            let pct = Int(round(scale * 100.0))
            let zoomingIn = scale >= 1.0
            HStack(spacing: 10) {
                Image(systemName: zoomingIn ? "plus.magnifyingglass" : "minus.magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                Text(zoomingIn ? "放大 \(pct)%" : "缩小 \(pct)%")
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 16, y: 6)

        case .space(let offset):
            let toRight = offset >= 0
            let progress = min(1.0, abs(offset) / 0.55)
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: toRight ? "arrow.right.square.fill" : "arrow.left.square.fill")
                        .foregroundStyle(accentColor)
                    Text(abs(offset) < 0.14 ? "三指切换桌面" : (toRight ? "切换到右侧桌面" : "切换到左侧桌面"))
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                }
                GeometryReader { geo in
                    let w = geo.size.width
                    let mid = w / 2.0
                    let frac = CGFloat(max(-1.0, min(1.0, offset / 0.65)))
                    let targetX = mid + frac * (mid - 4)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.16)).frame(height: 5)
                        Rectangle().fill(Color.white.opacity(0.45)).frame(width: 2, height: 9).offset(x: mid - 1)
                        Capsule()
                            .fill(accentColor)
                            .frame(width: max(4, abs(targetX - mid)), height: 5)
                            .offset(x: min(mid, targetX))
                    }
                    .frame(height: 9)
                }
                .frame(width: 170, height: 9)
                Text(progress >= 0.30 ? "松手切换" : "继续滑动")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 16, y: 6)

        case .mission(let offset):
            let up = offset >= 0
            HStack(spacing: 10) {
                Image(systemName: up ? "rectangle.3.group.fill" : "macwindow.on.rectangle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                Text(up ? "调度中心（所有桌面）" : "应用窗口概览")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 16, y: 6)

        case .none:
            EmptyView()
        }
    }

    private func formatSeekDelta(_ delta: Double) -> String {
        let r = Int(round(delta))
        if r == 0 { return "0s" }
        let sign = r > 0 ? "+" : "-"
        let a = abs(r)
        if a < 60 { return "\(sign)\(a)s" }
        return String(format: "%@%d:%02d", sign, a / 60, a % 60)
    }

    private func formatClock(_ secs: Double) -> String {
        let total = max(0, Int(round(secs)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}

private struct DotGridBackground: View {
    var body: some View {
        Canvas { ctx, size in
            let spacing: CGFloat = 22
            let dotSize: CGFloat = 2.0
            let color = Color.white.opacity(0.065)
            var y: CGFloat = spacing
            while y < size.height {
                var x: CGFloat = spacing
                while x < size.width {
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: x - dotSize / 2, y: y - dotSize / 2, width: dotSize, height: dotSize)),
                        with: .color(color)
                    )
                    x += spacing
                }
                y += spacing
            }
        }
        .allowsHitTesting(false)
    }
}
