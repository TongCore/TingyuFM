import SwiftUI

enum LoginTheaterFocus: Hashable { case email, code }

/// The artwork and fields share one coordinate system. Only focus goes to the actors.
struct LoginTheaterView: View {
    let focus: LoginTheaterFocus?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    @State private var initialPeek: CGFloat = 0

    static let stageHeight: CGFloat = 160
    static let fieldHeight: CGFloat = 50
    static let gap: CGFloat = 10

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { clock in
            let time = CGFloat(max(0, clock.date.timeIntervalSince(start)))
            let pose = Pose(focus: focus, t: reduceMotion ? 6 : time, initial: initialPeek)
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    pose.draw(&context, width: size.width)
                }
                Text(pose.line)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.ink)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.white, in: .capsule)
                    .shadow(color: .black.opacity(0.08), radius: 5, y: 2)
                    .padding(.trailing, 58).padding(.leading, 6).padding(.top, 5)
            }
        }
        .onChange(of: focus) { old, _ in
            let now = Date()
            initialPeek = Pose(focus: old, t: CGFloat(now.timeIntervalSince(start)), initial: initialPeek).peek
            start = now
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct Pose {
        let focus: LoginTheaterFocus?
        let t: CGFloat
        let initial: CGFloat

        func ease(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
            let x = min(1, max(0, (t - a) / (b - a)))
            return x * x * (3 - 2 * x)
        }

        var peek: CGFloat { initial + ((focus == .email ? 1 : 0) - initial) * ease(0, 0.55) }
        var secret: Bool { focus == .code }
        var hit: Bool { secret && t >= 4.35 && t < 4.8 }
        var laugh: Bool { secret && t >= 4.8 }
        var line: String {
            if focus == .email { return "脖子有点长，别介意，我就看一眼" }
            if !secret { return "来了？就等你开播啦！" }
            if laugh { return "哈哈哈哈，被逮到了！" }
            if hit { return "手往哪儿伸！" }
            return t < 1.7 ? "哎，左边那是什么？" : "嘘，我就看一眼……"
        }

        func draw(_ c: inout GraphicsContext, width w: CGFloat) {
            let ink = Color(red: 0.16, green: 0.13, blue: 0.21)
            let purple = Color(red: 0.39, green: 0.28, blue: 0.88)
            let gold = Color(red: 1, green: 0.77, blue: 0.23)
            let teal = Color(red: 0.20, green: 0.65, blue: 0.57)
            let scale = min(1, w / 300)
            let center = w * 0.47
            let bob = sin(t * 3) * 1.5
            let left = secret ? ease(0.3, 0.8) - ease(4, 4.35) : 0
            let ground = LoginTheaterView.stageHeight - 12
            let emailY = LoginTheaterView.stageHeight + LoginTheaterView.gap + LoginTheaterView.fieldHeight / 2
            let codeY = emailY + LoginTheaterView.fieldHeight + LoginTheaterView.gap

            func shape(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                       _ radius: CGFloat, _ color: Color) {
                let rect = CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
                c.fill(Path(roundedRect: rect, cornerRadius: radius), with: .color(color))
            }
            func stroke(_ a: CGPoint, _ b: CGPoint, _ color: Color, _ size: CGFloat, via: CGPoint? = nil) {
                var path = Path()
                path.move(to: a)
                if let via { path.addQuadCurve(to: b, control: via) } else { path.addLine(to: b) }
                c.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: size, lineCap: .round))
            }
            func face(_ x: CGFloat, _ y: CGFloat, grin: Bool = false, shades: Bool = false) {
                for side: CGFloat in [-1, 1] {
                    let eye = x + side * 8
                    if shades {
                        shape(eye, y, 15, 10, 4, ink)
                    } else if (laugh && grin) || t.truncatingRemainder(dividingBy: 3.7) > 3.55 {
                        stroke(.init(x: eye-4, y: y), .init(x: eye+4, y: y), ink, 2,
                               via: .init(x: eye, y: y-5))
                    } else {
                        shape(eye, y, 14, 15, 7, .white)
                        shape(eye + 3 - left * 6, y + peek * 3, 6, 7, 3, ink)
                        stroke(.init(x: eye, y: y-10), .init(x: eye+side*5, y: y-12), ink, 2)
                    }
                }
                if hit || grin {
                    shape(x, y+13, hit ? 11 : 26, hit ? 15 : 12, 6, ink)
                    shape(x, y+16, 9, 5, 3, .pink)
                    if !hit { shape(x, y+9, 21, 4, 2, .white) }
                } else {
                    stroke(.init(x:x-5,y:y+10), .init(x:x+5,y:y+10), ink, 2, via:.init(x:x,y:y+16))
                }
            }

            shape(center, ground, 252 * scale, 8, 4, ink.opacity(0.09))
            let redX = center - 101 * scale
            let neckX = center - 37 * scale
            let boxX = center + 31 * scale
            let guardX = center + 91 * scale + 3 * sin(t * 2) - left * 12
            let bounce = laugh ? abs(sin((t-4.8)*12)) * 7 * (1-ease(5.4,6)) : 0
            for x in [redX, boxX] {
                for side: CGFloat in [-1, 1] {
                    let foot = x + side * 10
                    stroke(.init(x:foot,y:ground-26), .init(x:foot,y:ground), ink, 2)
                    stroke(.init(x:foot,y:ground), .init(x:foot+side*5,y:ground), ink, 2)
                }
            }
            // Headphone-wearing lychee.
            let ry = ground - 34 - bounce
            shape(redX, ry-3, 56, 56, 28, ink)
            shape(redX, ry, 53, 53, 26, .brand)
            for side: CGFloat in [-1, 1] { shape(redX+side*26, ry, 8, 18, 4, ink) }
            face(redX, ry-5, grin: !secret || hit || laugh)

            // The neck bends over the others and lands in the reserved email gutter.
            let hx = neckX + (w-26-neckX)*peek - 18*left
            let hy = 70 + (emailY-70)*peek + bob
            stroke(.init(x:neckX,y:135), .init(x:hx,y:hy), purple, 16,
                   via: .init(x:neckX+peek*78,y:85-peek*110))
            shape(neckX, 133, 42, 30, 8, purple)
            shape(neckX, 132, 7, 21, 3, .orange)
            shape(hx, hy, 46, 47, 15, purple)
            shape(hx, hy-19, 47, 13, 6, .indigo)
            face(hx, hy-3, grin: laugh)

            // The yellow radio turns around, then reaches down the right edge.
            let lift = secret ? ease(1.7,2.1) - ease(4.35,4.53) : 0
            let by = ground - 28 - 13*lift + (hit ? 5 : 0)
            let reach = secret ? ease(2.55,4.28) - ease(4.4,4.78) : 0
            if reach > 0 {
                let x = boxX+22 + (w-boxX-41)*min(1,reach*1.8)
                let y = by + (codeY-by)*reach
                stroke(.init(x:boxX+20,y:by), .init(x:x,y:y), .orange, 5,
                       via:.init(x:x,y:by-10))
                shape(x,y,16,13,6,gold)
                shape(x-9,y-4,18,5,2,gold)
            }
            shape(boxX, by-24, 31, 9, 4, ink)
            shape(boxX, by, 53, 49, 8, gold)
            if laugh {
                c.draw(Text("×  ◎").bold().foregroundColor(ink), at:.init(x:boxX,y:by-5))
                shape(boxX,by+11,24,7,3,.white)
            } else if secret && t > 2.45 && !hit {
                for i in -2...2 { shape(boxX+CGFloat(i)*7,by,3,20,1,ink.opacity(0.35)) }
            } else { face(boxX,by-4,grin:lift > 0.5) }

            let slap = secret ? ease(4.05,4.35) - ease(4.47,4.8) : 0
            stroke(.init(x:center+91*scale,y:0), .init(x:guardX,y:57), ink.opacity(0.45), 1)
            if slap > 0 {
                let palm = CGPoint(x:guardX+(boxX-guardX)*slap,y:70+28*slap)
                stroke(.init(x:guardX,y:65),palm,teal,6,via:.init(x:guardX+29,y:105))
                shape(palm.x,palm.y,26,14,7,teal)
            }
            shape(guardX,41,10,14,5,teal)
            shape(guardX,62,44,43,14,teal)
            face(guardX,58,shades: !hit && reach < 0.6 && peek < 0.5)
            if hit {
                c.draw(Text("💥").font(.title), at:.init(x:boxX-19,y:93))
            } else if secret && t < 1.7 {
                c.draw(Text("♫").bold().foregroundColor(ink), at:.init(x:redX,y:66+bob))
            }
        }
    }
}
