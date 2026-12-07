import Foundation
import WatchKit

final class RuntimeSessionManager: NSObject, ObservableObject, WKExtendedRuntimeSessionDelegate {
    @Published private(set) var isActive: Bool = false
    @Published private(set) var expiringSoon: Bool = false
    @Published private(set) var statusNote: String = "未开启"

    private var session: WKExtendedRuntimeSession?

    func startSession() {
        if let current = session, current.state == .running || current.state == .scheduled {
            return
        }
        session?.invalidate()

        let newSession = WKExtendedRuntimeSession()
        newSession.delegate = self
        session = newSession
        expiringSoon = false
        statusNote = "启动中..."
        newSession.start()
    }

    func stopSession() {
        session?.invalidate()
        session = nil
        isActive = false
        expiringSoon = false
        statusNote = "已关闭"
    }

    func toggleSession() {
        if isActive {
            stopSession()
        } else {
            startSession()
        }
    }

    // MARK: - WKExtendedRuntimeSessionDelegate

    func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        DispatchQueue.main.async {
            self.isActive = true
            self.expiringSoon = false
            self.statusNote = "运行中 (最长1h)"
        }
    }

    func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        DispatchQueue.main.async {
            self.expiringSoon = true
            self.statusNote = "即将到期，点此续期"
            WKInterfaceDevice.current().play(.retry)
        }
    }

    func extendedRuntimeSession(
        _ extendedRuntimeSession: WKExtendedRuntimeSession,
        didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
        error: Error?
    ) {
        DispatchQueue.main.async {
            self.isActive = false
            self.session = nil
            if let error = error {
                self.statusNote = "保活结束: \(error.localizedDescription)"
            } else {
                self.statusNote = "保活已结束"
            }
        }
    }
}
