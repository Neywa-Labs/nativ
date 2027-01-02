import Foundation
import NativServerKit

enum GhostDeviceMode: String, CaseIterable, Identifiable, Sendable {
    case phone = "Real Phone"
    case emulator = "Emulator"

    var id: String { rawValue }
}

struct GhostDevice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String

    var isEmulator: Bool { id.hasPrefix("emulator-") }
    var mode: GhostDeviceMode { isEmulator ? .emulator : .phone }

    /// Parses the text returned by Ghost's `list_devices` tool: one `<id>  model=<name>` per line.
    /// The phone to control after a refresh. With several attached, the person has to choose:
    /// taking the first would drive a phone they never picked.
    /// `mustChoose` stays true once there has been a choice to make, so that losing the chosen phone
    /// never hands control to another one.
    static func selection(among devices: [GhostDevice], current: String?, mustChoose: Bool) -> String? {
        if devices.contains(where: { $0.id == current }) { return current }
        return !mustChoose && devices.count == 1 ? devices.first?.id : nil
    }

    static func parse(_ listing: String) -> [GhostDevice] {
        listing.split(whereSeparator: \.isNewline).compactMap { line in
            guard let range = line.range(of: "model=") else { return nil }
            guard let id = line[..<range.lowerBound].split(separator: " ").first else { return nil }
            let name = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
            if id.hasPrefix("emulator-") { return GhostDevice(id: String(id), name: "Emulator") }
            return GhostDevice(id: String(id), name: name.isEmpty || name == "unknown" ? "Android phone" : name)
        }
    }
}

enum GhostGeometry {
    /// Ghost screenshots are half the device resolution.
    static let screenshotScale: CGFloat = 2

    /// Maps a point in an aspect-fitted image view to device pixels; nil outside the image.
    static func devicePoint(for location: CGPoint, in view: CGSize, image: CGSize) -> CGPoint? {
        guard view.width > 0, view.height > 0, image.width > 0, image.height > 0 else { return nil }
        let scale = min(view.width / image.width, view.height / image.height)
        let drawn = CGSize(width: image.width * scale, height: image.height * scale)
        let x = location.x - (view.width - drawn.width) / 2
        let y = location.y - (view.height - drawn.height) / 2
        guard x >= 0, y >= 0, x <= drawn.width, y <= drawn.height else { return nil }
        return CGPoint(
            x: (x / scale * screenshotScale).rounded(),
            y: (y / scale * screenshotScale).rounded()
        )
    }
}

struct GhostLogEntry: Identifiable, Equatable, Sendable {
    /// `failure` is one step that did not work; `error` ended the task.
    enum Kind: Equatable, Sendable { case task, action, reply, stopped, failure, error }

    let id = UUID()
    let date = Date()
    let kind: Kind
    let title: String
    var detail: String = ""
}

enum GhostToolset {
    /// The lean subset of Ghost's tools offered to the model. Small local models
    /// degrade quickly with dozens of schemas in context.
    static let agentTools = [
        "get_screen_tree", "tap", "tap_element", "swipe", "type_text",
        "press_back", "press_home", "press_key", "launch_app", "search_apps",
        "open_url", "wait",
    ]

    /// What a tool call is called in the action log.
    static func title(for tool: String) -> String {
        switch tool {
        case "get_screen_tree": "Read the screen"
        case "tap", "tap_element": "Tapped"
        case "swipe": "Swiped"
        case "type_text": "Typed text"
        case "press_back": "Pressed Back"
        case "press_home": "Pressed Home"
        case "press_key": "Pressed a key"
        case "launch_app": "Opened an app"
        case "search_apps": "Searched apps"
        case "open_url": "Opened a link"
        case "wait": "Waited"
        default: tool
        }
    }

    static func failureTitle(for tool: String) -> String {
        switch tool {
        case "get_screen_tree": "Couldn’t read the screen"
        case "tap", "tap_element": "Couldn’t tap"
        case "swipe": "Couldn’t swipe"
        case "type_text": "Couldn’t type the text"
        case "press_back": "Couldn’t press Back"
        case "press_home": "Couldn’t press Home"
        case "press_key": "Couldn’t press the key"
        case "launch_app": "Couldn’t open the app"
        case "search_apps": "Couldn’t search apps"
        case "open_url": "Couldn’t open the link"
        default: "Couldn’t run \(tool)"
        }
    }

    /// Ghost reports a failed action as an ordinary result starting with `ERROR:`.
    static func outcome(of result: String) throws -> String {
        guard result.hasPrefix("ERROR:") else { return result }
        let text = result.prefix { !$0.isNewline }.dropFirst(6)
        throw MCPClientError.toolFailed(text.trimmingCharacters(in: .whitespaces))
    }

    /// Center, in device pixels, of the element listed as `[index]` in a `get_screen_tree` result.
    ///
    /// Ghost's own `tap_element` counts a different, filtered list from zero, so its numbers do not
    /// match the tree (ghost-in-the-droid 1.6.0). The extension resolves them itself.
    static func elementCenter(_ index: Int, in tree: String) -> (x: Int, y: Int)? {
        let prefix = "[\(index)] "
        for line in tree.split(separator: "\n") {
            guard line.drop(while: { $0 == " " }).hasPrefix(prefix),
                  let match = line.matches(of: /\[(\d+),(\d+)\]\[(\d+),(\d+)\]/).last,
                  let left = Int(match.1), let top = Int(match.2),
                  let right = Int(match.3), let bottom = Int(match.4),
                  right > left, bottom > top
            else { continue }
            return ((left + right) / 2, (top + bottom) / 2)
        }
        return nil
    }

    /// Tool definitions for the model, with the `device` argument removed: the extension supplies it.
    static func definitions(from tools: [MCPToolInfo]) -> [MLXChatToolDefinition] {
        agentTools.compactMap { name in
            guard let tool = tools.first(where: { $0.name == name }) else { return nil }
            let summary = name == "tap_element"
                ? "Tap the element with this number in the latest screen."
                : tool.description.split(separator: "\n").first.map(String.init) ?? name
            return MLXChatToolDefinition(
                function: MLXChatFunctionDefinition(
                    name: tool.name,
                    description: summary,
                    parameters: removingDevice(tool.parameters)
                )
            )
        }
    }

    static func removingDevice(_ schema: MLXJSONValue) -> MLXJSONValue {
        guard case .object(var object) = schema else { return schema }
        if case .object(var properties)? = object["properties"] {
            properties["device"] = nil
            object["properties"] = .object(properties)
        }
        if case .array(let required)? = object["required"] {
            object["required"] = .array(required.filter { $0 != .string("device") })
        }
        return .object(object)
    }

    /// Adds the selected device to a model or UI supplied argument object.
    static func arguments(_ json: String?, device: String) throws -> String {
        var object: [String: Any] = [:]
        if let json, !json.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                throw CocoaError(.propertyListReadCorrupt)
            }
            object = parsed
        }
        object["device"] = device
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

/// Runs operations one at a time, in the order they were asked for.
///
/// The screen mirror and the agent share one connection to Ghost, and a screenshot that overlapped a tap
/// could go unanswered for a minute.
actor GhostSerialQueue {
    private var tail: Task<Void, Never>?

    func run<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let previous = tail
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await operation()
        }
        tail = Task { _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
