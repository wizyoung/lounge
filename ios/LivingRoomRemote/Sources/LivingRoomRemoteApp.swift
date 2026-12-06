import SwiftUI
import UIKit

/// Controls explicit & dynamic orientation locking across root and fullScreenCover view controllers:
/// - Main TV Remote stays locked to Portrait for comfortable one-handed couch use.
/// - Screen Sharing can force Landscape (even when Control Center Portrait Lock is ON!) or Portrait with 1 tap.
final class OrientationLock {
    static let shared = OrientationLock()
    private(set) var supportedMask: UIInterfaceOrientationMask = .portrait

    func unlockForScreenShare() {
        #if !targetEnvironment(macCatalyst)
        supportedMask = .allButUpsideDown
        updateViewControllersAndGeometry(requestMask: nil)
        #endif
    }

    func forceLandscape() {
        #if !targetEnvironment(macCatalyst)
        supportedMask = .landscapeRight
        updateViewControllersAndGeometry(requestMask: .landscapeRight)
        #endif
    }

    func forcePortrait() {
        #if !targetEnvironment(macCatalyst)
        supportedMask = .portrait
        updateViewControllersAndGeometry(requestMask: .portrait)
        #endif
    }

    func lockPortrait() {
        #if !targetEnvironment(macCatalyst)
        supportedMask = .portrait
        updateViewControllersAndGeometry(requestMask: .portrait)
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private func updateViewControllersAndGeometry(requestMask: UIInterfaceOrientationMask?) {
        DispatchQueue.main.async {
            for connected in UIApplication.shared.connectedScenes {
                guard let scene = connected as? UIWindowScene else { continue }
                for window in scene.windows {
                    var vc = window.rootViewController
                    while let current = vc {
                        current.setNeedsUpdateOfSupportedInterfaceOrientations()
                        vc = current.presentedViewController
                    }
                }
                if let mask = requestMask {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
                }
            }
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
