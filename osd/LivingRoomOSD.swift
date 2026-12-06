import AppKit
import Carbon
import Foundation
import SwiftUI

struct OSDPayload: Decodable {
    var kind: String // "volume" | "seek" | "notice" | "hide"
    var value: Int?
    var muted: Bool?
    var label: String?
    var delta: Double?
    var current: Double?
    var duration: Double?
    var committed: Bool?
    var displayX: Double?
    var displayY: Double?
    var displayW: Double?
    var displayH: Double?
}

enum OSDMode {
    case volume
    case seek
    case notice
}

@MainActor
final class OSDModel: ObservableObject {
    @Published var mode: OSDMode = .volume
    @Published var volume: Int = 50
    @Published var muted: Bool = false
    @Published var label: String = ""
    @Published var delta: Double = 0
    @Published var current: Double = 0
    @Published var duration: Double = 0
    @Published var committed: Bool = false
}

// MARK: - SwiftUI Floating Pills (100% Pure Vector Capsule / Continuous RoundedRect, Zero Bounding Box Artifacts)

private func formatClock(_ secs: Double) -> String {
    let total = max(0, Int(round(secs)))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%d:%02d", m, s)
}

private func formatSignedDelta(_ delta: Double) -> String {
    let rounded = Int(round(delta))
    if rounded == 0 { return "0s" }
    let sign = rounded > 0 ? "+" : "-"
    let absVal = abs(rounded)
    if absVal < 60 {
        return "\(sign)\(absVal)s"
    }
    return String(format: "%@%d:%02d", sign, absVal / 60, absVal % 60)
}

private struct VolumePillView: View {
    let volume: Int
    let muted: Bool

    private var symbolName: String {
        if muted || volume == 0 { return "speaker.slash.fill" }
        if volume < 34 { return "speaker.wave.1.fill" }
        if volume < 68 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private var progress: CGFloat {
        muted ? 0 : CGFloat(max(0, min(100, volume))) / 100.0
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbolName)
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(muted ? Color(red: 1.0, green: 0.32, blue: 0.38) : .white)
                .frame(width: 22, alignment: .center)

            GeometryReader { geo in
                let w = geo.size.width
                let barH: CGFloat = 4.5
                let fillW = progress > 0 ? max(barH, w * progress) : 0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                        .frame(height: barH)
                    if fillW > 0 {
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: muted
                                        ? [Color.red, Color.red]
                                        : [
                                            Color(red: 0.984, green: 0.447, blue: 0.600),
                                            Color(red: 0.486, green: 0.525, blue: 0.976),
                                        ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: fillW, height: barH)
                    }
                }
                .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(height: 16)

            Text(muted ? "静音" : "\(volume)%")
                .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.94))
                .frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(width: 276, height: 46)
        .background(
            ZStack {
                Capsule()
                    .fill(Color(red: 0.065, green: 0.075, blue: 0.115).opacity(0.90))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.10), Color.white.opacity(0.01)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.28), Color.white.opacity(0.09)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.42), radius: 14, x: 0, y: 6)
    }
}

private struct SeekPillView: View {
    let delta: Double
    let current: Double
    let duration: Double
    let committed: Bool

    private var rounded: Int { Int(round(delta)) }

    private var iconName: String {
        if committed { return "checkmark.circle.fill" }
        if rounded > 0 { return "forward.fill" }
        if rounded < 0 { return "backward.fill" }
        return "minus.circle"
    }

    private var iconColor: Color {
        if committed { return Color(red: 0.196, green: 0.843, blue: 0.294) }
        if rounded > 0 { return Color(red: 0.984, green: 0.447, blue: 0.600) }
        if rounded < 0 { return Color(red: 0.376, green: 0.647, blue: 0.980) }
        return Color.white.opacity(0.55)
    }

    private var rightText: String {
        if duration > 1 {
            let target = max(0, min(duration, current + delta))
            return committed
                ? "已跳转至 \(formatClock(target))"
                : "\(formatClock(target)) / \(formatClock(duration))"
        }
        if committed { return "已跳转 \(formatSignedDelta(delta))" }
        return rounded == 0 ? "松手取消" : "松手精准跳转"
    }

    private var minLabel: String { duration > 1 ? formatClock(0) : "-3:00" }
    private var maxLabel: String { duration > 1 ? formatClock(duration) : "+3:00" }

    private var accentGradient: LinearGradient {
        LinearGradient(
            colors: rounded < 0
                ? [Color(red: 0.220, green: 0.741, blue: 0.973), Color(red: 0.376, green: 0.647, blue: 0.980)]
                : [Color(red: 0.984, green: 0.447, blue: 0.600), Color(red: 0.659, green: 0.333, blue: 0.969)],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(iconColor)
                Text(formatSignedDelta(delta))
                    .font(.system(size: 16, weight: .bold).monospacedDigit())
                    .foregroundStyle(rounded == 0 ? Color.white.opacity(0.55) : .white)
                Spacer()
                Text(rightText)
                    .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.76))
            }

            HStack(spacing: 8) {
                Text(minLabel)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.46))
                    .frame(width: 38, alignment: .leading)

                GeometryReader { geo in
                    let w = geo.size.width
                    let h = geo.size.height
                    let barH: CGFloat = 4.5

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.16))
                            .frame(height: barH)

                        if duration > 1 {
                            let baseRatio = CGFloat(max(0, min(1, current / duration)))
                            let targetRatio = CGFloat(max(0, min(1, (current + delta) / duration)))
                            let startX = min(baseRatio, targetRatio) * w
                            let segW = max(3, abs(targetRatio - baseRatio) * w)
                            let thumbX = max(5, min(w - 5, targetRatio * w))

                            Capsule()
                                .fill(Color.white.opacity(0.45))
                                .frame(width: 2, height: barH + 5)
                                .offset(x: max(0, min(w - 2, baseRatio * w - 1)))

                            Capsule()
                                .fill(accentGradient)
                                .frame(width: segW, height: barH)
                                .offset(x: startX)

                            Circle()
                                .fill(.white)
                                .frame(width: 10, height: 10)
                                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                                .offset(x: thumbX - 5)
                        } else {
                            let mid = w / 2.0
                            let rel = CGFloat(max(-1.0, min(1.0, delta / 180.0)))
                            let targetX = mid + rel * (mid - 5)
                            let leftX = min(mid, targetX)
                            let segW = max(2, abs(targetX - mid))

                            Capsule()
                                .fill(Color.white.opacity(0.45))
                                .frame(width: 2, height: barH + 5)
                                .offset(x: mid - 1)

                            Capsule()
                                .fill(accentGradient)
                                .frame(width: segW, height: barH)
                                .offset(x: leftX)

                            Circle()
                                .fill(.white)
                                .frame(width: 10, height: 10)
                                .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                                .offset(x: targetX - 5)
                        }
                    }
                    .frame(height: h, alignment: .center)
                }
                .frame(height: 16)

                Text(maxLabel)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.46))
                    .frame(width: 38, alignment: .trailing)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .frame(width: 396, height: 72)
        .background(
            ZStack {
                shape.fill(Color(red: 0.065, green: 0.075, blue: 0.115).opacity(0.90))
                shape.fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.10), Color.white.opacity(0.01)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        )
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.28), Color.white.opacity(0.09)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
        )
        .shadow(color: Color.black.opacity(0.44), radius: 16, x: 0, y: 7)
    }
}

private struct NoticePillView: View {
    let text: String

    private var symbolName: String {
        text.hasPrefix("输入法") ? "globe" : "cursorarrow.motionlines"
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color(red: 0.40, green: 0.84, blue: 1.0))
            Text(text)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
        }
        .padding(.horizontal, 20)
        .frame(height: 46)
        .frame(minWidth: 220, maxWidth: 340)
        .background(
            ZStack {
                Capsule()
                    .fill(Color(red: 0.065, green: 0.075, blue: 0.115).opacity(0.92))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.11), Color.white.opacity(0.01)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.30), Color.white.opacity(0.10)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: Color.black.opacity(0.42), radius: 14, x: 0, y: 6)
    }
}

private struct OSDCanvasView: View {
    @ObservedObject var model: OSDModel

    var body: some View {
        ZStack {
            switch model.mode {
            case .volume:
                VolumePillView(volume: model.volume, muted: model.muted)
            case .seek:
                SeekPillView(
                    delta: model.delta,
                    current: model.current,
                    duration: model.duration,
                    committed: model.committed
                )
            case .notice:
                NoticePillView(text: model.label)
            }
        }
        .padding(32)
        .background(Color.clear)
    }
}

// MARK: - Borderless Transparent NSPanel Controller

@MainActor
final class FloatingOSDController {
    private let pad: CGFloat = 32
    private let model = OSDModel()
    private let panel: NSPanel
    private let hostingView: NSHostingView<OSDCanvasView>
    private var hideTimer: Timer?
    private var visible = false

    init() {
        let initW: CGFloat = 276 + pad * 2
        let initH: CGFloat = 46 + pad * 2
        let rect = NSRect(x: 0, y: 0, width: initW, height: initH)

        panel = NSPanel(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.alphaValue = 0

        hostingView = NSHostingView(rootView: OSDCanvasView(model: model))
        hostingView.frame = rect
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.isOpaque = false
        panel.contentView = hostingView
    }

    private func targetScreen(for payload: OSDPayload) -> NSScreen {
        if let dx = payload.displayX, let dy = payload.displayY, let dw = payload.displayW, let dh = payload.displayH, dw > 100, dh > 100 {
            let primaryH = NSScreen.screens.first?.frame.height ?? 900
            let cocoaY = primaryH - dy - dh
            let center = NSPoint(x: dx + dw / 2, y: cocoaY + dh / 2)
            if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return match
            }
        }
        let mouse = NSEvent.mouseLocation
        if let underMouse = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return underMouse
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }

    private func positionPanel(pillW: CGFloat, pillH: CGFloat, bottom: Bool, payload: OSDPayload) {
        let screen = targetScreen(for: payload)
        let sf = screen.frame
        let winW = pillW + pad * 2
        let winH = pillH + pad * 2
        let x = sf.origin.x + (sf.width - winW) / 2.0
        let y = bottom ? (sf.origin.y + 84 - pad) : (sf.origin.y + sf.height - pillH - 46 - pad)

        panel.setFrame(NSRect(x: x, y: y, width: winW, height: winH), display: true)
        hostingView.frame = NSRect(x: 0, y: 0, width: winW, height: winH)
    }

    func handle(_ p: OSDPayload) {
        switch p.kind {
        case "volume":
            model.mode = .volume
            model.volume = max(0, min(100, p.value ?? 50))
            model.muted = p.muted ?? false
            positionPanel(pillW: 276, pillH: 46, bottom: false, payload: p)
            presentAndScheduleHide(delay: 1.35)
        case "seek":
            model.mode = .seek
            model.delta = p.delta ?? 0
            model.current = p.current ?? 0
            model.duration = p.duration ?? 0
            model.committed = p.committed ?? false
            positionPanel(pillW: 396, pillH: 72, bottom: true, payload: p)
            presentAndScheduleHide(delay: model.committed ? 0.85 : 2.2)
        case "notice":
            model.mode = .notice
            model.label = p.label ?? ""
            positionPanel(pillW: 320, pillH: 46, bottom: false, payload: p)
            presentAndScheduleHide(delay: 1.4)
        case "switch-input":
            if let switchedName = switchInputSource() {
                model.mode = .notice
                model.label = "输入法 · \(switchedName)"
                positionPanel(pillW: 260, pillH: 46, bottom: false, payload: p)
                presentAndScheduleHide(delay: 1.1)
            }
        case "hide":
            hideNow()
        default:
            break
        }
    }

    private func switchInputSource() -> String? {
        let currentRef = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let curID: String
        if let rawID = TISGetInputSourceProperty(currentRef, kTISPropertyInputSourceID) {
            curID = Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String
        } else {
            curID = ""
        }
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsSelectCapable as String: true,
            kTISPropertyInputSourceIsEnabled as String: true,
        ]
        guard let cfList = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource],
              !cfList.isEmpty else {
            return nil
        }
        let curIdx = cfList.firstIndex(where: { src in
            guard let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return false }
            let sid = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
            return sid == curID
        }) ?? -1
        let nextSrc = cfList[(curIdx + 1) % cfList.count]
        TISSelectInputSource(nextSrc)
        if let rawName = TISGetInputSourceProperty(nextSrc, kTISPropertyLocalizedName) {
            return Unmanaged<CFString>.fromOpaque(rawName).takeUnretainedValue() as String
        }
        return "已切换"
    }

    private func presentAndScheduleHide(delay: TimeInterval) {
        hideTimer?.invalidate()
        if !visible {
            visible = true
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                panel.animator().alphaValue = 1.0
            }
        } else {
            panel.orderFrontRegardless()
            panel.alphaValue = 1.0
        }
        hideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hideNow()
            }
        }
    }

    private func hideNow() {
        hideTimer?.invalidate()
        hideTimer = nil
        guard visible else { return }
        visible = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            self.panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                if self?.visible == false {
                    self?.panel.orderOut(nil)
                }
            }
        })
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = MainActor.assumeIsolated { FloatingOSDController() }

DispatchQueue.global(qos: .userInteractive).async {
    let decoder = JSONDecoder()
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8),
              let payload = try? decoder.decode(OSDPayload.self, from: data) else { continue }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                controller.handle(payload)
            }
        }
    }
    DispatchQueue.main.async {
        NSApp.terminate(nil)
    }
}

app.run()
