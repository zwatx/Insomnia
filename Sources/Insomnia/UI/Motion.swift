import AppKit
import SwiftUI

/// Single source of truth for every animation in the menu bar UI (spec 11).
///
/// Springs, with two exceptions: the pupil shrinking away as the lid drops
/// is a plain ease-out, no bounce; and behind Reduce Motion every movement
/// collapses into a short crossfade with no scale.
@MainActor
enum Motion {
    static let baseResponse: TimeInterval = 0.35
    static let baseDampingFraction = 0.72
    /// Baseline for layout and the panel's sections.
    static let base: Animation = .spring(response: baseResponse, dampingFraction: baseDampingFraction)
    /// Icon taps and the hold control: snappier, with a slight overshoot.
    static let snappy: Animation = .spring(response: 0.25, dampingFraction: 0.6)
    /// One digit roll of the 1 Hz countdown; must settle well inside a second.
    static let tick: Animation = .spring(response: 0.18, dampingFraction: 0.85)
    /// How long the end button must be held before the session ends.
    static let holdDuration: TimeInterval = 0.6
    /// Reduce Motion replacement for every spring.
    static let reduced: Animation = .easeInOut(duration: 0.15)

    /// The eye's blink. The lid and the pupil run on their own curves, and
    /// each direction has its own, so the lid is seen lifting and the pupil
    /// is seen arriving: long enough to read as a blink, not a flicker.
    /// Opening: the lid lifts on a slow spring.
    static let blinkResponse: TimeInterval = 0.95
    static let blinkDampingFraction = 0.9
    static let blink: Animation = .spring(response: blinkResponse, dampingFraction: blinkDampingFraction)
    /// Closing: the lid drops a little quicker and nearer critical damping.
    static let blinkCloseResponse: TimeInterval = 0.8
    static let blinkCloseDampingFraction = 0.95
    static let blinkClose: Animation = .spring(response: blinkCloseResponse, dampingFraction: blinkCloseDampingFraction)
    /// Reduce Motion: the lid and the lashes crossfade instead.
    static let reducedBlinkDuration: TimeInterval = 0.3
    static let reducedBlink: Animation = .easeInOut(duration: reducedBlinkDuration)

    /// The pupil arriving behind the lifting lid: a bouncier spring (peak
    /// scale about 1.04) that starts once the lid is under way. Keyed on
    /// the eye state, so a close during the delay retargets it rather than
    /// letting it run late.
    static let pupilOpenResponse: TimeInterval = 0.5
    static let pupilOpenDampingFraction = 0.6
    static let pupilOpenDelay: TimeInterval = 0.2
    static let pupilOpen: Animation = .spring(response: pupilOpenResponse, dampingFraction: pupilOpenDampingFraction).delay(pupilOpenDelay)
    /// The pupil shrinking away as the lid drops: no delay, no bounce.
    static let pupilCloseDuration: TimeInterval = 0.4
    static let pupilClose: Animation = .easeOut(duration: pupilCloseDuration)
    /// The pupil's scale in the closed eye; 1 in the open eye and, since it
    /// never scales, under Reduce Motion.
    static let pupilClosedScale: CGFloat = 0.6

    /// The lid's blink in one direction; a crossfade under Reduce Motion.
    static func blink(opening: Bool, reduceMotion: Bool = Motion.reduceMotion) -> Animation {
        if reduceMotion { return reducedBlink }
        return opening ? blink : blinkClose
    }

    /// The pupil's blink in one direction. Under Reduce Motion it does not
    /// scale at all: only its opacity moves, on the same crossfade as the lid.
    static func pupil(opening: Bool, reduceMotion: Bool = Motion.reduceMotion) -> Animation {
        if reduceMotion { return reducedBlink }
        return opening ? pupilOpen : pupilClose
    }

    /// System Reduce Motion setting, read live so toggling it in System
    /// Settings takes effect on the next animation.
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static func base(reduceMotion: Bool = Motion.reduceMotion) -> Animation {
        reduceMotion ? reduced : base
    }

    static func snappy(reduceMotion: Bool = Motion.reduceMotion) -> Animation {
        reduceMotion ? reduced : snappy
    }

    static func tick(reduceMotion: Bool = Motion.reduceMotion) -> Animation {
        reduceMotion ? reduced : tick
    }

    /// The countdown scaling in from (and out to) the mark's edge.
    static func countdownTransition(reduceMotion: Bool = Motion.reduceMotion) -> AnyTransition {
        reveal(scale: 0.7, anchor: .leading, reduceMotion: reduceMotion)
    }

    /// Scale-and-fade from `anchor`, or a plain fade under Reduce Motion.
    /// The animation rides on the transition itself, so it runs whatever
    /// transaction the insertion or removal lands in: layout state is set
    /// outside `withAnimation`, and an `.animation(_:value:)` on the
    /// enclosing container does not reach a branch switch.
    private static func reveal(scale: CGFloat, anchor: UnitPoint, reduceMotion: Bool) -> AnyTransition {
        let animation = base(reduceMotion: reduceMotion)
        if reduceMotion { return .opacity.animation(animation) }
        return .scale(scale: scale, anchor: anchor).combined(with: .opacity).animation(animation)
    }
}
