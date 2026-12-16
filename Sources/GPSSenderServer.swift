import Foundation
import CoreLocation
import Network
#if canImport(UIKit)
import UIKit
#endif

/// HotspotGPSSender 核心伺服器（涵蓋 V1.1 清理與時效、V1.2 Bonjour + WebSocket/TLS-PSK + 動態省電）。
final class GPSSenderServer: NSObject, CLLocationManagerDelegate, ObservableObject {
    private let locationManager = CLLocationManager()
    private let queue = DispatchQueue(label: "gps.sender.server")

    // MARK: - 網路監聽與連線追蹤
    private var wsListener: NWListener?
    private var httpListener: NWListener?
    private var wsClients: [ObjectIdentifier: NWConnection] = [:]
    private var httpClients: [ObjectIdentifier: HTTPConnectionContext] = [:]
    private var powerMonitorTimer: DispatchSourceTimer?

    private struct HTTPConnectionContext {
        let connection: NWConnection
        let timeoutWorkItem: DispatchWorkItem
    }

    // MARK: - 定位快取狀態（僅在 serial queue 讀寫，stop 時強制清空）
    private var wantsRunning = false
    private var activeSessionID = ""
    private var currentSeq: UInt64 = 0

    private var hasCachedFix = false
    private var cachedLat: Double = 0
    private var cachedLon: Double = 0
    private var cachedAccuracy: Double = -1
    private var cachedSpeed: Double = -1
    private var cachedCourse: Double = -1
    private var cachedSpeedAccuracy: Double = -1
    private var cachedCourseAccuracy: Double = -1
    private var cachedTimestamp: Double = 0
    private var cachedFixUptime: TimeInterval = 0

    // MARK: - 動態省電與活躍追蹤（僅在 serial queue 讀寫）
    private var currentPowerMode: GPSPowerMode = .standby
    private var lastHTTPRequestUptime: TimeInterval = 0
    private var lastMovementCoord: CLLocationCoordinate2D?
    private var lastMovementUptime: TimeInterval = 0
    private var latestCredential: GPSPairingCredential

    // MARK: - 常數設定
    private static let maxConcurrentWSClients = 4
    private static let maxConcurrentHTTPClients = 8
    private static let httpReadTimeoutSeconds: TimeInterval = 2.0
    private static let staleThresholdMs = 3_000
    private static let standbyIdleSeconds: TimeInterval = 15.0
    private static let stationarySeconds: TimeInterval = 45.0

    // MARK: - Published UI 狀態
    @Published var latestLat: Double = 0
    @Published var latestLon: Double = 0
    @Published var accuracy: Double = -1
    @Published var isRunning = false
    @Published var statusMessage = "尚未啟動"
    @Published var locationStatus = "等待定位權限檢查"
    @Published var powerMode: GPSPowerMode = .standby
    @Published var connectedClientCount: Int = 0
    @Published var sentSeq: UInt64 = 0
    @Published var pairingCredential: GPSPairingCredential
    @Published var legacyHTTPEnabled: Bool {
        didSet {
            UserDefaults.standard.set(legacyHTTPEnabled, forKey: Self.legacyHTTPDefaultsKey)
            let enabled = legacyHTTPEnabled
            queue.async { [weak self] in
                guard let self, self.wantsRunning else { return }
                if enabled {
                    self.startLegacyHTTPListener(port: 8766)
                } else {
                    self.stopLegacyHTTPListener()
                }
            }
        }
    }

    private static let legacyHTTPDefaultsKey = "HotspotGPSSender.legacyHTTPEnabled"

    override init() {
        let deviceName = Self.resolveDeviceName()
        let cred = GPSPairingStore.loadOrCreate(deviceName: deviceName)
        self.pairingCredential = cred
        self.latestCredential = cred
        self.legacyHTTPEnabled = UserDefaults.standard.bool(forKey: Self.legacyHTTPDefaultsKey)

        super.init()
        locationManager.delegate = self
        #if os(iOS)
        locationManager.activityType = .automotiveNavigation
        locationManager.pausesLocationUpdatesAutomatically = false
        #endif
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        updateAuthLabel(locationManager.authorizationStatus)
    }

    private static func resolveDeviceName() -> String {
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "iPhone GPS Sender"
        #endif
    }

    // MARK: - 配對管理（256-bit Keychain 金鑰）

    func regeneratePairingCredential() {
        let newCred = GPSPairingStore.regenerate(deviceName: Self.resolveDeviceName())
        DispatchQueue.main.async {
            self.pairingCredential = newCred
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.latestCredential = newCred
            // 金鑰更換後必須立刻切斷既有未授權連線並以新金鑰重啟監聽
            if self.wantsRunning {
                self.closeAllWSClients()
                self.startWebSocketListener(credential: newCred)
            }
        }
    }

    // MARK: - 服務啟停

    func start(legacyHTTPPort: UInt16 = 8766) {
        let credSnapshot = pairingCredential
        let shouldStartLegacyHTTP = legacyHTTPEnabled

        queue.async { [weak self] in
            guard let self else { return }
            self.wantsRunning = true
            self.activeSessionID = Self.makeSessionID()
            self.currentSeq = 0
            self.clearCachedFixLocked()
            self.latestCredential = credSnapshot
            self.lastMovementUptime = ProcessInfo.processInfo.systemUptime
            self.applyPowerModeLocked(.highPrecision, reason: "服務啟動")
            self.startPowerMonitorLocked()
            self.startWebSocketListener(credential: credSnapshot)
            if shouldStartLegacyHTTP {
                self.startLegacyHTTPListener(port: legacyHTTPPort)
            } else {
                self.stopLegacyHTTPListener()
            }
        }

        DispatchQueue.main.async {
            self.sentSeq = 0
            self.latestLat = 0
            self.latestLon = 0
            self.accuracy = -1
            let status = self.locationManager.authorizationStatus
            switch status {
            case .notDetermined:
                self.setLocationStatus("正在請求定位權限…")
                #if os(iOS)
                self.locationManager.requestWhenInUseAuthorization()
                #else
                self.locationManager.requestAlwaysAuthorization()
                #endif
            #if os(iOS)
            case .authorizedWhenInUse:
                self.enableBackgroundAndStart()
                self.locationManager.requestAlwaysAuthorization()
            #endif
            case .authorizedAlways:
                self.enableBackgroundAndStart()
            case .denied, .restricted:
                self.setLocationStatus("定位權限被拒，請到系統設定開啟")
            @unknown default:
                self.setLocationStatus("正在請求定位權限…")
                #if os(iOS)
                self.locationManager.requestWhenInUseAuthorization()
                #else
                self.locationManager.requestAlwaysAuthorization()
                #endif
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsRunning = false
            self.powerMonitorTimer?.cancel()
            self.powerMonitorTimer = nil
            self.stopWebSocketListener()
            self.stopLegacyHTTPListener()
            self.closeAllWSClients()
            self.closeAllHTTPClients()
            // 停止服務時必須清除定位快取與 session，絕不殘留歷史位置
            self.clearCachedFixLocked()
            self.activeSessionID = ""
            self.currentSeq = 0
            self.currentPowerMode = .standby
            DispatchQueue.main.async {
                self.locationManager.stopUpdatingLocation()
                self.isRunning = false
                self.connectedClientCount = 0
                self.powerMode = .standby
                self.latestLat = 0
                self.latestLon = 0
                self.accuracy = -1
                self.sentSeq = 0
                self.statusMessage = "已停止"
                self.locationStatus = "定位已停止（快取已清除）"
            }
        }
    }

    private func enableBackgroundAndStart() {
        #if os(iOS)
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
        #endif
        locationManager.startUpdatingLocation()
        setLocationStatus("定位已啟動，等待衛星訊號…")
    }

    // MARK: - V1.2 Bonjour + WebSocket + TLS-PSK 監聽

    private func startWebSocketListener(credential: GPSPairingCredential) {
        stopWebSocketListener()
        do {
            let params = TLSPKWebSocketConfig.makeParameters(
                credential: credential,
                isServer: true,
                queue: queue
            )
            let listener = try NWListener(using: params, on: .any)
            let txt = NWTXTRecord(["v": "1", "kid": credential.keyID])
            listener.service = NWListener.Service(
                name: credential.deviceName,
                type: "_tlocation._tcp",
                domain: nil,
                txtRecord: txt
            )

            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.isRunning = true
                        let portText = listener.port.map { "TLS-WS Port \($0.rawValue)" } ?? "Bonjour 就緒"
                        self.statusMessage = self.legacyHTTPEnabled
                            ? "安全廣播中（\(portText) + HTTP 8766）"
                            : "安全廣播中（\(portText) · Bonjour）"
                    case .failed(let error):
                        self.isRunning = false
                        self.statusMessage = "安全廣播失敗：\(error.localizedDescription)"
                    case .cancelled:
                        if !self.wantsRunning {
                            self.isRunning = false
                            self.statusMessage = "已停止"
                        }
                    default:
                        break
                    }
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                guard let self else {
                    conn.cancel()
                    return
                }
                self.handleNewWSConnection(conn)
            }

            listener.start(queue: queue)
            wsListener = listener
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.statusMessage = "建立安全監聽失敗：\(error.localizedDescription)"
            }
        }
    }

    private func stopWebSocketListener() {
        wsListener?.cancel()
        wsListener = nil
    }

    private func handleNewWSConnection(_ conn: NWConnection) {
        if wsClients.count >= Self.maxConcurrentWSClients {
            // 超過同時連線上限時主動拒絕新連線，防止資源濫用
            conn.cancel()
            return
        }

        let identifier = ObjectIdentifier(conn)
        wsClients[identifier] = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else {
                conn.cancel()
                return
            }
            switch state {
            case .ready:
                self.updateConnectedCountLocked()
                self.evaluatePowerModeLocked(nowUptime: ProcessInfo.processInfo.systemUptime)
                self.receiveWSMessage(conn, id: identifier)
                // 剛連上時若已經有有效定位，立刻推送當前封包
                if let packet = self.buildCurrentPacketLocked(forceStaleCheck: true) {
                    self.sendWSPacket(packet, to: conn, id: identifier)
                }
            case .failed, .cancelled:
                self.removeWSClient(id: identifier)
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    private func receiveWSMessage(_ conn: NWConnection, id: ObjectIdentifier) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else {
                conn.cancel()
                return
            }
            if error != nil {
                self.removeWSClient(id: id)
                return
            }

            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               metadata.opcode == .close {
                self.removeWSClient(id: id)
                return
            }

            // 處理應用層 ping（回傳 pong 與原 client_ts 讓接收端精準估算 RTT）
            if let data,
               let jsonObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (jsonObj["type"] as? String) == "ping" {
                var pongObj: [String: Any] = ["type": "pong"]
                if let clientTS = jsonObj["client_ts"] {
                    pongObj["client_ts"] = clientTS
                }
                pongObj["server_uptime_ms"] = Int(ProcessInfo.processInfo.systemUptime * 1000)
                if let pongData = try? JSONSerialization.data(withJSONObject: pongObj) {
                    let meta = NWProtocolWebSocket.Metadata(opcode: .text)
                    let ctx = NWConnection.ContentContext(identifier: "pong", metadata: [meta])
                    conn.send(content: pongData, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] sendError in
                        if sendError != nil {
                            self?.removeWSClient(id: id)
                        }
                    })
                }
            }

            if self.wsClients[id] != nil {
                self.receiveWSMessage(conn, id: id)
            }
        }
    }

    private func broadcastWSPacket(_ packet: HotspotGPSPacket) {
        guard !wsClients.isEmpty, let payloadData = try? JSONEncoder().encode(packet) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "gps-fix", metadata: [meta])
        for (id, conn) in wsClients {
            conn.send(content: payloadData, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.removeWSClient(id: id)
                }
            })
        }
    }

    private func sendWSPacket(_ packet: HotspotGPSPacket, to conn: NWConnection, id: ObjectIdentifier) {
        guard let payloadData = try? JSONEncoder().encode(packet) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "gps-snapshot", metadata: [meta])
        conn.send(content: payloadData, contentContext: ctx, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil {
                self?.removeWSClient(id: id)
            }
        })
    }

    private func removeWSClient(id: ObjectIdentifier) {
        if let conn = wsClients.removeValue(forKey: id) {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        updateConnectedCountLocked()
        evaluatePowerModeLocked(nowUptime: ProcessInfo.processInfo.systemUptime)
    }

    private func closeAllWSClients() {
        for (_, conn) in wsClients {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        wsClients.removeAll()
        updateConnectedCountLocked()
    }

    // MARK: - V1.1 強化版 HTTP 8766 相容服務（限明確啟用）

    private func startLegacyHTTPListener(port: UInt16) {
        stopLegacyHTTPListener()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: nwPort)
            listener.newConnectionHandler = { [weak self] conn in
                guard let self else {
                    conn.cancel()
                    return
                }
                self.handleLegacyHTTPConnection(conn)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .ready = state, self.wsListener?.state == .ready {
                    let wsPortText = self.wsListener?.port.map { "TLS-WS Port \($0.rawValue)" } ?? "Bonjour"
                    DispatchQueue.main.async {
                        self.statusMessage = "安全廣播中（\(wsPortText) + HTTP \(port)）"
                    }
                }
            }
            listener.start(queue: queue)
            httpListener = listener
        } catch {
            // 相容埠啟動失敗不影響主 WebSocket 服務
        }
    }

    private func stopLegacyHTTPListener() {
        httpListener?.cancel()
        httpListener = nil
        closeAllHTTPClients()
    }

    private func handleLegacyHTTPConnection(_ connection: NWConnection) {
        if httpClients.count >= Self.maxConcurrentHTTPClients {
            connection.cancel()
            return
        }

        let id = ObjectIdentifier(connection)
        let timeoutWorkItem = DispatchWorkItem { [weak self] in
            self?.closeHTTPClient(id: id)
        }
        httpClients[id] = HTTPConnectionContext(connection: connection, timeoutWorkItem: timeoutWorkItem)
        queue.asyncAfter(deadline: .now() + Self.httpReadTimeoutSeconds, execute: timeoutWorkItem)

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else {
                connection.cancel()
                return
            }
            if case .failed = state {
                self.closeHTTPClient(id: id)
            } else if case .cancelled = state {
                self.closeHTTPClient(id: id)
            }
        }

        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, _, error in
            guard let self else {
                connection.cancel()
                return
            }
            guard error == nil, let data, !data.isEmpty else {
                self.closeHTTPClient(id: id)
                return
            }

            let responseData: Data
            switch LegacyHTTPProtocol.parseRequest(data) {
            case .gps:
                self.lastHTTPRequestUptime = ProcessInfo.processInfo.systemUptime
                self.evaluatePowerModeLocked(nowUptime: self.lastHTTPRequestUptime)
                let packet = self.buildCurrentPacketLocked(forceStaleCheck: true) ?? self.makeUnavailablePacketLocked()
                if let encoded = try? JSONEncoder().encode(packet),
                   let json = String(data: encoded, encoding: .utf8) {
                    responseData = LegacyHTTPProtocol.httpResponse(status: "200 OK", jsonBody: json)
                } else {
                    responseData = LegacyHTTPProtocol.httpResponse(status: "500 Internal Server Error", jsonBody: "{\"error\":\"encode_failed\"}")
                }
            case .health:
                let healthJSON = "{\"status\":\"ok\",\"session_id\":\"\(self.activeSessionID)\",\"seq\":\(self.currentSeq)}"
                responseData = LegacyHTTPProtocol.httpResponse(status: "200 OK", jsonBody: healthJSON)
            case .notFound:
                responseData = LegacyHTTPProtocol.httpResponse(status: "404 Not Found", jsonBody: "{\"error\":\"not_found\"}")
            case .badRequest:
                responseData = LegacyHTTPProtocol.httpResponse(status: "400 Bad Request", jsonBody: "{\"error\":\"bad_request\"}")
            }

            connection.send(content: responseData, completion: .contentProcessed { [weak self] _ in
                self?.closeHTTPClient(id: id)
            })
        }
    }

    private func closeHTTPClient(id: ObjectIdentifier) {
        if let ctx = httpClients.removeValue(forKey: id) {
            ctx.timeoutWorkItem.cancel()
            ctx.connection.stateUpdateHandler = nil
            ctx.connection.cancel()
        }
    }

    private func closeAllHTTPClients() {
        for (_, ctx) in httpClients {
            ctx.timeoutWorkItem.cancel()
            ctx.connection.stateUpdateHandler = nil
            ctx.connection.cancel()
        }
        httpClients.removeAll()
    }

    // MARK: - 動態省電管理（V1.2）

    private func startPowerMonitorLocked() {
        powerMonitorTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0)
        timer.setEventHandler { [weak self] in
            guard let self, self.wantsRunning else { return }
            self.evaluatePowerModeLocked(nowUptime: ProcessInfo.processInfo.systemUptime)
        }
        timer.resume()
        powerMonitorTimer = timer
    }

    private func evaluatePowerModeLocked(nowUptime: TimeInterval) {
        let hasActiveSubscribers = !wsClients.isEmpty || (nowUptime - lastHTTPRequestUptime <= Self.standbyIdleSeconds)
        let targetMode: GPSPowerMode
        if !hasActiveSubscribers {
            targetMode = .standby
        } else if hasCachedFix,
                  cachedSpeed >= 0, cachedSpeed < 0.5,
                  (nowUptime - lastMovementUptime) >= Self.stationarySeconds {
            targetMode = .stationary
        } else {
            targetMode = .highPrecision
        }

        if targetMode != currentPowerMode {
            applyPowerModeLocked(targetMode, reason: "自動狀態調整")
        }
    }

    private func applyPowerModeLocked(_ mode: GPSPowerMode, reason: String) {
        currentPowerMode = mode
        DispatchQueue.main.async {
            self.powerMode = mode
            switch mode {
            case .highPrecision:
                self.locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
                self.locationManager.distanceFilter = kCLDistanceFilterNone
            case .stationary:
                self.locationManager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
                self.locationManager.distanceFilter = 5
            case .standby:
                self.locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                self.locationManager.distanceFilter = 25
            }
        }
    }

    // MARK: - Core Location 回呼與毫秒單調快取

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        updateAuthLabel(status)
        #if os(iOS)
        if wantsRunning && (status == .authorizedWhenInUse || status == .authorizedAlways) {
            enableBackgroundAndStart()
        }
        #else
        if wantsRunning && status == .authorizedAlways {
            enableBackgroundAndStart()
        }
        #endif
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0 else { return }

        let nowDate = Date()
        let nowUptime = ProcessInfo.processInfo.systemUptime
        // 計算該樣本於抵達瞬間的實際產生單調時刻，避免後續受裝置 NTP 校時影響
        let initialSampleAge = max(0, nowDate.timeIntervalSince(loc.timestamp))
        let fixUptime = nowUptime - initialSampleAge

        let lat = loc.coordinate.latitude
        let lon = loc.coordinate.longitude
        let acc = loc.horizontalAccuracy
        let spd = loc.speed
        let crs = loc.course
        let spdAcc = loc.speedAccuracy
        let crsAcc = loc.courseAccuracy
        let ts = (loc.timestamp.timeIntervalSince1970 * 1000.0).rounded() / 1000.0

        queue.async { [weak self] in
            guard let self, self.wantsRunning else { return }
            self.hasCachedFix = true
            self.cachedLat = lat
            self.cachedLon = lon
            self.cachedAccuracy = acc
            self.cachedSpeed = spd
            self.cachedCourse = crs
            self.cachedSpeedAccuracy = spdAcc
            self.cachedCourseAccuracy = crsAcc
            self.cachedTimestamp = ts
            self.cachedFixUptime = fixUptime
            self.currentSeq &+= 1

            // 檢查移動狀態，用於靜止省電偵測與喚醒
            let currentCoord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            if let prev = self.lastMovementCoord {
                let prevLoc = CLLocation(latitude: prev.latitude, longitude: prev.longitude)
                let dist = prevLoc.distance(from: CLLocation(latitude: lat, longitude: lon))
                if dist >= 5.0 || spd >= 0.8 {
                    self.lastMovementCoord = currentCoord
                    self.lastMovementUptime = nowUptime
                }
            } else {
                self.lastMovementCoord = currentCoord
                self.lastMovementUptime = nowUptime
            }

            self.evaluatePowerModeLocked(nowUptime: nowUptime)

            let seqSnapshot = self.currentSeq
            if let packet = self.buildCurrentPacketLocked(forceStaleCheck: false) {
                self.broadcastWSPacket(packet)
            }

            DispatchQueue.main.async {
                self.latestLat = lat
                self.latestLon = lon
                self.accuracy = acc
                self.sentSeq = seqSnapshot
                self.locationStatus = "已取得定位"
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.locationStatus = "定位中斷或失敗：\(error.localizedDescription)"
        }
    }

    // MARK: - 輔助函式

    private func clearCachedFixLocked() {
        hasCachedFix = false
        cachedLat = 0
        cachedLon = 0
        cachedAccuracy = -1
        cachedSpeed = -1
        cachedCourse = -1
        cachedSpeedAccuracy = -1
        cachedCourseAccuracy = -1
        cachedTimestamp = 0
        cachedFixUptime = 0
        lastMovementCoord = nil
        lastMovementUptime = 0
    }

    private func buildCurrentPacketLocked(forceStaleCheck: Bool) -> HotspotGPSPacket? {
        guard hasCachedFix else { return nil }
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let ageMs = max(0, Int(((nowUptime - cachedFixUptime) * 1000.0).rounded()))
        let isStale = forceStaleCheck && ageMs > Self.staleThresholdMs
        return HotspotGPSPacket(
            type: "gps",
            lat: cachedLat,
            lon: cachedLon,
            accuracy: cachedAccuracy,
            speed: cachedSpeed,
            course: cachedCourse,
            speedAccuracy: cachedSpeedAccuracy,
            courseAccuracy: cachedCourseAccuracy,
            timestamp: cachedTimestamp,
            ageMs: ageMs,
            seq: currentSeq,
            sessionID: activeSessionID,
            stale: isStale,
            powerMode: currentPowerMode.rawValue
        )
    }

    private func makeUnavailablePacketLocked() -> HotspotGPSPacket {
        HotspotGPSPacket(
            type: "gps",
            lat: 0,
            lon: 0,
            accuracy: -1,
            speed: -1,
            course: -1,
            speedAccuracy: -1,
            courseAccuracy: -1,
            timestamp: 0,
            ageMs: 999_999,
            seq: currentSeq,
            sessionID: activeSessionID,
            stale: true,
            powerMode: currentPowerMode.rawValue
        )
    }

    private func updateConnectedCountLocked() {
        let count = wsClients.count
        DispatchQueue.main.async {
            self.connectedClientCount = count
        }
    }

    private static func makeSessionID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8))
    }

    private func setLocationStatus(_ text: String) {
        if Thread.isMainThread {
            locationStatus = text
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
        #if os(iOS)
        case .authorizedWhenInUse: text = "權限：使用期間允許"
        #endif
        case .authorizedAlways: text = "權限：永遠允許"
        @unknown default: text = "權限：未知狀態"
        }
        setLocationStatus(text)
    }
}
