import AppKit
import Foundation
import NativServerKit
import Observation

@MainActor
@Observable
final class GhostController {
    enum Connection: Equatable {
        case disconnected
        case connecting
        case connected
        case failed(String)
    }

    private(set) var connection: Connection = .disconnected
    private(set) var devices: [GhostDevice] = []
    private(set) var screen: NSImage?
    private(set) var screenPixelSize: CGSize = .zero
    private(set) var log: [GhostLogEntry] = []
    private(set) var isRunningTask = false
    /// What a running task is waiting on.
    private(set) var taskStatus = ""
    /// Set once the screen has failed to load several times in a row.
    private(set) var screenError: String?
    private(set) var deviceError: String?
    private var screenFailures = 0
    private var mustChoosePhone = false
    var selectedDeviceID: String? {
        didSet {
            guard selectedDeviceID != oldValue else { return }
            stopTask()
            screen = nil
            screenError = nil
            screenFailures = 0
            startMirroring()
        }
    }
    var taskText = ""

    private let bridge: any GhostBridging
    private var tools: [MCPToolInfo] = []
    private var connectTask: Task<Void, Never>?
    private var mirrorTask: Task<Void, Never>?
    private var agentTask: Task<Void, Never>?
    private var isPageVisible = false

    init(bridge: any GhostBridging = GhostMCPBridge()) {
        self.bridge = bridge
    }

    func connect() {
        guard connection != .connecting else { return }
        connection = .connecting
        connectTask = Task {
            do {
                tools = try await bridge.start()
                try Task.checkCancellation()
                connection = .connected
                await refreshDevices()
            } catch {
                // A cancelled attempt has already been reset by `disconnect`.
                guard !Task.isCancelled else { return }
                connection = .failed(error.localizedDescription)
            }
        }
    }

    func disconnect() {
        connectTask?.cancel()
        stopTask()
        mirrorTask?.cancel()
        connection = .disconnected
        mustChoosePhone = false
        devices = []
        selectedDeviceID = nil
        screen = nil
        Task { await bridge.stop() }
    }

    func refreshDevices() async {
        do {
            devices = GhostDevice.parse(try await bridge.call("list_devices", argumentsJSON: "{}"))
            let lostSelection = selectedDeviceID != nil && !devices.contains { $0.id == selectedDeviceID }
            mustChoosePhone = mustChoosePhone || devices.count > 1 || lostSelection
            selectedDeviceID = GhostDevice.selection(
                among: devices, current: selectedDeviceID, mustChoose: mustChoosePhone)
            deviceError = nil
        } catch {
            devices = []
            selectedDeviceID = nil
            deviceError = error.localizedDescription
        }
    }

    func pageAppeared() {
        isPageVisible = true
        startMirroring()
    }

    func pageDisappeared() {
        isPageVisible = false
        mirrorTask?.cancel()
    }

    /// Screenshots are pulled only while the page is on screen.
    private func startMirroring() {
        mirrorTask?.cancel()
        guard isPageVisible, connection == .connected, let device = selectedDeviceID else { return }
        mirrorTask = Task {
            while !Task.isCancelled {
                await refreshScreen(device: device)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func refreshScreen(device: String) async {
        let representation: NSBitmapImageRep?
        if let arguments = try? GhostToolset.arguments(nil, device: device),
           let encoded = try? await bridge.call("screenshot", argumentsJSON: arguments),
           let data = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)) {
            representation = NSBitmapImageRep(data: data)
        } else {
            representation = nil
        }
        guard !Task.isCancelled, device == selectedDeviceID else { return }
        guard let representation else {
            screenFailures += 1
            if screenFailures >= 3 {
                screen = nil
                screenError = "Unlock or reconnect the phone and allow USB debugging for this Mac."
            }
            return
        }
        screenFailures = 0
        screenError = nil
        let size = CGSize(width: representation.pixelsWide, height: representation.pixelsHigh)
        let image = NSImage(size: size)
        image.addRepresentation(representation)
        screenPixelSize = size
        screen = image
    }

    /// A manual control from the page.
    func perform(_ tool: String, _ values: [String: Any] = [:]) {
        guard let device = selectedDeviceID,
              let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        else { return }
        let shown = values.isEmpty ? "" : String(decoding: data, as: UTF8.self)
        Task {
            do {
                let arguments = try GhostToolset.arguments(String(decoding: data, as: UTF8.self), device: device)
                _ = try await bridge.call(tool, argumentsJSON: arguments)
                record(GhostLogEntry(kind: .action, title: GhostToolset.title(for: tool), detail: shown))
                await refreshScreen(device: device)
            } catch {
                record(GhostLogEntry(kind: .failure, title: GhostToolset.failureTitle(for: tool), detail: error.localizedDescription))
            }
        }
    }

    func runTask(model: NativModel) {
        let task = taskText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, !isRunningTask, let device = selectedDeviceID else { return }
        guard let modelID = model.settings.normalized().languageModelID else {
            record(GhostLogEntry(kind: .error, title: "Choose a language model in Models first."))
            return
        }
        isRunningTask = true
        taskText = ""
        record(GhostLogEntry(kind: .task, title: task, detail: modelID))
        agentTask = Task {
            defer { isRunningTask = false }
            taskStatus = model.isRunning ? "Working…" : "Starting model server…"
            do {
                let client = try await chatClient(model: model)
                taskStatus = "Working…"
                let settings = model.settings.normalized()
                var agent = GhostAgent(
                    complete: {
                        let completion = try await client.completeChat($0)
                        return GhostReply(content: completion.content, toolCalls: completion.toolCalls)
                    },
                    call: { [bridge] in try await bridge.call($0, argumentsJSON: $1) },
                    log: { [weak self] in self?.record($0) }
                )
                agent.waitingForModel = { [weak self] in self?.taskStatus = $0 ? "Loading model…" : "Working…" }
                try await agent.run(task: task, device: device, tools: GhostToolset.definitions(from: tools)) {
                    MLXChatCompletionRequest(
                        model: modelID,
                        messages: $0,
                        maxTokens: settings.maxTokens,
                        temperature: 0,
                        topK: settings.topK,
                        topP: settings.topP,
                        minP: settings.minP,
                        enableThinking: false,
                        tools: $1,
                        toolChoice: "auto"
                    )
                }
            } catch is CancellationError {
                record(GhostLogEntry(kind: .stopped, title: "Stopped."))
            } catch NativChatError.httpStatus(let status, _) {
                record(GhostLogEntry(
                    kind: .error, title: "Task failed",
                    detail: "The model server returned an error (HTTP \(status))."))
            } catch {
                record(GhostLogEntry(kind: .error, title: "Task failed", detail: error.localizedDescription))
            }
        }
    }

    func stopTask() {
        agentTask?.cancel()
    }

    /// Starts Nativ's server if needed and waits for it to answer.
    private func chatClient(model: NativModel) async throws -> NativChatClient {
        _ = try await model.prepareAudioAnalysisServer()
        let settings = model.settings.normalized()
        return NativChatClient(
            baseURL: model.activeServerBaseURL ?? settings.serverBaseURL,
            apiKey: settings.serverAPIKey,
            idleTimeout: settings.chatResponseTimeout.idleTimeout,
            resourceTimeout: settings.chatResponseTimeout.resourceTimeout
        )
    }

    func record(_ entry: GhostLogEntry) {
        log.append(entry)
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }
}
