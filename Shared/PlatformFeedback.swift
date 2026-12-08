import Foundation

#if os(watchOS)
import WatchKit
#elseif os(iOS)
import UIKit
#endif

enum PlatformFeedback {
    static func playBrake() {
        #if os(watchOS)
        WKInterfaceDevice.current().play(.notification)
        #elseif os(iOS)
        DispatchQueue.main.async {
            let gen = UINotificationFeedbackGenerator()
            gen.prepare()
            gen.notificationOccurred(.warning)
        }
        #endif
    }

    static func playLaunch() {
        #if os(watchOS)
        WKInterfaceDevice.current().play(.directionUp)
        #elseif os(iOS)
        DispatchQueue.main.async {
            let gen = UIImpactFeedbackGenerator(style: .medium)
            gen.prepare()
            gen.impactOccurred()
        }
        #endif
    }

    static func playClick() {
        #if os(watchOS)
        WKInterfaceDevice.current().play(.click)
        #elseif os(iOS)
        DispatchQueue.main.async {
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.prepare()
            gen.impactOccurred()
        }
        #endif
    }
}
