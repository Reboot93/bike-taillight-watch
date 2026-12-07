import SwiftUI
import WatchKit

struct ContentView: View {
    @State private var tapCount = 0

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "light.beacon.max.fill")
                .font(.system(size: 32))
                .foregroundStyle(.red)

            Text("Hello Watch S10")
                .font(.headline)

            Text("Stage 1 Shell OK")
                .font(.caption2)
                .foregroundStyle(.green)

            Button("Haptic Test (\(tapCount))") {
                tapCount += 1
                WKInterfaceDevice.current().play(.notification)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .padding()
    }
}
