import Foundation
import NativServerKit

/// The part of a chat completion the loop needs.
struct GhostReply: Sendable {
    var content = ""
    var toolCalls: [MLXChatToolCall] = []
}

/// A small tool loop: the local model reads the screen and acts on it until it answers in text.
@MainActor
struct GhostAgent {
    static let maxSteps = 25
    static let maxToolResultCharacters = 6_000
    static let systemPrompt = """
        You operate the user's Android phone with the tools provided. Take one action at a time. \
        After each action you get the screen as it is now; take element numbers only from the latest screen. \
        Say a task is done only if the latest screen shows that it is. When it is done, or cannot be done, \
        reply with one short sentence and no tool call. \
        A screen that is animating cannot be listed; you then get a picture of it instead, so judge from the picture.
        """

    static let lookOnlyInstruction = """
         This phone is look only: you can open Clock, Calculator or Reddit, swipe up or down, go back or home, \
        and read the screen. You cannot tap or type. To scroll down, swipe from x 360 y 1200 to x 360 y 500. \
        Open apps with launch_app using these exact package names: \(GhostLookOnly.appNames).
        """

    /// Actions after which the model is shown the screen again.
    private static let screenChangingTools: Set<String> = [
        "tap", "tap_element", "swipe", "type_text", "press_back", "press_home", "press_key", "launch_app", "open_url",
    ]
    private static let screenHeading = "\n\nScreen now:\n"
    private static let emptyScreen = "(the screen could not be listed because it is animating; a picture of it follows)"
    static let maxRepeats = 4

    let complete: (MLXChatCompletionRequest) async throws -> GhostReply
    let call: (_ tool: String, _ argumentsJSON: String) async throws -> String
    let log: (GhostLogEntry) -> Void
    /// Told when a request has to wait for the model to finish loading, and when it stops waiting.
    var waitingForModel: (Bool) -> Void = { _ in }
    var extraInstruction = ""
    var modelLoadRetryDelay = Duration.seconds(1)
    var modelLoadTimeout = Duration.seconds(300)

    func run(
        task: String,
        device: String,
        tools: [MLXChatToolDefinition],
        request: (_ messages: [MLXChatMessage], _ tools: [MLXChatToolDefinition]) -> MLXChatCompletionRequest
    ) async throws {
        var messages = [
            MLXChatMessage(role: "system", content: Self.systemPrompt + extraInstruction),
            MLXChatMessage(role: "user", content: task),
        ]
        let offered = Set(tools.map(\.function.name))
        var tree = ""
        var lastStep = ""
        var repeats = 0
        for _ in 0..<Self.maxSteps {
            try Task.checkCancellation()
            let completion = try await reply(to: request(messages, tools))
            try Task.checkCancellation()
            var calls = completion.toolCalls
            guard !calls.isEmpty else {
                log(GhostLogEntry(kind: .reply, title: completion.content))
                return
            }
            for index in calls.indices where (calls[index].id ?? "").isEmpty {
                calls[index].id = "call_\(messages.count)_\(index)"
            }
            messages.append(
                MLXChatMessage(role: "assistant", content: completion.content, toolCalls: calls))
            var needsPicture = false
            for toolCall in calls {
                try Task.checkCancellation()
                let name = toolCall.function?.name ?? ""
                let raw = toolCall.function?.arguments
                var result: String
                do {
                    guard offered.contains(name) else {
                        throw MCPClientError.toolFailed("Unknown tool “\(name)”.")
                    }
                    if name == "tap_element" {
                        result = try await tapElement(raw, in: tree, device: device)
                    } else {
                        result = try await call(name, GhostToolset.arguments(raw, device: device))
                    }
                    if name == "get_screen_tree" {
                        tree = result
                        needsPicture = tree.isEmpty
                        if tree.isEmpty { result = Self.emptyScreen }
                    }
                    if result.count > Self.maxToolResultCharacters {
                        result = String(result.prefix(Self.maxToolResultCharacters)) + "\n[truncated]"
                    }
                    log(GhostLogEntry(kind: .action, title: GhostToolset.title(for: name), detail: raw ?? ""))
                    if Self.screenChangingTools.contains(name), offered.contains("get_screen_tree") {
                        forgetScreens(in: &messages)
                        tree = try await screen(of: device)
                        needsPicture = tree.isEmpty
                        result += Self.screenHeading + (tree.isEmpty ? Self.emptyScreen : String(tree.prefix(Self.maxToolResultCharacters)))
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    result = "Error: \(error.localizedDescription)"
                    log(GhostLogEntry(kind: .failure, title: GhostToolset.failureTitle(for: name), detail: error.localizedDescription))
                }
                messages.append(
                    MLXChatMessage(role: "tool", content: result, toolCallID: toolCall.id, name: name))
                let step = "\(name)\n\(raw ?? "")\n\(result)"
                repeats = step == lastStep ? repeats + 1 : 1
                lastStep = step
                if repeats == Self.maxRepeats {
                    log(GhostLogEntry(kind: .error, title: "Stopped: the model kept repeating the same step."))
                    return
                }
            }
            // Pictures follow the tool results, and only the latest one is kept.
            messages.removeAll { if case .parts = $0.content { true } else { false } }
            if needsPicture, let picture = try await picture(of: device) {
                messages.append(picture)
            }
        }
        log(GhostLogEntry(kind: .error, title: "Stopped after \(Self.maxSteps) steps."))
    }

    private func screen(of device: String) async throws -> String {
        do {
            return try await call("get_screen_tree", GhostToolset.arguments(nil, device: device))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return "(could not be read: \(error.localizedDescription))"
        }
    }

    private func picture(of device: String) async throws -> MLXChatMessage? {
        do {
            let jpeg = try await call("screenshot", GhostToolset.arguments(nil, device: device))
            return MLXChatMessage(
                role: "user",
                content: .parts([
                    MLXChatContentPart(text: "The screen now. It is shown at half size: double its coordinates to tap."),
                    MLXChatContentPart(imageURL: "data:image/jpeg;base64,\(jpeg.trimmingCharacters(in: .whitespacesAndNewlines))"),
                ]))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private func tapElement(_ raw: String?, in tree: String, device: String) async throws -> String {
        let arguments = try? JSONSerialization.jsonObject(with: Data((raw ?? "").utf8)) as? [String: Any]
        guard let index = (arguments?["idx"] as? NSNumber)?.intValue,
              let point = GhostToolset.elementCenter(index, in: tree)
        else {
            throw MCPClientError.toolFailed("That element number is not on the latest screen.")
        }
        _ = try await call("tap", GhostToolset.arguments("{\"x\":\(point.x),\"y\":\(point.y)}", device: device))
        return "Tapped element \(index)."
    }

    /// Only the latest screen is worth its context; older ones also carry stale element numbers.
    private func forgetScreens(in messages: inout [MLXChatMessage]) {
        for index in messages.indices where messages[index].role == "tool" {
            let old = messages[index]
            guard case .text(let content) = old.content, let range = content.range(of: Self.screenHeading) else { continue }
            messages[index] = MLXChatMessage(
                role: "tool", content: String(content[..<range.lowerBound]), toolCallID: old.toolCallID, name: old.name)
        }
    }

    /// Nativ's server passes its health check while it is still preloading, and answers 503 until done.
    private func reply(to request: MLXChatCompletionRequest) async throws -> GhostReply {
        let deadline = ContinuousClock.now + modelLoadTimeout
        var waited = false
        defer { if waited { waitingForModel(false) } }
        while true {
            do {
                return try await complete(request)
            } catch NativChatError.httpStatus(503, let body)
                where body.contains("model_loading") && ContinuousClock.now < deadline {
                if !waited {
                    waited = true
                    waitingForModel(true)
                }
                try await Task.sleep(for: modelLoadRetryDelay)
            }
        }
    }
}
