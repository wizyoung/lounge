import UIKit

@MainActor
final class Haptics {
    static let shared = Haptics()

    #if !targetEnvironment(macCatalyst)
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)
    private let selectionGen = UISelectionFeedbackGenerator()
    private let notifyGen = UINotificationFeedbackGenerator()
    #endif

    private init() {
        prepare()
    }

    func prepare() {
        #if !targetEnvironment(macCatalyst)
        lightImpact.prepare()
        mediumImpact.prepare()
        rigidImpact.prepare()
        selectionGen.prepare()
        #endif
    }

    func tap() {
        #if !targetEnvironment(macCatalyst)
        lightImpact.impactOccurred(intensity: 0.85)
        lightImpact.prepare()
        #endif
    }

    func click() {
        #if !targetEnvironment(macCatalyst)
        rigidImpact.impactOccurred(intensity: 0.9)
        rigidImpact.prepare()
        #endif
    }

    func rightClick() {
        #if !targetEnvironment(macCatalyst)
        mediumImpact.impactOccurred(intensity: 1.0)
        mediumImpact.prepare()
        #endif
    }

    func tick() {
        #if !targetEnvironment(macCatalyst)
        selectionGen.selectionChanged()
        selectionGen.prepare()
        #endif
    }

    func success() {
        #if !targetEnvironment(macCatalyst)
        notifyGen.notificationOccurred(.success)
        #endif
    }

    func error() {
        #if !targetEnvironment(macCatalyst)
        notifyGen.notificationOccurred(.error)
        #endif
    }
}
