import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOKit.pwr_mgt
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
//   {"cmd":"cursor","hide":true}
//   {"cmd":"config","displayId":0,"maxWidth":1920,"fps":60,"bitrate":4500000,"audio":false,"hideCursor":false}
//   {"cmd":"stop"}

private let stdoutWriteQueue = DispatchQueue(label: "livingroom.stream.stdout", qos: .userInteractive)
private let stdoutHandlerLock = NSLock()
private var stdoutBrokenHandler: (() -> Void)? = nil
private var stdoutPipeBroken = false // accessed strictly on stdoutWriteQueue

private func setStdoutBrokenHandler(_ handler: @escaping () -> Void) {
    stdoutHandlerLock.withLock {
        stdoutBrokenHandler = handler
    }
}

private func writeFrame(type: UInt8, body: Data) {
    writeFramesBatch([(type, body)])
}

private func writeFramesBatch(_ frames: [(UInt8, Data)]) {
    stdoutWriteQueue.async {
        if stdoutPipeBroken { return }
        for (type, body) in frames {
            let payloadLen = UInt32(1 + body.count)
            var header = Data(capacity: 5)
            var lenBE = payloadLen.bigEndian
            withUnsafeBytes(of: &lenBE) { header.append(contentsOf: $0) }
            header.append(type)

            if !writeAll(fd: STDOUT_FILENO, data: header)
                || (!body.isEmpty && !writeAll(fd: STDOUT_FILENO, data: body)) {
                stdoutPipeBroken = true
                let handler = stdoutHandlerLock.withLock { stdoutBrokenHandler }
                if let handler {
                    // Dispatch asynchronously off stdoutWriteQueue so shutdownAndExit() can lock
                    // screen (if Privacy Curtain is active), restore ColorSync, tear down the
                    // virtual display, release power assertions, and drain stdoutWriteQueue safely.
                    DispatchQueue.global(qos: .userInitiated).async {
                        handler()
                    }
                } else {
                    Darwin.exit(0)
                }
                return
            }
        }
    }
}

private func drainStdoutWithTimeout(milliseconds: Int) {
    let sem = DispatchSemaphore(value: 0)
    stdoutWriteQueue.async {
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + .milliseconds(milliseconds))
}

private func writeAll(fd: Int32, data: Data) -> Bool {
    data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return true }
        var remaining = data.count
        var offset = 0
        while remaining > 0 {
            let written = Darwin.write(fd, base.advanced(by: offset), remaining)
            if written <= 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
            remaining -= written
        }
        return true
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
    var hideCursor: Bool = false
    var virtualDisplay: Bool = false
    var virtualWidth: Int = 540
    var virtualHeight: Int = 1080
    var virtualScale: Int = 2
    var configSeq: UInt64 = 0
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
    private var mutatingCount: Int = 0
    private var suppressReconfigUntilNs: UInt64 = 0
    private var recentVirtualDisplayIDs: [CGDirectDisplayID: UInt64] = [:]

    var activeDisplayID: CGDirectDisplayID {
        lock.withLock { currentDisplayID }
    }

    var isActive: Bool {
        lock.withLock { displayObj != nil && currentDisplayID != 0 }
    }

    private func recordVirtualDisplayID(_ did: CGDirectDisplayID, ttlNs: UInt64 = 2_500_000_000) {
        guard did != 0 else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let expiry = nowNs &+ ttlNs
        lock.withLock {
            recentVirtualDisplayIDs = recentVirtualDisplayIDs.filter { $0.value > nowNs }
            recentVirtualDisplayIDs[did] = max(recentVirtualDisplayIDs[did] ?? 0, expiry)
        }
    }

    func isKnownOrRecentVirtualDisplay(_ did: CGDirectDisplayID) -> Bool {
        guard did != 0 else { return false }
        // If the display ID is currently online, trust its actual live vendor/model identity rather
        // than recentVirtualDisplayIDs — so a newly plugged physical monitor that happens to reuse
        // an old virtual display ID during the self-mutation window is NEVER misclassified as virtual!
        if CGDisplayIsOnline(did) != 0 {
            return isOwnVirtualDisplay(did)
        }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            if currentDisplayID == did { return true }
            if let exp = recentVirtualDisplayIDs[did], exp > nowNs { return true }
            return false
        }
    }

    func isRecentlyTornDownVirtualDisplay(_ did: CGDirectDisplayID) -> Bool {
        guard did != 0 else { return false }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let matchedRecent: Bool = lock.withLock {
            guard currentDisplayID != did else { return false }
            if let exp = recentVirtualDisplayIDs[did], exp > nowNs { return true }
            return false
        }
        guard matchedRecent else { return false }
        // Only suppress late teardown notifications when the ID is actually offline (never if a new
        // physical monitor came online and happened to reuse the same CGDirectDisplayID).
        return CGDisplayIsOnline(did) == 0
    }

    func isWithinSelfMutationWindow() -> Bool {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        return lock.withLock {
            mutatingCount > 0 || nowNs < suppressReconfigUntilNs
        }
    }

    private func withSelfMutationGuard<T>(_ body: () -> T) -> T {
        lock.withLock {
            mutatingCount += 1
        }
        defer {
            let untilNs = DispatchTime.now().uptimeNanoseconds + 750_000_000
            lock.withLock {
                mutatingCount = max(0, mutatingCount - 1)
                if untilNs > suppressReconfigUntilNs {
                    suppressReconfigUntilNs = untilNs
                }
            }
        }
        return body()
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
                let updated: CGDirectDisplayID? = withSelfMutationGuard {
                    let savedPhysical = snapshotPhysicalDisplayModes(excluding: did)
                    guard let appliedID = applySettings(rt: rt, vdisp: obj, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI),
                          appliedID == did,
                          isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) else {
                        restorePhysicalDisplayModesIfChanged(savedPhysical, excluding: did)
                        return nil
                    }
                    restorePhysicalDisplayModesIfChanged(savedPhysical, excluding: did)
                    return did
                }
                if let updated {
                    lock.withLock {
                        if displayObj === obj {
                            currentW = logicalW
                            currentH = logicalH
                            currentHiDPI = hiDPI
                        }
                    }
                    return updated
                }
            }

            // Destroy any previous virtual display and wait for WindowServer removal before creating a fresh one.
            return withSelfMutationGuard {
                teardownLocked()
                waitForVirtualDisplaysOffline(excluding: 0, maxWaitSeconds: 0.75)

                let savedPhysical = snapshotPhysicalDisplayModes(excluding: 0)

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
                    let preID = rt.getUInt(vdisp, sel_registerName("displayID"))
                    if preID != 0 {
                        recordVirtualDisplayID(preID)
                    }
                    guard let did = applySettings(rt: rt, vdisp: vdisp, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI),
                          isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) else {
                        if preID != 0 {
                            recordVirtualDisplayID(preID)
                        }
                        return nil
                    }
                    return (vdisp, did)
                }
                guard let (vdisp, did) = created else {
                    restorePhysicalDisplayModesIfChanged(savedPhysical, excluding: 0)
                    return nil
                }

                restorePhysicalDisplayModesIfChanged(savedPhysical, excluding: did)

                let nowNs = DispatchTime.now().uptimeNanoseconds
                lock.withLock {
                    displayObj = vdisp
                    currentDisplayID = did
                    currentW = logicalW
                    currentH = logicalH
                    currentHiDPI = hiDPI
                    recentVirtualDisplayIDs[did] = max(recentVirtualDisplayIDs[did] ?? 0, nowNs &+ 2_500_000_000)
                }
                return did
            }
        }
    }

    func teardown() {
        opLock.withLock {
            teardownLocked()
        }
    }

    private func teardownLocked() {
        let hasExisting: Bool = lock.withLock { displayObj != nil || currentDisplayID != 0 }
        guard hasExisting else { return }

        withSelfMutationGuard {
            let curID = lock.withLock { currentDisplayID }
            let savedPhysical = snapshotPhysicalDisplayModes(excluding: curID)
            let oldID: CGDirectDisplayID = autoreleasepool {
                let (old, did): (AnyObject?, CGDirectDisplayID) = lock.withLock {
                    let o = displayObj
                    let d = currentDisplayID
                    if d != 0 {
                        let nowNs = DispatchTime.now().uptimeNanoseconds
                        recentVirtualDisplayIDs[d] = max(recentVirtualDisplayIDs[d] ?? 0, nowNs &+ 2_500_000_000)
                    }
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
                recordVirtualDisplayID(oldID)
            }
            restorePhysicalDisplayModesIfChanged(savedPhysical, excluding: oldID)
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
            if did != 0 {
                recordVirtualDisplayID(did)
            }
            return did != 0 ? did : nil
        }
        guard let did = appliedID else { return nil }
        defer {
            recordVirtualDisplayID(did)
        }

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

        // Prevent macOS WindowServer from auto-mirroring the virtual display onto a physical monitor.
        _ = ensureNotMirrored(did)

        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let expectedPxW = Int(logicalW) * (hiDPI ? 2 : 1)
        let expectedPxH = Int(logicalH) * (hiDPI ? 2 : 1)
        for _ in 0..<25 {
            if CGDisplayIsInMirrorSet(did) != 0 {
                _ = ensureNotMirrored(did)
            }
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
                    if CGConfigureDisplayWithDisplayMode(cfg, did, exactMode, nil) == .success {
                        _ = CGCompleteDisplayConfiguration(cfg, .forSession)
                    } else {
                        _ = CGCancelDisplayConfiguration(cfg)
                    }
                }
                Thread.sleep(forTimeInterval: 0.12)
                if isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) {
                    break
                }
            } else {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        guard isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) else {
            return nil
        }

        repositionAdjacentToRightmostPhysicalDisplay(did)
        return isDisplayModeReady(did, logicalW: logicalW, logicalH: logicalH, hiDPI: hiDPI) ? did : nil
    }

    private func isDisplayModeReady(_ did: CGDirectDisplayID, logicalW: UInt32, logicalH: UInt32, hiDPI: Bool) -> Bool {
        if CGDisplayIsInMirrorSet(did) != 0 {
            return false
        }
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

    func isOwnVirtualDisplay(_ did: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(did) == Self.vendorID && CGDisplayModelNumber(did) == Self.productID
    }

    private struct SavedPhysicalMode {
        let mode: CGDisplayMode
        let wasMirrored: Bool
    }

    private func snapshotPhysicalDisplayModes(excluding virtualID: CGDirectDisplayID) -> [CGDirectDisplayID: SavedPhysicalMode] {
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var onlineCount: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount) == .success else { return [:] }

        var saved: [CGDirectDisplayID: SavedPhysicalMode] = [:]
        for i in 0..<Int(onlineCount) {
            let otherID = onlineIDs[i]
            if otherID == virtualID || isOwnVirtualDisplay(otherID) { continue }
            // Skip displays already mirroring our virtual display so we never snapshot a corrupted mode.
            if virtualID != 0 && CGDisplayMirrorsDisplay(otherID) == virtualID { continue }
            guard let mode = CGDisplayCopyDisplayMode(otherID) else { continue }
            saved[otherID] = SavedPhysicalMode(mode: mode, wasMirrored: CGDisplayIsInMirrorSet(otherID) != 0)
        }
        return saved
    }

    private func ensureNotMirrored(_ did: CGDirectDisplayID) -> Bool {
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var onlineCount: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount) == .success else { return false }

        var toUnmirror: [CGDirectDisplayID] = []
        if CGDisplayIsInMirrorSet(did) != 0 || CGDisplayMirrorsDisplay(did) != kCGNullDirectDisplay {
            toUnmirror.append(did)
        }
        for i in 0..<Int(onlineCount) {
            let otherID = onlineIDs[i]
            if otherID == did { continue }
            if CGDisplayMirrorsDisplay(otherID) == did {
                toUnmirror.append(otherID)
            }
        }
        guard !toUnmirror.isEmpty else { return true }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return false }
        var appliedAny = false
        for targetID in toUnmirror {
            if CGConfigureDisplayMirrorOfDisplay(cfg, targetID, kCGNullDirectDisplay) == .success {
                appliedAny = true
            }
        }
        guard appliedAny else {
            _ = CGCancelDisplayConfiguration(cfg)
            return false
        }
        // Per Apple docs, CGCompleteDisplayConfiguration always releases cfg even on error — never cancel after it.
        guard CGCompleteDisplayConfiguration(cfg, .forSession) == .success else {
            return false
        }
        Thread.sleep(forTimeInterval: 0.15)
        return CGDisplayIsInMirrorSet(did) == 0
    }

    private func restorePhysicalDisplayModesIfChanged(
        _ saved: [CGDirectDisplayID: SavedPhysicalMode],
        excluding virtualID: CGDirectDisplayID
    ) {
        guard !saved.isEmpty else { return }
        var onlineIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var onlineCount: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &onlineIDs, &onlineCount) == .success else { return }
        let onlineSet = Set(onlineIDs[0..<Int(onlineCount)])

        var modesToRestore: [(CGDirectDisplayID, CGDisplayMode)] = []
        var unmirrorIDs: [CGDirectDisplayID] = []
        for (physID, snap) in saved {
            if physID == virtualID || isOwnVirtualDisplay(physID) || !onlineSet.contains(physID) { continue }
            // Only unmirror if macOS mirrored this physical display WITH our virtual display (never break
            // an unrelated user-configured physical mirror pair, and never match kCGNullDirectDisplay == 0!).
            let mirrorTarget = CGDisplayMirrorsDisplay(physID)
            if !snap.wasMirrored && mirrorTarget != kCGNullDirectDisplay && (mirrorTarget == virtualID || isOwnVirtualDisplay(mirrorTarget)) {
                unmirrorIDs.append(physID)
            }
            if let cur = CGDisplayCopyDisplayMode(physID) {
                let same = cur.width == snap.mode.width
                    && cur.height == snap.mode.height
                    && cur.pixelWidth == snap.mode.pixelWidth
                    && cur.pixelHeight == snap.mode.pixelHeight
                    && abs(cur.refreshRate - snap.mode.refreshRate) < 0.5
                if !same {
                    modesToRestore.append((physID, snap.mode))
                }
            }
        }
        guard !modesToRestore.isEmpty || !unmirrorIDs.isEmpty else { return }

        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        var configuredAny = false
        for physID in unmirrorIDs {
            if CGConfigureDisplayMirrorOfDisplay(cfg, physID, kCGNullDirectDisplay) == .success {
                configuredAny = true
            }
        }
        for (physID, mode) in modesToRestore {
            if CGConfigureDisplayWithDisplayMode(cfg, physID, mode, nil) == .success {
                configuredAny = true
            }
        }
        guard configuredAny else {
            _ = CGCancelDisplayConfiguration(cfg)
            return
        }
        // Per Apple docs, CGCompleteDisplayConfiguration always releases cfg even on error — never cancel after it.
        _ = CGCompleteDisplayConfiguration(cfg, .forSession)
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
                if CGConfigureDisplayOrigin(posCfg, did, targetX, targetY) == .success {
                    _ = CGCompleteDisplayConfiguration(posCfg, .forSession)
                    Thread.sleep(forTimeInterval: 0.18)
                } else {
                    _ = CGCancelDisplayConfiguration(posCfg)
                }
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
    private var engaging = false
    private var blackoutApplied = false
    private var engagedEpoch: UInt64 = 0
    private var desiredPrivacy = false
    private var desiredEpoch: UInt64 = 0
    private var usingWindowLayer = false
    private var permanentlyDisabled = false
    private var windows: [NSWindow] = []
    private var windowsByDisplayID: [CGDirectDisplayID: NSWindow] = [:]
    private var windowIDs: Set<CGWindowID> = []
    private var guardTimer: DispatchSourceTimer?
    private var gammaIgnoredStreak = 0
    private var gammaNextRetry: Date = .distantPast
    private var blackoutLostHandler: ((UInt64) -> Void)? = nil

    /// Synchronously mirrors ScreenStreamer's desired privacy state & epoch into PrivacyCurtain.lock
    /// (called under stateLock -> PrivacyCurtain.lock) so main-thread engage/disable checks and
    /// uncover operations execute atomically under ONE mutex with zero lock-release race window!
    func syncDesiredState(privacy: Bool, epoch: UInt64) {
        lock.withLock {
            desiredPrivacy = privacy
            desiredEpoch = epoch
        }
    }

    func setOnBlackoutLost(_ handler: @escaping (UInt64) -> Void) {
        lock.withLock {
            blackoutLostHandler = handler
        }
    }

    private func notifyBlackoutLost(epoch: UInt64) {
        let handler: ((UInt64) -> Void)? = lock.withLock {
            guard !permanentlyDisabled else { return nil }
            return blackoutLostHandler
        }
        handler?(epoch)
    }

    var isEnabled: Bool {
        lock.withLock { enabled }
    }

    var isUsingWindowLayer: Bool {
        lock.withLock { enabled && usingWindowLayer }
    }

    var needsCleanup: Bool {
        lock.withLock { enabled || blackoutApplied || !windowIDs.isEmpty }
    }

    var excludedWindowIDs: Set<CGWindowID> {
        lock.withLock { windowIDs }
    }

    private static func screenDisplayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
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
    /// Completion receives `(engaged, safeToWake)`:
    /// - `engaged`: true ONLY when either excluded cover windows cover every screen OR zero-gamma verified on every display.
    /// - `safeToWake`: true ONLY when excluded cover windows cover every active NSScreen (never wake on gamma-only fallback).
    func engageBlackout(
        useWindows: Bool,
        privacyEpoch: UInt64,
        completion: @escaping (Bool, Bool) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion(false, false)
                return
            }
            let result = self.engageBlackoutOnMain(useWindows: useWindows, privacyEpoch: privacyEpoch)
            completion(result.engaged, result.safeToWake)
        }
    }

    /// Immediately refreshes zero-gamma and cover windows on the main thread when a monitor is hotplugged,
    /// woken, or resized while Privacy Curtain is active — eliminating any 400-850ms desktop exposure gap.
    /// Existing display cover windows are resized in-place (preserving their already-excluded CGWindowIDs),
    /// while newly attached screens receive an immediate opaque cover window.
    func refreshBlackoutImmediatelyIfEnabled() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let (isOn, useWinLayer, isTerm, lostEpoch): (Bool, Bool, Bool, UInt64) = self.lock.withLock {
                (self.enabled, self.usingWindowLayer, self.permanentlyDisabled, self.engagedEpoch)
            }
            guard isOn, !isTerm else { return }
            if useWinLayer {
                self.prepareWindowsOnMain()
            }
            let curWins = self.lock.withLock { self.windows }
            let windowsCoverAllNow = useWinLayer && Self.windowsCoverAllScreens(curWins, screens: NSScreen.screens)
            self.gammaNextRetry = .distantPast
            let gammaOK = self.applyZeroGammaAllDisplays(allowBackoff: windowsCoverAllNow)
            if !windowsCoverAllNow && !gammaOK {
                // Lost full-screen blackout protection: fail closed atomically under lock ONLY if
                // neither shutdown nor a newer privacy ON toggle superseded lostEpoch!
                let didFailClosed: Bool = self.lock.withLock {
                    guard !self.permanentlyDisabled else { return false }
                    guard !self.desiredPrivacy || self.desiredEpoch == lostEpoch else { return false }
                    self.disableOnMainLocked()
                    return true
                }
                if didFailClosed {
                    self.notifyBlackoutLost(epoch: lostEpoch)
                }
            }
        }
    }

    func checkScreensMatch(completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion(true)
                return
            }
            let (isOn, useWinLayer, isTerm, existing): (Bool, Bool, Bool, [NSWindow]) = self.lock.withLock {
                (self.enabled, self.usingWindowLayer, self.permanentlyDisabled, self.windows)
            }
            // Only enforce window-to-screen matching when window layer is active (in gamma-only mode
            // windows is intentionally empty and gamma refresh handles geometry changes without restart loops).
            guard isOn, useWinLayer, !isTerm else {
                completion(true)
                return
            }
            completion(Self.windowsCoverAllScreens(existing, screens: NSScreen.screens))
        }
    }

    private static func windowsCoverAllScreens(_ wins: [NSWindow], screens: [NSScreen]) -> Bool {
        guard !wins.isEmpty, wins.count == screens.count else { return false }
        return screens.allSatisfy { scr in
            wins.contains { win in
                abs(win.frame.origin.x - scr.frame.origin.x) <= 1
                    && abs(win.frame.origin.y - scr.frame.origin.y) <= 1
                    && abs(win.frame.width - scr.frame.width) <= 1
                    && abs(win.frame.height - scr.frame.height) <= 1
            }
        }
    }

    /// Atomically disables blackout on the main thread ONLY if !permanentlyDisabled && !desiredPrivacy && desiredEpoch == expectedEpoch.
    /// Completion receives `true` iff this call actually performed the disable.
    func disable(expectedEpoch: UInt64, completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            let didDisable: Bool = self.lock.withLock {
                guard !self.permanentlyDisabled, !self.desiredPrivacy, self.desiredEpoch == expectedEpoch else {
                    return false
                }
                self.disableOnMainLocked()
                return true
            }
            completion(didDisable)
        }
    }

    /// Synchronously latches permanentlyDisabled during shutdownAndExit() (under stateLock -> PrivacyCurtain.lock)
    /// so no queued disable(), guardTimer, or refresh can uncover the screen between isStopping=true and teardownSafely().
    func beginShutdownLockout() -> Bool {
        lock.withLock {
            permanentlyDisabled = true
            return enabled || engaging || blackoutApplied
        }
    }

    /// Locks Mac screen FIRST, waits briefly for loginwindow to cover the desktop,
    /// then restores displays so desktop content never flashes to bystanders on disconnect.
    func teardownSafely(wasActive: Bool? = nil, lockIfActive: Bool) {
        let active: Bool = lock.withLock {
            permanentlyDisabled = true
            return (wasActive ?? false) || enabled || engaging || blackoutApplied
        }
        if active && lockIfActive {
            lockMacScreenImmediate()
            Thread.sleep(forTimeInterval: 0.45)
        }
        let teardownWork = {
            self.lock.withLock {
                self.disableOnMainLocked()
            }
        }
        if Thread.isMainThread {
            teardownWork()
        } else {
            DispatchQueue.main.sync(execute: teardownWork)
        }
    }

    private func prepareWindowsOnMain() {
        let (isTerm, existing, existingByID, alreadyBlackedOut): (Bool, [NSWindow], [CGDirectDisplayID: NSWindow], Bool) = lock.withLock {
            (permanentlyDisabled, windows, windowsByDisplayID, enabled)
        }
        guard !isTerm else { return }

        let screens = NSScreen.screens
        let initialAlpha: CGFloat = alreadyBlackedOut ? 0.999 : 0.001
        let maxLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)))

        var nextWindows: [NSWindow] = []
        var nextByID: [CGDirectDisplayID: NSWindow] = [:]
        var ids = Set<CGWindowID>()
        var reused = Set<ObjectIdentifier>()

        for screen in screens {
            let did = Self.screenDisplayID(screen)
            if did != 0, let prev = existingByID[did], !reused.contains(ObjectIdentifier(prev)) {
                // Reuse existing cover window in-place so its CGWindowID stays identical (still excluded in SCContentFilter!).
                reused.insert(ObjectIdentifier(prev))
                if abs(prev.frame.origin.x - screen.frame.origin.x) > 1
                    || abs(prev.frame.origin.y - screen.frame.origin.y) > 1
                    || abs(prev.frame.width - screen.frame.width) > 1
                    || abs(prev.frame.height - screen.frame.height) > 1 {
                    prev.setFrame(screen.frame, display: true)
                }
                if alreadyBlackedOut {
                    prev.backgroundColor = NSColor(white: 0, alpha: 0.999)
                }
                prev.orderFrontRegardless()
                nextWindows.append(prev)
                nextByID[did] = prev
                if prev.windowNumber > 0 {
                    ids.insert(CGWindowID(prev.windowNumber))
                }
                continue
            }

            let win = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            win.isOpaque = false
            win.backgroundColor = NSColor(white: 0, alpha: initialAlpha)
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.canHide = false
            win.isExcludedFromWindowsMenu = true
            win.animationBehavior = .none
            win.level = maxLevel
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            win.setFrame(screen.frame, display: true)
            win.orderFrontRegardless()
            nextWindows.append(win)
            if did != 0 {
                nextByID[did] = win
            }
            if win.windowNumber > 0 {
                ids.insert(CGWindowID(win.windowNumber))
            }
        }

        for old in existing where !reused.contains(ObjectIdentifier(old)) {
            old.orderOut(nil)
            old.close()
        }

        let committed: Bool = lock.withLock {
            if permanentlyDisabled && !alreadyBlackedOut {
                return false
            }
            windows = nextWindows
            windowsByDisplayID = nextByID
            windowIDs = ids
            return true
        }
        if !committed {
            for w in nextWindows {
                w.orderOut(nil)
                w.close()
            }
        }
    }

    private func engageBlackoutOnMain(
        useWindows: Bool,
        privacyEpoch: UInt64
    ) -> (engaged: Bool, safeToWake: Bool) {
        // Atomically verify desiredPrivacy, desiredEpoch, and !permanentlyDisabled under PrivacyCurtain.lock
        // so no concurrent privacy ON or shutdown can race between the check and disableOnMainLocked()!
        let canBegin: Bool = lock.withLock {
            guard !permanentlyDisabled else { return false }
            if !desiredPrivacy {
                disableOnMainLocked()
                return false
            }
            guard desiredEpoch == privacyEpoch else {
                // Superseded by a newer privacy ON toggle: leave existing blackout untouched.
                return false
            }
            engaging = true
            blackoutApplied = true
            return true
        }
        guard canBegin else { return (false, false) }
        defer {
            lock.withLock { engaging = false }
        }

        let screens = NSScreen.screens
        let wins = lock.withLock { windows }
        var windowLayerCoversAll = false

        gammaIgnoredStreak = 0
        gammaNextRetry = .distantPast
        let gammaVerified: Bool

        if useWindows {
            for win in wins {
                win.backgroundColor = NSColor(white: 0, alpha: 0.999)
                win.orderFrontRegardless()
            }
            windowLayerCoversAll = Self.windowsCoverAllScreens(wins, screens: screens)
            gammaVerified = applyZeroGammaAllDisplays(allowBackoff: false)
        } else {
            // Verify hardware zero-gamma blackout FIRST while any existing cover windows remain up,
            // so a restart whose window exclusion failed never briefly uncovers a blacked-out desktop
            // AND never closes windows after permanentlyDisabled or a newer ON toggle!
            gammaVerified = applyZeroGammaAllDisplays(allowBackoff: false)
            guard gammaVerified else {
                lock.withLock {
                    guard !permanentlyDisabled else { return }
                    // Only uncover if NO newer privacy ON toggle superseded privacyEpoch!
                    if !desiredPrivacy || desiredEpoch == privacyEpoch {
                        disableOnMainLocked()
                    }
                }
                return (false, false)
            }
            let closedOK: Bool = lock.withLock {
                guard !permanentlyDisabled else { return false }
                if !desiredPrivacy {
                    disableOnMainLocked()
                    return false
                }
                guard desiredEpoch == privacyEpoch else {
                    // Superseded by a newer ON toggle: preserve existing blackout untouched.
                    return false
                }
                let oldWins = windows
                windows = []
                windowsByDisplayID = [:]
                windowIDs = []
                for win in oldWins {
                    win.orderOut(nil)
                    win.close()
                }
                return true
            }
            guard closedOK else { return (false, false) }
        }

        // Privacy is genuinely engaged ONLY when either excluded cover windows cover every active screen
        // OR hardware zero-gamma blackout succeeded & read back as zero on every online display.
        let engaged = windowLayerCoversAll || gammaVerified
        guard engaged else {
            lock.withLock {
                guard !permanentlyDisabled else { return }
                if !desiredPrivacy || desiredEpoch == privacyEpoch {
                    disableOnMainLocked()
                }
            }
            return (false, false)
        }

        // Only treat window layer as complete when excluded windows genuinely cover EVERY active screen.
        let fullWindowLayer = windowLayerCoversAll

        let committedTimer: DispatchSourceTimer? = lock.withLock {
            guard !permanentlyDisabled else { return nil }
            if !desiredPrivacy {
                disableOnMainLocked()
                return nil
            }
            guard desiredEpoch == privacyEpoch else {
                // Superseded by a newer ON toggle: leave blackoutApplied=true & existing blackout untouched!
                return nil
            }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let (isOn, useWinLayer, term, lostEpoch): (Bool, Bool, Bool, UInt64) = self.lock.withLock {
                    (self.enabled, self.usingWindowLayer, self.permanentlyDisabled, self.engagedEpoch)
                }
                guard isOn, !term else { return }
                let curWins = self.lock.withLock { self.windows }
                var windowsCoverAllNow = useWinLayer && Self.windowsCoverAllScreens(curWins, screens: NSScreen.screens)
                if useWinLayer && !windowsCoverAllNow {
                    self.prepareWindowsOnMain()
                    let updatedWins = self.lock.withLock { self.windows }
                    windowsCoverAllNow = Self.windowsCoverAllScreens(updatedWins, screens: NSScreen.screens)
                }
                let gammaOK = self.applyZeroGammaAllDisplays(allowBackoff: windowsCoverAllNow)
                if windowsCoverAllNow {
                    let liveWins = self.lock.withLock { self.windows }
                    for w in liveWins {
                        w.orderFrontRegardless()
                    }
                } else if !gammaOK {
                    // Lost full-screen blackout protection: fail closed atomically under lock ONLY if
                    // neither shutdown nor a newer privacy ON toggle superseded lostEpoch!
                    let didFailClosed: Bool = self.lock.withLock {
                        guard !self.permanentlyDisabled else { return false }
                        guard !self.desiredPrivacy || self.desiredEpoch == lostEpoch else { return false }
                        self.disableOnMainLocked()
                        return true
                    }
                    if didFailClosed {
                        self.notifyBlackoutLost(epoch: lostEpoch)
                    }
                }
            }
            enabled = true
            engagedEpoch = privacyEpoch
            usingWindowLayer = fullWindowLayer
            guardTimer?.cancel()
            guardTimer = timer
            return timer
        }
        guard let timer = committedTimer else {
            return (false, false)
        }
        timer.resume()
        // Only wake a sleeping display when verified excluded cover windows cover every active NSScreen
        // (never wake a dark display under gamma-only fallback since HDR/Apple Silicon can bypass gamma LUTs).
        return (true, windowLayerCoversAll)
    }

    /// Must be called strictly on the main thread while holding `PrivacyCurtain.lock`.
    /// Holding lock across ColorSync restore and closing delegate-free borderless NSWindows guarantees
    /// strict mutual exclusion with beginShutdownLockout() and syncDesiredState().
    private func disableOnMainLocked() {
        let oldWins = windows
        let oldTimer = guardTimer
        enabled = false
        blackoutApplied = false
        usingWindowLayer = false
        windows = []
        windowsByDisplayID = [:]
        windowIDs = []
        guardTimer = nil
        oldTimer?.cancel()
        CGDisplayRestoreColorSyncSettings()
        for w in oldWins {
            w.orderOut(nil)
            w.close()
        }
    }

    @discardableResult
    private func applyZeroGammaAllDisplays(allowBackoff: Bool) -> Bool {
        if allowBackoff && Date() < gammaNextRetry { return false }
        var expectedCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &expectedCount) == .success, expectedCount > 0 else { return false }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(expectedCount) + 4)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displayIDs.count), &displayIDs, &count) == .success, count > 0 else { return false }
        var zero = [CGGammaValue](repeating: 0.0, count: 256)
        var anyResetNeeded = false
        var allVerifiedZero = true
        for idx in 0..<Int(count) {
            let did = displayIDs[idx]
            var r = [CGGammaValue](repeating: 1, count: 256)
            var g = [CGGammaValue](repeating: 1, count: 256)
            var b = [CGGammaValue](repeating: 1, count: 256)
            var sampleCount: UInt32 = 0
            let readOK = CGGetDisplayTransferByTable(did, 256, &r, &g, &b, &sampleCount) == .success && sampleCount > 0
            let sampleN = Int(min(sampleCount, 256))
            let alreadyZero = readOK
                && (r[0..<sampleN].max() ?? 1.0) <= 0.001
                && (g[0..<sampleN].max() ?? 1.0) <= 0.001
                && (b[0..<sampleN].max() ?? 1.0) <= 0.001
            if !alreadyZero {
                anyResetNeeded = true
                let setStatus = CGSetDisplayTransferByTable(did, 256, &zero, &zero, &zero)
                if setStatus == .success {
                    var vr = [CGGammaValue](repeating: 1, count: 256)
                    var vg = [CGGammaValue](repeating: 1, count: 256)
                    var vb = [CGGammaValue](repeating: 1, count: 256)
                    var vCount: UInt32 = 0
                    let vReadOK = CGGetDisplayTransferByTable(did, 256, &vr, &vg, &vb, &vCount) == .success && vCount > 0
                    let vN = Int(min(vCount, 256))
                    let nowZero = vReadOK
                        && (vr[0..<vN].max() ?? 1.0) <= 0.001
                        && (vg[0..<vN].max() ?? 1.0) <= 0.001
                        && (vb[0..<vN].max() ?? 1.0) <= 0.001
                    if !nowZero {
                        allVerifiedZero = false
                    }
                } else {
                    allVerifiedZero = false
                }
            }
        }
        if allowBackoff {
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
        } else {
            gammaIgnoredStreak = 0
            gammaNextRetry = .distantPast
        }
        return allVerifiedZero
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

// MARK: - Power, App Nap & Display Wake Lifecycle Guard

private final class PowerActivityGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var appNapActivity: NSObjectProtocol?
    private var displaySleepAssertionID: IOPMAssertionID = 0
    private var userActivityAssertionID: IOPMAssertionID = 0

    func beginStreaming(audioOnly: Bool, suppressDisplayWake: Bool) {
        lock.withLock {
            if appNapActivity == nil {
                appNapActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "LivingRoomStream active low-latency streaming"
                )
            }
            if audioOnly {
                if displaySleepAssertionID != 0 {
                    IOPMAssertionRelease(displaySleepAssertionID)
                    displaySleepAssertionID = 0
                }
                if userActivityAssertionID != 0 {
                    IOPMAssertionRelease(userActivityAssertionID)
                    userActivityAssertionID = 0
                }
                return
            }
            // Never wake a sleeping display before Privacy Curtain blackout is engaged!
            if !suppressDisplayWake {
                _ = IOPMAssertionDeclareUserActivity(
                    "LivingRoomStream remote session" as CFString,
                    kIOPMUserActiveLocal,
                    &userActivityAssertionID
                )
            }
            if displaySleepAssertionID == 0 {
                var aid: IOPMAssertionID = 0
                let st = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "LivingRoomStream active screen capture" as CFString,
                    &aid
                )
                if st == kIOReturnSuccess && aid != 0 {
                    displaySleepAssertionID = aid
                }
            }
        }
    }

    func declareUserActivity() {
        lock.withLock {
            _ = IOPMAssertionDeclareUserActivity(
                "LivingRoomStream wake recovery" as CFString,
                kIOPMUserActiveLocal,
                &userActivityAssertionID
            )
        }
    }

    func endStreaming() {
        lock.withLock {
            if let act = appNapActivity {
                ProcessInfo.processInfo.endActivity(act)
                appNapActivity = nil
            }
            if displaySleepAssertionID != 0 {
                IOPMAssertionRelease(displaySleepAssertionID)
                displaySleepAssertionID = 0
            }
            if userActivityAssertionID != 0 {
                IOPMAssertionRelease(userActivityAssertionID)
                userActivityAssertionID = 0
            }
        }
    }

    deinit {
        endStreaming()
    }
}

private let displayReconfigCallback: CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
    // Only act after macOS commits the display reconfiguration (ignore begin phase).
    guard !flags.contains(.beginConfigurationFlag) else { return }
    let relevant: CGDisplayChangeSummaryFlags = [
        .addFlag, .removeFlag, .enabledFlag, .disabledFlag,
        .setModeFlag, .movedFlag, .desktopShapeChangedFlag, .mirrorFlag, .unMirrorFlag,
    ]
    guard !flags.intersection(relevant).isEmpty, let userInfo else { return }
    let streamer = Unmanaged<ScreenStreamer>.fromOpaque(userInfo).takeUnretainedValue()
    streamer.handleDisplayReconfiguration(displayID: displayID, flags: flags)
}

private final class CursorShapeMonitor {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var isRunning: Bool = false
    private var timer: DispatchSourceTimer?
    private var lastShape: String? = nil
    private var onShapeChange: ((String) -> Void)? = nil

    // Lazily populated strictly on DispatchQueue.main from standard AppKit NSCursor bitmaps.
    private static var knownShapesByFingerprint: [UInt64: String]? = nil

    private static func mixFNV(_ hash: inout UInt64, byte: UInt8) {
        hash ^= UInt64(byte)
        hash &*= 0x100000001b3
    }

    private static func mixFNV(_ hash: inout UInt64, uint64 value: UInt64) {
        var v = value.littleEndian
        for _ in 0..<8 {
            mixFNV(&hash, byte: UInt8(truncatingIfNeeded: v))
            v >>= 8
        }
    }

    private static func mixFNV(_ hash: inout UInt64, ptr: UnsafePointer<UInt8>, count: Int) {
        for i in 0..<count {
            hash ^= UInt64(ptr[i])
            hash &*= 0x100000001b3
        }
    }

    private static func fingerprint(for cursor: NSCursor) -> UInt64? {
        var hash: UInt64 = 0xcbf29ce484222325
        let hot = cursor.hotSpot
        mixFNV(&hash, uint64: (hot.x + 0.0).bitPattern)
        mixFNV(&hash, uint64: (hot.y + 0.0).bitPattern)
        let sz = cursor.image.size
        mixFNV(&hash, uint64: (sz.width + 0.0).bitPattern)
        mixFNV(&hash, uint64: (sz.height + 0.0).bitPattern)

        let reps = cursor.image.representations
        var bitmaps: [NSBitmapImageRep] = []
        bitmaps.reserveCapacity(reps.count)
        for rep in reps {
            guard let bmp = rep as? NSBitmapImageRep,
                  bmp.pixelsWide > 0,
                  bmp.pixelsHigh > 0,
                  bmp.bitsPerPixel > 0,
                  bmp.bitmapData != nil else {
                bitmaps.removeAll()
                break
            }
            bitmaps.append(bmp)
        }

        if !bitmaps.isEmpty {
            mixFNV(&hash, byte: 1)
            mixFNV(&hash, uint64: UInt64(bitmaps.count))
            for bmp in bitmaps {
                mixFNV(&hash, uint64: UInt64(bitPattern: Int64(bmp.pixelsWide)))
                mixFNV(&hash, uint64: UInt64(bitPattern: Int64(bmp.pixelsHigh)))
                mixFNV(&hash, uint64: UInt64(bitPattern: Int64(bmp.bitsPerPixel)))
                mixFNV(&hash, uint64: UInt64(bitPattern: Int64(bmp.samplesPerPixel)))
                mixFNV(&hash, uint64: UInt64(bmp.bitmapFormat.rawValue))
                mixFNV(&hash, byte: bmp.isPlanar ? 1 : 0)
                if bmp.isPlanar {
                    let planeCount = min(5, max(0, bmp.numberOfPlanes))
                    var planes = [UnsafeMutablePointer<UInt8>?](repeating: nil, count: 5)
                    planes.withUnsafeMutableBufferPointer { buf in
                        bmp.getBitmapDataPlanes(buf.baseAddress!)
                    }
                    let bpp = bmp.bitsPerSample > 0 ? bmp.bitsPerSample : bmp.bitsPerPixel
                    let rowBytes = min(bmp.bytesPerRow, (bmp.pixelsWide * bpp + 7) / 8)
                    for p in 0..<planeCount {
                        mixFNV(&hash, uint64: UInt64(p))
                        if let ptr = planes[p], rowBytes > 0 {
                            for row in 0..<bmp.pixelsHigh {
                                mixFNV(&hash, ptr: ptr.advanced(by: row * bmp.bytesPerRow), count: rowBytes)
                            }
                        }
                    }
                } else if let ptr = bmp.bitmapData {
                    let rowBytes = min(bmp.bytesPerRow, (bmp.pixelsWide * bmp.bitsPerPixel + 7) / 8)
                    if rowBytes > 0 {
                        if rowBytes == bmp.bytesPerRow {
                            mixFNV(&hash, ptr: ptr, count: rowBytes * bmp.pixelsHigh)
                        } else {
                            for row in 0..<bmp.pixelsHigh {
                                mixFNV(&hash, ptr: ptr.advanced(by: row * bmp.bytesPerRow), count: rowBytes)
                            }
                        }
                    }
                }
            }
            return hash
        }

        guard let tiff = cursor.image.tiffRepresentation, !tiff.isEmpty else { return nil }
        mixFNV(&hash, byte: 2)
        tiff.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                mixFNV(&hash, ptr: base, count: raw.count)
            }
        }
        return hash
    }

    private static func lookupTableOnMain() -> [UInt64: String] {
        if let cached = knownShapesByFingerprint {
            return cached
        }
        let standardPairs: [(NSCursor, String)] = [
            (.arrow, "default"),
            (.iBeam, "text"),
            (.iBeamCursorForVerticalLayout, "text"),
            (.pointingHand, "pointer"),
            (.openHand, "grab"),
            (.closedHand, "grabbing"),
            (.resizeLeftRight, "ew-resize"),
            (.resizeLeft, "ew-resize"),
            (.resizeRight, "ew-resize"),
            (.resizeUpDown, "ns-resize"),
            (.resizeUp, "ns-resize"),
            (.resizeDown, "ns-resize"),
            (.crosshair, "crosshair"),
            (.operationNotAllowed, "not-allowed"),
        ]
        var map: [UInt64: String] = [:]
        map.reserveCapacity(standardPairs.count)
        for (cursor, shape) in standardPairs {
            if let fp = fingerprint(for: cursor), map[fp] == nil {
                map[fp] = shape
            }
        }
        knownShapesByFingerprint = map
        return map
    }

    private static func currentSystemShapeOnMain() -> String? {
        guard let current = NSCursor.currentSystem else {
            return "default"
        }
        // While typing on macOS, WindowServer temporarily swaps the cursor to a 1x1 transparent image;
        // preserve the previous logical cursor shape (e.g. "text") instead of flickering to arrow.
        let sz = current.image.size
        if sz.width <= 1.5 && sz.height <= 1.5 {
            return nil
        }
        guard let fp = fingerprint(for: current) else {
            return "default"
        }
        return lookupTableOnMain()[fp] ?? "default"
    }

    func setActive(_ active: Bool, emitImmediately: Bool = true, onShapeChange: ((String) -> Void)? = nil) {
        let myGen: UInt64 = lock.withLock {
            if !active {
                generation &+= 1
                isRunning = false
                self.onShapeChange = nil
                return generation
            }
            if let cb = onShapeChange {
                self.onShapeChange = cb
            }
            if !isRunning {
                generation &+= 1
                isRunning = true
            }
            return generation
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let stillActive: Bool = self.lock.withLock {
                self.isRunning && self.generation == myGen
            }
            if !stillActive {
                self.timer?.cancel()
                self.timer = nil
                self.lastShape = nil
                return
            }
            if emitImmediately {
                self.lastShape = nil
                self.pollOnMain(expectedGen: myGen)
            }
            if self.timer == nil {
                let t = DispatchSource.makeTimerSource(queue: .main)
                t.schedule(deadline: .now() + .milliseconds(33), repeating: .milliseconds(33), leeway: .milliseconds(8))
                t.setEventHandler { [weak self] in
                    self?.pollOnMain(expectedGen: myGen)
                }
                t.resume()
                self.timer = t
            }
        }
    }

    func stop() {
        setActive(false)
    }

    private func pollOnMain(expectedGen: UInt64) {
        let callback: ((String) -> Void)? = lock.withLock {
            guard isRunning && generation == expectedGen else { return nil }
            return onShapeChange
        }
        guard let callback else {
            timer?.cancel()
            timer = nil
            lastShape = nil
            return
        }
        guard let shape = Self.currentSystemShapeOnMain() else {
            if lastShape == nil {
                lastShape = "default"
                callback("default")
            }
            return
        }
        if shape != lastShape {
            lastShape = shape
            callback(shape)
        }
    }
}

final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let settleDelaysMs: [Int] = [75, 40, 50, 60, 75, 90, 105, 120]
    private static let maxDropRetries: Int = 3
    private static let maxFirstFrameKicks: Int = 12
    private static let maxStreamErrorRecoveries: Int = 3
    private static let streamErrorWindowNs: UInt64 = 20_000_000_000

    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func tryFire() -> Bool {
            lock.withLock {
                if fired { return false }
                fired = true
                return true
            }
        }
    }

    private let captureQueue = DispatchQueue(label: "livingroom.stream.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "livingroom.stream.audio", qos: .userInteractive)
    private let stateLock = NSLock()

    private var stream: SCStream?
    private var activeTargetDisplay: SCDisplay?
    private var compressionSession: VTCompressionSession?
    private var encoderGeneration: UInt64 = 0
    private var audioEncoder: AudioAACEncoder?
    private let privacyCurtain = PrivacyCurtain()
    private let virtualDisplay = VirtualDisplayController()
    private let powerGuard = PowerActivityGuard()
    private let cursorMonitor = CursorShapeMonitor()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private var displayReconfigRegistered: Bool = false
    private var recoveryWork: DispatchWorkItem?
    private var curtainCheckWork: DispatchWorkItem?
    private var streamErrorTimestampsNs: [UInt64] = []
    private var currentParams = StreamParams()
    private var appliedParams: StreamParams?
    private var privacyToggleEpoch: UInt64 = 0
    private var aimdOverrideBitrate: Int? = nil
    private var activeVirtualSucceeded: Bool = false
    private var encodeWidth: Int = 0
    private var encodeHeight: Int = 0
    private var activeCodec: CMVideoCodecType = kCMVideoCodecType_HEVC
    private var forceNextKeyframe: Bool = true
    private var isInSettleRateMode: Bool = false
    private var lastPixelBuffer: CVPixelBuffer?
    private var firstPictureBuffer: CVPixelBuffer?
    private var hasEmittedFirstFrame: Bool = false
    private var lastFirstFrameKickNs: UInt64 = 0
    private var firstFrameKickCount: Int = 0
    private var firstVideoPTS: CMTime? = nil
    private var lastVideoPTSUs: Int64 = 0
    private var lastVideoHostNs: UInt64 = 0
    private var lastLiveFrameHostNs: UInt64 = 0
    private var startHostTimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    // Serialized lifecycle state (prevents overlapping restarts/hot-switches/privacy toggles or dropped rapid configs)
    private var isReconfiguring: Bool = false
    private var pendingFullRestart: Bool = false
    private var pendingHotUpdate: Bool = false
    private var pendingPrivacyUpdate: Bool = false
    private var pendingCursorUpdate: Bool = false
    private var pendingReadyAck: Bool = false
    private var lastReadyPayload: [String: Any]? = nil
    private var lastEmittedReadySeq: UInt64 = 0
    private var hasEmittedReady: Bool = false
    private var isStopping: Bool = false

    // Post-stop progressive text refinement: once screen motion settles, temporarily lowers VT
    // ExpectedFrameRate and re-encodes the cached CVPixelBuffer with wider burst limits so HEVC
    // spends extra bit budget sharpening dense UI text until residuals drop below 1.2 KB.
    private var refinementEpoch: UInt64 = 0
    private var refinementStep: Int = 0
    private var refinementWork: DispatchWorkItem?
    private var lastRefineBytes: Int = Int.max

    // Bounded drop-retry recovery when VideoToolbox reports VTEncodeInfoFlags.frameDropped.
    private var dropRetryCount: Int = 0
    private var dropRetryWork: DispatchWorkItem?

    private func runOnCaptureQueue(_ body: @escaping () -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            captureQueue.async {
                body()
                cont.resume()
            }
        }
    }

    private func effectiveBitrateLocked(for params: StreamParams, virtualActive: Bool) -> Int {
        // Explicit AIMD congestion target from Go takes precedence — never override it with a 9 Mbps floor!
        if let aimd = aimdOverrideBitrate {
            return aimd
        }
        if virtualActive && params.bitrate >= 4_500_000 {
            return max(params.bitrate, 9_000_000)
        }
        return params.bitrate
    }

    private func computeTargetSize(for targetDisplay: SCDisplay, params: StreamParams, virtualActive: Bool) -> (Int, Int) {
        var nativeW = max(2, targetDisplay.width)
        var nativeH = max(2, targetDisplay.height)
        if let mode = CGDisplayCopyDisplayMode(targetDisplay.displayID) {
            if mode.pixelWidth > 0 && mode.pixelHeight > 0 {
                nativeW = mode.pixelWidth
                nativeH = mode.pixelHeight
            }
        }
        var targetW = nativeW
        var targetH = nativeH
        // On Phone Virtual Display (e.g. 720x1258 @ 2x HiDPI = 1440x2516), bypass the 1920px HD downscale
        // whenever user is on HD+ (>= 1920) so we stream untouched 1:1 native 2x Retina pixels directly to the
        // phone's 3x OLED display (zero fractional 0.76x downscale + 1.2x upscale text blur!).
        let effectiveMaxLong = (virtualActive && params.maxWidth >= 1920)
            ? max(params.maxWidth, 2600)
            : params.maxWidth
        let longEdge = max(targetW, targetH)
        if longEdge > effectiveMaxLong {
            let scale = Double(effectiveMaxLong) / Double(longEdge)
            targetW = Int((Double(nativeW) * scale).rounded())
            targetH = Int((Double(nativeH) * scale).rounded())
        }
        targetW = max(320, (targetW / 2) * 2)
        targetH = max(180, (targetH / 2) * 2)
        return (targetW, targetH)
    }

    private func makeStreamConfiguration(params: StreamParams, targetW: Int, targetH: Int) -> SCStreamConfiguration {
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
            // 0.85x frame period avoids DisplayLink phase-beat half-rate drops (e.g. 60fps -> 30fps)
            config.minimumFrameInterval = CMTime(value: 85, timescale: CMTimeScale(max(1, params.fps) * 100))
            config.showsCursor = !params.hideCursor
            config.queueDepth = 6
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.colorSpaceName = CGColorSpace.sRGB
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            config.scalesToFit = true
        }
        config.capturesAudio = params.audio
        if params.audio {
            config.sampleRate = 48000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = false
        }
        return config
    }

    private func applyRateControlProperties(
        session: VTCompressionSession,
        bitrate: Int,
        fps: Int,
        width: Int,
        height: Int,
        settleMode: Bool
    ) {
        if settleMode {
            let pixels = max(1, width * height)
            let settleFloor: Int
            if pixels <= 1280 * 720 {
                settleFloor = 2_500_000
            } else if pixels <= 1920 * 1080 {
                settleFloor = 4_000_000
            } else {
                settleFloor = 6_000_000
            }
            // Give constrained links up to 2x headroom up to the resolution floor, and drop
            // ExpectedFrameRate to 3-6 fps so VideoToolbox allocates ~10x bits per residual settle frame!
            let effectiveBitrate = min(25_000_000, max(bitrate, min(settleFloor, bitrate * 2)))
            let settleFPS = max(3, min(6, max(15, fps) / 10))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: settleFPS))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: effectiveBitrate))
            let bytesPerHalfSec = max(60_000, (effectiveBitrate * 200) / 1600) // 2.0x 0.5s window
            let limits: [NSNumber] = [NSNumber(value: bytesPerHalfSec), NSNumber(value: 0.5)]
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        } else {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: max(15, fps)))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
            let bytesPerHalfSec = max(50_000, (bitrate * 150) / 1600) // 1.5x 0.5s window
            let limits: [NSNumber] = [NSNumber(value: bytesPerHalfSec), NSNumber(value: 0.5)]
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        }
    }

    override init() {
        super.init()
        privacyCurtain.setOnBlackoutLost { [weak self] lostEpoch in
            guard let self else { return }
            self.stateLock.withLock {
                guard !self.isStopping else { return }
                self.appliedParams?.privacy = false
                self.lastReadyPayload?["privacy"] = false
                // Only clear currentParams.privacy and notify client if NO newer privacy toggle superseded lostEpoch!
                guard self.privacyToggleEpoch == lostEpoch else { return }
                self.currentParams.privacy = false
                self.privacyCurtain.syncDesiredState(privacy: false, epoch: self.privacyToggleEpoch)
                if let data = try? JSONSerialization.data(withJSONObject: ["type": "privacy", "enabled": false], options: []) {
                    // Enqueue atomically under stateLock so emitReadyJSON can never interleave a stale ready(privacy:true) after this!
                    writeFrame(type: 0x01, body: data)
                }
            }
        }
    }

    func currentParamsSnapshot() -> StreamParams {
        stateLock.withLock { currentParams }
    }

    deinit {
        unregisterDisplayLifecycleObservers()
        powerGuard.endStreaming()
    }

    private func registerDisplayLifecycleObservers() {
        let shouldRegister: Bool = stateLock.withLock {
            guard !isStopping, !displayReconfigRegistered else { return false }
            displayReconfigRegistered = true
            return true
        }
        guard shouldRegister else { return }

        let ptr = Unmanaged.passUnretained(self).toOpaque()
        let cgErr = CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, ptr)
        if cgErr != .success {
            stateLock.withLock { displayReconfigRegistered = false }
        }

        let nc = NSWorkspace.shared.notificationCenter
        let wakeHandler: (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            if self.privacyCurtain.isEnabled {
                self.privacyCurtain.refreshBlackoutImmediatelyIfEnabled()
            }
            let snap: (Bool, Bool) = self.stateLock.withLock {
                (self.isStopping || self.currentParams.audioOnly, self.currentParams.privacy)
            }
            guard !snap.0 else { return }
            self.scheduleDisplayRecovery(wakeDisplay: !snap.1, allowAudioOnly: false, delayMs: 450)
        }
        let obs1 = nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil, using: wakeHandler)
        let obs2 = nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil, using: wakeHandler)
        let screenParamObs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.privacyCurtain.isEnabled {
                self.privacyCurtain.refreshBlackoutImmediatelyIfEnabled()
            }
        }
        stateLock.withLock {
            if isStopping {
                nc.removeObserver(obs1)
                nc.removeObserver(obs2)
                NotificationCenter.default.removeObserver(screenParamObs)
            } else {
                workspaceObservers.append(contentsOf: [obs1, obs2])
                appObservers.append(screenParamObs)
            }
        }
    }

    private func unregisterDisplayLifecycleObservers() {
        let (wasReg, observers, defaultObservers, work, curtainWork): (Bool, [NSObjectProtocol], [NSObjectProtocol], DispatchWorkItem?, DispatchWorkItem?) = stateLock.withLock {
            let r = displayReconfigRegistered
            displayReconfigRegistered = false
            let o = workspaceObservers
            workspaceObservers.removeAll()
            let d = appObservers
            appObservers.removeAll()
            let w = recoveryWork
            recoveryWork = nil
            let cw = curtainCheckWork
            curtainCheckWork = nil
            return (r, o, d, w, cw)
        }
        work?.cancel()
        curtainWork?.cancel()
        if wasReg {
            let ptr = Unmanaged.passUnretained(self).toOpaque()
            _ = CGDisplayRemoveReconfigurationCallback(displayReconfigCallback, ptr)
        }
        let nc = NSWorkspace.shared.notificationCenter
        for obs in observers {
            nc.removeObserver(obs)
        }
        for obs in defaultObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func scheduleCurtainGeometryCheck(delayMs: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let stillWindowCurtain: Bool = self.stateLock.withLock {
                !self.isStopping && self.privacyCurtain.isUsingWindowLayer
            }
            guard stillWindowCurtain else { return }
            self.privacyCurtain.checkScreensMatch { [weak self] matched in
                guard let self, !matched else { return }
                self.scheduleDisplayRecovery(wakeDisplay: false, allowAudioOnly: true, delayMs: 100)
            }
        }
        let scheduled: Bool = stateLock.withLock {
            guard !isStopping else { return false }
            curtainCheckWork?.cancel()
            curtainCheckWork = work
            return true
        }
        if scheduled {
            captureQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
    }

    fileprivate func handleDisplayReconfiguration(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        // Immediately refresh Privacy Curtain blackout (0ms delay) on any display change so newly
        // hotplugged monitors or expanded display resolutions have zero 400-850ms desktop exposure!
        if privacyCurtain.isEnabled {
            privacyCurtain.refreshBlackoutImmediatelyIfEnabled()
        }

        let topologyFlags: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .enabledFlag, .disabledFlag]
        let geometryOrModeFlags: CGDisplayChangeSummaryFlags = [
            .setModeFlag, .movedFlag, .desktopShapeChangedFlag, .mirrorFlag, .unMirrorFlag,
        ]
        let isTopologyChange = !flags.intersection(topologyFlags).isEmpty
        let isGeometryOrModeChange = !flags.intersection(geometryOrModeFlags).isEmpty

        if virtualDisplay.isWithinSelfMutationWindow() {
            // Suppress callbacks for our own virtual display during/after ensureDisplay/teardown
            // (checking live online identity first so a physical display reusing an old virtual ID
            // is never swallowed). Defer recovery for genuine physical display changes!
            if !virtualDisplay.isKnownOrRecentVirtualDisplay(displayID) {
                if isTopologyChange {
                    let (canRecover, allowAudio): (Bool, Bool) = stateLock.withLock {
                        guard !isStopping else { return (false, false) }
                        let privacyActive = privacyCurtain.isEnabled
                        return (!currentParams.audioOnly || privacyActive, privacyActive)
                    }
                    if canRecover {
                        scheduleDisplayRecovery(wakeDisplay: false, allowAudioOnly: allowAudio, delayMs: 850)
                    }
                } else if isGeometryOrModeChange {
                    let checkWindowCurtain: Bool = stateLock.withLock {
                        !isStopping && privacyCurtain.isUsingWindowLayer
                    }
                    if checkWindowCurtain {
                        scheduleCurtainGeometryCheck(delayMs: 850)
                    }
                }
            }
            return
        }

        // Ignore late offline teardown notifications for a virtual display we already destroyed.
        if virtualDisplay.isRecentlyTornDownVirtualDisplay(displayID) {
            let checkWindowCurtain: Bool = stateLock.withLock {
                !isStopping && privacyCurtain.isUsingWindowLayer
            }
            if checkWindowCurtain {
                scheduleCurtainGeometryCheck(delayMs: 400)
            }
            return
        }

        let (shouldRecover, allowAudioOnly, checkCurtainOnly): (Bool, Bool, Bool) = stateLock.withLock {
            guard !isStopping else { return (false, false, false) }
            let privacyActive = privacyCurtain.isEnabled
            if isTopologyChange && (!currentParams.audioOnly || privacyActive) {
                return (true, privacyActive, false)
            }
            if !currentParams.audioOnly {
                if let activeID = activeTargetDisplay?.displayID, activeID == displayID {
                    return (true, false, false)
                }
                let activeVID = virtualDisplay.activeDisplayID
                if activeVID != 0 && displayID == activeVID {
                    return (true, false, false)
                }
            }
            if privacyCurtain.isUsingWindowLayer && isGeometryOrModeChange {
                return (false, true, true)
            }
            return (false, false, false)
        }
        if shouldRecover {
            scheduleDisplayRecovery(wakeDisplay: false, allowAudioOnly: allowAudioOnly, delayMs: 400)
        } else if checkCurtainOnly {
            scheduleCurtainGeometryCheck(delayMs: 400)
        }
    }

    private enum StreamFailureKind {
        case userStopped
        case permissionDenied
        case recoverable
    }

    private func classifyStreamError(_ error: Error) -> StreamFailureKind {
        let nsErr = error as NSError
        // Check exact SCStreamError.userStopped (-3817) BEFORE preflight permission checks so
        // menu-bar Stop Sharing is never misreported as permission_denied with exit code 2.
        if nsErr.domain == SCStreamErrorDomain && nsErr.code == SCStreamError.userStopped.rawValue {
            return .userStopped
        }
        if nsErr.domain == SCStreamErrorDomain && nsErr.code == SCStreamError.userDeclined.rawValue {
            return .permissionDenied
        }
        let lower = error.localizedDescription.lowercased()
        if lower.contains("declined") || lower.contains("permission") || lower.contains("tcc") || !CGPreflightScreenCaptureAccess() {
            return .permissionDenied
        }
        return .recoverable
    }

    private func recordRecoverableFailureAndCanRetryLocked(nowNs: UInt64) -> Bool {
        streamErrorTimestampsNs = streamErrorTimestampsNs.filter { nowNs >= $0 && (nowNs - $0) <= Self.streamErrorWindowNs }
        streamErrorTimestampsNs.append(nowNs)
        return streamErrorTimestampsNs.count <= Self.maxStreamErrorRecoveries
    }

    private func scheduleDisplayRecovery(wakeDisplay: Bool, allowAudioOnly: Bool, delayMs: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let shouldReconfigure: Bool = self.stateLock.withLock {
                let allowed = !self.isStopping && (allowAudioOnly || !self.currentParams.audioOnly)
                guard allowed else { return false }
                // Declare user activity atomically under stateLock (PowerActivityGuard is a leaf lock)
                // so a concurrent privacy ON toggle can never race between reading privacy and waking the screen!
                if wakeDisplay && !self.currentParams.privacy {
                    self.powerGuard.declareUserActivity()
                }
                return true
            }
            guard shouldReconfigure else { return }
            self.scheduleReconfigure(fullRestart: true)
        }
        let scheduled: Bool = stateLock.withLock {
            guard !isStopping else { return false }
            recoveryWork?.cancel()
            recoveryWork = work
            return true
        }
        if scheduled {
            captureQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
    }

    func start(params: StreamParams) {
        let clean = sanitize(params)
        stateLock.withLock {
            currentParams = clean
            privacyCurtain.syncDesiredState(privacy: clean.privacy, epoch: privacyToggleEpoch)
        }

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

        stateLock.withLock {
            if !isStopping {
                powerGuard.beginStreaming(audioOnly: currentParams.audioOnly, suppressDisplayWake: currentParams.privacy)
            }
        }
        registerDisplayLifecycleObservers()
        scheduleReconfigure(fullRestart: true)
    }

    func updateConfig(params: StreamParams) {
        updateConfigPatch { $0 = params }
    }

    func updateConfigPatch(_ patch: (inout StreamParams) -> Void) {
        var shouldLaunchLoop = false
        var shouldApplyBitrate = false
        stateLock.withLock {
            if isStopping { return }
            let prev = currentParams
            let live = appliedParams ?? prev
            var patched = prev
            patch(&patched)
            let next = sanitize(patched)
            if next.privacy != prev.privacy {
                privacyToggleEpoch &+= 1
            }
            currentParams = next
            privacyCurtain.syncDesiredState(privacy: next.privacy, epoch: privacyToggleEpoch)
            // User-initiated quality/tier changes reset any prior AIMD congestion cap so the new tier takes effect.
            if next.bitrate != prev.bitrate || next.maxWidth != prev.maxWidth || next.fps != prev.fps || next.virtualDisplay != prev.virtualDisplay {
                aimdOverrideBitrate = nil
            }

            let needsFullFrom: (StreamParams) -> Bool = { ref in
                let audioOrModeChanged = next.audio != ref.audio
                    || next.audioOnly != ref.audioOnly
                    || next.privacy != ref.privacy
                    || next.displayID != ref.displayID
                let virtualChanged = next.virtualDisplay != ref.virtualDisplay
                    || (next.virtualDisplay && (next.virtualWidth != ref.virtualWidth
                        || next.virtualHeight != ref.virtualHeight
                        || next.virtualScale != ref.virtualScale))
                return audioOrModeChanged || virtualChanged
            }
            let needsVideoFrom: (StreamParams) -> Bool = { ref in
                next.maxWidth != ref.maxWidth
                    || next.fps != ref.fps
            }

            // Atomically update pending flags under the SAME lock as currentParams so readyAckOnly
            // can never observe a newer configSeq without also seeing pendingFullRestart/pendingHotUpdate!
            let retryVirtual = next.virtualDisplay && !activeVirtualSucceeded
            if needsFullFrom(live) || needsFullFrom(prev) || retryVirtual {
                pendingFullRestart = true
            } else if needsVideoFrom(live) || needsVideoFrom(prev) {
                if !next.audioOnly && !next.virtualDisplay && stream != nil {
                    pendingHotUpdate = true
                } else {
                    pendingFullRestart = true
                }
            } else {
                let seqAdvanced = next.configSeq > prev.configSeq
                if next.hideCursor != live.hideCursor || next.hideCursor != prev.hideCursor {
                    if !next.audioOnly && stream != nil {
                        pendingCursorUpdate = true
                    }
                    if seqAdvanced {
                        pendingReadyAck = true
                    }
                }
                if next.bitrate != prev.bitrate || next.bitrate != live.bitrate {
                    shouldApplyBitrate = true
                    if seqAdvanced {
                        pendingReadyAck = true
                    }
                } else if seqAdvanced {
                    pendingReadyAck = true
                }
            }

            if (pendingFullRestart || pendingHotUpdate || pendingPrivacyUpdate || pendingCursorUpdate || pendingReadyAck) && !isReconfiguring {
                isReconfiguring = true
                shouldLaunchLoop = true
            }
        }

        if shouldApplyBitrate {
            applyCurrentBitrateLive()
        }
        if shouldLaunchLoop {
            Task { [weak self] in
                await self?.runReconfigureLoopAsync()
            }
        }
    }

    private func scheduleReconfigure(fullRestart: Bool = false, hotUpdate: Bool = false, privacyUpdate: Bool = false, cursorUpdate: Bool = false, readyAck: Bool = false) {
        let shouldLaunch: Bool = stateLock.withLock {
            if isStopping { return false }
            if fullRestart { pendingFullRestart = true }
            if hotUpdate { pendingHotUpdate = true }
            if privacyUpdate { pendingPrivacyUpdate = true }
            if cursorUpdate { pendingCursorUpdate = true }
            if readyAck { pendingReadyAck = true }
            if isReconfiguring {
                return false
            }
            isReconfiguring = true
            return true
        }
        guard shouldLaunch else { return }

        Task { [weak self] in
            await self?.runReconfigureLoopAsync()
        }
    }

    private func runReconfigureLoopAsync() async {
        while true {
            enum StepKind { case fullRestart, hotUpdate, privacyOnly, cursorOnly, readyAckOnly }
            let step: (StepKind, StreamParams, UInt64)? = stateLock.withLock {
                if isStopping {
                    isReconfiguring = false
                    pendingFullRestart = false
                    pendingHotUpdate = false
                    pendingPrivacyUpdate = false
                    pendingCursorUpdate = false
                    pendingReadyAck = false
                    return nil
                }
                if pendingFullRestart || (pendingHotUpdate && stream == nil) {
                    pendingFullRestart = false
                    pendingHotUpdate = false
                    pendingPrivacyUpdate = false
                    pendingCursorUpdate = false
                    pendingReadyAck = false
                    return (.fullRestart, currentParams, privacyToggleEpoch)
                }
                if pendingHotUpdate {
                    pendingHotUpdate = false
                    pendingCursorUpdate = false
                    pendingReadyAck = false
                    return (.hotUpdate, currentParams, privacyToggleEpoch)
                }
                if pendingPrivacyUpdate {
                    pendingPrivacyUpdate = false
                    return (.privacyOnly, currentParams, privacyToggleEpoch)
                }
                if pendingCursorUpdate {
                    pendingCursorUpdate = false
                    return (.cursorOnly, currentParams, privacyToggleEpoch)
                }
                if pendingReadyAck {
                    pendingReadyAck = false
                    return (.readyAckOnly, currentParams, privacyToggleEpoch)
                }
                isReconfiguring = false
                return nil
            }
            guard let (kind, params, stepPrivacyEpoch) = step else { return }

            switch kind {
            case .readyAckOnly:
                stateLock.withLock {
                    guard !isStopping, stream != nil, !pendingFullRestart, !pendingHotUpdate, var p = lastReadyPayload else { return }
                    // Skip if an immediately preceding startCaptureAsync/hotUpdate already echoed this seq.
                    if hasEmittedReady && currentParams.configSeq <= lastEmittedReadySeq {
                        return
                    }
                    p["configSeq"] = currentParams.configSeq
                    p["bitrate"] = currentParams.bitrate
                    p["privacy"] = privacyCurtain.isEnabled
                    p["hideCursor"] = appliedParams?.hideCursor ?? currentParams.hideCursor
                    guard let jsonData = try? JSONSerialization.data(withJSONObject: p, options: []) else { return }
                    lastReadyPayload = p
                    hasEmittedReady = true
                    lastEmittedReadySeq = currentParams.configSeq
                    appliedParams?.configSeq = currentParams.configSeq
                    appliedParams?.bitrate = currentParams.bitrate
                    // Enqueue atomically under stateLock so a concurrent didStopWithError can never be followed by stale ready.
                    writeFrame(type: 0x01, body: jsonData)
                }
            case .privacyOnly:
                await applyPrivacyToggleAsync(enabled: params.privacy, myPrivacyEpoch: stepPrivacyEpoch)
            case .cursorOnly:
                await applyHideCursorUpdateAsync(hidden: params.hideCursor)
            case .hotUpdate:
                switch await tryHotUpdateCaptureAsync(params: params) {
                case .applied:
                    break
                case .abortedByStreamStop:
                    // stream(_:didStopWithError:) or stop() already claimed lifecycle ownership.
                    break
                case .fallbackFullRestart:
                    await stopInternal()
                    let stopped: Bool = stateLock.withLock { isStopping }
                    if stopped {
                        stateLock.withLock { isReconfiguring = false }
                        return
                    }
                    await startCaptureAsync()
                }
            case .fullRestart:
                await stopInternal()
                let stopped: Bool = stateLock.withLock { isStopping }
                if stopped {
                    stateLock.withLock { isReconfiguring = false }
                    return
                }
                await startCaptureAsync()
            }
        }
    }

    /// Smoothly adapts hardware encoder bitrate in real time (zero restart, zero forced IDR spike!)
    /// Used by Mac-side AIMD congestion control over Surge Ponte / congested Wi-Fi.
    /// Keeps currentParams.bitrate untouched as the user's configured tier so non-quality config
    /// toggles (e.g. toggling audio) never erase the active AIMD congestion cap.
    func setBitrateLive(_ rawBitrate: Int) {
        let clamped = max(500_000, min(25_000_000, rawBitrate))
        stateLock.withLock {
            aimdOverrideBitrate = clamped
        }
        applyCurrentBitrateLive()
    }

    private func applyCurrentBitrateLive() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let snap: (VTCompressionSession, Int, Int, Int, Int, Bool)? = self.stateLock.withLock {
                guard !self.isStopping, let session = self.compressionSession else { return nil }
                let eff = self.effectiveBitrateLocked(for: self.currentParams, virtualActive: self.activeVirtualSucceeded)
                return (session, eff, self.currentParams.fps, self.encodeWidth, self.encodeHeight, self.isInSettleRateMode)
            }
            guard let (session, effBitrate, fps, w, h, settle) = snap else { return }
            self.applyRateControlProperties(
                session: session,
                bitrate: effBitrate,
                fps: fps,
                width: w,
                height: h,
                settleMode: settle
            )
        }
    }

    func setAudioEnabled(_ enabled: Bool) {
        updateConfigPatch { $0.audio = enabled }
    }

    func setPrivacyEnabled(_ enabled: Bool) {
        stateLock.withLock {
            if currentParams.privacy != enabled {
                privacyToggleEpoch &+= 1
            }
            currentParams.privacy = enabled
            privacyCurtain.syncDesiredState(privacy: enabled, epoch: privacyToggleEpoch)
        }
        scheduleReconfigure(privacyUpdate: true)
    }

    func setHideCursor(_ hidden: Bool) {
        let shouldSchedule: Bool = stateLock.withLock {
            if isStopping || currentParams.audioOnly { return false }
            let changed = (currentParams.hideCursor != hidden) || ((appliedParams?.hideCursor ?? !hidden) != hidden)
            currentParams.hideCursor = hidden
            return changed
        }
        if shouldSchedule {
            scheduleReconfigure(cursorUpdate: true)
        }
    }

    private func syncCursorMonitor(active: Bool, emitImmediately: Bool = true) {
        if !active {
            cursorMonitor.stop()
            return
        }
        cursorMonitor.setActive(true, emitImmediately: emitImmediately) { [weak self] shape in
            guard let self else { return }
            self.stateLock.withLock {
                guard !self.isStopping,
                      self.stream != nil,
                      !self.currentParams.audioOnly,
                      (self.appliedParams?.hideCursor ?? false) else {
                    return
                }
                if let data = try? JSONSerialization.data(withJSONObject: ["type": "cursor", "shape": shape], options: []) {
                    writeFrame(type: 0x01, body: data)
                }
            }
        }
    }

    private func applyHideCursorUpdateAsync(hidden: Bool) async {
        let snap: (SCStream, StreamParams, Int, Int)? = stateLock.withLock {
            guard !isStopping,
                  !currentParams.audioOnly,
                  let s = stream,
                  encodeWidth > 0,
                  encodeHeight > 0 else {
                return nil
            }
            var cfgParams = appliedParams ?? currentParams
            cfgParams.hideCursor = hidden
            return (s, cfgParams, encodeWidth, encodeHeight)
        }
        guard let (scStream, cfgParams, targetW, targetH) = snap else { return }

        cancelStillRefinement()
        let config = makeStreamConfiguration(params: cfgParams, targetW: targetW, targetH: targetH)
        do {
            try await scStream.updateConfiguration(config)
        } catch {
            let needFallbackRestart: Bool = stateLock.withLock {
                guard !isStopping, self.stream === scStream else { return false }
                let actualHidden = self.appliedParams?.hideCursor ?? false
                if let data = try? JSONSerialization.data(withJSONObject: ["type": "cursor_mode", "hidden": actualHidden], options: []) {
                    writeFrame(type: 0x01, body: data)
                }
                if actualHidden != self.currentParams.hideCursor {
                    self.pendingFullRestart = true
                    return true
                }
                return false
            }
            if needFallbackRestart {
                syncCursorMonitor(active: false)
            }
            return
        }

        let appliedOK: Bool = stateLock.withLock {
            guard !isStopping, self.stream === scStream else { return false }
            self.appliedParams?.hideCursor = hidden
            self.lastReadyPayload?["hideCursor"] = hidden
            if let data = try? JSONSerialization.data(withJSONObject: ["type": "cursor_mode", "hidden": hidden], options: []) {
                writeFrame(type: 0x01, body: data)
            }
            return true
        }
        if appliedOK {
            syncCursorMonitor(active: hidden, emitImmediately: true)
        }
    }

    private func applyPrivacyToggleAsync(enabled: Bool, myPrivacyEpoch: UInt64) async {
        if enabled {
            let ids: Set<CGWindowID> = await withCheckedContinuation { cont in
                self.privacyCurtain.prepareWindows { cont.resume(returning: $0) }
            }
            let matched = await self.waitForShareableWindows(ids: ids)
            var filterApplied = false
            let streamSnap: (SCStream?, SCDisplay?) = self.stateLock.withLock {
                (self.stream, self.activeTargetDisplay)
            }
            if matched.count == ids.count && !matched.isEmpty,
               let scStream = streamSnap.0,
               let targetDisplay = streamSnap.1 {
                let filter = SCContentFilter(display: targetDisplay, excludingWindows: matched)
                if (try? await scStream.updateContentFilter(filter)) != nil {
                    try? await Task.sleep(nanoseconds: 45_000_000)
                    filterApplied = true
                }
            }
            let stillSameToggle: Bool = self.stateLock.withLock {
                !self.isStopping && self.currentParams.privacy && self.privacyToggleEpoch == myPrivacyEpoch && self.stream != nil
            }
            guard stillSameToggle else { return }
            let blackoutResult: (engaged: Bool, safeToWake: Bool) = await withCheckedContinuation { cont in
                self.privacyCurtain.engageBlackout(
                    useWindows: filterApplied,
                    privacyEpoch: myPrivacyEpoch
                ) { engaged, safeToWake in
                    cont.resume(returning: (engaged, safeToWake))
                }
            }
            let stillActive: Bool = self.stateLock.withLock {
                guard !self.isStopping, self.stream != nil else { return false }
                let liveEnabled = self.privacyCurtain.isEnabled
                let actualEnabled = liveEnabled && blackoutResult.engaged
                self.appliedParams?.privacy = liveEnabled
                // Only clear currentParams.privacy on failure if no newer privacy toggle superseded this attempt!
                if !actualEnabled && self.privacyToggleEpoch == myPrivacyEpoch && self.currentParams.privacy {
                    self.currentParams.privacy = false
                    self.privacyCurtain.syncDesiredState(privacy: false, epoch: self.privacyToggleEpoch)
                }
                self.lastReadyPayload?["privacy"] = liveEnabled
                if self.privacyToggleEpoch == myPrivacyEpoch,
                   let data = try? JSONSerialization.data(withJSONObject: ["type": "privacy", "enabled": actualEnabled], options: []) {
                    writeFrame(type: 0x01, body: data)
                }
                return true
            }
            guard stillActive else { return }
            self.requestKeyframe()
        } else {
            let stillSameOff: Bool = self.stateLock.withLock {
                !self.isStopping && !self.currentParams.privacy && self.privacyToggleEpoch == myPrivacyEpoch
            }
            guard stillSameOff else { return }
            let didDisable: Bool = await withCheckedContinuation { cont in
                self.privacyCurtain.disable(expectedEpoch: myPrivacyEpoch) { ok in
                    cont.resume(returning: ok)
                }
            }
            guard didDisable else { return }
            let streamSnap: (SCStream?, SCDisplay?)? = self.stateLock.withLock {
                guard !self.isStopping, !self.currentParams.privacy, self.privacyToggleEpoch == myPrivacyEpoch else { return nil }
                return (self.stream, self.activeTargetDisplay)
            }
            guard let (scStreamOpt, targetDisplayOpt) = streamSnap else { return }
            if let scStream = scStreamOpt, let targetDisplay = targetDisplayOpt {
                let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
                try? await scStream.updateContentFilter(filter)
            }
            let stillActive: Bool = self.stateLock.withLock {
                guard !self.isStopping, self.stream != nil, !self.currentParams.privacy, self.privacyToggleEpoch == myPrivacyEpoch else { return false }
                self.appliedParams?.privacy = false
                self.lastReadyPayload?["privacy"] = false
                if let data = try? JSONSerialization.data(withJSONObject: ["type": "privacy", "enabled": false], options: []) {
                    writeFrame(type: 0x01, body: data)
                }
                return true
            }
            guard stillActive else { return }
            self.requestKeyframe()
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
        captureQueue.async { [weak self] in
            guard let self else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let snap: (CVPixelBuffer, VTCompressionSession, UInt64, Int, Int, Int, Int, Bool)? = self.stateLock.withLock {
                guard !self.isStopping, self.stream != nil, !self.currentParams.audioOnly, let session = self.compressionSession else {
                    return nil
                }
                let active = self.lastLiveFrameHostNs > 0 && nowNs >= self.lastLiveFrameHostNs && (nowNs - self.lastLiveFrameHostNs) < 100_000_000
                if active && self.refinementWork != nil {
                    // Screen is actively streaming video (e.g. YouTube 60fps): let the very next live frame
                    // (<=16ms away) — or the pending settle step if motion just stopped — emit a single clean IDR!
                    self.forceNextKeyframe = true
                    return nil
                }
                guard let buf = self.lastPixelBuffer,
                      CVPixelBufferGetWidth(buf) == self.encodeWidth,
                      CVPixelBufferGetHeight(buf) == self.encodeHeight else {
                    self.forceNextKeyframe = true
                    return nil
                }
                self.forceNextKeyframe = false
                let effBitrate = self.effectiveBitrateLocked(for: self.currentParams, virtualActive: self.activeVirtualSucceeded)
                let wasSettle = self.isInSettleRateMode
                self.isInSettleRateMode = false
                return (buf, session, self.encoderGeneration, self.currentParams.fps, effBitrate, self.encodeWidth, self.encodeHeight, wasSettle)
            }
            guard let (buf, session, encGen, fps, effBitrate, w, h, wasSettle) = snap else { return }

            if wasSettle {
                self.applyRateControlProperties(session: session, bitrate: effBitrate, fps: fps, width: w, height: h, settleMode: false)
            }
            let ptsUs = self.nextSyntheticPTSUs(nowNs: nowNs)
            let pts = CMTime(value: ptsUs, timescale: 1_000_000)
            let dur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
            self.encodePixelBuffer(buf, pts: pts, duration: dur, session: session, encGen: encGen, forceKey: true)
        }
    }

    func stop() {
        shutdownAndExit(code: 0)
    }

    private func shutdownAndExit(code: Int32) {
        let (alreadyStopping, curtainWasActive): (Bool, Bool) = stateLock.withLock {
            if isStopping { return (true, false) }
            // Latch PrivacyCurtain permanentlyDisabled FIRST (strict stateLock -> PrivacyCurtain.lock)
            // before setting isStopping = true so no concurrent disable() can observe shutdown or uncover!
            let wasActive = privacyCurtain.beginShutdownLockout()
            isStopping = true
            pendingFullRestart = false
            pendingHotUpdate = false
            pendingPrivacyUpdate = false
            pendingCursorUpdate = false
            pendingReadyAck = false
            return (false, wasActive)
        }
        guard !alreadyStopping else { return }

        cursorMonitor.stop()
        unregisterDisplayLifecycleObservers()
        Task {
            self.privacyCurtain.teardownSafely(wasActive: curtainWasActive, lockIfActive: true)
            await self.stopInternal()
            self.virtualDisplay.teardown()
            self.powerGuard.endStreaming()
            // Bounded drain so normal error frames flush cleanly while a full/stalled stdout pipe
            // (open reader not draining) can never hang SIGTERM/SIGINT shutdown forever.
            DispatchQueue.global(qos: .userInitiated).async {
                drainStdoutWithTimeout(milliseconds: 250)
                Darwin.exit(code)
            }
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
            out.hideCursor = false
        }
        out.virtualWidth = max(320, min(2560, out.virtualWidth))
        out.virtualHeight = max(320, min(2560, out.virtualHeight))
        out.virtualScale = max(1, min(2, out.virtualScale))
        return out
    }

    private func stopInternal() async {
        cursorMonitor.stop()
        cancelStillRefinement()
        cancelDropRetry()
        let oldStream: SCStream? = stateLock.withLock {
            let s = stream
            stream = nil
            activeTargetDisplay = nil
            activeVirtualSucceeded = false
            lastReadyPayload = nil
            return s
        }
        if let s = oldStream {
            try? await s.stopCapture()
        }
        // Invalidate VTCompressionSession strictly on captureQueue so no encode/setProperty can race it.
        await runOnCaptureQueue {
            let session: VTCompressionSession? = self.stateLock.withLock {
                self.encoderGeneration &+= 1
                let s = self.compressionSession
                self.compressionSession = nil
                self.encodeWidth = 0
                self.encodeHeight = 0
                self.isInSettleRateMode = false
                self.lastPixelBuffer = nil
                self.firstPictureBuffer = nil
                self.hasEmittedFirstFrame = false
                self.lastFirstFrameKickNs = 0
                self.firstFrameKickCount = 0
                self.firstVideoPTS = nil
                self.lastVideoPTSUs = 0
                self.lastVideoHostNs = 0
                self.lastLiveFrameHostNs = 0
                self.dropRetryCount = 0
                return s
            }
            if let session {
                VTCompressionSessionInvalidate(session)
            }
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            audioQueue.async {
                self.audioEncoder?.reset()
                cont.resume()
            }
        }
    }

    private enum HotUpdateResult {
        case applied
        case fallbackFullRestart
        case abortedByStreamStop
    }

    /// Attempts an in-place SCStream configuration update (resolution / fps) on the SAME active display
    /// without tearing down SCStream. Display switches use fullRestart so old-display frames can never
    /// leak into the new display's generation or cached pixel buffers.
    private func tryHotUpdateCaptureAsync(params: StreamParams) async -> HotUpdateResult {
        let snapOpt: (SCStream, CGDirectDisplayID)? = stateLock.withLock {
            guard !isStopping, !params.audioOnly, !params.virtualDisplay,
                  let s = stream,
                  let activeDisp = activeTargetDisplay else {
                return nil
            }
            if let live = appliedParams, (live.audioOnly || live.audio != params.audio || live.virtualDisplay || live.privacy != params.privacy) {
                return nil
            }
            return (s, activeDisp.displayID)
        }
        guard let (scStream, currentDisplayID) = snapOpt else {
            let dead: Bool = stateLock.withLock { isStopping || stream == nil }
            return dead ? .abortedByStreamStop : .fallbackFullRestart
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            let displays = content.displays
            guard !displays.isEmpty else { return .fallbackFullRestart }

            let mainID = CGMainDisplayID()
            let targetDisplay: SCDisplay
            if params.displayID != 0, let matched = displays.first(where: { $0.displayID == params.displayID }) {
                targetDisplay = matched
            } else if let main = displays.first(where: { $0.displayID == mainID }) {
                targetDisplay = main
            } else {
                targetDisplay = displays[0]
            }

            // Never hot-swap across two different displays via updateContentFilter (prevents same-resolution
            // frames from the previous display from entering the new generation & being cached in lastPixelBuffer).
            guard targetDisplay.displayID == currentDisplayID else {
                return .fallbackFullRestart
            }
            if params.privacy && !privacyCurtain.isEnabled {
                return .fallbackFullRestart
            }

            let (targetW, targetH) = computeTargetSize(for: targetDisplay, params: params, virtualActive: false)
            let initialBitrate = stateLock.withLock { effectiveBitrateLocked(for: params, virtualActive: false) }

            cancelStillRefinement()
            cancelDropRetry()

            let needNewEncoder: Bool = stateLock.withLock {
                encodeWidth != targetW || encodeHeight != targetH || compressionSession == nil
            }
            var prebuiltEncoder: (VTCompressionSession, CMVideoCodecType)? = nil
            if needNewEncoder {
                // Build the new-resolution encoder BEFORE updating SCStream so the very first static
                // desktop frame arriving during updateConfiguration is captured & encoded immediately!
                guard let built = createEncoder(width: targetW, height: targetH, fps: params.fps, bitrate: initialBitrate) else {
                    return .fallbackFullRestart
                }
                prebuiltEncoder = built
            }

            var swapOK = true
            var chosenCodec: CMVideoCodecType = stateLock.withLock { activeCodec }
            await runOnCaptureQueue {
                let (oldSession, liveSession, liveBitrate): (VTCompressionSession?, VTCompressionSession?, Int) = self.stateLock.withLock {
                    guard !self.isStopping, self.stream === scStream else {
                        swapOK = false
                        return (nil, nil, initialBitrate)
                    }
                    // Always bump encoderGeneration so in-flight async VT callbacks from the previous
                    // config can never emit frames or flip hasEmittedFirstFrame after the switch.
                    self.encoderGeneration &+= 1
                    if prebuiltEncoder != nil {
                        self.lastPixelBuffer = nil
                        self.firstPictureBuffer = nil
                    } else if let existingBuf = self.lastPixelBuffer {
                        // FPS-only update on the SAME display & SAME resolution: retain the cached
                        // pixel buffer so static desktops can immediately emit an IDR on .idle kick!
                        self.firstPictureBuffer = existingBuf
                    }
                    self.hasEmittedFirstFrame = false
                    self.lastFirstFrameKickNs = 0
                    self.firstFrameKickCount = 0
                    self.dropRetryCount = 0
                    self.forceNextKeyframe = true
                    self.isInSettleRateMode = false
                    let curBitrate = self.effectiveBitrateLocked(for: self.currentParams, virtualActive: false)
                    if let (newSession, codec) = prebuiltEncoder {
                        let prev = self.compressionSession
                        self.compressionSession = newSession
                        self.encodeWidth = targetW
                        self.encodeHeight = targetH
                        self.activeCodec = codec
                        chosenCodec = codec
                        return (prev, newSession, curBitrate)
                    }
                    return (nil, self.compressionSession, curBitrate)
                }
                if !swapOK {
                    if let (newSession, _) = prebuiltEncoder {
                        VTCompressionSessionInvalidate(newSession)
                    }
                    return
                }
                if let oldSession {
                    VTCompressionSessionInvalidate(oldSession)
                }
                if let liveSession {
                    // Apply latest live bitrate (picks up any AIMD update that arrived during createEncoder).
                    self.applyRateControlProperties(
                        session: liveSession,
                        bitrate: liveBitrate,
                        fps: params.fps,
                        width: targetW,
                        height: targetH,
                        settleMode: false
                    )
                }
            }
            if !swapOK { return .abortedByStreamStop }

            let config = makeStreamConfiguration(params: params, targetW: targetW, targetH: targetH)
            try await scStream.updateConfiguration(config)

            // Re-arm IDR + sync any AIMD update that arrived during the async SCStream update.
            var stillAliveOnCapture = false
            await runOnCaptureQueue {
                let snap: (VTCompressionSession, Int)? = self.stateLock.withLock {
                    guard !self.isStopping, self.stream === scStream, let s = self.compressionSession else { return nil }
                    stillAliveOnCapture = true
                    self.forceNextKeyframe = true
                    self.isInSettleRateMode = false
                    return (s, self.effectiveBitrateLocked(for: self.currentParams, virtualActive: false))
                }
                if let (session, liveBitrate) = snap {
                    self.applyRateControlProperties(
                        session: session,
                        bitrate: liveBitrate,
                        fps: params.fps,
                        width: targetW,
                        height: targetH,
                        settleMode: false
                    )
                }
            }
            if !stillAliveOnCapture {
                return .abortedByStreamStop
            }

            let (streamStillAlive, isLatestConfig): (Bool, Bool) = stateLock.withLock {
                guard !isStopping, self.stream === scStream else { return (false, false) }
                activeTargetDisplay = targetDisplay
                appliedParams = params
                activeVirtualSucceeded = false
                return (true, !pendingFullRestart && !pendingHotUpdate)
            }
            guard streamStillAlive else { return .abortedByStreamStop }

            if isLatestConfig {
                emitReadyJSON(
                    forStream: scStream,
                    displays: displays,
                    mainID: mainID,
                    targetDisplay: targetDisplay,
                    isVirtualActive: false,
                    chosenCodec: chosenCodec,
                    params: params,
                    targetW: targetW,
                    targetH: targetH
                )
            }
            syncCursorMonitor(active: params.hideCursor && !params.audioOnly, emitImmediately: true)
            return .applied
        } catch {
            let stillActive: Bool = stateLock.withLock { !isStopping && self.stream === scStream }
            return stillActive ? .fallbackFullRestart : .abortedByStreamStop
        }
    }

    private func authoritativeDisplayFrame(for display: SCDisplay) -> CGRect {
        let cg = CGDisplayBounds(display.displayID)
        if cg.width > 1 && cg.height > 1 {
            return cg
        }
        return display.frame
    }

    private func emitReadyJSON(
        forStream scStream: SCStream,
        displays: [SCDisplay],
        mainID: CGDirectDisplayID,
        targetDisplay: SCDisplay,
        isVirtualActive: Bool,
        chosenCodec: CMVideoCodecType,
        params: StreamParams,
        targetW: Int,
        targetH: Int
    ) {
        let activeVID = virtualDisplay.activeDisplayID
        let displayMetas: [[String: Any]] = displays.enumerated().map { idx, d in
            let f = authoritativeDisplayFrame(for: d)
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

        let seqAndBitrate: (UInt64, Int)? = stateLock.withLock {
            guard !isStopping, self.stream === scStream else { return nil }
            // If an identical no-op or bitrate-only config arrived while capture was starting up
            // (no structural restart pending), echo the latest configSeq so Go's filter never drops ready!
            let seq = (!pendingFullRestart && !pendingHotUpdate) ? max(params.configSeq, currentParams.configSeq) : params.configSeq
            let br = (!pendingFullRestart && !pendingHotUpdate) ? currentParams.bitrate : params.bitrate
            appliedParams?.configSeq = seq
            appliedParams?.bitrate = br
            return (seq, br)
        }
        guard let (effectiveSeq, effectiveBitrate) = seqAndBitrate else { return }

        let frame = authoritativeDisplayFrame(for: targetDisplay)
        stateLock.withLock {
            // Atomically verify stream liveness AND read privacyCurtain.isEnabled under stateLock right
            // before enqueuing ready onto stdoutWriteQueue — preventing both stale ready after didStopWithError
            // and stale ready(privacy:true) after onBlackoutLost emits privacy:false!
            guard !isStopping, self.stream === scStream else { return }
            let readyPayload: [String: Any] = [
                "type": "ready",
                "configSeq": effectiveSeq,
                "codec": chosenCodec == kCMVideoCodecType_HEVC ? "hevc" : "h264",
                "audio": params.audio,
                "audioOnly": params.audioOnly,
                "privacy": privacyCurtain.isEnabled,
                "hideCursor": params.hideCursor && !params.audioOnly,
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
                "bitrate": effectiveBitrate,
                "displays": displayMetas,
            ]
            guard let jsonData = try? JSONSerialization.data(withJSONObject: readyPayload, options: []) else { return }
            lastReadyPayload = readyPayload
            hasEmittedReady = true
            lastEmittedReadySeq = effectiveSeq
            writeFrame(type: 0x01, body: jsonData)
        }
    }

    private func startCaptureAsync() async {
        do {
            let (params, myPrivacyEpoch): (StreamParams, UInt64) = stateLock.withLock {
                // Consume any reconfigure flags that arrived during stopInternal() since we are
                // starting right now with the latest currentParams snapshot!
                pendingFullRestart = false
                pendingHotUpdate = false
                pendingPrivacyUpdate = false
                pendingCursorUpdate = false
                pendingReadyAck = false
                if !isStopping {
                    powerGuard.beginStreaming(audioOnly: currentParams.audioOnly, suppressDisplayWake: currentParams.privacy)
                }
                return (currentParams, privacyToggleEpoch)
            }
            // Disable an active (or half-prepared / gamma-applied) PrivacyCurtain FIRST when privacy:false is requested,
            // so even if display enumeration or encoder init fails afterward, the Mac never stays blacked out!
            if !params.privacy && privacyCurtain.needsCleanup {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    self.privacyCurtain.disable(expectedEpoch: myPrivacyEpoch) { _ in
                        cont.resume()
                    }
                }
            }
            var virtualID: CGDirectDisplayID = 0
            if params.virtualDisplay && !params.audioOnly {
                if let vid = virtualDisplay.ensureDisplay(
                    requestedWidth: params.virtualWidth,
                    requestedHeight: params.virtualHeight,
                    scale: params.virtualScale
                ) {
                    virtualID = vid
                } else {
                    let noticeSeq: UInt64 = stateLock.withLock {
                        (!pendingFullRestart && !pendingHotUpdate) ? max(params.configSeq, currentParams.configSeq) : params.configSeq
                    }
                    sendJSON([
                        "type": "virtual_notice",
                        "configSeq": noticeSeq,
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
                return abs(matched.frame.origin.x - expectedBounds.origin.x) <= 2
                    && abs(matched.frame.origin.y - expectedBounds.origin.y) <= 2
                    && abs(matched.frame.width - expectedBounds.width) <= 2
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
                let canRetry: Bool = stateLock.withLock {
                    guard !isStopping else { return false }
                    return recordRecoverableFailureAndCanRetryLocked(nowNs: DispatchTime.now().uptimeNanoseconds)
                }
                if canRetry {
                    scheduleDisplayRecovery(wakeDisplay: !params.audioOnly && !params.privacy, allowAudioOnly: true, delayMs: 650)
                } else {
                    sendError(code: "no_display", message: "未检测到可用的 Mac 显示器")
                    shutdownAndExit(code: 1)
                }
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
                let (tw, th) = computeTargetSize(for: targetDisplay, params: params, virtualActive: isVirtualActive)
                targetW = tw
                targetH = th
                let effectiveBitrate = stateLock.withLock { effectiveBitrateLocked(for: params, virtualActive: isVirtualActive) }

                guard let (session, codec) = createEncoder(width: targetW, height: targetH, fps: params.fps, bitrate: effectiveBitrate) else {
                    sendError(code: "encoder_error", message: "无法初始化 macOS VideoToolbox 硬件编码器")
                    shutdownAndExit(code: 1)
                    return
                }
                chosenCodec = codec
                var installed = false
                await runOnCaptureQueue {
                    let (oldSession, liveBitrate): (VTCompressionSession?, Int) = self.stateLock.withLock {
                        guard !self.isStopping else { return (nil, effectiveBitrate) }
                        installed = true
                        self.encoderGeneration &+= 1
                        let prev = self.compressionSession
                        self.compressionSession = session
                        self.encodeWidth = targetW
                        self.encodeHeight = targetH
                        self.activeCodec = codec
                        self.forceNextKeyframe = true
                        self.isInSettleRateMode = false
                        self.lastPixelBuffer = nil
                        self.firstPictureBuffer = nil
                        self.hasEmittedFirstFrame = false
                        self.lastFirstFrameKickNs = 0
                        self.firstFrameKickCount = 0
                        self.firstVideoPTS = nil
                        self.lastVideoPTSUs = 0
                        self.lastVideoHostNs = 0
                        self.lastLiveFrameHostNs = 0
                        self.dropRetryCount = 0
                        self.startHostTimeNs = DispatchTime.now().uptimeNanoseconds
                        return (prev, self.effectiveBitrateLocked(for: self.currentParams, virtualActive: isVirtualActive))
                    }
                    if let oldSession {
                        VTCompressionSessionInvalidate(oldSession)
                    }
                    if !installed {
                        VTCompressionSessionInvalidate(session)
                    } else if liveBitrate != effectiveBitrate {
                        // Apply any AIMD bitrate update that arrived while the encoder was initializing.
                        self.applyRateControlProperties(
                            session: session,
                            bitrate: liveBitrate,
                            fps: params.fps,
                            width: targetW,
                            height: targetH,
                            settleMode: false
                        )
                    }
                }
                if !installed { return }
            } else {
                await runOnCaptureQueue {
                    let oldSession: VTCompressionSession? = self.stateLock.withLock {
                        self.encoderGeneration &+= 1
                        let prev = self.compressionSession
                        self.compressionSession = nil
                        self.encodeWidth = 0
                        self.encodeHeight = 0
                        self.isInSettleRateMode = false
                        self.lastPixelBuffer = nil
                        self.firstPictureBuffer = nil
                        self.hasEmittedFirstFrame = false
                        self.lastFirstFrameKickNs = 0
                        self.firstFrameKickCount = 0
                        self.firstVideoPTS = nil
                        self.lastVideoPTSUs = 0
                        self.lastVideoHostNs = 0
                        self.lastLiveFrameHostNs = 0
                        self.dropRetryCount = 0
                        self.startHostTimeNs = DispatchTime.now().uptimeNanoseconds
                        return prev
                    }
                    if let oldSession {
                        VTCompressionSessionInvalidate(oldSession)
                    }
                }
            }

            if params.audio {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    audioQueue.async {
                        if self.audioEncoder == nil {
                            self.audioEncoder = AudioAACEncoder()
                        } else {
                            self.audioEncoder?.reset()
                        }
                        cont.resume()
                    }
                }
            }

            var excludedWindows: [SCWindow] = []
            var curtainWindowsReady = false
            var preparedCurtainWindows = false
            let wantPrivacyBeforePrepare: Bool = params.privacy && stateLock.withLock { !isStopping && currentParams.privacy }
            if wantPrivacyBeforePrepare {
                let excludedIDs: Set<CGWindowID> = await withCheckedContinuation { cont in
                    self.privacyCurtain.prepareWindows { ids in
                        cont.resume(returning: ids)
                    }
                }
                preparedCurtainWindows = !excludedIDs.isEmpty
                excludedWindows = await self.waitForShareableWindows(ids: excludedIDs)
                curtainWindowsReady = !excludedIDs.isEmpty && excludedWindows.count == excludedIDs.count
            }

            let filter = SCContentFilter(display: targetDisplay, excludingWindows: excludedWindows)
            let config = makeStreamConfiguration(params: params, targetW: targetW, targetH: targetH)

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            if !params.audioOnly {
                try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
            }
            if params.audio {
                try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            }

            // Register scStream BEFORE calling startCapture() so any immediate didStopWithError callback
            // during startup is never dropped as an unrecognized/old stream!
            let canStart: Bool = stateLock.withLock {
                guard !isStopping else { return false }
                self.stream = scStream
                self.activeTargetDisplay = targetDisplay
                self.appliedParams = params
                self.activeVirtualSucceeded = isVirtualActive
                return true
            }
            if !canStart { return }

            do {
                try await scStream.startCapture()
            } catch {
                let ownedByStartCapture: Bool = stateLock.withLock {
                    if self.stream === scStream {
                        self.stream = nil
                        self.activeTargetDisplay = nil
                        return true
                    }
                    return false
                }
                if !ownedByStartCapture {
                    // stream(_:didStopWithError:) (or stopInternal/shutdown) already claimed and handled this failure.
                    return
                }
                throw error
            }

            let stillRunning: Bool = stateLock.withLock { !isStopping && self.stream === scStream }
            if !stillRunning {
                try? await scStream.stopCapture()
                return
            }

            if params.privacy {
                let stillWantPrivacy: Bool = stateLock.withLock {
                    !isStopping && self.stream === scStream && currentParams.privacy && privacyToggleEpoch == myPrivacyEpoch
                }
                if stillWantPrivacy {
                    let blackoutResult: (engaged: Bool, safeToWake: Bool) = await withCheckedContinuation { cont in
                        self.privacyCurtain.engageBlackout(
                            useWindows: curtainWindowsReady,
                            privacyEpoch: myPrivacyEpoch
                        ) { engaged, safeToWake in
                            cont.resume(returning: (engaged, safeToWake))
                        }
                    }
                    // Re-verify stream liveness & privacy desire AFTER awaiting main-thread engageBlackout and
                    // declare user activity under stateLock (PowerActivityGuard is a leaf lock) so privacy/stream
                    // state cannot become stale between check and display wake!
                    let stillAliveAfterCurtain: Bool = stateLock.withLock {
                        guard !isStopping, self.stream === scStream else { return false }
                        if !blackoutResult.engaged {
                            self.appliedParams?.privacy = self.privacyCurtain.isEnabled
                            // Only clear currentParams.privacy if no newer privacy toggle superseded this attempt!
                            if self.privacyToggleEpoch == myPrivacyEpoch && self.currentParams.privacy {
                                self.currentParams.privacy = false
                                self.privacyCurtain.syncDesiredState(privacy: false, epoch: self.privacyToggleEpoch)
                            }
                            return true
                        }
                        if !params.audioOnly && blackoutResult.safeToWake && self.currentParams.privacy && self.privacyCurtain.isEnabled {
                            self.powerGuard.declareUserActivity()
                        }
                        return true
                    }
                    if !stillAliveAfterCurtain {
                        try? await scStream.stopCapture()
                        return
                    }
                } else {
                    let offEpochOpt: UInt64? = stateLock.withLock {
                        (!isStopping && !currentParams.privacy) ? privacyToggleEpoch : nil
                    }
                    if let offEpoch = offEpochOpt, (preparedCurtainWindows || privacyCurtain.needsCleanup) {
                        // Privacy was turned off or lost mid-restart after prepareWindows() created invisible windows
                        // (even if waitForShareableWindows timed out and returned []): clean up strictly under offEpoch.
                        let didDisable: Bool = await withCheckedContinuation { cont in
                            self.privacyCurtain.disable(expectedEpoch: offEpoch) { ok in
                                cont.resume(returning: ok)
                            }
                        }
                        if didDisable {
                            stateLock.withLock {
                                if self.stream === scStream && !self.currentParams.privacy && self.privacyToggleEpoch == offEpoch {
                                    self.appliedParams?.privacy = false
                                }
                            }
                        }
                    }
                }
            }

            emitReadyJSON(
                forStream: scStream,
                displays: displays,
                mainID: mainID,
                targetDisplay: targetDisplay,
                isVirtualActive: isVirtualActive,
                chosenCodec: chosenCodec,
                params: params,
                targetW: targetW,
                targetH: targetH
            )
            syncCursorMonitor(active: params.hideCursor && !params.audioOnly, emitImmediately: true)
        } catch {
            let msg = error.localizedDescription
            switch classifyStreamError(error) {
            case .userStopped:
                sendError(code: "user_stopped", message: "已在 macOS 菜单栏停止屏幕共享")
                shutdownAndExit(code: 0)
            case .permissionDenied:
                sendError(
                    code: "permission_denied",
                    message: "请在 Mac「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Living Room，然后重新连接。"
                )
                shutdownAndExit(code: 2)
            case .recoverable:
                let (canRetry, curAudioOnly, curPrivacy): (Bool, Bool, Bool) = stateLock.withLock {
                    guard !isStopping else { return (false, currentParams.audioOnly, currentParams.privacy) }
                    return (
                        recordRecoverableFailureAndCanRetryLocked(nowNs: DispatchTime.now().uptimeNanoseconds),
                        currentParams.audioOnly,
                        currentParams.privacy
                    )
                }
                if canRetry {
                    await stopInternal()
                    scheduleDisplayRecovery(wakeDisplay: !curAudioOnly && !curPrivacy, allowAudioOnly: true, delayMs: 650)
                } else {
                    sendError(code: "capture_error", message: "启动屏幕捕获失败：\(msg)")
                    shutdownAndExit(code: 1)
                }
            }
        }
    }

    private func createEncoder(width: Int, height: Int, fps: Int, bitrate: Int) -> (VTCompressionSession, CMVideoCodecType)? {
        let candidates: [(CMVideoCodecType, CFString)] = [
            (kCMVideoCodecType_HEVC, kVTProfileLevel_HEVC_Main_AutoLevel),
            (kCMVideoCodecType_H264, kVTProfileLevel_H264_High_AutoLevel),
        ]

        for (codecType, profileLevel) in candidates {
            // Keep EnableLowLatencyRateControl for H.264, but omit it on HEVC to prevent Apple Silicon
            // VideoToolbox HEVC semi-idle bitrate starvation and QP runaway (low latency is enforced via
            // RealTime + AllowFrameReordering=false + MaxFrameDelayCount + PrioritizeEncodingSpeedOverQuality).
            var encoderSpec: [CFString: Any] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            ]
            if codecType == kCMVideoCodecType_H264 {
                encoderSpec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
            }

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
            if codecType == kCMVideoCodecType_HEVC {
                // Supported by Apple Silicon hardware HEVC encoder; prevents frame-time spikes at 60fps.
                _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
            }
            _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxAllowedFrameQP, value: NSNumber(value: 51))
            // 15s safety-net GOP keeps overhead <1% while guaranteeing fast recovery even if an
            // explicit keyframe request were ever missed over WAN/Tailscale.
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 900))
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 15.0))

            applyRateControlProperties(
                session: session,
                bitrate: bitrate,
                fps: fps,
                width: width,
                height: height,
                settleMode: false
            )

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

    private func nextSyntheticPTSUs(nowNs: UInt64) -> Int64 {
        stateLock.withLock {
            if lastVideoHostNs > 0 && nowNs >= lastVideoHostNs {
                let deltaUs = Int64((nowNs - lastVideoHostNs) / 1000)
                let nextUs = lastVideoPTSUs + max(1000, deltaUs)
                lastVideoPTSUs = nextUs
                lastVideoHostNs = nowNs
                return nextUs
            }
            let elapsedNs = nowNs >= startHostTimeNs ? (nowNs - startHostTimeNs) : 0
            let fallbackUs = max(lastVideoPTSUs + 1000, Int64(elapsedNs / 1000))
            lastVideoPTSUs = fallbackUs
            lastVideoHostNs = nowNs
            return fallbackUs
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }

        if type == .audio {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let startNsOpt: UInt64? = stateLock.withLock {
                guard !isStopping, self.stream === stream else { return nil }
                return startHostTimeNs
            }
            guard let startNs = startNsOpt else { return }
            let elapsedNs = nowNs >= startNs ? (nowNs - startNs) : 0
            audioEncoder?.process(sampleBuffer: sampleBuffer, ptsUs: elapsedNs / 1000)
            return
        }

        guard type == .screen else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        var frameStatus: SCFrameStatus = .complete
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachmentsArray.first,
           let statusRaw = first[.status] as? Int,
           let parsed = SCFrameStatus(rawValue: statusRaw) {
            frameStatus = parsed
        }

        if frameStatus == .idle || frameStatus == .blank {
            // Static desktop fallback: if no encoded video frame has been emitted yet, periodically
            // re-push the cached first picture buffer so the remote viewer never stalls on a blank screen.
            let kickSnap: (CVPixelBuffer, VTCompressionSession, UInt64, Int)? = stateLock.withLock {
                guard !isStopping,
                      self.stream === stream,
                      !hasEmittedFirstFrame,
                      firstFrameKickCount < Self.maxFirstFrameKicks,
                      let session = compressionSession,
                      let buf = firstPictureBuffer ?? lastPixelBuffer,
                      CVPixelBufferGetWidth(buf) == encodeWidth,
                      CVPixelBufferGetHeight(buf) == encodeHeight else {
                    return nil
                }
                if lastFirstFrameKickNs > 0 && nowNs >= lastFirstFrameKickNs && (nowNs - lastFirstFrameKickNs) < 250_000_000 {
                    return nil
                }
                lastFirstFrameKickNs = nowNs
                firstFrameKickCount += 1
                forceNextKeyframe = false
                return (buf, session, encoderGeneration, currentParams.fps)
            }
            if let (buf, session, encGen, fps) = kickSnap {
                let ptsUs = nextSyntheticPTSUs(nowNs: nowNs)
                let pts = CMTime(value: ptsUs, timescale: 1_000_000)
                let dur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
                encodePixelBuffer(buf, pts: pts, duration: dur, session: session, encGen: encGen, forceKey: true)
            }
            return
        }

        guard frameStatus == .complete || frameStatus == .started else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let bufW = CVPixelBufferGetWidth(pixelBuffer)
        let bufH = CVPixelBufferGetHeight(pixelBuffer)

        let snap: (VTCompressionSession, UInt64, Bool, Int, Int, Int, Int, Bool)? = stateLock.withLock {
            guard !isStopping,
                  self.stream === stream,
                  let s = compressionSession,
                  bufW == encodeWidth,
                  bufH == encodeHeight else {
                return nil
            }
            let fk = forceNextKeyframe
            forceNextKeyframe = false
            lastPixelBuffer = pixelBuffer
            if !hasEmittedFirstFrame {
                firstPictureBuffer = pixelBuffer
            }
            lastLiveFrameHostNs = nowNs
            dropRetryCount = 0
            firstFrameKickCount = 0
            let wasSettle = isInSettleRateMode
            isInSettleRateMode = false
            let effBitrate = effectiveBitrateLocked(for: currentParams, virtualActive: activeVirtualSucceeded)
            return (s, encoderGeneration, fk, currentParams.fps, effBitrate, encodeWidth, encodeHeight, wasSettle)
        }
        guard let (session, encGen, forceKey, fps, effBitrate, w, h, wasSettle) = snap else { return }
        cancelDropRetry()

        if wasSettle {
            applyRateControlProperties(session: session, bitrate: effBitrate, fps: fps, width: w, height: h, settleMode: false)
        }

        // Preserve ScreenCaptureKit's exact hardware VSync presentation timestamp (zero DispatchQueue jitter!)
        let srcPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUs: Int64 = stateLock.withLock {
            if srcPTS.isValid && !srcPTS.isIndefinite && srcPTS.timescale > 0 {
                if firstVideoPTS == nil {
                    firstVideoPTS = srcPTS
                }
                let rel = CMTimeSubtract(srcPTS, firstVideoPTS!)
                let relUs = max(0, Int64((CMTimeGetSeconds(rel) * 1_000_000.0).rounded()))
                let monotonicUs = relUs > lastVideoPTSUs ? relUs : (lastVideoPTSUs + 1000)
                lastVideoPTSUs = monotonicUs
                lastVideoHostNs = nowNs
                return monotonicUs
            }
            let elapsedNs = nowNs >= startHostTimeNs ? (nowNs - startHostTimeNs) : 0
            let fallbackUs = max(lastVideoPTSUs + 1000, Int64(elapsedNs / 1000))
            lastVideoPTSUs = fallbackUs
            lastVideoHostNs = nowNs
            return fallbackUs
        }

        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        let frameDur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))

        encodePixelBuffer(pixelBuffer, pts: pts, duration: frameDur, session: session, encGen: encGen, forceKey: forceKey, refinementEpoch: nil)
        scheduleStillRefinement(delayMs: Self.settleDelaysMs[0], reset: true)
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

    private func cancelDropRetry() {
        let work: DispatchWorkItem? = stateLock.withLock {
            let w = dropRetryWork
            dropRetryWork = nil
            return w
        }
        work?.cancel()
    }

    /// Shortly after the screen stops changing, progressively re-encodes the cached CVPixelBuffer
    /// under lowered ExpectedFrameRate + burst headroom (stopping early as soon as residual frame
    /// size drops <= 1.2 KB) so scrolled UI text sharpens to near-lossless clarity with zero idle traffic.
    private func scheduleStillRefinement(delayMs: Int, reset: Bool) {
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
            if refinementEpoch == epoch && !isStopping {
                refinementWork = work
            }
        }
        captureQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    private func runStillRefinementStep(expectedEpoch: UInt64) {
        let snapshot: (CVPixelBuffer, VTCompressionSession, UInt64, Int, Int, Int, Int, Int, Bool, Bool)? = stateLock.withLock {
            guard !isStopping,
                  stream != nil,
                  refinementEpoch == expectedEpoch,
                  !currentParams.audioOnly,
                  dropRetryCount < Self.maxDropRetries,
                  refinementStep < Self.settleDelaysMs.count,
                  let buf = lastPixelBuffer,
                  let session = compressionSession,
                  CVPixelBufferGetWidth(buf) == encodeWidth,
                  CVPixelBufferGetHeight(buf) == encodeHeight else {
                return nil
            }
            // If requestKeyframe() arrived within 100ms of motion stopping (before the next live frame),
            // consume forceNextKeyframe here so the requested IDR is never stranded — still advancing
            // refinementStep and respecting dropRetryCount < maxDropRetries so persistent VT drops stay bounded!
            let needForcedKey = forceNextKeyframe
            if !needForcedKey {
                guard lastRefineBytes > 1200 else {
                    return nil
                }
            } else {
                forceNextKeyframe = false
            }
            refinementStep += 1
            let targetSettle = !needForcedKey
            let rateModeChanged = (isInSettleRateMode != targetSettle)
            isInSettleRateMode = targetSettle
            let effBitrate = effectiveBitrateLocked(for: currentParams, virtualActive: activeVirtualSucceeded)
            return (buf, session, encoderGeneration, currentParams.fps, effBitrate, encodeWidth, encodeHeight, refinementStep, rateModeChanged, needForcedKey)
        }
        guard let (buf, session, encGen, fps, effBitrate, w, h, step, rateModeChanged, needForcedKey) = snapshot else { return }

        if rateModeChanged {
            applyRateControlProperties(session: session, bitrate: effBitrate, fps: fps, width: w, height: h, settleMode: !needForcedKey)
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let ptsUs = nextSyntheticPTSUs(nowNs: nowNs)
        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        let dur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
        encodePixelBuffer(
            buf,
            pts: pts,
            duration: dur,
            session: session,
            encGen: encGen,
            forceKey: needForcedKey,
            refinementEpoch: needForcedKey ? nil : expectedEpoch
        )

        if step < Self.settleDelaysMs.count {
            scheduleStillRefinement(delayMs: Self.settleDelaysMs[step], reset: false)
        }
    }

    private func handleEncodedFrameDropped(encGen: UInt64, wasForcedKey: Bool) {
        captureQueue.async { [weak self] in
            guard let self else { return }
            let retryDelayMs: Int? = self.stateLock.withLock {
                guard !self.isStopping, self.stream != nil, self.encoderGeneration == encGen else { return nil }
                if wasForcedKey {
                    self.forceNextKeyframe = true
                }
                guard self.dropRetryCount < Self.maxDropRetries,
                      self.lastPixelBuffer != nil,
                      self.compressionSession != nil else {
                    return nil
                }
                self.dropRetryCount += 1
                return self.dropRetryCount == 1 ? 45 : 70
            }
            guard let delayMs = retryDelayMs else { return }

            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let snap: (CVPixelBuffer, VTCompressionSession, UInt64, Bool, Int)? = self.stateLock.withLock {
                    guard !self.isStopping,
                          self.stream != nil,
                          self.encoderGeneration == encGen,
                          let buf = self.lastPixelBuffer,
                          let session = self.compressionSession,
                          CVPixelBufferGetWidth(buf) == self.encodeWidth,
                          CVPixelBufferGetHeight(buf) == self.encodeHeight else {
                        return nil
                    }
                    let fk = self.forceNextKeyframe
                    self.forceNextKeyframe = false
                    return (buf, session, encGen, fk, self.currentParams.fps)
                }
                guard let (buf, session, gen, fk, fps) = snap else { return }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let ptsUs = self.nextSyntheticPTSUs(nowNs: nowNs)
                let pts = CMTime(value: ptsUs, timescale: 1_000_000)
                let dur = CMTime(value: 1, timescale: CMTimeScale(max(15, fps)))
                self.encodePixelBuffer(buf, pts: pts, duration: dur, session: session, encGen: gen, forceKey: fk, refinementEpoch: nil)
            }
            self.stateLock.withLock {
                guard !self.isStopping, self.encoderGeneration == encGen else { return }
                self.dropRetryWork?.cancel()
                self.dropRetryWork = work
            }
            self.captureQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        }
    }

    private func encodePixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        duration: CMTime,
        session: VTCompressionSession,
        encGen: UInt64,
        forceKey: Bool,
        refinementEpoch: UInt64? = nil
    ) {
        var frameProps: CFDictionary? = nil
        if forceKey {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
        }

        let dropOnce = OnceFlag()
        var flagsOut = VTEncodeInfoFlags()
        let submitStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: frameProps,
            infoFlagsOut: &flagsOut
        ) { [weak self] status, infoFlags, sampleBuffer in
            guard let self else { return }
            if status != noErr || infoFlags.contains(.frameDropped) || sampleBuffer == nil {
                if dropOnce.tryFire() {
                    self.handleEncodedFrameDropped(encGen: encGen, wasForcedKey: forceKey)
                }
                return
            }
            guard let sampleBuffer else { return }
            self.emitEncodedSample(sampleBuffer, encGen: encGen, refinementEpoch: refinementEpoch)
        }
        if (submitStatus != noErr || flagsOut.contains(.frameDropped)) && dropOnce.tryFire() {
            handleEncodedFrameDropped(encGen: encGen, wasForcedKey: forceKey)
        }
    }

    private func emitEncodedSample(_ sampleBuffer: CMSampleBuffer, encGen: UInt64, refinementEpoch: UInt64? = nil) {
        let metaOpt: (UInt16, UInt16, CMVideoCodecType)? = stateLock.withLock {
            guard !isStopping, encoderGeneration == encGen else { return nil }
            return (UInt16(clamping: encodeWidth), UInt16(clamping: encodeHeight), activeCodec)
        }
        guard let (w, h, codec) = metaOpt else { return }
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool,
           notSync {
            isKeyframe = false
        }

        let totalLen = CMBlockBufferGetDataLength(dataBuffer)
        guard totalLen > 0 else { return }

        var paramSetFrame: (UInt8, Data)? = nil
        if isKeyframe {
            guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let ps = buildParameterSetFrame(fmtDesc: fmtDesc, width: w, height: h, codec: codec) else {
                return
            }
            paramSetFrame = ps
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

        // Atomically verify encoderGeneration AND enqueue [parameterSets, videoFrame] onto stdoutWriteQueue
        // so a concurrent hot switch can never split parameter sets from a keyframe or emit stale frames.
        stateLock.withLock {
            guard !isStopping, stream != nil, encoderGeneration == encGen else { return }
            dropRetryCount = 0
            if !hasEmittedFirstFrame {
                hasEmittedFirstFrame = true
                firstPictureBuffer = nil
            }
            if let refEpoch = refinementEpoch, self.refinementEpoch == refEpoch {
                lastRefineBytes = totalLen
            }
            if let ps = paramSetFrame {
                writeFramesBatch([ps, (0x03, payload)])
            } else {
                writeFramesBatch([(0x03, payload)])
            }
        }
    }

    private func buildParameterSetFrame(
        fmtDesc: CMFormatDescription,
        width w: UInt16,
        height h: UInt16,
        codec: CMVideoCodecType
    ) -> (UInt8, Data)? {
        if codec == kCMVideoCodecType_HEVC {
            var count: Int = 0
            let statusCount = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                fmtDesc, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            )
            guard statusCount == noErr, count >= 3, count <= 16 else { return nil }

            var sets: [Data] = []
            sets.reserveCapacity(count)
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let st = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fmtDesc, parameterSetIndex: idx, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                )
                guard st == noErr, let ptr, size > 0 else { return nil }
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
            return (0x04, body)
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
        guard s1 == noErr, s2 == noErr, let spsPtr, let ppsPtr, spsLen > 0, ppsLen > 0 else { return nil }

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

        return (0x02, body)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let msg = error.localizedDescription
        let failureKind = classifyStreamError(error)

        let nowNs = DispatchTime.now().uptimeNanoseconds
        enum RecoveryDecision { case ignore, permissionDenied, userStopped, recover(audioOnly: Bool, privacy: Bool), fatal }
        let (decision, oldRefineWork, oldDropWork): (RecoveryDecision, DispatchWorkItem?, DispatchWorkItem?) = stateLock.withLock {
            // Ignore late error callbacks from an already-replaced or stopping SCStream.
            guard !isStopping, self.stream === stream else { return (.ignore, nil, nil) }
            self.stream = nil
            self.activeTargetDisplay = nil
            // Immediately fence off old encoder outputs, still refinement, drop retries, and cached buffers
            // so zero stale frames can be emitted during the 500ms recovery backoff window!
            self.encoderGeneration &+= 1
            self.refinementEpoch &+= 1
            self.lastPixelBuffer = nil
            self.firstPictureBuffer = nil
            self.hasEmittedFirstFrame = false
            self.lastReadyPayload = nil
            let rw = self.refinementWork
            self.refinementWork = nil
            let dw = self.dropRetryWork
            self.dropRetryWork = nil
            switch failureKind {
            case .userStopped:
                return (.userStopped, rw, dw)
            case .permissionDenied:
                return (.permissionDenied, rw, dw)
            case .recoverable:
                if recordRecoverableFailureAndCanRetryLocked(nowNs: nowNs) {
                    return (.recover(audioOnly: currentParams.audioOnly, privacy: currentParams.privacy), rw, dw)
                }
                return (.fatal, rw, dw)
            }
        }
        oldRefineWork?.cancel()
        oldDropWork?.cancel()
        if case .ignore = decision {
            return
        }
        cursorMonitor.stop()

        switch decision {
        case .ignore:
            return
        case .permissionDenied:
            sendError(
                code: "permission_denied",
                message: "请在 Mac「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 Living Room，然后重新连接。"
            )
            shutdownAndExit(code: 2)
        case .userStopped:
            sendError(code: "user_stopped", message: "已在 macOS 菜单栏停止屏幕共享")
            shutdownAndExit(code: 0)
        case .recover(let audioOnly, let privacy):
            scheduleDisplayRecovery(wakeDisplay: !audioOnly && !privacy, allowAudioOnly: true, delayMs: 500)
        case .fatal:
            sendError(code: "stream_stopped", message: "屏幕捕获中断：\(msg)")
            shutdownAndExit(code: 1)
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
    case "--hide-cursor":
        initialParams.hideCursor = true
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
setStdoutBrokenHandler {
    streamer.stop()
}
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: DispatchQueue.global(qos: .userInitiated))
sigtermSource.setEventHandler { streamer.stop() }
sigtermSource.resume()
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: DispatchQueue.global(qos: .userInitiated))
sigintSource.setEventHandler { streamer.stop() }
sigintSource.resume()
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
                streamer.setBitrateLive(b.intValue)
            }
        case "audio":
            if let enabled = obj["enabled"] as? Bool {
                streamer.setAudioEnabled(enabled)
            }
        case "privacy":
            if let enabled = obj["enabled"] as? Bool {
                streamer.setPrivacyEnabled(enabled)
            }
        case "cursor":
            if let hide = obj["hide"] as? Bool {
                streamer.setHideCursor(hide)
            } else if let enabled = obj["enabled"] as? Bool {
                streamer.setHideCursor(enabled)
            }
        case "config":
            // Atomically patch ScreenStreamer's live currentParams under a single stateLock acquisition
            // so concurrent internal updates (e.g. privacy fail-closed on blackout loss) are never overwritten.
            streamer.updateConfigPatch { next in
                if let seq = obj["configSeq"] as? NSNumber { next.configSeq = seq.uint64Value }
                if let d = obj["displayId"] as? NSNumber { next.displayID = d.uint32Value }
                if let w = obj["maxWidth"] as? NSNumber { next.maxWidth = w.intValue }
                if let f = obj["fps"] as? NSNumber { next.fps = f.intValue }
                if let b = obj["bitrate"] as? NSNumber { next.bitrate = b.intValue }
                if let a = obj["audio"] as? Bool { next.audio = a }
                if let p = obj["privacy"] as? Bool { next.privacy = p }
                if let hc = obj["hideCursor"] as? Bool { next.hideCursor = hc }
                if let vd = obj["virtual"] as? Bool { next.virtualDisplay = vd }
                if let vw = obj["virtualWidth"] as? NSNumber { next.virtualWidth = vw.intValue }
                if let vh = obj["virtualHeight"] as? NSNumber { next.virtualHeight = vh.intValue }
                if let vs = obj["virtualScale"] as? NSNumber { next.virtualScale = vs.intValue }
            }
        case "stop":
            streamer.stop()
        default:
            break
        }
    }
    streamer.stop()
}

app.run()
