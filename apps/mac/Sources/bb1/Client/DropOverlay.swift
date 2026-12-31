import AppKit
import BB1Core

/// What the stream window shows over the other computer's screen: "Drop to send to Kenobi" while files are
/// dragged over it, which then shrinks into the transfer's progress in the corner, and ends in a tick.
/// One card that changes shape; Linux and Windows draw the same one (core/overlay.rs). Main thread only.
final class DropOverlay {
    let layer = CALayer()

    /// How long the card says everything before it shrinks to its ring, and how long the end stays.
    private static let spelledOut = 4.0, doneFor = 3.0, failedFor = 8.0
    private static let ink = NSColor(srgbRed: 11 / 255, green: 11 / 255, blue: 12 / 255, alpha: 1)
    private static let warn = NSColor(srgbRed: 1, green: 0.62, blue: 0.35, alpha: 1)
    private static let ringRadius: CGFloat = 14

    /// A transfer as the card shows it.
    private struct Shown: Equatable {
        let id: String
        let name: String
        let text: String
        let fraction: Double
        let incoming: Bool
        /// nil: still going. false: it failed.
        let done: Bool?
    }

    private enum Shape { case hidden, card, pill, ring }

    private let shade = CALayer()
    private let box = CALayer()
    // "Drop to send to …"
    private let card = CALayer()
    private let disc = CALayer()
    private let bigArrow = CAShapeLayer()
    private let title = CATextLayer()
    // The transfer
    private let pill = CALayer()
    private let dial = CALayer()
    private let track = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let arrow = CAShapeLayer()
    private let full = CALayer()
    private let mark = CAShapeLayer()
    private let words = CALayer()
    private let name = CATextLayer()
    private let line = CATextLayer()

    private var bounds = CGRect.zero
    /// Files hang over the window: who they'd go to.
    private var dropTo: String?
    private var transfer: Shown?
    /// The ones that ended and had their turn, and whether the going one is still spelled out.
    private var seen = Set<String>()
    private var first = true
    private var spelled = true
    private var shape = Shape.hidden
    private var later: DispatchWorkItem?

    init() {
        shade.backgroundColor = NSColor.black.cgColor
        shade.opacity = 0
        box.backgroundColor = NSColor(srgbRed: 0.086, green: 0.09, blue: 0.105, alpha: 0.94).cgColor
        box.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        box.borderWidth = 1
        box.cornerCurve = .continuous
        box.masksToBounds = true
        box.opacity = 0
        layer.addSublayer(shade)
        layer.addSublayer(box)

        disc.bounds = CGRect(x: 0, y: 0, width: 48, height: 48)
        disc.cornerRadius = 24
        disc.backgroundColor = NSColor.white.cgColor
        DropOverlay.stroke(bigArrow, DropOverlay.arrowPath(9, down: true), DropOverlay.ink, 3)
        bigArrow.position = CGPoint(x: 24, y: 24)
        disc.addSublayer(bigArrow)
        title.alignmentMode = .center
        card.addSublayer(disc)
        card.addSublayer(title)

        let r = DropOverlay.ringRadius
        dial.bounds = CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r)
        let circle = CGMutablePath()
        // From the top, clockwise.
        circle.addArc(center: .zero, radius: r, startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi, clockwise: true)
        DropOverlay.stroke(track, circle, NSColor.white.withAlphaComponent(0.22), 2.8)
        DropOverlay.stroke(ring, circle, .white, 2.8)
        ring.strokeEnd = 0.02
        full.bounds = CGRect(x: 0, y: 0, width: 2 * r + 2.8, height: 2 * r + 2.8)
        full.cornerRadius = r + 1.4
        full.opacity = 0
        // New words are just there, instead of fading over the old ones.
        for l in [title, name, line] { l.actions = ["contents": NSNull()] }
        for l in [track, ring, arrow, full, mark] as [CALayer] {
            l.position = CGPoint(x: r, y: r)
            dial.addSublayer(l)
        }
        words.addSublayer(name)
        words.addSublayer(line)
        pill.addSublayer(dial)
        pill.addSublayer(words)
        pill.opacity = 0
        box.addSublayer(card)
        box.addSublayer(pill)
    }

    var contentsScale: CGFloat = 2 {
        didSet {
            for l in [title, name, line, bigArrow, track, ring, arrow, mark] as [CALayer] { l.contentsScale = contentsScale }
        }
    }

    func layout(_ bounds: CGRect) {
        self.bounds = bounds
        apply(0)
    }

    /// Files are dragged over the window (who they'd go to), or left it.
    func drag(to name: String?) {
        guard name != dropTo else { return }
        dropTo = name
        apply(0.32)
    }

    var isOver: Bool { dropTo != nil }

    /// The transfers with this stream's computer, newest first.
    func show(_ all: [Transfer]) {
        let ended = all.filter(\.over).map(\.id)
        // Those that ended before this window opened aren't news.
        if first { seen.formUnion(ended) }
        first = false
        let news = { (t: Transfer) in t.phase != .cancelled && (!t.over || !self.seen.contains(t.id)) }
        let going = all.firstIndex { !$0.over }
        let here = all.firstIndex { $0.id == transfer?.id && $0.over && news($0) }
        // One that ends says so before another gets its place, unless that one's newer.
        var pick = going ?? all.firstIndex(where: news)
        if let here, going.map({ $0 > here }) ?? true { pick = here }
        // The others had their chance: they don't come up later.
        let picked = pick.map { all[$0] }
        seen.formUnion(ended.filter { $0 != picked?.id })
        let t = picked.map { t -> Shown in
            let done: Bool? = t.over ? t.phase == .done : nil
            // Who it is, is on screen already: what matters is how far it is.
            return Shown(id: t.id, name: t.name, text: t.phase == .moving ? t.progress : t.status, fraction: t.fraction,
                         incoming: t.incoming, done: done)
        }
        guard t != transfer else { return }
        guard let t else {
            // Cancelled: it goes. One that ended stays until it had its time.
            if transfer?.done == nil { transfer = nil; later?.cancel(); apply(0.25) }
            return
        }
        let before = transfer
        transfer = t
        if before?.id != t.id {
            quietly {
                ring.strokeEnd = 0.02
                full.opacity = 0
                full.transform = CATransform3DMakeScale(0.5, 0.5, 1)
                mark.strokeEnd = 0
                arrow.opacity = 1
            }
        }
        if before?.id != t.id || before?.done != t.done {
            spelled = true
            let id = t.id
            if let ok = t.done {
                after(ok ? DropOverlay.doneFor : DropOverlay.failedFor) { [weak self] in
                    self?.seen.insert(id)
                    self?.transfer = nil
                    self?.apply(0.25)
                }
            } else {
                after(DropOverlay.spelledOut) { [weak self] in
                    self?.spelled = false
                    self?.apply(0.4)
                }
            }
            apply(0.4)
        } else {
            apply(0.25)
        }
    }

    private func after(_ seconds: Double, _ body: @escaping () -> Void) {
        later?.cancel()
        let work = DispatchWorkItem(block: body)
        later = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // MARK: Drawing

    private func quietly(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }

    /// Moves everything to where it belongs now, over `duration` seconds (0: at once).
    private func apply(_ duration: Double) {
        let next: Shape = dropTo != nil ? .card : transfer == nil ? .hidden : spelled ? .pill : .ring
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        let room = bounds.width - 40
        quietly {
            layer.frame = bounds
            shade.frame = CGRect(origin: .zero, size: bounds.size)
        }

        // What's written changes at once; where it is, slides.
        if let dropTo {
            let text = DropOverlay.text("Drop to send to \(dropTo)", 16, .semibold, .white)
            quietly { title.string = DropOverlay.fit(text, max(room, 120) - 40) }
        }
        var wordsWidth: CGFloat = 0
        if let t = transfer {
            let ink = t.done == false ? DropOverlay.warn : NSColor.white
            let top = DropOverlay.text(t.name, 13.5, .semibold, .white)
            let below = DropOverlay.text(t.text, 12, .regular, t.done == false ? ink : ink.withAlphaComponent(0.62))
            wordsWidth = max(0, min(ceil(max(top.size().width, below.size().width)) + 2, t.done == false ? 380 : 260, room - 84))
            quietly {
                name.string = DropOverlay.fit(top, wordsWidth)
                line.string = DropOverlay.fit(below, wordsWidth)
                track.strokeColor = ink.withAlphaComponent(0.22).cgColor
                ring.strokeColor = ink.cgColor
                full.backgroundColor = ink.cgColor
                if t.done == nil {
                    DropOverlay.stroke(arrow, DropOverlay.arrowPath(5.5, down: t.incoming), .white, 2.4)
                } else {
                    DropOverlay.stroke(mark, t.done == true ? DropOverlay.tick : DropOverlay.bang, DropOverlay.ink, 2.8)
                }
                words.frame = CGRect(x: 64, y: 0, width: wordsWidth, height: 60)
                name.frame = CGRect(x: 0, y: 30, width: wordsWidth, height: 18)
                line.frame = CGRect(x: 0, y: 12, width: wordsWidth, height: 16)
            }
        }

        var frame = box.frame, radius = box.cornerRadius
        switch next {
        case .card:
            let wide = ceil((title.string as? NSAttributedString)?.size().width ?? 0) + 72
            let size = CGSize(width: min(max(wide, 240), max(room, 120)), height: 148)
            frame = CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width, height: size.height)
            radius = 26
        case .pill:
            let width = 64 + wordsWidth + 20
            frame = CGRect(x: bounds.width - 20 - width, y: 20, width: width, height: 60)
            radius = 20
        case .ring:
            frame = CGRect(x: bounds.width - 68, y: 20, width: 48, height: 48)
            radius = 24
        case .hidden: break
        }
        frame = frame.integral
        func place() {
            box.bounds = CGRect(origin: .zero, size: frame.size)
            box.position = CGPoint(x: frame.midX, y: frame.midY)
            box.cornerRadius = radius
            card.frame = box.bounds
            pill.frame = box.bounds
            disc.position = CGPoint(x: frame.width / 2, y: frame.height / 2 + 18)
            title.frame = CGRect(x: 20, y: frame.height / 2 - 46, width: max(0, frame.width - 40), height: 22)
            dial.position = CGPoint(x: next == .ring ? 24 : 34, y: frame.height / 2)
        }
        let small = CATransform3DMakeScale(0.9, 0.9, 1)
        if shape == .hidden, next != .hidden {
            // It comes up where it's needed, a little smaller than it is.
            quietly {
                place()
                box.transform = small
                card.opacity = next == .card ? 1 : 0
                pill.opacity = next == .card ? 0 : 1
            }
            CATransaction.flush()
        }
        if next == .card, shape != .card { bob(true) } else if next != .card, shape == .card { bob(false) }
        shape = next

        CATransaction.begin()
        if duration == 0 {
            CATransaction.setDisableActions(true)
        } else {
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.2, 0.85, 0.25, 1))
        }
        shade.opacity = dropTo == nil ? 0 : 0.5
        box.opacity = next == .hidden ? 0 : 1
        box.transform = next == .hidden ? small : CATransform3DIdentity
        if next != .hidden {
            place()
            card.opacity = next == .card ? 1 : 0
            pill.opacity = next == .card ? 0 : 1
            words.opacity = next == .pill ? 1 : 0
        }
        if let t = transfer {
            ring.strokeEnd = CGFloat(t.done == true ? 1.0 : max(0.02, t.fraction))
            full.opacity = t.done == nil ? 0 : 1
            full.transform = t.done == nil ? CATransform3DMakeScale(0.5, 0.5, 1) : CATransform3DIdentity
            arrow.opacity = t.done == nil ? 1 : 0
        }
        CATransaction.commit()

        // Drawn as a pen would, once there's something to draw it on.
        if transfer?.done != nil, mark.strokeEnd == 0 {
            quietly { mark.strokeEnd = 1 }
            let pen = CABasicAnimation(keyPath: "strokeEnd")
            pen.fromValue = 0
            pen.toValue = 1
            pen.duration = 0.3
            pen.beginTime = CACurrentMediaTime() + 0.16
            pen.fillMode = .backwards
            pen.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            mark.add(pen, forKey: "pen")
        }
    }

    /// The arrow keeps pointing down.
    private func bob(_ on: Bool) {
        bigArrow.removeAnimation(forKey: "bob")
        guard on else { return }
        let a = CABasicAnimation(keyPath: "transform.translation.y")
        a.fromValue = 2.5
        a.toValue = -2.5
        a.duration = 0.63
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        bigArrow.add(a, forKey: "bob")
    }

    private static func text(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
    }

    /// "A long name that…". (CATextLayer's own way leaves out the whole line.)
    private static func fit(_ s: NSAttributedString, _ width: CGFloat) -> NSAttributedString {
        guard s.length > 0, ceil(s.size().width) > width else { return s }
        let attributes = s.attributes(at: 0, effectiveRange: nil)
        var text = s.string
        while !text.isEmpty {
            text.removeLast()
            let short = NSAttributedString(string: text.trimmingCharacters(in: .whitespaces) + "…", attributes: attributes)
            if ceil(short.size().width) <= width { return short }
        }
        return NSAttributedString()
    }

    private static func stroke(_ l: CAShapeLayer, _ path: CGPath, _ color: NSColor, _ width: CGFloat) {
        l.path = path
        l.fillColor = nil
        l.strokeColor = color.cgColor
        l.lineWidth = width
        l.lineCap = .round
        l.lineJoin = .round
    }

    /// Around 0, 0. (y goes up here.)
    private static func arrowPath(_ size: CGFloat, down: Bool) -> CGPath {
        let d: CGFloat = down ? -1 : 1
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: -size * d))
        p.addLine(to: CGPoint(x: 0, y: size * d))
        p.move(to: CGPoint(x: -size * 0.8, y: size * 0.2 * d))
        p.addLine(to: CGPoint(x: 0, y: size * d))
        p.addLine(to: CGPoint(x: size * 0.8, y: size * 0.2 * d))
        return p
    }

    private static let tick: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: -5.6, y: -0.4))
        p.addLine(to: CGPoint(x: -1.8, y: -4.2))
        p.addLine(to: CGPoint(x: 5.8, y: 4))
        return p
    }()

    private static let bang: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: 6))
        p.addLine(to: CGPoint(x: 0, y: -1.5))
        p.move(to: CGPoint(x: 0, y: -6))
        p.addLine(to: CGPoint(x: 0, y: -6.1))
        return p
    }()
}
