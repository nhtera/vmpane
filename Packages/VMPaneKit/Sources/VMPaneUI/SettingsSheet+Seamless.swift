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
                row("ui.windowsNotifications") {
                    Toggle(isOn: windowsNotifications) {
                        Text("Show Windows notifications on the Mac")
                        Text("In Notification Center, from the Windows apps that send them. The VM's next start.")
                    }
                }
                row("ui.pcKeysApps") {
                    TextField(value: pcKeysApps, format: ProgramList(), prompt: Text("mstsc.exe, game.exe")) {
                        Text("⌘ is the Windows key in")
                        Text("Elsewhere ⌘C copies and ⌘ alone opens Start. List programs by file name, separated by commas.")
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

    private var pcKeysApps: Binding<[String]> {
        Binding(
            get: { model.draft.ui.pcKeysApps ?? [] },
            set: { model.draft.ui.pcKeysApps = $0.isEmpty ? nil : Array($0.prefix(64)) })
    }

    private var windowsNotifications: Binding<Bool> {
        Binding(
            get: { model.draft.ui.windowsNotifications ?? true },
            set: { model.draft.ui.windowsNotifications = $0 ? nil : false })
    }

    private var idleMinutes: Binding<Int> {
        Binding(get: { model.draft.ui.idleSuspendMinutes ?? 15 }, set: { model.draft.ui.idleSuspendMinutes = $0 == 15 ? nil : $0 })
    }
}

/// Program file names as text, separated by commas or spaces (`ui.pcKeysApps`); read when editing ends.
struct ProgramList: ParseableFormatStyle {
    var parseStrategy: Strategy { Strategy() }

    func format(_ value: [String]) -> String { value.joined(separator: ", ") }

    struct Strategy: ParseStrategy {
        func parse(_ value: String) throws -> [String] {
            var names: [String] = []
            for name in value.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map({ String($0).lowercased() })
            where !names.contains(name) {
                names.append(name)
            }
            return names
        }
    }
}
