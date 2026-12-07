import SwiftUI

@main
struct CompanionHostApp: App {
    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                Image(systemName: "bicycle.circle.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.red)
                Text("Bike Taillight Companion")
                    .font(.headline)
                Text("Core BLE app runs independently on Apple Watch.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding()
        }
    }
}
