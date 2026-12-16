import Foundation
import Network
import Security

/// 發送端與接收端共用的定位封包資料結構（向下相容 V1.1～V1.3）。
struct HotspotGPSPacket: Codable, Equatable {
    let type: String
    let lat: Double
    let lon: Double
    let accuracy: Double
    let speed: Double
    let course: Double
    let speedAccuracy: Double
    let courseAccuracy: Double
    let timestamp: Double
    let ageMs: Int
    let seq: UInt64
    let sessionID: String
    let stale: Bool
    let powerMode: String

    enum CodingKeys: String, CodingKey {
        case type
        case lat
        case lon
        case accuracy
        case speed
        case course
        case speedAccuracy = "speed_accuracy"
        case courseAccuracy = "course_accuracy"
        case timestamp
        case ageMs = "age_ms"
        case seq
        case sessionID = "session_id"
        case stale
        case powerMode = "power_mode"
    }
}

/// 電源與定位精度模式（V1.2 動態省電）。
enum GPSPowerMode: String, Equatable {
    case highPrecision = "high_precision"
    case stationary = "stationary"
    case standby = "standby"

    var displayName: String {
        switch self {
        case .highPrecision: return "高精度導航"
        case .stationary: return "靜止省電"
        case .standby: return "無連線待機"
        }
    }
}

/// 統一建置 TLS-PSK + WebSocket + TCP_NODELAY 連線參數。
enum TLSPKWebSocketConfig {
    static func makeParameters(
        credential: GPSPairingCredential,
        isServer: Bool,
        queue: DispatchQueue? = nil,
        additionalClientHeaders: [(String, String)] = []
    ) -> NWParameters {
        let tlsOptions = NWProtocolTLS.Options()
        let sec = tlsOptions.securityProtocolOptions
        let pskDispatch = credential.pskData.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData
        let identityData = Data("tlocation-\(credential.keyID)".utf8)
        let idDispatch = identityData.withUnsafeBytes { DispatchData(bytes: $0) } as __DispatchData

        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        if let cipher128 = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)) {
            sec_protocol_options_append_tls_ciphersuite(sec, cipher128)
        }
        if let cipher256 = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384)) {
            sec_protocol_options_append_tls_ciphersuite(sec, cipher256)
        }
        sec_protocol_options_add_pre_shared_key(sec, pskDispatch, idDispatch)
        if isServer {
            sec_protocol_options_set_tls_pre_shared_key_identity_hint(sec, idDispatch)
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        if !additionalClientHeaders.isEmpty {
            wsOptions.setAdditionalHeaders(additionalClientHeaders)
        }
        if isServer, let queue {
            wsOptions.setClientRequestHandler(queue) { _, _ in
                NWProtocolWebSocket.Response(status: .accept, subprotocol: nil, additionalHeaders: nil)
            }
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        return parameters
    }
}

/// 負責請求驗證與序列化，確保 HTTP 相容端點安全且具備明確回應碼。
enum LegacyHTTPProtocol {
    enum RequestResult: Equatable {
        case gps
        case health
        case notFound
        case badRequest
    }

    static func parseRequest(_ data: Data) -> RequestResult {
        guard let text = String(data: data, encoding: .utf8),
              let firstLine = text.components(separatedBy: "\r\n").first ?? text.components(separatedBy: "\n").first else {
            return .badRequest
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return .badRequest }
        let method = parts[0].uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?").first.map(String.init) ?? rawTarget

        guard method == "GET" else { return .badRequest }
        switch path {
        case "/gps", "/":
            return .gps
        case "/health":
            return .health
        default:
            return .notFound
        }
    }

    static func httpResponse(status: String, jsonBody: String) -> Data {
        let bodyData = Data(jsonBody.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(bodyData)
        return response
    }
}
