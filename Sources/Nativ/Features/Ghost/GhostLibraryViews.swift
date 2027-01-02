import AppKit
import SwiftUI

enum GhostTab: String, CaseIterable, Identifiable {
    case control = "Control"
    case skills = "Skills"
    case schedules = "Schedules"
    case explore = "Explore"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .control: "iphone.gen3"
        case .skills: "sparkles"
        case .schedules: "calendar"
        case .explore: "map"
        }
    }
}

struct GhostTabBar: View {
    @Binding var selection: GhostTab

    var body: some View {
        HStack(spacing: 5) {
            ForEach(GhostTab.allCases) { tab in
                let selected = tab == selection
                Button {
                    selection = tab
                } label: {
                    Label(tab.rawValue, systemImage: tab.systemImage)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .padding(.horizontal, 13)
                        .frame(height: 32)
                        .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 9)
    }
}

/// The three tabs that need Ghost's backend.
struct GhostLibraryView: View {
    let tab: GhostTab
    @Bindable var ghost: GhostController

    private var library: GhostLibrary { ghost.library }

    var body: some View {
        switch library.state {
        case .ready:
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    GhostActivityBar(ghost: ghost)
                    if let notice = library.notice {
                        GhostNoticeText(notice: notice)
                            .font(.callout)
                    }
                    switch tab {
                    case .skills: GhostSkillsSection(ghost: ghost)
                    case .schedules: GhostSchedulesSection(ghost: ghost)
                    case .explore: GhostExploreSection(ghost: ghost)
                    case .control: EmptyView()
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        case .starting, .stopped:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("Getting skills ready…")
                    .font(.callout)
                Text("The first start takes longer while Ghost installs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn’t Load Skills and Schedules", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again", action: ghost.startLibrary)
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct GhostNoticeText: View {
    let notice: GhostNotice

    var body: some View {
        Text(notice.text)
            .foregroundStyle(notice.isError ? NativStatusTone.danger.color : Color.secondary)
    }
}

/// Says why the controls are off while Ghost drives the phone, and stops it.
struct GhostActivityBar: View {
    let ghost: GhostController

    var body: some View {
        ForEach(ghost.library.activeDevices, id: \.self) { device in
            if let activity = ghost.library.activity(on: device) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(activity.message(on: ghost.deviceLabel(device)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop", systemImage: "stop.fill") { Task { await ghost.library.stopActivity(on: device) } }
                        .buttonStyle(.bordered)
                }
            }
        }
    }
}

private struct GhostRow<Actions: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .legacyTextStyle(.rowTitle)
                if !detail.isEmpty {
                    Text(detail)
                        .legacyTextStyle(.supporting)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            actions
        }
        .padding(16)
        .nativPanelStyle()
    }
}

private struct GhostSkillsSection: View {
    @Bindable var ghost: GhostController
    @State private var doomed: GhostSkill?

    var body: some View {
        if ghost.library.skills.isEmpty {
            HubEmptyHint(icon: "sparkles", text: "No skills yet. Run a task on the Control tab, then save it as a skill.")
        } else {
            VStack(spacing: 12) {
                ForEach(ghost.library.skills) { skill in
                    GhostRow(
                        title: skill.title,
                        detail: skill.fits(ghost.mode)
                            ? skill.description
                            : "\(skill.description). Switch to \(skill.recordedMode?.rawValue ?? "") to run it."
                    ) {
                        Button("Run", systemImage: "play.fill") {
                            guard let device = ghost.selectedDeviceID else { return }
                            Task { await ghost.library.run(skill, on: device) }
                        }
                        .disabled(
                            ghost.selectedDeviceID.map { ghost.library.activity(on: $0) != nil } ?? true
                                || ghost.isRunningTask || ghost.isRestricted || !skill.fits(ghost.mode))
                        Button("Delete", systemImage: "trash", role: .destructive) { doomed = skill }
                            .labelStyle(.iconOnly)
                            .help("Delete")
                    }
                }
            }
            .alert(
                "Delete \(doomed?.title ?? "skill")?",
                isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }),
                presenting: doomed
            ) { skill in
                Button("Delete", role: .destructive) { Task { await ghost.library.delete(skill) } }
                Button("Cancel", role: .cancel) {}
            } message: { skill in
                if ghost.library.schedules.contains(where: { $0.name == skill.name }) {
                    Text("Its schedules will be deleted too.")
                }
            }
        }
    }
}

private struct GhostSchedulesSection: View {
    @Bindable var ghost: GhostController
    @State private var skill = ""
    @State private var daily = false
    @State private var minutes = 60
    @State private var time = Date()
    @State private var doomed: GhostSchedule?

    private var skillPicker: some View {
        Picker("Skill", selection: $skill) {
            Text("Choose a Skill").tag("")
            ForEach(ghost.library.skills.filter { $0.fits(ghost.mode) }) { Text($0.title).tag($0.name) }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var cadencePickers: some View {
        Picker("Repeat", selection: $daily) {
            Text("Every").tag(false)
            Text("Daily at").tag(true)
        }
        .fixedSize()
        if daily {
            DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                .labelsHidden()
                .fixedSize()
        } else {
            Stepper("\(minutes) min", value: $minutes, in: 15...1440, step: 15)
                .fixedSize()
        }
    }

    private var scheduleButton: some View {
        Button("Schedule") {
            guard let device = ghost.selectedDeviceID else { return }
            let clock = Calendar.current.dateComponents([.hour, .minute], from: time)
            let dailyTime = daily ? String(format: "%02d:%02d", clock.hour ?? 0, clock.minute ?? 0) : nil
            Task {
                _ = await ghost.library.schedule(skill, on: device, everyMinutes: minutes, dailyTime: dailyTime)
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(
            ghost.selectedDeviceID == nil || ghost.isRestricted || !ghost.library.skills.contains { $0.name == skill && $0.fits(ghost.mode) })
    }

    var body: some View {
        let library = ghost.library
        if library.skills.isEmpty {
            HubEmptyHint(icon: "calendar", text: "Schedules repeat a skill. Save one first.")
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    skillPicker
                    cadencePickers
                    Spacer()
                    scheduleButton
                }
                VStack(alignment: .leading, spacing: 10) {
                    skillPicker
                    HStack(spacing: 12) {
                        cadencePickers
                        Spacer()
                        scheduleButton
                    }
                }
            }
            Text("Schedules run only while Nativ is open with Ghost connected. An interval schedule runs once right away.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if !library.schedules.isEmpty {
            VStack(spacing: 12) {
                ForEach(library.schedules) { schedule in
                    GhostRow(
                        title: GhostSkill.title(for: schedule.name),
                        detail: [schedule.cadence, schedule.phoneSerial.map(ghost.deviceLabel)]
                            .compactMap { $0 }.joined(separator: " · ")
                    ) {
                        Toggle(
                            "Enabled",
                            isOn: Binding(
                                get: { schedule.isEnabled != 0 },
                                set: { _ in Task { await library.toggle(schedule) } })
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!schedule.targets(ghost.mode) || ghost.isRestricted)
                        .help(schedule.targets(ghost.mode) ? "Enabled" : "Switch to its device to turn this on")
                        Button("Delete", systemImage: "trash", role: .destructive) { doomed = schedule }
                        .labelStyle(.iconOnly)
                        .help("Delete")
                    }
                }
            }
            .alert(
                "Delete schedule?",
                isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }),
                presenting: doomed
            ) { schedule in
                Button("Delete", role: .destructive) { Task { await library.delete(schedule) } }
                Button("Cancel", role: .cancel) {}
            } message: { schedule in
                Text("\(GhostSkill.title(for: schedule.name)), \(schedule.cadence.lowercased()).")
            }
        }
        if !library.runs.isEmpty {
            Text("Recent runs")
                .font(.headline)
            VStack(spacing: 12) {
                ForEach(library.runs.prefix(10)) { run in
                    GhostRow(
                        title: run.title,
                        detail: [run.startedAt, run.phoneSerial.map(ghost.deviceLabel), run.errorMsg]
                            .compactMap { $0 }.joined(separator: " · ")
                    ) {
                        NativStatusBadge(
                            text: (run.status ?? "unknown").capitalized,
                            tone: run.status == "completed" ? .success : run.status == "failed" ? .danger : .neutral,
                            showsDot: true)
                    }
                }
            }
        }
    }
}

private struct GhostExploreSection: View {
    @Bindable var ghost: GhostController
    @State private var query = ""
    @State private var apps: [GhostApp] = []
    @State private var searched = false
    @State private var searching = false
    @State private var package = ""
    @State private var confirming = false

    var body: some View {
        let library = ghost.library
        Text("Explore taps through an app on its own and maps its screens. The map is saved when it finishes; stopping early discards it.")
            .font(.callout)
            .foregroundStyle(.secondary)
        if library.exploration.running {
            GhostRow(
                title: appName(library.exploration.package ?? ""),
                detail: "\(library.exploration.statesFound ?? 0) screens found"
            ) {}
        } else {
            HStack(spacing: 12) {
                TextField("App name", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                    .onSubmit(search)
                    .onChange(of: query) { searched = false }
                Button("Find", action: search)
                    .disabled(query.isEmpty || searching || ghost.selectedDeviceID == nil)
                if searching {
                    ProgressView()
                        .controlSize(.small)
                }
                if apps.isEmpty, searched {
                    Text("No installed app matches.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if !apps.isEmpty {
                    Picker("App", selection: $package) {
                        ForEach(apps) { Text("\($0.name) (\($0.package))").tag($0.package) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    Button("Explore…") { confirming = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            package.isEmpty || ghost.isRunningTask
                                || (ghost.selectedDeviceID.map { library.activity(on: $0) != nil } ?? true) || ghost.isRestricted)
                }
            }
            .confirmationDialog("Explore \(appName(package))?", isPresented: $confirming) {
                Button("Tap Through the App", role: .destructive) {
                    guard let device = ghost.selectedDeviceID else { return }
                    Task { await library.explore(package, on: device) }
                }
            } message: {
                Text(
                    "Ghost will tap every control it finds, including ones that send, buy or delete. "
                        + "Only explore an app where that can’t do harm.")
            }
        }
        if !library.explorations.isEmpty {
            Text("Explored apps")
                .font(.headline)
            VStack(spacing: 12) {
                ForEach(library.explorations) { run in
                    GhostRow(
                        title: run.name,
                        detail: "\(run.states ?? 0) screens, \(run.transitions ?? 0) transitions. \(run.date ?? "")"
                    ) {
                        Button("Show in Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([
                                GhostBackend.explorationDirectory.appending(path: run.name)
                            ])
                        }
                    }
                }
            }
        }
    }

    private func appName(_ package: String) -> String {
        apps.first { $0.package == package }?.name ?? package
    }

    private func search() {
        searching = true
        Task {
            apps = await ghost.searchApps(query)
            package = apps.first?.package ?? ""
            searched = true
            searching = false
        }
    }
}
