import SwiftUI

@main
struct BikeTaillightWatchApp: App {
    @StateObject private var store = TaillightTelemetryStore()

    var body: some Scene {
        WindowGroup {
            ContentView(store: store)
        }
    }
}
