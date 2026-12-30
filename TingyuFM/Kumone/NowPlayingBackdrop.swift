// SPDX-License-Identifier: LGPL-3.0-only
// Adapted for TingyuFM from missuo/kumone, Sources/Kumone/Features/Player/NowPlayingBackdrop+iOS.swift
// See NOTICE for revision and changes.
#if os(iOS)
import CoreImage
import UIKit

/// The page's artwork-tinted backdrop (`NowPlayingView.backdrop`): a
/// primary → secondary diagonal, a soft white glow from the top-leading
/// corner and a darkening toward the bottom. Colour changes crossfade over
/// 0.8 s.
final class NowPlayingBackdropView: UIView {
    private let base = CAGradientLayer()
    private let glow = CAGradientLayer()
    private let shade = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        base.startPoint = CGPoint(x: 0, y: 0)
        base.endPoint = CGPoint(x: 1, y: 1)
        glow.type = .radial
        glow.colors = [UIColor.white.withAlphaComponent(0.12).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        shade.colors = [UIColor.black.withAlphaComponent(0).cgColor, UIColor.black.withAlphaComponent(0.35).cgColor]
        for layer in [base, glow, shade] { self.layer.addSublayer(layer) }
        setColors(.fallback, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        base.frame = bounds
        glow.frame = CGRect(x: -700, y: -700, width: 1400, height: 1400)
        shade.frame = bounds
        CATransaction.commit()
    }

    func setColors(_ colors: ArtworkColors, animated: Bool) {
        let new = [colors.primaryColor.cgColor, colors.secondaryColor.cgColor]
        if animated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            let animation = CABasicAnimation(keyPath: "colors")
            animation.fromValue = base.presentation()?.colors ?? base.colors
            animation.toValue = new
            animation.duration = 0.8
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            base.add(animation, forKey: "colors")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        base.colors = new
        CATransaction.commit()
    }
}
#endif
