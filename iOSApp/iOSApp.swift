import SwiftUI

@main
struct CompanionHostApp: App {
    @StateObject private var store = TaillightTelemetryStore()
    @StateObject private var keepAwake = ScreenKeepAwakeManager()

    var body: some Scene {
        WindowGroup {
            iOSContentView(store: store, keepAwake: keepAwake)
        }
    }
}
