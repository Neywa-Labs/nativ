import Foundation

/// A throwaway Android phone for trying Ghost without plugging one in.
protocol GhostEmulating: Sendable {
    /// Boots the emulator and returns its adb serial once Android is up.
    func start() async throws -> String
    func stop() async
}

enum GhostEmulatorError: LocalizedError {
    case sdkMissing
    case imageMissing
    case exited(String)
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .sdkMissing:
            "No Android emulator was found. Install Android Studio or the Android command line tools with the emulator, then try again."
        case .imageMissing:
            "No Android system image was found. Add one in Android Studio’s SDK Manager, then try again."
        case .exited: "The emulator stopped while starting."
        case .timedOut: "The emulator took too long to start."
        }
    }
}

actor GhostEmulator: GhostEmulating {
    static let port = 5580
    static let serial = "emulator-\(port)"
    private static let name = "ghost_demo"

    static var logFile: URL { GhostBackend.defaultDirectory.appending(path: "emulator/emulator.log") }

    private let directory: URL
    private var process: Process?
    private var input: Pipe?

    /// The virtual device and its disk live under `directory`, apart from any AVDs the person has.
    init(directory: URL = GhostBackend.defaultDirectory.appending(path: "emulator", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    static func sdk(in environment: [String: String]) -> URL? {
        let candidates = [
            environment["ANDROID_HOME"], environment["ANDROID_SDK_ROOT"],
            "\(NSHomeDirectory())/Library/Android/sdk",
            "/opt/homebrew/share/android-commandlinetools", "/usr/local/share/android-commandlinetools",
        ]
        return candidates.compactMap { $0 }
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            .first { FileManager.default.isExecutableFile(atPath: $0.appending(path: "emulator/emulator").path) }
    }

    func start() async throws -> String {
        var environment = await GhostTools.environment()
        guard let sdk = Self.sdk(in: environment),
              let adb = GhostTools.find("adb", in: environment)
                ?? GhostTools.find("adb", in: ["PATH": sdk.appending(path: "platform-tools").path])
        else { throw GhostEmulatorError.sdkMissing }
        // One left over from an earlier session is as good as a new one.
        if await booted(adb, environment) { return Self.serial }
        await stop()

        #if arch(arm64)
        let abi = "arm64-v8a"
        #else
        let abi = "x86_64"
        #endif
        guard let image = GhostSystemImage.best(in: sdk, abi: abi) else { throw GhostEmulatorError.imageMissing }
        let avds = directory.appending(path: "avd", directoryHint: .isDirectory)
        let device = avds.appending(path: "\(Self.name).avd", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: device, withIntermediateDirectories: true)
        try "avd.ini.encoding=UTF-8\npath=\(device.path)\ntarget=\(image.api)\n"
            .write(to: avds.appending(path: "\(Self.name).ini"), atomically: true, encoding: .utf8)
        let config = device.appending(path: "config.ini")
        // Once booted, the emulator adds to this file; only a missing one is written.
        if !FileManager.default.fileExists(atPath: config.path) {
            try image.configuration.write(to: config, atomically: true, encoding: .utf8)
        }
        environment["ANDROID_SDK_ROOT"] = sdk.path
        environment["ANDROID_AVD_HOME"] = avds.path

        let log = directory.appending(path: "emulator.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        let process = Process()
        let input = Pipe()
        // The shell ends the emulator when Nativ's end of the pipe closes, even if Nativ crashes.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", #"exec 3<&0; "$0" "$@" & child=$!; { cat <&3 >/dev/null; kill $child 2>/dev/null; } & wait $child"#,
            sdk.appending(path: "emulator/emulator").path,
            "-avd", Self.name, "-port", String(Self.port), "-memory", "2048",
            "-no-window", "-no-audio", "-no-boot-anim",
        ]
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        self.process = process
        self.input = input

        for _ in 0..<150 {
            try Task.checkCancellation()
            if await booted(adb, environment) { return Self.serial }
            guard process.isRunning else { throw GhostEmulatorError.exited(log.path) }
            try await Task.sleep(for: .seconds(2))
        }
        await stop()
        throw GhostEmulatorError.timedOut(log.path)
    }

    private func booted(_ adb: URL, _ environment: [String: String]) async -> Bool {
        await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = adb
            process.arguments = ["-s", Self.serial, "shell", "getprop", "sys.boot_completed"]
            process.environment = environment
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "1"
        }.value
    }

    /// Closing the pipe asks the emulator to shut down; it saves its state on the way out.
    func stop() async {
        try? input?.fileHandleForWriting.close()
        input = nil
        guard let process else {
            await killLeftover()
            return
        }
        self.process = nil
        for _ in 0..<150 where process.isRunning {
            try? await Task.sleep(for: .milliseconds(200))
        }
        if process.isRunning { process.terminate() }
    }

    /// An emulator this object reused rather than started can only be asked over adb.
    private func killLeftover() async {
        let environment = await GhostTools.environment()
        guard let adb = GhostTools.find("adb", in: environment), await booted(adb, environment) else { return }
        let process = Process()
        process.executableURL = adb
        process.arguments = ["-s", Self.serial, "emu", "kill"]
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }
}
