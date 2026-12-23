import SwiftUI

// MARK: - Channels & Background Tabs Sheet

struct ChannelsSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    var onOpenManager: () -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !client.state.openTabs.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("正在运行 / 后台标签")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)

                            ForEach(client.state.openTabs) { tab in
                                let isCurrentTab = client.state.activeSourceId == tab.sourceId &&
                                    (client.state.screen == "site" || client.state.screen == "external")
                                let accent = Color(hex: tab.color)

                                HStack(spacing: 12) {
                                    Button {
                                        Haptics.shared.click()
                                        client.sendCommand(RemoteCommand(kind: "open", value: tab.sourceId))
                                        dismiss()
                                    } label: {
                                        HStack(spacing: 11) {
                                            SiteLogoBadge(tab: tab, size: 38)
                                                .shadow(color: accent.opacity(isCurrentTab ? 0.45 : 0.18), radius: 6, y: 2)
                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 6) {
                                                    Text(tab.name)
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundStyle(.white)
                                                        .lineLimit(1)
                                                    if isCurrentTab {
                                                        Circle()
                                                            .fill(Color(hex: "#32d74b"))
                                                            .frame(width: 6, height: 6)
                                                    }
                                                }
                                                Text(tab.title.isEmpty ? tab.url : tab.title)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer(minLength: 4)
                                        }
                                        .contentShape(Rectangle())
                                    }

                                    // Thumb-friendly close button (66×38pt)
                                    Button {
                                        Haptics.shared.rightClick()
                                        client.sendCommand(RemoteCommand(kind: "close-tab", value: tab.sourceId))
                                    } label: {
                                        Text("关闭")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color(hex: "#ff8c9b"))
                                            .frame(width: 66, height: 38)
                                            .background(Color(hex: "#ff3b5c").opacity(0.18), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                    .strokeBorder(Color(hex: "#ff3b5c").opacity(0.35), lineWidth: 1)
                                            )
                                    }
                                }
                                .padding(11)
                                .background(
                                    isCurrentTab ? accent.opacity(0.15) : Color.white.opacity(0.065),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(isCurrentTab ? accent.opacity(0.55) : .white.opacity(0.10), lineWidth: 1)
                                )
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("全部视频入口")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                Haptics.shared.tap()
                                onOpenManager()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "slider.horizontal.3")
                                        .font(.caption2.weight(.bold))
                                    Text("编辑 / 排序")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.white.opacity(0.10), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 4)

                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(client.state.sources) { src in
                                let isActive = client.state.activeSourceId == src.id && (client.state.screen == "site" || client.state.screen == "external")
                                let brandColor = Color(hex: src.color)

                                Button {
                                    Haptics.shared.click()
                                    client.sendCommand(RemoteCommand(kind: "open", value: src.id))
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 8) {
                                        HStack(alignment: .top) {
                                            SiteLogoBadge(source: src, size: 38)
                                                .shadow(color: brandColor.opacity(0.32), radius: 7, y: 3)
                                            Spacer()
                                            VStack(alignment: .trailing, spacing: 4) {
                                                if isActive {
                                                    HStack(spacing: 3) {
                                                        Circle()
                                                            .fill(Color(hex: "#32d74b"))
                                                            .frame(width: 5, height: 5)
                                                        Text("当前")
                                                            .font(.system(size: 10, weight: .bold))
                                                            .foregroundStyle(Color(hex: "#32d74b"))
                                                    }
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color(hex: "#32d74b").opacity(0.16), in: Capsule())
                                                }
                                                if src.openInChrome == true {
                                                    Text("Chrome")
                                                        .font(.system(size: 10, weight: .semibold))
                                                        .foregroundStyle(.white.opacity(0.78))
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(.white.opacity(0.12), in: Capsule())
                                                }
                                            }
                                        }
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(src.name)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            Text(src.description.isEmpty ? src.url : src.description)
                                                .font(.caption2)
                                                .foregroundStyle(.white.opacity(0.55))
                                                .lineLimit(1)
                                        }
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        LinearGradient(
                                            colors: [
                                                brandColor.opacity(isActive ? 0.30 : 0.14),
                                                Color.white.opacity(isActive ? 0.08 : 0.045),
                                            ],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        in: RoundedRectangle(cornerRadius: 17, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 17, style: .continuous)
                                            .strokeBorder(isActive ? brandColor.opacity(0.78) : .white.opacity(0.10), lineWidth: isActive ? 1.2 : 0.9)
                                    )
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(Color(hex: "#0a0b12").ignoresSafeArea())
            .navigationTitle("切换入口")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Connection, Multi-Mac Profiles & Preferences Sheet (Modern Dark Obsidian UI)

struct ConnectionSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss

    @AppStorage("lr.screenShareVirtualDisplayBeta") private var virtualDisplayBetaEnabled: Bool = false

    @State private var editingProfileID: String? = nil
    @State private var isAddingNew: Bool = false
    @State private var showEditor: Bool = false
    @State private var showAdvancedOptions: Bool = false
    @State private var nameInput: String = ""
    @State private var hostInputs: [String] = []
    @State private var newHostDraft: String = ""
    @State private var tcpPortInput: String = "47831"
    @State private var udpPortInput: String = "47832"
    @State private var tokenInput: String = ""
    @State private var preferUDP: Bool = true
    @State private var autoDirect: Bool = true
    @State private var showScanner = false
    @State private var pendingDeleteProfile: SavedMacProfile? = nil

    private var formHeaderText: String {
        if isAddingNew || client.profiles.isEmpty {
            return "添加新 Mac"
        }
        return "编辑设备配置"
    }

    private var effectiveHostList: [String] {
        var raw = hostInputs
        let draft = newHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !draft.isEmpty {
            raw.append(draft)
        }
        return SavedMacProfile.normalizeHostList(raw)
    }

    private var statusTint: Color {
        if client.isManuallyDisconnected { return .white.opacity(0.45) }
        if client.connected { return Color(hex: "#30d158") }
        return Color(hex: "#ff9f0a")
    }

    private var smoothModeTitle: String {
        switch client.state.pointerSmooth ?? "auto" {
        case "off": return "关闭 · 1:1"
        case "on": return "始终开启"
        default: return "自动"
        }
    }

    var body: some View {
        ZStack {
            Color(hex: "#0b0d14")
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    sheetHeader
                    liveStatusCard
                    if !client.profiles.isEmpty {
                        devicesSection
                    }
                    pairingActionsRow
                    if !client.discovered.isEmpty {
                        bonjourSection
                    }
                    if showEditor || isAddingNew || client.profiles.isEmpty {
                        editorCard
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    advancedPreferencesSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 32)
            }

            if let toast = client.toast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.88), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
                        .padding(.bottom, 24)
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }
        }
        .preferredColorScheme(.dark)
        .presentationDragIndicator(.visible)
        .onAppear {
            if let cur = client.activeProfile {
                loadProfileIntoForm(cur)
                showEditor = false
            } else {
                isAddingNew = true
                showEditor = true
                editingProfileID = nil
                nameInput = ""
                hostInputs = client.configuredHosts
                newHostDraft = ""
                tcpPortInput = String(client.tcpPort)
                udpPortInput = String(client.udpPort)
                tokenInput = client.token
                preferUDP = client.preferUDP
                autoDirect = client.autoDirectTransport
            }
            client.startBonjourDiscovery()
        }
        .confirmationDialog(
            "确定移除「\(pendingDeleteProfile?.displayName ?? "")」吗？",
            isPresented: Binding(
                get: { pendingDeleteProfile != nil },
                set: { if !$0 { pendingDeleteProfile = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("移除此 Mac", role: .destructive) {
                if let target = pendingDeleteProfile {
                    let wasEditing = editingProfileID == target.id
                    client.deleteProfile(id: target.id)
                    if wasEditing {
                        if let next = client.activeProfile {
                            loadProfileIntoForm(next)
                        } else {
                            beginAddingNew()
                        }
                    }
                }
                pendingDeleteProfile = nil
            }
            Button("取消", role: .cancel) { pendingDeleteProfile = nil }
        }
        #if !targetEnvironment(macCatalyst)
        .sheet(isPresented: $showScanner) {
            QRScannerSheet { code in
                if client.applyPairingURL(code, addAsNew: isAddingNew) {
                    if let cur = client.activeProfile {
                        loadProfileIntoForm(cur)
                    }
                    dismiss()
                } else {
                    client.showToast("无法识别此二维码")
                    Haptics.shared.error()
                }
            }
        }
        #endif
    }

    // MARK: - Modern Header

    private var sheetHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text("设备与设置")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusTint)
                        .frame(width: 6, height: 6)
                    if client.isRouteManuallyPinned && !client.isManuallyDisconnected {
                        Image(systemName: client.isSearchingManualAWDL ? "magnifyingglass" : "pin.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(statusTint)
                    }
                    Text(headerStatusLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            Spacer()
            Button {
                Haptics.shared.tap()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.11), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.top, 4)
    }

    // MARK: - Live Connection Status Card

    @ViewBuilder
    private var liveStatusCard: some View {
        if client.isManuallyDisconnected {
            glassCard {
                HStack(spacing: 12) {
                    Image(systemName: "wifi.slash")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.10), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已断开「\(client.activeDeviceDisplayName)」")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("点击右侧按钮随时恢复连接")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    Spacer()
                    Button("重连") {
                        Haptics.shared.click()
                        client.resumeConnection()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(hex: "#30d158"), in: Capsule())
                }
            }
        } else if client.connected {
            glassCard(tint: Color(hex: "#30d158").opacity(0.08), border: Color(hex: "#30d158").opacity(0.26)) {
                VStack(spacing: 10) {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color(hex: "#30d158"))
                            .frame(width: 36, height: 36)
                            .background(Color(hex: "#30d158").opacity(0.16), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(client.activeDeviceDisplayName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(connectedStatusSummary)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        Button("断开") {
                            Haptics.shared.tap()
                            client.pauseConnection()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(hex: "#ff6961"))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color(hex: "#ff453a").opacity(0.16), in: Capsule())
                    }

                    if !client.availableRouteOptions.isEmpty || client.isRouteManuallyPinned {
                        Divider().overlay(Color.white.opacity(0.08))
                        routeSwitcherRow
                    }

                    if client.clamshellKeepaliveActive {
                        Divider().overlay(Color.white.opacity(0.08))
                        HStack(spacing: 8) {
                            Image(systemName: "laptopcomputer")
                                .font(.caption)
                                .foregroundStyle(Color(hex: "#64d2ff"))
                            Text("合盖防重锁保活中（零画面流量）")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.7))
                            Spacer()
                            Button("释放") {
                                Haptics.shared.tap()
                                client.releaseClamshellKeepalive()
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color(hex: "#64d2ff"))
                        }
                    }
                }
            }
        } else if let err = client.lastError {
            glassCard(tint: Color(hex: "#ff9f0a").opacity(0.10), border: Color(hex: "#ff9f0a").opacity(0.32)) {
                VStack(spacing: 10) {
                    HStack(spacing: 11) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(Color(hex: "#ff9f0a"))
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.88))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("停止") {
                            Haptics.shared.tap()
                            client.pauseConnection()
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(hex: "#ff9f0a"))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(hex: "#ff9f0a").opacity(0.16), in: Capsule())
                    }

                    if !client.availableRouteOptions.isEmpty || client.isRouteManuallyPinned {
                        Divider().overlay(Color.white.opacity(0.08))
                        routeSwitcherRow
                    }
                }
            }
        } else if !client.token.isEmpty && (!client.availableRouteOptions.isEmpty || client.isRouteManuallyPinned) {
            glassCard {
                routeSwitcherRow
            }
        }
    }

    private var headerStatusLabel: String {
        if client.isManuallyDisconnected { return "已手动断开" }
        if client.isSearchingManualAWDL { return "正在搜索 AWDL 隔空…" }
        guard client.connected else { return "未连接" }
        return client.isRouteManuallyPinned
            ? "\(client.activeTransport.badgeText) · 手动"
            : client.activeTransport.badgeText
    }

    private var routeModeAccent: Color {
        if client.isSearchingManualAWDL {
            return Color(hex: "#64d2ff")
        }
        if let pinned = client.manualRouteSelection {
            switch pinned {
            case .usb, .lan: return Color(hex: "#30d158")
            case .awdl: return Color(hex: "#64d2ff")
            case .tailscale: return Color(hex: "#38bdf8")
            case .ponte: return Color(hex: "#d896ff")
            }
        }
        switch client.activeTransport {
        case .usb, .lanUDP, .lanWS: return Color(hex: "#30d158")
        case .p2pUDP, .p2pWS: return Color(hex: "#64d2ff")
        case .tailscale, .tunnel: return Color(hex: "#38bdf8")
        case .ponte: return Color(hex: "#d896ff")
        case .offline: return Color(hex: "#ff9f0a")
        }
    }

    private var routeMenuButtonTitle: String {
        if client.isSearchingManualAWDL {
            return "搜索 AWDL…"
        }
        if client.isRouteManuallyPinned {
            return client.manualRouteDisplayLabel
        }
        return client.connected ? "自动 · \(client.activeTransport.badgeText)" : "自动优选"
    }

    private var routeSwitcherRow: some View {
        HStack(spacing: 8) {
            Image(systemName: client.isRouteManuallyPinned ? "pin.fill" : "arrow.triangle.branch")
                .font(.caption)
                .foregroundStyle(routeModeAccent)
            VStack(alignment: .leading, spacing: 1) {
                Text("连接方式")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.86))
                Text(client.isSearchingManualAWDL
                     ? "正在搜索附近 AWDL，未找到将恢复自动"
                     : (client.isRouteManuallyPinned
                        ? "临时锁定 · 断开或切设备自动恢复"
                        : "自动优选 · 可临时手动切换"))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Menu {
                Button {
                    Haptics.shared.tap()
                    client.selectAutoRoute()
                } label: {
                    Text(client.manualRouteSelection == nil ? "自动优选 · 当前" : "自动优选")
                    Text(client.manualRouteSelection == nil
                         ? (client.connected ? "当前：\(client.activeTransport.badgeText)" : "按默认优先级自动选择")
                         : "恢复默认优先级")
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
                HStack(spacing: 4) {
                    if client.isRouteManuallyPinned {
                        Image(systemName: client.isSearchingManualAWDL ? "magnifyingglass" : "pin.fill")
                            .font(.system(size: 9, weight: .bold))
                    }
                    Text(routeMenuButtonTitle)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .opacity(0.75)
                }
                .foregroundStyle(routeModeAccent)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(routeModeAccent.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(routeModeAccent.opacity(0.28), lineWidth: 0.75))
            }
        }
    }

    // MARK: - Saved Mac Devices List

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("我的 Mac 设备")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.48))
                    .padding(.leading, 4)
                Spacer()
                Button {
                    Haptics.shared.tap()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        beginAddingNew()
                        showEditor = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 10, weight: .bold))
                        Text("添加 Mac")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(Color(hex: "#30d158"))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color(hex: "#30d158").opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 0) {
                ForEach(Array(client.profiles.enumerated()), id: \.element.id) { idx, profile in
                    let isCurrent = profile.id == client.activeProfileID
                    let isEditingThis = showEditor && !isAddingNew && editingProfileID == profile.id
                    HStack(spacing: 12) {
                        Button {
                            Haptics.shared.click()
                            if !isCurrent {
                                client.switchProfile(profile)
                            } else if client.isManuallyDisconnected {
                                client.resumeConnection()
                            }
                            loadProfileIntoForm(profile)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                ZStack(alignment: .bottomTrailing) {
                                    Image(systemName: "laptopcomputer")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(isCurrent ? Color(hex: "#30d158") : .white.opacity(0.7))
                                        .frame(width: 38, height: 38)
                                        .background(
                                            isCurrent ? Color(hex: "#30d158").opacity(0.16) : Color.white.opacity(0.08),
                                            in: Circle()
                                        )
                                    if isCurrent && client.connected {
                                        Circle()
                                            .fill(Color(hex: "#30d158"))
                                            .frame(width: 9, height: 9)
                                            .overlay(Circle().strokeBorder(Color(hex: "#0b0d14"), lineWidth: 1.5))
                                    }
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(profile.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        if isCurrent {
                                            let badgeLabel: String = {
                                                if client.isManuallyDisconnected { return "已断开" }
                                                if client.isSearchingManualAWDL { return "搜索 AWDL…" }
                                                guard client.connected else { return "当前" }
                                                return client.isRouteManuallyPinned
                                                    ? "\(client.activeTransport.badgeText) · 手动"
                                                    : client.activeTransport.badgeText
                                            }()
                                            let badgeTint: Color = client.isManuallyDisconnected
                                                ? .white.opacity(0.48)
                                                : (client.connected ? Color(hex: "#30d158") : Color(hex: "#ff9f0a"))
                                            Text(badgeLabel)
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(badgeTint)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(badgeTint.opacity(0.16), in: Capsule())
                                        }
                                    }
                                    Text(profile.subtitle)
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.5))
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            Haptics.shared.tap()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                                if isEditingThis {
                                    showEditor = false
                                } else {
                                    loadProfileIntoForm(profile)
                                    showEditor = true
                                }
                            }
                        } label: {
                            Image(systemName: isEditingThis ? "chevron.up" : "slider.horizontal.3")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(isEditingThis ? .black : .white.opacity(0.75))
                                .frame(width: 30, height: 30)
                                .background(
                                    isEditingThis ? Color.white : Color.white.opacity(0.09),
                                    in: Circle()
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("编辑 \(profile.displayName)")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .contextMenu {
                        if !isCurrent {
                            Button {
                                client.switchProfile(profile)
                                dismiss()
                            } label: {
                                Label("切换到此 Mac", systemImage: "arrow.left.arrow.right")
                            }
                        }
                        Button {
                            withAnimation {
                                loadProfileIntoForm(profile)
                                showEditor = true
                            }
                        } label: {
                            Label("编辑配置", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            pendingDeleteProfile = profile
                        } label: {
                            Label("移除设备", systemImage: "trash")
                        }
                    }

                    if idx < client.profiles.count - 1 {
                        Divider()
                            .overlay(Color.white.opacity(0.08))
                            .padding(.leading, 64)
                    }
                }
            }
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
            )
        }
    }

    // MARK: - Quick Pairing Strip

    private var pairingActionsRow: some View {
        HStack(spacing: 11) {
            #if !targetEnvironment(macCatalyst)
            Button {
                Haptics.shared.click()
                showScanner = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(hex: "#5e9eff"))
                        .frame(width: 34, height: 34)
                        .background(Color(hex: "#5e9eff").opacity(0.16), in: Circle())
                    VStack(alignment: .leading, spacing: 1) {
                        Text("扫码配对")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("自动填入令牌")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
            #endif

            Button {
                Haptics.shared.tap()
                pastePairingURL()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(hex: "#30d158"))
                        .frame(width: 34, height: 34)
                        .background(Color(hex: "#30d158").opacity(0.16), in: Circle())
                    VStack(alignment: .leading, spacing: 1) {
                        Text("粘贴配对链接")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("剪贴板一键填入")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Bonjour Discovered Macs

    private var bonjourSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("局域网发现的 Mac")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.48))
                .padding(.leading, 4)

            VStack(spacing: 0) {
                ForEach(Array(client.discovered.enumerated()), id: \.element.id) { idx, mac in
                    Button {
                        Haptics.shared.tap()
                        client.resolveDiscovered(mac) { ipStr, portInt in
                            appendAddress(ipStr)
                            tcpPortInput = String(portInt)
                            if nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingNew {
                                nameInput = mac.name
                            }
                            withAnimation { showEditor = true }
                            Haptics.shared.success()
                        }
                    } label: {
                        HStack(spacing: 11) {
                            Image(systemName: "bonjour")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(hex: "#30d158"))
                                .frame(width: 28)
                            Text(mac.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Spacer()
                            Text("填入地址")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color(hex: "#30d158"))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color(hex: "#30d158").opacity(0.14), in: Capsule())
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < client.discovered.count - 1 {
                        Divider().overlay(Color.white.opacity(0.08)).padding(.leading, 52)
                    }
                }
            }
            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
            )
        }
    }

    // MARK: - Sleek Device Profile Editor Card

    private var editorCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(formHeaderText)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                if !isAddingNew, let editID = editingProfileID,
                   let prof = client.profiles.first(where: { $0.id == editID }),
                   client.profiles.count > 1 {
                    Button {
                        pendingDeleteProfile = prof
                    } label: {
                        Text("移除")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(hex: "#ff6961"))
                    }
                    .buttonStyle(.plain)
                } else if isAddingNew && !client.profiles.isEmpty {
                    Button("取消") {
                        withAnimation {
                            if let cur = client.activeProfile ?? client.profiles.first {
                                loadProfileIntoForm(cur)
                            }
                            showEditor = false
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .buttonStyle(.plain)
                }
            }

            VStack(spacing: 10) {
                modernField(label: "设备名称", placeholder: "例如 客厅 MacBook（留空自动获取）", text: $nameInput)
                modernField(label: "访问令牌", placeholder: "扫码获取或从 Mac 配置复制", text: $tokenInput, monospace: true)

                HStack(spacing: 10) {
                    modernField(label: "TCP 端口", placeholder: "47831", text: $tcpPortInput, keyboard: .numberPad, monospace: true)
                    modernField(label: "UDP 端口", placeholder: "47832", text: $udpPortInput, keyboard: .numberPad, monospace: true)
                }
            }

            // Addresses Chips + Add Row
            VStack(alignment: .leading, spacing: 8) {
                Text("连接地址（可留空仅用 AWDL / USB）")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.5))

                if !hostInputs.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(Array(hostInputs.enumerated()), id: \.offset) { idx, addr in
                            let isLiveAddr = !isAddingNew
                                && editingProfileID == client.activeProfileID
                                && client.connected
                                && !client.activeHost.isEmpty
                                && RemoteClient.splitHostPort(addr, defaultPort: client.tcpPort).host.lowercased() == client.activeHost.lowercased()
                            let tag = RemoteClient.addressKindTag(for: addr)
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(isLiveAddr ? Color(hex: "#30d158") : Color.white.opacity(0.22))
                                    .frame(width: 6, height: 6)
                                Text(addr)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.white.opacity(0.92))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(tag)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.6))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                                Button {
                                    Haptics.shared.tap()
                                    hostInputs.remove(at: idx)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.35))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }

                HStack(spacing: 8) {
                    TextField("输入 IP / 域名（如 192.168.x.x、your-mac.sgponte）", text: $newHostDraft)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.white)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.done)
                        .onSubmit { commitDraftHost() }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                        )

                    Button {
                        Haptics.shared.tap()
                        commitDraftHost()
                    } label: {
                        Text("添加")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 10)
                            .background(
                                newHostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? Color.white.opacity(0.25) : Color.white,
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(newHostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Text("支持多地址自动优选：USB > 局域网 > AWDL 隔空 > Tailscale > Surge Ponte。")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.42))
            }

            VStack(spacing: 0) {
                Toggle(isOn: $autoDirect) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("自动优选直连")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        Text("USB 有线 / AWDL 隔空零配置直连")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.48))
                    }
                }
                .tint(Color(hex: "#30d158"))
                .padding(.vertical, 8)

                Divider().overlay(Color.white.opacity(0.08))

                Toggle(isOn: $preferUDP) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("UDP 120Hz 极速指针")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        Text("低延迟二进制触控板通道，不通自动回落 TCP")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.48))
                    }
                }
                .tint(Color(hex: "#30d158"))
                .padding(.vertical, 8)
            }

            let canSave = (!effectiveHostList.isEmpty || autoDirect)
                && !tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button {
                Haptics.shared.click()
                saveAndConnect()
            } label: {
                Text(isAddingNew ? "添加并连接此 Mac" : "保存并连接")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(canSave ? .black : .white.opacity(0.4))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(
                        canSave ? Color.white : Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
        }
        .padding(16)
        .background(Color.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
        )
    }

    // MARK: - Discreet Advanced & Experimental Preferences (Pointer Smooth + ROI + Virtual Display Beta)

    private var advancedPreferencesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Haptics.shared.tap()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    showAdvancedOptions.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.55))
                    Text("触控与投屏高级选项")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.55))
                    Spacer()
                    Text(smoothModeTitle)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.4))
                    Image(systemName: showAdvancedOptions ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.4))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                )
            }
            .buttonStyle(.plain)

            if showAdvancedOptions {
                VStack(spacing: 0) {
                    // 1) Smart Adaptive Pointer Smoothing (auto / off / on)
                    HStack(spacing: 12) {
                        Image(systemName: "cursorarrow.motionlines")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color(hex: "#64d2ff"))
                            .frame(width: 30, height: 30)
                            .background(Color(hex: "#64d2ff").opacity(0.14), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text("指针平滑")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Text("默认自动：局域网 0 延迟 1:1，弱网聚包时平滑")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.48))
                        }
                        Spacer(minLength: 4)
                        Menu {
                            Button {
                                Haptics.shared.tap()
                                client.setPointerSmoothMode("auto")
                            } label: {
                                Label("自动（推荐）", systemImage: (client.state.pointerSmooth ?? "auto") == "auto" ? "checkmark" : "")
                            }
                            Button {
                                Haptics.shared.tap()
                                client.setPointerSmoothMode("off")
                            } label: {
                                Label("关闭（原生 1:1）", systemImage: client.state.pointerSmooth == "off" ? "checkmark" : "")
                            }
                            Button {
                                Haptics.shared.tap()
                                client.setPointerSmoothMode("on")
                            } label: {
                                Label("始终开启", systemImage: client.state.pointerSmooth == "on" ? "checkmark" : "")
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(smoothModeTitle)
                                    .font(.caption.weight(.semibold))
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .foregroundStyle(.white.opacity(0.88))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.10), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)

                    Divider().overlay(Color.white.opacity(0.08)).padding(.leading, 56)

                    // 2) Dynamic Virtual Display (Beta)
                    HStack(spacing: 12) {
                        Image(systemName: "rectangle.portrait.on.rectangle.portrait.angled")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color(hex: "#bf5af2"))
                            .frame(width: 30, height: 30)
                            .background(Color(hex: "#bf5af2").opacity(0.16), in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("手机专属虚拟屏")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text("BETA")
                                    .font(.system(size: 9, weight: .black))
                                    .tracking(0.5)
                                    .foregroundStyle(Color(hex: "#d8b4fe"))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(hex: "#bf5af2").opacity(0.22), in: Capsule())
                                    .overlay(Capsule().strokeBorder(Color(hex: "#bf5af2").opacity(0.45), lineWidth: 0.6))
                            }
                            Text("按手机比例在 Mac 创建独立 HiDPI 屏，竖屏满屏无黑边，断开自动回收")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.48))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: $virtualDisplayBetaEnabled)
                            .labelsHidden()
                            .tint(Color(hex: "#bf5af2"))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Helper Builders

    private func glassCard<Content: View>(
        tint: Color = Color.white.opacity(0.07),
        border: Color = Color.white.opacity(0.09),
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .padding(14)
            .background(tint, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.75)
            )
    }

    private func modernField(
        label: String,
        placeholder: String,
        text: Binding<String>,
        keyboard: UIKeyboardType = .default,
        monospace: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.5))
            TextField(placeholder, text: text)
                .font(monospace ? .footnote.monospaced() : .subheadline)
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                )
        }
    }

    private func loadProfileIntoForm(_ profile: SavedMacProfile) {
        isAddingNew = false
        editingProfileID = profile.id
        nameInput = profile.name
        hostInputs = profile.allHosts
        newHostDraft = ""
        tcpPortInput = String(profile.tcpPort)
        udpPortInput = String(profile.udpPort)
        tokenInput = profile.token
        preferUDP = profile.preferUDP
        autoDirect = profile.autoDirectTransport
    }

    private func beginAddingNew() {
        isAddingNew = true
        editingProfileID = nil
        nameInput = ""
        hostInputs = []
        newHostDraft = ""
        tcpPortInput = "47831"
        udpPortInput = "47832"
        tokenInput = ""
        preferUDP = true
        autoDirect = true
    }

    private func appendAddress(_ raw: String) {
        let cleaned = SavedMacProfile.normalizeHostList([raw])
        guard let first = cleaned.first else { return }
        hostInputs = SavedMacProfile.normalizeHostList(hostInputs + [first])
    }

    private func commitDraftHost() {
        let trimmed = newHostDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pieces = trimmed.components(separatedBy: CharacterSet(charactersIn: ",，\n "))
        hostInputs = SavedMacProfile.normalizeHostList(hostInputs + pieces)
        newHostDraft = ""
    }

    private func pastePairingURL() {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            client.showToast("剪贴板为空")
            Haptics.shared.error()
            return
        }
        if let url = URL(string: raw), let h = url.host, !h.isEmpty {
            appendAddress(h)
            tcpPortInput = String(url.port ?? 47831)
            udpPortInput = "47832"
            if let frag = url.fragment, !frag.isEmpty {
                tokenInput = frag
                if client.applyPairingURL(raw, addAsNew: isAddingNew) {
                    dismiss()
                    return
                }
            }
            withAnimation { showEditor = true }
            client.showToast("已添加地址到列表")
            Haptics.shared.success()
        } else {
            client.showToast("未识别到有效的配对链接")
            Haptics.shared.error()
        }
    }

    private var connectedStatusSummary: String {
        let shownHost = client.activeHost.isEmpty ? client.host : client.activeHost
        let shownPort = client.activePort > 0 ? client.activePort : client.tcpPort
        let base: String
        switch client.activeTransport {
        case .usb:
            base = client.activeTransport.detailText
        case .p2pUDP:
            base = client.p2pPeerName.isEmpty
                ? client.activeTransport.detailText
                : "隔空直连（AWDL UDP）· \(client.p2pPeerName)"
        case .p2pWS:
            base = client.p2pPeerName.isEmpty
                ? client.activeTransport.detailText
                : "隔空直连（AWDL WS）· \(client.p2pPeerName)"
        case .lanUDP, .lanWS, .tailscale, .tunnel, .ponte:
            base = "\(shownHost):\(shownPort) · \(client.activeTransport.detailText)"
        case .offline:
            return "重连中"
        }
        return (client.isRouteManuallyPinned && !client.isSearchingManualAWDL) ? "\(base) · 手动锁定" : base
    }

    private func saveAndConnect() {
        commitDraftHost()
        let normalized = effectiveHostList
        guard !normalized.isEmpty || autoDirect else { return }

        let defaultTCP = Int(tcpPortInput) ?? 47831
        let firstParsed: (host: String, port: Int)
        if let firstRaw = normalized.first {
            firstParsed = RemoteClient.splitHostPort(firstRaw, defaultPort: defaultTCP)
        } else {
            firstParsed = ("", defaultTCP)
        }
        let parsedTCP = firstParsed.port > 0 ? firstParsed.port : defaultTCP
        let parsedUDP = Int(udpPortInput) ?? 47832
        let cleanToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)

        let extra = Array(normalized.dropFirst())
        client.upsertProfile(
            id: isAddingNew ? nil : editingProfileID,
            name: nameInput,
            host: firstParsed.host,
            extraHosts: extra.isEmpty ? nil : extra,
            tcpPort: parsedTCP,
            udpPort: parsedUDP,
            token: cleanToken,
            preferUDP: preferUDP,
            autoDirectTransport: autoDirect,
            activate: true
        )
        dismiss()
    }
}

// MARK: - Search Sheet

struct SearchSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                TextField("搜索电影、剧集、UP主...", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.search)
                    .focused($focused)
                    .onSubmit { submit() }

                Button {
                    submit()
                } label: {
                    Text("在 \(client.state.activeSource?.name ?? "当前站点") 搜索")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()
            }
            .padding(20)
            .background(Color(hex: "#0a0b12").ignoresSafeArea())
            .navigationTitle("快捷搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.height(230)])
    }

    private func submit() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Haptics.shared.click()
        client.sendCommand(RemoteCommand(kind: "search", value: trimmed))
        dismiss()
    }
}

// MARK: - Universal Mac Remote Keyboard Sheet (Works Anywhere on macOS: Chrome, WeChat, Spotlight, Terminal, Living Room)

/// Controls flushing / resetting a live diff-synced `LiveMacTextView` from external SwiftUI buttons
/// (e.g. inline Return / Backspace / keyboard dismissal) without tearing down iOS Dictation mid-utterance.
final class LiveMacTextController {
    fileprivate weak var coordinator: LiveMacTextView.Coordinator?

    func flush() {
        coordinator?.flushNow()
    }

    func reset() {
        coordinator?.flushAndReset()
    }
}

/// UITextView subclass that hooks UIKit Dictation lifecycle callbacks so live voice input
/// coalesces interim speech-recognition revisions locally instead of spamming partial pastes.
final class DictationAwareTextView: UITextView {
    var onDictationStart: (() -> Void)?
    var onDictationEnd: (() -> Void)?

    override func insertDictationResult(_ dictationResult: [UIDictationPhrase]) {
        onDictationStart?()
        super.insertDictationResult(dictationResult)
    }

    override func removeDictationResultPlaceholder(_ placeholder: Any, willInsertResult: Bool) {
        if willInsertResult {
            onDictationStart?()
        } else {
            onDictationEnd?()
        }
        super.removeDictationResultPlaceholder(placeholder, willInsertResult: willInsertResult)
    }

    override func dictationRecordingDidEnd() {
        super.dictationRecordingDidEnd()
        onDictationEnd?()
    }

    override func dictationRecognitionFailed() {
        super.dictationRecognitionFailed()
        onDictationEnd?()
    }
}

struct LiveMacTextView: UIViewRepresentable {
    var shouldFocus: Bool
    var hasStickyModifier: Bool = false
    var controller: LiveMacTextController? = nil
    var onCommitDiff: (Int, String) -> Void
    var onBackspace: () -> Void
    var onReturn: () -> Void
    var onComposingChange: (String) -> Void
    var onDismissRequested: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = DictationAwareTextView()
        tv.delegate = context.coordinator
        tv.backgroundColor = .clear
        tv.textColor = .white
        tv.tintColor = UIColor(Color(hex: "#32d74b"))
        tv.font = UIFont.systemFont(ofSize: 17, weight: .regular)
        tv.returnKeyType = .send
        tv.autocorrectionType = .default
        tv.autocapitalizationType = .none
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.keyboardAppearance = .dark
        tv.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        tv.text = Coordinator.sentinel
        tv.selectedRange = NSRange(location: 1, length: 0)
        context.coordinator.attach(textView: tv)
        controller?.coordinator = context.coordinator
        tv.onDictationStart = { [weak coord = context.coordinator] in
            coord?.noteDictationStarted()
        }
        tv.onDictationEnd = { [weak coord = context.coordinator] in
            coord?.noteDictationEnded()
        }
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        controller?.coordinator = context.coordinator
        if shouldFocus {
            if !uiView.isFirstResponder && !context.coordinator.dismissalInProgress {
                context.coordinator.scheduleFocusIfNeeded(for: uiView)
            }
        } else {
            context.coordinator.dismissalInProgress = false
            context.coordinator.cancelPendingFocusAndDismiss()
            if uiView.isFirstResponder {
                context.coordinator.flushAndReset()
                DispatchQueue.main.async { [weak uiView, weak coord = context.coordinator] in
                    guard let uiView, let coord, !coord.parent.shouldFocus else { return }
                    uiView.resignFirstResponder()
                }
            }
        }
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        coordinator.markDismantled()
        coordinator.flushNow()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        static let sentinel = "\u{200B}"
        var parent: LiveMacTextView
        var dismissalInProgress: Bool = false
        private weak var textView: UITextView?
        private var isMutatingInternally = false
        private var isDismantled = false
        private var syncedText: String = ""
        private var lastObservedText: String = ""
        private var wasComposing: Bool = false
        private var dictationActive: Bool = false
        private var dictationLikelyUntil: Date = .distantPast
        private var hasEverFocused: Bool = false
        private var flushWorkItem: DispatchWorkItem?
        private var idleResetWorkItem: DispatchWorkItem?
        private var pendingFocusWork: DispatchWorkItem?
        private var pendingDismissWork: DispatchWorkItem?

        init(_ parent: LiveMacTextView) {
            self.parent = parent
        }

        func attach(textView: UITextView) {
            self.textView = textView
        }

        func cancelPendingFocusAndDismiss() {
            pendingFocusWork?.cancel()
            pendingFocusWork = nil
            pendingDismissWork?.cancel()
            pendingDismissWork = nil
        }

        func markDismantled() {
            isDismantled = true
            dismissalInProgress = false
            cancelPendingFocusAndDismiss()
        }

        func scheduleFocusIfNeeded(for uiView: UITextView) {
            guard !isDismantled, !dismissalInProgress, parent.shouldFocus, !uiView.isFirstResponder else { return }
            pendingFocusWork?.cancel()
            let item = DispatchWorkItem { [weak self, weak uiView] in
                guard let self, let uiView else { return }
                self.pendingFocusWork = nil
                guard !self.isDismantled,
                      !self.dismissalInProgress,
                      self.parent.shouldFocus,
                      uiView.window != nil,
                      !uiView.isFirstResponder else { return }
                uiView.becomeFirstResponder()
            }
            pendingFocusWork = item
            DispatchQueue.main.async(execute: item)
        }

        func noteDictationStarted() {
            dictationActive = true
            dictationLikelyUntil = Date().addingTimeInterval(3.0)
        }

        func noteDictationEnded() {
            dictationActive = false
            dictationLikelyUntil = .distantPast
            // Give UIKit a short beat to deliver any final post-stop punctuation before flushing.
            flushWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.flushNow()
            }
            flushWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
        }

        private func isCurrentlyDictating(_ tv: UITextView) -> Bool {
            if dictationActive { return true }
            if tv.textInputMode?.primaryLanguage == "dictation" { return true }
            return Date() < dictationLikelyUntil
        }

        private func strippedBuffer(_ tv: UITextView) -> String {
            (tv.text ?? "").replacingOccurrences(of: Self.sentinel, with: "")
        }

        private func computeDiff(old: String, new: String) -> (deleteCount: Int, insert: String) {
            let oldChars = Array(old)
            let newChars = Array(new)
            var prefix = 0
            let limit = min(oldChars.count, newChars.count)
            while prefix < limit && oldChars[prefix] == newChars[prefix] {
                prefix += 1
            }
            let deleteCount = oldChars.count - prefix
            let insert = prefix < newChars.count ? String(newChars[prefix...]) : ""
            return (deleteCount, insert)
        }

        func flushNow() {
            flushWorkItem?.cancel()
            flushWorkItem = nil
            guard let tv = textView else { return }
            guard tv.markedTextRange == nil else { return }

            let current = strippedBuffer(tv)
            let diff = computeDiff(old: syncedText, new: current)
            syncedText = current
            lastObservedText = current
            parent.onComposingChange("")

            if diff.deleteCount > 0 || !diff.insert.isEmpty {
                let safeDelete = min(diff.deleteCount, 120)
                parent.onCommitDiff(safeDelete, diff.insert)
            }

            // If user backspaced everything down to empty (and dictation isn't active),
            // safely restore the invisible sentinel outside textViewDidChange so further Backspaces work.
            if current.isEmpty && !isCurrentlyDictating(tv) && (tv.text ?? "") != Self.sentinel {
                isMutatingInternally = true
                tv.text = Self.sentinel
                tv.selectedRange = NSRange(location: 1, length: 0)
                isMutatingInternally = false
            }

            scheduleIdleResetIfNeeded(tv)
        }

        func flushAndReset() {
            flushNow()
            guard let tv = textView else { return }
            guard tv.markedTextRange == nil else { return }
            resetBufferLocked(tv)
        }

        private func resetBufferLocked(_ tv: UITextView) {
            idleResetWorkItem?.cancel()
            idleResetWorkItem = nil
            flushWorkItem?.cancel()
            flushWorkItem = nil
            syncedText = ""
            lastObservedText = ""
            wasComposing = false
            parent.onComposingChange("")
            isMutatingInternally = true
            tv.text = Self.sentinel
            tv.selectedRange = NSRange(location: 1, length: 0)
            isMutatingInternally = false
        }

        private func scheduleIdleResetIfNeeded(_ tv: UITextView) {
            idleResetWorkItem?.cancel()
            idleResetWorkItem = nil
            // Only compact the local buffer once it grows fairly long AND the user is completely idle.
            guard syncedText.count >= 240 else { return }
            let item = DispatchWorkItem { [weak self, weak tv] in
                guard let self, let tv else { return }
                guard tv.markedTextRange == nil, !self.isCurrentlyDictating(tv) else { return }
                guard self.strippedBuffer(tv) == self.syncedText else { return }
                self.resetBufferLocked(tv)
            }
            idleResetWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            hasEverFocused = true
            dismissalInProgress = false
            pendingDismissWork?.cancel()
            pendingDismissWork = nil
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            pendingFocusWork?.cancel()
            pendingFocusWork = nil
            guard hasEverFocused,
                  !isDismantled,
                  parent.shouldFocus,
                  UIApplication.shared.applicationState == .active else { return }
            hasEverFocused = false
            flushNow()
            guard parent.onDismissRequested != nil else { return }
            dismissalInProgress = true
            pendingDismissWork?.cancel()
            let item = DispatchWorkItem { [weak self, weak textView] in
                guard let self,
                      !self.isDismantled,
                      self.dismissalInProgress,
                      self.parent.shouldFocus,
                      textView?.window != nil else { return }
                self.pendingDismissWork = nil
                self.parent.onDismissRequested?()
            }
            pendingDismissWork = item
            DispatchQueue.main.async(execute: item)
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            if isMutatingInternally { return true }
            // Let Chinese Pinyin / Japanese / Korean IME compose freely without sending unfinished syllables
            if textView.markedTextRange != nil {
                wasComposing = true
                return true
            }
            // Sticky modifier shortcut (e.g. locked ⌘ + "c"): fire immediately without mutating buffer
            if parent.hasStickyModifier, text.count == 1, text != "\n" {
                flushNow()
                parent.onCommitDiff(0, text)
                return false
            }
            if text == "\n" {
                flushNow()
                parent.onReturn()
                if !isCurrentlyDictating(textView) {
                    resetBufferLocked(textView)
                }
                return false
            }
            // Backspace when buffer is already empty (touching sentinel at index 0) -> send real Mac Backspace!
            if text.isEmpty && range.location == 0 && range.length == 1 && (textView.text ?? "") == Self.sentinel {
                flushNow()
                parent.onBackspace()
                return false
            }
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isMutatingInternally else { return }
            idleResetWorkItem?.cancel()
            idleResetWorkItem = nil

            let stripped = strippedBuffer(textView)

            // CRITICAL: NEVER wipe `textView.text` inside textViewDidChange!
            // Wiping breaks iOS on-device Speech Dictation's internal utterance range and causes
            // iOS to re-insert the entire spoken sentence repeatedly on every hypothesis revision.
            if textView.markedTextRange != nil {
                wasComposing = true
                let pending = computeDiff(old: syncedText, new: stripped)
                if !pending.insert.isEmpty {
                    parent.onComposingChange(pending.insert)
                } else if let mRange = textView.markedTextRange, let mText = textView.text(in: mRange) {
                    parent.onComposingChange(mText)
                }
                return
            }

            let cameFromComposing = wasComposing
            wasComposing = false

            // Detect iOS 16+ simultaneous keyboard + on-device dictation (where primaryLanguage stays "zh-Hans"):
            // dictation either revises prior characters (obsDel > 0 && !obsIns.isEmpty) or streams multi-char chunks.
            let obsDiff = computeDiff(old: lastObservedText, new: stripped)
            let primaryIsDictation = textView.textInputMode?.primaryLanguage == "dictation"
            let looksLikeRevision = obsDiff.deleteCount > 0 && !obsDiff.insert.isEmpty
            let looksLikeMultiChunk = !cameFromComposing && obsDiff.deleteCount == 0 && obsDiff.insert.count >= 2
            let rapidSecondBurst = looksLikeMultiChunk && flushWorkItem != nil
            if primaryIsDictation || looksLikeRevision || rapidSecondBurst || (looksLikeMultiChunk && obsDiff.insert.count >= 4) {
                dictationLikelyUntil = Date().addingTimeInterval(2.5)
            }
            lastObservedText = stripped

            let diff = computeDiff(old: syncedText, new: stripped)
            if diff.deleteCount == 0 && diff.insert.isEmpty {
                flushWorkItem?.cancel()
                flushWorkItem = nil
                parent.onComposingChange("")
                scheduleIdleResetIfNeeded(textView)
                return
            }

            let inDictation = isCurrentlyDictating(textView)

            // Pure keyboard Backspace outside dictation: flush immediately for instant key feel!
            if !inDictation && diff.insert.isEmpty && diff.deleteCount > 0 {
                flushNow()
                return
            }

            // Show live unsent delta in the green preview strip while coalescing
            if !diff.insert.isEmpty {
                parent.onComposingChange(diff.insert)
            } else {
                parent.onComposingChange("")
            }

            // Smart coalesce window:
            // - Dictation: wait for natural clause/sentence breath so interim hypotheses settle locally
            //   (zero duplicated text & zero Edit-menu strobe flashing!).
            // - Initial 2-3 char multi-chunk (could be start of dictation or QuickType suggestion): 380ms.
            // - Pinyin candidate commit: 80ms (imperceptible, batches rapid taps).
            // - English / symbol typing: 140ms (batches whole words into a single clean paste).
            let delay: TimeInterval
            if inDictation {
                let endsSentence: Bool = {
                    guard let last = diff.insert.last else { return false }
                    return "。！？.!?\n".contains(last)
                }()
                delay = endsSentence ? 0.45 : 0.75
            } else if looksLikeMultiChunk {
                delay = 0.38
            } else if cameFromComposing {
                delay = 0.08
            } else {
                delay = 0.14
            }

            flushWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.flushNow()
            }
            flushWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isMutatingInternally,
                  textView.markedTextRange == nil,
                  !isCurrentlyDictating(textView) else { return }
            let endLoc = (textView.text as NSString? ?? "").length
            if textView.selectedRange.location != endLoc || textView.selectedRange.length != 0 {
                isMutatingInternally = true
                textView.selectedRange = NSRange(location: endLoc, length: 0)
                isMutatingInternally = false
            }
        }
    }
}

struct RemoteKeyboardSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss

    let initialTarget: TextTarget?
    var onOpenSiteSearch: () -> Void

    enum InputMode: String, CaseIterable {
        case live = "实时打字"
        case batch = "整段发送"
    }

    @AppStorage("lr.keyboardMode") private var savedModeRaw: String = InputMode.live.rawValue
    @State private var mode: InputMode = .live
    @State private var forcedPasswordBatch: Bool = false
    @State private var batchText: String = ""
    @State private var directKeys: Bool = false
    @State private var recentHistory: String = ""
    @State private var composingText: String = ""
    @State private var liveFocused: Bool = true
    @State private var liveTextController = LiveMacTextController()
    @FocusState private var batchFocused: Bool

    private var activeTarget: TextTarget? {
        client.interaction.input ?? initialTarget
    }

    private var targetLabel: String {
        if let t = activeTarget, !t.label.isEmpty {
            return t.label
        }
        return "Mac 当前焦点（任意应用）"
    }

    private var isBuiltInWebTarget: Bool {
        if let t = activeTarget, !t.id.isEmpty, !t.id.hasPrefix("sys:"),
           client.state.screen == "site", !client.state.hidden {
            return true
        }
        return false
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // Mode switcher + active Mac target hint
                HStack(spacing: 10) {
                    Picker("输入模式", selection: $mode) {
                        ForEach(InputMode.allCases, id: \.self) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 196)

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(activeTarget != nil ? Color(hex: "#32d74b") : Color.white.opacity(0.35))
                            .frame(width: 7, height: 7)
                        Text(targetLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)

                if mode == .live {
                    liveInputCard
                        .padding(.horizontal, 16)
                } else {
                    batchInputCard
                        .padding(.horizontal, 16)
                }

                // Always-ready Mac editing & system shortcut keys right above the iOS keyboard
                macKeyToolbar

                Spacer(minLength: 0)
            }
            .background(Color(hex: "#0a0b12").ignoresSafeArea())
            .navigationTitle("Mac 通用键盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !client.state.hidden {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            Haptics.shared.tap()
                            onOpenSiteSearch()
                        } label: {
                            Label("站内搜", systemImage: "magnifyingglass")
                                .font(.footnote.weight(.semibold))
                        }
                    }
                }
            }
            .onAppear {
                let preferred = InputMode(rawValue: savedModeRaw) ?? .live
                if let t = initialTarget, t.password {
                    forcedPasswordBatch = true
                    mode = .batch
                    batchText = ""
                    batchFocused = true
                    liveFocused = false
                } else {
                    forcedPasswordBatch = false
                    mode = preferred
                    if let t = initialTarget, !t.value.isEmpty && !t.id.hasPrefix("sys:") {
                        batchText = t.value
                    }
                    if preferred == .live {
                        liveFocused = true
                        batchFocused = false
                    } else {
                        liveFocused = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                            batchFocused = true
                        }
                    }
                }
            }
            .onChange(of: mode) { _, newMode in
                if !forcedPasswordBatch {
                    savedModeRaw = newMode.rawValue
                } else {
                    forcedPasswordBatch = false
                }
                if newMode == .live {
                    batchFocused = false
                    liveFocused = true
                } else {
                    liveFocused = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        batchFocused = true
                    }
                }
            }
        }
        .presentationDetents([.fraction(0.68), .large])
    }

    private var liveInputCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Dynamically expanding multi-line live transcript (starts at 58pt, grows smoothly up to 164pt + auto-scroll)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        Group {
                            if recentHistory.isEmpty && composingText.isEmpty {
                                Text("直接打字、拼音或语音听写，实时输入到 Mac 任意位置…")
                                    .foregroundStyle(Color.white.opacity(0.38))
                            } else {
                                let committed = Text(recentHistory)
                                    .foregroundStyle(Color.white.opacity(0.92))
                                let composing = Text(composingText)
                                    .foregroundStyle(Color(hex: "#32d74b"))
                                    .underline(!composingText.isEmpty, color: Color(hex: "#32d74b"))
                                let caret = Text("│")
                                    .foregroundStyle(Color(hex: "#32d74b").opacity(0.85))
                                committed + composing + caret
                            }
                        }
                        .font(.subheadline)
                        .lineSpacing(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)

                        Color.clear
                            .frame(height: 1)
                            .id("liveBottom")
                    }
                }
                .frame(minHeight: 58, maxHeight: 164)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: recentHistory) { _, _ in
                    proxy.scrollTo("liveBottom", anchor: .bottom)
                }
                .onChange(of: composingText) { _, _ in
                    proxy.scrollTo("liveBottom", anchor: .bottom)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color(hex: "#32d74b").opacity(0.42), lineWidth: 1)
            )
            .overlay {
                // Full-bleed transparent live UITextView matches exact growing box height; tapping anywhere focuses keyboard
                LiveMacTextView(
                    shouldFocus: liveFocused,
                    controller: liveTextController,
                    onCommitDiff: { deleteBack, committed in
                        client.sendTypeText(committed, submit: false, deleteBack: deleteBack)
                        if deleteBack > 0 && !recentHistory.isEmpty {
                            recentHistory.removeLast(min(deleteBack, recentHistory.count))
                        }
                        if !committed.isEmpty {
                            recentHistory.append(committed)
                        }
                        if recentHistory.count > 2000 {
                            recentHistory = String(recentHistory.suffix(2000))
                        }
                    },
                    onBackspace: {
                        Haptics.shared.tick()
                        client.sendKey("backspace")
                        if !recentHistory.isEmpty {
                            recentHistory.removeLast()
                        }
                    },
                    onReturn: {
                        Haptics.shared.click()
                        client.sendKey("return")
                        if !recentHistory.isEmpty {
                            recentHistory.append("\n")
                        }
                    },
                    onComposingChange: { composing in
                        composingText = composing
                    }
                )
                .opacity(0.015)
            }

            HStack(spacing: 10) {
                Button {
                    if let clip = UIPasteboard.general.string, !clip.isEmpty {
                        Haptics.shared.click()
                        liveTextController.reset()
                        client.sendTypeText(clip, submit: false)
                        recentHistory.append(clip)
                        if recentHistory.count > 2000 {
                            recentHistory = String(recentHistory.suffix(2000))
                        }
                    } else {
                        client.showToast("手机剪贴板为空")
                    }
                } label: {
                    Label("粘贴手机剪贴板到 Mac", systemImage: "doc.on.clipboard")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.09), in: Capsule())
                }

                Spacer()

                if !recentHistory.isEmpty {
                    Text("\(recentHistory.count)字")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.4))
                    Button("清空显示") {
                        recentHistory = ""
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var batchInputCard: some View {
        VStack(spacing: 10) {
            if activeTarget?.password == true {
                SecureField("输入密码发送到 Mac…", text: $batchText)
                    .textFieldStyle(.roundedBorder)
                    .focused($batchFocused)
                    .submitLabel(.send)
                    .onSubmit { sendBatch(submit: true) }
            } else {
                TextField("输入或粘贴整段文字、网址、命令…", text: $batchText, axis: .vertical)
                    .lineLimit(2...4)
                    .padding(11)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                    )
                    .focused($batchFocused)
            }

            HStack(spacing: 8) {
                Button {
                    if let clip = UIPasteboard.general.string, !clip.isEmpty {
                        batchText = clip
                        Haptics.shared.tap()
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 42, height: 40)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                Button {
                    sendBatch(submit: false)
                } label: {
                    Text("输入到 Mac")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .disabled(batchText.isEmpty)

                Button {
                    sendBatch(submit: true)
                } label: {
                    Text("输入并回车")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(Color(hex: "#32d74b"), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .disabled(batchText.isEmpty)
            }

            Toggle("逐键直打（兼容禁止粘贴的密码框）", isOn: $directKeys)
                .font(.caption)
                .foregroundStyle(.secondary)
                .tint(Color(hex: "#32d74b"))
        }
    }

    private var macKeyToolbar: some View {
        VStack(spacing: 8) {
            // Row 1: Essential Mac editing, Space & arrow keys
            HStack(spacing: 5) {
                macKeyCap("Esc", combo: "escape")
                macKeyCap("Tab", combo: "tab")
                macKeyCap("空格", combo: "space")
                macKeyCap("←", combo: "left")
                macKeyCap("↑", combo: "up")
                macKeyCap("↓", combo: "down")
                macKeyCap("→", combo: "right")
                macKeyCap("⌫", combo: "backspace", accent: true)
                macKeyCap("⏎", combo: "return", accent: true)
            }
            .padding(.horizontal, 16)

            // Row 2: Universal macOS productivity & window shortcuts
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    macShortcutPill("⌘Space 聚焦", combo: "cmd+space")
                    macDockPill("← 左桌面", dir: "left")
                    macDockPill("→ 右桌面", dir: "right")
                    macDockPill("调度中心", dir: "up")
                    macShortcutPill("⌘Tab 切应用", combo: "cmd+tab")
                    macShortcutPill("⌘A 全选", combo: "cmd+a")
                    macShortcutPill("⌘C 复制", combo: "cmd+c")
                    macShortcutPill("⌘V 粘贴", combo: "cmd+v")
                    macShortcutPill("⌘Z 撤销", combo: "cmd+z")
                    macShortcutPill("⌘L 地址栏", combo: "cmd+l")
                    macShortcutPill("⌘T 新标签", combo: "cmd+t")
                    macShortcutPill("⌘W 关窗口", combo: "cmd+w")
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func macKeyCap(_ title: String, combo: String, accent: Bool = false) -> some View {
        Button {
            Haptics.shared.tick()
            if mode == .live {
                if combo == "return" {
                    liveTextController.reset()
                } else {
                    liveTextController.flush()
                }
            }
            client.sendKey(combo)
            if combo == "backspace" && !recentHistory.isEmpty {
                recentHistory.removeLast()
            } else if combo == "space" && !recentHistory.isEmpty {
                recentHistory.append(" ")
            }
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                .foregroundStyle(accent ? .white : .white.opacity(0.88))
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(
                    accent ? Color.white.opacity(0.16) : Color.white.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 0.8)
                )
        }
    }

    private func macShortcutPill(_ title: String, combo: String) -> some View {
        Button {
            Haptics.shared.tap()
            client.sendKey(combo)
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.11), lineWidth: 0.8))
        }
    }

    private func macDockPill(_ title: String, dir: String) -> some View {
        Button {
            Haptics.shared.tap()
            client.sendDockSwipeAction(dir)
        } label: {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.08), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.11), lineWidth: 0.8))
        }
    }

    private func sendBatch(submit: Bool) {
        guard !batchText.isEmpty else { return }
        Haptics.shared.click()
        if !directKeys, isBuiltInWebTarget, let t = activeTarget {
            client.sendCommand(RemoteCommand(kind: "text-send", value: batchText, target: t.id, submit: submit))
        } else {
            client.sendTypeText(batchText, submit: submit, directKeys: directKeys)
        }
        batchText = ""
        if submit {
            dismiss()
        }
    }
}

// MARK: - Text Input Sheet (Legacy fallback)

struct TextInputSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    let target: TextTarget

    @State private var text: String = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if target.password {
                    SecureField(target.label.isEmpty ? "输入密码" : target.label, text: $text)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit { send(submit: true) }
                } else {
                    TextField(target.label.isEmpty ? "输入内容" : target.label, text: $text)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .submitLabel(.send)
                        .onSubmit { send(submit: true) }
                }

                HStack(spacing: 10) {
                    Button {
                        send(submit: false)
                    } label: {
                        Text("仅填入")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }

                    Button {
                        send(submit: true)
                    } label: {
                        Text("填入并回车")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color(hex: "#32d74b"), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                }
                Spacer()
            }
            .padding(20)
            .background(Color(hex: "#0a0b12").ignoresSafeArea())
            .navigationTitle(target.label.isEmpty ? "发送到电视输入框" : target.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                text = target.value
                focused = true
            }
        }
        .presentationDetents([.height(240)])
    }

    private func send(submit: Bool) {
        Haptics.shared.click()
        client.sendCommand(RemoteCommand(kind: "text-send", value: text, target: target.id, submit: submit))
        dismiss()
    }
}

// MARK: - More & Display Settings Sheet

// MARK: - Apple Control Center Sheet (Modern iOS 18 Control Hub)

struct MoreSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    @State private var confirmQuit = false
    var onOpenConnection: () -> Void
    var onOpenManager: () -> Void
    var onOpenUnlock: () -> Void
    var onOpenScreenShare: () -> Void
    var onOpenWallpapers: () -> Void
    var isPhoneAudioActive: Bool
    var onTogglePhoneAudio: () -> Void

    private var transportIcon: String {
        switch client.activeTransport {
        case .usb: return "cable.connector"
        case .p2pUDP, .p2pWS: return "dot.radiowaves.left.and.right"
        case .lanUDP, .lanWS: return "wifi"
        case .tailscale, .tunnel: return "network"
        case .ponte: return "globe.asia.australia.fill"
        case .offline: return "wifi.slash"
        }
    }

    private var transportTint: Color {
        switch client.activeTransport {
        case .usb: return Color(hex: "#30d158")
        case .p2pUDP: return Color(hex: "#64d2ff")
        case .p2pWS: return Color(hex: "#0a84ff")
        case .lanUDP, .lanWS: return Color(hex: "#30d158")
        case .tailscale, .tunnel: return Color(hex: "#38bdf8")
        case .ponte: return Color(hex: "#bf5af2")
        case .offline: return Color(hex: "#ff9f0a")
        }
    }

    private var activeDeviceTitle: String {
        if !client.p2pPeerName.isEmpty && (client.activeTransport == .p2pUDP || client.activeTransport == .p2pWS) {
            return client.p2pPeerName
        }
        let name = client.activeDeviceDisplayName
        if !name.isEmpty && name != "Lounge" {
            return name
        }
        if !client.activeHost.isEmpty && client.activeHost != "127.0.0.1" {
            return client.activeHost
        }
        if !client.host.isEmpty {
            return client.host
        }
        return "Lounge Mac"
    }

    var body: some View {
        ZStack {
            Color(hex: "#0b0d14")
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    // Minimal Apple-style sheet header
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("控制中心")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.white)
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(transportTint)
                                    .frame(width: 6, height: 6)
                                if client.isRouteManuallyPinned && !client.isManuallyDisconnected {
                                    Image(systemName: client.isSearchingManualAWDL ? "magnifyingglass" : "pin.fill")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(transportTint)
                                }
                                Text(client.isSearchingManualAWDL
                                     ? "搜索 AWDL…"
                                     : (client.isRouteManuallyPinned && client.connected
                                        ? "\(client.activeTransport.badgeText) · 手动"
                                        : client.activeTransport.badgeText))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.62))
                            }
                        }

                        Spacer()

                        Button {
                            Haptics.shared.tap()
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 32, height: 32)
                                .background(Color.white.opacity(0.11), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 6)

                    // Connection Status Pill Card
                    Button {
                        Haptics.shared.tap()
                        onOpenConnection()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: transportIcon)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(transportTint)
                                .frame(width: 38, height: 38)
                                .background(transportTint.opacity(0.16), in: Circle())

                            VStack(alignment: .leading, spacing: 2) {
                                Text(activeDeviceTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(client.activeTransport.detailText)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.56))
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.35))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                        )
                    }
                    .buttonStyle(.plain)

                    // 2x2 Apple Control Center Hero Tiles
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12),
                        ],
                        spacing: 12
                    ) {
                        ControlCenterTile(
                            title: "屏幕共享",
                            subtitle: "2K · 60fps",
                            icon: "macwindow.on.rectangle",
                            active: false,
                            tint: Color(hex: "#5e9eff")
                        ) {
                            Haptics.shared.click()
                            onOpenScreenShare()
                        }

                        ControlCenterTile(
                            title: "手机听声",
                            subtitle: isPhoneAudioActive ? "已开启" : "电脑静音",
                            icon: "headphones",
                            active: isPhoneAudioActive,
                            tint: Color(hex: "#30d158")
                        ) {
                            Haptics.shared.click()
                            onTogglePhoneAudio()
                        }

                        ControlCenterTile(
                            title: "解锁 Mac",
                            subtitle: client.state.screenLocked == true ? "已锁屏" : "面容 ID",
                            icon: "faceid",
                            active: client.state.screenLocked == true,
                            tint: Color(hex: "#ff9f0a")
                        ) {
                            Haptics.shared.click()
                            onOpenUnlock()
                        }

                        ControlCenterTile(
                            title: "保持常亮",
                            subtitle: client.state.keepAwake ? "已开启" : "已关闭",
                            icon: "sun.max.fill",
                            active: client.state.keepAwake,
                            tint: Color(hex: "#ffd60a")
                        ) {
                            Haptics.shared.tap()
                            let next = !client.state.keepAwake
                            client.sendCommand(RemoteCommand(kind: "keep-awake", value: next ? "true" : "false"))
                        }
                    }

                    // Thick Control Center Pill Sliders
                    VStack(spacing: 11) {
                        ControlCenterSlider(
                            icon: client.state.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            iconTint: client.state.muted ? Color(hex: "#ff453a") : nil,
                            title: "系统音量",
                            valueText: client.state.muted ? "静音" : "\(client.state.volume)%",
                            value: Binding(
                                get: { Double(client.state.muted ? 0 : client.state.volume) },
                                set: { val in
                                    let v = Int(round(val))
                                    client.state.volume = v
                                    client.state.muted = false
                                    client.sendVolumeScrub(v)
                                }
                            ),
                            range: 0...100,
                            onIconTap: {
                                Haptics.shared.tap()
                                client.sendCommand(RemoteCommand(kind: "volume-mute"))
                            }
                        )

                        ControlCenterSlider(
                            icon: "cursorarrow.motionlines",
                            iconTint: nil,
                            title: "触控板灵敏度",
                            valueText: String(format: "%.2f×", client.trackpadSensitivity),
                            value: $client.trackpadSensitivity,
                            range: 0.6...2.8
                        )
                    }

                    // 4-Column Compact Quick Controls
                    HStack(spacing: 10) {
                        CompactControlButton(
                            icon: "photo.on.rectangle.angled",
                            title: "壁纸",
                            active: false
                        ) {
                            Haptics.shared.tap()
                            onOpenWallpapers()
                        }

                        CompactControlButton(
                            icon: client.state.fullScreen
                                ? "arrow.down.right.and.arrow.up.left"
                                : "arrow.up.left.and.arrow.down.right",
                            title: client.state.fullScreen ? "退出全屏" : "全屏",
                            active: client.state.fullScreen
                        ) {
                            Haptics.shared.tap()
                            client.sendCommand(RemoteCommand(kind: "fullscreen"))
                            dismiss()
                        }

                        CompactControlButton(
                            icon: "safari",
                            title: "Chrome",
                            active: client.state.screen == "external"
                        ) {
                            Haptics.shared.click()
                            client.sendCommand(RemoteCommand(kind: "browser"))
                            dismiss()
                        }

                        CompactControlButton(
                            icon: "menubar.rectangle",
                            title: "悬浮栏",
                            active: false
                        ) {
                            Haptics.shared.tap()
                            client.sendCommand(RemoteCommand(kind: "hud"))
                            dismiss()
                        }
                    }

                    // Multi-Display Selector (only shown when > 1 display connected)
                    if client.state.displays.count > 1 {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("显示输出")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.48))
                                .padding(.leading, 4)

                            VStack(spacing: 0) {
                                ForEach(Array(client.state.displays.enumerated()), id: \.element.id) { idx, d in
                                    Button {
                                        Haptics.shared.click()
                                        client.sendCommand(RemoteCommand(kind: "display-select", value: "\(d.id)"))
                                        dismiss()
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: d.internalDisplay ? "laptopcomputer" : "tv")
                                                .font(.system(size: 15, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.82))
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(d.label)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.white)
                                                Text("\(d.width)×\(d.height)\(d.internalDisplay ? " · 内置" : " · 外接")")
                                                    .font(.caption2)
                                                    .foregroundStyle(.white.opacity(0.5))
                                            }
                                            Spacer()
                                            if d.id == client.state.displayId {
                                                Image(systemName: "checkmark")
                                                    .font(.footnote.weight(.bold))
                                                    .foregroundStyle(.white)
                                            }
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 12)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if idx < client.state.displays.count - 1 {
                                        Divider()
                                            .overlay(Color.white.opacity(0.08))
                                            .padding(.leading, 50)
                                    }
                                }
                            }
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                            )
                        }
                    }

                    // Mac Run Mode (Headless Screen-Control & Dock Visibility)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Mac 运行模式")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.48))
                            .padding(.leading, 4)

                        VStack(spacing: 0) {
                            Toggle(isOn: Binding(
                                get: { client.state.isHeadlessMode },
                                set: { enabled in
                                    Haptics.shared.tap()
                                    client.sendCommand(RemoteCommand(kind: "headless-mode", value: enabled ? "true" : "false"))
                                    client.showToast(enabled ? "Mac 已切换为纯控屏模式（隐藏电视界面）" : "已恢复 Mac 电视模式")
                                }
                            )) {
                                HStack(spacing: 12) {
                                    Image(systemName: "menubar.dock.rectangle")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.84))
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("纯控屏模式（隐藏电视界面）")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.white)
                                        Text("启动时不弹出电视主屏，静默驻留顶部菜单栏")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.5))
                                    }
                                }
                            }
                            .tint(Color(hex: "#30d158"))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)

                            Divider()
                                .overlay(Color.white.opacity(0.08))
                                .padding(.leading, 50)

                            Toggle(isOn: Binding(
                                get: { client.state.isHideDockIcon },
                                set: { enabled in
                                    Haptics.shared.tap()
                                    client.sendCommand(RemoteCommand(kind: "hide-dock", value: enabled ? "true" : "false"))
                                    client.showToast(enabled ? "已隐藏 Mac 程序坞图标（仅保留顶部菜单栏）" : "已恢复显示 Mac 程序坞图标")
                                }
                            )) {
                                HStack(spacing: 12) {
                                    Image(systemName: "dock.arrow.down.rectangle")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.84))
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("隐藏 Mac Dock 图标")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.white)
                                        Text("仅保留顶部状态栏图标，不占用底部程序坞")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.5))
                                    }
                                }
                            }
                            .tint(Color(hex: "#30d158"))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                        }
                        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                        )
                    }

                    // Clean Grouped System Actions
                    VStack(spacing: 0) {
                        ControlActionRow(icon: "square.grid.2x2", title: "管理网站与排序", showChevron: true) {
                            Haptics.shared.tap()
                            onOpenManager()
                        }
                        Divider().overlay(Color.white.opacity(0.08)).padding(.leading, 48)
                        ControlActionRow(
                            icon: client.state.hidden ? "tv" : "eye.slash",
                            title: client.state.hidden
                                ? (client.state.isHeadlessMode ? "临时打开 Mac 电视 / 配对窗口" : "唤起 Mac 电视界面")
                                : (client.state.isHeadlessMode ? "隐藏 Mac 窗口到菜单栏" : "退到 Mac 后台")
                        ) {
                            Haptics.shared.tap()
                            client.sendCommand(RemoteCommand(kind: client.state.hidden ? "wake" : "hide"))
                            dismiss()
                        }
                        Divider().overlay(Color.white.opacity(0.08)).padding(.leading, 48)
                        ControlActionRow(icon: "lock.fill", title: "锁定 Mac") {
                            Haptics.shared.click()
                            client.sendCommand(RemoteCommand(kind: "lock-screen"))
                            dismiss()
                        }
                        Divider().overlay(Color.white.opacity(0.08)).padding(.leading, 48)
                        ControlActionRow(icon: "power", title: "退出 Lounge", destructive: true) {
                            Haptics.shared.rightClick()
                            confirmQuit = true
                        }
                    }
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75)
                    )
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
        }
        .preferredColorScheme(.dark)
        .presentationDragIndicator(.visible)
        .confirmationDialog(
            "确定要完全退出 Mac 上的 Lounge 吗？",
            isPresented: $confirmQuit,
            titleVisibility: .visible
        ) {
            Button("退出 Mac 端 Lounge", role: .destructive) {
                Haptics.shared.rightClick()
                client.sendCommand(RemoteCommand(kind: "quit"))
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后需要回到 Mac 重新打开才能继续远程控制；若只是想暂时隐藏窗口，请点「退到 Mac 后台」。")
        }
    }
}

private struct ControlCenterTile: View {
    let title: String
    let subtitle: String
    let icon: String
    let active: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(active ? .black : tint)
                        .frame(width: 36, height: 36)
                        .background(
                            active ? tint : tint.opacity(0.16),
                            in: Circle()
                        )
                    Spacer()
                    if active {
                        Circle()
                            .fill(tint)
                            .frame(width: 7, height: 7)
                    }
                }

                Spacer(minLength: 10)

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Text(subtitle)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(active ? tint : .white.opacity(0.54))
                    .lineLimit(1)
                    .padding(.top, 1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 102, alignment: .leading)
            .background(
                active ? tint.opacity(0.16) : Color.white.opacity(0.075),
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(
                        active ? tint.opacity(0.46) : Color.white.opacity(0.10),
                        lineWidth: 0.85
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

private struct ControlCenterSlider: View {
    let icon: String
    let iconTint: Color?
    let title: String
    let valueText: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var onIconTap: (() -> Void)? = nil

    private var fraction: Double {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return max(0, min(1, (value - range.lowerBound) / span))
    }

    var body: some View {
        GeometryReader { geo in
            let fillW = max(0, geo.size.width * fraction)
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .fill(Color.white.opacity(0.085))

                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.28), Color.white.opacity(0.18)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(fillW, fraction > 0.01 ? 18 : 0))

                HStack(spacing: 12) {
                    if let onIconTap {
                        Button(action: onIconTap) {
                            Image(systemName: icon)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(iconTint ?? .white)
                                .frame(width: 30, height: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(iconTint ?? .white)
                            .frame(width: 30, height: 30)
                    }

                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))

                    Spacer()

                    Text(valueText)
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.82))
                }
                .padding(.horizontal, 14)
            }
            .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.11), lineWidth: 0.75)
            )
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let ratio = max(0, min(1, gesture.location.x / max(1, geo.size.width)))
                        let next = range.lowerBound + ratio * (range.upperBound - range.lowerBound)
                        value = next
                    }
            )
        }
        .frame(height: 54)
    }
}

private struct CompactControlButton: View {
    let icon: String
    let title: String
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(active ? .black : .white.opacity(0.92))
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(active ? .black.opacity(0.85) : .white.opacity(0.68))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 66)
            .background(
                active ? Color.white : Color.white.opacity(0.075),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(active ? Color.white : Color.white.opacity(0.10), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct ControlActionRow: View {
    let icon: String
    let title: String
    var showChevron: Bool = false
    var destructive: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(destructive ? Color(hex: "#ff6961") : .white.opacity(0.82))
                    .frame(width: 22)

                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(destructive ? Color(hex: "#ff6961") : .white.opacity(0.92))

                Spacer()

                if showChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.32))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - iOS Wallpaper Picker Sheet (Switch Mac 4K Wallpapers & Dim Live from Couch)

struct WallpaperPickerSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss
    @State private var dimDraft: Double = 22

    private var wallpapers: [WallpaperItem] {
        client.state.wallpapers ?? []
    }

    private func thumbnailURL(for wp: WallpaperItem) -> URL? {
        guard !wp.url.isEmpty else { return nil }
        if wp.url.hasPrefix("http://") || wp.url.hasPrefix("https://") {
            return URL(string: wp.url)
        }
        let h = client.activeHost.isEmpty ? client.host : client.activeHost
        let p = client.activePort > 0 ? client.activePort : client.tcpPort
        guard !h.isEmpty, p > 0 else { return nil }
        return URL(string: "http://\(h):\(p)\(wp.url)")
    }

    var body: some View {
        ZStack {
            Color(hex: "#0b0d14")
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Mac 壁纸")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.white)
                            Text("轻点实时切换主界面背景")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        Spacer()
                        Button {
                            Haptics.shared.tap()
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 32, height: 32)
                                .background(Color.white.opacity(0.11), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 6)

                    ControlCenterSlider(
                        icon: "sun.min.fill",
                        iconTint: nil,
                        title: "背景压暗",
                        valueText: "\(Int(round(dimDraft)))%",
                        value: Binding(
                            get: { dimDraft },
                            set: { val in
                                let stepped = round(val / 2.0) * 2.0
                                if stepped != dimDraft {
                                    dimDraft = stepped
                                    client.sendCommand(RemoteCommand(kind: "wallpaper-dim", value: "\(Int(stepped))"))
                                }
                            }
                        ),
                        range: 0...68
                    )

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12),
                        ],
                        spacing: 12
                    ) {
                        ForEach(wallpapers) { wp in
                            let isActive = client.state.wallpaperId == wp.id
                            let isAmbient = wp.id == "ambient" || wp.url.isEmpty
                            Button {
                                Haptics.shared.click()
                                client.sendCommand(RemoteCommand(kind: "wallpaper-select", value: wp.id))
                            } label: {
                                ZStack(alignment: .bottomLeading) {
                                    if isAmbient {
                                        LinearGradient(
                                            colors: [Color(hex: "#fb7299").opacity(0.72), Color(hex: "#1c2748"), Color(hex: "#090b12")],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                        .overlay(
                                            Image(systemName: "sparkles")
                                                .font(.title2)
                                                .foregroundStyle(.white.opacity(0.9))
                                        )
                                    } else if let url = thumbnailURL(for: wp) {
                                        AsyncImage(url: url) { phase in
                                            switch phase {
                                            case .success(let image):
                                                image
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fill)
                                            default:
                                                Color.white.opacity(0.08)
                                            }
                                        }
                                    } else {
                                        Color.white.opacity(0.08)
                                    }

                                    LinearGradient(
                                        colors: [.clear, .black.opacity(0.78)],
                                        startPoint: .center,
                                        endPoint: .bottom
                                    )

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(wp.name)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)
                                        Text(wp.subtitle)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.white.opacity(0.72))
                                            .lineLimit(1)
                                    }
                                    .padding(10)

                                    if isActive {
                                        VStack {
                                            HStack {
                                                Spacer()
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 11, weight: .bold))
                                                    .foregroundStyle(.black)
                                                    .frame(width: 22, height: 22)
                                                    .background(.white, in: Circle())
                                                    .padding(8)
                                            }
                                            Spacer()
                                        }
                                    }
                                }
                                .frame(height: 102)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(isActive ? Color.white : Color.white.opacity(0.12), lineWidth: isActive ? 2 : 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text("可在 Mac 端「壁纸」按钮导入本地 4K 图片，或直接粘贴原图/壁纸网页链接（自动提取原图），手机端会自动同步。")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.44))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
        }
        .preferredColorScheme(.dark)
        .presentationDragIndicator(.visible)
        .onAppear {
            dimDraft = Double(client.state.wallpaperDim ?? 22)
        }
    }
}

// MARK: - Site Manager Sheet (Edit, Drag-to-Reorder, Brand Logos, Custom Sites & Presets)

struct SiteManagerSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss

    @State private var urlInput = ""
    @State private var nameInput = ""
    @State private var searchInput = ""
    @State private var colorInput = "#fb7299"
    @State private var descInput = ""
    @State private var iconInput = ""
    @State private var openInChrome = false
    @State private var fetching = false
    @State private var errorMsg: String? = nil
    @State private var editingSite: Source? = nil
    @State private var editMode: EditMode = .inactive

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(client.state.sources) { src in
                        Button {
                            guard editMode != .active else { return }
                            Haptics.shared.tap()
                            editingSite = src
                        } label: {
                            HStack(spacing: 12) {
                                SiteLogoBadge(source: src, size: 36)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(src.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if src.openInChrome == true {
                                            Text("Chrome")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.8))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(.white.opacity(0.12), in: Capsule())
                                        }
                                    }
                                    Text(src.url)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if editMode != .active {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .onMove(perform: moveSites)
                    .onDelete(perform: deleteSites)
                } header: {
                    Text("已添加的网站（\(client.state.sources.count)）")
                } footer: {
                    Text("点按任意网站可编辑名称、网址、主题色或切换 Chrome 打开；长按拖拽或点右上角「排序」可调整电视首页显示顺序。")
                }

                Section("添加自定义网站 / NAS / Emby") {
                    HStack(spacing: 10) {
                        SiteLogoBadge(
                            icon: iconInput,
                            sourceId: "",
                            name: nameInput.isEmpty ? (urlInput.isEmpty ? "新" : urlInput) : nameInput,
                            url: urlInput,
                            colorHex: colorInput,
                            size: 34
                        )
                        TextField("输入网址，如 https://...", text: $urlInput)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button(fetching ? "识别中" : "自动识别") {
                            Task { await autoFetch() }
                        }
                        .font(.caption.weight(.semibold))
                        .disabled(fetching || urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    TextField("站点名称", text: $nameInput)
                    Toggle("使用 Chrome 全屏打开（反爬/DRM 推荐）", isOn: $openInChrome)

                    if let errorMsg {
                        Text(errorMsg)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Button {
                        addCustomSite()
                    } label: {
                        Text("添加到电视首页")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if !client.state.presets.isEmpty {
                    Section("精选预设一键添加") {
                        ForEach(client.state.presets) { preset in
                            let installed = client.state.sources.contains(where: { $0.id == preset.id || $0.url == preset.url })
                            HStack(spacing: 12) {
                                SiteLogoBadge(source: preset, size: 34)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(preset.name)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        if preset.openInChrome == true {
                                            Text("Chrome")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.75))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(.white.opacity(0.11), in: Capsule())
                                        }
                                    }
                                    Text(preset.description)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if installed {
                                    Label("已添加", systemImage: "checkmark.circle.fill")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Color(hex: "#32d74b"))
                                } else {
                                    Button("添加") {
                                        Haptics.shared.click()
                                        client.sendCommand(RemoteCommand(kind: "source-add", source: preset))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("管理视频入口")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(editMode == .active ? "完成排序" : "排序") {
                        Haptics.shared.tap()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            editMode = (editMode == .active) ? .inactive : .active
                        }
                    }
                    .fontWeight(editMode == .active ? .bold : .regular)
                }
            }
            .sheet(item: $editingSite) { site in
                EditSiteSheet(site: site)
                    .environmentObject(client)
            }
        }
    }

    private func moveSites(from offsets: IndexSet, to destination: Int) {
        var updated = client.state.sources
        updated.move(fromOffsets: offsets, toOffset: destination)
        client.state.sources = updated
        Haptics.shared.click()
        client.sendCommand(RemoteCommand(kind: "source-reorder", order: updated.map(\.id)))
    }

    private func deleteSites(at offsets: IndexSet) {
        guard client.state.sources.count > 1 else {
            client.showToast("至少保留一个视频入口")
            Haptics.shared.error()
            return
        }
        for idx in offsets {
            guard idx < client.state.sources.count else { continue }
            let id = client.state.sources[idx].id
            Haptics.shared.rightClick()
            client.sendCommand(RemoteCommand(kind: "source-delete", value: id))
        }
    }

    private func autoFetch() async {
        fetching = true
        errorMsg = nil
        defer { fetching = false }
        do {
            let meta = try await client.fetchMeta(url: urlInput)
            urlInput = meta.url
            if nameInput.isEmpty { nameInput = meta.name }
            colorInput = meta.color
            descInput = meta.description
            iconInput = meta.icon
            Haptics.shared.success()
        } catch {
            errorMsg = error.localizedDescription
            Haptics.shared.error()
        }
    }

    private func addCustomSite() {
        let trimmedURL = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }
        let src = Source(
            id: "",
            name: nameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? trimmedURL : nameInput.trimmingCharacters(in: .whitespacesAndNewlines),
            url: trimmedURL,
            search: searchInput.trimmingCharacters(in: .whitespacesAndNewlines),
            color: colorInput,
            description: descInput.trimmingCharacters(in: .whitespacesAndNewlines),
            icon: iconInput,
            builtin: false,
            openInChrome: openInChrome
        )
        Haptics.shared.success()
        client.sendCommand(RemoteCommand(kind: "source-add", source: src))
        urlInput = ""
        nameInput = ""
        searchInput = ""
        descInput = ""
        iconInput = ""
        openInChrome = false
    }
}

// MARK: - Edit Existing Site Sheet

struct EditSiteSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss

    let site: Source

    @State private var name: String
    @State private var url: String
    @State private var search: String
    @State private var description: String
    @State private var color: String
    @State private var icon: String
    @State private var openInChrome: Bool
    @State private var fetching = false
    @State private var errorMsg: String? = nil
    @State private var confirmDelete = false

    init(site: Source) {
        self.site = site
        _name = State(initialValue: site.name)
        _url = State(initialValue: site.url)
        _search = State(initialValue: site.search)
        _description = State(initialValue: site.description)
        _color = State(initialValue: site.color.isEmpty ? "#fb7299" : site.color)
        _icon = State(initialValue: site.icon)
        _openInChrome = State(initialValue: site.openInChrome == true)
    }

    private var previewSource: Source {
        Source(
            id: site.id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? site.name : name,
            url: url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? site.url : url,
            search: search,
            color: color,
            description: description,
            icon: icon,
            builtin: site.builtin,
            openInChrome: openInChrome
        )
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                // Live TV & Remote card preview
                Section {
                    let brand = Color(hex: color)
                    HStack(spacing: 14) {
                        SiteLogoBadge(source: previewSource, size: 48)
                            .shadow(color: brand.opacity(0.42), radius: 10, y: 4)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(previewSource.name)
                                    .font(.headline)
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                if openInChrome {
                                    Text("Chrome")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.85))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.white.opacity(0.16), in: Capsule())
                                }
                            }
                            Text(description.isEmpty ? previewSource.url : description)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.65))
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .background(
                        LinearGradient(
                            colors: [brand.opacity(0.28), Color(hex: "#12141e")],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(brand.opacity(0.55), lineWidth: 1)
                    )
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowBackground(Color.clear)
                }

                Section("基本信息") {
                    HStack {
                        Text("名称")
                            .frame(width: 68, alignment: .leading)
                            .foregroundStyle(.secondary)
                        TextField("如 哔哩哔哩", text: $name)
                    }
                    HStack {
                        Text("网址")
                            .frame(width: 68, alignment: .leading)
                            .foregroundStyle(.secondary)
                        TextField("https://...", text: $url)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button(fetching ? "识别中" : "识别") {
                            Task { await refreshMeta() }
                        }
                        .font(.caption.weight(.semibold))
                        .disabled(fetching || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    HStack {
                        Text("搜索模板")
                            .frame(width: 68, alignment: .leading)
                            .foregroundStyle(.secondary)
                        TextField("选填，如 https://.../search?q=", text: $search)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                    HStack {
                        Text("简介")
                            .frame(width: 68, alignment: .leading)
                            .foregroundStyle(.secondary)
                        TextField("选填，显示在首页与切换卡片", text: $description)
                    }
                }

                Section("主题色与打开方式") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(SiteThemePalette.swatches, id: \.hex) { swatch in
                                let selected = color.lowercased() == swatch.hex.lowercased()
                                Button {
                                    Haptics.shared.tap()
                                    color = swatch.hex
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(Color(hex: swatch.hex))
                                            .frame(width: 30, height: 30)
                                        if selected {
                                            Circle()
                                                .strokeBorder(.white, lineWidth: 2.5)
                                                .frame(width: 36, height: 36)
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 12, weight: .bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .frame(width: 38, height: 38)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(swatch.name)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    Toggle(isOn: $openInChrome) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("使用 Chrome 全屏打开")
                            Text("遇到 DRM、反爬验证或第三方影视站推荐开启")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let errorMsg {
                    Section {
                        Text(errorMsg)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        saveChanges()
                    } label: {
                        Text("保存修改")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .disabled(!canSave)
                }

                if client.state.sources.count > 1 {
                    Section {
                        Button(role: .destructive) {
                            confirmDelete = true
                        } label: {
                            Text("删除此网站")
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                }
            }
            .navigationTitle("编辑网站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveChanges() }
                        .disabled(!canSave)
                }
            }
            .confirmationDialog("确定删除「\(site.name)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    Haptics.shared.rightClick()
                    client.sendCommand(RemoteCommand(kind: "source-delete", value: site.id))
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private func refreshMeta() async {
        fetching = true
        errorMsg = nil
        defer { fetching = false }
        do {
            let meta = try await client.fetchMeta(url: url)
            url = meta.url
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { name = meta.name }
            if description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { description = meta.description }
            if !meta.icon.isEmpty { icon = meta.icon }
            if !meta.color.isEmpty { color = meta.color }
            Haptics.shared.success()
        } catch {
            errorMsg = error.localizedDescription
            Haptics.shared.error()
        }
    }

    private func saveChanges() {
        let updated = Source(
            id: site.id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            search: search.trimmingCharacters(in: .whitespacesAndNewlines),
            color: color,
            description: description.trimmingCharacters(in: .whitespacesAndNewlines),
            icon: icon,
            builtin: site.builtin,
            openInChrome: openInChrome
        )
        if let idx = client.state.sources.firstIndex(where: { $0.id == site.id }) {
            client.state.sources[idx] = updated
        }
        Haptics.shared.success()
        client.sendCommand(RemoteCommand(kind: "source-update", source: updated))
        client.showToast("已保存「\(updated.name)」")
        dismiss()
    }
}

// MARK: - Unlock Mac Lock Screen Sheet (Official Apple Screen Sharing ARD / RFB 5900)

struct UnlockMacSheet: View {
    @EnvironmentObject var client: RemoteClient
    @Environment(\.dismiss) private var dismiss

    @State private var username: String = ""
    @State private var password: String = ""
    @State private var saveToKeychain: Bool = true
    @State private var hasSaved: Bool = false
    @State private var unlocking: Bool = false
    @State private var statusText: String = ""
    @State private var errorText: String? = nil

    private var activeProfileID: String? {
        client.activeProfileID.isEmpty ? nil : client.activeProfileID
    }

    private var allowLegacyFallback: Bool {
        activeProfileID == nil || client.isLegacyProfile(activeProfileID)
    }

    private var biometricIcon: String {
        #if targetEnvironment(macCatalyst)
        return "touchid"
        #else
        return "faceid"
        #endif
    }

    private var biometricLabel: String {
        #if targetEnvironment(macCatalyst)
        return "触控 ID / 密码一键解锁 \(client.activeDeviceDisplayName)"
        #else
        return "面容 ID 一键解锁 \(client.activeDeviceDisplayName)"
        #endif
    }

    var body: some View {
        NavigationStack {
            Form {
                if hasSaved {
                    Section {
                        Button {
                            Task { await unlockWithFaceID() }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: biometricIcon)
                                    .font(.title2)
                                Text(unlocking ? statusText : biometricLabel)
                                    .font(.headline)
                            }
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color(hex: "#32d74b"), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                        .listRowBackground(Color.clear)
                        .disabled(unlocking || client.unlockTargetHost.isEmpty)
                    } footer: {
                        Text("通过苹果原生屏幕共享（\(client.unlockTargetHost.isEmpty ? "未配置主机" : client.unlockTargetHost):5900）ARD 加密通道认证并自动解锁锁屏。")
                    }
                }

                Section(hasSaved ? "重新输入或更新密码" : "使用 \(client.activeDeviceDisplayName) 登录账号解锁") {
                    HStack {
                        Text("Mac 用户名")
                            .frame(width: 92, alignment: .leading)
                        TextField("输入 Mac 系统短用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    HStack {
                        Text("开机密码")
                            .frame(width: 92, alignment: .leading)
                        SecureField("输入 Mac 锁屏密码", text: $password)
                            .submitLabel(.go)
                            .onSubmit {
                                Task { await unlockManual() }
                            }
                    }
                    #if targetEnvironment(macCatalyst)
                    Toggle("加密存入钥匙串（下次一键解锁此 Mac）", isOn: $saveToKeychain)
                    #else
                    Toggle("加密存入 iPhone 钥匙串（下次面容 ID 一键解锁）", isOn: $saveToKeychain)
                    #endif
                }

                if client.state.screenSharingReady == false {
                    Section {
                        Label("检测到目标 Mac 尚未开启「屏幕共享」（端口 5900），请先在目标 Mac 的 Lounge「设置与权限自检」中打开屏幕共享。", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                if !statusText.isEmpty || errorText != nil {
                    Section {
                        if let err = errorText {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .font(.footnote)
                        } else {
                            HStack(spacing: 10) {
                                if unlocking { ProgressView() }
                                Text(statusText)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        Task { await unlockManual() }
                    } label: {
                        Text(unlocking ? "正在解锁…" : "立即解锁 Mac")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .disabled(unlocking || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty || client.unlockTargetHost.isEmpty)

                    if hasSaved {
                        Button(role: .destructive) {
                            UnlockKeychain.delete(
                                account: cleanUser,
                                profileID: activeProfileID,
                                deleteLegacy: allowLegacyFallback
                            )
                            hasSaved = false
                            Haptics.shared.tap()
                        } label: {
                            Text("清除钥匙串中保存的密码")
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .disabled(unlocking)
                    }
                }

                Section {
                    Button {
                        UIPasteboard.general.string = "sudo defaults write /Library/Preferences/com.apple.RemoteManagement.plist RestoreMachineState -bool NO"
                        Haptics.shared.tap()
                        client.showToast("已复制防回锁命令，粘贴到 Mac 终端执行一次即可")
                    } label: {
                        Label("复制 Mac 防自动回锁终端命令", systemImage: "doc.on.doc")
                            .font(.footnote.weight(.medium))
                    }
                } header: {
                    Text("若解锁后立刻重新锁屏")
                } footer: {
                    Text("macOS 屏幕共享默认会在断开连接时自动恢复锁屏（RestoreMachineState）。在 Mac 终端执行一次上述命令即可永久关闭回锁。")
                        .font(.caption2)
                }
            }
            .navigationTitle("解锁 \(client.activeDeviceDisplayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear {
                username = resolveInitialUsername()
                refreshSavedFlag()
            }
            .onChange(of: username) { _, _ in
                refreshSavedFlag()
            }
        }
    }

    private func resolveInitialUsername() -> String {
        if let saved = client.activeProfile?.username.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            return saved
        }
        if let remote = client.state.macUsername?.trimmingCharacters(in: .whitespacesAndNewlines), !remote.isEmpty {
            return remote
        }
        if allowLegacyFallback,
           let legacy = UserDefaults.standard.string(forKey: "lr.macUser")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            return legacy
        }
        return ""
    }

    private func refreshSavedFlag() {
        hasSaved = UnlockKeychain.hasSavedPassword(
            account: cleanUser,
            profileID: activeProfileID,
            allowLegacyFallback: allowLegacyFallback
        )
    }

    private var cleanUser: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func unlockWithFaceID() async {
        errorText = nil
        unlocking = true
        statusText = "正在验证身份…"
        do {
            let pwd = try await UnlockKeychain.loadWithBiometrics(
                account: cleanUser,
                profileID: activeProfileID,
                allowLegacyFallback: allowLegacyFallback
            )
            try await runUnlock(user: cleanUser, pwd: pwd)
        } catch {
            unlocking = false
            statusText = ""
            if case MacUnlockError.cancelled = error {
                return
            }
            errorText = error.localizedDescription
            Haptics.shared.error()
        }
    }

    private func unlockManual() async {
        let user = cleanUser
        guard !user.isEmpty, !password.isEmpty else { return }
        client.updateActiveProfileUsername(user)
        if allowLegacyFallback {
            UserDefaults.standard.set(user, forKey: "lr.macUser")
        }
        errorText = nil
        unlocking = true
        do {
            try await runUnlock(user: user, pwd: password)
            if saveToKeychain {
                _ = UnlockKeychain.save(password: password, account: user, profileID: activeProfileID)
                hasSaved = true
            }
            password = ""
        } catch {
            unlocking = false
            statusText = ""
            errorText = error.localizedDescription
            Haptics.shared.error()
        }
    }

    private func runUnlock(user: String, pwd: String) async throws {
        let keepalive = try await MacUnlocker.unlock(
            host: client.unlockTargetHost,
            port: 5900,
            username: user,
            password: pwd,
            keepAliveIfClamshell: true,
            checkMacStatus: {
                await client.fetchMacWakeStatus()
            },
            onStatus: { msg in
                statusText = msg
            }
        )
        if let keepalive {
            client.attachClamshellKeepalive(keepalive)
            unlocking = false
            Haptics.shared.success()
            client.showToast("已解锁 Mac（合盖零流量防重锁保活已开启）")
            try? await Task.sleep(for: .milliseconds(450))
            dismiss()
            return
        }
        // Verify macOS ScreensharingAgent didn't re-lock on disconnect (RestoreMachineState default = YES)
        try? await Task.sleep(for: .milliseconds(650))
        if await client.fetchScreenLocked() == true {
            unlocking = false
            statusText = ""
            errorText = "Mac 解锁成功后被系统「屏幕共享断开自动回锁」重新锁上了。请点击下方「复制 Mac 防自动回锁终端命令」并在 Mac 终端执行一次即可永久解决。"
            Haptics.shared.error()
            return
        }
        unlocking = false
        Haptics.shared.success()
        client.showToast("已解锁 Mac 屏幕")
        try? await Task.sleep(for: .milliseconds(450))
        dismiss()
    }
}
