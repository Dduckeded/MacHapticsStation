import Foundation

// MARK: - Engine wave telemetry client
//
// Subscribes to the xHaptics engine's diagnostics wave stream — the same
// feed the engine's own diagnostics page renders. Protocol (recovered from
// the engine's bundled ui/diagnostics JS):
//
//   1. GET  http://127.0.0.1:18757/api/engine/version
//      headers: X-Client-Name: space-station-web, X-Protocol-Version: 1,
//               Origin: https://space_station.flydigi.com
//      → { "accessToken": "..." }
//   2. POST http://127.0.0.1:18757/api/engine/ws-ticket   (Bearer token)
//      body { "path": "/api/engine/status/stream" } → { "ticket": "..." }
//   3. WebSocket ws://127.0.0.1:18758/api/engine/status/stream
//      (HTTP port + 1), subprotocols ["gpa6.v1", "gpa6.ticket.<ticket>"]
//   4. Send {"type":"diagnostics.wave.subscribe"}
//   5. Receive JSON events; wave events carry
//      waves: { audioIn, triggerLeftOut, triggerRightOut, gripLeftOut,
//               gripRightOut, (legacy: triggerOut, gripOut) }
//      with float samples in -1...1, plus queue health counters
//      (producedMotorSamples, sentMotorPackets, droppedMotorSamples …).
//
// The motor stream itself runs at 1000 samples/s in 8 ms packets; the wave
// monitor batches it for display. Batch rate/latency is measured at runtime
// and logged (see HapticsForwardingService).

final class EngineWaveMonitor: @unchecked Sendable {
    struct Stats {
        var events = 0
        var batches = 0
        var lastEventAt: Date?
        var producedMotorSamples: Int?
        var sentMotorPackets: Int?
        var droppedMotorSamples: Int?
    }

    private let queue = DispatchQueue(label: "local.machaptics.forwarding.wave-monitor")
    private var webSocket: URLSessionWebSocketTask?
    private var session: URLSession?
    private var token: String?
    private var reconnectAttempt = 0
    private var running = false
    private var stopped = true
    private(set) var stats = Stats()

    var onBatch: ((WaveBatch) -> Void)?
    var onStateChange: ((String) -> Void)?

    private let httpBase: URL
    private let wsBase: URL

    init(httpPort: Int = 18757, wsPort: Int = 18758) {
        httpBase = URL(string: "http://127.0.0.1:\(httpPort)")!
        wsBase = URL(string: "ws://127.0.0.1:\(wsPort)")!
    }

    // MARK: Lifecycle

    func start() {
        queue.async { [weak self] in
            guard let self, self.stopped else { return }
            self.stopped = false
            self.running = true
            self.reconnectAttempt = 0
            self.connect()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.stopped = true
            self.closeSocket()
            self.token = nil
        }
    }

    private func closeSocket() {
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
    }

    // MARK: Connection

    private func connect() {
        guard running else { return }
        onStateChange?("connecting")
        Task { [weak self] in
            guard let self else { return }
            do {
                let ticket = try await self.acquireTicket()
                self.queue.async { [weak self] in
                    guard let self, self.running else { return }
                    self.openSocket(ticket: ticket)
                }
            } catch {
                self.queue.async { [weak self] in
                    self?.scheduleReconnect(reason: "\(error.localizedDescription)")
                }
            }
        }
    }

    /// Steps 1+2: engine access token, then a one-shot WebSocket ticket.
    private func acquireTicket() async throws -> String {
        let token = try await self.fetchToken()
        var req = URLRequest(url: httpBase.appending(path: "/api/engine/ws-ticket"))
        req.httpMethod = "POST"
        req.timeoutInterval = 2.5
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("space-station-web", forHTTPHeaderField: "X-Client-Name")
        req.setValue("1", forHTTPHeaderField: "X-Protocol-Version")
        req.setValue("https://space_station.flydigi.com", forHTTPHeaderField: "Origin")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["path": "/api/engine/status/stream"])
        let (data, resp) = try await ephemeralSession().data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ticket = obj["ticket"] as? String, !ticket.isEmpty else {
            throw EngineWaveMonitorError.ticketRejected
        }
        return ticket
    }

    private func fetchToken() async throws -> String {
        if let token { return token }
        var req = URLRequest(url: httpBase.appending(path: "/api/engine/version"))
        req.timeoutInterval = 2.5
        req.setValue("space-station-web", forHTTPHeaderField: "X-Client-Name")
        req.setValue("1", forHTTPHeaderField: "X-Protocol-Version")
        req.setValue("https://space_station.flydigi.com", forHTTPHeaderField: "Origin")
        let (data, resp) = try await ephemeralSession().data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["accessToken"] as? String, !access.isEmpty else {
            throw EngineWaveMonitorError.offline
        }
        token = access
        return access
    }

    private lazy var sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private func ephemeralSession() -> URLSession { sharedSession }

    private func openSocket(ticket: String) {
        guard running else { return }
        var req = URLRequest(url: wsBase.appending(path: "/api/engine/status/stream"))
        req.timeoutInterval = 10
        // URLSession's webSocketTask(URLRequest) variant carries headers and
        // the subprotocol list (the URL+protocols variant sets neither).
        req.setValue("gpa6.v1, gpa6.ticket.\(ticket)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        req.setValue("space-station-web", forHTTPHeaderField: "X-Client-Name")
        req.setValue("1", forHTTPHeaderField: "X-Protocol-Version")
        req.setValue("https://space_station.flydigi.com", forHTTPHeaderField: "Origin")
        let task = sharedSession.webSocketTask(with: req)
        webSocket = task
        task.resume()
        sendSubscribe()
        onStateChange?("connected")
        receiveLoop()
    }

    private func sendSubscribe() {
        guard let webSocket else { return }
        let message = URLSessionWebSocketTask.Message.string(#"{"type":"diagnostics.wave.subscribe"}"#)
        webSocket.send(message) { [weak self] error in
            if error != nil {
                self?.queue.async { [weak self] in
                    self?.scheduleReconnect(reason: "subscribe send failed")
                }
            }
        }
    }

    private func receiveLoop() {
        guard let socket = webSocket, running else { return }
        socket.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.queue.async { [weak self] in
                    guard let self, self.running else { return }
                    self.handle(message: message)
                    self.receiveLoop()
                }
            case .failure(let error):
                self.queue.async { [weak self] in
                    self?.scheduleReconnect(reason: "socket error: \(error.localizedDescription)")
                }
            }
        }
    }

    private func scheduleReconnect(reason: String) {
        guard running else { return }
        closeSocket()
        onStateChange?("reconnecting (\(reason))")
        let delay = min(0.5 * pow(2, Double(reconnectAttempt)), 5)
        reconnectAttempt += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running else { return }
            self.connect()
        }
    }

    // MARK: Event parsing

    private func handle(message: URLSessionWebSocketTask.Message) {
        guard case .string(let text) = message else { return }
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        stats.events += 1
        stats.lastEventAt = Date()
        reconnectAttempt = 0

        if let queueStats = obj["queue"] as? [String: Any] {
            stats.producedMotorSamples = (queueStats["producedMotorSamples"] as? NSNumber)?.intValue
            stats.sentMotorPackets = (queueStats["sentMotorPackets"] as? NSNumber)?.intValue
            stats.droppedMotorSamples = (queueStats["droppedMotorSamples"] as? NSNumber)?.intValue
        }

        guard let waves = obj["waves"] as? [String: Any] else { return }
        let batch = Self.parseWaves(waves)
        guard !batch.isEmpty else { return }
        stats.batches += 1
        onBatch?(batch)
    }

    /// Extracts the four output channels from a `waves` object. Mono
    /// `triggerOut`/`gripOut` (older engine builds) are kept as fallbacks.
    static func parseWaves(_ waves: [String: Any]) -> WaveBatch {
        func samples(_ key: String) -> [Float] {
            guard let raw = waves[key] as? [Any] else { return [] }
            return raw.compactMap { ($0 as? NSNumber)?.floatValue }.filter { $0.isFinite }
        }
        return WaveBatch(
            triggerLeft: samples("triggerLeftOut"),
            triggerRight: samples("triggerRightOut"),
            gripLeft: samples("gripLeftOut"),
            gripRight: samples("gripRightOut"),
            triggerMono: samples("triggerOut").isEmpty ? nil : samples("triggerOut"),
            gripMono: samples("gripOut").isEmpty ? nil : samples("gripOut")
        )
    }
}

enum EngineWaveMonitorError: LocalizedError {
    case offline
    case ticketRejected

    var errorDescription: String? {
        switch self {
        case .offline: return "引擎未运行或未授权"
        case .ticketRejected: return "引擎拒绝了 WebSocket 票据"
        }
    }
}
