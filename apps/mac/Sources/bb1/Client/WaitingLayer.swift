import AppKit

/// Over the stream while there's no connection ("Reconnecting…"): the last picture darkened, and bb1's face
/// looking around for the other computer, as on the main window's connecting screen (apps/ui, Connecting.tsx).
final class WaitingLayer: CALayer {
    private static let faceSize = CGSize(width: 84, height: 66)
    /// One look around, in seconds: right (as in the logo), left, up, and back.
    private static let period = 4.8

    private let face = CALayer()
    private let eyes = CALayer()
    private let blink = CALayer()
    private let title = CATextLayer()

    override init() {
        super.init()
        backgroundColor = NSColor.black.withAlphaComponent(0.66).cgColor
        isHidden = true

        face.bounds = CGRect(origin: .zero, size: WaitingLayer.faceSize)
        face.backgroundColor = NSColor.white.cgColor
        face.cornerRadius = 19
        // As in the logo: 11×25, 17 from the top, looking to the right.
        eyes.frame = CGRect(x: 33, y: 66 - 17 - 25, width: 35, height: 25)
        blink.frame = eyes.bounds
        for x in [0, 24] as [CGFloat] {
            let eye = CALayer()
            eye.frame = CGRect(x: x, y: 0, width: 11, height: 25)
            eye.cornerRadius = 5.5
            eye.backgroundColor = NSColor(srgbRed: 11 / 255, green: 11 / 255, blue: 12 / 255, alpha: 1).cgColor
            blink.addSublayer(eye)
        }
        eyes.addSublayer(blink)
        face.addSublayer(eyes)
        addSublayer(face)

        title.alignmentMode = .center
        title.isWrapped = true
        title.truncationMode = .end
        addSublayer(title)
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    override var contentsScale: CGFloat {
        didSet { title.contentsScale = contentsScale }
    }

    /// Shows the text under the face (nil: hides it all).
    func set(_ text: String?) {
        guard let text else {
            isHidden = true
            for l in [face, eyes, blink] { l.removeAllAnimations() }
            return
        }
        title.string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: NSColor.white])
        if isHidden || face.animation(forKey: "lean") == nil { lookAround() }
        isHidden = false
    }

    override func layoutSublayers() {
        super.layoutSublayers()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        face.position = CGPoint(x: bounds.midX.rounded(), y: (bounds.midY + 34).rounded())
        let width = max(0, min(bounds.width - 40, 520))
        title.frame = CGRect(x: ((bounds.width - width) / 2).rounded(), y: (bounds.midY - 84).rounded(), width: width, height: 48)
        CATransaction.commit()
    }

    private func lookAround() {
        // Stay, move, stay, … (the same moments as the page's @keyframes look and lean).
        let times: [NSNumber] = [0, 0.22, 0.30, 0.52, 0.60, 0.78, 0.88, 1]
        func add(_ key: String, _ name: String, _ values: [CGFloat], to layer: CALayer) {
            let a = CAKeyframeAnimation(keyPath: key)
            a.values = values
            a.keyTimes = times
            a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: values.count - 1)
            a.duration = WaitingLayer.period
            a.repeatCount = .infinity
            layer.add(a, forKey: name)
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        add("transform.translation.x", "lookX", [0, 0, -17, -17, -8.5, -8.5, 0, 0], to: eyes)
        add("transform.translation.y", "lookY", [0, 0, 0, 0, 6, 6, 0, 0], to: eyes)
        let tilt = CGFloat.pi / 180
        add("transform.rotation.z", "lean", [-2.5 * tilt, -2.5 * tilt, 3 * tilt, 3 * tilt, 0, 0, -2.5 * tilt, -2.5 * tilt], to: face)

        let b = CAKeyframeAnimation(keyPath: "transform.scale.y")
        b.values = [1, 1, 0.08, 1, 1, 0.08, 1, 1, 0.08, 1, 1] as [CGFloat]
        b.keyTimes = [0, 0.24, 0.26, 0.28, 0.54, 0.56, 0.58, 0.82, 0.835, 0.85, 1]
        b.duration = WaitingLayer.period
        b.repeatCount = .infinity
        blink.add(b, forKey: "blink")
    }
}
