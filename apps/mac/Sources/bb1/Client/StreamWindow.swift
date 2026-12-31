import AppKit
import AVFoundation
import BB1Core

/// A line in the overlay card (top left of the stream).
enum OverlayLine {
    case notice(String)
    case warning(String)
    case stat(String)
    case hint(String)
}

/// A dark, padded card with text, drawn over the stream so it reads on any picture.
/// One layout manager both measures and draws the text, so the card always fits it exactly.
final class OverlayCard: CALayer {
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer()
    static let padding = CGSize(width: 14, height: 10)

    override init() {
        super.init()
        backgroundColor = NSColor(srgbRed: 0.075, green: 0.078, blue: 0.086, alpha: 0.94).cgColor
        borderColor = NSColor.white.withAlphaComponent(0.1).cgColor
        borderWidth = 1
        cornerRadius = 10
        shadowColor = NSColor.black.cgColor
        shadowOpacity = 0.45
        shadowRadius = 14
        shadowOffset = CGSize(width: 0, height: -4)
        needsDisplayOnBoundsChange = true
        isHidden = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    /// Shows the text (or hides the card) and returns the card's size for at most `maxWidth`.
    @discardableResult
    func set(_ string: NSAttributedString?, maxWidth: CGFloat) -> CGSize {
        guard let string, string.length > 0 else { isHidden = true; return .zero }
        container.size = CGSize(width: max(40, maxWidth - 2 * OverlayCard.padding.width), height: .greatestFiniteMagnitude)
        storage.setAttributedString(string)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        isHidden = false
        setNeedsDisplay()
        return CGSize(width: ceil(used.width) + 2 * OverlayCard.padding.width,
                      height: ceil(used.height) + 2 * OverlayCard.padding.height)
    }

    override func draw(in ctx: CGContext) {
        guard storage.length > 0 else { return }
        ctx.saveGState()
        // The text system draws top-down.
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        layout.drawGlyphs(forGlyphRange: layout.glyphRange(for: container),
                          at: CGPoint(x: OverlayCard.padding.width, y: OverlayCard.padding.height))
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
    }
}

/// The remote screen plus mouse input. Keyboard input is handled by `KeyboardCapture`.
final class VideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let overlay = OverlayCard()
    private let waiting = WaitingLayer()
    /// Files on their way over this window, and the transfer after that.
    let drops = DropOverlay()
    /// Who files dropped here go to (nil: nobody right now), and the ones that were.
    var dropName: () -> String? = { nil }
    var onDropped: (([String]) -> Void)?
    private var overlayText: NSAttributedString?
    private let blankCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    var streamSize = CGSize(width: 16, height: 9) { didSet { relayout() } }
    var hideLocalCursor = true {
        didSet { if hideLocalCursor != oldValue { window?.invalidateCursorRects(for: self); updateCursor() } }
    }
    /// The host's current cursor shape, when this Mac's cursor is used over the stream.
    var remoteCursor: NSCursor? {
        didSet { window?.invalidateCursorRects(for: self); updateCursor() }
    }
    private var shownCursor: NSCursor { hideLocalCursor ? blankCursor : (remoteCursor ?? .arrow) }
    var invertScroll = false
    var scale = ScaleMode.fit { didSet { relayout() } }
    var inputEnabled: () -> Bool = { false }
    /// Called when the user clicks the picture while bb1 isn't taking input (to take control again).
    var onClickToControl: (() -> Void)?
    /// The pointer moved onto (true) or off (false) the picture.
    var onPointerOverPicture: ((Bool) -> Void)?
    var onInput: ((ControlMessage) -> Void)?
    /// Mouse buttons held down that started on the picture (a drag keeps control until it ends).
    private var buttonsHeld = 0
    private var swallowMouseUp = false
    private var lastPointerOver = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        layer!.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer!.addSublayer(displayLayer)
        layer!.addSublayer(overlay)
        layer!.addSublayer(waiting)
        layer!.addSublayer(drops.layer)
        registerForDraggedTypes(DroppedFiles.types)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { true }
    /// Keys typed while this Mac has control (pointer off the picture): no beep. Menu shortcuts still work.
    override func keyDown(with event: NSEvent) {}

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        overlay.contentsScale = scale
        waiting.contentsScale = scale
        drops.contentsScale = scale
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
    }

    private func relayout() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = videoRect
        displayLayer.videoGravity = .resize
        let size = overlay.set(overlayText, maxWidth: min(bounds.width - 32, 600))
        overlay.frame = CGRect(x: 16, y: bounds.height - 16 - size.height, width: size.width, height: size.height)
        waiting.frame = bounds
        drops.layout(bounds)
        CATransaction.commit()
        window?.invalidateCursorRects(for: self)
    }

    func setOverlay(_ lines: [OverlayLine]?) {
        overlayText = lines.flatMap { $0.isEmpty ? nil : VideoView.format($0) }
        relayout()
    }

    /// What it's waiting for ("Reconnecting…"), over the last picture. nil: there's a live picture.
    func setWaiting(_ text: String?) { waiting.set(text) }

    private static func format(_ lines: [OverlayLine]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let spaced = NSMutableParagraphStyle()
        spaced.paragraphSpacing = 4
        spaced.lineSpacing = 1
        for (i, line) in lines.enumerated() {
            let font: NSFont, color: NSColor, text: String
            switch line {
            case .notice(let t): text = t; font = .systemFont(ofSize: 13, weight: .medium); color = .white
            case .warning(let t): text = t; font = .systemFont(ofSize: 13, weight: .semibold)
                color = NSColor(srgbRed: 1, green: 0.8, blue: 0.4, alpha: 1)
            case .stat(let t):
                // Wrap between items ("60 fps · RTT 7 ms"), never inside one.
                text = t.components(separatedBy: " · ").map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: " · ")
                font = .monospacedSystemFont(ofSize: 11.5, weight: .regular); color = NSColor.white.withAlphaComponent(0.88)
            case .hint(let t): text = t; font = .systemFont(ofSize: 11.5, weight: .regular); color = NSColor.white.withAlphaComponent(0.55)
            }
            out.append(NSAttributedString(string: (i == 0 ? "" : "\n") + text,
                                          attributes: [.font: font, .foregroundColor: color, .paragraphStyle: spaced]))
        }
        return out
    }

    // MARK: Files dropped here

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let name = dropName(), DroppedFiles.count(sender) > 0 else { return [] }
        drops.drag(to: name)
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { drops.isOver ? .copy : [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { drops.drag(to: nil) }
    override func draggingEnded(_ sender: NSDraggingInfo) { drops.drag(to: nil) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        DroppedFiles.take(sender) { [weak self] in self?.onDropped?($0) }
    }

    // MARK: Cursor

    override func resetCursorRects() {
        addCursorRect(videoRect, cursor: shownCursor)
    }

    private func updateCursor() {
        guard let window, window.isKeyWindow else { return }
        if pointerOverPicture { shownCursor.set() }
    }

    /// The pointer is on the picture (not the black bars, the title bar or outside the window).
    var pointerOverPicture: Bool {
        guard let window else { return false }
        return videoRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    /// Input goes to the host while the pointer is on the picture, or while a drag that started there lasts.
    var controlsHost: Bool { buttonsHeld > 0 || pointerOverPicture }

    private func pointerMoved() {
        let over = pointerOverPicture
        guard over != lastPointerOver else { return }
        lastPointerOver = over
        // Mid-drag the host keeps the pointer; the change is reported when the button comes up.
        if buttonsHeld == 0 { onPointerOverPicture?(over) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    override func cursorUpdate(with event: NSEvent) {
        if pointerOverPicture { shownCursor.set() } else { NSCursor.arrow.set() }
    }

    override func mouseEntered(with event: NSEvent) { pointerMoved() }
    override func mouseExited(with event: NSEvent) { pointerMoved() }

    // MARK: Mouse

    /// Where the picture is drawn inside the view, for the current scale mode.
    var videoRect: CGRect {
        switch scale {
        case .fit:
            return AVMakeRect(aspectRatio: streamSize, insideRect: bounds)
        case .stretch:
            return bounds
        case .actual:
            let s = window?.backingScaleFactor ?? 2
            let size = CGSize(width: streamSize.width / s, height: streamSize.height / s)
            return CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded(),
                          width: size.width, height: size.height)
        }
    }

    private func position(_ event: NSEvent) -> (Double, Double) {
        let p = convert(event.locationInWindow, from: nil)
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return (0, 0) }
        let x = (p.x - rect.minX) / rect.width
        let y = 1 - (p.y - rect.minY) / rect.height
        return (min(max(x, 0), 1), min(max(y, 0), 1))
    }

    private func sendMove(_ event: NSEvent) {
        guard inputEnabled() else { return }
        let (x, y) = position(event)
        onInput?(.mouseMove(MouseMoveMsg(x: x, y: y)))
    }

    private func sendButton(_ button: Int, _ down: Bool, _ event: NSEvent) {
        guard inputEnabled() else { return }
        let (x, y) = position(event)
        onInput?(.mouseButton(MouseButtonMsg(button: button, down: down, clicks: event.clickCount, x: x, y: y)))
    }

    override func mouseMoved(with event: NSEvent) {
        pointerMoved()
        if pointerOverPicture { sendMove(event) }
    }
    override func mouseDragged(with event: NSEvent) { sendMove(event) }
    override func rightMouseDragged(with event: NSEvent) { sendMove(event) }
    override func otherMouseDragged(with event: NSEvent) { sendMove(event) }

    /// A press on the picture. Off the picture (the black bars) it does nothing: that's this Mac's side.
    private func press(_ button: Int, _ event: NSEvent) {
        guard pointerOverPicture else { return }
        if !inputEnabled() {
            // This click only takes control back; it isn't passed on to the host.
            swallowMouseUp = true
            onClickToControl?()
            return
        }
        buttonsHeld += 1
        sendButton(button, true, event)
    }

    private func release(_ button: Int, _ event: NSEvent) {
        if swallowMouseUp { swallowMouseUp = false; return }
        guard buttonsHeld > 0 else { return }
        buttonsHeld -= 1
        sendButton(button, false, event)
        if buttonsHeld == 0 {
            // The drag ended off the picture: hand control back now.
            lastPointerOver = pointerOverPicture
            if !lastPointerOver { onPointerOverPicture?(false) }
        }
    }

    override func mouseDown(with event: NSEvent) { press(0, event) }
    override func mouseUp(with event: NSEvent) { release(0, event) }
    override func rightMouseDown(with event: NSEvent) { press(1, event) }
    override func rightMouseUp(with event: NSEvent) { release(1, event) }
    override func otherMouseDown(with event: NSEvent) { press(event.buttonNumber, event) }
    override func otherMouseUp(with event: NSEvent) { release(event.buttonNumber, event) }

    /// Re-read where the pointer is (it isn't tracked while the window isn't focused).
    func syncPointer() { if buttonsHeld == 0 { lastPointerOver = pointerOverPicture } }

    /// Control left this view (window lost focus, released): forget held buttons.
    func resetButtons() {
        buttonsHeld = 0
        swallowMouseUp = false
    }

    override func scrollWheel(with event: NSEvent) {
        guard inputEnabled(), pointerOverPicture else { return }
        let sign = invertScroll ? -1.0 : 1.0
        onInput?(.scroll(ScrollMsg(dx: event.scrollingDeltaX * sign, dy: event.scrollingDeltaY * sign,
                                   precise: event.hasPreciseScrollingDeltas,
                                   phase: event.phase.rawValue, momentum: event.momentumPhase.rawValue)))
    }
}

/// One stream window and its connection, plus the stream options (menus and shortcuts).
///
/// Control follows the pointer: on the host's picture, keyboard and mouse go to the host; off it (the
/// title bar, the black bars, outside the window) they stay on this Mac, where the normal shortcuts work.
/// ⌘⎋ hands control back without moving the pointer (the way out of full screen).
final class StreamWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let view: VideoView
    let connection: ClientConnection
    let target: ClientTarget
    private let renderer: FrameRenderer
    private var keyboard: KeyboardCapture!
    private var settings = ClientSettings.load()
    private var connected = false
    private var showStats = ProcessInfo.processInfo.environment["BB1_SHOW_STATS"] != nil // tests
    private var lastStats: ClientStats?
    private var notice: String?
    private var config: StreamConfig?
    /// The host's screens (nil: it didn't say). The Screen menu shows when there's more than one.
    private var displays: DisplaysMsg?
    private var windowedFrame: NSRect?
    private var wasCapturing = false
    /// ⌘⎋ gave control back to this Mac; it returns when the pointer comes back onto the picture or you click it.
    private var handedBack = false
    var onClosed: ((String?) -> Void)?
    var onPairedHost: (() -> Void)?
    /// Status text, connected, latest stats (for the menu bar).
    var onUpdate: ((String, Bool, ClientStats?) -> Void)?
    private var endReason: String?
    private var ended = false
    /// Connecting without a window: the dashboard shows how it's going, and the window comes with the first picture.
    private var hidden = false
    /// The pairing code is asked for on the dashboard then.
    var onCodeWanted: ((@escaping (String?) -> Void) -> Void)?
    /// The window is up and has faded in.
    var onShown: (() -> Void)?
    /// When this connection was made, and whether a picture has come over it (while `hidden`).
    private var connectedAt: Date?
    private var hasPicture = false
    private let firstPicture = Locked(false)
    /// The dashboard's screen opens out of the face when it's connected; let most of that play.
    private static let openingTime: TimeInterval = 0.55
    private var observers: [NSObjectProtocol] = []
    /// In the title bar: this Mac's microphone on or off there, in sight for as long as it's on.
    private let micButton = NSButton()
    private let sendButton = NSButton()
    private var micStatus = MicStatus.off

    init(target: ClientTarget) {
        self.target = target
        view = VideoView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        connection = ClientConnection(target: target)
        renderer = FrameRenderer(layer: view.displayLayer)
        super.init()

        view.invertScroll = settings.invertScroll
        view.scale = settings.scale
        window.contentView = view
        window.delegate = self
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        // Black like the picture's surroundings, whatever this Mac's own look is (a light one made it white).
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        window.center()
        // Only one window can own the saved position; a second stream opens a little down and to the right.
        if let other = NSApp.windows.last(where: { $0 !== window && $0.isVisible && $0.title.hasPrefix("bb1 — ") }) {
            window.setFrame(other.frame, display: false)
            window.setFrameTopLeftPoint(NSPoint(x: other.frame.minX + 28, y: other.frame.maxY - 28))
        } else {
            window.setFrameAutosaveName("bb1.stream")
        }

        let renderer = self.renderer, connection = self.connection
        // Weak: the decoder belongs to the connection, so a strong capture would keep both alive forever.
        let firstPicture = self.firstPicture
        connection.decoder.onFrame = { [weak self, weak connection] pixelBuffer, captureUs in
            renderer.enqueue(pixelBuffer)
            connection?.markDisplayed(captureUs: captureUs)
            let isFirst = firstPicture.with { (seen: inout Bool) -> Bool in
                defer { seen = true }
                return !seen
            }
            if isFirst {
                DispatchQueue.main.async {
                    self?.hasPicture = true
                    self?.showWhenReady()
                }
            }
        }
        connection.onDisplayStall = { renderer.reset() }
        connection.onStatus = { [weak self] text, connected in
            guard let self else { return }
            self.connected = connected
            if connected { self.showTransfers() }
            self.onUpdate?(text, connected, nil)
            self.view.setWaiting(connected ? nil : text)
            if connected {
                if self.connectedAt == nil { self.connectedAt = Date() }
                self.showWhenReady()
            } else {
                self.connectedAt = nil
                self.hasPicture = false
                self.firstPicture.with { $0 = false }
            }
            if !connected { self.keyboard.reset() }
            if connected {
                self.connection.setSound(self.settings.sound)
                if self.settings.micHosts.contains(self.target.label), self.micStatus == .off { self.turnMicOn(asked: false) }
                // Tell the host every time we connect, not only when the option changes.
                self.connection.send(.setCursorInVideo(self.settings.cursorInVideo))
            }
            self.updateCaptureState()
        }
        connection.onConfig = { [weak self] c in self?.apply(c) }
        connection.askCode = { [weak self] host, reply in
            guard let self else { reply(nil); return }
            if self.hidden, let ask = self.onCodeWanted { ask(reply) } else { self.askForCode(host, reply) }
        }
        connection.onCursor = { [weak self] c in
            guard let image = NSImage(data: c.png) else { return }
            image.size = NSSize(width: c.width, height: c.height)
            self?.view.remoteCursor = NSCursor(image: image, hotSpot: NSPoint(x: c.hotX, y: c.hotY))
        }
        connection.onPaired = { [weak self] known in
            self?.flash("Paired with \(known.name). It'll connect on its own from now on.")
            self?.onPairedHost?()
        }
        connection.onNotice = { [weak self] text in
            // "The host can't…" stays until it's fixed; anything else is just news.
            if text.hasPrefix("The host") {
                self?.notice = text
                self?.refreshOverlay()
            } else {
                self?.flash(text, for: 10)
            }
        }
        connection.onStats = { [weak self] s in
            guard let self else { return }
            self.lastStats = s
            self.refreshOverlay()
            if self.connected { self.onUpdate?("Connected to \(MacNames.display(target.label))", true, s) }
        }
        connection.onMic = { [weak self] status in self?.micChanged(status) }
        connection.onDisplays = { [weak self] d in self?.displays = d }
        connection.onFileWaiting = { [weak connection] offer, route in
            guard let connection else { return }
            FileDesk.shared.files.fetch(offer, from: route, name: FileDesk.name(of: connection))
        }
        view.dropName = { [weak self] in
            guard let self, self.connected else { return nil }
            return FileDesk.name(of: self.connection)
        }
        view.onDropped = { [weak self] in self?.sendFiles($0) }
        observers.append(NotificationCenter.default.addObserver(forName: FileDesk.changed, object: nil, queue: .main) { [weak self] _ in
            self?.showTransfers()
        })
        connection.onEnded = { [weak self] reason in
            self?.endReason = reason
            self?.close()
        }

        view.inputEnabled = { [weak self] in (self?.isCapturing ?? false) && (self?.settings.input.mouse ?? false) }
        view.onInput = { connection.send($0) }
        view.onClickToControl = { [weak self] in
            guard let self else { return }
            self.handedBack = false
            self.window.makeKey()
            NSApp.activate(ignoringOtherApps: true)
            self.updateCaptureState()
        }
        view.onPointerOverPicture = { [weak self] over in
            guard let self else { return }
            if over { self.handedBack = false }
            self.updateCaptureState()
        }
        keyboard = KeyboardCapture(
            isActive: { [weak self] in self?.isCapturing ?? false },
            onKey: { connection.send(.key($0)) },
            onGiveBack: { [weak self] in self?.releaseInput() })
        keyboard.forwardKeys = { [weak self] in self?.settings.input.keyboard ?? false }
        keyboard.onCapsLock = { connection.send(.capsLock($0)) }
        keyboard.canStepScreens = { [weak self] in (self?.displays?.displays.count ?? 0) > 1 }
        keyboard.onScreenStep = { [weak self] step in self?.stepScreen(step) }
        connection.setSound(settings.sound)

        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.updateCaptureState()
            })
        }
        addTitleButtons()
        updateTitle()
    }

    /// Connected, bb1 in front with this window focused, and the pointer on the picture: input goes to the host.
    private var isCapturing: Bool { connected && NSApp.isActive && window.isKeyWindow && !handedBack && view.controlsHost }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        view.setWaiting("Connecting to \(MacNames.display(target.label))…")
        keyboard.start()
        connection.start()
    }

    /// Connects without its window, which comes up by itself with the first picture (or `showNow`).
    func connectHidden() {
        hidden = true
        view.setWaiting("Connecting to \(MacNames.display(target.label))…")
        keyboard.start()
        connection.start()
    }

    /// Connected, with a picture to show, and the dashboard's animation has had its moment: the window fades in.
    private func showWhenReady() {
        guard hidden, let connectedAt else { return }
        // Without a picture (the host can't capture its screen, say), show the window anyway: it says why.
        let wait = hasPicture && config != nil ? StreamWindowController.openingTime : 3
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wait - Date().timeIntervalSince(connectedAt))) { [weak self] in
            guard let self, self.connectedAt == connectedAt else { return }
            self.showNow()
        }
    }

    func showNow() {
        guard hidden, !ended else { return }
        hidden = false
        window.alphaValue = 0
        window.ignoresMouseEvents = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            self.window.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            guard let self, !self.ended else { return }
            self.window.alphaValue = 1
            self.updateCaptureState()
            self.onShown?()
        })
    }

    /// Closes the window (also one that hasn't come up yet) and the connection.
    func close() {
        window.close()
        tearDown()
    }

    private func apply(_ c: StreamConfig) {
        let first = config == nil
        config = c
        view.streamSize = CGSize(width: c.width, height: c.height)
        if first, window.styleMask.contains(.fullScreen) == false, let screen = window.screen ?? NSScreen.main {
            // Start at 1 host pixel per point if it fits, else as large as fits.
            let visible = screen.visibleFrame.size
            var size = NSSize(width: c.width, height: c.height)
            let scale = min(1, visible.width * 0.9 / size.width, (visible.height - 30) * 0.9 / size.height)
            size = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            window.setContentSize(size)
            window.center()
        }
        if first, hidden {
            // On screen but see-through, so the first pictures are drawn and it fades in with one.
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFront(nil)
        }
    }

    /// First-time pairing: the host shows a 6-digit code; type it here.
    func askForCode(_ host: String, _ reply: @escaping (String?) -> Void) {
        view.setWaiting("Pairing with \(host)…")
        let alert = NSAlert()
        alert.messageText = "Pair with \(host)"
        alert.informativeText = "A 6-digit code is now showing on \(host)'s screen. Type it here. You only do this once."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 28))
        field.font = .monospacedDigitSystemFont(ofSize: 18, weight: .medium)
        field.alignment = .center
        field.placeholderString = "000000"
        alert.accessoryView = field
        alert.addButton(withTitle: "Pair")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        alert.beginSheetModal(for: window) { response in
            reply(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }

    // MARK: Input state

    private func updateCaptureState() {
        view.syncPointer()
        let now = isCapturing
        if now != wasCapturing {
            wasCapturing = now
            if now {
                Log.info("client: input → host (\(settings.input.title))")
                // Caps Lock may have changed while bb1 wasn't in front.
                connection.send(.capsLock(NSEvent.modifierFlags.contains(.capsLock)))
            } else {
                let why = !connected ? "not connected" : !NSApp.isActive ? "bb1 is in the background"
                    : !window.isKeyWindow ? "window not focused" : handedBack ? "⌘⎋" : "pointer left the picture"
                Log.info("client: input released (\(why))")
                connection.send(.releaseAll)
                keyboard.reset()
                view.resetButtons()
            }
        }
        updateTitle()
    }

    private func updateTitle() {
        window.title = "bb1 — \(MacNames.display(target.label))"
        // Hide this Mac's cursor over the picture only while it's actually driving the host's cursor.
        view.hideLocalCursor = settings.cursorInVideo && settings.input.mouse && isCapturing
    }

    // MARK: Options

    private func save() { settings.save() }

    @objc func toggleFullscreen() { window.toggleFullScreen(nil) }

    /// Window covers the whole screen (still a window); again to go back.
    @objc func toggleFillScreen() {
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen ?? NSScreen.main else { return }
        if let frame = windowedFrame {
            window.setFrame(frame, display: true, animate: true)
            windowedFrame = nil
        } else {
            windowedFrame = window.frame
            window.setFrame(screen.visibleFrame, display: true, animate: true)
        }
    }

    @objc func setScale(_ sender: NSMenuItem) {
        guard let mode = ScaleMode(rawValue: sender.representedObject as? String ?? "") else { return }
        settings.scale = mode
        view.scale = mode
        save()
    }

    @objc func setInput(_ sender: NSMenuItem) {
        guard let mode = InputMode(rawValue: sender.representedObject as? String ?? "") else { return }
        settings.input = mode
        save()
        connection.send(.releaseAll)
        keyboard.reset()
        Log.info("client: input mode \(mode.title)")
        flash("Input: \(mode.title)")
        updateTitle()
    }

    /// ⌘⎋: give the keyboard and mouse back to this Mac without moving the pointer. Moving back onto the
    /// picture (or clicking it) gives control to the host again.
    @objc func releaseInput() {
        guard !handedBack, isCapturing else { return }
        handedBack = true
        updateCaptureState()
        flash("This Mac has control. Click the picture to go back.")
    }

    @objc func toggleSound() {
        settings.sound.toggle()
        save()
        connection.setSound(settings.sound)
        flash(settings.sound ? "Sound on" : "Sound muted")
    }

    // MARK: Files

    @objc func pickFiles() {
        guard connected else { flash("Not connected right now"); return }
        FileDesk.shared.pick(for: FileDesk.name(of: connection)) { [weak self] in self?.sendFiles($0) }
    }

    private func sendFiles(_ paths: [String]) {
        guard !ended, !paths.isEmpty else { return }
        FileDesk.shared.files.send(paths, to: FileDesk.shared.recipient(for: connection))
    }

    /// What's going to this computer, or coming from it, in the corner.
    private func showTransfers() {
        guard !connection.peer.get.name.isEmpty else { return } // not connected yet
        let all = FileDesk.shared.files.transfers, there = FileDesk.name(of: connection)
        view.drops.show(all.filter { $0.peer == there })
    }

    // MARK: Microphone

    private func addTitleButtons() {
        micButton.isBordered = false
        micButton.imagePosition = .imageOnly
        micButton.target = self
        micButton.action = #selector(toggleMic)
        micButton.refusesFirstResponder = true
        micButton.frame = NSRect(x: 36, y: 0, width: 36, height: 28)
        micButton.autoresizingMask = [.height]
        sendButton.isBordered = false
        sendButton.imagePosition = .imageOnly
        sendButton.target = self
        sendButton.action = #selector(pickFiles)
        sendButton.refusesFirstResponder = true
        sendButton.frame = NSRect(x: 0, y: 0, width: 36, height: 28)
        sendButton.autoresizingMask = [.height]
        let tip = "Send files to \(MacNames.display(target.label)). You can also drop them on the picture."
        sendButton.image = NSImage(systemSymbolName: "paperplane", accessibilityDescription: tip)
        sendButton.contentTintColor = NSColor.white.withAlphaComponent(0.5)
        sendButton.toolTip = tip
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = NSView(frame: NSRect(x: 0, y: 0, width: 72, height: 28))
        accessory.view.addSubview(sendButton)
        accessory.view.addSubview(micButton)
        accessory.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(accessory)
        updateMicButton()
    }

    private func updateMicButton() {
        let there = MacNames.display(target.label)
        let symbol: String, tip: String
        switch micStatus {
        case .on: symbol = "mic.fill"; tip = "\(there) can hear this Mac's mic. Click to turn it off."
        case .starting, .needsDriver: symbol = "mic"; tip = "Your mic isn't on yet. Click to turn it off."
        case .off, .failed: symbol = "mic.slash"; tip = "Use this Mac's mic on \(there)"
        }
        micButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        micButton.contentTintColor = NSColor.white.withAlphaComponent(micStatus == .on ? 1 : 0.5)
        micButton.toolTip = tip
    }

    /// Turned on (or being turned on), as the user sees it.
    private var micIsOn: Bool {
        switch micStatus {
        case .on, .starting, .needsDriver: return true
        case .off, .failed: return false
        }
    }

    @objc func toggleMic() {
        if micIsOn {
            rememberMic(false)
            connection.setMic(false)
        } else {
            turnMicOn(asked: true)
        }
    }

    /// `asked`: the user just clicked. Otherwise it was left on for this computer the last time.
    private func turnMicOn(asked: Bool) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            if asked { rememberMic(true) }
            connection.setMic(true)
        case .notDetermined where asked:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self, !self.ended else { return }
                    if allowed { self.turnMicOn(asked: true) } else { self.flash("bb1 can't use the mic, because macOS wasn't allowed to share it.", for: 6) }
                }
            }
        default:
            flash("Allow bb1 in System Settings → Privacy & Security → Microphone, then turn the mic on again.", for: 10)
            if asked { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) }
        }
    }

    private func rememberMic(_ on: Bool) {
        settings.micHosts.removeAll { $0 == target.label }
        if on { settings.micHosts.append(target.label) }
        save()
    }

    private func micChanged(_ status: MicStatus) {
        let before = micStatus
        micStatus = status
        updateMicButton()
        let there = MacNames.display(target.label)
        switch status {
        case .on: flash("Mic on. Pick “bb1 mic” in apps on \(there).", for: 4)
        case .off: if before == .on { flash("Mic off") }
        case .starting: break
        case .needsDriver: flash("\(there) needs bb1 mic first: open bb1 there, then Settings → Sharing → Microphone. Yours comes on by itself after that.", for: 15)
        case .failed(let why): flash("Mic off. \(why)", for: 8)
        }
    }

    @objc func toggleStats() {
        showStats.toggle()
        refreshOverlay()
    }

    @objc func toggleCursor() {
        // The host's cursor drawn in the video vs this Mac's own cursor.
        settings.cursorInVideo.toggle()
        save()
        connection.send(.setCursorInVideo(settings.cursorInVideo))
        updateTitle()
    }

    @objc func toggleScroll() {
        view.invertScroll.toggle()
        settings.invertScroll = view.invertScroll
        save()
        flash("Scroll direction \(view.invertScroll ? "flipped" : "normal")")
    }

    @objc func disconnect() { close() }

    /// "LG HDR 4K · 3840×2160 (main)"
    private static func label(_ d: DisplayInfo) -> String {
        "\(d.name) · \(d.width)×\(d.height)\(d.primary ? " (main)" : "")"
    }

    @objc func selectScreen(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let d = displays?.displays.first(where: { $0.id == id }) else { return }
        askForScreen(d)
    }

    @objc func nextScreen() { stepScreen(1) }
    @objc func previousScreen() { stepScreen(-1) }

    /// The host's screen `step` away from the one it shares (wrapping around).
    private func stepScreen(_ step: Int) {
        guard let d = displays, d.displays.count > 1 else { return }
        let i = d.displays.firstIndex { $0.id == d.current } ?? 0
        let n = d.displays.count
        askForScreen(d.displays[((i + step) % n + n) % n])
    }

    /// One capture for every viewer: the switch is for everyone watching this host.
    private func askForScreen(_ d: DisplayInfo) {
        Log.info("client: asking for the host's screen \(d.id) (\(d.name))")
        connection.send(.selectDisplay(id: d.id))
        flash("Screen: \(StreamWindowController.label(d))")
    }

    private func flash(_ text: String, for seconds: Double = 2) {
        notice = text
        refreshOverlay()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.notice == text else { return }
            self.notice = nil
            self.refreshOverlay()
        }
    }

    /// The stream options, for the app's menu bar and the bb1 icon's menu.
    func menuItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        func item(_ title: String, _ action: Selector, key: String = "", mods: NSEvent.ModifierFlags = .command,
                  on: Bool = false, enabled: Bool = true) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            if !key.isEmpty { i.keyEquivalentModifierMask = mods }
            i.target = self
            i.state = on ? .on : .off
            i.isEnabled = enabled
            return i
        }
        func sub(_ title: String, _ children: [NSMenuItem]) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu()
            m.autoenablesItems = false
            children.forEach(m.addItem)
            i.submenu = m
            return i
        }
        let fullscreen = window.styleMask.contains(.fullScreen)
        items.append(item("Full Screen", #selector(toggleFullscreen), key: "f", mods: [.control, .command], on: fullscreen))
        items.append(item("Fill Screen (Windowed)", #selector(toggleFillScreen), on: windowedFrame != nil, enabled: !fullscreen))
        items.append(sub("Scaling", ScaleMode.allCases.map { mode in
            let i = item(mode.title, #selector(setScale(_:)), on: settings.scale == mode)
            i.representedObject = mode.rawValue
            return i
        }))
        if let d = displays, d.displays.count > 1 {
            var screens = d.displays.map { screen in
                let i = item(StreamWindowController.label(screen), #selector(selectScreen(_:)), on: screen.id == d.current)
                i.representedObject = screen.id
                return i
            }
            screens.append(.separator())
            let arrow = { (c: Int) in String(Character(UnicodeScalar(c)!)) }
            screens.append(item("Next Screen", #selector(nextScreen), key: arrow(NSRightArrowFunctionKey), mods: [.control, .option]))
            screens.append(item("Previous Screen", #selector(previousScreen), key: arrow(NSLeftArrowFunctionKey), mods: [.control, .option]))
            items.append(sub("Screen", screens))
        }
        items.append(.separator())
        items.append(sub("Input", InputMode.allCases.map { mode in
            let i = item(mode.title, #selector(setInput(_:)), on: settings.input == mode)
            i.representedObject = mode.rawValue
            return i
        }))
        items.append(item("Give Control Back to This Mac", #selector(releaseInput), key: "\u{1b}", enabled: isCapturing))
        items.append(item("Flip Scroll Direction", #selector(toggleScroll), on: settings.invertScroll))
        items.append(item("Use This Mac's Cursor (instant)", #selector(toggleCursor), on: !settings.cursorInVideo))
        items.append(.separator())
        let soundAvailable = connection.hostHasSound
        items.append(item(soundAvailable ? "Mute Sound" : "Mute Sound (host needs updating)", #selector(toggleSound),
                          on: !settings.sound, enabled: soundAvailable))
        items.append(item("Send Files…", #selector(pickFiles), key: "o", enabled: connected))
        items.append(item("Use This Mac's Mic There", #selector(toggleMic), on: micIsOn, enabled: connected))
        items.append(item("Show Stats", #selector(toggleStats), key: "i", on: showStats))
        items.append(.separator())
        items.append(item("Disconnect", #selector(disconnect)))
        return items
    }

    private func refreshOverlay() {
        guard showStats || notice != nil else { view.setOverlay(nil); return }
        var lines: [OverlayLine] = []
        if let notice { lines.append(notice.hasPrefix("The host") ? .warning(notice) : .notice(notice)) }
        if showStats, let s = lastStats {
            lines.append(.stat(s.summary))
            lines.append(.stat("system shortcuts \(keyboard.hasSystemShortcuts ? "go to the host" : "stay here (allow \(Permissions.controlName))") · input \(settings.input.title.lowercased()) · sound \(settings.sound ? "on" : "muted") · mic \(micStatus == .on ? "on" : "off")"))
            lines.append(.hint("Off the picture, this Mac has control. ⌘⎋ gives it back · ⌃⌘F full screen · ⌘I stats"
                               + ((displays?.displays.count ?? 0) > 1 ? " · ⌃⌥←/→ host's screens" : "")))
        }
        view.setOverlay(lines)
    }

    func windowDidBecomeKey(_ notification: Notification) { updateCaptureState() }

    func windowDidResignKey(_ notification: Notification) { updateCaptureState() }

    func windowWillClose(_ notification: Notification) { tearDown() }

    private func tearDown() {
        guard !ended else { return }
        ended = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        keyboard.stop()
        connection.stop()
        // AppKit keeps the last key window alive until another becomes key. Let go of the view now, so
        // the connection, decoder and last frame it reaches go with this window, not some time later.
        window.makeFirstResponder(nil)
        window.contentView = nil
        onClosed?(endReason)
        onClosed = nil
    }
}
