import Foundation

enum LoginTheaterFocus: Hashable { case email, code }

/// Separate interaction time from the keyboard's first responder lifetime.
struct LoginMotion {
    enum Mode: Equatable { case idle, email, code, finishing, celebrate }

    struct Frame {
        var peek: CGFloat = 0
        var lean: CGFloat = 0
        var swing: CGFloat = 0
        var probe: CGFloat = 0
        var turn: CGFloat = 0
        var lift: CGFloat = 0
        var reach: CGFloat = 0
        var raised: CGFloat = 0
        var down: CGFloat = 0
        var height: CGFloat = 49
        var bottom: CGFloat = 145
        var t: CGFloat = 0
        var acting = false

        func ease(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
            LoginMotion.ease(t, a, b)
        }

        func handPosition(width: CGFloat, codeY: CGFloat) -> CGPoint {
            let boxX = width*0.47 + 31*min(1,width/300)
            let across = 1 - pow(1-reach, 3)
            let y = bottom - height/2
            return CGPoint(x: boxX+20 + (width-boxX-45)*across,
                           y: y + (codeY-48+6*probe-y)*reach)
        }
    }

    static let finaleDuration = 1.15
    private(set) var mode = Mode.idle
    private var start: TimeInterval = 0
    private var initial = Frame()

    mutating func change(to next: Mode, at now: TimeInterval) {
        guard next != mode else { return }
        initial = frame(at: now)
        mode = next
        start = now
    }

    static func ease(_ time: CGFloat, _ a: CGFloat, _ b: CGFloat) -> CGFloat {
        let x = min(1, max(0, (time-a)/(b-a)))
        return x*x*(3-2*x)
    }

    // Skip the diversion on fast AutoFill, keeping most of the time for the slap and rebound.
    private func finish(_ elapsed: CGFloat) -> CGFloat {
        let from = initial.acting ? initial.t : 8.5
        if from >= 6.45 { return min(8.5, from + elapsed) }
        let pivot = max(from, 4.92)
        let lead = min(0.57, (pivot-from)*0.2)
        if elapsed < lead { return from + (pivot-from)*elapsed/lead }
        let tail = min(0.58, (6.45-pivot)*0.5)
        if elapsed >= lead + tail { return min(8.5, 6.45 + elapsed - lead - tail) }
        return pivot + (6.45-pivot)*(elapsed-lead)/tail
    }

    func frame(at now: TimeInterval) -> Frame {
        let age = CGFloat(max(0, now-start))
        let finishing = mode == .finishing
        let time = finishing ? finish(age) : age
        var f = Frame(t: time, acting: (mode == .code || finishing) && time < 8.5)
        let target: CGFloat = mode == .email ? 1 : 0
        let settle = Self.ease(age,0,0.46) + 0.018*(Self.ease(age,0.32,0.48)-Self.ease(age,0.48,0.7))
        f.peek = initial.peek + (target-initial.peek)*settle

        if f.acting {
            f.lean = f.ease(0.33,0.71) - f.ease(4.47,4.77)
            f.swing = f.ease(0.42,0.8) - f.ease(4.56,4.86)
            f.probe = f.ease(4.52,4.76) - f.ease(4.76,4.98) + f.ease(4.98,5.2) - f.ease(5.2,5.32)
            f.turn = f.ease(2.55,2.95) - f.ease(5.48,5.86)
            f.lift = f.ease(1.78,2.06) - f.ease(5.25,5.4)
            f.reach = f.ease(2.95,4.75) - f.ease(5.32,5.78)
            f.raised = f.ease(4.53,4.9) - f.ease(5.65,5.94)
            f.down = f.ease(5.03,5.25) - f.ease(5.5,5.89)
            let press = f.ease(5.25,5.34) - f.ease(5.47,5.68)
            let dt = max(0,time-5.55)
            let spring = 1.55 * exp(-5.6*dt) * sin(16*dt) * (1-f.ease(6.15,6.45))
            f.height = 49 - 24*press + 10*spring
            f.bottom = 145 - 14*f.lift - 6*max(0,spring)
        }
        // Preserve the current silhouette even if focus changes more than once mid-gesture.
        if !finishing {
            let keep = 1 - Self.ease(age,0,0.32)
            f.lean += initial.lean * keep
            f.swing += initial.swing * keep
            f.probe += initial.probe * keep
            f.reach += initial.reach * (1 - Self.ease(age,0,0.24))
            f.turn += initial.turn * keep
            f.lift += initial.lift * keep
            f.raised += initial.raised * keep
            f.down += initial.down * keep
            f.height += (initial.height-49)*keep
            f.bottom += (initial.bottom-145)*keep
        }
        return f
    }
}
