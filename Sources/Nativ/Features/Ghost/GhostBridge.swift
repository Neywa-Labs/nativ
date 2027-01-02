import Foundation
import NativServerKit

/// The phone side of the extension: Ghost's MCP server, spoken to over stdio.
protocol GhostBridging: Sendable {
    func start() async throws -> [MCPToolInfo]
    func call(_ tool: String, argumentsJSON: String) async throws -> String
    func stop() async
}

enum GhostBridgeError: LocalizedError {
    case runnerMissing

    var errorDescription: String? {
        "Ghost needs uv to run. Install it from astral.sh/uv, then try again."
    }
}

/// Finds command line tools the way the person's shell would.
enum GhostTools {
    static func environment() async -> [String: String] {
        let searchPath = await Task.detached(priority: .utility) {
            ShellEnvironment.resolveFromLoginShell(names: ["PATH"])["PATH"]
        }.value
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [
            searchPath ?? "", environment["PATH"] ?? "",
            "\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
        ].joined(separator: ":")
        return environment
    }

    static func find(_ name: String, in environment: [String: String]) -> URL? {
        (environment["PATH"] ?? "").split(separator: ":").lazy
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

actor GhostMCPBridge: GhostBridging {
    static let package = "ghost-in-the-droid==1.6.0"

    private var client: MCPClient?
    private let queue = GhostSerialQueue()

    func start() async throws -> [MCPToolInfo] {
        await stop()
        let environment = await GhostTools.environment()
        guard let uvx = GhostTools.find("uvx", in: environment) else {
            throw GhostBridgeError.runnerMissing
        }
        let client = MCPClient(
            executableURL: uvx,
            arguments: ["--from", Self.package, "android-agent-mcp"],
            environment: environment
        )
        self.client = client
        // The first run downloads the package, so allow more than the usual minute.
        return try await client.connectAndListTools(timeout: 300)
    }

    func call(_ tool: String, argumentsJSON: String) async throws -> String {
        guard let client else { throw MCPClientError.notConnected }
        let timeout: TimeInterval = tool == "screenshot" ? 20 : 120
        let result = try await queue.run {
            try await client.callTool(name: tool, argumentsJSON: argumentsJSON, timeout: timeout)
        }
        return try GhostToolset.outcome(of: result)
    }

    func stop() async {
        await client?.disconnect()
        client = nil
    }
}
