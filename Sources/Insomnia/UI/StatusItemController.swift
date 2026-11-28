import AppKit
import SwiftUI

/// Owns the NSStatusItem and drives every state change of the menu bar UI.
///
/// The status bar button hosts a SwiftUI view (the mark, and the countdown
/// while a session runs), and the item's length is written once to
/// whatever that view fits into (`StatusWidthWriter`). A click opens the
/// panel (`SessionPanel`), which holds every control; a right click opens
/// the quick NSMenu.
@MainActor
final class StatusItemController: NSObject {
    /// Builds the width writer over `apply` (which sets the item's length);
    /// tests inject one that records every write.
    typealias WidthWriterFactory = @MainActor (_ apply: @escaping (CGFloat) -> Void) -> StatusWidthWriter

    let manager: SessionManager
    let status: any StatusSource
    let model = MenuBarModel()
    let reminder = ReminderScheduler()
    /// Opens the settings window. Injected because the window is owned by the
    /// app delegate, which outlives any one status item.
    private let showSettings: () -> Void
    private let makeWidthWriter: WidthWriterFactory?
    /// Asks before a browser is quit for a relaunch; true means go ahead.
    /// Injected so tests never see the NSAlert.
    private let confirmRelaunch: @MainActor (String) -> Bool
    /// What the projected countdown reads the time from. Tests inject the
    /// manager's fake clock so the text does not depend on when the tick
    /// happens to run.
    private let clock: @Sendable () -> Date

    private let statusItem: NSStatusItem
    private var hostingView: StatusHostingView?
    private var widthWriter: StatusWidthWriter?

    /// The open panel; nil while closed, so a closed panel holds nothing.
    private(set) var panel: SessionPanel?
    /// Watches for clicks in other apps while the panel is open.
    private var outsideClickMonitor: Any?
    /// When the panel was last dismissed from outside (it lost key, or a
    /// click landed in another app). The click on the status item that
    /// caused that must not reopen it straight away.
    private var panelDismissedAt: Date?
    /// 1 Hz redraw of the projected countdown while a start is pending, so
    /// it does not sit frozen for the seconds the recovery agent and pmset
    /// take and then jump on confirmation.
    private var pendingTick: Timer?
    var pendingTickArmed: Bool { pendingTick != nil }
    /// Identifies the run whose completion is allowed to touch the UI. The
    /// manager answers in order, so an older completion can land while a
    /// newer run is still pending (extend, then extend again); it must not
    /// clear what the newer one is showing.
    private var startGeneration = 0
    /// The width the status item is heading for.
    private(set) var widthTarget: CGFloat = 0
    /// How many times the width target has changed. The layout is meant to
    /// change once per phase change; tests pin that.
    private(set) var widthTargetChangeCount = 0
    /// The width the hosting view is laid out at (the widest content it has held).
    var hostWidth: CGFloat { hostingView?.frame.width ?? 0 }

    /// Autosave name so macOS remembers where the user drags the item.
    static let autosaveName = "insomnia.status"

    init(
        manager: SessionManager,
        status: any StatusSource,
        showSettings: @escaping () -> Void,
        makeWidthWriter: WidthWriterFactory? = nil,
        confirmRelaunch: (@MainActor (String) -> Bool)? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.manager = manager
        self.status = status
        self.showSettings = showSettings
        self.makeWidthWriter = makeWidthWriter
        self.confirmRelaunch = confirmRelaunch ?? Self.askBeforeRelaunch
        self.clock = clock
        Self.seedPreferredPositionIfNeeded()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = Self.autosaveName
        statusItem.behavior = [.terminationOnRemoval]
        super.init()
        installHostingView()
        observeManager()
    }

    // MARK: Status item

    /// New status items are appended at the left of the existing group. On a
    /// crowded menu bar (notch Macs) that lands in the hidden overflow, so the
    /// item exists but is never seen. Seed a position near the right end the
    /// first time only; after that macOS keeps whatever the user drags to.
    static func seedPreferredPositionIfNeeded(defaults: UserDefaults = .standard) {
        let key = "NSStatusItem Preferred Position \(autosaveName)"
        guard defaults.object(forKey: key) == nil else { return }
        defaults.set(40, forKey: key)
    }

    private func installHostingView() {
        guard let button = statusItem.button else { return }
        let apply: (CGFloat) -> Void = { [statusItem] width in statusItem.length = width }
        widthWriter = makeWidthWriter?(apply) ?? StatusWidthWriter(apply: apply)
        let root = StatusRootView(
            model: model,
            manager: manager,
            onTap: { [weak self] in self?.iconTapped() },
            onWidthChange: { [weak self] w in self?.widthChanged(w) }
        )
        let host = Self.makeHostingView(root)
        host.onRightMouseDown = { [weak self] in self?.showMenu() }
        host.translatesAutoresizingMaskIntoConstraints = true
        // The height follows the button; the width is set from the layout
        // (`retargetWidth`) and never from the button, whose width is the
        // item's length: the content is laid out once at its own width,
        // anchored at the leading edge, and the item's window reveals or
        // clips it.
        host.autoresizingMask = [.height]
        host.frame = NSRect(x: 0, y: 0, width: 0, height: button.bounds.height)
        button.addSubview(host)
        button.title = ""
        button.image = nil
        // SwiftUI handles the clicks; the cell must not paint a highlight.
        (button.cell as? NSButtonCell)?.highlightsBy = []
        hostingView = host
        // The layout may already have reported through `onGeometryChange`
        // while the host was measured above, before `hostingView` was set,
        // in which case `retargetWidth` treats the fitting width as a
        // repeat and never grows the frame: size the host here.
        host.frame.size.width = max(widthTarget, host.fittingSize.width.rounded(.up), 24)
        widthChanged(host.fittingSize.width)
        logFrames("installed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.logFrames("after 1s") }
    }

    /// Centralizes the AppKit/SwiftUI boundary so its sizing contract can be
    /// regression-tested independently of a live menu bar.
    static func makeHostingView(_ root: StatusRootView) -> StatusHostingView {
        let host = StatusHostingView(rootView: root)
        host.sizingOptions = [.intrinsicContentSize]
        return host
    }


    /// Where the item sits on screen; used to find it for screenshots.
    func logFrames(_ tag: String) {
        guard let button, let host = hostingView else { return }
        let win = button.window.map { NSStringFromRect($0.frame) } ?? "?"
        Log.info("status item \(tag): window \(win) button \(NSStringFromRect(button.frame)) host \(NSStringFromRect(host.frame)) fitting \(NSStringFromSize(host.fittingSize)) length \(statusItem.length)")
        if let window = button.window, let screen = window.screen {
            let safe = screen.safeAreaInsets
            Log.info("status item \(tag): visible \(window.isVisible) alpha \(window.alphaValue) occlusion \(window.occlusionState.rawValue) screen \(screen.localizedName) \(NSStringFromRect(screen.frame)) safe {\(safe.top),\(safe.left),\(safe.bottom),\(safe.right)} button hidden \(button.isHidden) alpha \(button.alphaValue) host hidden \(host.isHidden) alpha \(host.alphaValue)")
        }
    }


    /// The layout reported a new width: send the item to it.
    private func widthChanged(_ width: CGFloat) {
        retargetWidth(width)
    }

    /// Set the item's length to `width`, once; a repeat of the current
    /// target is ignored. The host only ever grows: it is laid out at the
    /// widest content it has held, so content on its way out always has
    /// room to finish its transition when the length narrows over it.
    private func retargetWidth(_ width: CGFloat) {
        let w = max(width.rounded(.up), 24)
        guard w != widthTarget else { return }
        widthTarget = w
        widthTargetChangeCount += 1
        if let host = hostingView, host.frame.width < w {
            host.frame.size.width = w
        }
        widthWriter?.write(w)
    }

    private var button: NSStatusBarButton? { statusItem.button }

    // MARK: Manager observation

    /// Sessions can start or end without the UI (reconcile at launch, the
    /// deadline timer, the battery floor). Keep the phase and the reminder
    /// in step with the manager.
    private func observeManager() {
        withObservationTracking {
            _ = manager.session
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.managerChanged()
                self.observeManager()
            }
        }
    }

    private func managerChanged() {
        reminder.sync(endsAt: manager.session?.endsAt)
        guard let next = Self.phase(forActive: manager.isActive, phase: model.phase) else { return }
        // Outside any animation: the phase changes the layout, whose new
        // width the status item then heads for. What comes and goes with it
        // (the countdown) runs its own transition.
        stopPendingTick()
        // The session can land a hop before its countdown text does; the
        // projection stays up until the live text is there to replace it
        // (the run's completion clears it otherwise).
        if !manager.countdownText.isEmpty {
            model.pendingCountdown = nil
            model.pendingProjection = nil
        }
        model.phase = next
    }

    /// The phase a manager-side change puts the UI in, or nil to leave it
    /// alone. Pure so the transitions can be checked without a status item.
    static func phase(forActive active: Bool, phase: MenuBarModel.Phase) -> MenuBarModel.Phase? {
        switch (active, phase) {
        case (true, .idle), (true, .starting):
            // A pending start is confirmed the moment the session lands. A
            // start that stays inactive is the controller's to report: the
            // manager does not change under a refusal.
            .running
        case (false, .running):
            .idle
        default:
            nil
        }
    }

    // MARK: Clicks

    /// A click on the mark or the countdown toggles the panel.
    func iconTapped() {
        model.iconBounce += 1
        if panel != nil {
            closePanel()
        } else if let dismissed = panelDismissedAt, Date().timeIntervalSince(dismissed) < 0.3 {
            // This click is the one that just dismissed the panel (it
            // resigned key as the mouse went down); swallow it rather than
            // reopen.
            panelDismissedAt = nil
        } else {
            openPanel()
        }
    }

    // MARK: Panel

    func openPanel() {
        guard panel == nil else { return }
        // Read the lid, the battery and the watts now, and kick off the scans
        // that have to be awaited (SSID, browsers) and the foreign-sleep
        // recheck, so the status lines are fresh while the panel is up.
        status.refreshInstant()
        status.refreshOnDemand()
        Task { await manager.recheckForeignSleep() }
        let actions = SessionPanelActions(
            start: { [weak self] in self?.start(duration: $0) },
            extend: { [weak self] in self?.extend(by: $0) },
            end: { [weak self] in self?.endFromPanel() },
            openSettings: { [weak self] in self?.openSettings() },
            quit: { NSApplication.shared.terminate(nil) },
            relaunchBrowser: { [weak self] browser in
                self?.closePanel()
                // Ask on the next turn: the prompt runs a modal loop, which
                // must not start inside the panel's own button action while
                // the panel is being torn down.
                DispatchQueue.main.async { self?.relaunchBrowser(browser) }
            },
            stopWaitingForOutput: { [weak self] waiting in
                guard let self else { return }
                Task { await self.manager.stopWaitingForOutput(waiting) }
            },
            resize: { [weak self] size in self?.panel?.resize(to: size) }
        )
        let content = NSHostingView(rootView: SessionPanelView(model: model, manager: manager, status: status, actions: actions))
        content.sizingOptions = [.intrinsicContentSize]
        let panel = SessionPanel(content: content)
        panel.onDismiss = { [weak self] in self?.dismissPanel() }
        let size = content.fittingSize
        let anchor = button?.window?.frame ?? .zero
        panel.place(size: CGSize(width: SessionPanelView.width, height: size.height), under: anchor, on: button?.window?.screen)
        self.panel = panel
        model.panelOpen = true
        panel.makeKeyAndOrderFront(nil)
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            Task { @MainActor in self?.dismissPanel() }
        }
    }

    /// Closed from outside the item: Esc, lost key, a click in another app.
    private func dismissPanel() {
        guard panel != nil else { return }
        panelDismissedAt = Date()
        closePanel()
    }

    /// Whether the global click monitor is installed; it exists only while
    /// the panel is open.
    var watchesOutsideClicks: Bool { outsideClickMonitor != nil }

    func closePanel() {
        guard let panel else { return }
        self.panel = nil
        panel.onDismiss = nil
        panel.orderOut(nil)
        // Let AppKit finish with the event that closed it before the
        // content goes; the panel itself is freed when this block lets go.
        DispatchQueue.main.async { panel.contentView = nil }
        if let monitor = outsideClickMonitor { NSEvent.removeMonitor(monitor) }
        outsideClickMonitor = nil
        model.panelOpen = false
        // Seen: the panel showed it. A refusal that lands while the panel is
        // closed stays, badged on the status item, until the panel is opened.
        model.startError = nil
    }

    // MARK: Session actions

    /// Start a session of `duration`. Ignored while a session runs or a
    /// start is in flight.
    func start(duration: TimeInterval) {
        guard model.phase == .idle, !manager.isActive else { return }
        run(extending: false, duration: duration)
    }

    /// Add `duration` to the running session. Ignored without one.
    func extend(by duration: TimeInterval) {
        guard manager.isActive, model.phase == .running else { return }
        run(extending: true, duration: duration)
    }

    private func run(extending: Bool, duration: TimeInterval) {
        startGeneration += 1
        let generation = startGeneration
        model.startError = nil
        let now = clock()
        if extending, let s = manager.session {
            // The session is live, so the countdown stays up. Project the
            // session so the countdown already has the final shape while the
            // manager catches up (pmset takes a moment).
            let projected = SessionMath.extended(s, by: duration, now: now, maxDuration: manager.config.maxDuration)
            model.pendingProjection = nil
            model.pendingCountdown = SessionMath.formatCountdown(remaining: projected.remaining(at: now), shape: projected.countdownShape)
        } else {
            // No session yet: the manager has to arm the recovery agent and
            // disable sleep first, and either can take seconds or refuse. Show
            // the countdown the session will read the moment it is confirmed,
            // ticking meanwhile; the phase stays pending, so nothing that acts
            // on a session (the end control) is drawn until then.
            let projection = MenuBarModel.projectedStart(now: now, duration: duration, maxDuration: manager.config.maxDuration)
            model.pendingProjection = projection
            model.pendingCountdown = projection.countdown(at: now)
            // Outside any animation: the countdown comes in with one relayout.
            model.phase = .starting
            armPendingTick()
        }

        Task { @MainActor in
            if extending {
                await manager.extend(by: duration)
            } else {
                await manager.start(duration: duration)
            }
            guard generation == startGeneration else { return }
            stopPendingTick()
            model.pendingCountdown = nil
            model.pendingProjection = nil
            if manager.isActive {
                // Normally `managerChanged` has already done this; a session
                // that was live before the start (extend, or a start refused
                // as "already active") never changes and never fires it.
                if model.phase == .starting {
                    model.phase = .running
                }
            } else if model.phase == .starting {
                // Start refused: back to idle, and the panel says so. The
                // full reason is in its status lines and the right-click
                // menu. With the panel closed, the status item carries a
                // warning badge until it is opened; it is never reopened by
                // itself, which would take keystrokes from the app in front.
                model.phase = .idle
                model.startError = MenuBarModel.startFailedText
            }
        }
    }

    /// The panel's hold-to-end completed. Ignored while a start is still in
    /// flight.
    func holdToEnd() {
        guard manager.isActive else { return }
        Task { @MainActor in
            await manager.end(reason: .user)
        }
    }

    private func endFromPanel() {
        holdToEnd()
        closePanel()
    }

    // MARK: Projected countdown

    /// 1 Hz redraw of the projected countdown, aligned to whole wall-clock
    /// seconds like the manager's live one. Runs only while the phase is
    /// `.starting`; stopped on confirmation or refusal. The timer runs on
    /// the real run loop, so it is scheduled from `Date()`; the text it
    /// draws reads `clock`.
    private func armPendingTick() {
        stopPendingTick()
        let first = SessionMath.nextSecondBoundary(after: Date())
        let timer = Timer(fire: first, interval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPendingCountdown() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        pendingTick = timer
    }

    private func stopPendingTick() {
        pendingTick?.invalidate()
        pendingTick = nil
    }

    private func refreshPendingCountdown() {
        guard model.phase == .starting, let projection = model.pendingProjection else {
            stopPendingTick()
            return
        }
        model.pendingCountdown = projection.countdown(at: clock())
    }

    // MARK: Right-click menu

    /// Right-click (or ctrl-click) on the status item. Not assigned to
    /// `statusItem.menu`, which would swallow the left click the panel needs.
    private func showMenu() {
        guard let button else { return }
        closePanel()
        // The lid, the battery and the watts are read right here, so the menu
        // opens on what the machine is doing now. The SSID and the throttled
        // browser list are whatever the last scan found: both have to be
        // awaited, and an open NSMenu blocks the main actor, so there is no
        // moment at which they could be filled into a menu that is already up.
        // Kick that scan off anyway, for the next opening.
        status.refreshInstant()
        status.refreshOnDemand()
        // Same for the foreign-sleep line: re-read the bit now, and let the
        // next opening drop the line if sleep is enabled again.
        Task { await manager.recheckForeignSleep() }
        let menu = StatusMenu.menu(
            Self.menuItems(manager: manager, status: status),
            target: self,
            settings: #selector(menuOpenSettings),
            quit: #selector(menuQuit),
            relaunchBrowser: #selector(menuRelaunchBrowser(_:)),
            stopWaitingForOutput: #selector(menuStopWaitingForOutput(_:))
        )
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    /// The menu's lines from what the session and the status source report
    /// now. Static, so a test can check them without a status item.
    static func menuItems(manager: SessionManager, status: any StatusSource) -> [StatusMenu.Item] {
        StatusMenu.items(
            sessionActive: manager.isActive,
            sleepHeld: manager.state.sleepDisabledByUs,
            machine: StatusLines.machine(
                lidClosed: status.lidClosed,
                watts: status.instantWatts(),
                wifiSSID: WiFiStatusName.display(
                    ssid: status.wifiSSID,
                    locationAuthorized: (status as? LiveStatusSource)?.locationPermission.isAuthorized ?? true
                ),
                batteryPercent: status.batteryPercent,
                isCharging: status.isCharging
            ),
            actions: StatusLines.actions(
                frozenCount: status.frozenCount,
                dockerPaused: status.dockerPaused,
                lastGap: status.lastGap
            ),
            throttledBrowsers: status.throttledBrowsers,
            relaunchProblems: status.relaunchProblems,
            // In the list's order now; a network removed since is not shown.
            hotspotWarnings: manager.config.rankedHotspots.compactMap { ssid in
                status.hotspotPasswordReports.first { $0.ssid == ssid }?.menuLine
            },
            error: manager.lastError,
            commandRunning: manager.commandWarning,
            foreignSleep: manager.foreignSleepWarning,
            outputsWaiting: manager.outputsWaitingForRestore,
            lidSimulationBuild: LidSimulationBuild.isCompiledIn
        )
    }

    @objc private func menuStopWaitingForOutput(_ sender: NSMenuItem) {
        guard let waiting = sender.representedObject as? SavedAudioOutput else { return }
        Task { await manager.stopWaitingForOutput(waiting) }
    }

    @objc private func menuRelaunchBrowser(_ sender: NSMenuItem) {
        guard let browser = sender.representedObject as? ThrottledBrowser else { return }
        relaunchBrowser(browser)
    }

    /// The relaunch item: ask first, since the browser is quit and its
    /// windows come back only through its own session restore. Cancel does
    /// nothing. Confirming hands on the bundle id and name the item
    /// carried; a scan that replaced the browser list while the alert was
    /// up does not change them.
    func relaunchBrowser(_ browser: ThrottledBrowser) {
        guard confirmRelaunch(browser.name) else { return }
        status.relaunchUnthrottled(browser)
    }

    private static func askBeforeRelaunch(_ name: String) -> Bool {
        let prompt = RelaunchPrompt(browser: name)
        let alert = NSAlert()
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: RelaunchPrompt.confirmTitle)
        alert.addButton(withTitle: RelaunchPrompt.cancelTitle)
        // A menu bar app has no window to carry the alert; bring the app
        // forward so the alert is not behind whatever is frontmost.
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc private func menuQuit() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func menuOpenSettings() {
        openSettings()
    }

    // MARK: Settings

    func openSettings() {
        closePanel()
        showSettings()
    }
}

/// The SwiftUI host covers the status bar button, so the right click has to
/// be caught here rather than on the button. Ctrl-click is the same gesture
/// on a one-button mouse.
final class StatusHostingView: NSHostingView<StatusRootView> {
    var onRightMouseDown: (() -> Void)?

    override func rightMouseDown(with event: NSEvent) {
        onRightMouseDown?()
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightMouseDown?()
            return
        }
        super.mouseDown(with: event)
    }
}
