import Foundation
import CoreLocation
import Network

final class GPSSenderServer: NSObject, CLLocationManagerDelegate, ObservableObject {
    private let locationManager = CLLocationManager()
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "gps.sender.server")
    private var wantsRunning = false

    private var cachedLat: Double = 0
    private var cachedLon: Double = 0
    private var cachedAccuracy: Double = -1
    private var cachedSpeed: Double = -1
    private var cachedCourse: Double = -1
    private var cachedTimestamp: Double = 0

    @Published var latestLat: Double = 0
    @Published var latestLon: Double = 0
    @Published var accuracy: Double = -1
    @Published var isRunning = false
    @Published var statusMessage = "尚未啟動"
    @Published var locationStatus = "等待定位權限檢查"

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.pausesLocationUpdatesAutomatically = false
        updateAuthLabel(locationManager.authorizationStatus)
    }

    func start(port: UInt16 = 8766) {
        wantsRunning = true
        let status = locationManager.authorizationStatus

        switch status {
        case .notDetermined:
            setLocationStatus("正在請求定位權限…")
            locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            enableBackgroundAndStart()
            locationManager.requestAlwaysAuthorization()
        case .authorizedAlways:
            enableBackgroundAndStart()
        case .denied, .restricted:
            setLocationStatus("定位權限被拒，請到系統設定開啟")
        @unknown default:
            setLocationStatus("正在請求定位權限…")
            locationManager.requestWhenInUseAuthorization()
        }

        listener?.cancel()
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
        wantsRunning = false
        locationManager.stopUpdatingLocation()
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.statusMessage = "已停止"
        }
    }

    private func enableBackgroundAndStart() {
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
        locationManager.startUpdatingLocation()
        DispatchQueue.main.async {
            self.locationStatus = "定位已啟動，等待訊號…"
        }
    }

    private func setLocationStatus(_ text: String) {
        if Thread.isMainThread {
            self.locationStatus = text
        } else {
            DispatchQueue.main.async {
                self.locationStatus = text
            }
        }
    }

    private func updateAuthLabel(_ status: CLAuthorizationStatus) {
        let text: String
        switch status {
        case .notDetermined: text = "權限：尚未詢問"
        case .restricted: text = "權限：受限制"
        case .denied: text = "權限：已拒絕（請至設定開啟）"
        case .authorizedWhenInUse: text = "權限：使用期間允許"
        case .authorizedAlways: text = "權限：永遠允許"
        @unknown default: text = "權限：未知狀態"
        }
        setLocationStatus(text)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        updateAuthLabel(status)
        if wantsRunning && (status == .authorizedWhenInUse || status == .authorizedAlways) {
            enableBackgroundAndStart()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0 else { return }
        let lat = loc.coordinate.latitude
        let lon = loc.coordinate.longitude
        let acc = loc.horizontalAccuracy
        let spd = loc.speed
        let crs = loc.course
        let ts = loc.timestamp.timeIntervalSince1970

        queue.async {
            self.cachedLat = lat
            self.cachedLon = lon
            self.cachedAccuracy = acc
            self.cachedSpeed = spd
            self.cachedCourse = crs
            self.cachedTimestamp = ts
        }

        DispatchQueue.main.async {
            self.latestLat = lat
            self.latestLon = lon
            self.accuracy = acc
            self.locationStatus = "已取得定位"
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.locationStatus = "定位錯誤：\(error.localizedDescription)"
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, _, _ in
            guard let self else { return }
            let json = String(
                format: "{\"lat\":%.7f,\"lon\":%.7f,\"accuracy\":%.1f,\"speed\":%.2f,\"course\":%.1f,\"timestamp\":%.0f}",
                self.cachedLat,
                self.cachedLon,
                self.cachedAccuracy,
                self.cachedSpeed,
                self.cachedCourse,
                self.cachedTimestamp
            )
            let response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
            connection.send(content: response.data(using: .utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
