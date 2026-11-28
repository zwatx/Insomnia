import SwiftUI

/// What the panel asks the controller to do.
struct SessionPanelActions {
    var start: (TimeInterval) -> Void
    var extend: (TimeInterval) -> Void
    var end: () -> Void
    var openSettings: () -> Void
    var quit: () -> Void
    var relaunchBrowser: (ThrottledBrowser) -> Void
    var stopWaitingForOutput: (SavedAudioOutput) -> Void
    /// The content's size changed; the panel follows it.
    var resize: (CGSize) -> Void
}

/// The panel under the status item: what the session is doing, the
/// controls to start, extend or end it, what the Mac reports, and the way
/// to Settings and Quit.
struct SessionPanelView: View {
    let model: MenuBarModel
    let manager: SessionManager
    let status: any StatusSource
    let actions: SessionPanelActions

    /// The durations offered for adding time to a running session.
    static let extendChoices: [TimeInterval] = [15 * 60, 3600, 4 * 3600]
    static let width: CGFloat = 320

    @Environment(\.accessibilityReduceMotion) private var reduceMotionEnv
    @State private var custom = ""
    @State private var customOpen = false
    @FocusState private var customFocused: Bool
    /// Return was pressed on text that is not a duration.
    @State private var showFormatHint = false

    private var reduceMotion: Bool { reduceMotionEnv || Motion.reduceMotion }
    private var starting: Bool { model.phase == .starting }
    /// A confirmed session, and the phase agrees: the phase can lag the
    /// manager by a hop when a session ends.
    private var running: Bool { manager.isActive && model.phase == .running }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 14)
            Group {
                if running || starting {
                    sessionSection
                } else {
                    startSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            // Its own view, so the countdown's once-a-second redraw of this
            // body does not re-read the battery each second.
            PanelStatusSection(manager: manager, status: status, actions: actions)
            if running {
                HoldToEndButton(reduceMotion: reduceMotion, action: actions.end)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
            }
            Divider()
                .padding(.horizontal, 12)
            footer
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .animation(Motion.base(reduceMotion: reduceMotion), value: running)
        .animation(Motion.base(reduceMotion: reduceMotion), value: customOpen)
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { size in
            actions.resize(size)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 12) {
            EyeMarkView(isRunning: running || starting, reduceMotion: reduceMotion, size: 24)
                .frame(width: 40, height: 40)
                .background(Circle().fill(.quaternary))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        if starting { return "Starting\u{2026}" }
        return running ? "Keeping your Mac awake" : "Insomnia"
    }

    private var subtitle: String {
        if starting { return "Arming recovery and disabling sleep" }
        if running, let endsAt = manager.session?.endsAt {
            return "Until \(Self.endTime(endsAt, now: manager.now))"
        }
        return "Your Mac sleeps as usual"
    }

    /// "2:32 AM", "tomorrow, 2:32 AM", "Sat, 2:32 AM" or "Dec 5, 2:32 AM".
    static func endTime(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow, \(time)"
        }
        if date.timeIntervalSince(now) < 6 * 86400 {
            return "\(date.formatted(.dateTime.weekday(.abbreviated))), \(time)"
        }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(time)"
    }

    // MARK: Running

    private var countdown: String {
        StatusRootView.countdownText(pending: model.pendingCountdown, live: manager.countdownText, phase: model.phase)
    }

    /// The share of the session still to run, 1 at the start and 0 at the end.
    private var remainingFraction: Double {
        guard let session = manager.session else { return starting ? 1 : 0 }
        let total = session.endsAt.timeIntervalSince(session.startedAt)
        guard total > 0 else { return 0 }
        // Read on every countdown tick: `countdown` above is read in the same
        // body, so the view redraws once a second while the session runs.
        return min(max(session.remaining(at: manager.now) / total, 0), 1)
    }

    private var sessionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text(countdown)
                    .font(.system(size: 40, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .animation(Motion.tick(reduceMotion: reduceMotion), value: countdown)
                    .opacity(starting ? 0.55 : 1)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .accessibilityLabel(starting ? "Starting" : "\(countdown) left")
                ProgressView(value: remainingFraction)
                    .progressViewStyle(.linear)
                    .tint(Color.accentColor)
                    .opacity(starting ? 0.4 : 1)
                    .accessibilityHidden(true)
            }
            if running, let session = manager.session {
                let room = Self.extendRoom(session: session, now: manager.now, maxDuration: manager.config.maxDuration)
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("Add time")
                    HStack(spacing: 6) {
                        ForEach(Self.extendChoices, id: \.self) { seconds in
                            Button("+\(chipLabel(for: seconds))") { actions.extend(seconds) }
                                .buttonStyle(ChipStyle())
                                // An amount past the 30-day cap would be cut short.
                                .disabled(seconds > room)
                                .accessibilityLabel("Add \(Self.spokenDuration(seconds))")
                        }
                        Button {
                            customOpen.toggle()
                            customFocused = customOpen
                        } label: {
                            Image(systemName: customOpen ? "chevron.up" : "ellipsis")
                        }
                        .buttonStyle(ChipStyle(selected: customOpen))
                        .help("Add a custom amount")
                        .accessibilityLabel("Custom amount")
                    }
                    if customOpen {
                        customField(verb: "Add", defaultPreset: nil, limit: room, limitText: "more", perform: actions.extend)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
        }
    }

    /// How much an extension can still add: the session never ends more
    /// than `maxDuration` from now (`SessionMath.extended`).
    static func extendRoom(session: Session, now: Date, maxDuration: TimeInterval) -> TimeInterval {
        max(0, now.addingTimeInterval(maxDuration).timeIntervalSince(session.endsAt))
    }

    /// "15 minutes", "1 hour", "2 days, 4 hours": what VoiceOver reads for
    /// a chip whose label is the short form.
    static func spokenDuration(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        return formatter.string(from: seconds) ?? chipLabel(for: seconds)
    }

    // MARK: Idle

    private var startSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Stay awake for")
            let maxDuration = manager.config.maxDuration
            let defaultPreset = manager.config.defaultPreset
            let presets = manager.config.presets.filter { $0 > 0 && $0 <= maxDuration }
            if !presets.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(presets, id: \.self) { seconds in
                        let isDefault = seconds == defaultPreset
                        Button(chipLabel(for: seconds)) { actions.start(seconds) }
                            .buttonStyle(ChipStyle(selected: isDefault))
                            .help(isDefault ? "Default: press Return in the field below" : chipLabel(for: seconds))
                            .accessibilityLabel(Self.spokenDuration(seconds))
                            .accessibilityValue(isDefault ? "Default" : "")
                            .accessibilityAddTraits(isDefault ? .isSelected : [])
                    }
                }
            }
            customField(
                verb: "Start",
                defaultPreset: defaultPreset > 0 && defaultPreset <= maxDuration ? defaultPreset : nil,
                limit: maxDuration,
                limitText: "",
                perform: actions.start
            )
            if let error = model.startError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        // Typing a time is the quick path: the field takes the keys as soon
        // as the panel opens (it is key anyway).
        .onAppear { customFocused = true }
    }

    // MARK: Custom duration

    /// What Return or the button does with the field as it stands.
    enum CustomEntry: Equatable {
        case run(TimeInterval)
        /// Not a duration: say which forms are.
        case invalid
        /// More than `limit` allows.
        case tooLong
        /// Empty, with no default to fall back on.
        case empty
    }

    /// Empty text starts the default preset where there is one (starting,
    /// not extending), so the common case is one keystroke.
    static func customEntry(text: String, defaultPreset: TimeInterval?, limit: TimeInterval) -> CustomEntry {
        if text.trimmingCharacters(in: .whitespaces).isEmpty {
            return defaultPreset.map { .run($0) } ?? .empty
        }
        guard let seconds = DurationParser.seconds(from: text) else { return .invalid }
        return seconds > limit ? .tooLong : .run(seconds)
    }

    private func customField(
        verb: String,
        defaultPreset: TimeInterval?,
        limit: TimeInterval,
        limitText: String,
        perform: @escaping (TimeInterval) -> Void
    ) -> some View {
        let entry = Self.customEntry(text: custom, defaultPreset: defaultPreset, limit: limit)
        let submit = {
            switch entry {
            case let .run(seconds):
                perform(seconds)
                custom = ""
                showFormatHint = false
            case .invalid:
                showFormatHint = true
            case .tooLong, .empty:
                break
            }
        }
        let prompt = defaultPreset.map { "Custom, or Return for \(chipLabel(for: $0))" } ?? "Custom: 45m, 2h30m, 3d"
        let limitLabel = limitText.isEmpty ? Self.spokenDuration(limit) : "\(Self.spokenDuration(limit)) \(limitText)"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("Custom duration", text: $custom, prompt: Text(prompt))
                    .textFieldStyle(.roundedBorder)
                    .focused($customFocused)
                    .onSubmit(submit)
                    .onChange(of: custom) { showFormatHint = false }
                Button(verb, action: submit)
                    .buttonStyle(.borderedProminent)
                    .disabled(entry == .empty || entry == .tooLong)
            }
            if showFormatHint, entry == .invalid {
                Text("Use minutes, hours or days: 45m, 2h30m, 3d")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if entry == .tooLong {
                Text("Up to \(limitLabel)")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 2) {
            Button(action: actions.openSettings) {
                Label("Settings\u{2026}", systemImage: "gearshape")
            }
            .keyboardShortcut(",", modifiers: .command)
            Spacer(minLength: 0)
            Button(action: actions.quit) {
                Label("Quit", systemImage: "power")
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .buttonStyle(FooterStyle())
    }

    /// The menu marks warnings with a leading sign; the panel draws an icon.
    static func withoutWarningSign(_ title: String) -> String {
        guard title.hasPrefix("\u{26A0}") else { return title }
        return String(title.dropFirst()).trimmingCharacters(in: .whitespaces)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

/// The right-click menu's status block, as rows: the same lines and the
/// same actions, so the two never disagree. Nothing when there is nothing
/// to say.
private struct PanelStatusSection: View {
    let manager: SessionManager
    let status: any StatusSource
    let actions: SessionPanelActions

    var body: some View {
        let lines = Self.lines(manager: manager, status: status)
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, item in
                    row(item)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.6)))
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    static func lines(manager: SessionManager, status: any StatusSource) -> [StatusMenu.Item] {
        StatusItemController.menuItems(manager: manager, status: status).filter { item in
            switch item.kind {
            case .separator, .settings, .quit: false
            default: true
            }
        }
    }

    @ViewBuilder
    private func row(_ item: StatusMenu.Item) -> some View {
        switch item.kind {
        case .info:
            Text(item.title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .warning:
            Label {
                Text(SessionPanelView.withoutWarningSign(item.title))
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            .font(.caption)
        case let .relaunchBrowser(browser):
            Button(item.title) { actions.relaunchBrowser(browser) }
                .controlSize(.small)
        case let .stopWaitingForOutput(waiting):
            Button(item.title) { actions.stopWaitingForOutput(waiting) }
                .controlSize(.small)
        case .separator, .settings, .quit:
            EmptyView()
        }
    }
}

/// A duration chip: a small rounded button that fills on hover and press,
/// and carries the accent when selected (the default preset, an open
/// custom field).
private struct ChipStyle: ButtonStyle {
    var selected = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .font(.callout.weight(.medium))
            .monospacedDigit()
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 28)
            .padding(.horizontal, 6)
            .foregroundStyle(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary))
            .background(shape.fill(fill(pressed: configuration.isPressed)))
            .overlay(shape.strokeBorder(selected ? Color.accentColor.opacity(0.55) : .clear, lineWidth: 1))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.4)
            .onHover { hovering = $0 }
    }

    private func fill(pressed: Bool) -> AnyShapeStyle {
        if selected { return AnyShapeStyle(Color.accentColor.opacity(pressed ? 0.28 : hovering ? 0.22 : 0.15)) }
        if pressed { return AnyShapeStyle(.tertiary) }
        return AnyShapeStyle(hovering ? .quaternary : .quinary)
    }
}

/// Settings and Quit: borderless rows that highlight on hover, like menu
/// items.
private struct FooterStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout)
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(configuration.isPressed ? AnyShapeStyle(.tertiary) : hovering ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear))
            )
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
