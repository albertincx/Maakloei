import Foundation
import Observation

@MainActor
@Observable
final class ProxyServerManager {
    static let shared = ProxyServerManager()

    enum State: Equatable {
        case stopped
        case starting
        case running
        case error(String)

        var isRunningOrStarting: Bool {
            switch self {
            case .running, .starting: return true
            case .stopped, .error: return false
            }
        }
    }

    private static let autoStartKey = "maakloei.autoStartServer"
    private static let fullOfflineKey = "maakloei.fullOffline"

    var state: State = .stopped
    var autoStart: Bool = false {
        didSet {
            UserDefaults.standard.set(autoStart, forKey: Self.autoStartKey)
        }
    }
    var fullOffline: Bool = false {
        didSet {
            UserDefaults.standard.set(fullOffline, forKey: Self.fullOfflineKey)
        }
    }
    private var process: Process?
    private var readinessTask: Task<Void, Never>?

    private init() {
        self.autoStart = UserDefaults.standard.bool(forKey: Self.autoStartKey)
        self.fullOffline = UserDefaults.standard.bool(forKey: Self.fullOfflineKey)
    }

    func toggle(
        baseURL: String = "http://127.0.0.1:8082",
        apiKey: String = "",
        onReady: (@MainActor () async -> Void)? = nil
    ) {
        if state.isRunningOrStarting {
            stop()
        } else {
            start(baseURL: baseURL, apiKey: apiKey, onReady: onReady)
        }
    }

    func start(
        baseURL: String = "http://127.0.0.1:8082",
        apiKey: String = "",
        onReady: (@MainActor () async -> Void)? = nil
    ) {
        guard !state.isRunningOrStarting else { return }

        guard let scriptPath = resolveScriptPath() else {
            AppLogger.error("ProxyServerManager: mlx-lazy-proxy.py not found")
            state = .error("mlx-lazy-proxy.py not found")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var arguments = ["python3", scriptPath]
        if let port = URL(string: baseURL)?.port {
            arguments.append(contentsOf: ["--port", String(port)])
        }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            arguments.append(contentsOf: ["--api-key", trimmedKey])
        }
        if fullOffline {
            arguments.append("--offline")
        }
        proc.arguments = arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: scriptPath).deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.cargo/bin",
        ]
        let existingPath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
        if fullOffline {
            env["UV_OFFLINE"] = "1"
            env["HF_HUB_OFFLINE"] = "1"
            env["TRANSFORMERS_OFFLINE"] = "1"
        }
        proc.environment = env

        // Proxy logs to /tmp/mlx-proxy.log and /tmp/mlx-server.log; discard pipes to avoid buffer stalls.
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self, self.process === terminated else { return }
                self.readinessTask?.cancel()
                self.readinessTask = nil
                self.process = nil
                if self.state != .stopped {
                    if terminated.terminationStatus == 0 || terminated.terminationReason == .uncaughtSignal {
                        self.state = .stopped
                    } else {
                        AppLogger.error("ProxyServerManager: exited with code \(terminated.terminationStatus)")
                        self.state = .error("Exited with code \(terminated.terminationStatus)")
                    }
                }
            }
        }

        do {
            try proc.run()
        } catch {
            AppLogger.error("ProxyServerManager: failed to launch: \(error.localizedDescription)")
            state = .error("Failed to launch: \(error.localizedDescription)")
            return
        }

        self.process = proc
        self.state = .starting

        readinessTask?.cancel()
        readinessTask = Task { [weak self] in
            guard let self else { return }
            let ready = await self.waitForReady(baseURL: baseURL, apiKey: trimmedKey)
            guard !Task.isCancelled else { return }
            if ready, self.process === proc, proc.isRunning {
                self.state = .running
                if let onReady {
                    await onReady()
                }
            } else if self.process === proc {
                self.stop()
                AppLogger.error("ProxyServerManager: server failed to become ready")
                self.state = .error("Server failed to become ready")
            }
        }
    }

    func stop() {
        guard let proc = detachRunningProcess() else { return }
        proc.terminate()

        // Wait off the main actor so UI never freezes, giving mlx-lazy-proxy.py
        // enough time (4.5s > proxy's 2.0s child shutdown) to terminate mlx_lm.server cleanly.
        let pid = proc.processIdentifier
        Task.detached(priority: .utility) {
            let deadline = Date().addingTimeInterval(4.5)
            while proc.isRunning && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(60))
            }
            if proc.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    func stopSynchronously(timeout: TimeInterval = 4.0) {
        guard let proc = detachRunningProcess() else { return }
        proc.terminate()

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
    }

    private func detachRunningProcess() -> Process? {
        readinessTask?.cancel()
        readinessTask = nil

        guard let proc = process else {
            state = .stopped
            return nil
        }
        process = nil
        state = .stopped
        return proc.isRunning ? proc : nil
    }

    private func waitForReady(baseURL: String, apiKey: String) async -> Bool {
        guard let url = URL(string: "\(baseURL)/v1/models") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        if !apiKey.isEmpty {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        for _ in 0..<25 {
            if Task.isCancelled { return false }
            do {
                let (_, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    return true
                }
            } catch {
                // Retry until proxy starts listening.
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func resolveScriptPath() -> String? {
        let fm = FileManager.default
        if let saved = UserDefaults.standard.string(forKey: "maakloei.proxyScriptPath"),
           fm.fileExists(atPath: saved) {
            return saved
        }

        var candidates: [URL] = []

        // Relative to current working directory
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("mlx-lazy-proxy.py"))
        candidates.append(cwd.deletingLastPathComponent().appendingPathComponent("mlx-lazy-proxy.py"))

        // Walk up from app bundle (e.g. gui/.build/... or gui/Maakloei.app)
        var dir = Bundle.main.bundleURL
        for _ in 0..<6 {
            candidates.append(dir.appendingPathComponent("mlx-lazy-proxy.py"))
            dir.deleteLastPathComponent()
        }

        // Source tree root fallback (gui/Sources/MaakloeiGUI/ProxyServerManager.swift -> repo root)
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        candidates.append(sourceRoot.appendingPathComponent("mlx-lazy-proxy.py"))

        for url in candidates {
            if fm.fileExists(atPath: url.path) {
                return url.path
            }
        }
        return nil
    }
}
