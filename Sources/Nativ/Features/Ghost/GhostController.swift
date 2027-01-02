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
    private(set) var allDevices: [GhostDevice] = []
    /// The devices of the chosen mode. Control never crosses from one mode to the other by itself.
    var devices: [GhostDevice] { allDevices.filter { $0.mode == mode } }
    private(set) var mode = GhostDeviceMode.phone
    private(set) var isStartingEmulator = false
    private(set) var isEmulatorRunning = false
    private(set) var emulatorError: String?
    private let emulator: any GhostEmulating
    private var emulatorTask: Task<Void, Never>?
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
    let library: GhostLibrary
    /// The last finished task, if Ghost can replay it.
    private(set) var recording: [GhostStep] = []
    private(set) var isRecordingSaved = false
    private var recordedOn: GhostDevice?
    private var steps: [GhostStep] = []
    private var isReplayable = true
    private var nativModel: NativModel?

    private let bridge: any GhostBridging
    /// A real phone can only be looked at and moved around in.
    var isRestricted: Bool { mode == .phone }
    private var tools: [MCPToolInfo] = []
    private var connectTask: Task<Void, Never>?
    private var mirrorTask: Task<Void, Never>?
    private var agentTask: Task<Void, Never>?
    private var isPageVisible = false

    init(
        bridge: any GhostBridging = GhostMCPBridge(), library: GhostLibrary? = nil,
        emulator: any GhostEmulating = GhostEmulator()
    ) {
        self.emulator = emulator
        self.bridge = GhostGuardedBridge(base: bridge)
        self.library = library ?? GhostLibrary()
    }

    /// Ghost's backend runs for as long as the phone is connected.
    func startLibrary() {
        guard let nativModel, connection == .connected else { return }
        let settings = nativModel.settings.normalized()
        library.start(
            llmBaseURL: nativModel.activeServerBaseURL ?? settings.serverBaseURL,
            llmAPIKey: settings.serverAPIKey)
    }

    func searchApps(_ query: String) async -> [GhostApp] {
        guard let device = selectedDeviceID,
              let data = try? JSONSerialization.data(withJSONObject: ["query": query]),
              let arguments = try? GhostToolset.arguments(String(decoding: data, as: UTF8.self), device: device),
              let listing = try? await bridge.call("search_apps", argumentsJSON: arguments)
        else { return [] }
        return GhostApp.parse(listing)
    }

    func connect() {
        guard connection != .connecting else { return }
        connection = .connecting
        connectTask = Task {
            do {
                tools = try await bridge.start()
                try Task.checkCancellation()
                connection = .connected
                startLibrary()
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
        library.stop()
        recording = []
        mustChoosePhone = false
        mode = .phone
        Task { await library.show(.phone) }
        allDevices = []
        stopEmulator()
        selectedDeviceID = nil
        screen = nil
        Task { await bridge.stop() }
    }

    func refreshDevices() async {
        do {
            allDevices = GhostDevice.parse(try await bridge.call("list_devices", argumentsJSON: "{}"))
            isEmulatorRunning = allDevices.contains { $0.id == GhostEmulator.serial }
            let lostSelection = selectedDeviceID != nil && !devices.contains { $0.id == selectedDeviceID }
            mustChoosePhone = mustChoosePhone || devices.count > 1 || lostSelection
            selectedDeviceID = GhostDevice.selection(
                among: devices, current: selectedDeviceID, mustChoose: mustChoosePhone)
            deviceError = nil
        } catch {
            allDevices = []
            selectedDeviceID = nil
            deviceError = error.localizedDescription
        }
    }

    func select(mode newMode: GhostDeviceMode) {
        guard newMode != mode, !isRunningTask else { return }
        mode = newMode
        Task { await library.show(newMode) }
        mustChoosePhone = devices.count > 1
        selectedDeviceID = GhostDevice.selection(among: devices, current: nil, mustChoose: mustChoosePhone)
    }

    func startEmulator() {
        guard !isStartingEmulator else { return }
        isStartingEmulator = true
        emulatorError = nil
        emulatorTask = Task {
            do {
                let serial = try await emulator.start()
                try Task.checkCancellation()
                await refreshDevices()
                if mode == .emulator { selectedDeviceID = serial }
            } catch {
                // A cancelled start has already been reset by `stopEmulator`.
                guard !Task.isCancelled else { return }
                emulatorError = error.localizedDescription
            }
            isStartingEmulator = false
        }
    }

    func stopEmulator() {
        emulatorTask?.cancel()
        isStartingEmulator = false
        emulatorError = nil
        isEmulatorRunning = false
        if selectedDeviceID == GhostEmulator.serial { selectedDeviceID = nil }
        allDevices.removeAll { $0.id == GhostEmulator.serial }
        Task { await emulator.stop() }
    }

    func pageAppeared(model: NativModel) {
        nativModel = model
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
        recording = []
        isRecordingSaved = false
        recordedOn = allDevices.first { $0.id == device }
        steps = []
        isReplayable = true
        let restricted = !GhostLookOnly.isEmulator(device)
        let offered = restricted ? tools.filter { GhostLookOnly.tools.contains($0.name) } : tools
        record(GhostLogEntry(kind: .task, title: task, detail: modelID))
        agentTask = Task {
            defer { isRunningTask = false }
            if let refusal = await library.claim(device) {
                record(GhostLogEntry(kind: .error, title: "Task not started", detail: refusal))
                return
            }
            defer { Task { await library.release(device) } }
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
                    call: { [bridge, weak self] in
                        let result = try await bridge.call($0, argumentsJSON: $1)
                        await self?.remember($0, argumentsJSON: $1)
                        return result
                    },
                    log: { [weak self] in self?.record($0) }
                )
                if restricted { agent.extraInstruction = GhostAgent.lookOnlyInstruction }
                agent.waitingForModel = { [weak self] in self?.taskStatus = $0 ? "Loading model…" : "Working…" }
                try await agent.run(task: task, device: device, tools: GhostToolset.definitions(from: offered)) {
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
                // Only a run that ended with an answer is worth replaying.
                if isReplayable, !restricted, log.last?.kind == .reply { recording = steps }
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

    func saveRecording(named name: String) async {
        guard let recordedOn else { return }
        let origin = GhostSkill.origin(mode: recordedOn.mode, deviceName: recordedOn.name)
        if await library.saveSkill(named: name, steps: recording, origin: origin) { isRecordingSaved = true }
    }

    /// What a device is called in a sentence.
    func deviceLabel(_ serial: String) -> String {
        if serial.hasPrefix("emulator-") { return "Emulator" }
        return allDevices.first { $0.id == serial }?.name ?? "your phone"
    }

    private func remember(_ tool: String, argumentsJSON: String) {
        do {
            if let step = try GhostStep.recording(tool, argumentsJSON: argumentsJSON) { steps.append(step) }
        } catch {
            isReplayable = false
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
