import SwiftUI
import UIKit

final class ScreenKeepAwakeManager: ObservableObject {
    @AppStorage("iosKeepScreenAwake") var keepAwakeEnabled: Bool = true {
        didSet {
            applyIdleTimer()
        }
    }
    @Published private(set) var isActive: Bool = false

    func applyIdleTimer() {
        let enabled = keepAwakeEnabled
        DispatchQueue.main.async { [weak self] in
            UIApplication.shared.isIdleTimerDisabled = enabled
            self?.isActive = enabled
        }
    }

    func disableOnExit() {
        DispatchQueue.main.async { [weak self] in
            UIApplication.shared.isIdleTimerDisabled = false
            self?.isActive = false
        }
    }
}
