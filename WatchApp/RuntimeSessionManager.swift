import Foundation
import WatchKit

final class RuntimeSessionManager: NSObject, ObservableObject, WKExtendedRuntimeSessionDelegate {
    @Published private(set) var isActive: Bool = false
    @Published private(set) var expiringSoon: Bool = false
    @Published private(set) var statusNote: String = "未开启"

    private var session: WKExtendedRuntimeSession?
    private var userWantsActive: Bool = true

    func startSession() {
        userWantsActive = true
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

    func ensureRunningIfWanted() {
        guard userWantsActive, !isActive else { return }
        startSession()
    }

    func stopSession() {
        userWantsActive = false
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
            let reasonText = self.invalidationReasonDescription(reason)
            self.expiringSoon = (reason == .expired)
            if let error = error {
                self.statusNote = "\(reasonText): \(error.localizedDescription)"
            } else {
                self.statusNote = reasonText
            }
        }
    }

    private func invalidationReasonDescription(_ reason: WKExtendedRuntimeSessionInvalidationReason) -> String {
        switch reason {
        case .none:
            return "保活已结束"
        case .sessionInProgress:
            return "已有保活会话运行中"
        case .expired:
            return "已满1小时，点此续期"
        case .resignedFrontmost:
            return "退居非前台被系统停止"
        case .suppressedBySystem:
            return "被系统策略挂起"
        case .error:
            return "保活会话异常"
        @unknown default:
            return "保活结束(\(reason.rawValue))"
        }
    }
}
