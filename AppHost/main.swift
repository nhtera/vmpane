import AppKit
import IOSurface
import QuartzCore

/// One Windows app's Mac process in seamless mode: its Dock tile, ⌘-Tab entry and menu bar are this app's, and it
/// shows that app's guest windows from the frames the VM's helper shares (IOSurfaces). The helper starts it with
/// `--socket <path>` and says, one JSON object a line, which windows to show where; this process says back what the
/// person does with them.
/// A guest window's view here: its picture (a layer showing part of the shared frame) and its input, which goes to the
/// helper. With a Mac input method selected, keys go to it first and what it commits goes as text.
@MainActor
final class WindowView: NSView, @preconcurrency NSTextInputClient {
    let id: UInt64
    weak var host: Host?
    private var marked = ""
    private var handled = false

    init(id: UInt64, frame: NSRect) {
        self.id = id
        super.init(frame: frame)
        wantsLayer = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The guest's pointer shape over this view.
    var cursor: NSCursor? {
        didSet { window?.invalidateCursorRects(for: self) }
    }
    override func resetCursorRects() {
        if let cursor { addCursorRect(bounds, cursor: cursor) }
    }

    private func forward(_ event: NSEvent, _ extra: [String: Any] = [:]) {
        var message: [String: Any] = [
            "t": "event", "id": NSNumber(value: id), "type": Int(event.type.rawValue),
            "x": Double(event.locationInWindow.x), "y": Double(event.locationInWindow.y),
            "flags": Int(event.modifierFlags.rawValue),
        ]
        message.merge(extra) { $1 }
        host?.send(message)
    }

    override func mouseDown(with event: NSEvent) { forward(event, ["clicks": event.clickCount]) }
    override func mouseUp(with event: NSEvent) { forward(event, ["clicks": event.clickCount]) }
    override func mouseDragged(with event: NSEvent) { forward(event) }
    override func mouseMoved(with event: NSEvent) { forward(event) }
    override func rightMouseDown(with event: NSEvent) { forward(event) }
    override func rightMouseUp(with event: NSEvent) { forward(event) }
    override func rightMouseDragged(with event: NSEvent) { forward(event) }
    override func otherMouseDown(with event: NSEvent) { forward(event) }
    override func otherMouseUp(with event: NSEvent) { forward(event) }
    override func scrollWheel(with event: NSEvent) {
        forward(event, ["dx": Double(event.scrollingDeltaX), "dy": Double(event.scrollingDeltaY), "precise": event.hasPreciseScrollingDeltas])
    }
    override func flagsChanged(with event: NSEvent) { forward(event, ["keyCode": Int(event.keyCode)]) }

    private func keyMessage(_ event: NSEvent) -> [String: Any] {
        ["keyCode": Int(event.keyCode), "chars": event.characters ?? "", "bare": event.charactersIgnoringModifiers ?? "",
         "repeat": event.isARepeat]
    }

    /// Keys the input method takes (their release too) stay here.
    private var composedKeys: Set<UInt16> = []

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control])
        if flags.isEmpty, let source = inputContext?.selectedKeyboardInputSource, !source.hasPrefix("com.apple.keylayout.") {
            handled = false
            if inputContext?.handleEvent(event) == true, !handled {
                composedKeys.insert(event.keyCode)
                return
            }
            if handled { return }
        }
        forward(event, keyMessage(event))
    }

    override func keyUp(with event: NSEvent) {
        if composedKeys.remove(event.keyCode) != nil { return }
        forward(event, keyMessage(event))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        // Quit, Hide, Hide Others are this app's (the Mac's); every other ⌘-key goes to the guest.
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods == [.command], let key = event.charactersIgnoringModifiers?.lowercased(), ["h", ","].contains(key) {
            return super.performKeyEquivalent(with: event)
        }
        forward(event, keyMessage(event))
        return true
    }

    // NSTextInputClient: the input method's text.
    func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        marked = ""
        guard !text.isEmpty else { return }
        host?.send(["t": "text", "id": NSNumber(value: id), "text": text])
    }

    override func doCommand(by selector: Selector) {
        // A key the input method does not turn into text (arrows, Return, Delete): the guest gets the key.
        handled = false
        if let event = NSApp.currentEvent, event.type == .keyDown { forward(event, keyMessage(event)) }
        handled = true
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        marked = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }
    func unmarkText() { marked = "" }
    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func markedRange() -> NSRange { marked.isEmpty ? NSRange(location: NSNotFound, length: 0) : NSRange(location: 0, length: marked.utf16.count) }
    func hasMarkedText() -> Bool { !marked.isEmpty }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        return window.convertToScreen(convert(NSRect(x: 0, y: 0, width: 1, height: 20), to: nil))
    }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
}

/// A borderless guest window that takes the keyboard like any app window (pop-ups never: the guest would close them).
final class GuestWindow: NSWindow {
    var takesKeyboard = true
    override var canBecomeKey: Bool { takesKeyboard }
    override var canBecomeMain: Bool { takesKeyboard }

    /// Another guest window covers part of this one in the guest (its picture there is not its own yet): a press
    /// leaves it where it is until the guest has raised and redrawn it (`raised`), or for half a second at most.
    var covered = false
    private(set) var held = false
    private var heldPress = false

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, takesKeyboard, covered, !isKeyWindow, let view = contentView {
            if !NSApp.isActive { NSApp.activate() }
            held = true
            heldPress = true
            view.mouseDown(with: event)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                MainActor.assumeIsolated { if self?.held == true { self?.raised(after: 0) } }
            }
            return
        }
        if heldPress, let view = contentView {
            switch event.type {
            case .leftMouseDragged:
                view.mouseDragged(with: event)
                return
            case .leftMouseUp:
                heldPress = false
                view.mouseUp(with: event)
                return
            default:
                break
            }
        }
        super.sendEvent(event)
    }

    /// The guest raised the window: it comes forward once the guest redrew it.
    func raised(after delay: TimeInterval) {
        held = false
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.makeKeyAndOrderFront(nil) }
        }
    }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor
final class Host: NSObject, NSApplicationDelegate {
    struct Shown {
        let window: NSWindow
        let layer: CALayer
    }

    private let socketPath: String
    private var handle: FileHandle?
    private var buffer = Data()
    private var surfaces: [IOSurfaceRef] = []
    private var frame = 0
    private var windows: [UInt64: Shown] = [:]

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let handle = Self.connect(socketPath) else {
            NSApp.terminate(nil)
            return
        }
        self.handle = handle
        receiveSurfaces()
        handle.readabilityHandler = { [weak self] fd in
            let data = fd.availableData
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if data.isEmpty { NSApp.terminate(nil) } else { self?.received(data) }
                }
            }
        }
        send(["t": "hello", "pid": Int(getpid())])
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        send(["t": "reopen"])
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        send(["t": "active"])
    }

    func applicationDidResignActive(_ notification: Notification) {
        send(["t": "unkey"])
    }

    /// Quit from the Dock or ⌘-Tab: the Windows app is asked to close its windows; this process goes once they did.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitting { return .terminateNow }
        send(["t": "quitapp"])
        return .terminateCancel
    }

    private var quitting = false
    private var cursor: NSCursor?

    /// The shared frames arrive as Mach ports on a port of this process, whose send right goes to the helper's port
    /// (inherited at spawn): no other process can read them.
    private func receiveSurfaces() {
        guard let helper = HostPorts.inheritedPort(), let own = HostPorts.makePort() else { return }
        HostPorts.send([own], disposition: Int32(MACH_MSG_TYPE_MAKE_SEND), value: 0, to: helper)
        let arrivals = AsyncStream.makeStream(of: [mach_port_t].self)
        Thread.detachNewThread {
            while let message = HostPorts.receive(on: own) { arrivals.continuation.yield(message.ports) }
        }
        Task { [weak self] in
            for await ports in arrivals.stream {
                let surfaces = ports.compactMap { port -> IOSurfaceRef? in
                    defer { mach_port_deallocate(mach_task_self_, port) }
                    return IOSurfaceLookupFromMachPort(port)
                }
                self?.surfaces = surfaces
                self?.show()
            }
        }
    }

    private static func connect(_ path: String) -> FileHandle? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8.prefix(MemoryLayout.size(ofValue: address.sun_path) - 1))
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        handle?.write(data + Data([0x0A]))
    }

    private func received(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(message)
        }
    }

    private func handle(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "frame":
            frame = message["i"] as? Int ?? 0
            show()
        case "windows":
            place((message["list"] as? [[String: Any]]) ?? [])
        case "quit":
            quitting = true
            NSApp.terminate(nil)
        case "cursor":
            if let png = (message["png"] as? String).flatMap({ Data(base64Encoded: $0) }), let image = NSImage(data: png),
                let size = message["size"] as? [Double], let hot = message["hot"] as? [Double], size.count == 2, hot.count == 2
            {
                image.size = NSSize(width: size[0], height: size[1])
                cursor = NSCursor(image: image, hotSpot: NSPoint(x: hot[0], y: hot[1]))
            } else {
                cursor = nil
            }
            for shown in windows.values { (shown.window.contentView as? WindowView)?.cursor = cursor }
        default:
            break
        }
    }

    /// The windows, top to bottom: `frame` (Mac points, Cocoa coordinates), `crop` (the part of the guest display, as
    /// fractions, origin bottom left), `title`.
    private func place(_ list: [[String: Any]]) {
        let ids = Set(list.compactMap { ($0["id"] as? NSNumber)?.uint64Value })
        for (id, shown) in windows where !ids.contains(id) {
            shown.window.orderOut(nil)
            windows[id] = nil
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var above: NSWindow?
        for spec in list {
            guard let id = (spec["id"] as? NSNumber)?.uint64Value, let f = spec["frame"] as? [Double], f.count == 4,
                let c = spec["crop"] as? [Double], c.count == 4
            else { continue }
            let kind = spec["kind"] as? String ?? "normal"
            let shown = windows[id] ?? make(id, popup: kind == "popup")
            windows[id] = shown
            shown.window.title = spec["title"] as? String ?? ""
            if spec["minimized"] as? Bool == true {
                // Keeps its frame (a minimized window's rectangle is far off the display) and goes to the Dock.
                if !shown.window.isMiniaturized, shown.window.isVisible { shown.window.miniaturize(nil) }
                continue
            }
            if shown.window.isMiniaturized { shown.window.deminiaturize(nil) }
            shown.window.setFrame(NSRect(x: f[0], y: f[1], width: f[2], height: f[3]), display: false)
            // A dialog rides on its owner (a child window: above it, moved with it).
            if let owner = (spec["owner"] as? NSNumber)?.uint64Value, let ownerWindow = windows[owner]?.window, kind != "popup",
                shown.window.parent !== ownerWindow, ownerWindow !== shown.window
            {
                shown.window.parent?.removeChildWindow(shown.window)
                ownerWindow.addChildWindow(shown.window, ordered: .above)
            }
            (shown.window as? GuestWindow)?.covered = spec["covered"] as? Bool ?? false
            if spec["front"] as? Bool == true {
                if let guest = shown.window as? GuestWindow, guest.held {
                    guest.raised(after: 0.08)
                } else if NSApp.isActive, shown.window.canBecomeKey {
                    shown.window.makeKeyAndOrderFront(nil)
                } else {
                    shown.window.orderFrontRegardless()
                }
            }
            shown.layer.frame = shown.window.contentView?.bounds ?? .zero
            shown.layer.contentsRect = CGRect(x: c[0], y: c[1], width: c[2], height: c[3])
            if shown.window.level != .normal || shown.window.parent != nil {
                if !shown.window.isVisible { shown.window.orderFrontRegardless() }
                continue
            }
            if let above { shown.window.order(.below, relativeTo: above.windowNumber) } else if !shown.window.isVisible {
                shown.window.orderFrontRegardless()
            }
            above = shown.window
        }
        CATransaction.commit()
        show()
    }

    private func make(_ id: UInt64, popup: Bool) -> Shown {
        let window = GuestWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless, .miniaturizable], backing: .buffered, defer: false)
        window.takesKeyboard = !popup
        window.level = popup ? .popUpMenu : .normal
        window.collectionBehavior = popup ? [.transient, .ignoresCycle] : [.managed, .participatesInCycle]
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.isOpaque = true
        window.backgroundColor = .black
        let view = WindowView(id: id, frame: window.contentLayoutRect)
        view.host = self
        let layer = CALayer()
        layer.contentsGravity = .resize
        // The guest's pixels carry no alpha worth having (SPICE's is 0 or arbitrary): they are shown opaque.
        layer.isOpaque = true
        view.layer?.addSublayer(layer)
        window.contentView = view
        window.initialFirstResponder = view
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(["t": "key", "id": NSNumber(value: id)]) }
        }
        // Brought back from the Dock here: the guest restores the window too.
        NotificationCenter.default.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(["t": "restore", "id": NSNumber(value: id)]) }
        }
        view.cursor = cursor
        return Shown(window: window, layer: layer)
    }

    private func show() {
        guard surfaces.indices.contains(frame) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shown in windows.values { shown.layer.contents = surfaces[frame] }
        CATransaction.commit()
    }
}

/// Opened from the Dock, Launchpad or Finder (no helper started it): opens its Windows app through VMPane, with the
/// files given if any (written to a list in the handoff folder; the link names only the list), then quits. VMPane
/// starts or resumes the VM, and its helper runs this app again to show the app's windows.
@MainActor
final class Launcher: NSObject, NSApplicationDelegate {
    private var files: [URL] = []
    private var opened = false

    func application(_ application: NSApplication, open urls: [URL]) {
        files.append(contentsOf: urls.filter(\.isFileURL))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Finder's files arrive just after launch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.open() }
    }

    private func open() {
        guard !opened else { return }
        opened = true
        defer { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NSApp.terminate(nil) } }
        guard let link = Bundle.main.object(forInfoDictionaryKey: "VMPaneGuestAppURL") as? String,
            var url = URL(string: link), url.scheme == "vmpane"
        else { return }
        if !files.isEmpty {
            let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/VMPane/Open", isDirectory: true)
            let token = UUID().uuidString
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data(files.map { $0.path + "\n" }.joined().utf8).write(to: folder.appendingPathComponent(token))
            url = URL(string: link + "&files=" + token) ?? url
        }
        NSWorkspace.shared.open(url)
    }
}

let arguments = CommandLine.arguments
let app = NSApplication.shared
if let index = arguments.firstIndex(of: "--socket"), arguments.indices.contains(index + 1) {
    let host = MainActor.assumeIsolated { Host(socketPath: arguments[index + 1]) }
    app.delegate = host
    app.setActivationPolicy(.regular)
    app.run()
} else {
    let launcher = MainActor.assumeIsolated { Launcher() }
    app.delegate = launcher
    app.setActivationPolicy(.accessory)
    app.run()
}
