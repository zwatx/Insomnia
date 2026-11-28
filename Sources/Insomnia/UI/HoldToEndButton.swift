import SwiftUI

/// Press-and-hold "End Session" bar at the foot of the panel.
///
/// A fill sweeps across the bar for `Motion.holdDuration` while the mouse
/// is down; only a completed sweep ends the session. Releasing early, or
/// dragging away, springs the fill back with no action, so a stray click
/// cannot end a session. VoiceOver gets a plain action instead.
struct HoldToEndButton: View {
    let reduceMotion: Bool
    let action: () -> Void

    @State private var progress: CGFloat = 0
    /// Mouse is down and the fill is sweeping.
    @State private var holding = false
    /// A press is in flight (even after it was cancelled by dragging away),
    /// so a single gesture never restarts the hold.
    @State private var pressed = false
    @State private var holdTask: Task<Void, Never>?

    /// Moving the pointer this far cancels the hold, so a drag that happens
    /// to start on the bar does not end the session.
    private let cancelDistance: CGFloat = 12
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 9, style: .continuous) }

    var body: some View {
        ZStack {
            shape.fill(Color.red.opacity(0.12))
            GeometryReader { proxy in
                shape
                    .fill(Color.red.opacity(0.32))
                    .frame(width: proxy.size.width * progress)
            }
            .clipShape(shape)
            Text(holding ? "Keep holding\u{2026}" : "Hold to end session")
                .font(.callout.weight(.semibold))
                .foregroundStyle(Color.red)
                .contentTransition(.opacity)
        }
        .frame(height: 32)
        .scaleEffect(holding && !reduceMotion ? 0.98 : 1)
        .animation(Motion.snappy(reduceMotion: reduceMotion), value: holding)
        .contentShape(shape)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !pressed {
                        pressed = true
                        begin()
                    } else if holding, hypot(value.translation.width, value.translation.height) > cancelDistance {
                        release()
                    }
                }
                .onEnded { _ in
                    pressed = false
                    if holding { release() }
                }
        )
        .help("Press and hold to end the session")
        // A hold in flight must not fire after the bar has gone (the
        // session ended on its own mid-hold).
        .onDisappear {
            holdTask?.cancel()
            holdTask = nil
            holding = false
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("End session")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Press and hold")
        .accessibilityAction { action() }
    }

    /// Start the sweep and arm the completion.
    private func begin() {
        holding = true
        let duration = Motion.holdDuration
        withAnimation(.linear(duration: duration)) {
            progress = 1
        }
        holdTask?.cancel()
        holdTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, holding else { return }
            fire()
        }
    }

    /// Released or dragged away before the sweep finished: no action.
    private func release() {
        holdTask?.cancel()
        holdTask = nil
        holding = false
        withAnimation(Motion.snappy(reduceMotion: reduceMotion)) {
            progress = 0
        }
    }

    private func fire() {
        holdTask = nil
        holding = false
        action()
        // The bar normally leaves with the session; if it stays (nothing to
        // end), the fill settles back so a second hold starts clean.
        withAnimation(Motion.snappy(reduceMotion: reduceMotion)) {
            progress = 0
        }
    }
}
