import Foundation
import Observation

/// What the Skills, Schedules and Explore tabs show. All of it comes from Ghost's backend.
@MainActor
@Observable
final class GhostLibrary {
    enum State: Equatable {
        case stopped
        case starting
        case ready
        case failed(String)
    }

    private(set) var state: State = .stopped
    private(set) var skills: [GhostSkill] = []
    private(set) var schedules: [GhostSchedule] = []
    private(set) var runs: [GhostRun] = []
    private(set) var exploration = GhostExploreStatus()
    private(set) var explorations: [GhostExploreRun] = []
    /// Queued and running jobs.
    private(set) var jobs: [GhostJob] = []
    /// The result of the last thing asked for.
    var notice: GhostNotice?

    private let backend: any GhostBackendServing
    private var startTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    init(backend: any GhostBackendServing = GhostBackend()) {
        self.backend = backend
    }

    func activity(on device: String) -> GhostActivity? {
        if exploration.running { return .exploring(exploration.package ?? "") }
        let statuses = jobs.filter { $0.phoneSerial == device }.compactMap(\.status)
        if statuses.contains("running") { return .running }
        return statuses.contains("pending") ? .queued : nil
    }

    /// True while Ghost itself is driving this phone.
    func isDriving(_ device: String) -> Bool {
        let activity = activity(on: device)
        return activity != nil && activity != .queued
    }

    /// Ends an exploration, or stops and cancels this phone's jobs.
    func stopActivity(on device: String) async {
        if exploration.running { return await stopExploring() }
        for job in jobs where job.phoneSerial == device && ["running", "pending"].contains(job.status) {
            _ = await change(nil) { try await send("POST", "/api/scheduler/queue/\(job.id)/kill", [:]) }
        }
    }

    /// Takes the phone so no queued or scheduled job can start on it. Returns why not, or nil on success.
    ///
    /// Without a backend there is no scheduler to collide with.
    func claim(_ device: String) async -> String? {
        await startTask?.value
        guard state == .ready else { return nil }
        do {
            try await send("POST", "/nativ/claim", ["device": device])
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func release(_ device: String) async {
        guard state == .ready else { return }
        try? await send("POST", "/nativ/release", ["device": device])
    }

    func start(llmBaseURL: URL, llmAPIKey: String?) {
        guard state != .starting, state != .ready else { return }
        state = .starting
        startTask = Task {
            do {
                try await backend.start(llmBaseURL: llmBaseURL, llmAPIKey: llmAPIKey)
                try Task.checkCancellation()
                state = .ready
                await refresh()
                poll()
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(error.localizedDescription)
            }
        }
    }

    func stop() {
        startTask?.cancel()
        pollTask?.cancel()
        state = .stopped
        skills = []
        schedules = []
        runs = []
        explorations = []
        jobs = []
        exploration = GhostExploreStatus()
        notice = nil
        Task { await backend.stop() }
    }

    private func poll() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                await refreshActivity()
            }
        }
    }

    func refresh() async {
        do {
            skills = try await get("/api/skills")
            schedules = try await get("/api/schedules")
            explorations = try await get("/api/explorer/runs")
        } catch {
            notice = GhostNotice(text: error.localizedDescription, isError: true)
        }
        await refreshActivity()
    }

    func refreshActivity() async {
        if let queue: [GhostJob] = try? await get("/api/scheduler/queue") {
            jobs = queue.filter { $0.status == "running" || $0.status == "pending" }
        }
        if let history: [GhostRun] = try? await get("/api/scheduler/history"), history != runs {
            runs = history
            schedules = (try? await get("/api/schedules")) ?? schedules
        }
        if let status: GhostExploreStatus = try? await get("/api/explorer/status") {
            let finished = exploration.running && !status.running
            exploration = status
            if finished { explorations = (try? await get("/api/explorer/runs")) ?? explorations }
        }
    }

    func saveSkill(named name: String, steps: [GhostStep]) async -> Bool {
        let identifier = GhostSkill.identifier(from: name)
        guard !identifier.isEmpty else {
            notice = GhostNotice(text: "Give the skill a name with letters or numbers.", isError: true)
            return false
        }
        // Ghost would silently overwrite a skill of the same name.
        guard !skills.contains(where: { $0.name == identifier }) else {
            notice = GhostNotice(text: "There is already a skill called \(GhostSkill.title(for: identifier)).", isError: true)
            return false
        }
        let package = steps.first { $0.action == "launch" }?.strings["package"] ?? ""
        return await change("Saved \(GhostSkill.title(for: identifier)).") {
            try await send("POST", "/api/skills/create-from-recording", [
                "name": identifier,
                "app_package": package,
                "steps": GhostStep.replay(of: steps).map(\.json),
            ])
        }
    }

    func run(_ skill: GhostSkill, on device: String) async {
        _ = await change("Queued \(skill.title). It starts within 30 seconds.") {
            try await send("POST", "/api/skills/\(escaped(skill.name))/run", ["workflow": "recorded", "device": device])
        }
    }

    func delete(_ skill: GhostSkill) async {
        let dependants = schedules.filter { $0.name == skill.name }
        _ = await change(nil) {
            for schedule in dependants { try await send("DELETE", "/api/schedules/\(schedule.id)", nil) }
            try await send("DELETE", "/api/skills/\(escaped(skill.name))", nil)
        }
    }

    /// `dailyTime` is `HH:MM`; without it the skill repeats every `minutes`.
    func schedule(_ skill: String, on device: String, everyMinutes minutes: Int, dailyTime: String?) async -> Bool {
        var body: [String: Any] = [
            "name": skill,
            "job_type": "skill_workflow",
            "phone_serial": device,
            "priority": 2,
            "max_duration_s": 600,
            "is_enabled": 1,
            "config_json": ["skill": skill, "workflow": "recorded"],
        ]
        if let dailyTime {
            body["schedule_type"] = "daily"
            body["daily_times"] = [dailyTime]
        } else {
            body["schedule_type"] = "interval"
            body["interval_minutes"] = max(minutes, 1)
        }
        return await change("Scheduled \(GhostSkill.title(for: skill)).") { try await send("POST", "/api/schedules", body) }
    }

    func toggle(_ schedule: GhostSchedule) async {
        _ = await change(nil) { try await send("POST", "/api/schedules/\(schedule.id)/toggle", [:]) }
    }

    func delete(_ schedule: GhostSchedule) async {
        _ = await change(nil) { try await send("DELETE", "/api/schedules/\(schedule.id)", nil) }
    }

    func explore(_ package: String, on device: String) async {
        if let refusal = await claim(device) {
            notice = GhostNotice(text: refusal, isError: true)
            return
        }
        _ = await change(nil) {
            try await send("POST", "/api/explorer/start", [
                "package": package, "device": device, "max_depth": 2, "max_states": 8,
            ])
        }
        // From here the running exploration itself holds the phone.
        await release(device)
        await refreshActivity()
    }

    func stopExploring() async {
        _ = await change(nil) { try await send("POST", "/api/explorer/stop", [:]) }
        await refreshActivity()
    }

    private func change(_ success: String?, _ operation: () async throws -> Void) async -> Bool {
        do {
            try await operation()
            notice = success.map { GhostNotice(text: $0) }
            await refresh()
            return true
        } catch {
            notice = GhostNotice(text: error.localizedDescription, isError: true)
            return false
        }
    }

    private func get<Value: Decodable>(_ path: String) async throws -> Value {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = try await backend.request("GET", path, body: nil)
        return try decoder.decode(Value.self, from: data)
    }

    private func send(_ method: String, _ path: String, _ body: [String: Any]?) async throws {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        _ = try await backend.request(method, path, body: data)
    }

    private func escaped(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "_-"))) ?? ""
    }
}
