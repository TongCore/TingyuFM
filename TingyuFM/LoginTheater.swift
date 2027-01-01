import SwiftUI

/// 登录页小剧场：四个小员工自绘动画，照参考视频剧情循环。
/// 聚焦邮箱框时立牌伸脖子偷看，聚焦授权码框时色纸伸手。
enum LoginTheaterFocus: Hashable { case email, code }

struct LoginTheaterView: View {
    var focus: LoginTheaterFocus?

    private enum Scene { case greet, peek, lookLeft, reach, slap, laugh }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 16)
            let scene = focus == .email ? Scene.peek
                : focus == .code ? Scene.reach
                : sceneAt(t)
            let neck = scene == .peek ? smooth(phase(t, 2, 3.2, focus != nil)) : 0
            let arm = scene == .reach ? smooth(phase(t, 10, 11, focus != nil)) : 0
            stage(scene: scene, neck: neck, arm: arm)
        }
        .frame(height: 148)
        .accessibilityHidden(true)
    }

    private func sceneAt(_ t: Double) -> Scene {
        switch t {
        case ..<2: return .greet
        case ..<8: return .peek
        case ..<10: return .lookLeft
        case ..<12.5: return .reach
        case ..<13.5: return .slap
        default: return .laugh
        }
    }

    /// 阶段内 0→1 进度；聚焦触发时直接给满（带动画由外层 withAnimation 不适用 TimelineView，
    /// 这里用时间取模近似，聚焦时用固定满值，切换靠场景跳变，视觉上靠脖子/手臂本身的形状）。
    private func phase(_ t: Double, _ start: Double, _ end: Double, _ forced: Bool) -> Double {
        if forced { return 1 }
        return min(max((t - start) / (end - start), 0), 1)
    }

    private func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }

    private func bubbleText(_ scene: Scene) -> String {
        switch scene {
        case .greet: return "来了？等你好久了"
        case .peek: return "脖子有点长，别介意，我就看一眼"
        case .lookLeft: return "哎，左边那是什么？"
        case .reach: return "色纸：嘘嘘，我就看一眼……"
        case .slap: return "挂件：手往哪儿伸！"
        case .laugh: return "吧唧：哈哈哈哈，活该！"
        }
    }

    private func stage(scene: Scene, neck: Double, arm: Double) -> some View {
        GeometryReader { geo in
            let w = geo.size.width
            let ground = geo.size.height - 8
            ZStack(alignment: .topLeading) {
                // 气泡
                Text(bubbleText(scene))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.ink)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Color.white, in: .capsule)
                    .shadow(color: .black.opacity(0.06), radius: 4, y: 2)
                    .offset(x: 2, y: 0)

                // 地面阴影
                Ellipse().fill(Color.black.opacity(0.07))
                    .frame(width: w * 0.72, height: 10)
                    .position(x: w * 0.42, y: ground)

                baji(scene: scene).position(x: w * 0.14, y: ground - 30)
                lipai(scene: scene, neck: neck, width: w)
                    .position(x: w * 0.34, y: ground - 34)
                sezhi(scene: scene, arm: arm, width: w)
                    .position(x: w * 0.56, y: ground - 28)
                guanjian(scene: scene).position(x: w * 0.78, y: ground - 78)
            }
        }
    }

    // 红圆吧唧：挑眉、金牙、细腿
    private func baji(scene: Scene) -> some View {
        ZStack {
            VStack(spacing: 0) {
                ZStack {
                    Circle().fill(Color(red: 0.91, green: 0.32, blue: 0.22))
                        .frame(width: 46, height: 46)
                    HStack(spacing: 12) {
                        eye(lookLeft: scene == .lookLeft)
                        eye(lookLeft: scene == .lookLeft)
                    }.offset(y: -6)
                    // 挑眉
                    Capsule().fill(Color.black.opacity(0.75))
                        .frame(width: 12, height: 2.5)
                        .rotationEffect(.degrees(-18)).offset(x: 10, y: -16)
                    if scene == .laugh {
                        // 大笑张嘴 + 金牙
                        RoundedRectangle(cornerRadius: 4).fill(Color(red: 0.45, green: 0.12, blue: 0.1))
                            .frame(width: 20, height: 11).offset(y: 10)
                        Rectangle().fill(Color(red: 0.98, green: 0.78, blue: 0.25))
                            .frame(width: 5, height: 6).offset(x: -5, y: 8)
                    } else {
                        Capsule().fill(Color.black.opacity(0.7))
                            .frame(width: 14, height: 2.5).offset(y: 10)
                        Rectangle().fill(Color(red: 0.98, green: 0.78, blue: 0.25))
                            .frame(width: 4, height: 5).offset(x: -4, y: 13)
                    }
                }
                HStack(spacing: 14) {
                    leg; leg
                }
            }
        }
    }

    private var leg: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.black.opacity(0.75)).frame(width: 2.5, height: 12)
            Capsule().fill(Color.black.opacity(0.75)).frame(width: 10, height: 3)
        }
    }

    private func eye(lookLeft: Bool) -> some View {
        ZStack {
            Circle().fill(Color.white).frame(width: 11, height: 11)
            Circle().fill(Color.black).frame(width: 5, height: 5)
                .offset(x: lookLeft ? -2.5 : 1.5, y: 0.5)
        }
    }

    // 紫立牌：西装红领带 + 可弯长脖子
    private func lipai(scene: Scene, neck: Double, width: CGFloat) -> some View {
        let headX = CGFloat(neck) * width * 0.34
        let headY = -52 - CGFloat(neck) * 6
        return ZStack {
            // 脖子弧线
            Path { p in
                p.move(to: CGPoint(x: 0, y: 6))
                p.addQuadCurve(to: CGPoint(x: headX, y: headY + 14),
                               control: CGPoint(x: headX * 0.25, y: headY - 26))
            }
            .stroke(Color(red: 0.36, green: 0.22, blue: 0.85),
                    style: StrokeStyle(lineWidth: 13, lineCap: .round))
            // 底座西装
            Path { p in
                p.move(to: CGPoint(x: -17, y: 34)); p.addLine(to: CGPoint(x: -8, y: 2))
                p.addLine(to: CGPoint(x: 8, y: 2)); p.addLine(to: CGPoint(x: 17, y: 34))
                p.closeSubpath()
            }.fill(Color(red: 0.3, green: 0.2, blue: 0.78))
            // 衬衫 + 红领带
            Path { p in
                p.move(to: CGPoint(x: -6, y: 4)); p.addLine(to: CGPoint(x: 6, y: 4))
                p.addLine(to: CGPoint(x: 0, y: 20)); p.closeSubpath()
            }.fill(Color.white)
            Path { p in
                p.move(to: CGPoint(x: -2.5, y: 5)); p.addLine(to: CGPoint(x: 2.5, y: 5))
                p.addLine(to: CGPoint(x: 0, y: 22)); p.closeSubpath()
            }.fill(Color.brand)
            // 头
            ZStack {
                RoundedRectangle(cornerRadius: 13)
                    .fill(Color(red: 0.36, green: 0.22, blue: 0.85))
                    .frame(width: 34, height: 30)
                HStack(spacing: 7) { eye(lookLeft: scene == .lookLeft); eye(lookLeft: scene == .lookLeft) }
                    .offset(y: -3)
                Capsule().fill(Color.black.opacity(0.6)).frame(width: 9, height: 2).offset(y: 8)
            }
            .offset(x: headX, y: headY)
        }
        .frame(width: 40, height: 76)
    }

    // 黄方色纸：疲惫眼、端杯子、可伸长手臂
    private func sezhi(scene: Scene, arm: Double, width: CGFloat) -> some View {
        let flat = scene == .slap
        return ZStack {
            // 伸长的手臂（向右下伸向授权码框方向）
            if arm > 0.02 {
                Path { p in
                    p.move(to: CGPoint(x: 20, y: 6))
                    p.addQuadCurve(to: CGPoint(x: 20 + CGFloat(arm) * width * 0.3,
                                               y: 6 + CGFloat(arm) * 66),
                                   control: CGPoint(x: 20 + CGFloat(arm) * width * 0.22, y: 10))
                }
                .stroke(Color(red: 0.85, green: 0.62, blue: 0.12),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round))
                Circle().fill(Color(red: 0.95, green: 0.75, blue: 0.3))
                    .frame(width: 10, height: 10)
                    .offset(x: 20 + CGFloat(arm) * width * 0.3, y: 6 + CGFloat(arm) * 66)
            }
            VStack(spacing: 0) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color(red: 0.96, green: 0.76, blue: 0.28))
                        .frame(width: 46, height: flat ? 30 : 44)
                    // 疲惫半闭眼
                    HStack(spacing: 13) {
                        Capsule().fill(Color.black.opacity(0.75)).frame(width: 9, height: 2.5)
                        Capsule().fill(Color.black.opacity(0.75)).frame(width: 9, height: 2.5)
                    }.offset(y: -6)
                    Capsule().fill(Color.black.opacity(0.6)).frame(width: 10, height: 2.5).offset(y: 9)
                    // 头顶几根头发
                    HStack(spacing: 5) {
                        ForEach(0..<3, id: \.self) { _ in
                            Capsule().fill(Color.black.opacity(0.7)).frame(width: 2, height: 7)
                        }
                    }.offset(y: flat ? -18 : -25)
                }
                Rectangle().fill(Color(red: 0.42, green: 0.3, blue: 0.18))
                    .frame(width: 46, height: 9)
                HStack(spacing: 16) { leg; leg }
            }
            // 杯子
            ZStack {
                RoundedRectangle(cornerRadius: 2).fill(Color.white)
                    .frame(width: 13, height: 11)
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.black.opacity(0.15)))
                Rectangle().fill(Color(red: 0.55, green: 0.35, blue: 0.2))
                    .frame(width: 11, height: 3).offset(y: -3)
            }.offset(x: -30, y: 12)
            if scene == .slap {
                // 红色「啪」
                Text("啪").font(.headline.bold()).foregroundStyle(.white)
                    .padding(7)
                    .background(Color.brand, in: .circle)
                    .offset(x: 34, y: -34)
            }
        }
        .frame(width: 52, height: 72)
    }

    // 绿挂件：细线吊着、墨镜
    private func guanjian(scene: Scene) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color.black.opacity(0.35)).frame(width: 1, height: 44)
            Circle().stroke(Color.black.opacity(0.45), lineWidth: 2).frame(width: 9, height: 9)
            ZStack {
                Ellipse().fill(Color(red: 0.35, green: 0.72, blue: 0.62))
                    .frame(width: 36, height: 44)
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.black).frame(width: 13, height: 8)
                    RoundedRectangle(cornerRadius: 3).fill(Color.black).frame(width: 13, height: 8)
                }.offset(y: -6)
                Capsule().fill(Color.black.opacity(0.65)).frame(width: 11, height: 2.5).offset(y: 10)
                if scene == .slap {
                    // 拍下的手
                    Circle().fill(Color(red: 0.35, green: 0.72, blue: 0.62))
                        .frame(width: 13, height: 13).offset(x: -24, y: 26)
                }
            }
        }
        .offset(y: scene == .slap ? 14 : 0)
    }
}
