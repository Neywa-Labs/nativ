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

actor GhostMCPBridge: GhostBridging {
    static let package = "ghost-in-the-droid==1.6.0"

    private var client: MCPClient?
    private let queue = GhostSerialQueue()

    func start() async throws -> [MCPToolInfo] {
        await stop()
        let searchPath = await Task.detached(priority: .utility) {
            ShellEnvironment.resolveFromLoginShell(names: ["PATH"])["PATH"]
        }.value
        let inherited = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let directories = [searchPath ?? "", inherited].joined(separator: ":").split(separator: ":").map(String.init)
            + ["\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        guard let uvx = directories.lazy
            .map({ URL(fileURLWithPath: $0).appendingPathComponent("uvx") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) })
        else {
            throw GhostBridgeError.runnerMissing
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = directories.joined(separator: ":")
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
        return try await queue.run {
            try await client.callTool(name: tool, argumentsJSON: argumentsJSON, timeout: timeout)
        }
    }

    func stop() async {
        await client?.disconnect()
        client = nil
    }
}
