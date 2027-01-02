import Foundation

/// One action of a task, in the format Ghost replays.
struct GhostStep: Equatable, Sendable {
    let action: String
    var numbers: [String: Int] = [:]
    var strings: [String: String] = [:]

    var json: [String: Any] {
        var object: [String: Any] = ["action": action, "description": action]
        for (key, value) in numbers { object[key] = value }
        for (key, value) in strings { object[key] = value }
        return object
    }

    /// Tools that only look, so leaving them out of a recording loses nothing.
    private static let readOnly: Set<String> = ["get_screen_tree", "screenshot", "search_apps", "wait"]

    /// Nil for read-only tools. Throws when the tool changed the phone in a way Ghost cannot replay.
    static func recording(_ tool: String, argumentsJSON: String) throws -> GhostStep? {
        if readOnly.contains(tool) { return nil }
        let arguments = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        func numbers(_ keys: String...) throws -> [String: Int] {
            try Dictionary(uniqueKeysWithValues: keys.map { key in
                guard let value = arguments[key] as? NSNumber else { throw CocoaError(.propertyListReadCorrupt) }
                return (key, value.intValue)
            })
        }
        func string(_ key: String) throws -> String {
            guard let value = arguments[key] as? String else { throw CocoaError(.propertyListReadCorrupt) }
            return value
        }
        switch tool {
        case "tap": return GhostStep(action: "tap", numbers: try numbers("x", "y"))
        case "swipe": return GhostStep(action: "swipe", numbers: try numbers("x1", "y1", "x2", "y2"))
        case "type_text": return GhostStep(action: "type", strings: ["text": try string("text")])
        case "press_back": return GhostStep(action: "back")
        case "press_home": return GhostStep(action: "home")
        case "press_key": return GhostStep(action: "key", strings: ["key": try string("key")])
        case "launch_app": return GhostStep(action: "launch", strings: ["package": try string("package")])
        default: throw CocoaError(.featureUnsupported)
        }
    }

    /// Starts from the home screen and pauses between actions so each screen has time to appear.
    static func replay(of steps: [GhostStep]) -> [GhostStep] {
        let pause = GhostStep(action: "wait", numbers: ["seconds": 2])
        return [GhostStep(action: "home")] + steps.flatMap { [pause, $0] }
    }
}

/// A queued or running entry of Ghost's job queue.
struct GhostJob: Identifiable, Equatable, Decodable, Sendable {
    let id: Int
    var status: String?
    var phoneSerial: String?
}

/// What Ghost itself is doing with a phone.
enum GhostActivity: Equatable, Sendable {
    case exploring(String)
    case running
    case queued

    func message(on device: String) -> String {
        switch self {
        case .exploring: "Ghost is exploring an app on \(device)…"
        case .running: "Ghost is running a skill on \(device)…"
        case .queued: "A skill is queued for \(device)…"
        }
    }
}

struct GhostNotice: Equatable, Sendable {
    let text: String
    var isError = false
}

struct GhostSkill: Identifiable, Equatable, Decodable, Sendable {
    let name: String
    var description = ""
    var id: String { name }

    /// Recorded taps only fit the kind of screen they were made on.
    static func origin(mode: GhostDeviceMode, deviceName: String) -> String {
        mode == .emulator ? "Recorded on the emulator" : "Recorded on \(deviceName)"
    }

    var recordedMode: GhostDeviceMode? {
        guard description.hasPrefix("Recorded on ") else { return nil }
        return description.hasPrefix("Recorded on the emulator") ? .emulator : .phone
    }

    func fits(_ mode: GhostDeviceMode) -> Bool { recordedMode == nil || recordedMode == mode }

    var title: String { Self.title(for: name) }

    /// The stored name is a folder name; this is how it reads.
    static func title(for name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ").localizedCapitalized
    }

    /// Ghost uses the name as a folder name, so only plain characters get through.
    static func identifier(from name: String) -> String {
        name.lowercased()
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
            .joined(separator: "_")
    }
}

struct GhostSchedule: Identifiable, Equatable, Decodable, Sendable {
    let id: Int
    let name: String
    let scheduleType: String
    var phoneSerial: String?
    var intervalMinutes: Int?
    var dailyTimes: String?
    var isEnabled: Int?
    var nextRun: String?

    /// Enabled schedules that may not stay armed: any on a real phone, or on a device not shown.
    static func hidden(from mode: GhostDeviceMode, in schedules: [GhostSchedule]) -> [GhostSchedule] {
        schedules.filter { $0.isEnabled != 0 && (!$0.targets(mode) || $0.targets(.phone)) }
    }

    func targets(_ mode: GhostDeviceMode) -> Bool {
        guard let phoneSerial else { return mode == .phone }
        return GhostDevice(id: phoneSerial, name: "").mode == mode
    }

    var cadence: String {
        if scheduleType == "daily" {
            let times = (try? JSONDecoder().decode([String].self, from: Data((dailyTimes ?? "[]").utf8))) ?? []
            return "Daily at \(times.joined(separator: ", "))"
        }
        return "Every \(intervalMinutes ?? 60) minutes"
    }
}

struct GhostRun: Identifiable, Equatable, Decodable, Sendable {
    let id: Int
    var status: String?
    var scheduleName: String?
    var configJson: String?
    var errorMsg: String?
    var startedAt: String?
    var phoneSerial: String?

    var title: String {
        let config = try? JSONSerialization.jsonObject(with: Data((configJson ?? "").utf8)) as? [String: Any]
        return (scheduleName ?? config?["skill"] as? String).map(GhostSkill.title) ?? "Run \(id)"
    }
}

struct GhostExploreStatus: Equatable, Decodable, Sendable {
    var running = false
    var package: String?
    var device: String?
    var statesFound: Int?
}

struct GhostExploreRun: Identifiable, Equatable, Decodable, Sendable {
    let name: String
    var states: Int?
    var transitions: Int?
    var date: String?
    var id: String { name }
}

/// An installed app, as listed by Ghost's `search_apps`.
struct GhostApp: Identifiable, Equatable, Decodable, Sendable {
    let name: String
    let package: String
    var id: String { package }

    static func parse(_ listing: String) -> [GhostApp] {
        (try? JSONDecoder().decode([GhostApp].self, from: Data(listing.utf8))) ?? []
    }
}

/// An installed Android system image, as it appears under `<sdk>/system-images`.
struct GhostSystemImage: Equatable, Sendable {
    let api: String
    let variant: String
    let abi: String

    var path: String { "system-images/\(api)/\(variant)/\(abi)/" }

    /// The newest image for this Mac's processor, preferring plain Google APIs over the Play Store build.
    static func best(in sdk: URL, abi: String) -> GhostSystemImage? {
        let files = FileManager.default
        let root = sdk.appending(path: "system-images")
        func names(_ url: URL) -> [String] { (try? files.contentsOfDirectory(atPath: url.path)) ?? [] }
        let images = names(root).flatMap { api in
            names(root.appending(path: api)).compactMap { variant in
                files.fileExists(atPath: root.appending(path: "\(api)/\(variant)/\(abi)/system.img").path)
                    ? GhostSystemImage(api: api, variant: variant, abi: abi) : nil
            }
        }
        func level(_ image: GhostSystemImage) -> Double { Double(image.api.drop { !$0.isNumber }) ?? 0 }
        func rank(_ image: GhostSystemImage) -> Int { image.variant == "google_apis" ? 2 : image.variant == "default" ? 1 : 0 }
        return images.max { (level($0), rank($0)) < (level($1), rank($1)) }
    }

    /// The `config.ini` of a small phone: enough to drive apps, light on memory.
    var configuration: String {
        """
        avd.ini.encoding=UTF-8
        abi.type=\(abi)
        hw.cpu.arch=\(abi == "arm64-v8a" ? "arm64" : "x86_64")
        hw.cpu.ncore=4
        hw.ramSize=2048
        hw.lcd.width=720
        hw.lcd.height=1600
        hw.lcd.density=280
        hw.keyboard=yes
        hw.gpu.enabled=yes
        hw.gpu.mode=auto
        disk.dataPartition.size=4G
        image.sysdir.1=\(path)
        tag.id=\(variant)

        """
    }
}
