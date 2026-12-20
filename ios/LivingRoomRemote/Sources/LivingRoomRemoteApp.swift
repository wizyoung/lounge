import SwiftUI
import UIKit

/// Controls explicit & dynamic orientation locking across root and fullScreenCover view controllers:
/// - Main TV Remote stays locked to Portrait for comfortable one-handed couch use.
/// - Screen Sharing can force Landscape (even when Control Center Portrait Lock is ON!) or Portrait with 1 tap.
final class OrientationLock {
    static let shared = OrientationLock()
    private(set) var supportedMask: UIInterfaceOrientationMask = .portrait
    private var generation: UInt64 = 0

    #if !targetEnvironment(macCatalyst)
    private var activeWindowScenes: [UIWindowScene] {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let foreground = scenes.filter { $0.activationState == .foregroundActive }
        return foreground.isEmpty ? scenes : foreground
    }

    var primaryWindowScene: UIWindowScene? {
        activeWindowScenes.first
    }

    var isCurrentlyLandscape: Bool {
        primaryWindowScene?.interfaceOrientation.isLandscape ?? false
    }
    #endif

    func unlockForScreenShare() {
        #if !targetEnvironment(macCatalyst)
        generation &+= 1
        supportedMask = .allButUpsideDown
        updateViewControllersAndGeometry(requestMask: nil)
        #endif
    }

    func forceLandscape() {
        #if !targetEnvironment(macCatalyst)
        generation &+= 1
        supportedMask = .landscapeRight
        updateViewControllersAndGeometry(requestMask: .landscapeRight)
        #endif
    }

    func forcePortrait() {
        #if !targetEnvironment(macCatalyst)
        generation &+= 1
        supportedMask = .portrait
        updateViewControllersAndGeometry(requestMask: .portrait)
        #endif
    }

    func lockPortrait(onRejected: (() -> Void)? = nil) {
        #if !targetEnvironment(macCatalyst)
        generation &+= 1
        supportedMask = .portrait
        updateViewControllersAndGeometry(requestMask: .portrait, onRejected: onRejected)
        #else
        onRejected?()
        #endif
    }

    /// Defense-in-depth layout & safe-area repair after dismissing a landscape fullScreenCover on iOS 17/18/26,
    /// ensuring the root portrait UIHostingController never gets stuck at landscape height.
    func ensurePortraitAfterCoverDismiss() {
        #if !targetEnvironment(macCatalyst)
        guard supportedMask == .portrait else { return }
        let token = generation
        updateViewControllersAndGeometry(requestMask: .portrait)
        repairRootWindowFrames(expectedToken: token)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            self?.repairRootWindowFrames(expectedToken: token)
        }
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private func repairRootWindowFrames(expectedToken: UInt64) {
        guard generation == expectedToken, supportedMask == .portrait else { return }
        for scene in activeWindowScenes {
            for window in scene.windows {
                guard let rootVC = window.rootViewController, rootVC.presentedViewController == nil else { continue }
                rootVC.setNeedsUpdateOfSupportedInterfaceOrientations()
                if window.bounds.height > window.bounds.width, rootVC.view.frame != window.bounds {
                    rootVC.view.frame = window.bounds
                }
                rootVC.view.setNeedsLayout()
                rootVC.view.layoutIfNeeded()
            }
            if scene.interfaceOrientation.isLandscape && UIDevice.current.userInterfaceIdiom == .phone {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
    }

    private func updateViewControllersAndGeometry(
        requestMask: UIInterfaceOrientationMask?,
        onRejected: (() -> Void)? = nil
    ) {
        let apply = {
            let scenes = self.activeWindowScenes
            if scenes.isEmpty {
                onRejected?()
                return
            }
            let primary = scenes.first
            for scene in scenes {
                for window in scene.windows {
                    var vc = window.rootViewController
                    while let current = vc {
                        current.setNeedsUpdateOfSupportedInterfaceOrientations()
                        vc = current.presentedViewController
                    }
                }
                if let mask = requestMask {
                    let isPrimary = (scene === primary)
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in
                        if isPrimary, let onRejected {
                            DispatchQueue.main.async {
                                onRejected()
                            }
                        }
                    }
                }
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
    #endif
}

final class LivingRoomAppDelegate: NSObject, UIApplicationDelegate {
    #if !targetEnvironment(macCatalyst)
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationLock.shared.supportedMask
    }
    #endif
}

@main
struct LivingRoomRemoteApp: App {
    @UIApplicationDelegateAdaptor(LivingRoomAppDelegate.self) var appDelegate
    @StateObject private var client = RemoteClient()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(client)
                .preferredColorScheme(.dark)
        }
        #if targetEnvironment(macCatalyst)
        .defaultSize(width: 1180, height: 780)
        #endif
    }
}
