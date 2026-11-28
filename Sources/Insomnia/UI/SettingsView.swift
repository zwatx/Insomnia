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
    /// The password field, saving, what was saved, and the notice under
    /// the field.
    @State private var hotspot = HotspotPasswordField()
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
                .onAppear(perform: loadPassword)
                // The failover may find the saved password unreadable while
                // the window is open, and an SSID edit makes the notice about
                // another hotspot's item: the notice follows both.
                .onChange(of: manager.services?.status.hotspotPasswordReport) { recheckPassword() }
                .onChange(of: HotspotSSID.normalized(manager.config.hotspotSSID)) { recheckPassword() }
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
                TextField("Hotspot SSID", text: bind(\.hotspotSSID))
                HStack {
                    SecureField("Password", text: Binding(get: { hotspot.password }, set: { hotspot.edit($0) }))
                        .onSubmit(savePassword)
                    Button(hotspot.buttonTitle(ssid: manager.config.hotspotSSID), action: savePassword)
                        .disabled(hotspot.password.isEmpty || hotspot.saving)
                }
                if let notice = hotspot.notice {
                    Text(notice).font(.caption).foregroundStyle(.orange)
                }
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
                    Text("macOS records this as Location Services access for Insomnia. It is used only to read Wi-Fi network names and find the hotspot; Insomnia never requests your location.")
                }
            } header: {
                Text("Hotspot failover")
            } footer: {
                Text("The password is kept in the login keychain, readable without a prompt only by the build of Insomnia that saved it. After a reinstall, enter it again.")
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

    /// Fills the field when the window appears (`loadForField`).
    private func loadPassword() {
        let request = hotspot.startLoad(ssid: manager.config.hotspotSSID)
        Task {
            await Self.loadForField(request, secrets: secrets) {
                hotspot.finishRead($0, ssid: manager.config.hotspotSSID, password: $1.password, notice: $1.notice)
            }
        }
    }

    /// Reads the notice again for the hotspot configured now, without a
    /// prompt and without touching the field.
    private func recheckPassword() {
        recheckPassword(hotspot.startRead(ssid: manager.config.hotspotSSID))
    }

    private func recheckPassword(_ request: HotspotPasswordField.Read) {
        Task {
            await Self.readForField(
                request,
                first: { await recheckedNotice() },
                again: { await recheckedNotice() },
                finish: { hotspot.finishRead($0, ssid: manager.config.hotspotSSID, password: $1.password, notice: $1.notice) }
            )
        }
    }

    private func recheckedNotice() async -> (password: String, notice: String?) {
        let notice = await Self.hotspotNotice(
            reported: manager.services?.status.hotspotPasswordReport,
            ssid: manager.config.hotspotSSID,
            reread: secrets.peek
        )
        return ("", notice)
    }

    /// Loads the saved password into the field, without a keychain prompt.
    /// An item this build may not read leaves the field empty and says
    /// why, so the user re-enters it; saving then replaces the item (see
    /// `KeychainStore`). The read can wait behind a save, so a field
    /// edited meanwhile is kept, even one typed in and emptied again, and
    /// a password read for an SSID edited away meanwhile is not shown: the
    /// SSID configured now is read instead. That read is a peek: the
    /// account a later save moves the password from stays the one the
    /// window loaded, as it does for any SSID edit, so the old SSID's item
    /// is still removed.
    static func loadForField(
        _ request: HotspotPasswordField.Read,
        secrets: any HotspotSecretStore,
        finish: @MainActor (HotspotPasswordField.Read, (password: String, notice: String?)) -> HotspotPasswordField.ReadAnswer
    ) async {
        await readForField(
            request,
            first: { await loadedPassword(secrets.load) },
            again: { await loadedPassword(secrets.peek) },
            finish: finish
        )
    }

    /// Runs a load or recheck for the field: `first` reads, and `finish`
    /// takes the answer. While the SSID was edited during the read,
    /// `finish` drops the answer, and `again` reads the SSID configured
    /// now, until an answer is used or dropped.
    static func readForField(
        _ request: HotspotPasswordField.Read,
        first: @MainActor () async -> (password: String, notice: String?),
        again: @MainActor () async -> (password: String, notice: String?),
        finish: @MainActor (HotspotPasswordField.Read, (password: String, notice: String?)) -> HotspotPasswordField.ReadAnswer
    ) async {
        var answer = await first()
        var request = request
        while case let .readAgain(next) = finish(request, answer) {
            request = next
            answer = await again()
        }
    }

    /// A prompt-free load: the password for the field, or an empty field
    /// and a notice saying why it cannot be shown.
    static func loadedPassword(_ load: () async throws -> String?) async -> (password: String, notice: String?) {
        do {
            return (try await load() ?? "", nil)
        } catch let error as KeychainError {
            return ("", error.problem.settingsNotice)
        } catch {
            return ("", HotspotPasswordProblem.error(error.localizedDescription).settingsNotice)
        }
    }

    /// The notice under the password field for the hotspot `ssid`
    /// configured now. A problem the failover reports about that hotspot
    /// shows as it is. A report about another SSID, one edited away since,
    /// does not apply, and a cleared report is not taken as "readable": it
    /// also clears when the session ends. Then the keychain is read again,
    /// without a prompt, and the notice says what that read finds. The
    /// field is left as the user has it, and the reread is a peek: a load
    /// would make an SSID typed since then the account a save moves the
    /// password from, and the old SSID's item would stay behind.
    static func hotspotNotice(reported: HotspotPasswordReport?, ssid: String, reread: () async throws -> String?) async -> String? {
        if let problem = reported?.problem(for: ssid) { return problem.settingsNotice }
        return await loadedPassword(reread).notice
    }

    /// Saves, or clears for an empty field. The button shows "Saving..."
    /// until the keychain answers; one save at a time.
    private func savePassword() {
        guard hotspot.startSave() else { return }
        if !HotspotSSID.normalized(manager.config.hotspotSSID).isEmpty {
            locationPermission.requestWhenInUse()
        }
        let password = hotspot.password
        Task {
            let outcome = await Self.storePassword(password, in: secrets)
            let recheck = hotspot.finishSave(outcome, ssid: manager.config.hotspotSSID)
            // The failover's report first, so the recheck reads it as the
            // save left it.
            Self.passwordStored(outcome, configuredSSID: manager.config.hotspotSSID, services: manager.services)
            if let recheck { recheckPassword(recheck) }
        }
    }

    /// A save or clear answered. The failover's report goes, and the next
    /// outage notifies afresh, unless the report is about the hotspot
    /// configured now and the save neither stored for it nor removed its
    /// item (`HotspotPasswordReport.stands`).
    static func passwordStored(_ outcome: HotspotStoreOutcome, configuredSSID: String, services: AppServices?) {
        guard case let .stored(stored) = outcome else { return }
        services?.hotspotPasswordChanged(stored.change, configuredSSID: configuredSSID)
    }

    /// Saves `password`, or clears the saved one when it is empty, and
    /// returns what was stored under which SSID and which loaded account
    /// it removed, or the notice for a failure. The store does the keychain work on `KeychainQueue`, so a
    /// save waiting on a keychain dialog waits there while the main actor
    /// (the battery floor, the deadline timer, End) carries on.
    static func storePassword(_ password: String, in secrets: any HotspotSecretStore) async -> HotspotStoreOutcome {
        do {
            let change = if password.isEmpty {
                try await secrets.delete()
            } else {
                try await secrets.save(password)
            }
            return .stored(.init(ssid: change.ssid, password: password, removed: change.removed))
        } catch {
            Log.error("could not save hotspot password: \(error.localizedDescription)")
            return .failed(notice: "Could not save the hotspot password: \(error.localizedDescription)")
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
