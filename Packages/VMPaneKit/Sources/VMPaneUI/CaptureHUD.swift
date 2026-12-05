import SwiftUI

/// What the toolbar's ⌘ toggle does. System keys (Virtualization): on, ⌘-shortcuts and ⌘-Tab go to the guest; off,
/// they stay with the Mac. Windows key (a Windows VM): off, ⌘ works as on the Mac (⌘C is Control-C, ⌘ alone opens
/// Start); on, ⌘ is the Windows key and every ⌘-shortcut goes to Windows.
public enum KeyCaptureStyle: Sendable {
    case systemKeys, windowsKey

    func help(capturing: Bool) -> String {
        switch (self, capturing) {
        case (.systemKeys, true): "Give ⌘-shortcuts back to the Mac"
        case (.systemKeys, false): "Send ⌘-shortcuts (⌘-Tab, ⌘Q…) to the VM"
        case (.windowsKey, true): "Make ⌘ work as on the Mac again (⌘C copies, ⌘ alone opens Start)"
        case (.windowsKey, false): "Make ⌘ the Windows key and send every ⌘-shortcut (⌘Q too) to Windows"
        }
    }

    func hud(capturing: Bool) -> String {
        switch (self, capturing) {
        case (.systemKeys, true): "⌘-shortcuts go to the VM. Click ⌘ in the toolbar to give them back."
        case (.systemKeys, false): "⌘-shortcuts stay with the Mac."
        case (.windowsKey, true): "⌘ is the Windows key. Click ⌘ in the toolbar to switch back."
        case (.windowsKey, false): "⌘ works as on the Mac: ⌘C copies, ⌘ alone opens Start."
        }
    }
}

/// Says where ⌘-shortcuts go, for a moment after the keyboard capture changes.
struct CaptureHUD: View {
    let capturing: Bool
    var style = KeyCaptureStyle.systemKeys

    var body: some View {
        Label(
            style.hud(capturing: capturing),
            systemImage: capturing ? "command.circle.fill" : "command.circle"
        )
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .accessibilityAddTraits(.updatesFrequently)
    }
}
