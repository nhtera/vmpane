import AppKit
@preconcurrency import CocoaSpice
@preconcurrency import CocoaSpiceRenderer
import MetalKit
import VMPaneQEMU

/// A guest window as seamless mode shows it.
public struct SeamlessWindow: Equatable, Sendable {
    public enum Kind: Sendable { case normal, dialog, popup }

    public var id: UInt64
    /// The guest process it belongs to (⌘Q closes its windows).
    public var pid: UInt32
    /// Its program's file name, lowercase (`notepad.exe`): per-app keyboard settings.
    public var app: String
    /// In guest pixels, origin top left. Unused while minimized.
    public var rect: CGRect
    public var title: String
    public var kind: Kind
    /// The window it belongs to (a dialog's app window): shown above it, moved with it.
    public var owner: UInt64?
    /// Minimized in the guest: its Mac window goes to the Dock with its last picture.
    public var minimized: Bool

    public init(
        id: UInt64, pid: UInt32 = 0, app: String = "", rect: CGRect, title: String, kind: Kind, owner: UInt64? = nil,
        minimized: Bool = false
    ) {
        self.id = id
        self.pid = pid
        self.app = app
        self.rect = rect
        self.title = title
        self.kind = kind
        self.owner = owner
        self.minimized = minimized
    }
}

/// A window showing one guest window: no frame of its own (the guest draws its title bar), but key and main like any
/// app window. Pop-ups (menus, drop-downs, tooltips) never take the keyboard: the guest would close them.
final class SeamlessCropWindow: NSWindow {
    var takesKeyboard = true
    override var canBecomeKey: Bool { takesKeyboard }
    override var canBecomeMain: Bool { takesKeyboard }

    /// Where the guest has the window, even under the menu bar: AppKit would push it down, off its picture.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Whether a press leaves the window where it is for now (another guest window covers part of it in the guest, so
    /// its picture there is not its own yet); `raiseLater` then brings it forward once the guest has raised it.
    var holdsRaise: (() -> Bool)?
    var raiseLater: (() -> Void)?

    /// A click on a guest window brings VMPane forward with it, as a click on any app's window does: the keys typed
    /// next are the guest's. The window itself comes forward now, or once the guest raised it when it is covered there.
    /// A press is held (`holdsRaise`): its drags and release go straight to the view too.
    private var heldPress = false

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, takesKeyboard, holdsRaise?() == true, let view = contentView as? SpiceView {
            // The press goes to the guest, but AppKit's own handling (of the press or its release) would order this
            // window front and make it key at once.
            if !NSApp.isActive { NSApp.activate() }
            heldPress = true
            raiseLater?()
            view.mouseDown(with: event)
            return
        }
        if heldPress, let view = contentView as? SpiceView {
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
        if event.type == .leftMouseDown, takesKeyboard, !NSApp.isActive {
            NSApp.activate()
            makeKeyAndOrderFront(nil)
        }
        super.sendEvent(event)
    }
}

extension SpiceDisplay {
    /// Whether seamless mode shows the guest's windows instead of the VM window.
    public var isSeamless: Bool { seamless != nil }

    /// The guest display's size in pixels, once the SPICE session has it.
    public var guestDisplaySize: CGSize? {
        guard let size = display?.displaySize, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    /// Starts seamless mode: the VM window goes away (its renderer leaves the display, so a hidden window holds up no
    /// frame) and guest windows show through the crops returned.
    public func beginSeamless() -> SeamlessCrops {
        if let seamless { return seamless }
        let crops = SeamlessCrops(owner: self)
        seamless = crops
        crops.input = view.input
        if let display {
            display.removeRenderer(renderer)
            crops.attach(display)
        }
        window.orderOut(nil)
        view.isPaused = true  // a hidden VM window draws nothing (its display link would run on)
        return crops
    }

    /// Ends seamless mode: the crops close and the VM window draws again (shown by the caller).
    public func endSeamless() {
        guard let crops = seamless else { return }
        crops.stop()
        crops.detach()
        seamless = nil
        if let display, !desktopShown { display.addRenderer(renderer) }
        desktopShown = false
        view.isPaused = false
    }

    /// Seamless mode: the whole Windows display in the VM window, titled `title` (its lock screen, a UAC prompt, the
    /// desktop the person asked for), or that window put away. Outside seamless mode, nothing.
    public func showDesktop(_ shown: Bool, title: String) {
        guard isSeamless else { return }
        if shown != desktopShown, let display {
            if shown { display.addRenderer(renderer) } else { display.removeRenderer(renderer) }
        }
        desktopShown = shown
        view.isPaused = !shown
        if shown {
            window.title = title
            show()
        } else {
            window.orderOut(nil)
        }
    }

    /// Whether the VM window shows the whole display in seamless mode.
    public var isDesktopShown: Bool { desktopShown }
}
