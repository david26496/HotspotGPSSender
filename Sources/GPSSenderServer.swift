import Foundation
import CoreLocation
import Network

final class GPSSenderServer: NSObject, CLLocationManagerDelegate, ObservableObject {
    private let locationManager = CLLocationManager()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "gps.sender.server")

    @Published var latestLat: Double = 0
    @Published var latestLon: Double = 0
    @Published var accuracy: Double = -1
    @Published var isRunning = false
    @Published var statusMessage = "尚未啟動"

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    func start(port: UInt16 = 8766) {
        locationManager.requestAlwaysAuthorization()
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
        }
        locationManager.startUpdatingLocation()

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            listener?.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self?.isRunning = true
                        self?.statusMessage = "運作中（Port \(port)）"
                    case .failed(let error):
                        self?.isRunning = false
                        self?.statusMessage = "啟動失敗：\(error.localizedDescription)"
                    case .cancelled:
                        self?.isRunning = false
                        self?.statusMessage = "已停止"
                    default:
                        break
                    }
                }
            }
            listener?.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            listener?.start(queue: queue)
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.statusMessage = "建立監聽失敗：\(error.localizedDescription)"
            }
        }
    }

    func stop() {
        locationManager.stopUpdatingLocation()
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.statusMessage = "已停止"
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0 else { return }
        DispatchQueue.main.async {
            self.latestLat = loc.coordinate.latitude
            self.latestLon = loc.coordinate.longitude
            self.accuracy = loc.horizontalAccuracy
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, _, _ in
            guard let self else { return }
            let json = String(
                format: "{\"lat\":%.7f,\"lon\":%.7f,\"accuracy\":%.1f}",
                self.latestLat,
                self.latestLon,
                self.accuracy
            )
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
