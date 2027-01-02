import Foundation
import NativServerKit

/// The phone side of the extension: Ghost's MCP server, spoken to over stdio.
protocol GhostBridging: Sendable {
    func start() async throws -> [MCPToolInfo]
    func call(_ tool: String, argumentsJSON: String) async throws -> String
    func stop() async
}

/// Look only: all Ghost may do on a real phone. Enforced here, on the one path every phone call
/// takes, whatever the model or the page asks for, and there is no switch for it. Emulators are
/// throwaways and exempt. Ghost's backend refuses to run anything on a real phone (ghost_backend.py).
enum GhostLookOnly {
    static let tools: Set<String> = [
        "list_devices", "screenshot", "get_screen_tree", "search_apps", "wait",
        "swipe", "press_home", "press_back", "launch_app",
    ]
    /// Clock, Calculator and Reddit. Opening one sends nothing, and reading Reddit's feed needs no tap.
    static let apps: Set<String> = [
        "com.google.android.deskclock", "com.android.deskclock", "com.sec.android.app.clockpackage",
        "com.google.android.calculator", "com.android.calculator2", "com.sec.android.app.popupcalculator",
        "com.reddit.frontpage",
    ]
    /// Said to the model, which otherwise guesses package names.
    static let appNames = """
        Reddit com.reddit.frontpage; Clock com.sec.android.app.clockpackage (Samsung) or com.google.android.deskclock; \
        Calculator com.sec.android.app.popupcalculator (Samsung) or com.google.android.calculator
        """
    /// A shorter drag can land as a tap.
    static let shortestSwipe = 200
    /// Swipes stay inside this box, which is clear of every edge on a 720x1600 or larger screen:
    /// no notification shade from the top, no system gestures from the sides or bottom.
    static let swipeX = 100.0...620.0
    static let swipeY = 150.0...1400.0

    /// Anything not plainly an emulator is someone's phone.
    static func isEmulator(_ device: String) -> Bool {
        device.wholeMatch(of: /emulator-[0-9]+/) != nil
    }

    static func refusal(_ reason: String) -> MCPClientError {
        .toolFailed("Look only is on: \(reason)")
    }

    /// The arguments to send instead, rebuilt from checked values so nothing else gets through.
    static func arguments(_ tool: String, _ json: String) throws -> String {
        let given = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        let device = given["device"] as? String
        if let device, isEmulator(device) {
            let data = try JSONSerialization.data(withJSONObject: given, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
        guard tools.contains(tool) else { throw refusal("Ghost cannot \(tool) on your phone.") }
        if tool == "list_devices" { return "{}" }
        guard let device, !device.isEmpty else { throw refusal("no device was named.") }
        var checked: [String: Any] = ["device": device]
        switch tool {
        case "search_apps":
            checked["query"] = given["query"] as? String ?? ""
        case "wait":
            checked["seconds"] = min(max((given["seconds"] as? NSNumber)?.doubleValue ?? 1, 0), 5)
        case "launch_app":
            guard let package = given["package"] as? String, apps.contains(package) else {
                throw refusal("only these can be opened, by these exact package names: \(appNames).")
            }
            checked["package"] = package
        case "swipe":
            let points = ["x1", "y1", "x2", "y2"].compactMap { (given[$0] as? NSNumber)?.doubleValue }
            guard points.count == 4 else {
                throw refusal("a swipe needs a start and an end on the screen.")
            }
            let across = abs(points[2] - points[0]), along = abs(points[3] - points[1])
            guard along >= Double(shortestSwipe), along >= across * 2 else {
                throw refusal("only long up or down swipes are allowed.")
            }
            guard swipeX.contains(points[0]), swipeX.contains(points[2]),
                  swipeY.contains(points[1]), swipeY.contains(points[3])
            else {
                throw refusal("swipes must stay away from the edges of the screen.")
            }
            for (key, value) in zip(["x1", "y1", "x2", "y2"], points) { checked[key] = Int(value) }
            checked["duration_ms"] = 300
        default:
            break
        }
        let data = try JSONSerialization.data(withJSONObject: checked, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

/// Every call to the phone goes through here.
struct GhostGuardedBridge: GhostBridging {
    let base: any GhostBridging

    func start() async throws -> [MCPToolInfo] { try await base.start() }

    func call(_ tool: String, argumentsJSON: String) async throws -> String {
        let arguments = try GhostLookOnly.arguments(tool, argumentsJSON)
        return try await base.call(tool, argumentsJSON: arguments)
    }

    func stop() async { await base.stop() }
}
