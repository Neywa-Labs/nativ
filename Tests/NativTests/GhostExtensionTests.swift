import Foundation
import NativExtensionSDK
import NativServerKit
import XCTest

final class GhostExtensionTests: XCTestCase {
    func testParsesDeviceListing() {
        let listing = "Device ids (pass only the id):\nabc123  model=Pixel 7\nemulator-5554  model=unknown\n"
        XCTAssertEqual(
            GhostDevice.parse(listing),
            [GhostDevice(id: "abc123", name: "Pixel 7"), GhostDevice(id: "emulator-5554", name: "Android phone")])
        XCTAssertEqual(GhostDevice.parse("No devices connected."), [])
    }

    func testMapsViewPointsToDevicePixels() {
        // A 540x1200 screenshot fitted into 540x600 is drawn 270 wide, centred.
        let view = CGSize(width: 540, height: 600)
        let image = CGSize(width: 540, height: 1200)
        XCTAssertEqual(
            GhostGeometry.devicePoint(for: CGPoint(x: 270, y: 300), in: view, image: image),
            CGPoint(x: 540, y: 1200))
        XCTAssertNil(GhostGeometry.devicePoint(for: CGPoint(x: 10, y: 300), in: view, image: image))
    }

    func testModelToolsHideTheDeviceArgument() throws {
        let tool = MCPToolInfo(
            name: "tap",
            description: "Tap.\nMore detail.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object(["device": .object([:]), "x": .object([:])]),
                "required": .array([.string("device"), .string("x")]),
            ]))
        let unrelated = MCPToolInfo(name: "create_skill", description: "", parameters: .object([:]))
        let definitions = GhostToolset.definitions(from: [tool, unrelated])
        XCTAssertEqual(definitions.map(\.function.name), ["tap"])
        XCTAssertEqual(definitions.first?.function.description, "Tap.")
        XCTAssertEqual(
            definitions.first?.function.parameters,
            .object([
                "type": .string("object"),
                "properties": .object(["x": .object([:])]),
                "required": .array([.string("x")]),
            ]))
    }

    func testSelectedDeviceOverridesModelArgument() throws {
        XCTAssertEqual(
            try GhostToolset.arguments(#"{"x":1,"device":"other"}"#, device: "abc"),
            #"{"device":"abc","x":1}"#)
        XCTAssertThrowsError(try GhostToolset.arguments("[1]", device: "abc"))
    }

    @MainActor
    func testAgentRunsToolsThenReplies() async throws {
        var replies = [
            GhostReply(toolCalls: [MLXChatToolCall(id: "", function: .init(name: "tap", arguments: #"{"x":1}"#))]),
            GhostReply(toolCalls: [MLXChatToolCall(id: "b", function: .init(name: "rm_rf", arguments: "{}"))]),
            GhostReply(content: "Done."),
        ]
        var called: [String] = []
        var entries: [GhostLogEntry] = []
        var lastMessages: [MLXChatMessage] = []
        let agent = GhostAgent(
            complete: { request in
                lastMessages = request.messages
                return replies.removeFirst()
            },
            call: { name, arguments in
                called.append("\(name) \(arguments)")
                return "ok"
            },
            log: { entries.append($0) })
        let tools = [MLXChatToolDefinition(function: .init(name: "tap", description: "", parameters: .object([:])))]
        try await agent.run(task: "t", device: "abc", tools: tools) {
            MLXChatCompletionRequest(
                model: "m", messages: $0, maxTokens: 10, temperature: 0, topK: 0, topP: 1, minP: 0, tools: $1)
        }
        XCTAssertEqual(called, [#"tap {"device":"abc","x":1}"#])
        XCTAssertEqual(entries.map(\.kind), [.action, .failure, .reply])
        XCTAssertEqual(lastMessages.map(\.role), ["system", "user", "assistant", "tool", "assistant", "tool"])
        XCTAssertEqual(lastMessages[3].toolCallID, lastMessages[2].toolCalls?.first?.id)
    }

    @MainActor
    func testFailedStepsSaySoAndTheStepLimitEndsTheTask() async throws {
        var entries: [GhostLogEntry] = []
        var turns = 0
        let agent = GhostAgent(
            complete: { _ in
                turns += 1
                return GhostReply(toolCalls: [MLXChatToolCall(id: "a", function: .init(name: "tap", arguments: "{\"x\":\(turns)}"))])
            },
            call: { _, _ in throw MCPClientError.toolFailed("Element 14 is out of range.") },
            log: { entries.append($0) })
        let tools = [MLXChatToolDefinition(function: .init(name: "tap", description: "", parameters: .object([:])))]
        try await agent.run(task: "t", device: "abc", tools: tools) {
            MLXChatCompletionRequest(
                model: "m", messages: $0, maxTokens: 10, temperature: 0, topK: 0, topP: 1, minP: 0, tools: $1)
        }
        XCTAssertEqual(entries.count, GhostAgent.maxSteps + 1)
        XCTAssertEqual(entries.first?.title, "Couldn’t tap")
        XCTAssertEqual(entries.first?.kind, .failure)
        XCTAssertEqual(entries.last?.kind, .error)
    }

    @MainActor
    func testWaitsWhileTheModelIsStillLoading() async throws {
        var attempts = 0
        var waiting: [Bool] = []
        var entries: [GhostLogEntry] = []
        var agent = GhostAgent(
            complete: { _ in
                attempts += 1
                if attempts < 3 {
                    throw NativChatError.httpStatus(503, #"{"detail":{"code":"model_loading"}}"#)
                }
                return GhostReply(content: "Done.")
            },
            call: { _, _ in "ok" },
            log: { entries.append($0) })
        agent.waitingForModel = { waiting.append($0) }
        agent.modelLoadRetryDelay = .milliseconds(1)
        try await agent.run(task: "t", device: "abc", tools: []) {
            MLXChatCompletionRequest(
                model: "m", messages: $0, maxTokens: 10, temperature: 0, topK: 0, topP: 1, minP: 0, tools: $1)
        }
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(waiting, [true, false])
        XCTAssertEqual(entries.map(\.kind), [.reply])
    }

    @MainActor
    func testActionsShowTheModelOnlyTheLatestScreen() async throws {
        var turns = 0
        var screens = 0
        var lastMessages: [MLXChatMessage] = []
        let agent = GhostAgent(
            complete: { request in
                turns += 1
                lastMessages = request.messages
                return turns < 3
                    ? GhostReply(toolCalls: [MLXChatToolCall(id: "c\(turns)", function: .init(name: "tap", arguments: "{}"))])
                    : GhostReply(content: "Done.")
            },
            call: { name, _ in
                guard name == "get_screen_tree" else { return "tapped" }
                screens += 1
                return "screen \(screens)"
            },
            log: { _ in })
        let tools = ["tap", "get_screen_tree"].map {
            MLXChatToolDefinition(function: .init(name: $0, description: "", parameters: .object([:])))
        }
        try await agent.run(task: "t", device: "abc", tools: tools) {
            MLXChatCompletionRequest(
                model: "m", messages: $0, maxTokens: 10, temperature: 0, topK: 0, topP: 1, minP: 0, tools: $1)
        }
        let results = lastMessages.filter { $0.role == "tool" }.compactMap { message -> String? in
            guard case .text(let text) = message.content else { return nil }
            return text
        }
        XCTAssertEqual(results, ["tapped", "tapped\n\nScreen now:\nscreen 2"])
    }

    func testFindsElementsByTheTreeNumbers() {
        let tree = #"""
        [1] TextView "Alarm" [45,529][150,582]
        [34] LinearLayout "Stopwatch" [clickable] [369,1397][552,1465]
          [35] TextView "Version [2,3]" [394,1434][527,1466]
        """#
        XCTAssertEqual(GhostToolset.elementCenter(34, in: tree)?.x, 460)
        XCTAssertEqual(GhostToolset.elementCenter(34, in: tree)?.y, 1431)
        XCTAssertEqual(GhostToolset.elementCenter(35, in: tree)?.y, 1450)
        XCTAssertNil(GhostToolset.elementCenter(3, in: tree))
    }

    @MainActor
    func testTapsTheElementTheModelSawAndStopsWhenStuck() async throws {
        var taps: [String] = []
        var entries: [GhostLogEntry] = []
        let agent = GhostAgent(
            complete: { request in
                let name = request.messages.contains { $0.role == "tool" } ? "tap_element" : "get_screen_tree"
                let arguments = name == "tap_element" ? #"{"idx":34}"# : "{}"
                return GhostReply(toolCalls: [MLXChatToolCall(id: "a", function: .init(name: name, arguments: arguments))])
            },
            call: { name, arguments in
                if name == "tap" { taps.append(arguments) }
                return name == "get_screen_tree" ? #"[34] View "Stopwatch" [369,1397][552,1465]"# : "ok"
            },
            log: { entries.append($0) })
        let tools = ["tap_element", "get_screen_tree", "tap"].map {
            MLXChatToolDefinition(function: .init(name: $0, description: "", parameters: .object([:])))
        }
        try await agent.run(task: "t", device: "abc", tools: tools) {
            MLXChatCompletionRequest(
                model: "m", messages: $0, maxTokens: 10, temperature: 0, topK: 0, topP: 1, minP: 0, tools: $1)
        }
        XCTAssertEqual(taps.first, #"{"device":"abc","x":460,"y":1431}"#)
        XCTAssertEqual(taps.count, GhostAgent.maxRepeats)
        XCTAssertEqual(entries.last?.kind, .error)
    }

    @MainActor
    func testSendsAPictureWhenTheScreenCannotBeListed() async throws {
        var turns = 0
        var seen: [[MLXChatMessage]] = []
        let agent = GhostAgent(
            complete: { request in
                turns += 1
                seen.append(request.messages)
                return turns < 3
                    ? GhostReply(toolCalls: [MLXChatToolCall(id: "c\(turns)", function: .init(name: "get_screen_tree", arguments: "{}"))])
                    : GhostReply(content: "Done.")
            },
            call: { name, _ in name == "screenshot" ? "QUJD" : "" },
            log: { _ in })
        let tools = [MLXChatToolDefinition(function: .init(name: "get_screen_tree", description: "", parameters: .object([:])))]
        try await agent.run(task: "t", device: "abc", tools: tools) {
            MLXChatCompletionRequest(
                model: "m", messages: $0, maxTokens: 10, temperature: 0, topK: 0, topP: 1, minP: 0, tools: $1)
        }
        XCTAssertEqual(seen[2].map(\.role), ["system", "user", "assistant", "tool", "assistant", "tool", "user"])
        guard case .parts(let parts) = seen[2].last?.content else { return XCTFail("no picture") }
        XCTAssertEqual(parts.last?.imageURL?.url, "data:image/jpeg;base64,QUJD")
    }

    func testQueueRunsOneOperationAtATime() async throws {
        let queue = GhostSerialQueue()
        let events = Events()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<5 {
                group.addTask {
                    try await queue.run {
                        await events.add("start")
                        try await Task.sleep(for: .milliseconds(5 * (5 - index)))
                        await events.add("end")
                    }
                }
            }
            try await group.waitForAll()
        }
        let seen = await events.all
        XCTAssertEqual(seen, Array(repeating: ["start", "end"], count: 5).flatMap { $0 })
    }

    private actor Events {
        private(set) var all: [String] = []
        func add(_ event: String) { all.append(event) }
    }

    func testDoesNotPickAmongSeveralPhones() {
        let one = [GhostDevice(id: "a", name: "A")]
        let two = one + [GhostDevice(id: "b", name: "B")]
        XCTAssertEqual(GhostDevice.selection(among: one, current: nil, mustChoose: false), "a")
        XCTAssertNil(GhostDevice.selection(among: two, current: nil, mustChoose: true))
        XCTAssertEqual(GhostDevice.selection(among: two, current: "b", mustChoose: true), "b")
        XCTAssertNil(GhostDevice.selection(among: one, current: "gone", mustChoose: true))
        XCTAssertNil(GhostDevice.selection(among: [], current: "a", mustChoose: false))
    }

    func testRecordsReplayableStepsOnly() throws {
        XCTAssertNil(try GhostStep.recording("get_screen_tree", argumentsJSON: "{}"))
        XCTAssertEqual(
            try GhostStep.recording("tap", argumentsJSON: #"{"x":3,"y":4,"device":"d"}"#),
            GhostStep(action: "tap", numbers: ["x": 3, "y": 4]))
        XCTAssertThrowsError(try GhostStep.recording("open_url", argumentsJSON: "{}"))
        let replay = GhostStep.replay(of: [GhostStep(action: "back")])
        XCTAssertEqual(replay.map(\.action), ["home", "wait", "back"])
    }

    func testSkillNamesCannotEscapeTheSkillsFolder() {
        XCTAssertEqual(GhostSkill.identifier(from: "../My Stop Watch!"), "my_stop_watch")
        XCTAssertEqual(GhostSkill.identifier(from: "../.."), "")
    }

    func testGhostErrorResultsAreFailures() throws {
        XCTAssertEqual(try GhostToolset.outcome(of: "Launched a.b"), "Launched a.b")
        XCTAssertThrowsError(try GhostToolset.outcome(of: "ERROR: package a.b is not installed."))
    }

    func testEmulatorsAndPhonesAreKeptApart() {
        XCTAssertEqual(GhostDevice(id: "emulator-5580", name: "sdk").mode, .emulator)
        XCTAssertEqual(GhostDevice(id: "R9XYZ", name: "A03s").mode, .phone)
    }

    func testPicksTheNewestSystemImageForThisProcessor() throws {
        let sdk = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sdk) }
        for image in ["android-9/default/arm64-v8a", "android-35/google_apis_playstore/arm64-v8a",
                      "android-35/google_apis/arm64-v8a", "android-36/google_apis/x86_64"] {
            let folder = sdk.appending(path: "system-images/\(image)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appending(path: "system.img"))
        }
        let best = GhostSystemImage.best(in: sdk, abi: "arm64-v8a")
        XCTAssertEqual(best?.path, "system-images/android-35/google_apis/arm64-v8a/")
        XCTAssertNil(GhostSystemImage.best(in: sdk.appending(path: "nothing"), abi: "arm64-v8a"))
    }

    /// The page's Cancel button relies on this: a server that never answers can be abandoned.
    func testCancellingInterruptsAServerThatNeverAnswers() async throws {
        let client = MCPClient(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["120"], environment: [:])
        let connect = Task { try await client.connectAndListTools(timeout: 60) }
        try await Task.sleep(for: .seconds(1))
        let cancelledAt = Date()
        connect.cancel()
        let result = await connect.result
        await client.disconnect()
        XCTAssertThrowsError(try result.get())
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 10)
    }
}

final class GhostManifestTests: XCTestCase {
    func testBundledManifestIsValidAndOptIn() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Extensions/Ghost/GhostManifest.json")
        let manifest = try JSONDecoder().decode(NativExtensionManifest.self, from: Data(contentsOf: url))
        XCTAssertNoThrow(try NativExtensionManifestValidator.validate(manifest, hostVersion: "0.4.8"))
        XCTAssertFalse(manifest.isEnabledByDefault)
        XCTAssertEqual(manifest.permissions, [.androidDevices, .namespacedStorage])
    }
}
