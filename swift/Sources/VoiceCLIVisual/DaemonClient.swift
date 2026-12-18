import Foundation
import Network

/// Events emitted by the daemon's session pipeline (matches the JSON
/// schema written by src/session.py's _publish() calls).
enum DaemonEvent {
    case subscribed
    case recordingStarted
    case level(value: Double)
    case transcribing
    case toggled(state: String)
    case transcript(text: String, enter: Bool)
    case recordingEnded
    case sessionFailed(reason: String)
}

/// Long-lived subscriber to the voice-cli daemon's Unix socket.
/// Sends {"op":"subscribe"} once connected, then parses newline-
/// delimited JSON events. Auto-reconnects with backoff if the daemon
/// goes away (e.g. user restarts it).
///
/// @unchecked Sendable: all mutable state is touched only from the
/// private serial queue (NWConnection callbacks are dispatched there
/// too). UI updates hop to the main queue explicitly via DispatchQueue.
final class DaemonClient: @unchecked Sendable {
    private let socketPath: String
    private let queue = DispatchQueue(label: "voicecli.daemon-client")
    private var connection: NWConnection?
    private var partialBuffer = Data()
    private var reconnectDelay: TimeInterval = 0.5
    private var pressPending = false
    // WHY: a cold daemon preloads models for about 8 s before it binds the socket.
    private let toggleRetryWindow: DispatchTimeInterval = .seconds(20)
    private weak var viewModel: HUDViewModel?
    private let onEvent: (DaemonEvent) -> Void

    /// EMA-smoothed level so the blob doesn't jitter on every chunk.
    private var smoothedLevel: Double = 0
    private let smoothing: Double = 0.35  // 0 = no smoothing, 1 = freeze

    init(viewModel: HUDViewModel, onEvent: @escaping (DaemonEvent) -> Void) {
        self.viewModel = viewModel
        self.onEvent = onEvent
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.socketPath = "\(home)/.voice-cli/voice-cli.sock"
    }

    func start() {
        connect()
    }

    /// Open a transient connection, send {"op":"toggle"}, close. Used by
    /// the global hotkey to trigger a recording session — independent of
    /// the persistent subscribe connection so reading/writing don't race.
    func sendToggle(ensureDaemon: @escaping () -> Void) {
        queue.async {
            if self.pressPending {
                appLog("toggle ignored, an earlier press is still waiting for the daemon")
                return
            }
            self.pressPending = true
            self.sendToggleAttempt(1, deadline: .now() + self.toggleRetryWindow, ensureDaemon: ensureDaemon)
        }
    }

    private func sendToggleAttempt(_ attempt: Int, deadline: DispatchTime, ensureDaemon: @escaping () -> Void) {
        let conn = NWConnection(to: .unix(path: socketPath), using: .tcp)
        var settled = false
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, !settled else { return }
            switch state {
            case .ready:
                settled = true
                self.pressPending = false
                // WHY: the transcript rides the subscription, so do not wait out the reconnect backoff.
                if self.connection == nil { self.connect() }
                conn.send(content: Data("{\"op\":\"toggle\"}\n".utf8), completion: .contentProcessed { error in
                    if let error {
                        appLog("toggle send failed on attempt \(attempt): \(error)")
                        conn.cancel()
                        return
                    }
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                        let reply = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                        let state = reply?["state"] as? String ?? "none"
                        appLog("toggle delivered on attempt \(attempt), state=\(state) error=\(String(describing: error))")
                        conn.cancel()
                        self.onEvent(.toggled(state: state))
                    }
                })
            case .waiting(let error), .failed(let error):
                settled = true
                conn.cancel()
                guard DispatchTime.now() < deadline else {
                    self.pressPending = false
                    appLog("toggle dropped after \(attempt) attempts: \(error)")
                    return
                }
                if attempt == 1 {
                    appLog("daemon not reachable (\(error)), retrying toggle")
                }
                DispatchQueue.main.async(execute: ensureDaemon)
                self.queue.asyncAfter(deadline: .now() + 0.25) {
                    self.sendToggleAttempt(attempt + 1, deadline: deadline, ensureDaemon: ensureDaemon)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func connect() {
        let endpoint = NWEndpoint.unix(path: socketPath)
        let conn = NWConnection(to: endpoint, using: .tcp)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, conn === self.connection else { return }
            switch state {
            case .ready:
                appLog("connected to daemon")
                self.reconnectDelay = 0.3
                self.partialBuffer.removeAll()
                self.sendSubscribe()
                self.receiveLoop()
            case .waiting(let err), .failed(let err):
                appLog("subscribe connection not ready: \(err)")
                self.scheduleReconnect()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func scheduleReconnect() {
        guard let conn = connection else { return }
        connection = nil
        conn.cancel()
        let delay = reconnectDelay
        // Cap at 3 seconds (was 10). When the user `pkill`s the daemon
        // or upgrades it, we want to rejoin in at most a few seconds —
        // long enough not to thrash, short enough that the next hotkey
        // press always finds a subscribed HUD.
        reconnectDelay = min(reconnectDelay * 1.5, 3.0)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.connection == nil else { return }
            self.connect()
        }
    }

    private func sendSubscribe() {
        let payload = Data("{\"op\":\"subscribe\"}\n".utf8)
        connection?.send(content: payload, completion: .contentProcessed { _ in })
    }

    private func receiveLoop() {
        guard let conn = connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) {
            [weak self] data, _, isComplete, error in
            guard let self, conn === self.connection else { return }
            if let data, !data.isEmpty {
                self.partialBuffer.append(data)
                self.drainBuffer()
            }
            if isComplete || error != nil {
                self.scheduleReconnect()
                return
            }
            self.receiveLoop()
        }
    }

    /// Pull complete JSON-newline lines out of partialBuffer and dispatch.
    private func drainBuffer() {
        let newline = UInt8(ascii: "\n")
        while let nlIndex = partialBuffer.firstIndex(of: newline) {
            let lineData = partialBuffer[..<nlIndex]
            partialBuffer.removeSubrange(...nlIndex)
            guard !lineData.isEmpty else { continue }
            if let event = parseEvent(Data(lineData)) {
                handle(event)
            }
        }
    }

    private func parseEvent(_ data: Data) -> DaemonEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let state = obj["state"] as? String, state == "subscribed" {
            return .subscribed
        }
        guard let eventName = obj["event"] as? String else { return nil }
        switch eventName {
        case "recording_started": return .recordingStarted
        case "recording_ended":   return .recordingEnded
        case "transcribing":      return .transcribing
        case "session_failed":
            return .sessionFailed(reason: obj["reason"] as? String ?? "")
        case "transcript":
            return .transcript(text: obj["text"] as? String ?? "", enter: obj["enter"] as? Bool ?? false)
        case "level":
            let raw = (obj["value"] as? Double) ?? 0
            return .level(value: max(0, min(1, raw)))
        default:
            return nil
        }
    }

    private func handle(_ event: DaemonEvent) {
        // Apply EMA smoothing for levels before publishing to SwiftUI.
        if case let .level(value) = event {
            smoothedLevel = smoothing * smoothedLevel + (1 - smoothing) * value
            DispatchQueue.main.async { [weak self] in
                self?.viewModel?.level = CGFloat(self?.smoothedLevel ?? 0)
            }
        }
        if case .recordingStarted = event {
            DispatchQueue.main.async { [weak self] in self?.viewModel?.state = .listening }
        }
        if case .transcribing = event {
            DispatchQueue.main.async { [weak self] in self?.viewModel?.state = .transcribing }
        }
        if case .recordingEnded = event {
            // Stay in "transcribing" visual until the daemon emits transcript.
        }
        if case .transcript = event {
            DispatchQueue.main.async { [weak self] in
                self?.viewModel?.level = 0
                self?.viewModel?.state = .idle
            }
        }
        onEvent(event)
    }
}
