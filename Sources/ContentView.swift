import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
#if canImport(UIKit)
import UIKit
#endif

struct ContentView: View {
    @StateObject private var server = GPSSenderServer()
    @State private var showPairingSheet = false
    @State private var copiedPairingFeedback = false

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Text("Hotspot GPS 發送端")
                    .font(.title2.bold())

                VStack(spacing: 10) {
                    Text(server.statusMessage)
                        .foregroundStyle(server.isRunning ? .green : .secondary)
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    Text(server.locationStatus)
                        .font(.subheadline)
                        .foregroundStyle(.orange)

                    HStack(spacing: 16) {
                        Label("已連線 iPad：\(server.connectedClientCount)", systemImage: "ipad")
                        Label(server.powerMode.displayName, systemImage: "bolt.fill")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Text(String(format: "Lat: %.6f\nLon: %.6f", server.latestLat, server.latestLon))
                        .font(.system(.body, design: .monospaced))
                        .multilineTextAlignment(.center)

                    if server.accuracy >= 0 {
                        Text(String(format: "精準度：±%.1f 公尺 · 序號 #%llu", server.accuracy, server.sentSeq))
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

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("裝置加密配對（TLS-PSK）", systemImage: "qrcode")
                            .font(.subheadline.bold())
                        Spacer()
                        Text("ID: \(server.pairingCredential.keyID)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        showPairingSheet = true
                    } label: {
                        Label("顯示配對 QR Code / 配對碼", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Toggle(isOn: $server.legacyHTTPEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("相容模式（HTTP Port 8766）")
                                .font(.subheadline)
                            Text("僅當舊版接收端尚未升級時才啟用，關閉時僅允許已配對的加密 WebSocket 連線。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
                .background(Color(.secondarySystemBackground))
                .cornerRadius(12)
            }
            .padding()
        }
        .sheet(isPresented: $showPairingSheet) {
            PairingSheetView(
                credential: server.pairingCredential,
                copiedFeedback: $copiedPairingFeedback,
                onCopy: copyPairingURL,
                onRegenerate: {
                    server.regeneratePairingCredential()
                }
            )
        }
    }

    private func copyPairingURL() {
        #if canImport(UIKit)
        UIPasteboard.general.string = server.pairingCredential.pairingURLString
        #endif
        copiedPairingFeedback = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            copiedPairingFeedback = false
        }
    }
}

private struct PairingSheetView: View {
    let credential: GPSPairingCredential
    @Binding var copiedFeedback: Bool
    let onCopy: () -> Void
    let onRegenerate: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                Text("在 iPad 的 TLocation 開啟配對掃描，或複製配對碼直接貼上。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if let qrImage = generateQRCode(from: credential.pairingURLString) {
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 220, height: 220)
                        .padding(12)
                        .background(Color.white)
                        .cornerRadius(12)
                }

                Text("金鑰識別碼：\(credential.keyID)（256-bit 隨機金鑰）")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)

                Button(action: onCopy) {
                    Label(
                        copiedFeedback ? "已複製配對碼" : "複製配對碼",
                        systemImage: copiedFeedback ? "checkmark.circle.fill" : "doc.on.doc"
                    )
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)

                Button(role: .destructive, action: onRegenerate) {
                    Label("重新產生 256-bit 金鑰（會中斷舊配對）", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Spacer()
            }
            .padding()
            .navigationTitle("配對 iPad")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func generateQRCode(from string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
