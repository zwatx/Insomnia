import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One pane of the settings window (spec 10). Every change is written
/// straight through `manager.config` to config.json.
///
/// Each pane gets its own instance (`SettingsWindow` hosts one per tab),
/// so a pane only does its own work when it appears: General refreshes the
/// login item, Lid Close watches running apps for its freeze preview, and
/// Network reads the keychain.
struct SettingsView: View {
    let manager: SessionManager
    let secrets: any HotspotSecretStore
    let locationPermission: LocationPermission
    /// Launch at login as macOS reports it, not as config.json remembers it.
    let loginItem: LoginItem
    let pane: SettingsPane

    @State private var newPreset = ""
    @State private var presetError: String?
    @State private var newFreezeBundle = ""
    @State private var newAgentBundle = ""
    @State private var newTmuxTarget = ""
    /// What each fallback network's saved password looks like, by SSID.
    @State private var hotspotStates: [String: HotspotPasswordState] = [:]
    @State private var newHotspotSSID = ""
    @State private var newHotspotPassword = ""
    /// The save waiting on the keychain, which may be showing a dialog:
    /// the add row's (`""`) or a row's password popover's (its SSID). One
    /// at a time.
    @State private var savingHotspot: String?
    @State private var hotspotError: String?
    /// The network whose password popover is open, and what is typed in it.
    @State private var passwordEditor: String?
    @State private var editorPassword = ""
    @State private var editorError: String?
    /// Names of the apps the automatic lid-close scope would freeze right
    /// now (the freeze list excluded); refreshed on appear and toggle.
    @State private var wouldFreeze: [String] = []
    /// The form's measured content height; nil until the first layout.
    @State private var contentHeight: CGFloat?

    var body: some View {
        switch pane {
        case .general:
            form {
                sessionSection
                appSection
            }
            // The user may have approved or removed the item in System
            // Settings since the launch-time check (LoginItem also re-reads
            // whenever the app becomes active, for a window left open).
            .onAppear { loginItem.refresh() }
        case .lid:
            form { lidSection }
                .onAppear(perform: refreshWouldFreeze)
                // The preview depends on the toggle, both lists and what is
                // running: recompute on any config change and whenever an
                // app launches or quits. Only while this pane exists.
                .onChange(of: manager.config) { refreshWouldFreeze() }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)) { _ in refreshWouldFreeze() }
                .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)) { _ in refreshWouldFreeze() }
        case .agents:
            form { agentSection }
        case .power:
            form { powerSection }
        case .network:
            form { networkSection }
                .onAppear(perform: refreshHotspotStates)
                .onChange(of: manager.config.rankedHotspots) { refreshHotspotStates() }
        }
    }

    /// A grouped form at the window's width, as tall as its content, so the
    /// tab controller can size the window to each pane, but no taller than
    /// the screen: a pane that does not fit scrolls.
    private func form<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form(content: content)
            .formStyle(.grouped)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
            } action: { _, height in
                contentHeight = height
            }
            .frame(width: 540, height: min(contentHeight ?? 480, Self.maxPaneHeight))
    }

    /// The screen's usable height less the title bar and the tab toolbar.
    private static var maxPaneHeight: CGFloat {
        max(320, (NSScreen.main?.visibleFrame.height ?? 900) - 120)
    }

    // MARK: Bindings

    private func bind<T: Equatable>(_ keyPath: WritableKeyPath<Config, T>) -> Binding<T> {
        Binding(
            get: { manager.config[keyPath: keyPath] },
            set: { value in
                guard manager.config[keyPath: keyPath] != value else { return }
                manager.config[keyPath: keyPath] = value
                save()
            }
        )
    }

    private func save() {
        do {
            try manager.store.saveConfig(manager.config)
        } catch {
            Log.error("could not save config: \(error.localizedDescription)")
        }
    }

    private func update(_ change: (inout Config) -> Void) {
        var c = manager.config
        change(&c)
        guard c != manager.config else { return }
        manager.config = c
        save()
    }

    /// The floor steppers go through the Config setters, which move the
    /// other floor when the two would cross.
    private var lowPowerFloor: Binding<Int> {
        Binding(get: { manager.config.lowPowerFloor }, set: { v in update { $0.setLowPowerFloor(v) } })
    }

    private var endFloor: Binding<Int> {
        Binding(get: { manager.config.endFloor }, set: { v in update { $0.setEndFloor(v) } })
    }

    // MARK: General

    private var sessionSection: some View {
        Section {
            ForEach(manager.config.presets, id: \.self) { p in
                HStack {
                    Text(chipLabel(for: p))
                        .monospacedDigit()
                    if p == manager.config.defaultPreset {
                        Badge("Default")
                    }
                    Spacer()
                    removeButton {
                        update { $0.presets.removeAll { $0 == p } }
                    }
                }
            }
            HStack {
                TextField("Add preset", text: $newPreset, prompt: Text("30m, 2h, 1h30m, 3d"))
                    .labelsHidden()
                    .onSubmit(addPreset)
                    .onChange(of: newPreset) { presetError = nil }
                Button("Add", action: addPreset)
                    .disabled(DurationParser.seconds(from: newPreset) == nil)
            }
            if let presetError {
                Text(presetError).font(.caption).foregroundStyle(.red)
            }
            Picker("Default preset", selection: bind(\.defaultPreset)) {
                ForEach(manager.config.presets, id: \.self) { p in
                    Text(chipLabel(for: p)).tag(p)
                }
                if !manager.config.presets.contains(manager.config.defaultPreset) {
                    Text(chipLabel(for: manager.config.defaultPreset)).tag(manager.config.defaultPreset)
                }
            }
            LabeledContent("Maximum session") {
                Text(chipLabel(for: manager.config.maxDuration)).monospacedDigit()
            }
        } header: {
            Text("Presets")
        }
    }

    private func addPreset() {
        guard let s = DurationParser.seconds(from: newPreset) else { return }
        guard s <= manager.config.maxDuration else {
            presetError = "Presets cannot exceed \(chipLabel(for: manager.config.maxDuration))."
            return
        }
        presetError = nil
        update {
            if !$0.presets.contains(s) {
                $0.presets.append(s)
                $0.presets.sort()
            }
        }
        newPreset = ""
    }

    private var appSection: some View {
        Section("App") {
            Toggle("Launch at login", isOn: launchAtLogin)
            loginItemNote
            LabeledContent("Config file") {
                HStack(spacing: 6) {
                    Text(manager.paths.configFile.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([manager.paths.configFile])
                    } label: {
                        Image(systemName: "arrow.right.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Show in Finder")
                    .accessibilityLabel("Show config file in Finder")
                }
            }
            if LidSimulationBuild.isCompiledIn {
                Text(LidSimulationBuild.marker)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// The switch shows what macOS has on file (`LoginItem.isRegistered`:
    /// enabled or waiting for approval), so a registration that an upgrade
    /// dropped reads as off even while config.json still says on, and a
    /// pending one can be withdrawn by turning the switch off; the note
    /// below explains the state.
    private var launchAtLogin: Binding<Bool> {
        Binding(
            get: { loginItem.isRegistered },
            set: { on in
                // Persist only what macOS accepted; a refused change leaves
                // the flag as it was and its error on screen.
                update { config in _ = loginItem.set(on, config: &config) }
            }
        )
    }

    /// One line under the switch: the last error, a pending approval with
    /// the button that opens Login Items, or a flag macOS no longer honours.
    @ViewBuilder
    private var loginItemNote: some View {
        if let error = loginItem.error {
            Text("Login item: \(error)").font(.caption).foregroundStyle(.red)
        } else if loginItem.needsApproval {
            HStack {
                Text("Waiting for approval in System Settings > General > Login Items. Turn the switch off to withdraw it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Login Items") { loginItem.openLoginItems() }
            }
        } else if manager.config.launchAtLogin, !loginItem.isRegistered {
            Text("Login item: macOS reports it \(loginItem.status.description). Turn the switch on to register it again.")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    // MARK: Lid close

    /// Under the mute toggle and in the README. Apple Platform Security,
    /// "Hardware microphone disconnect".
    static let microphoneNote = "On Mac laptops with Apple silicon or a T2 chip, closing the lid disconnects the built-in microphone in hardware. Recording a meeting with the lid closed needs AirPods or an external mic."

    private var lidSection: some View {
        Group {
            // The one-time lid-close update, for a user who has
            // notifications turned off. Stays until dismissed.
            if let notice = manager.config.lidCloseDefaultsNotice {
                Section {
                    HStack(alignment: .firstTextBaseline) {
                        Label {
                            Text(notice.settingsLine)
                        } icon: {
                            Image(systemName: "info.circle.fill").foregroundStyle(.tint)
                        }
                        Spacer()
                        Button("Dismiss") { manager.dismissLidCloseNotice() }
                    }
                }
            }
            Section {
                Toggle(isOn: bind(\.darkenDisplayOnLidClose)) {
                    Text("Turn off the display and keyboard backlight")
                    Text("Both levels are saved and restored when the lid opens. If Insomnia is not running then, press the brightness-up key.")
                }
                ForEach(manager.darkenRefusals, id: \.self) { reason in
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Toggle(isOn: bind(\.muteOnLidClose)) {
                    Text("Mute audio on lid close")
                    Text(Self.microphoneNote)
                }
                Toggle(isOn: bind(\.lowPowerOnLidClose)) {
                    Text("Low Power Mode while the lid is closed")
                }
                // A floor input: apply it now if the lid is already closed.
                .onChange(of: manager.config.lowPowerOnLidClose) { manager.services?.reevaluateFloors() }
            } header: {
                Text("When the lid closes")
            }
            Section {
                bundleList(
                    items: manager.config.freezeList,
                    newValue: $newFreezeBundle,
                    add: { id in update { if !$0.freezeList.contains(id) { $0.freezeList.append(id) } } },
                    remove: { id in update { $0.freezeList.removeAll { $0 == id } } }
                )
            } header: {
                Text("Freeze while the lid is closed")
            } footer: {
                Text("Listed apps are stopped with SIGSTOP when the lid closes and resumed when it opens. Agent apps are never frozen.")
            }
            Section {
                Toggle(isOn: bind(\.freezeAllApps)) {
                    Text("Freeze every other app while the lid is closed")
                    Text(wouldFreezeText)
                }
                Toggle(isOn: bind(\.dockerRule)) {
                    Text("Pause Docker Desktop when no containers are running")
                    Text("Checked again right before the pause; a container that starts in that last moment is paused with it.")
                }
            } header: {
                Text("Automatic freezing")
            } footer: {
                Text("Both are off by default. \"Freeze every other app\" stops every other Dock app except agent apps, Apple apps, Docker Desktop and protected apps: editors, terminals, browsers, AI apps, password managers, local databases, Tailscale, local model servers, and meeting, recording and dictation apps such as Zoom, Teams, Webex, Wispr Flow, Granola, Otter, OBS and Loom.")
            }
        }
    }

    private var agentSection: some View {
        Group {
            Section {
                bundleList(
                    items: manager.config.agentList,
                    newValue: $newAgentBundle,
                    add: { id in update { if !$0.agentList.contains(id) { $0.agentList.append(id) } } },
                    remove: { id in update { $0.agentList.removeAll { $0 == id } } }
                )
            } header: {
                Text("Never throttle or freeze")
            } footer: {
                Text("Editors, AI apps, terminals, browsers, password managers, local databases, Tailscale, local model servers, and meeting, recording and dictation apps are protected from automatic freezing even when not listed. Adding one to the freeze list overrides that.")
            }
            Section {
                Toggle(isOn: bind(\.disableAppNapForAgents)) {
                    Text("Turn App Nap off for these apps during a session")
                    Text("Writes NSAppSleepDisabled = YES into each listed app's preferences when a session starts, and puts the previous value back when it ends.")
                }
            }
        }
    }

    private var wouldFreezeText: String {
        guard manager.config.freezeAllApps else { return "Would freeze now: the list above only" }
        return wouldFreeze.isEmpty ? "Would freeze now: nothing else" : "Would freeze now: \(wouldFreeze.joined(separator: ", "))"
    }

    /// Same planner as the lid-close action, over the apps running now.
    private func refreshWouldFreeze() {
        let selfId = Bundle.main.bundleIdentifier ?? Paths.bundleIdentifier
        wouldFreeze = FreezePlanner.automaticCandidates(config: manager.config, apps: Freezer.runningApps(), selfBundleId: selfId).map(\.name)
    }

    // MARK: Power

    private var powerSection: some View {
        Group {
            Section {
                Stepper(value: lowPowerFloor, in: 0...100, step: Config.floorStep) {
                    LabeledContent("Low Power Mode below", value: "\(manager.config.lowPowerFloor)%")
                }
                Stepper(value: endFloor, in: 0...Config.maxEndFloor, step: Config.floorStep) {
                    LabeledContent("End session below", value: "\(manager.config.endFloor)%")
                }
            } header: {
                Text("Battery")
            } footer: {
                Text("0 turns the battery end off. The end floor stays below the Low Power Mode floor; moving one onto the other moves it along.")
            }
            Section {
                Toggle(isOn: bind(\.thermalRules)) {
                    Text("Thermal rules")
                    Text("Low Power Mode when the Mac runs hot, and the session ends when it gets critical.")
                }
            } header: {
                Text("Thermal")
            }
        }
    }

    // MARK: Network

    private var networkSection: some View {
        Group {
            Section {
                let ranked = manager.config.rankedHotspots
                if ranked.isEmpty {
                    Text("No networks yet")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(ranked.enumerated()), id: \.element) { index, ssid in
                    hotspotRow(ssid, rank: index, count: ranked.count)
                }
                HStack {
                    TextField("Network name", text: $newHotspotSSID, prompt: Text("Network name"))
                        .labelsHidden()
                        .onChange(of: newHotspotSSID) { hotspotError = nil }
                        .disabled(savingHotspot == "")
                    SecureField("Password", text: $newHotspotPassword, prompt: Text("Password"))
                        .labelsHidden()
                        .onSubmit(addHotspot)
                        .disabled(savingHotspot == "")
                    Button(savingHotspot == "" ? "Adding\u{2026}" : "Add", action: addHotspot)
                        .disabled(!canAddHotspot)
                }
                if let hotspotError {
                    Text(hotspotError).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Fallback networks")
            } footer: {
                Text("When Wi-Fi drops during a session, Insomnia tries these in order and joins the first one in range. Passwords are kept in the login keychain, readable without a prompt only by the build of Insomnia that saved them; after a reinstall, set them again.")
            }
            Section {
                // macOS has no when-in-use grant for Mac apps: the grant is
                // recorded as Location Services access for Insomnia.
                LabeledContent {
                    HStack {
                        Text(locationPermission.statusDescription)
                        if locationPermission.isDenied {
                            Button("Open Location Services") {
                                locationPermission.openLocationServicesSettings()
                            }
                        }
                    }
                } label: {
                    Text("Location access")
                    Text("macOS records this as Location Services access for Insomnia. It is used only to read Wi-Fi network names and find these networks; Insomnia never requests your location.")
                }
            }
            Section {
                Stepper(value: nudgeSeconds, in: 10...900, step: 10) {
                    LabeledContent("Nudge after", value: "\(Int(manager.config.nudgeThreshold)) s offline")
                }
                LabeledContent {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(TmuxNudge.markCommand(), forType: .string)
                    }
                } label: {
                    Text(TmuxNudge.markCommand())
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                    Text("Only a pane marked with this command is nudged. Mark a dedicated pane, not one you type in.")
                }
                Toggle(isOn: bind(\.tmuxNudgePressesEnter)) {
                    Text("Press Enter after \"continue\"")
                    Text("Enter submits whatever is already typed in the pane, even an unfinished line. When off, \"continue\" is typed and nothing submits it.")
                }
                ForEach(manager.config.tmuxTargets, id: \.self) { t in
                    HStack {
                        Text(t).font(.system(.body, design: .monospaced))
                        Spacer()
                        removeButton {
                            update { $0.tmuxTargets.removeAll { $0 == t } }
                        }
                    }
                }
                HStack {
                    TextField("tmux target", text: $newTmuxTarget, prompt: Text("session:window.pane"))
                        .labelsHidden()
                        .onSubmit(addTmuxTarget)
                    Button("Add", action: addTmuxTarget)
                        .disabled(newTmuxTarget.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("tmux nudge")
            } footer: {
                Text("After that long offline, Insomnia types \"continue\" into each pane listed here.")
            }
        }
    }

    private var nudgeSeconds: Binding<Int> {
        Binding(
            get: { Int(manager.config.nudgeThreshold) },
            set: { seconds in update { $0.nudgeThreshold = TimeInterval(seconds) } }
        )
    }

    // MARK: Fallback networks

    /// One ranked network: its rank, name and password state, and the
    /// buttons to set its password, move it and remove it.
    private func hotspotRow(_ ssid: String, rank: Int, count: Int) -> some View {
        let state = Self.passwordState(
            checked: hotspotStates[ssid],
            reported: manager.services?.status.hotspotPasswordReports.first { $0.ssid == ssid }?.problem
        )
        return HStack(spacing: 10) {
            Text("\(rank + 1)")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(ssid)
                Text(state.text)
                    .font(.caption)
                    .foregroundStyle(state.isProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            Spacer()
            iconButton("key", help: "Set password") {
                editorPassword = ""
                editorError = nil
                passwordEditor = ssid
            }
            .popover(isPresented: Binding(get: { passwordEditor == ssid }, set: { if !$0 { passwordEditor = nil } })) {
                passwordPopover(for: ssid)
            }
            iconButton("chevron.up", help: "Move up") { moveHotspot(ssid, by: -1) }
                .disabled(rank == 0)
            iconButton("chevron.down", help: "Move down") { moveHotspot(ssid, by: 1) }
                .disabled(rank == count - 1)
            removeButton { removeHotspot(ssid) }
        }
    }

    private func passwordPopover(for ssid: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Password for \u{201C}\(ssid)\u{201D}")
                .font(.headline)
            SecureField("Password", text: $editorPassword)
                .frame(width: 240)
                .onSubmit { savePassword(for: ssid) }
            if let editorError {
                Text(editorError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(width: 240, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Cancel") { passwordEditor = nil }
                    .keyboardShortcut(.cancelAction)
                Button(savingHotspot == ssid ? "Saving\u{2026}" : "Save") { savePassword(for: ssid) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(editorPassword.isEmpty || savingHotspot != nil)
            }
        }
        .padding(14)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private var canAddHotspot: Bool {
        !HotspotSSID.normalized(newHotspotSSID).isEmpty && !newHotspotPassword.isEmpty && savingHotspot == nil
    }

    /// Saves the typed password, then puts the network last on the list.
    /// Nothing joins the list until its password is in the keychain.
    private func addHotspot() {
        let ssid = HotspotSSID.normalized(newHotspotSSID)
        let password = newHotspotPassword
        guard canAddHotspot else { return }
        guard !manager.config.rankedHotspots.contains(ssid) else {
            hotspotError = "\u{201C}\(ssid)\u{201D} is already on the list. Use its key button to change the password."
            return
        }
        savingHotspot = ""
        hotspotError = nil
        locationPermission.requestWhenInUse()
        Task {
            let failure = await Self.storePassword(password, for: ssid, in: secrets)
            savingHotspot = nil
            if let failure {
                hotspotError = failure
                return
            }
            update { config in
                let ranked = config.rankedHotspots
                if !ranked.contains(ssid) { config.hotspots = ranked + [ssid] }
            }
            hotspotStates[ssid] = .saved
            manager.services?.hotspotPasswordChanged(ssid: ssid)
            newHotspotSSID = ""
            newHotspotPassword = ""
        }
    }

    private func savePassword(for ssid: String) {
        let password = editorPassword
        guard !password.isEmpty, savingHotspot == nil else { return }
        savingHotspot = ssid
        editorError = nil
        Task {
            let failure = await Self.storePassword(password, for: ssid, in: secrets)
            savingHotspot = nil
            if let failure {
                if passwordEditor == ssid { editorError = failure }
                return
            }
            // Removed while the save waited: it has no row to update.
            guard manager.config.rankedHotspots.contains(ssid) else { return }
            hotspotStates[ssid] = .saved
            manager.services?.hotspotPasswordChanged(ssid: ssid)
            if passwordEditor == ssid { passwordEditor = nil }
        }
    }

    private func moveHotspot(_ ssid: String, by offset: Int) {
        update { config in
            var ranked = config.rankedHotspots
            guard let from = ranked.firstIndex(of: ssid) else { return }
            let to = from + offset
            guard ranked.indices.contains(to) else { return }
            ranked.swapAt(from, to)
            config.hotspots = ranked
        }
    }

    /// Takes the network off the list, then deletes its saved password.
    /// The failover reads the list before each join, so it stops trying
    /// the network at once.
    private func removeHotspot(_ ssid: String) {
        if passwordEditor == ssid { passwordEditor = nil }
        update { $0.hotspots = $0.rankedHotspots.filter { $0 != ssid } }
        hotspotStates[ssid] = nil
        manager.services?.hotspotPasswordChanged(ssid: ssid)
        Task {
            do {
                try await secrets.delete(ssid)
            } catch {
                Log.error("could not delete a removed fallback network's password: \(error.localizedDescription)")
                hotspotError = "\u{201C}\(ssid)\u{201D} was removed, but its saved password could not be deleted from the login keychain: \(error.localizedDescription)"
            }
        }
    }

    /// Reads each listed network's password without a prompt, for the
    /// state under its name.
    private func refreshHotspotStates() {
        let ranked = manager.config.rankedHotspots
        hotspotStates = hotspotStates.filter { ranked.contains($0.key) }
        for ssid in ranked {
            Task {
                let state = await Self.checkedState { try await secrets.peek(ssid) }
                guard manager.config.rankedHotspots.contains(ssid) else { return }
                hotspotStates[ssid] = state
            }
        }
    }

    /// What a prompt-free read of a saved password says about it.
    static func checkedState(_ read: () async throws -> String?) async -> HotspotPasswordState {
        do {
            return try await read() == nil ? .problem(.missing) : .saved
        } catch let error as KeychainError {
            return .problem(error.problem)
        } catch {
            return .problem(.error(error.localizedDescription))
        }
    }

    /// The state a row shows. A problem the failover hit this session wins
    /// over the window's own read, which may have been before it.
    static func passwordState(checked: HotspotPasswordState?, reported: HotspotPasswordProblem?) -> HotspotPasswordState {
        if let reported { return .problem(reported) }
        return checked ?? .checking
    }

    /// Saves `password` for `ssid`; nil, or the notice saying why not. The
    /// store does the keychain work on `KeychainQueue`, so a save waiting on
    /// a keychain dialog waits there while the main actor (the battery
    /// floor, the deadline timer, End) carries on.
    static func storePassword(_ password: String, for ssid: String, in secrets: any HotspotSecretStore) async -> String? {
        do {
            try await secrets.save(password, for: ssid)
            return nil
        } catch {
            Log.error("could not save a fallback network's password: \(error.localizedDescription)")
            return "Could not save the password: \(error.localizedDescription)"
        }
    }

    private func addTmuxTarget() {
        let t = newTmuxTarget.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        update { if !$0.tmuxTargets.contains(t) { $0.tmuxTargets.append(t) } }
        newTmuxTarget = ""
    }

    // MARK: Bundle id lists

    /// The rows of a list of bundle ids, then a row to add one by id or
    /// from the apps running now.
    @ViewBuilder
    private func bundleList(
        items: [String],
        newValue: Binding<String>,
        add: @escaping (String) -> Void,
        remove: @escaping (String) -> Void
    ) -> some View {
        if items.isEmpty {
            Text("No apps yet")
                .foregroundStyle(.secondary)
        }
        ForEach(items, id: \.self) { id in
            HStack(spacing: 10) {
                Image(nsImage: AppIcons.icon(for: id))
                    .resizable()
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(RunningApps.displayName(for: id))
                    Text(id).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                removeButton { remove(id) }
            }
        }
        let submit = {
            let v = newValue.wrappedValue.trimmingCharacters(in: .whitespaces)
            guard !v.isEmpty else { return }
            add(v)
            newValue.wrappedValue = ""
        }
        HStack {
            TextField("Bundle identifier", text: newValue, prompt: Text("Bundle identifier"))
                .labelsHidden()
                .onSubmit(submit)
            Button("Add", action: submit)
                .disabled(newValue.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            Menu("Running App") {
                let apps = RunningApps.candidates(excluding: items)
                if apps.isEmpty {
                    Text("No other apps running")
                }
                ForEach(apps, id: \.bundleID) { app in
                    Button(app.name) { add(app.bundleID) }
                }
            }
            .fixedSize()
            .help("Add an app that is running now")
        }
    }

    private func removeButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "minus.circle.fill")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Remove")
        .accessibilityLabel("Remove")
    }
}

/// What Settings shows under a fallback network's name.
enum HotspotPasswordState: Equatable, Sendable {
    case checking
    case saved
    case problem(HotspotPasswordProblem)

    var text: String {
        switch self {
        case .checking: "Checking\u{2026}"
        case .saved: "Password saved"
        case let .problem(problem): problem.settingsStatus
        }
    }

    var isProblem: Bool {
        if case .problem = self { return true }
        return false
    }
}

/// A small capsule tag next to a row's title.
private struct Badge: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(.quaternary))
    }
}

/// App icons for the bundle id lists, looked up once per id while the
/// process runs. An app that is not installed gets the generic app icon.
@MainActor
enum AppIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for bundleID: String) -> NSImage {
        if let cached = cache[bundleID] { return cached }
        let icon: NSImage = if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            NSWorkspace.shared.icon(forFile: url.path)
        } else {
            NSWorkspace.shared.icon(for: .applicationBundle)
        }
        cache[bundleID] = icon
        return icon
    }
}

/// Running apps offered by the "Running App" menu: everything with a bundle id
/// that is not Apple's own.
@MainActor
enum RunningApps {
    struct Entry: Hashable {
        let bundleID: String
        let name: String
    }

    static func candidates(excluding: [String]) -> [Entry] {
        let me = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        var out: [Entry] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier, !id.hasPrefix("com.apple."), id != me,
                  app.activationPolicy != .prohibited,
                  !excluding.contains(id), !seen.contains(id) else { continue }
            seen.insert(id)
            out.append(Entry(bundleID: id, name: app.localizedName ?? id))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Name of a running app for a bundle id, or the last path component.
    static func displayName(for bundleID: String) -> String {
        if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }),
           let name = app.localizedName {
            return name
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return url.deletingPathExtension().lastPathComponent
        }
        return bundleID.split(separator: ".").last.map(String.init) ?? bundleID
    }
}
