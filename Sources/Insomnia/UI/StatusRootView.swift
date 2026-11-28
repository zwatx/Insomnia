import SwiftUI

/// Everything drawn inside the status item: the mark, and the countdown
/// while a session runs or starts. A click anywhere on it opens the panel.
///
/// The layout changes only on state the controller sets outside any
/// animation transaction (`phase`), and reports its width once per such
/// change; the controller writes the status item's length to it once
/// (`StatusWidthWriter`). What animates inside (the blink, the countdown
/// coming and going) is scale, offset and opacity, anchored at the leading
/// edge so the bar reads as growing out of the mark.
///
/// Nothing here blurs or uses a material: every frame of this view is
/// composited inside the menu bar, so the cheap drawing is the point.
struct StatusRootView: View {
    let model: MenuBarModel
    let manager: SessionManager
    let onTap: () -> Void
    let onWidthChange: (CGFloat) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotionEnv

    private var reduceMotion: Bool { reduceMotionEnv || Motion.reduceMotion }
    /// Both, not either: the phase can lag the manager by a hop when a
    /// session ends, and that window must not show a countdown for a
    /// session that is already gone.
    private var showsRunningControls: Bool { model.phase.showsRunningControls && manager.isActive }
    /// A pending start shows its projected countdown; a confirmed session its
    /// live one.
    private var showsCountdown: Bool { model.phase == .starting || showsRunningControls }
    /// The eye opens the moment a start is asked for, not when the manager
    /// confirms it: the blink is the first thing that answers the click. A
    /// refused start closes it again.
    private var eyeOpen: Bool { manager.isActive || model.phase == .starting }

    /// A start was refused while the panel was closed: badge the item until
    /// the panel is opened and shows why.
    private var showsStartError: Bool { model.startError != nil && !model.panelOpen && !showsCountdown }

    private var countdownText: String {
        Self.countdownText(pending: model.pendingCountdown, live: manager.countdownText, phase: model.phase)
    }

    /// What the countdown reads. A projection, when there is one, wins over
    /// the live text: an extension shows its new end at once, not when the
    /// manager confirms it. Static so the precedence can be pinned without
    /// a manager.
    static func countdownText(pending: String?, live: String, phase: MenuBarModel.Phase) -> String {
        if let pending { return pending }
        if !live.isEmpty { return live }
        // A start with no projection; should not happen but keeps the view total.
        return phase == .starting ? MenuBarModel.startingText : ""
    }

    private var accessibilityLabel: String {
        if model.phase == .starting { return "Insomnia, starting" }
        if showsCountdown { return "Insomnia, \(countdownText) left" }
        if showsStartError { return "Insomnia, the session could not start" }
        return "Insomnia"
    }

    var body: some View {
        HStack(spacing: 6) {
            EyeMarkView(isRunning: eyeOpen, reduceMotion: reduceMotion)
                .frame(width: 20, height: 20)
                .phaseAnimator([CGFloat(1), reduceMotion ? 1 : 0.86, 1], trigger: model.iconBounce) { content, scale in
                    content.scaleEffect(scale)
                } animation: { _ in
                    Motion.snappy(reduceMotion: reduceMotion)
                }
            if showsCountdown {
                Text(countdownText)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .animation(Motion.tick(reduceMotion: reduceMotion), value: countdownText)
                    .transition(Motion.countdownTransition(reduceMotion: reduceMotion))
            }
            if showsStartError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.orange)
                    .transition(Motion.countdownTransition(reduceMotion: reduceMotion))
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, showsCountdown || showsStartError ? 8 : 6)
        .frame(height: NSStatusBar.system.thickness)
        .fixedSize()
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            onWidthChange(width)
        }
        // The host is kept as wide as the widest content it has held, so the
        // content must sit at its leading edge rather than centred in it.
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the Insomnia panel")
        // The tap gesture alone is not guaranteed to become VoiceOver's press.
        .accessibilityAction { onTap() }
    }
}
