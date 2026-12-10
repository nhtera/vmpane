import SwiftUI
import VMPaneCore

/// Seamless mode for a Windows VM: each Windows app in a Mac window of its own instead of the desktop in one window,
/// and how long the VM runs on once no app is open.
extension SettingsSheet {
    @ViewBuilder var seamlessSection: some View {
        Section {
            row("ui.mode") {
                Picker(selection: showMode) {
                    Text("The Windows desktop in a window").tag(UIConfig.Mode.window)
                    Text("Each app in a Mac window (seamless)").tag(UIConfig.Mode.seamless)
                } label: {
                    Text("Show")
                    Text("Seamless mode hides the Windows desktop and taskbar; open Windows apps from the menu bar or Finder.")
                }
            }
            if showMode.wrappedValue == .seamless {
                row("ui.idleSuspendMinutes") {
                    Picker("Suspend when no app is open", selection: idleMinutes) {
                        ForEach(idleChoices, id: \.self) { minutes in
                            Text(minutes == 0 ? "Never" : "After \(minutes) minutes").tag(minutes)
                        }
                    }
                }
            }
        } header: {
            Text("Windows apps")
        }
    }

    /// Minutes offered for `ui.idleSuspendMinutes` (0: never), with the default (15) and a value set outside them.
    private var idleChoices: [Int] {
        let choices = [5, 15, 30, 60]
        let current = idleMinutes.wrappedValue
        return (choices.contains(current) || current == 0 ? choices : (choices + [current]).sorted()) + [0]
    }

    private var showMode: Binding<UIConfig.Mode> {
        Binding(
            get: { model.draft.ui.fields.showMode },
            set: { model.draft.ui.mode = $0 == .window ? nil : $0.rawValue })
    }

    private var idleMinutes: Binding<Int> {
        Binding(get: { model.draft.ui.idleSuspendMinutes ?? 15 }, set: { model.draft.ui.idleSuspendMinutes = $0 == 15 ? nil : $0 })
    }
}
