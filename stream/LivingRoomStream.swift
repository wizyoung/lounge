import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ObjectiveC.runtime
import ScreenCaptureKit
import VideoToolbox

// LivingRoomStream: ultra-low-latency macOS ScreenCaptureKit + VideoToolbox hardware HEVC (H.265) streamer
// + optional 48kHz Stereo AAC-LC system audio streamer (with automatic H.264 video fallback).
// Framing on stdout: [4-byte big-endian payloadLen][1-byte type][payload...]
//   type 0x01: UTF-8 JSON status/meta/error
//   type 0x02: H.264 SPS/PPS config: [2B width BE][2B height BE][2B spsLen BE][sps][2B ppsLen BE][pps]
//   type 0x03: Video frame (HVCC/AVCC): [1B flags (bit0=keyframe)][8B ptsUs BE][4-byte-len NALUs...]
//   type 0x04: HEVC (H.265) VPS/SPS/PPS config: [2B width BE][2B height BE][1B count][2B len BE + bytes]...
//   type 0x05: AAC-LC 48kHz stereo audio packet: [8B ptsUs BE][raw AAC access unit bytes...]
// Commands on stdin (newline-delimited JSON):
//   {"cmd":"keyframe"}
//   {"cmd":"audio","enabled":true}
//   {"cmd":"config","displayId":0,"maxWidth":1920,"fps":60,"bitrate":4500000,"audio":false}
//   {"cmd":"stop"}

private let stdoutWriteQueue = DispatchQueue(label: "livingroom.stream.stdout", qos: .userInteractive)

private func writeFrame(type: UInt8, body: Data) {
    stdoutWriteQueue.async {
        let payloadLen = UInt32(1 + body.count)
        var header = Data(capacity: 5)
        var lenBE = payloadLen.bigEndian
        withUnsafeBytes(of: &lenBE) { header.append(contentsOf: $0) }
        header.append(type)

        writeAll(fd: STDOUT_FILENO, data: header)
        if !body.isEmpty {
            writeAll(fd: STDOUT_FILENO, data: body)
        }
    }
}

private func writeAll(fd: Int32, data: Data) {
    data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        var remaining = data.count
        var offset = 0
        while remaining > 0 {
            let written = Darwin.write(fd, base.advanced(by: offset), remaining)
            if written <= 0 {
                if errno == EINTR { continue }
                Darwin.exit(0)
            }
            offset += written
            remaining -= written
        }
    }
}

private func sendJSON(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []) else { return }
    writeFrame(type: 0x01, body: data)
}

private func sendError(code: String, message: String) {
    sendJSON([
        "type": "error",
        "code": code,
        "message": message,
    ])
}

struct StreamParams {
    var displayID: UInt32 = 0
    var maxWidth: Int = 1920
    var fps: Int = 60
    var bitrate: Int = 4_500_000
    var audio: Bool = false
    var audioOnly: Bool = false
    var privacy: Bool = false
    var virtualDisplay: Bool = false
    var virtualWidth: Int = 540
    var virtualHeight: Int = 1080
    var virtualScale: Int = 2
}

// MARK: - Beta Dynamic Virtual Display (CGVirtualDisplay, Process-Bound Zero-Ghost Lifecycle)

private final class VirtualDisplayController {
    private static let displayName = "Lounge Virtual Display"
    private static let vendorID: UInt32 = 0x1337
    private static let productID: UInt32 = 0x4C4F
    private static let serialNum: UInt32 = 0x4C4F0001
    // Keep maxPixels and sizeInMillimeters constant across launches and orientation changes so macOS
    // deterministically derives one stable Display UUID and never accumulates duplicate ColorSync .icc files.
    private static let fixedMaxPixels: UInt32 = 3840
    private static let fixedSizeMillimeters = CGSize(width: 240, height: 240)

    private struct Runtime {
        typealias SetObjFn = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        typealias SetUIntFn = @convention(c) (AnyObject, Selector, UInt32) -> Void
        typealias SetSizeFn = @convention(c) (AnyObject, Selector, CGSize) -> Void
        typealias SetPointFn = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        typealias AllocRawFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        typealias InitDescRawFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
        typealias InitModeRawFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> UnsafeMutableRawPointer?
        typealias ApplyFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        typealias GetUIntFn = @convention(c) (AnyObject, Selector) -> UInt32

        let descCls: NSObject.Type
        let dispCls: NSObject.Type
        let settCls: NSObject.Type
        let modeCls: NSObject.Type
        let setObj: SetObjFn
        let setUInt: SetUIntFn
        let setSize: SetSizeFn
        let setPoint: SetPointFn
        let allocRaw: AllocRawFn
        let initDescRaw: InitDescRawFn
        let initModeRaw: InitModeRawFn
        let applySett: ApplyFn
        let getUInt: GetUIntFn

        init?() {
            guard let msgSend = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend"),
                  let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
                  let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
                  let settCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
                  let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
                return nil
            }
            self.descCls = descCls
            self.dispCls = dispCls
            self.settCls = settCls
            self.modeCls = modeCls
            self.setObj = unsafeBitCast(msgSend, to: SetObjFn.self)
            self.setUInt = unsafeBitCast(msgSend, to: SetUIntFn.self)
            self.setSize = unsafeBitCast(msgSend, to: SetSizeFn.self)
            self.setPoint = unsafeBitCast(msgSend, to: SetPointFn.self)
            self.allocRaw = unsafeBitCast(msgSend, to: AllocRawFn.self)
            self.initDescRaw = unsafeBitCast(msgSend, to: InitDescRawFn.self)
            self.initModeRaw = unsafeBitCast(msgSend, to: InitModeRawFn.self)
            self.applySett = unsafeBitCast(msgSend, to: ApplyFn.self)
            self.getUInt = unsafeBitCast(msgSend, to: GetUIntFn.self)
        }
    }

    private let opLock = NSLock()
    private let lock = NSLock()
    private let dispQueue = DispatchQueue(label: "livingroom.stream.virtualdisplay", qos: .userInteractive)
    private var displayObj: AnyObject?
    private var currentDisplayID: CGDirectDisplayID = 0
    private var currentW: UInt32 = 0
    private var currentH: UInt32 = 0
    private var currentHiDPI: Bool = true

    var activeDisplayID: CGDirectDisplayID {
        lock.withLock { currentDisplayID }
    }

    var isActive: Bool {
        lock.withLock { displayObj != nil && currentDisplayID != 0 }
    }

    /// Normalizes a phone viewport size to a macOS desktop-GUI-usable HiDPI logical resolution.
    /// Uses a 720pt minimum short edge so Chrome toolbars, extensions, and desktop websites
    /// never clip horizontally on portrait virtual displays while keeping 2x Retina HiDPI!
    static func normalizedLogicalSize(width rawW: Int, height rawH: Int) -> (UInt32, UInt32) {
        let wIn = Double(max(320, min(2560, rawW)))
        let hIn = Double(max(320, min(2560, rawH)))
        let minShort = 720.0
        let maxLong = 1920.0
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
        let finalW = UInt32(max(320, (Int(w.rounded()) / 2) * 2))
        let finalH = UInt32(max(320, (Int(h.rounded()) / 2) * 2))
        return (finalW, finalH)
    }

    func ensureDisplay(requestedWidth: Int, requestedHeight: Int, scale: Int) -> CGDirectDisplayID? {
        let (logicalW, logicalH) = Self.normalizedLogicalSize(width: requestedWidth, height: requestedHeight)
        let hiDPI = scale >= 2

        return opLock.withLock {
            guard let rt = Runtime() else { return nil }

            let existing: (AnyObject, CGDirectDisplayID, Bool)? = lock.withLock {
                guard let obj = displayObj, currentDisplayID != 0 else { return nil }
                let same = currentW == logicalW && currentH == logicalH && currentHiDPI == hiDPI
                return (obj, currentDisplayID, same)
            }
            if let (obj, did, same) = existing {
                if same && isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) {
                    return did
                }
                // Update the live CGVirtualDisplay in-place when resizing or rotating so WindowServer keeps
                // the same displayID & slot (zero duplicate UUID suffix, zero flicker, windows stay put).
                if let appliedID = applySettings(rt: rt, vdisp: obj, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI),
                   appliedID == did,
                   isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) {
                    lock.withLock {
                        if displayObj === obj {
                            currentW = logicalW
                            currentH = logicalH
                            currentHiDPI = hiDPI
                        }
                    }
                    return did
                }
            }

            // Destroy any previous virtual display and wait for WindowServer removal before creating a fresh one.
            teardownLocked()
            waitForVirtualDisplaysOffline(excluding: 0, maxWaitSeconds: 0.75)

            let created: (AnyObject, CGDirectDisplayID)? = autoreleasepool {
                let desc = rt.descCls.init()
                rt.setObj(desc, sel_registerName("setName:"), Self.displayName as NSString)
                rt.setObj(desc, sel_registerName("setQueue:"), dispQueue)
                rt.setUInt(desc, sel_registerName("setMaxPixelsWide:"), Self.fixedMaxPixels)
                rt.setUInt(desc, sel_registerName("setMaxPixelsHigh:"), Self.fixedMaxPixels)
                rt.setSize(desc, sel_registerName("setSizeInMillimeters:"), Self.fixedSizeMillimeters)
                rt.setUInt(desc, sel_registerName("setVendorID:"), Self.vendorID)
                rt.setUInt(desc, sel_registerName("setProductID:"), Self.productID)
                rt.setUInt(desc, sel_registerName("setSerialNum:"), Self.serialNum)
                rt.setPoint(desc, sel_registerName("setRedPrimary:"), CGPoint(x: 0.64, y: 0.33))
                rt.setPoint(desc, sel_registerName("setGreenPrimary:"), CGPoint(x: 0.30, y: 0.60))
                rt.setPoint(desc, sel_registerName("setBluePrimary:"), CGPoint(x: 0.15, y: 0.06))
                rt.setPoint(desc, sel_registerName("setWhitePoint:"), CGPoint(x: 0.3127, y: 0.3290))

                guard let rawDisp = rt.allocRaw(rt.dispCls, sel_registerName("alloc")),
                      let initDisp = rt.initDescRaw(rawDisp, sel_registerName("initWithDescriptor:"), desc) else {
                    return nil
                }
                // takeRetainedValue balances alloc/init +1 ownership so releasing displayObj destroys the display immediately!
                let vdisp = Unmanaged<AnyObject>.fromOpaque(initDisp).takeRetainedValue()
                guard let did = applySettings(rt: rt, vdisp: vdisp, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) else {
                    return nil
                }
                return (vdisp, did)
            }
            guard let (vdisp, did) = created else { return nil }

            lock.withLock {
                displayObj = vdisp
                currentDisplayID = did
                currentW = logicalW
                currentH = logicalH
                currentHiDPI = hiDPI
            }
            return did
        }
    }

    func teardown() {
        opLock.withLock {
            teardownLocked()
        }
    }

    private func teardownLocked() {
        let oldID: CGDirectDisplayID = autoreleasepool {
            let (old, did): (AnyObject?, CGDirectDisplayID) = lock.withLock {
                let o = displayObj
                let d = currentDisplayID
                displayObj = nil
                currentDisplayID = 0
                currentW = 0
                currentH = 0
                return (o, d)
            }
            withExtendedLifetime(old) {}
            return did
        }
        if oldID != 0 {
            waitForDisplayOffline(oldID, maxWaitSeconds: 0.6)
        }
    }

    private func applySettings(rt: Runtime, vdisp: AnyObject, logicalW: UInt32, logicalH: UInt32, hiDPI: Bool) -> CGDirectDisplayID? {
        let appliedID: CGDirectDisplayID? = autoreleasepool {
            guard let rawMode = rt.allocRaw(rt.modeCls, sel_registerName("alloc")),
                  let initMode = rt.initModeRaw(rawMode, sel_registerName("initWithWidth:height:refreshRate:"), logicalW, logicalH, 60.0) else {
                return nil
            }
            let mode = Unmanaged<AnyObject>.fromOpaque(initMode).takeRetainedValue()
            let settings = rt.settCls.init()
            rt.setUInt(settings, sel_registerName("setHiDPI:"), hiDPI ? 1 : 0)
            rt.setObj(settings, sel_registerName("setModes:"), [mode] as NSArray)
            guard rt.applySett(vdisp, sel_registerName("applySettings:"), settings) else {
                return nil
            }
            let did = rt.getUInt(vdisp, sel_registerName("displayID"))
            return did != 0 ? did : nil
        }
        guard let did = appliedID else { return nil }

        // Wait for WindowServer to bring the virtual display online, then deterministically lock the target mode!
        // Without waiting for CGDisplayCopyAllDisplayModes to populate HiDPI modes, macOS intermittently boots
        // virtual displays at 1x native pixel resolution (or restores a previously remembered WindowServer mode).
        for _ in 0..<25 {
            let b = CGDisplayBounds(did)
            if b.width >= 300 && b.height >= 300 {
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let expectedPxW = Int(logicalW) * (hiDPI ? 2 : 1)
        let expectedPxH = Int(logicalH) * (hiDPI ? 2 : 1)
        for _ in 0..<25 {
            if isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) {
                break
            }
            if let allModes = CGDisplayCopyAllDisplayModes(did, opts) as? [CGDisplayMode],
               let exactMode = allModes.first(where: {
                   $0.width == Int(logicalW) && $0.height == Int(logicalH)
                       && (hiDPI ? $0.pixelWidth == expectedPxW && $0.pixelHeight == expectedPxH : $0.pixelWidth == Int(logicalW) && $0.pixelHeight == Int(logicalH))
                       && $0.isUsableForDesktopGUI()
               }) ?? allModes.first(where: {
                   $0.width == Int(logicalW) && $0.height == Int(logicalH)
                       && (hiDPI ? $0.pixelWidth >= expectedPxW && $0.pixelHeight >= expectedPxH : $0.pixelWidth == Int(logicalW) && $0.pixelHeight == Int(logicalH))
               }) {
                var cfg: CGDisplayConfigRef?
                if CGBeginDisplayConfiguration(&cfg) == .success {
                    _ = CGConfigureDisplayWithDisplayMode(cfg, did, exactMode, nil)
                    _ = CGCompleteDisplayConfiguration(cfg, .forSession)
                }
                Thread.sleep(forTimeInterval: 0.12)
                if isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) {
                    break
                }
            } else {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        repositionAdjacentToRightmostPhysicalDisplay(did)
        return did
    }

    private func isDisplayModeReady(_ did: CGDirectDisplayID, logicalW: UInt32, logicalH: UInt32, hiDPI: Bool) -> Bool {
        let bounds = CGDisplayBounds(did)
        guard Int(bounds.width.rounded()) == Int(logicalW),
              Int(bounds.height.rounded()) == Int(logicalH),
              let curMode = CGDisplayCopyDisplayMode(did),
              curMode.width == Int(logicalW),
              curMode.height == Int(logicalH) else {
            return false
        }
        if hiDPI {
            return curMode.pixelWidth >= Int(logicalW * 2) && curMode.pixelHeight >= Int(logicalH * 2)
        }
        return curMode.pixelWidth == Int(logicalW) && curMode.pixelHeight == Int(logicalH)
    }

    private func repositionAdjacentToRightmostPhysicalDisplay(_ did: CGDirectDisplayID) {
        // Place the virtual display cleanly adjacent to the rightmost physical display's right edge so ZERO
        // physical monitors overhang above or below it (prevents macOS ScreenCaptureKit's multi-monitor wedge
        // blackout/cropping bug where an overhanging external monitor cuts a black rectangle into the virtual display).
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var onlineCount: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount) == .success else { return }

        var rightmostBounds: CGRect? = nil
        for i in 0..<Int(onlineCount) {
            let otherID = onlineIDs[i]
            if otherID == did { continue }
            let ob = CGDisplayBounds(otherID)
            guard ob.width > 10 && ob.height > 10 else { continue }
            if let existing = rightmostBounds {
                if ob.maxX > existing.maxX {
                    rightmostBounds = ob
                }
            } else {
                rightmostBounds = ob
            }
        }
        guard let anchor = rightmostBounds else { return }
        let targetX = Int32(anchor.maxX.rounded())
        let targetY = Int32(anchor.origin.y.rounded())
        let curB = CGDisplayBounds(did)
        if abs(curB.origin.x - CGFloat(targetX)) > 2 || abs(curB.origin.y - CGFloat(targetY)) > 2 {
            var posCfg: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&posCfg) == .success {
                _ = CGConfigureDisplayOrigin(posCfg, did, targetX, targetY)
                _ = CGCompleteDisplayConfiguration(posCfg, .forSession)
                Thread.sleep(forTimeInterval: 0.18)
            }
        }
    }

    private func waitForDisplayOffline(_ did: CGDirectDisplayID, maxWaitSeconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while Date() < deadline {
            var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
            var onlineCount: UInt32 = 0
            if CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount) == .success {
                if !onlineIDs[0..<Int(onlineCount)].contains(did) {
                    return
                }
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }

    private func waitForVirtualDisplaysOffline(excluding keepID: CGDirectDisplayID, maxWaitSeconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(maxWaitSeconds)
        while Date() < deadline {
            var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
            var onlineCount: UInt32 = 0
            var foundOther = false
            if CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount) == .success {
                for i in 0..<Int(onlineCount) {
                    let otherID = onlineIDs[i]
                    if otherID == keepID { continue }
                    if CGDisplayVendorNumber(otherID) == Self.vendorID && CGDisplayModelNumber(otherID) == Self.productID {
                        foundOther = true
                        break
                    }
                }
            }
            if !foundOther { return }
            Thread.sleep(forTimeInterval: 0.03)
        }
    }
}

// MARK: - Privacy Curtain (Non-Occluding Excluded Black Windows + Gamma Blackout + Lock-Before-Uncover)

private final class PrivacyCurtain {
    private let lock = NSLock()
    private var enabled = false
    private var windows: [NSWindow] = []
    private var windowIDs: Set<CGWindowID> = []
    private var guardTimer: DispatchSourceTimer?
    private var gammaIgnoredStreak = 0
    private var gammaNextRetry: Date = .distantPast

    var isEnabled: Bool {
        lock.withLock { enabled }
    }

    var excludedWindowIDs: Set<CGWindowID> {
        lock.withLock { windowIDs }
    }

    /// Stage 1: Creates curtain windows at alpha 0.001 (invisible) so ScreenCaptureKit can discover
    /// and exclude their exact CGWindowIDs BEFORE the screen turns black — zero black frames on phone!
    func prepareWindows(completion: @escaping (Set<CGWindowID>) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion([])
                return
            }
            self.prepareWindowsOnMain()
            completion(self.excludedWindowIDs)
        }
    }

    /// Stage 2: Called ONLY after SCContentFilter has excluded every curtain window ID.
    /// Uses alpha 0.999 (opaque == false) so macOS does NOT mark underlying apps occluded (browsers keep 60fps!),
    /// while physical displays render pure rgb(0,0,0) backed by an all-zero gamma table.
    func engageBlackout(useWindows: Bool, completion: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion()
                return
            }
            self.engageBlackoutOnMain(useWindows: useWindows)
            completion()
        }
    }

    func disable(completion: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            self?.disableOnMain()
            completion()
        }
    }

    /// Locks Mac screen FIRST, waits briefly for loginwindow to cover the desktop,
    /// then restores displays so desktop content never flashes to bystanders on disconnect.
    func teardownSafely(lockIfActive: Bool) {
        let wasEnabled = lock.withLock { enabled }
        if wasEnabled && lockIfActive {
            lockMacScreenImmediate()
            Thread.sleep(forTimeInterval: 0.45)
        }
        if Thread.isMainThread {
            disableOnMain()
        } else {
            DispatchQueue.main.sync {
                self.disableOnMain()
            }
        }
    }

    private func prepareWindowsOnMain() {
        let existing = lock.withLock { windows }
        if !existing.isEmpty {
            for w in existing {
                w.orderFrontRegardless()
            }
            return
        }

        var created: [NSWindow] = []
        var ids = Set<CGWindowID>()
        let maxLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))
        for screen in NSScreen.screens {
            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.isOpaque = false
            win.backgroundColor = NSColor(white: 0, alpha: 0.001)
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.canHide = false
            win.isExcludedFromWindowsMenu = true
            win.animationBehavior = .none
            win.level = maxLevel
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.setFrame(screen.frame, display: true)
            win.orderFrontRegardless()
            created.append(win)
            if win.windowNumber > 0 {
                ids.insert(CGWindowID(win.windowNumber))
            }
        }

        lock.withLock {
            windows = created
            windowIDs = ids
        }
    }

    private func engageBlackoutOnMain(useWindows: Bool) {
        let wins = lock.withLock { windows }
        if useWindows {
            for win in wins {
                win.backgroundColor = NSColor(white: 0, alpha: 0.999)
                win.orderFrontRegardless()
            }
        } else {
            // If ScreenCaptureKit could not list the windows, drop them so the phone NEVER sees black,
            // and rely solely on the pre-gamma hardware blackout layer.
            for win in wins {
                win.orderOut(nil)
                win.close()
            }
            lock.withLock {
                windows = []
                windowIDs = []
            }
        }

        gammaIgnoredStreak = 0
        gammaNextRetry = .distantPast
        applyZeroGammaAllDisplays()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, self.isEnabled else { return }
            self.applyZeroGammaAllDisplays()
            let curWins = self.lock.withLock { self.windows }
            for w in curWins {
                w.orderFrontRegardless()
            }
        }
        timer.resume()

        lock.withLock {
            enabled = true
            guardTimer?.cancel()
            guardTimer = timer
        }
    }

    private func disableOnMain() {
        let (oldWins, oldTimer): ([NSWindow], DispatchSourceTimer?) = lock.withLock {
            let w = windows
            let t = guardTimer
            enabled = false
            windows = []
            windowIDs = []
            guardTimer = nil
            return (w, t)
        }
        oldTimer?.cancel()
        CGDisplayRestoreColorSyncSettings()
        for w in oldWins {
            w.orderOut(nil)
            w.close()
        }
    }

    private func applyZeroGammaAllDisplays() {
        if Date() < gammaNextRetry { return }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displayIDs, &count) == .success else { return }
        var zero = [CGGammaValue](repeating: 0.0, count: 256)
        var anyResetNeeded = false
        for idx in 0..<Int(count) {
            let did = displayIDs[idx]
            var r = [CGGammaValue](repeating: 0, count: 256)
            var g = [CGGammaValue](repeating: 0, count: 256)
            var b = [CGGammaValue](repeating: 0, count: 256)
            var sampleCount: UInt32 = 0
            let readOK = CGGetDisplayTransferByTable(did, 256, &r, &g, &b, &sampleCount) == .success
            if !readOK || (r.max() ?? 1.0) > 0.001 || (g.max() ?? 1.0) > 0.001 || (b.max() ?? 1.0) > 0.001 {
                anyResetNeeded = true
                _ = CGSetDisplayTransferByTable(did, 256, &zero, &zero, &zero)
            }
        }
        if anyResetNeeded {
            gammaIgnoredStreak += 1
            if gammaIgnoredStreak >= 10 {
                // Avoid flicker loop on Macs where macOS ignores gamma writes; black window layer backs it up.
                gammaIgnoredStreak = 0
                gammaNextRetry = Date().addingTimeInterval(10)
            }
        } else {
            gammaIgnoredStreak = 0
        }
    }

    private func lockMacScreenImmediate() {
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        guard let handle = dlopen(path, RTLD_LAZY) else { return }
        defer { dlclose(handle) }
        guard let sym = dlsym(handle, "SACLockScreenImmediate") else { return }
        typealias LockFn = @convention(c) () -> Void
        let fn = unsafeBitCast(sym, to: LockFn.self)
        fn()
    }
}

// MARK: - Low-Latency 48kHz Stereo AAC-LC Encoder (Continuous MDCT, Zero Alloc per Frame)

private final class AudioAACEncoder {
    private let pcmFormat: AVAudioFormat
    private let aacFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let pcmBuf: AVAudioPCMBuffer
    private let outBuf: AVAudioCompressedBuffer
    private var leftBuf: [Float] = []
    private var rightBuf: [Float] = []
    private let frameSize = 1024

    init?() {
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false) else {
            return nil
        }
        var desc = AudioStreamBasicDescription(
            mSampleRate: 48000,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let aac = AVAudioFormat(streamDescription: &desc),
              let conv = AVAudioConverter(from: pcm, to: aac),
              let reusablePCM = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 1024) else {
            return nil
        }
        conv.bitRate = 128_000
        self.pcmFormat = pcm
        self.aacFormat = aac
        self.converter = conv
        self.pcmBuf = reusablePCM
        self.outBuf = AVAudioCompressedBuffer(format: aac, packetCapacity: 1, maximumPacketSize: 2048)
        leftBuf.reserveCapacity(4096)
        rightBuf.reserveCapacity(4096)
    }

    func reset() {
        leftBuf.removeAll(keepingCapacity: true)
        rightBuf.removeAll(keepingCapacity: true)
        converter.reset()
    }

    func process(sampleBuffer: CMSampleBuffer, ptsUs: UInt64) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }
        let asbd = asbdPtr.pointee
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numSamples > 0, asbd.mFormatID == kAudioFormatLinearPCM else { return }

        var blockBufferOut: CMBlockBuffer?
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let listSize = MemoryLayout<AudioBufferList>.size + (isNonInterleaved ? MemoryLayout<AudioBuffer>.size : 0)
        let rawListPtr = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawListPtr.deallocate() }
        let ablPtr = rawListPtr.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBufferOut
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        guard isFloat, asbd.mBitsPerChannel == 32 else { return }

        if isNonInterleaved && buffers.count >= 2 {
            if let p0 = buffers[0].mData?.assumingMemoryBound(to: Float.self),
               let p1 = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let count = min(numSamples, Int(buffers[0].mDataByteSize) / 4, Int(buffers[1].mDataByteSize) / 4)
                leftBuf.append(contentsOf: UnsafeBufferPointer(start: p0, count: count))
                rightBuf.append(contentsOf: UnsafeBufferPointer(start: p1, count: count))
            }
        } else if isNonInterleaved && buffers.count == 1 {
            if let p0 = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let count = min(numSamples, Int(buffers[0].mDataByteSize) / 4)
                let slice = UnsafeBufferPointer(start: p0, count: count)
                leftBuf.append(contentsOf: slice)
                rightBuf.append(contentsOf: slice)
            }
        } else if !isNonInterleaved && buffers.count >= 1 {
            if let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                let channels = max(1, Int(asbd.mChannelsPerFrame))
                let count = min(numSamples, Int(buffers[0].mDataByteSize) / (4 * channels))
                if channels >= 2 {
                    for i in 0..<count {
                        leftBuf.append(p[i * channels])
                        rightBuf.append(p[i * channels + 1])
                    }
                } else {
                    for i in 0..<count {
                        let s = p[i]
                        leftBuf.append(s)
                        rightBuf.append(s)
                    }
                }
            }
        }

        // Prevent runaway buffer only on genuine >340ms upstream stalls
        if leftBuf.count > 16384 {
            let drop = leftBuf.count - 4096
            leftBuf.removeFirst(drop)
            rightBuf.removeFirst(drop)
        }

        var packetOffsetUs: UInt64 = 0
        while leftBuf.count >= frameSize && rightBuf.count >= frameSize {
            // Continuously feed every 1024-sample frame into AVAudioConverter so AAC MDCT overlap
            // stays 100% unbroken across quiet pauses (silence compresses to ~20 bytes / ~1 KB/s,
            // eliminating pause/resume clicks completely).
            pcmBuf.frameLength = AVAudioFrameCount(frameSize)
            if let chData = pcmBuf.floatChannelData {
                leftBuf.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        chData[0].update(from: base, count: frameSize)
                    }
                }
                rightBuf.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        chData[1].update(from: base, count: frameSize)
                    }
                }
            }
            leftBuf.removeFirst(frameSize)
            rightBuf.removeFirst(frameSize)

            outBuf.packetCount = 0
            outBuf.byteLength = 0
            var supplied = false
            var convErr: NSError?
            let res = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return self.pcmBuf
            }
            if res == .haveData, outBuf.byteLength > 0 {
                let len = Int(outBuf.byteLength)
                var body = Data(count: 8 + len)
                var ptsBE = (ptsUs + packetOffsetUs).bigEndian
                withUnsafeBytes(of: &ptsBE) { body.replaceSubrange(0..<8, with: $0) }
                let rawPtr = outBuf.data.assumingMemoryBound(to: UInt8.self)
                body.replaceSubrange(8..<(8 + len), with: UnsafeBufferPointer(start: rawPtr, count: len))
                writeFrame(type: 0x05, body: body)
            }
            packetOffsetUs += 21_333 // 1024 / 48000s
        }
    }
}

final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    private let captureQueue = DispatchQueue(label: "livingroom.stream.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "livingroom.stream.audio", qos: .userInteractive)
    private let stateLock = NSLock()

    private var stream: SCStream?
    private var activeTargetDisplay: SCDisplay?
    private var compressionSession: VTCompressionSession?
    private var audioEncoder: AudioAACEncoder?
    private let privacyCurtain = PrivacyCurtain()
    private let virtualDisplay = VirtualDisplayController()
    private var currentParams = StreamParams()
    private var encodeWidth: Int = 0
    private var encodeHeight: Int = 0
    private var activeCodec: CMVideoCodecType = kCMVideoCodecType_HEVC
    private var forceNextKeyframe: Bool = true
    private var lastPixelBuffer: CVPixelBuffer?
    private var firstVideoPTS: CMTime? = nil
    private var lastVideoPTSUs: Int64 = 0
    private var lastVideoHostNs: UInt64 = 0
    private var startHostTimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    private var isRestarting: Bool = false

    // Still-frame refinement (airhand-inspired): 200ms after screen stops changing, re-encode
    // cached CVPixelBuffer a few times so HEVC encodes only residuals and sharpens text to near-lossless!
    private var refinementEpoch: UInt64 = 0
    private var refinementStep: Int = 0
    private var refinementWork: DispatchWorkItem?
    private var lastRefineBytes: Int = Int.max

    func start(params: StreamParams) {
        currentParams = sanitize(params)

        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            sendError(
                code: "permission_denied",
                message: "请在 Mac「系统设置 → 隐私与安全性 → 录屏与系统录音」中勾选 Living Room，然后点击重新连接。"
            )
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                Darwin.exit(2)
            }
            return
        }

        Task {
            await self.startCaptureAsync()
        }
    }

    func updateConfig(params: StreamParams) {
        let next = sanitize(params)
        let (needRestart, bitrateChanged): (Bool, Bool) = stateLock.withLock {
            let restart = next.displayID != currentParams.displayID
                || next.maxWidth != currentParams.maxWidth
                || next.fps != currentParams.fps
                || next.audio != currentParams.audio
                || next.audioOnly != currentParams.audioOnly
                || next.virtualDisplay != currentParams.virtualDisplay
                || (next.virtualDisplay && (next.virtualWidth != currentParams.virtualWidth
                    || next.virtualHeight != currentParams.virtualHeight
                    || next.virtualScale != currentParams.virtualScale))
            let brChanged = next.bitrate != currentParams.bitrate
            currentParams = next
            return (restart, brChanged)
        }

        if needRestart {
            Task {
                await self.restartCaptureAsync()
            }
        } else if bitrateChanged {
            applyBitrateLive(next.bitrate)
        }
    }

    /// Smoothly adapts hardware encoder bitrate in real time (zero restart, zero forced IDR spike!)
    /// Used by Mac-side AIMD congestion control over Surge Ponte / congested Wi-Fi.
    func setBitrateLive(_ rawBitrate: Int) {
        let clamped = max(500_000, min(25_000_000, rawBitrate))
        stateLock.withLock {
            currentParams.bitrate = clamped
        }
        applyBitrateLive(clamped)
    }

    private func applyBitrateLive(_ bitrate: Int) {
        let session: VTCompressionSession? = stateLock.withLock { compressionSession }
        guard let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        // Smooth 0.5s pacing window (1.15x peak) prevents large burst spikes from choking WAN TCP buffers
        let bytesPerHalfSec = max(45_000, (bitrate * 115) / 1600)
        let limits: [NSNumber] = [NSNumber(value: bytesPerHalfSec), NSNumber(value: 0.5)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    func setAudioEnabled(_ enabled: Bool) {
        let next: StreamParams = stateLock.withLock {
            var p = currentParams
            p.audio = enabled
            return p
        }
        updateConfig(params: next)
    }

    func setPrivacyEnabled(_ enabled: Bool) {
        stateLock.withLock {
            currentParams.privacy = enabled
        }
        Task { [weak self] in
            guard let self else { return }
            if enabled {
                let ids: Set<CGWindowID> = await withCheckedContinuation { cont in
                    self.privacyCurtain.prepareWindows { cont.resume(returning: $0) }
                }
                let matched = await self.waitForShareableWindows(ids: ids)
                var filterApplied = false
                if matched.count == ids.count && !matched.isEmpty,
                   let scStream = self.stream,
                   let targetDisplay = self.activeTargetDisplay {
                    let filter = SCContentFilter(display: targetDisplay, excludingWindows: matched)
                    if (try? await scStream.updateContentFilter(filter)) != nil {
                        try? await Task.sleep(nanoseconds: 45_000_000)
                        filterApplied = true
                    }
                }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.privacyCurtain.engageBlackout(useWindows: filterApplied) {
                        cont.resume()
                    }
                }
                self.requestKeyframe()
                sendJSON(["type": "privacy", "enabled": true])
            } else {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.privacyCurtain.disable {
                        cont.resume()
                    }
                }
                if let scStream = self.stream, let targetDisplay = self.activeTargetDisplay {
                    let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
                    try? await scStream.updateContentFilter(filter)
                }
                self.requestKeyframe()
                sendJSON(["type": "privacy", "enabled": false])
            }
        }
    }

    /// Waits until WindowServer registers all curtain CGWindowIDs inside SCShareableContent
    /// (passing onScreenWindowsOnly: false so .maximumWindow covers are always returned).
    private func waitForShareableWindows(ids: Set<CGWindowID>) async -> [SCWindow] {
        guard !ids.isEmpty else { return [] }
        for attempt in 0..<20 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 35_000_000)
            }
            if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) {
                let matched = content.windows.filter { ids.contains($0.windowID) }
                if matched.count == ids.count {
                    return matched
                }
            }
        }
        return []
    }

    func requestKeyframe() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let (cachedBuf, session, audioOnly, fps, screenActive): (CVPixelBuffer?, VTCompressionSession?, Bool, Int, Bool) = stateLock.withLock {
            let active = lastVideoHostNs > 0 && nowNs >= lastVideoHostNs && (nowNs - lastVideoHostNs) < 100_000_000
            if active {
                // Screen is actively streaming video (e.g. YouTube 60fps): let the very next live frame
                // (<=16ms away) encode as a single clean IDR instead of emitting two back-to-back IDRs!
                forceNextKeyframe = true
                return (nil, compressionSession, currentParams.audioOnly, currentParams.fps, true)
            }
            forceNextKeyframe = false
            return (lastPixelBuffer, compressionSession, currentParams.audioOnly, currentParams.fps, false)
        }
        guard !audioOnly, !screenActive, let buf = cachedBuf, let session else { return }

        captureQueue.async { [weak self] in
            guard let self else { return }
            let emitNs = DispatchTime.now().uptimeNanoseconds
            let ptsUs: Int64 = self.stateLock.withLock {
                if self.lastVideoHostNs > 0 && emitNs >= self.lastVideoHostNs {
                    let deltaUs = Int64((emitNs - self.lastVideoHostNs) / 1000)
                    let nextUs = self.lastVideoPTSUs + max(1000, deltaUs)
                    self.lastVideoPTSUs = nextUs
                    self.lastVideoHostNs = emitNs
                    return nextUs
                }
                let elapsedNs = emitNs >= self.startHostTimeNs ? (emitNs - self.startHostTimeNs) : 0
                return Int64(elapsedNs / 1000)
            }
            let pts = CMTime(value: ptsUs, timescale: 1_000_000)
            let dur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
            self.encodePixelBuffer(buf, pts: pts, duration: dur, session: session, forceKey: true)
        }
    }

    func stop() {
        Task {
            self.privacyCurtain.teardownSafely(lockIfActive: true)
            await self.stopInternal()
            self.virtualDisplay.teardown()
            Darwin.exit(0)
        }
    }

    private func sanitize(_ p: StreamParams) -> StreamParams {
        var out = p
        out.maxWidth = max(640, min(3840, (out.maxWidth / 2) * 2))
        out.fps = max(15, min(60, out.fps))
        out.bitrate = max(500_000, min(25_000_000, out.bitrate))
        if out.audioOnly {
            out.audio = true
            out.virtualDisplay = false
        }
        out.virtualWidth = max(320, min(2560, out.virtualWidth))
        out.virtualHeight = max(320, min(2560, out.virtualHeight))
        out.virtualScale = max(1, min(2, out.virtualScale))
        return out
    }

    private func stopInternal() async {
        cancelStillRefinement()
        if let s = stream {
            stream = nil
            try? await s.stopCapture()
        }
        activeTargetDisplay = nil
        let session: VTCompressionSession? = stateLock.withLock {
            let s = compressionSession
            compressionSession = nil
            lastPixelBuffer = nil
            firstVideoPTS = nil
            lastVideoPTSUs = 0
            lastVideoHostNs = 0
            return s
        }
        if let session {
            VTCompressionSessionInvalidate(session)
        }
        audioQueue.sync {
            self.audioEncoder?.reset()
        }
    }

    private func restartCaptureAsync() async {
        let shouldStart: Bool = stateLock.withLock {
            if isRestarting { return false }
            isRestarting = true
            return true
        }
        guard shouldStart else { return }

        await stopInternal()
        await startCaptureAsync()

        stateLock.withLock {
            isRestarting = false
        }
    }

    private func startCaptureAsync() async {
        do {
            let params: StreamParams = stateLock.withLock { currentParams }
            var virtualID: CGDirectDisplayID = 0
            if params.virtualDisplay && !params.audioOnly {
                if let vid = virtualDisplay.ensureDisplay(
                    requestedWidth: params.virtualWidth,
                    requestedHeight: params.virtualHeight,
                    scale: params.virtualScale
                ) {
                    virtualID = vid
                } else {
                    sendJSON([
                        "type": "virtual_notice",
                        "ok": false,
                        "message": "当前 macOS 无法创建虚拟显示器，已自动回退到实体屏幕。",
                    ])
                }
            } else {
                virtualDisplay.teardown()
            }

            var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let expectedBounds = virtualID != 0 ? CGDisplayBounds(virtualID) : .zero
            let isVirtualDisplaySynced: ([SCDisplay]) -> Bool = { list in
                guard virtualID != 0 else { return true }
                guard let matched = list.first(where: { $0.displayID == virtualID }) else { return false }
                return abs(matched.frame.width - expectedBounds.width) <= 2
                    && abs(matched.frame.height - expectedBounds.height) <= 2
            }
            if !isVirtualDisplaySynced(content.displays) {
                for _ in 0..<18 {
                    try? await Task.sleep(nanoseconds: 70_000_000)
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    if isVirtualDisplaySynced(content.displays) {
                        break
                    }
                }
            }

            let displays = content.displays
            guard !displays.isEmpty else {
                sendError(code: "no_display", message: "未检测到可用的 Mac 显示器")
                return
            }

            let mainID = CGMainDisplayID()

            let targetDisplay: SCDisplay
            var isVirtualActive = false
            if virtualID != 0, let matchedVirtual = displays.first(where: { $0.displayID == virtualID }) {
                targetDisplay = matchedVirtual
                isVirtualActive = true
            } else if params.displayID != 0, let matched = displays.first(where: { $0.displayID == params.displayID }) {
                targetDisplay = matched
            } else if let main = displays.first(where: { $0.displayID == mainID }) {
                targetDisplay = main
            } else {
                targetDisplay = displays[0]
            }

            var targetW = 64
            var targetH = 64
            var chosenCodec: CMVideoCodecType = kCMVideoCodecType_HEVC

            if !params.audioOnly {
                var nativeW = max(2, targetDisplay.width)
                var nativeH = max(2, targetDisplay.height)
                if let mode = CGDisplayCopyDisplayMode(targetDisplay.displayID) {
                    if mode.pixelWidth > 0 && mode.pixelHeight > 0 {
                        nativeW = mode.pixelWidth
                        nativeH = mode.pixelHeight
                    }
                }
                targetW = nativeW
                targetH = nativeH
                // On Phone Virtual Display (e.g. 720x1258 @ 2x HiDPI = 1440x2516), bypass the 1920px HD downscale
                // whenever user is on HD+ (>= 1920) so we stream untouched 1:1 native 2x Retina pixels directly to the
                // phone's 3x OLED display (zero fractional 0.76x downscale + 1.2x upscale text blur!).
                let effectiveMaxLong = (isVirtualActive && params.maxWidth >= 1920)
                    ? max(params.maxWidth, 2600)
                    : params.maxWidth
                let effectiveBitrate = (isVirtualActive && params.bitrate >= 4_500_000)
                    ? max(params.bitrate, 9_000_000)
                    : params.bitrate
                let longEdge = max(targetW, targetH)
                if longEdge > effectiveMaxLong {
                    let scale = Double(effectiveMaxLong) / Double(longEdge)
                    targetW = Int((Double(nativeW) * scale).rounded())
                    targetH = Int((Double(nativeH) * scale).rounded())
                }
                targetW = max(320, (targetW / 2) * 2)
                targetH = max(180, (targetH / 2) * 2)

                guard let (session, codec) = createEncoder(width: targetW, height: targetH, fps: params.fps, bitrate: effectiveBitrate) else {
                    sendError(code: "encoder_error", message: "无法初始化 macOS VideoToolbox 硬件编码器")
                    return
                }
                chosenCodec = codec
                stateLock.withLock {
                    compressionSession = session
                    encodeWidth = targetW
                    encodeHeight = targetH
                    activeCodec = codec
                    forceNextKeyframe = true
                    firstVideoPTS = nil
                    lastVideoPTSUs = 0
                    lastVideoHostNs = 0
                    startHostTimeNs = DispatchTime.now().uptimeNanoseconds
                }
            } else {
                stateLock.withLock {
                    compressionSession = nil
                    encodeWidth = 0
                    encodeHeight = 0
                    firstVideoPTS = nil
                    lastVideoPTSUs = 0
                    lastVideoHostNs = 0
                    startHostTimeNs = DispatchTime.now().uptimeNanoseconds
                }
            }

            if params.audio {
                audioQueue.sync {
                    if self.audioEncoder == nil {
                        self.audioEncoder = AudioAACEncoder()
                    } else {
                        self.audioEncoder?.reset()
                    }
                }
            }

            var excludedWindows: [SCWindow] = []
            var curtainWindowsReady = false
            if params.privacy {
                let excludedIDs: Set<CGWindowID> = await withCheckedContinuation { cont in
                    self.privacyCurtain.prepareWindows { ids in
                        cont.resume(returning: ids)
                    }
                }
                excludedWindows = await self.waitForShareableWindows(ids: excludedIDs)
                curtainWindowsReady = !excludedIDs.isEmpty && excludedWindows.count == excludedIDs.count
            }
            self.activeTargetDisplay = targetDisplay
            let filter = SCContentFilter(display: targetDisplay, excludingWindows: excludedWindows)
            let config = SCStreamConfiguration()
            if params.audioOnly {
                config.width = 64
                config.height = 64
                config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                config.showsCursor = false
                config.queueDepth = 2
            } else {
                config.width = targetW
                config.height = targetH
                config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(params.fps))
                config.showsCursor = true
                config.queueDepth = 4
                config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                config.scalesToFit = true
            }

            config.capturesAudio = params.audio
            if params.audio {
                config.sampleRate = 48000
                config.channelCount = 2
                config.excludesCurrentProcessAudio = false
            }

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            if !params.audioOnly {
                try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            }
            if params.audio {
                try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }
            try await scStream.startCapture()
            self.stream = scStream

            if params.privacy {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.privacyCurtain.engageBlackout(useWindows: curtainWindowsReady) {
                        cont.resume()
                    }
                }
            }

            let activeVID = virtualDisplay.activeDisplayID
            let displayMetas: [[String: Any]] = displays.enumerated().map { idx, d in
                let f = d.frame
                let isBuiltIn = CGDisplayIsBuiltin(d.displayID) != 0
                let isVirtual = (activeVID != 0 && d.displayID == activeVID)
                let label = isVirtual ? "手机专属虚拟屏 (Beta)" : (isBuiltIn ? "Mac 内置屏幕" : "外接显示器 \(idx + 1)")
                return [
                    "id": d.displayID,
                    "label": label,
                    "width": Int(f.width),
                    "height": Int(f.height),
                    "x": f.origin.x,
                    "y": f.origin.y,
                    "isMain": d.displayID == mainID,
                    "isBuiltIn": isBuiltIn,
                    "isVirtual": isVirtual,
                ]
            }

            let frame = targetDisplay.frame
            sendJSON([
                "type": "ready",
                "codec": chosenCodec == kCMVideoCodecType_HEVC ? "hevc" : "h264",
                "audio": params.audio,
                "audioOnly": params.audioOnly,
                "privacy": privacyCurtain.isEnabled,
                "virtualDisplayActive": isVirtualActive,
                "virtualDisplayId": isVirtualActive ? targetDisplay.displayID : 0,
                "displayId": targetDisplay.displayID,
                "width": targetW,
                "height": targetH,
                "displayX": frame.origin.x,
                "displayY": frame.origin.y,
                "displayW": frame.size.width,
                "displayH": frame.size.height,
                "fps": params.fps,
                "bitrate": params.bitrate,
                "displays": displayMetas,
            ])
        } catch {
            let msg = error.localizedDescription
            let lower = msg.lowercased()
            if lower.contains("declined") || lower.contains("permission") || lower.contains("tcc") || !CGPreflightScreenCaptureAccess() {
                sendError(
                    code: "permission_denied",
                    message: "请在 Mac「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Living Room，然后重新连接。"
                )
            } else {
                sendError(code: "capture_error", message: "启动屏幕捕获失败：\(msg)")
            }
        }
    }

    private func createEncoder(width: Int, height: Int, fps: Int, bitrate: Int) -> (VTCompressionSession, CMVideoCodecType)? {
        let candidates: [(CMVideoCodecType, CFString)] = [
            (kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kCMVideoCodecType_H264, kVTProfileLevel_H264_High_AutoLevel),
        ]
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
        ]

        for (codecType, profileLevel) in candidates {
            var sessionOut: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: codecType,
                encoderSpecification: encoderSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &sessionOut
            )
            guard status == noErr, let session = sessionOut else {
                continue
            }

            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profileLevel)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
            // 15s safety-net GOP keeps overhead <1% while guaranteeing fast recovery even if an
            // explicit keyframe request were ever missed over WAN/Tailscale.
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 900))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 15.0))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))

            let bytesPerHalfSec = max(45_000, (bitrate * 115) / 1600)
            let limits: [NSNumber] = [NSNumber(value: bytesPerHalfSec), NSNumber(value: 0.5)]
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)

            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

            if VTCompressionSessionPrepareToEncodeFrames(session) == noErr {
                return (session, codecType)
            }
            VTCompressionSessionInvalidate(session)
        }
        return nil
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }

        if type == .audio {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let elapsedNs = nowNs >= startHostTimeNs ? (nowNs - startHostTimeNs) : 0
            audioEncoder?.process(sampleBuffer: sampleBuffer, ptsUs: elapsedNs / 1000)
            return
        }

        guard type == .screen else { return }

        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachmentsArray.first,
           let statusRaw = first[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let (sessionOpt, forceKey, fps): (VTCompressionSession?, Bool, Int) = stateLock.withLock {
            let s = compressionSession
            let fk = forceNextKeyframe
            forceNextKeyframe = false
            lastPixelBuffer = pixelBuffer
            return (s, fk, currentParams.fps)
        }
        guard let session = sessionOpt else { return }

        // Preserve ScreenCaptureKit's exact hardware VSync presentation timestamp (zero DispatchQueue jitter!)
        let srcPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let ptsUs: Int64 = stateLock.withLock {
            if srcPTS.isValid && !srcPTS.isIndefinite && srcPTS.timescale > 0 {
                if firstVideoPTS == nil {
                    firstVideoPTS = srcPTS
                }
                let rel = CMTimeSubtract(srcPTS, firstVideoPTS!)
                let relUs = max(0, Int64((CMTimeGetSeconds(rel) * 1_000_000.0).rounded()))
                let monotonicUs = relUs >= lastVideoPTSUs ? relUs : (lastVideoPTSUs + 1000)
                lastVideoPTSUs = monotonicUs
                lastVideoHostNs = nowNs
                return monotonicUs
            }
            let elapsedNs = nowNs >= startHostTimeNs ? (nowNs - startHostTimeNs) : 0
            let fallbackUs = Int64(elapsedNs / 1000)
            lastVideoPTSUs = fallbackUs
            lastVideoHostNs = nowNs
            return fallbackUs
        }

        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        let frameDur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))

        encodePixelBuffer(pixelBuffer, pts: pts, duration: frameDur, session: session, forceKey: forceKey, isRefinement: false)
        scheduleStillRefinement()
    }

    private func cancelStillRefinement() {
        let work: DispatchWorkItem? = stateLock.withLock {
            refinementEpoch &+= 1
            refinementStep = 0
            lastRefineBytes = Int.max
            let w = refinementWork
            refinementWork = nil
            return w
        }
        work?.cancel()
    }

    /// 200ms after the screen stops changing, re-encodes the cached CVPixelBuffer up to 5 times
    /// (stopping early as soon as residual frame size drops below 1.2 KB) so scrolled text sharpens
    /// to near-lossless crystal clarity with zero idle bandwidth afterward.
    private func scheduleStillRefinement(delayMs: Int = 200, reset: Bool = true) {
        let epoch: UInt64 = stateLock.withLock {
            if reset {
                refinementEpoch &+= 1
                refinementStep = 0
                lastRefineBytes = Int.max
            }
            refinementWork?.cancel()
            refinementWork = nil
            return refinementEpoch
        }

        let work = DispatchWorkItem { [weak self] in
            self?.runStillRefinementStep(expectedEpoch: epoch)
        }
        stateLock.withLock {
            if refinementEpoch == epoch {
                refinementWork = work
            }
        }
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    private func runStillRefinementStep(expectedEpoch: UInt64) {
        let snapshot: (CVPixelBuffer, VTCompressionSession, Int, Int)? = stateLock.withLock {
            guard refinementEpoch == expectedEpoch,
                  !currentParams.audioOnly,
                  refinementStep < 5,
                  lastRefineBytes > 1200,
                  let buf = lastPixelBuffer,
                  let session = compressionSession else {
                return nil
            }
            refinementStep += 1
            return (buf, session, currentParams.fps, refinementStep)
        }
        guard let (buf, session, fps, step) = snapshot else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let ptsUs: Int64 = stateLock.withLock {
            if lastVideoHostNs > 0 && nowNs >= lastVideoHostNs {
                let deltaUs = Int64((nowNs - lastVideoHostNs) / 1000)
                let nextUs = lastVideoPTSUs + max(1000, deltaUs)
                lastVideoPTSUs = nextUs
                lastVideoHostNs = nowNs
                return nextUs
            }
            let nextUs = lastVideoPTSUs + 90_000
            lastVideoPTSUs = nextUs
            lastVideoHostNs = nowNs
            return nextUs
        }

        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        let dur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
        encodePixelBuffer(buf, pts: pts, duration: dur, session: session, forceKey: false, isRefinement: true)

        if step < 5 {
            scheduleStillRefinement(delayMs: 90, reset: false)
        }
    }

    private func encodePixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        duration: CMTime,
        session: VTCompressionSession,
        forceKey: Bool,
        isRefinement: Bool = false
    ) {
        var frameProps: CFDictionary? = nil
        if forceKey {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }

        var flagsOut = VTEncodeInfoFlags()
        _ = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: &flagsOut
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else { return }
            self.emitEncodedSample(sampleBuffer, isRefinement: isRefinement)
        }
    }

    private func emitEncodedSample(_ sampleBuffer: CMSampleBuffer, isRefinement: Bool = false) {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool,
           notSync {
            isKeyframe = false
        }

        if isKeyframe, let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            emitParameterSets(fmtDesc: fmtDesc)
        }

        let totalLen = CMBlockBufferGetDataLength(dataBuffer)
        guard totalLen > 0 else { return }
        if isRefinement {
            stateLock.withLock {
                lastRefineBytes = totalLen
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs: UInt64 = pts.isValid && pts.timescale > 0
            ? UInt64(max(0.0, CMTimeGetSeconds(pts) * 1_000_000.0))
            : 0

        var payload = Data(count: 1 + 8 + totalLen)
        payload[0] = isKeyframe ? 0x01 : 0x00
        var ptsBE = ptsUs.bigEndian
        withUnsafeBytes(of: &ptsBE) { src in
            payload.replaceSubrange(1..<9, with: src)
        }

        let copyStatus = payload.withUnsafeMutableBytes { dstBuf -> OSStatus in
            guard let base = dstBuf.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: totalLen, destination: base.advanced(by: 9))
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        writeFrame(type: 0x03, body: payload)
    }

    private func emitParameterSets(fmtDesc: CMFormatDescription) {
        let (w, h, codec): (UInt16, UInt16, CMVideoCodecType) = stateLock.withLock {
            (UInt16(clamping: encodeWidth), UInt16(clamping: encodeHeight), activeCodec)
        }

        if codec == kCMVideoCodecType_HEVC {
            var count: Int = 0
            let statusCount = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmtDesc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            )
            guard statusCount == noErr, count >= 3, count <= 16 else { return }

            var sets: [Data] = []
            sets.reserveCapacity(count)
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fmtDesc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
                guard st == noErr, let ptr, size > 0 else { return }
                sets.append(Data(bytes: ptr, count: size))
            }

            var body = Data(capacity: 5 + sets.reduce(0) { $0 + 2 + $1.count })
            var wBE = w.bigEndian
            var hBE = h.bigEndian
            withUnsafeBytes(of: &wBE) { body.append(contentsOf: $0) }
            withUnsafeBytes(of: &hBE) { body.append(contentsOf: $0) }
            body.append(UInt8(sets.count))
            for ps in sets {
                var lenBE = UInt16(clamping: ps.count).bigEndian
                withUnsafeBytes(of: &lenBE) { body.append(contentsOf: $0) }
                body.append(ps)
            }
            writeFrame(type: 0x04, body: body)
            return
        }

        var spsPtr: UnsafePointer<UInt8>?
        var spsLen: Int = 0
        var ppsPtr: UnsafePointer<UInt8>?
        var ppsLen: Int = 0

        let s1 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmtDesc, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr,
            parameterSetSizeOut: &spsLen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        let s2 = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fmtDesc, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr,
            parameterSetSizeOut: &ppsLen, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
        )
        guard s1 == noErr, s2 == noErr, let spsPtr, let ppsPtr, spsLen > 0, ppsLen > 0 else { return }

        let sps = Data(bytes: spsPtr, count: spsLen)
        let pps = Data(bytes: ppsPtr, count: ppsLen)

        var body = Data(capacity: 8 + sps.count + pps.count)
        var wBE = w.bigEndian
        var hBE = h.bigEndian
        var spsLenBE = UInt16(clamping: sps.count).bigEndian
        var ppsLenBE = UInt16(clamping: pps.count).bigEndian
        withUnsafeBytes(of: &wBE) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { body.append(contentsOf: $0) }
        withUnsafeBytes(of: &spsLenBE) { body.append(contentsOf: $0) }
        body.append(sps)
        withUnsafeBytes(of: &ppsLenBE) { body.append(contentsOf: $0) }
        body.append(pps)

        writeFrame(type: 0x02, body: body)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        sendError(code: "stream_stopped", message: "屏幕捕获中断：\(error.localizedDescription)")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
            Darwin.exit(1)
        }
    }
}

// MARK: - Main Entrypoint

signal(SIGPIPE, SIG_IGN)
// Keep helper completely hidden from macOS Dock and Cmd+Tab app switcher while running a real AppKit RunLoop
// (required for Privacy Curtain overlay windows).
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

var initialParams = StreamParams()
var checkOnly = false
var requestOnly = false

let args = CommandLine.arguments
var i = 1
while i < args.count {
    switch args[i] {
    case "--check":
        checkOnly = true
    case "--request":
        requestOnly = true
    case "--audio":
        initialParams.audio = true
    case "--audio-only":
        initialParams.audioOnly = true
        initialParams.audio = true
    case "--privacy":
        initialParams.privacy = true
    case "--virtual-display":
        initialParams.virtualDisplay = true
    case "--virtual-width":
        if i + 1 < args.count, let v = Int(args[i + 1]) { initialParams.virtualWidth = v; i += 1 }
    case "--virtual-height":
        if i + 1 < args.count, let v = Int(args[i + 1]) { initialParams.virtualHeight = v; i += 1 }
    case "--virtual-scale":
        if i + 1 < args.count, let v = Int(args[i + 1]) { initialParams.virtualScale = v; i += 1 }
    case "--display":
        if i + 1 < args.count, let v = UInt32(args[i + 1]) { initialParams.displayID = v; i += 1 }
    case "--max-width":
        if i + 1 < args.count, let v = Int(args[i + 1]) { initialParams.maxWidth = v; i += 1 }
    case "--fps":
        if i + 1 < args.count, let v = Int(args[i + 1]) { initialParams.fps = v; i += 1 }
    case "--bitrate":
        if i + 1 < args.count, let v = Int(args[i + 1]) { initialParams.bitrate = v; i += 1 }
    default:
        break
    }
    i += 1
}

if checkOnly {
    let ok = CGPreflightScreenCaptureAccess()
    print(ok ? "{\"granted\":true}" : "{\"granted\":false}")
    Darwin.exit(0)
}

if requestOnly {
    let ok = CGRequestScreenCaptureAccess()
    print(ok ? "{\"granted\":true}" : "{\"granted\":false}")
    Darwin.exit(0)
}

let streamer = ScreenStreamer()
streamer.start(params: initialParams)

DispatchQueue.global(qos: .userInteractive).async {
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["cmd"] as? String else {
            continue
        }
        switch cmd {
        case "keyframe":
            streamer.requestKeyframe()
        case "bitrate":
            if let b = obj["bitrate"] as? NSNumber {
                initialParams.bitrate = b.intValue
                streamer.setBitrateLive(b.intValue)
            }
        case "audio":
            if let enabled = obj["enabled"] as? Bool {
                initialParams.audio = enabled
                streamer.setAudioEnabled(enabled)
            }
        case "privacy":
            if let enabled = obj["enabled"] as? Bool {
                initialParams.privacy = enabled
                streamer.setPrivacyEnabled(enabled)
            }
        case "config":
            var next = initialParams
            if let d = obj["displayId"] as? NSNumber { next.displayID = d.uint32Value }
            if let w = obj["maxWidth"] as? NSNumber { next.maxWidth = w.intValue }
            if let f = obj["fps"] as? NSNumber { next.fps = f.intValue }
            if let b = obj["bitrate"] as? NSNumber { next.bitrate = b.intValue }
            if let a = obj["audio"] as? Bool { next.audio = a }
            if let p = obj["privacy"] as? Bool { next.privacy = p }
            if let vd = obj["virtual"] as? Bool { next.virtualDisplay = vd }
            if let vw = obj["virtualWidth"] as? NSNumber { next.virtualWidth = vw.intValue }
            if let vh = obj["virtualHeight"] as? NSNumber { next.virtualHeight = vh.intValue }
            if let vs = obj["virtualScale"] as? NSNumber { next.virtualScale = vs.intValue }
            initialParams = next
            streamer.updateConfig(params: next)
        case "stop":
            streamer.stop()
        default:
            break
        }
    }
    streamer.stop()
}

app.run()
