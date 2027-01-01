import Foundation

@main
struct LoginMotionTests {
    static func main() {
        var motion = LoginMotion()
        motion.change(to: .email, at: 0)
        precondition(motion.frame(at: 1).peek == 1)
        motion.change(to: .code, at: 1)
        precondition(motion.frame(at: 1).peek == 1)
        precondition(motion.frame(at: 6.35).height == 25)
        precondition(motion.frame(at: 6.68).height > 49)
        precondition(!motion.frame(at: 9.5).acting)

        for tick in 0...1020 {
            let now = 1 + Double(tick)/120
            let f = motion.frame(at: now)
            for width: CGFloat in [248, 288, 303, 321, 358, 404] {
                let hand = f.handPosition(width: width, codeY: 255)
                precondition(hand.y + 15.5 < 255 - 23, "Finger overlaps visibility button")
                precondition(hand.x + 6.5 < width)
            }
            var interrupted = motion
            for next: LoginMotion.Mode in [.email, .idle, .code] {
                let old = interrupted.frame(at: now)
                interrupted.change(to: next, at: now)
                let new = interrupted.frame(at: now)
                precondition(old.reach == new.reach && old.turn == new.turn)
                precondition(old.peek == new.peek && old.raised == new.raised)
                precondition(abs(old.height-new.height) < 0.001)
            }
            precondition(interrupted.frame(at: now+0.4).reach == 0)

            var fast = motion
            fast.change(to: .finishing, at: now)
            let end = fast.frame(at: now + LoginMotion.finaleDuration)
            precondition(end.t >= 6.449 && end.reach == 0 && end.raised == 0)
            precondition(!fast.frame(at: now + 4).acting)
        }
        print("Login motion checks passed at 1021 interruption points and 6 widths")
    }
}
