import QuartzCore
import SwiftUI
import UIKit

enum TrackpadTwoFingerScrub: Equatable {
    case none
    case volume(Int)
    case seek(Double)    // signed seconds delta (-180 ... +180)
    case pinch(Double)   // 2-finger cumulative zoom scale (1.0 = neutral)
    case space(Double)   // 3-finger horizontal Space glide (-1 ... +1)
    case mission(Double) // 3-finger vertical Mission Control / Exposé (-1 ... +1)
}

/// Native locked-120Hz ProMotion UIView trackpad:
/// - Runs a 120Hz CADisplayLink ONLY while fingers touch the glass (forces ProMotion into 8.33ms 120Hz)
/// - Single finger: coalesced 120Hz move, instant tap click, double-tap double-click, tap-and-drag
/// - Two fingers:
///   - Normal mode: quiet natural 2-finger scroll + explicit scrollEnd momentum + 2-finger tap right-click
///   - Fullscreen Media Gesture mode (`mediaGestureMode == true`):
///     - Vertical slide -> fine-grained 0..100% system volume scrub
///     - Horizontal slide -> smart non-linear seek preview (±180s full sweep), commit on finger lift
struct NativeTrackpadView: UIViewRepresentable {
    var accent: UIColor
    var enabled: Bool
    var mediaGestureMode: Bool
    var currentVolume: Int
    var sensitivity: Double = 1.45
    var onMove: (Double, Double) -> Void
    var onScroll: (Double, Double) -> Void
    var onScrollEnd: () -> Void
    var onDragStart: () -> Void
    var onDragEnd: () -> Void
    var onClick: (String) -> Void
    var onVolumeScrub: (Int) -> Void
    var onSeekScrub: (Double, Int) -> Void // (deltaSec, mode: 0=preview, 1=commit, 2=cancel)
    var onDockSwipe: (Double, Int, Int) -> Void // (originOffset, axis: 1=horiz 2=vert, phase: 1/2/4/8)
    var onPinchZoom: (Double, Int) -> Void // (deltaMag, phase: 1/2/4/8)
    var onScrubStateChange: (TrackpadTwoFingerScrub) -> Void

    func makeUIView(context: Context) -> TrackpadUIView {
        let view = TrackpadUIView()
        view.isMultipleTouchEnabled = true
        view.isExclusiveTouch = true
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: TrackpadUIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: TrackpadUIView) {
        view.accentColor = accent
        view.isEnabled = enabled
        view.mediaGestureMode = mediaGestureMode
        view.currentVolume = currentVolume
        view.sensitivity = sensitivity
        view.onMove = onMove
        view.onScroll = onScroll
        view.onScrollEnd = onScrollEnd
        view.onDragStart = onDragStart
        view.onDragEnd = onDragEnd
        view.onClick = onClick
        view.onVolumeScrub = onVolumeScrub
        view.onSeekScrub = onSeekScrub
        view.onDockSwipe = onDockSwipe
        view.onPinchZoom = onPinchZoom
        view.onScrubStateChange = onScrubStateChange
    }
}

final class TrackpadUIView: UIView {
    var accentColor: UIColor = .systemPink {
        didSet { updateGlowColor() }
    }
    var isEnabled: Bool = true {
        didSet { alpha = isEnabled ? 1.0 : 0.45 }
    }
    var mediaGestureMode: Bool = false
    var currentVolume: Int = 50
    var sensitivity: Double = 1.45
    var onMove: ((Double, Double) -> Void)?
    var onScroll: ((Double, Double) -> Void)?
    var onScrollEnd: (() -> Void)?
    var onDragStart: (() -> Void)?
    var onDragEnd: (() -> Void)?
    var onClick: ((String) -> Void)?
    var onVolumeScrub: ((Int) -> Void)?
    var onSeekScrub: ((Double, Int) -> Void)?
    var onDockSwipe: ((Double, Int, Int) -> Void)?
    var onPinchZoom: ((Double, Int) -> Void)?
    var onScrubStateChange: ((TrackpadTwoFingerScrub) -> Void)?

    private enum TwoFingerAxis {
        case undecided
        case volume
        case seek
    }

    private enum TwoFingerNormalMode {
        case undecided
        case scroll
        case pinch
    }

    private var activeTouches: [ObjectIdentifier: CGPoint] = [:]
    private var centroid: CGPoint = .zero
    private var touchOrigin: CGPoint = .zero
    private var moveUnlocked: Bool = false
    private let touchDownAnchorPt: CGFloat = 2.2
    private var twoFingerOrigin: CGPoint = .zero
    private var twoFingerAxis: TwoFingerAxis = .undecided
    private var twoFingerNormalMode: TwoFingerNormalMode = .undecided
    private var twoFingerStartSpan: CGFloat = 0
    private var twoFingerLastSpan: CGFloat = 0
    private var pinchBeganSent: Bool = false
    private var pinchScale: Double = 1.0
    private var pendingPinchMag: Double = 0
    private var lastPinchSendTime: TimeInterval = 0
    private var volumeStartValue: Int = 50
    private var lastSentVolume: Int = -1
    private var lastSentSeekSec: Int = Int.min
    private var currentSeekDelta: Double = 0

    // 3-finger real-time macOS DockSwipe (Spaces & Mission Control)
    private var threeFingerOrigin: CGPoint = .zero
    private var threeFingerAxis: Int = 0 // 0=undecided, 1=horiz Spaces, 2=vert Mission Control
    private var threeFingerOffset: Double = 0
    private var threeFingerBeganSent: Bool = false
    private var threeFingerStartTime: TimeInterval = 0
    private var lastDockSendTime: TimeInterval = 0
    private var suppressUntilAllLifted: Bool = false

    private var totalDistance: CGFloat = 0
    private var maxFingers = 0
    private var didScroll = false
    private var startTime: TimeInterval = 0
    private var lastTime: TimeInterval = 0
    private var lastTapEndTime: TimeInterval = 0
    private var tapDragArmed = false
    private var isTapDragging = false
    private var isLongPressDragging = false
    private var longPressWork: DispatchWorkItem?
    private let longPressHoldSec: TimeInterval = 0.38
    private var smoothSpeed: Double = 0

    private var pendingMoveX: Double = 0
    private var pendingMoveY: Double = 0
    private var pendingScrollX: Double = 0
    private var pendingScrollY: Double = 0

    private var displayLink: CADisplayLink?
    private let glowLayer = CAGradientLayer()

    #if targetEnvironment(macCatalyst)
    private var macHoverGR: UIHoverGestureRecognizer?
    private var macScrollGR: UIPanGestureRecognizer?
    private var macRightClickGR: UITapGestureRecognizer?
    private var lastMacHoverPt: CGPoint?
    private var lastMacHoverTime: TimeInterval = 0
    private var macHoverSpeed: Double = 0
    private var macPrimaryDown: Bool = false
    private var macDidScroll: Bool = false
    private var macLastClickTime: TimeInterval = 0
    #endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = true
        setupGlow()
        setupDisplayLink()
        #if targetEnvironment(macCatalyst)
        setupMacPointerGestures()
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private func setupMacPointerGestures() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleMacHover(_:)))
        addGestureRecognizer(hover)
        macHoverGR = hover

        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleMacScroll(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.allowedTouchTypes = []
        addGestureRecognizer(scroll)
        macScrollGR = scroll

        let rightTap = UITapGestureRecognizer(target: self, action: #selector(handleMacRightClick(_:)))
        rightTap.numberOfTapsRequired = 1
        rightTap.buttonMaskRequired = .secondary
        addGestureRecognizer(rightTap)
        macRightClickGR = rightTap
    }

    @objc private func handleMacHover(_ g: UIHoverGestureRecognizer) {
        guard isEnabled else {
            lastMacHoverPt = nil
            moveGlow(to: .zero, visible: false)
            return
        }
        if macPrimaryDown { return }
        let pt = g.location(in: self)
        let now = CACurrentMediaTime()

        switch g.state {
        case .began:
            lastMacHoverPt = pt
            lastMacHoverTime = now
            macHoverSpeed = 0
            moveGlow(to: pt, visible: true)
        case .changed:
            moveGlow(to: pt, visible: true)
            guard let prev = lastMacHoverPt else {
                lastMacHoverPt = pt
                lastMacHoverTime = now
                return
            }
            let rawDx = Double(pt.x - prev.x)
            let rawDy = Double(pt.y - prev.y)
            let dt = max(6.0, min(40.0, (now - lastMacHoverTime) * 1000.0))
            lastMacHoverPt = pt
            lastMacHoverTime = now

            let dist = hypot(rawDx, rawDy)
            guard dist > 0.01, dist < 160.0 else { return }
            let instSpeed = min(4.2, dist / dt)
            macHoverSpeed = macHoverSpeed * 0.78 + instSpeed * 0.22
            let curve = 0.85 + 1.25 * pow(macHoverSpeed, 1.15) + 0.45 * macHoverSpeed
            let gain = min(6.0, curve * sensitivity)
            onMove?(rawDx * gain, rawDy * gain)
        case .ended, .cancelled, .failed:
            lastMacHoverPt = nil
            macHoverSpeed = 0
            moveGlow(to: pt, visible: false)
        default:
            break
        }
    }

    @objc private func handleMacScroll(_ g: UIPanGestureRecognizer) {
        guard isEnabled else { return }
        switch g.state {
        case .began:
            macDidScroll = false
            g.setTranslation(.zero, in: self)
        case .changed:
            let delta = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            let dx = Double(delta.x) * 1.6
            let dy = Double(delta.y) * 1.6
            if hypot(dx, dy) > 0.25 {
                macDidScroll = true
                onScroll?(dx, dy)
            }
        case .ended, .cancelled, .failed:
            if macDidScroll {
                macDidScroll = false
                onScrollEnd?()
            }
        default:
            break
        }
    }

    @objc private func handleMacRightClick(_ g: UITapGestureRecognizer) {
        guard isEnabled, g.state == .ended else { return }
        onClick?("right")
    }
    #endif

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        longPressWork?.cancel()
        displayLink?.invalidate()
    }

    private func cancelLongPressTimer() {
        longPressWork?.cancel()
        longPressWork = nil
    }

    private func scheduleLongPressDrag() {
        cancelLongPressTimer()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.activeTouches.count == 1,
                  self.maxFingers == 1,
                  !self.suppressUntilAllLifted,
                  !self.moveUnlocked,
                  !self.isTapDragging,
                  !self.isLongPressDragging,
                  self.totalDistance < 6.0 else {
                return
            }
            self.isLongPressDragging = true
            self.tapDragArmed = false
            self.moveUnlocked = true
            self.centroid = self.currentCentroid()
            self.smoothSpeed = 0
            Haptics.shared.click()
            self.onDragStart?()
        }
        longPressWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + longPressHoldSec, execute: work)
    }

    private func setupDisplayLink() {
        let link = CADisplayLink(target: self, selector: #selector(onVsync))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func onVsync() {
        if abs(pendingMoveX) > 0.01 || abs(pendingMoveY) > 0.01 {
            let dx = pendingMoveX
            let dy = pendingMoveY
            pendingMoveX = 0
            pendingMoveY = 0
            onMove?(dx, dy)
        }
        if abs(pendingScrollX) > 0.01 || abs(pendingScrollY) > 0.01 {
            let dx = pendingScrollX
            let dy = pendingScrollY
            pendingScrollX = 0
            pendingScrollY = 0
            onScroll?(dx, dy)
        }
        if activeTouches.isEmpty {
            displayLink?.isPaused = true
        }
    }

    private func setupGlow() {
        glowLayer.type = .radial
        glowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        glowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        glowLayer.bounds = CGRect(x: 0, y: 0, width: 140, height: 140)
        glowLayer.cornerRadius = 70
        glowLayer.opacity = 0
        updateGlowColor()
        layer.addSublayer(glowLayer)
    }

    private func updateGlowColor() {
        glowLayer.colors = [
            accentColor.withAlphaComponent(0.42).cgColor,
            accentColor.withAlphaComponent(0.0).cgColor,
        ]
    }

    private func moveGlow(to point: CGPoint, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glowLayer.position = point
        glowLayer.opacity = visible ? 1 : 0
        CATransaction.commit()
    }

    private func currentCentroid() -> CGPoint {
        guard !activeTouches.isEmpty else { return .zero }
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        for pt in activeTouches.values {
            sx += pt.x
            sy += pt.y
        }
        let n = CGFloat(activeTouches.count)
        return CGPoint(x: sx / n, y: sy / n)
    }

    private func currentTwoFingerSpan() -> CGFloat {
        guard activeTouches.count == 2 else { return 0 }
        var it = activeTouches.values.makeIterator()
        guard let p1 = it.next(), let p2 = it.next() else { return 0 }
        return hypot(p2.x - p1.x, p2.y - p1.y)
    }

    /// Smart non-linear seek curve:
    /// - Fine slow drag (10% width) -> ±5.6s (razor-sharp fine tuning)
    /// - Half width (50%) -> ±54s (~1 min)
    /// - Full edge-to-edge sweep (100%) -> ±180s (3 min, perfect for skipping intros/ads)
    private func smartSeekSeconds(forDx dx: Double) -> Double {
        let span = max(240.0, Double(bounds.width) * 0.86)
        let u = max(-1.0, min(1.0, dx / span))
        let mag = abs(u)
        let raw = 45.0 * mag + 135.0 * pow(mag, 2.1)
        if raw < 1.5 { return 0 }
        return (u >= 0 ? 1.0 : -1.0) * raw
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isEnabled else { return }
        #if targetEnvironment(macCatalyst)
        if event?.buttonMask.contains(.secondary) == true { return }
        macPrimaryDown = true
        #endif
        let now = CACurrentMediaTime()
        let touchTime = touches.first?.timestamp ?? now
        let prevCount = activeTouches.count
        for t in touches {
            activeTouches[ObjectIdentifier(t)] = t.preciseLocation(in: self)
        }
        let c = currentCentroid()
        if prevCount == 0 {
            centroid = c
            touchOrigin = c
            moveUnlocked = false
            totalDistance = 0
            maxFingers = activeTouches.count
            didScroll = false
            twoFingerAxis = .undecided
            twoFingerNormalMode = .undecided
            pinchBeganSent = false
            pendingPinchMag = 0
            currentSeekDelta = 0
            lastSentVolume = -1
            lastSentSeekSec = Int.min
            threeFingerAxis = 0
            threeFingerOffset = 0
            threeFingerBeganSent = false
            suppressUntilAllLifted = false
            tapDragArmed = (activeTouches.count == 1 && (now - lastTapEndTime) < 0.26)
            isTapDragging = false
            isLongPressDragging = false
            startTime = now
            lastTime = touchTime
            smoothSpeed = 0
            pendingMoveX = 0
            pendingMoveY = 0
            pendingScrollX = 0
            pendingScrollY = 0
            displayLink?.isPaused = false
            Haptics.shared.prepare()
            if activeTouches.count == 1 {
                scheduleLongPressDrag()
            }
        } else {
            cancelLongPressTimer()
            centroid = c
            touchOrigin = c
            moveUnlocked = false
            lastTime = touchTime
            pendingMoveX = 0
            pendingMoveY = 0
            maxFingers = max(maxFingers, activeTouches.count)
            tapDragArmed = false
        }

        // Entering 2-finger touch: anchor origin for Volume/Seek scrubbing & Scroll/Pinch classification
        if prevCount < 2 && activeTouches.count == 2 && !suppressUntilAllLifted {
            twoFingerOrigin = c
            twoFingerAxis = .undecided
            twoFingerNormalMode = .undecided
            twoFingerStartSpan = currentTwoFingerSpan()
            twoFingerLastSpan = twoFingerStartSpan
            pinchBeganSent = false
            pinchScale = 1.0
            pendingPinchMag = 0
            lastPinchSendTime = now
            volumeStartValue = currentVolume
            lastSentVolume = -1
            lastSentSeekSec = Int.min
            currentSeekDelta = 0
        }

        // Entering 3-finger touch: cleanly hand off to native macOS Spaces / Mission Control glide
        if prevCount < 3 && activeTouches.count >= 3 {
            if didScroll {
                didScroll = false
                pendingScrollX = 0
                pendingScrollY = 0
                onScrollEnd?()
            }
            if pinchBeganSent {
                pinchBeganSent = false
                pendingPinchMag = 0
                twoFingerNormalMode = .undecided
                onPinchZoom?(0, 8) // cancel tentative pinch
                onScrubStateChange?(.none)
            }
            if twoFingerAxis == .seek {
                onSeekScrub?(0, 2) // cancel tentative seek
            }
            if twoFingerAxis != .undecided {
                twoFingerAxis = .undecided
                onScrubStateChange?(.none)
            }
            if isTapDragging || isLongPressDragging {
                isTapDragging = false
                isLongPressDragging = false
                onDragEnd?()
            }
            cancelLongPressTimer()
            pendingMoveX = 0
            pendingMoveY = 0
            threeFingerOrigin = c
            threeFingerAxis = 0
            threeFingerOffset = 0
            threeFingerBeganSent = false
            threeFingerStartTime = now
            lastDockSendTime = 0
            suppressUntilAllLifted = true
        }
        moveGlow(to: c, visible: true)
    }

    /// Processes a single-finger touch sample with:
    /// 1. Same-clock hardware `UITouch.timestamp` dt (eliminates first-frame acceleration spike)
    /// 2. 2.2pt touch-down anchor (absorbs fingertip contact-patch flattening so lift+retouch NEVER jumps!)
    /// 3. Smooth Apple Magic Trackpad curve (ultra-precise ~1.0x at micro-crawl, effortless flick across 4K)
    private func processSingleFingerSample(pt: CGPoint, timestamp: TimeInterval) {
        if !moveUnlocked {
            let fromOrigin = hypot(pt.x - touchOrigin.x, pt.y - touchOrigin.y)
            totalDistance = max(totalDistance, fromOrigin)
            if fromOrigin < touchDownAnchorPt {
                centroid = pt
                lastTime = timestamp
                return
            }
            // Crossed anchor threshold: unlock cleanly from current position with ZERO deadzone jump!
            cancelLongPressTimer()
            moveUnlocked = true
            centroid = pt
            lastTime = timestamp
            smoothSpeed = 0
            return
        }

        let rawDx = Double(pt.x - centroid.x)
        let rawDy = Double(pt.y - centroid.y)
        let dt = max(6.0, min(40.0, (timestamp - lastTime) * 1000.0))
        let dist = hypot(rawDx, rawDy)
        centroid = pt
        lastTime = timestamp

        // Reject impossible single-sample touch sensor glitches
        guard maxFingers == 1, dist > 0.001, dist < 120.0 else { return }
        totalDistance += CGFloat(dist)

        #if targetEnvironment(macCatalyst)
        // On Mac Catalyst, light hover moves the cursor — so pressing & moving immediately drags!
        if !isTapDragging && !isLongPressDragging && totalDistance > 4.0 {
            cancelLongPressTimer()
            isTapDragging = true
            tapDragArmed = false
            onDragStart?()
        }
        #else
        if tapDragArmed && !isTapDragging && !isLongPressDragging && totalDistance > 5.0 {
            cancelLongPressTimer()
            isTapDragging = true
            tapDragArmed = false
            Haptics.shared.click()
            onDragStart?()
        }
        #endif

        let instSpeed = min(4.2, dist / dt)
        smoothSpeed = smoothSpeed * 0.80 + instSpeed * 0.20
        let curve = 0.72 + 1.55 * pow(smoothSpeed, 1.25) + 0.65 * smoothSpeed
        let gain = min(7.2, curve * sensitivity)
        pendingMoveX += rawDx * gain
        pendingMoveY += rawDy * gain
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard isEnabled, !activeTouches.isEmpty else { return }

        // Single-finger: sample all 120Hz coalesced touches for sub-frame precision
        if !suppressUntilAllLifted, activeTouches.count == 1, let single = touches.first,
           let coalesced = event?.coalescedTouches(for: single), !coalesced.isEmpty {
            for ct in coalesced {
                processSingleFingerSample(pt: ct.preciseLocation(in: self), timestamp: ct.timestamp)
            }
            activeTouches[ObjectIdentifier(single)] = centroid
            moveGlow(to: centroid, visible: true)
            return
        }

        for t in touches {
            activeTouches[ObjectIdentifier(t)] = t.preciseLocation(in: self)
        }
        maxFingers = max(maxFingers, activeTouches.count)
        let c = currentCentroid()
        let rawDx = Double(c.x - centroid.x)
        let rawDy = Double(c.y - centroid.y)
        let now = CACurrentMediaTime()
        let touchTime = touches.first?.timestamp ?? now
        let dist = hypot(rawDx, rawDy)
        if activeTouches.count > 1 {
            totalDistance += CGFloat(dist)
            centroid = c
            lastTime = touchTime
        }
        moveGlow(to: c, visible: true)

        if activeTouches.count >= 3 {
            let totalDx = Double(c.x - threeFingerOrigin.x)
            let totalDy = Double(c.y - threeFingerOrigin.y)
            if threeFingerAxis == 0 {
                if hypot(totalDx, totalDy) >= 10.0 {
                    threeFingerAxis = abs(totalDx) >= abs(totalDy) ? 1 : 2
                    threeFingerBeganSent = true
                    lastDockSendTime = now
                    Haptics.shared.tick()
                    onDockSwipe?(0, threeFingerAxis, 1) // phase 1 = Began
                }
            }
            if threeFingerAxis != 0 {
                let offset: Double
                if threeFingerAxis == 1 {
                    let span = max(150.0, Double(bounds.width) * 0.52)
                    // Natural trackpad direction: 3-finger left (-dx) -> +offset (Right Space), right (+dx) -> -offset (Left Space)
                    offset = max(-1.25, min(1.25, -totalDx / span))
                } else {
                    let span = max(130.0, Double(bounds.height) * 0.44)
                    // 3-finger up (-dy) -> +offset (Mission Control), down (+dy) -> -offset (App Exposé)
                    offset = max(-1.25, min(1.25, -totalDy / span))
                }
                threeFingerOffset = offset
                if now - lastDockSendTime >= 0.011 {
                    lastDockSendTime = now
                    onDockSwipe?(offset, threeFingerAxis, 2) // phase 2 = Changed
                }
                onScrubStateChange?(threeFingerAxis == 1 ? .space(offset) : .mission(offset))
            }
            return
        }

        if suppressUntilAllLifted {
            return
        }

        if activeTouches.count == 2 {
            if mediaGestureMode {
                let totalDx = Double(c.x - twoFingerOrigin.x)
                let totalDy = Double(c.y - twoFingerOrigin.y)
                if twoFingerAxis == .undecided {
                    if hypot(totalDx, totalDy) >= 8.0 {
                        if abs(totalDy) >= abs(totalDx) * 1.15 {
                            twoFingerAxis = .volume
                            volumeStartValue = currentVolume
                        } else {
                            twoFingerAxis = .seek
                        }
                    }
                }
                switch twoFingerAxis {
                case .volume:
                    // Slide UP (-totalDy) = louder, full 240pt sweep = 100%
                    let span = max(180.0, min(280.0, Double(bounds.height) * 0.72))
                    let deltaPct = (-totalDy / span) * 100.0
                    let target = max(0, min(100, Int(round(Double(volumeStartValue) + deltaPct))))
                    if target != lastSentVolume {
                        lastSentVolume = target
                        onVolumeScrub?(target)
                        onScrubStateChange?(.volume(target))
                    }
                case .seek:
                    let deltaSec = smartSeekSeconds(forDx: totalDx)
                    let rounded = Int(round(deltaSec))
                    currentSeekDelta = Double(rounded)
                    if rounded != lastSentSeekSec {
                        lastSentSeekSec = rounded
                        onSeekScrub?(currentSeekDelta, 0) // 0 = live preview
                        onScrubStateChange?(.seek(currentSeekDelta))
                    }
                case .undecided:
                    break
                }
            } else {
                // Normal 2-finger mode: cleanly distinguish Pinch-to-Zoom vs Page Scroll (just like Magic Trackpad)
                let span = currentTwoFingerSpan()
                let spanChange = abs(span - twoFingerStartSpan)
                let panDist = hypot(c.x - twoFingerOrigin.x, c.y - twoFingerOrigin.y)

                if twoFingerNormalMode == .undecided {
                    if spanChange >= 14.0 && spanChange > panDist * 1.15 {
                        twoFingerNormalMode = .pinch
                        twoFingerLastSpan = span
                        pinchBeganSent = true
                        pinchScale = 1.0
                        pendingPinchMag = 0
                        lastPinchSendTime = now
                        Haptics.shared.tick()
                        onPinchZoom?(0, 1) // phase 1 = Began
                    } else if panDist >= 9.0 {
                        twoFingerNormalMode = .scroll
                    }
                }

                switch twoFingerNormalMode {
                case .pinch:
                    if twoFingerLastSpan > 12.0 {
                        let rawDelta = Double((span - twoFingerLastSpan) / max(105.0, twoFingerLastSpan)) * 1.25
                        let clamped = max(-0.28, min(0.28, rawDelta))
                        twoFingerLastSpan = span
                        if abs(clamped) > 0.0005 {
                            pendingPinchMag += clamped
                            pinchScale = max(0.2, min(5.0, pinchScale * (1.0 + clamped)))
                            onScrubStateChange?(.pinch(pinchScale))
                            if now - lastPinchSendTime >= 0.008 {
                                let deltaToSend = pendingPinchMag
                                pendingPinchMag = 0
                                lastPinchSendTime = now
                                onPinchZoom?(deltaToSend, 2) // phase 2 = Changed
                            }
                        }
                    }
                case .scroll:
                    if dist > 0.2 {
                        didScroll = true
                        pendingScrollX += rawDx * 2.4
                        pendingScrollY += rawDy * 2.4
                    }
                case .undecided:
                    break
                }
            }
        } else if maxFingers == 1 {
            processSingleFingerSample(pt: c, timestamp: touchTime)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        cancelLongPressTimer()
        let prevCount = activeTouches.count
        for t in touches {
            activeTouches.removeValue(forKey: ObjectIdentifier(t))
        }
        // Flush pending scroll deltas ONLY (NEVER flush final <8ms finger-peel move jitter on lift!)
        if abs(pendingScrollX) > 0.01 || abs(pendingScrollY) > 0.01 {
            let sx = pendingScrollX
            let sy = pendingScrollY
            pendingScrollX = 0
            pendingScrollY = 0
            onScroll?(sx, sy)
        }
        pendingMoveX = 0
        pendingMoveY = 0

        if prevCount >= 3 && activeTouches.count < 3 {
            if threeFingerBeganSent {
                let axis = threeFingerAxis
                let offset = threeFingerOffset
                let elapsed = CACurrentMediaTime() - threeFingerStartTime
                threeFingerBeganSent = false
                threeFingerAxis = 0
                threeFingerOffset = 0
                onScrubStateChange?(.none)

                let quickFlick = !cancelled && elapsed < 0.30 && abs(offset) >= 0.09
                let commit = !cancelled && (abs(offset) >= 0.16 || quickFlick)
                if commit {
                    let boosted = (offset >= 0 ? 1.0 : -1.0) * max(abs(offset), 0.48)
                    Haptics.shared.click()
                    onDockSwipe?(boosted, axis, 4) // phase 4 = Ended
                } else {
                    onDockSwipe?(offset, axis, 8) // phase 8 = Cancelled (snaps cleanly back)
                }
            }
        }

        if prevCount >= 2 && activeTouches.count < 2 && !suppressUntilAllLifted {
            if didScroll {
                didScroll = false
                onScrollEnd?()
            }
            if pinchBeganSent {
                if !cancelled && abs(pendingPinchMag) > 0.001 {
                    onPinchZoom?(pendingPinchMag, 2)
                }
                pendingPinchMag = 0
                pinchBeganSent = false
                twoFingerNormalMode = .undecided
                onScrubStateChange?(.none)
                onPinchZoom?(0, cancelled ? 8 : 4) // 4 = Ended, 8 = Cancelled
            } else {
                twoFingerNormalMode = .undecided
            }
            if twoFingerAxis == .seek {
                let delta = currentSeekDelta
                twoFingerAxis = .undecided
                currentSeekDelta = 0
                lastSentSeekSec = Int.min
                onScrubStateChange?(.none)
                if !cancelled && abs(delta) >= 1 {
                    Haptics.shared.tap()
                    onSeekScrub?(delta, 1) // 1 = commit jump
                } else {
                    onSeekScrub?(0, 2) // 2 = cancel
                }
            } else if twoFingerAxis == .volume {
                twoFingerAxis = .undecided
                lastSentVolume = -1
                onScrubStateChange?(.none)
            }
        }

        if !activeTouches.isEmpty {
            centroid = currentCentroid()
            touchOrigin = centroid
            moveUnlocked = false
            return
        }
        #if targetEnvironment(macCatalyst)
        macPrimaryDown = false
        lastMacHoverPt = centroid
        lastMacHoverTime = CACurrentMediaTime()
        #endif
        moveUnlocked = false
        displayLink?.isPaused = true
        moveGlow(to: centroid, visible: false)

        if suppressUntilAllLifted {
            suppressUntilAllLifted = false
            tapDragArmed = false
            lastTapEndTime = 0
            return
        }
        if isTapDragging || isLongPressDragging {
            isTapDragging = false
            isLongPressDragging = false
            tapDragArmed = false
            lastTapEndTime = 0
            Haptics.shared.tap()
            onDragEnd?()
            return
        }
        tapDragArmed = false
        if cancelled { return }

        let now = CACurrentMediaTime()
        let elapsed = (now - startTime) * 1000.0
        if totalDistance < 12 && elapsed < 320 {
            if maxFingers == 1 {
                #if targetEnvironment(macCatalyst)
                if now - macLastClickTime <= 0.34 {
                    macLastClickTime = 0
                    onClick?("double")
                } else {
                    macLastClickTime = now
                    onClick?("left")
                }
                #else
                lastTapEndTime = now
                Haptics.shared.click()
                onClick?("left")
                #endif
            } else if maxFingers == 2 && elapsed < 260 {
                lastTapEndTime = 0
                Haptics.shared.rightClick()
                onClick?("right")
            }
        } else {
            lastTapEndTime = 0
        }
    }
}
