import AppKit
import Foundation
import SwiftUI
import Combine
import Darwin

enum VPNStatus: String {
    case disconnected
    case connecting
    case authenticating
    case connected
    case disconnecting
    case error
}

@MainActor
class VPNManager: ObservableObject {
    @Published var status: VPNStatus = .disconnected {
        didSet { onStatusChange?() }
    }
    @Published var config: VPNConfig
    @Published var connectionLog: [String] = []
    @Published var connectedSince: Date?
    @Published var errorMessage: String?
    @Published var showAuthWindow = false
    @Published private(set) var externalCLISession: CLISessionInfo? {
        didSet {
            guard oldValue?.pid != externalCLISession?.pid else { return }
            onStatusChange?()
        }
    }

    var onStatusChange: (() -> Void)?
    private var helperConnection: HelperDaemonConnection?
    private var samlResult: SAMLResult?
    private var tunnelPollTask: Task<Void, Never>?
    private var preExistingTunnels: Set<String> = []
    private var connectedTunnelInterfaces: Set<String> = []
    private var autoDisconnectTask: Task<Void, Never>?
    private var connectedReminderTask: Task<Void, Never>?
    private var cliSessionMonitorTask: Task<Void, Never>?
    private var oldExternalSessionExisted = false

    /// True while a tunnel we did not start ourselves — a `gpconnect connect` run — is
    /// live and this app is otherwise idle. Rendered as a connected-but-CLI shield.
    var isExternalCLIConnected: Bool { externalCLISession != nil && status == .disconnected }

    var statusIcon: String {
        if isExternalCLIConnected { return "checkmark.shield" }
        switch status {
        case .disconnected: return "shield.slash"
        case .connecting, .authenticating, .disconnecting: return "arrow.triangle.2.circlepath"
        case .connected: return "checkmark.shield.fill"
        case .error: return "exclamationmark.shield.fill"
        }
    }

    var isTransitional: Bool {
        switch status {
        case .connecting, .authenticating, .disconnecting: return true
        default: return false
        }
    }

    var shouldTintIconRed: Bool {
        if isExternalCLIConnected { return false }
        guard config.highlightDisconnectedIcon ?? true else { return false }
        switch status {
        case .disconnected, .error: return true
        default: return false
        }
    }

    var statusText: String {
        if let session = externalCLISession, status == .disconnected {
            let elapsed = Int(Date().timeIntervalSince1970 - session.startedAtEpoch)
            let h = elapsed / 3600
            let m = (elapsed % 3600) / 60
            return "Connected via CLI (\(h > 0 ? "\(h)h " : "")\(m)m)"
        }
        switch status {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting..."
        case .authenticating: return "Authenticating..."
        case .connected:
            if let since = connectedSince {
                let elapsed = Int(Date().timeIntervalSince(since))
                let h = elapsed / 3600
                let m = (elapsed % 3600) / 60
                return "Connected (\(h)h \(m)m)"
            }
            return "Connected"
        case .disconnecting: return "Disconnecting..."
        case .error: return errorMessage ?? "Error"
        }
    }

    var enabledRanges: [IPRange] {
        config.ipRanges.filter(\.enabled)
    }

    var splitDNSDomains: [String] {
        config.vpnDnsDomains ?? []
    }

    /// The `-s` argument for openconnect; `nil` when there is nothing to slice.
    /// `--domains-vpn-dns` makes vpn-slice write /etc/resolver entries for these
    /// domains pointing at the gateway's DNS servers, and delete them at disconnect.
    var sliceScript: String? {
        let routes = enabledRanges.map(\.cidr)
        let domains = splitDNSDomains
        guard !routes.isEmpty || !domains.isEmpty else { return nil }
        var parts = ["vpn-slice"] + routes
        if !domains.isEmpty {
            parts.append(contentsOf: ["--domains-vpn-dns", domains.joined(separator: ",")])
        }
        return parts.joined(separator: " ")
    }

    /// Upper bound on any scheduled duration. Without it, a hand-edited config.json
    /// (the README invites editing it) can overflow the UInt64 nanosecond conversion
    /// in Task.sleep and trap.
    static let maxScheduleMinutes = 10080  // one week

    init() {
        do {
            self.config = try VPNConfig.load()
        } catch {
            self.config = .defaultConfig
            self.status = .error
            self.errorMessage = "Could not read config.json: \(Self.readableDescription(of: error))"
        }
        observeSystemWake()
    }

    private static func readableDescription(of error: Error) -> String {
        (error as? DecodingError)?.readableDescription ?? error.localizedDescription
    }

    /// Task.sleep does not advance while the machine is asleep, so a timer armed before
    /// a sleep fires late by roughly the sleep duration. Both schedule methods recompute
    /// from `connectedSince` and handle the already-elapsed case, so re-arming on wake
    /// is enough to correct the drift.
    private func observeSystemWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleAutoDisconnectIfEnabled()
                self?.scheduleConnectedReminderIfEnabled()
            }
        }
    }

    private var pendingCLIAuth: ((Result<SAMLResult, Error>) -> Void)?

    func connect() {
        guard status == .disconnected || status == .error else { return }
        status = .authenticating
        errorMessage = nil
        connectionLog = []
        showAuthWindow = true
    }

    /// Runs the SAML login for a `gpconnect` CLI request and hands back the auth
    /// result without starting the tunnel — the CLI drives the helper daemon itself.
    func authenticateForCLI(_ completion: @escaping (Result<SAMLResult, Error>) -> Void) {
        guard status == .disconnected || status == .error else {
            completion(.failure(GPConnectError.authFailed("GPConnect is not idle (status: \(status.rawValue))")))
            return
        }
        pendingCLIAuth = completion
        connect()
    }

    func onSAMLComplete(_ result: SAMLResult) {
        // The web view dispatches its result asynchronously, so it can land after the user
        // cancelled; starting a tunnel then would bring up one they abandoned.
        guard status == .authenticating else { return }
        showAuthWindow = false
        if let pending = pendingCLIAuth {
            pendingCLIAuth = nil
            status = .disconnected
            appendLog("SAML auth complete for \(result.username) (CLI request)")
            pending(.success(result))
            return
        }
        self.samlResult = result
        status = .connecting
        appendLog("SAML auth complete for \(result.username)")
        startOpenConnect(result: result)
    }

    func onSAMLFailed(_ error: String) {
        guard status == .authenticating else { return }
        showAuthWindow = false
        if let pending = pendingCLIAuth {
            pendingCLIAuth = nil
            status = .disconnected
            appendLog("SAML auth failed: \(error) (CLI request)")
            pending(.failure(GPConnectError.authFailed(error)))
            return
        }
        status = .error
        errorMessage = error
        appendLog("SAML auth failed: \(error)")
    }

    /// The user closed the login window. Back to idle rather than `.error`: nothing failed.
    func cancelAuthentication() {
        guard status == .authenticating else { return }
        showAuthWindow = false
        status = .disconnected
        appendLog("SAML login cancelled")
        if let pending = pendingCLIAuth {
            pendingCLIAuth = nil
            pending(.failure(GPConnectError.authFailed("Login cancelled in GPConnect")))
        }
    }

    func disconnect() {
        guard status == .connected || status == .connecting else { return }
        status = .disconnecting
        tunnelPollTask?.cancel()
        tunnelPollTask = nil
        cancelScheduledNotificationTasks()
        let conn = helperConnection
        helperConnection = nil
        let tunnelsToClear = connectedTunnelInterfaces
        appendLog("Disconnecting...")

        Task {
            await conn?.disconnect()
            await self.confirmDisconnected(expectedGoneInterfaces: tunnelsToClear)
        }
    }

    /// Polls for the tunnel interface(s) to actually go away instead of assuming the
    /// helper tore them down the moment we closed our end of the socket - closing the
    /// socket only asks the daemon to kill openconnect, it doesn't guarantee it happened.
    private func confirmDisconnected(expectedGoneInterfaces: Set<String>) async {
        guard status == .disconnecting else { return }
        let deadline = Date().addingTimeInterval(10)
        while true {
            if activeUtunInterfacesWithIPv4().isDisjoint(with: expectedGoneInterfaces) {
                status = .disconnected
                connectedSince = nil
                connectedTunnelInterfaces = []
                appendLog("Disconnected")
                return
            }
            if Date() > deadline {
                status = .error
                errorMessage = "Failed to fully disconnect; the VPN interface may still be active"
                appendLog("Warning: tunnel interface still present after disconnect request")
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    func saveConfig() {
        try? config.save()
        onStatusChange?()
        if status == .connected {
            scheduleAutoDisconnectIfEnabled()
            scheduleConnectedReminderIfEnabled()
        }
    }

    private func startOpenConnect(result: SAMLResult) {
        let script = sliceScript
        var args = [
            "--protocol=gp",
            "--user=\(result.username)",
            "--os=mac-intel",
            "--usergroup=gateway:\(result.cookieName)",
            "--useragent=\(config.userAgent)",
            "--passwd-on-stdin",
            config.gateway
        ]

        if let script {
            args.append(contentsOf: ["-s", script])
        }

        appendLog("Connecting to \(config.gateway)...")

        preExistingTunnels = activeUtunInterfacesWithIPv4()

        let connection = HelperDaemonConnection()
        self.helperConnection = connection

        startTunnelPolling()

        Task {
            do {
                try await connection.connect(args: args, cookie: result.cookie) { [weak self] line in
                    Task { @MainActor in
                        self?.appendLog(line)
                        if line.contains("Connected as") || line.contains("ESP tunnel connected") || line.contains("Configured as") {
                            self?.markConnected()
                        }
                    }
                }
                switch self.status {
                case .connecting:
                    self.appendLog("openconnect exited before the tunnel came up.")
                    self.status = .error
                    self.errorMessage = "openconnect exited unexpectedly"
                case .connected:
                    self.appendLog("Connection dropped unexpectedly.")
                    self.status = .error
                    self.errorMessage = "Connection dropped unexpectedly"
                    self.connectedSince = nil
                    self.connectedTunnelInterfaces = []
                    self.helperConnection = nil
                    self.cancelScheduledNotificationTasks()
                    self.notifyDisconnectIfEnabled(body: "Connection dropped unexpectedly.")
                default:
                    break
                }
            } catch {
                if self.status != .disconnected && self.status != .disconnecting {
                    self.status = .error
                    self.errorMessage = error.localizedDescription
                    self.appendLog("Error: \(error.localizedDescription)")
                }
            }
            self.tunnelPollTask?.cancel()
        }
    }

    private func markConnected() {
        guard status == .connecting else { return }
        // Set before `status` so that onStatusChange (fired synchronously by status's
        // didSet) observes a consistent connectedSince rather than nil.
        connectedSince = Date()
        connectedTunnelInterfaces = activeUtunInterfacesWithIPv4().subtracting(preExistingTunnels)
        status = .connected
        tunnelPollTask?.cancel()
        scheduleAutoDisconnectIfEnabled()
        scheduleConnectedReminderIfEnabled()
    }

    /// Reschedules from `connectedSince` (not "now") so calling this again mid-session,
    /// e.g. after Settings are saved, recomputes correctly instead of extending the session.
    private func scheduleAutoDisconnectIfEnabled() {
        autoDisconnectTask?.cancel()
        autoDisconnectTask = nil
        guard status == .connected,
              let connectedSince,
              config.autoDisconnectEnabled ?? false else { return }
        let totalMinutes = min(config.autoDisconnectMinutes ?? 240, Self.maxScheduleMinutes)
        guard totalMinutes > 0 else { return }
        let disconnectAt = connectedSince.addingTimeInterval(Double(totalMinutes) * 60)

        if disconnectAt > Date() {
            autoDisconnectTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(disconnectAt.timeIntervalSinceNow * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.appendLog("Auto-disconnecting after \(totalMinutes) minute(s).")
                self?.notifyDisconnectIfEnabled(body: "VPN auto-disconnected after \(totalMinutes) minute(s).")
                self?.disconnect()
            }
        } else {
            appendLog("Auto-disconnecting (configured duration already elapsed).")
            notifyDisconnectIfEnabled(body: "VPN auto-disconnected after \(totalMinutes) minute(s).")
            disconnect()
        }
    }

    /// Independent of auto-disconnect: there's no way to know a real disconnect time
    /// unless auto-disconnect is also configured, so this just reminds the user they're
    /// still connected after a fixed duration since `connectedSince`.
    private func scheduleConnectedReminderIfEnabled() {
        connectedReminderTask?.cancel()
        connectedReminderTask = nil
        guard status == .connected,
              let connectedSince,
              config.connectedReminderEnabled ?? false else { return }
        let minutes = min(config.connectedReminderMinutes ?? 240, Self.maxScheduleMinutes)
        guard minutes > 0 else { return }
        let fireAt = connectedSince.addingTimeInterval(Double(minutes) * 60)
        guard fireAt > Date() else { return }

        connectedReminderTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(fireAt.timeIntervalSinceNow * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.notify(body: "Still connected to the VPN after \(minutes) minute(s).")
        }
    }

    private func cancelScheduledNotificationTasks() {
        autoDisconnectTask?.cancel()
        autoDisconnectTask = nil
        connectedReminderTask?.cancel()
        connectedReminderTask = nil
    }

    private func notifyDisconnectIfEnabled(body: String) {
        guard config.notifyOnDisconnect ?? true else { return }
        notify(body: body)
    }

    private func notify(body: String) {
        NotificationManager.shared.notify(title: "GPConnect", body: body)
    }

    private func startTunnelPolling() {
        tunnelPollTask?.cancel()
        tunnelPollTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(45)
            while !Task.isCancelled {
                if self.status != .connecting { return }
                if Date() > deadline {
                    self.appendLog("Timed out waiting for the VPN tunnel to come up.")
                    return
                }
                let current = activeUtunInterfacesWithIPv4()
                if !current.subtracting(self.preExistingTunnels).isEmpty {
                    self.markConnected()
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// A `gpconnect connect` run writes a session marker while its tunnel is up. Watch for it
    /// so the menu bar represents CLI-started tunnels instead of claiming to be disconnected.
    func startCLISessionMonitor() {
        cliSessionMonitorTask?.cancel()
        cliSessionMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshExternalCLISession()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func refreshExternalCLISession() {
        let found = CLISessionInfo.read()
        guard found?.pid != externalCLISession?.pid else { return }
        externalCLISession = found
        if let found {
            appendLog("gpconnect CLI tunnel detected (pid \(found.pid), \(found.gateway))")
        } else if oldExternalSessionExisted {
            appendLog("gpconnect CLI tunnel ended")
        }
        oldExternalSessionExisted = found != nil
    }

    /// openconnect runs as root under the helper daemon, so the app cannot signal it. The CLI
    /// owns the socket whose closure tears the tunnel down, so ask it to do that via a stop file.
    func disconnectExternalCLISession() {
        guard let session = externalCLISession else { return }
        appendLog("Asking gpconnect (pid \(session.pid)) to disconnect...")
        session.requestStop()
        Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 500_000_000)
                self?.refreshExternalCLISession()
                if self?.externalCLISession == nil { return }
            }
            self?.appendLog("gpconnect did not confirm disconnect; run Ctrl+C in its terminal.")
        }
    }

    private func appendLog(_ message: String) {
        connectionLog.append(message)
        if connectionLog.count > 200 {
            connectionLog.removeFirst()
        }
    }
}

struct SAMLResult {
    let username: String
    let cookie: String
    let cookieName: String
    let server: String
}

/// Mirror of the marker `gpconnect connect` writes while its tunnel is up
/// (`writeCLISessionMarker` in `cli/Sources/gpconnect-cli/Connect.swift`) — keep both in sync.
struct CLISessionInfo: Codable, Equatable {
    let pid: Int32
    let user: String
    let cookieName: String
    let gateway: String
    let vpnSlice: String
    let startedAtEpoch: TimeInterval

    static func sessionDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("GPConnect", isDirectory: true)
    }
    static func markerURL() -> URL { sessionDirectory().appendingPathComponent("cli-session.json") }

    /// A CLI killed with SIGKILL leaves its marker behind, so the pid must be probed rather
    /// than trusted; signal 0 only checks for existence and delivers nothing.
    static func read() -> CLISessionInfo? {
        guard let data = try? Data(contentsOf: markerURL()),
              let session = try? JSONDecoder().decode(CLISessionInfo.self, from: data) else {
            return nil
        }
        guard kill(session.pid, 0) == 0 || errno == EPERM else {
            try? FileManager.default.removeItem(at: markerURL())
            return nil
        }
        return session
    }

    func requestStop() {
        let stopFile = Self.sessionDirectory().appendingPathComponent("cli-stop-\(pid)")
        try? Data().write(to: stopFile)
    }
}
