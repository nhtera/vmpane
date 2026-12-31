import AppKit
import VMPaneControl
import VMPaneHost

/// Seamless mode: Windows' notification area (its system tray) in the Mac's menu bar, as one menu of the icons
/// there. Read when the menu opens (the taskbar shows for a moment in the guest, never on the Mac); choosing an icon
/// clicks it, with ⌥ its menu (a right click), which then shows as a window of its own.
@MainActor
final class SeamlessTray: NSObject, NSMenuDelegate {
    private let controller: HelperController
    private let item: NSStatusItem
    private let menu = NSMenu()
    private var loading: Task<Void, Never>?
    /// The icons last read and when: a menu opened again soon after shows them without reading again (each read
    /// shows the taskbar in the guest for a moment).
    private var last: (items: [AgentTrayItem], at: ContinuousClock.Instant)?
    private var isOpen = false

    init(controller: HelperController, vmName: String) {
        self.controller = controller
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        item.button?.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "\(vmName) notification area")
        item.button?.toolTip = "Windows notification area (\(vmName))"
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
    }

    func remove() {
        loading?.cancel()
        NSStatusBar.system.removeStatusItem(item)
    }

    func menuDidClose(_ menu: NSMenu) { isOpen = false }

    func menuWillOpen(_ menu: NSMenu) {
        isOpen = true
        if let last, ContinuousClock.now - last.at < .seconds(5) { return fill(last.items) }
        guard loading == nil else { return }  // a read is under way: it fills the menu
        menu.removeAllItems()
        let wait = NSMenuItem(title: "Reading Windows' notification area…", action: nil, keyEquivalent: "")
        wait.isEnabled = false
        menu.addItem(wait)
        loading = Task { [weak self, controller] in
            // Soon after sign-in Windows can take longer than one read (3.5 s) to lay out its icons: while there are
            // none and the menu is open, it is read again, and only icons are kept for the next opening.
            for _ in 0..<4 {
                let items = await controller.seamlessTrayItems()
                guard let self, !Task.isCancelled else { return }
                self.fill(items)
                if !items.isEmpty { self.last = (items, .now) }
                guard items.isEmpty, self.isOpen else { break }
            }
            self?.loading = nil
        }
    }

    private func fill(_ items: [AgentTrayItem]) {
        menu.removeAllItems()
        guard !items.isEmpty else {
            let none = NSMenuItem(title: "No icons in Windows' notification area", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
            return
        }
        for tray in items {
            let image = tray.png.flatMap { NSImage(data: $0) }
            image?.size = NSSize(width: 16, height: 16)
            let click = DockMenuItem(title: tray.name.isEmpty ? "Icon \(tray.index + 1)" : tray.name) { [controller] in
                Task { await controller.seamlessTrayClick(tray, right: false) }
            }
            click.image = image
            menu.addItem(click)
            // ⌥: its menu, as a right click on the icon.
            let options = DockMenuItem(title: "\(click.title): Menu") { [controller] in
                Task { await controller.seamlessTrayClick(tray, right: true) }
            }
            options.image = image
            options.isAlternate = true
            options.keyEquivalentModifierMask = .option
            menu.addItem(options)
        }
        menu.addItem(.separator())
        let hint = NSMenuItem(title: "Hold ⌥ for an icon's menu", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.addItem(hint)
    }
}

extension HelperDelegate {
    /// The notification area's menu while an agent that has it is connected.
    @MainActor func followTray(_ controller: HelperController) {
        Task { @MainActor in
            var shown = false
            while !Task.isCancelled {
                let has = await controller.seamlessHasTray
                if has != shown {
                    shown = has
                    if has {
                        seamlessTray = SeamlessTray(controller: controller, vmName: windowModel?.name ?? "Windows")
                    } else {
                        seamlessTray?.remove()
                        seamlessTray = nil
                    }
                }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
