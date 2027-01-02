import AppKit
import SwiftUI

struct GhostView: View {
    var model: NativModel
    @Bindable var ghost: GhostController
    var titleLeadingInset: CGFloat = 0
    @State var tab = GhostTab.control
    @State private var namingSkill = false
    @State private var skillName = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if ghost.connection == .connected {
                HStack(spacing: 12) {
                    if ghost.devices.isEmpty {
                        Spacer()
                    } else {
                        GhostTabBar(selection: $tab)
                    }
                    modePicker
                        .padding(.trailing, 24)
                }
                .frame(minHeight: 50)
                Divider()
                if ghost.isRestricted {
                    HStack(spacing: 8) {
                        Image(systemName: "eye")
                            .foregroundStyle(.secondary)
                        Text("Look only on a real phone: Ghost can open Clock, Calculator or Reddit, scroll, and go back or home. "
                            + "Tapping, typing, skills, schedules and exploring are off.")
                            .font(.callout)
                        Spacer()
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 9)
                    Divider()
                }
                if let warning = ghost.library.safetyWarning {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(NativStatusTone.warning.color)
                        Text(warning)
                            .font(.callout)
                        Spacer()
                        Button("OK") { ghost.library.safetyWarning = nil }
                            .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 9)
                    Divider()
                }
            }
            content
        }
        .onChange(of: tab) { ghost.library.notice = nil }
        .background(Color.nativMainContentBackground)
        .onAppear { ghost.pageAppeared(model: model) }
        .onDisappear(perform: ghost.pageDisappeared)
    }

    private var modePicker: some View {
        Picker("Device", selection: Binding(get: { ghost.mode }, set: { ghost.select(mode: $0) })) {
            ForEach(GhostDeviceMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(ghost.isRunningTask)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Ghost")
                    .font(.title2.weight(.semibold))
                Text("Let a local model operate your Android phone.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            // Narrow windows keep the subtitle on one line by dropping the button titles.
            if ghost.connection == .connected {
                ViewThatFits(in: .horizontal) {
                    actions.labelStyle(.titleAndIcon)
                    actions.labelStyle(.iconOnly)
                }
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 22)
        .padding(.leading, titleLeadingInset)
        .controlPanelDetailHeaderTopPadding()
        .padding(.bottom, 16)
    }

    private var actions: some View {
        HStack(spacing: 20) {
            let tone: NativStatusTone = ghost.selectedDeviceID == nil
                ? .neutral
                : ghost.screenError == nil ? .success : .warning
            if ghost.devices.count > 1 || (ghost.selectedDeviceID == nil && !ghost.devices.isEmpty) {
                HStack(spacing: 8) {
                    NativStatusDot(tone: tone)
                    Picker("Phone", selection: $ghost.selectedDeviceID) {
                        if ghost.selectedDeviceID == nil {
                            Text("Choose a Phone").tag(String?.none)
                        }
                        ForEach(ghost.devices) { device in
                            Text(device.name).tag(Optional(device.id))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            } else if let device = ghost.devices.first {
                NativStatusBadge(text: device.name, tone: tone, showsDot: true)
            }
            if !ghost.devices.isEmpty {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await ghost.refreshDevices() }
                }
                .help("Refresh")
            }
            if ghost.mode == .emulator, ghost.isEmulatorRunning {
                Button("Stop Emulator", systemImage: "power", action: ghost.stopEmulator)
                    .help("Stop Emulator")
            }
            Button("Disconnect", systemImage: "xmark.circle", action: ghost.disconnect)
                .help("Disconnect")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch ghost.connection {
        case .connected where !ghost.devices.isEmpty && tab != .control:
            GhostLibraryView(tab: tab, ghost: ghost)
        case .connected where !ghost.devices.isEmpty:
            HStack(spacing: 0) {
                phonePane
                    .frame(minWidth: 240, idealWidth: 320, maxWidth: 400)
                    .padding(22)
                Divider()
                agentPane
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
        case .connected where ghost.mode == .emulator:
            VStack(spacing: 0) {
                GhostActivityBar(ghost: ghost)
                    .padding(.horizontal, 24)
                    .padding(.top, 9)
                emulatorPlaceholder
            }
        case .connected:
            placeholder(
                "No phone found", symbol: "cable.connector",
                message: ghost.deviceError
                    ?? "Plug in an Android phone, enable USB debugging, and allow this Mac on the phone.",
                button: "Look Again"
            ) { Task { await ghost.refreshDevices() } }
        case .connecting:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("Starting Ghost…")
                    .font(.callout)
                Text("The first start takes longer while Ghost downloads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Cancel", action: ghost.disconnect)
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .disconnected:
            ContentUnavailableView {
                Label("Connect your phone", systemImage: "iphone.gen3")
            } description: {
                Text("Plug an Android phone into this Mac with USB debugging enabled, or try Ghost on an emulator.")
            } actions: {
                Button("Connect", action: ghost.connect)
                    .buttonStyle(.borderedProminent)
                Button("Use an Emulator") {
                    ghost.select(mode: .emulator)
                    ghost.connect()
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            placeholder(
                "Couldn’t start Ghost", symbol: "exclamationmark.triangle",
                message: message, button: "Try Again", action: ghost.connect
            )
        }
    }

    @ViewBuilder
    private var emulatorPlaceholder: some View {
        if ghost.isStartingEmulator {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.small)
                Text("Starting the emulator…")
                    .font(.callout)
                Text("This usually takes under a minute.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Cancel", action: ghost.stopEmulator)
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message = ghost.emulatorError {
            ContentUnavailableView {
                Label("Couldn’t Start the Emulator", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again", action: ghost.startEmulator)
                    .buttonStyle(.borderedProminent)
                if FileManager.default.fileExists(atPath: GhostEmulator.logFile.path) {
                    Button("Show Log") { NSWorkspace.shared.activateFileViewerSelecting([GhostEmulator.logFile]) }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            placeholder(
                "Try Ghost Without a Phone", symbol: "desktopcomputer",
                message: "Start a virtual Android phone on this Mac. It is separate from your real phone and needs about 5 GB of free memory.",
                button: "Start Emulator", action: ghost.startEmulator
            )
        }
    }

    private func placeholder(
        _ title: String, symbol: String, message: String, button: String, action: @escaping () -> Void
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        } actions: {
            Button(button, action: action)
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Phone

    private var phonePane: some View {
        VStack(spacing: 14) {
            Group {
                if ghost.selectedDeviceID == nil {
                    ContentUnavailableView {
                        Label("Choose a Phone", systemImage: "iphone.gen3")
                    } description: {
                        Text("Pick the phone to control at the top.")
                    }
                } else if let message = ghost.screenError {
                    ContentUnavailableView {
                        Label("Can’t Read the Screen", systemImage: "lock.iphone")
                    } description: {
                        Text(message)
                    }
                } else if let screen = ghost.screen {
                    GeometryReader { proxy in
                        Image(nsImage: screen)
                            .resizable()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .contentShape(Rectangle())
                            .gesture(touchGesture(in: proxy.size))
                            .accessibilityLabel("Phone screen")
                    }
                    .aspectRatio(screen.size.width / max(screen.size.height, 1), contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 8) {
                control("Back", symbol: "chevron.backward") { ghost.perform("press_back") }
                control("Home", symbol: "circle") { ghost.perform("press_home") }
                control("Recent apps", symbol: "square.on.square") {
                    ghost.perform("press_key", ["key": "APP_SWITCH"])
                }
                .disabled(ghost.isRestricted)
            }
            .disabled(isBusy || ghost.screenError != nil || ghost.selectedDeviceID == nil)
        }
    }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 28, height: 18)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(title)
        .accessibilityLabel(title)
    }

    private var isBusy: Bool {
        ghost.isRunningTask || ghost.selectedDeviceID.map(ghost.library.isDriving) == true
    }

    /// Click taps the phone; drag swipes it. Disabled while the model is driving.
    private func touchGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onEnded { value in
                guard !isBusy,
                      let start = GhostGeometry.devicePoint(
                        for: value.startLocation, in: size, image: ghost.screenPixelSize)
                else { return }
                guard hypot(value.translation.width, value.translation.height) > 8,
                      let end = GhostGeometry.devicePoint(
                        for: value.location, in: size, image: ghost.screenPixelSize)
                else {
                    ghost.perform("tap", ["x": Int(start.x), "y": Int(start.y)])
                    return
                }
                ghost.perform(
                    "swipe",
                    ["x1": Int(start.x), "y1": Int(start.y), "x2": Int(end.x), "y2": Int(end.y)])
            }
    }

    // MARK: Agent

    private var modelID: String? {
        model.settings.normalized().languageModelID
    }

    private var agentPane: some View {
        VStack(spacing: 0) {
            if ghost.log.isEmpty {
                ContentUnavailableView {
                    Label("Give Ghost a task", systemImage: "sparkles")
                } description: {
                    Text("For example: “\(ghost.isRestricted ? "Open Reddit and tell me what’s on the front page." : "Open the clock and start a 5 minute timer.")”\n\(modelNote)")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(ghost.log) { entry in
                                GhostLogRow(entry: entry).id(entry.id)
                                Divider()
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 8)
                        .frame(maxWidth: 680)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: ghost.log.last?.id) { _, id in
                        if let id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
            }
            if !ghost.recording.isEmpty, ghost.library.state == .ready {
                saveBar
            }
            GhostActivityBar(ghost: ghost)
                .frame(maxWidth: 680)
                .padding(.horizontal, 22)
            composer
        }
    }

    private var saveBar: some View {
        HStack(spacing: 8) {
            if let notice = ghost.library.notice {
                GhostNoticeText(notice: notice)
                    .font(.caption)
            }
            Spacer()
            if !ghost.isRecordingSaved {
                Button("Save as Skill…", systemImage: "square.and.arrow.down") {
                    skillName = ""
                    namingSkill = true
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: 680)
        .padding(.horizontal, 22)
        .padding(.top, 8)
        .alert("Save as Skill", isPresented: $namingSkill) {
            TextField("Name", text: $skillName)
            Button("Save") {
                Task { await ghost.saveRecording(named: skillName) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Ghost replays the same taps without a model, so it works while the app looks the same.")
        }
    }

    private var modelNote: String {
        modelID.map { "Runs on \($0)." } ?? "Choose a language model in Models to run tasks."
    }

    private var canRun: Bool {
        modelID != nil && ghost.selectedDeviceID != nil && !isBusy && !ghost.taskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Shaped like the chat composer: a rounded field with a circular send button bottom-right.
    private var composer: some View {
        let running = ghost.isRunningTask
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("", text: $ghost.taskText, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...5)
                .onSubmit { ghost.runTask(model: model) }
                .accessibilityLabel("Task")
                .overlay(alignment: .topLeading) {
                    if ghost.taskText.isEmpty {
                        Text("Describe a task for your phone")
                            .foregroundStyle(.tertiary)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            HStack(spacing: 8) {
                if running {
                    ProgressView()
                        .controlSize(.small)
                    Text(ghost.taskStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    if running { ghost.stopTask() } else { ghost.runTask(model: model) }
                } label: {
                    Image(systemName: running ? "stop.fill" : "arrow.up")
                        .font(.system(size: running ? 10 : 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(
                            running || canRun ? Color.accentColor : Color.secondary.opacity(0.35),
                            in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!running && !canRun)
                .help(running ? "Stop" : "Run task")
                .accessibilityLabel(running ? "Stop" : "Run task")
            }
        }
        .padding(12)
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(shape)
        .overlay { shape.stroke(Color(nsColor: .separatorColor), lineWidth: 0.75) }
        .shadow(color: .black.opacity(0.08), radius: 12, y: 4)
        .frame(maxWidth: 680)
        .padding(.horizontal, 22)
        .padding(.bottom, 22)
        .padding(.top, 8)
        .frame(maxWidth: .infinity)
    }
}

private struct GhostLogRow: View {
    let entry: GhostLogEntry
    @State private var showsDetail = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tone.color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title)
                    .font(entry.kind == .task ? .callout.weight(.medium) : .callout)
                    .textSelection(.enabled)
                    .accessibilityLabel(spokenPrefix + entry.title)
                if entry.kind == .action, !["", "{}"].contains(entry.detail) {
                    Button {
                        showsDetail.toggle()
                    } label: {
                        Label("Details", systemImage: showsDetail ? "chevron.down" : "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    if showsDetail {
                        NativCodeBlock(raw: entry.detail, lineLimit: 8)
                    }
                } else if entry.kind != .action, !entry.detail.isEmpty {
                    Text(entry.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            Text(entry.date, format: .dateTime.hour().minute().second())
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    private var spokenPrefix: String {
        switch entry.kind {
        case .failure, .error: "Failed: "
        case .reply: "Ghost says: "
        case .task: "Task: "
        case .action, .stopped: ""
        }
    }

    private var symbol: String {
        switch entry.kind {
        case .task: "person.fill"
        case .action: "hand.tap"
        case .reply: "text.bubble"
        case .stopped: "stop.circle"
        case .failure, .error: "exclamationmark.triangle.fill"
        }
    }

    private var tone: NativStatusTone {
        switch entry.kind {
        case .task, .action, .reply, .stopped: .neutral
        case .failure: .warning
        case .error: .danger
        }
    }
}
