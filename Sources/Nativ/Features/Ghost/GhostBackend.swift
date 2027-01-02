import Foundation

/// Ghost's own backend (skills, scheduler, explorer), run as a private child of Nativ.
protocol GhostBackendServing: Sendable {
    func start(llmBaseURL: URL, llmAPIKey: String?) async throws
    func request(_ method: String, _ path: String, body: Data?) async throws -> Data
    func stop() async
}

enum GhostBackendError: LocalizedError {
    case notRunning
    case launcherMissing
    case setupFailed(String)
    case server(Int, String)

    var errorDescription: String? {
        switch self {
        case .notRunning: "Ghost is not running."
        case .launcherMissing: "Part of Ghost is missing from this build."
        case .setupFailed(let message): "Ghost could not be set up. \(message)"
        case .server(let status, let message): message.isEmpty ? "Ghost returned an error (HTTP \(status))." : message
        }
    }
}

actor GhostBackend: GhostBackendServing {
    private let directory: URL
    private var process: Process?
    private var input: Pipe?
    private var baseURL: URL?
    private var token = ""
    private var starting: Task<Void, Error>?

    /// Everything Ghost writes (its environment, skills, database and logs) stays under `directory`.
    init(directory: URL = GhostBackend.defaultDirectory) {
        self.directory = directory
    }

    static var defaultDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Nativ/Ghost", directoryHint: .isDirectory)
    }

    /// Where Ghost keeps the screen maps it makes.
    static var explorationDirectory: URL {
        defaultDirectory.appending(path: "venv/lib/python3.10/site-packages/data/app_explorer")
    }

    func start(llmBaseURL: URL, llmAPIKey: String?) async throws {
        if let starting { return try await starting.value }
        if process?.isRunning == true { return }
        let task = Task { try await launch(llmBaseURL: llmBaseURL, llmAPIKey: llmAPIKey) }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func launch(llmBaseURL: URL, llmAPIKey: String?) async throws {
        guard let launcher = Bundle.main.url(forResource: "ghost_backend", withExtension: "py") else {
            throw GhostBackendError.launcherMissing
        }
        var environment = await GhostTools.environment()
        guard let uv = GhostTools.find("uv", in: environment) else { throw GhostBridgeError.runnerMissing }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let venv = directory.appending(path: "venv", directoryHint: .isDirectory)
        let python = venv.appending(path: "bin/python")
        let marker = venv.appending(path: ".installed-\(GhostMCPBridge.package)")
        if !FileManager.default.fileExists(atPath: marker.path) {
            try await run(uv, ["venv", "--allow-existing", "--python", "3.10", venv.path], environment: environment)
            try await run(uv, ["pip", "install", "--python", python.path, GhostMCPBridge.package], environment: environment)
            try Data().write(to: marker)
        }
        try Task.checkCancellation()

        token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        environment["NATIV_GHOST_TOKEN"] = token
        environment["DB_PATH"] = directory.appending(path: "ghost.db").path
        // Any model call Ghost makes goes to Nativ's server, never to a cloud provider.
        environment["DEFAULT_PROVIDER"] = "vllm"
        environment["GITD_VLLM_BASE_URL"] = llmBaseURL.appending(path: "v1").absoluteString
        environment["GITD_VLLM_API_KEY"] = llmAPIKey.flatMap { $0.isEmpty ? nil : $0 } ?? "EMPTY"

        let log = directory.appending(path: "backend.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = python
        process.arguments = [launcher.path]
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = try FileHandle(forWritingTo: log)
        try process.run()
        self.process = process
        self.input = input

        // The launcher prints one line with its port; end of file means it gave up.
        var port: Int?
        for try await line in output.fileHandleForReading.bytes.lines {
            if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                port = object["port"] as? Int
            }
            if port != nil { break }
        }
        guard let port, let url = URL(string: "http://127.0.0.1:\(port)") else {
            await stop()
            throw GhostBackendError.setupFailed("See \(log.path).")
        }
        baseURL = url
        for _ in 0..<120 {
            try Task.checkCancellation()
            if (try? await request("GET", "/api/health", body: nil)) != nil { return }
            try await Task.sleep(for: .milliseconds(250))
        }
        await stop()
        throw GhostBackendError.setupFailed("It did not answer. See \(log.path).")
    }

    private func run(_ executable: URL, _ arguments: [String], environment: [String: String]) async throws {
        let process = Process()
        let errors = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let message = await Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }.value
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GhostBackendError.setupFailed(String(decoding: message.suffix(300), as: UTF8.self))
        }
    }

    func request(_ method: String, _ path: String, body: Data?) async throws -> Data {
        guard let baseURL, let url = URL(string: path, relativeTo: baseURL) else { throw GhostBackendError.notRunning }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
            throw GhostBackendError.server(status, detail ?? "")
        }
        return data
    }

    /// Closing stdin tells the launcher to end itself and every job it started.
    func stop() async {
        starting?.cancel()
        baseURL = nil
        try? input?.fileHandleForWriting.close()
        input = nil
        guard let process else { return }
        self.process = nil
        for _ in 0..<80 where process.isRunning {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if process.isRunning { process.terminate() }
    }
}
