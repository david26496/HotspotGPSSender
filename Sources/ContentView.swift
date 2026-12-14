import SwiftUI

struct ContentView: View {
    @StateObject private var server = GPSSenderServer()

    var body: some View {
        VStack(spacing: 24) {
            Text("Hotspot GPS 發送端")
                .font(.title2.bold())

            VStack(spacing: 10) {
                Text(server.statusMessage)
                    .foregroundStyle(server.isRunning ? .green : .secondary)
                    .font(.headline)

                Text(server.locationStatus)
                    .font(.subheadline)
                    .foregroundStyle(.orange)

                Text(String(format: "Lat: %.6f\nLon: %.6f", server.latestLat, server.latestLon))
                    .font(.system(.body, design: .monospaced))
                    .multilineTextAlignment(.center)

                if server.accuracy >= 0 {
                    Text(String(format: "精準度：±%.1f 公尺", server.accuracy))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(12)

            Button(action: {
                server.isRunning ? server.stop() : server.start()
            }) {
                Text(server.isRunning ? "停止廣播" : "開始廣播 GPS")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(server.isRunning ? Color.red : Color.blue)
                    .foregroundStyle(.white)
                    .cornerRadius(12)
            }

            Text("開啟個人熱點後，iPad 可從本機 Port 8766 讀取定位")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}
