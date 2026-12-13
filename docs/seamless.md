# Windows apps on your Mac (seamless mode)

In seamless mode a Windows VM shows each of its apps in a Mac window of its own, next to your Mac apps, instead of
the whole Windows desktop in one window. The apps are in Launchpad, Spotlight and the Dock, Finder opens files in
them, and the VM suspends itself when no Windows app is open. It is still a whole Windows 11 on Arm VM underneath,
so the apps run as they do in Windows.

Seamless mode is for Windows VMs only.

## Turning it on

Open the VM's Settings › Display › **Windows apps** and choose **Show: Each app in a Mac window**. It takes effect
when the VM next starts. VMPane then:

- switches the VM to the virtio GPU (the only display that changes size) and sizes Windows' display to your Mac's
  displays, at Retina pixels, so text reads at Mac size;
- hides the taskbar and the desktop, so what you see of Windows is its app windows;
- makes a small Mac app for each Windows app in **Applications › VMPane Apps › *VM name***. The list follows the
  apps you install and remove in Windows (it is read again every few minutes).

Turning seamless mode off takes effect when the VM next starts, with its desktop window back.

## Opening apps and files

- **From the Mac.** Open a Windows app from Launchpad, Spotlight, the Dock or VMPane's menu bar menu (*VM name*
  Apps). A VM that is not running starts, and a suspended one resumes, first; the menu bar icon shows an hourglass
  while you wait. An app that is open already comes forward instead of starting again.
- **Signing in.** If Windows is at its sign-in or lock screen, VMPane signs in first with the password kept for the
  VM (Settings › AI agents › the password). Without one, Windows' sign-in screen shows (see below) and you sign in
  there.
- **Files.** Drop files on a Windows app's icon, or use Finder's **Open With**: VMPane copies them to **Desktop ›
  VMPane Drops** in Windows and opens the copies. Your Mac files are never changed.
- **From the terminal.** `vmpane apps list <vm>`, `vmpane apps launch <vm> <app>` and, in an operator session,
  `vmpane apps open <vm> <app> <files…>` (see [`vmpane` commands](cli.md)). AI agents can list a VM's apps with the
  read-only `vm_apps` tool.

## Working with the windows

- Click, type and scroll as in any Mac window. Drag a window by its title bar; it moves at the Mac's pace and the
  Windows window follows when you let go.
- Dialogs ride on their window: they stay above it and move with it. Menus, drop-downs and tooltips show where
  Windows puts them.
- **⌘W** closes the Windows window in front, **⌘Q** quits its app (every window of it), **⌘M** minimizes it to the
  Dock. A window minimized in Windows goes to the Dock with its last picture; click it there to bring it back.
- Other ⌘ shortcuts go to Windows as Ctrl (⌘C copies, ⌘V pastes), and ⌘ pressed alone opens Start. For apps that
  want the Windows key instead (a remote desktop client, a game), list their program names in Settings › Display ›
  **⌘ is the Windows key in** (for example `mstsc.exe`).
- The Dock and ⌘-Tab icon of the VM shows the Windows app in front, and a menu named after it (Close Window,
  Minimize, Quit) follows the VM's menu in the menu bar. The VM's Dock menu lists every Windows window, minimized ones
  too.
- **Typing with a Mac input method** (Vietnamese Telex, Pinyin, Japanese): the word you are composing shows in the
  Windows app as it forms, and changes there as the input method changes it. The input method's candidate list shows
  at the window's lower left.
- The clipboard is shared while a Windows window is in front, as it is while the VM window is.

## When Windows needs a restart or disk space

Windows waits for a restart to finish installing updates, and its drive fills up, out of sight in seamless mode. When
either happens VMPane says so in Notification Center (and again a day later if it still holds); click the notification
to see the Windows desktop.

## The notification area

Windows' notification area (its system tray) is in the Mac's menu bar, as a menu of the icons there: choose an icon
to click it, or hold ⌥ and choose it for its menu, which then shows like any Windows menu. The icons are read when you
open the menu, so it takes a moment.

## Notifications

The notifications Windows apps show appear in the Mac's Notification Center, under the app's name; click one to bring
that app forward. The first time, macOS asks whether "VMPane VM" may show notifications. To keep them in Windows, turn
off Settings › Display › **Show Windows notifications on the Mac** (from the VM's next start).

## When Windows needs you

Some things Windows shows are not app windows: its sign-in and lock screens, and User Account Control prompts. While
one of them is up, VMPane shows the whole Windows display in the VM's window, titled **Windows needs you**, and
bounces the Dock icon. Answer it there; the window goes away once Windows no longer waits.

To see the Windows desktop at any time, choose **Show Windows Desktop** in the VM's Dock menu or in the menu bar's
*VM name* Apps menu. Closing that window only puts it away: the VM goes on running.

## Several displays and Spaces

Windows' display covers all your Mac's displays, arranged as they are in System Settings, so a Windows app's window
can be dragged to any display and Windows keeps it there. Maximized windows fill the main display (below the menu
bar, beside the Dock). When you plug in, unplug or rearrange displays, Windows' display follows. If your displays
together would be more pixels than a Windows display takes (two 5K displays, for example), Windows' display covers
the main display only; a window dragged to another display then stays there on the Mac, but Windows keeps it on its
one display.

Windows apps' windows can be on different Spaces like any Mac window. When you switch Spaces, windows that are not
on the new Space go below the others in Windows, so they do not show through the ones you see. Where Windows has one
window over another, the Mac window of the lower one keeps its own last picture of the covered part, so a window on
another Space, or one you just brought forward, never shows a piece of the window above it in Windows.

## Idle suspend

With no Windows app window open and nothing else at work in the VM (an AI agent, a command, a copy), the VM suspends
after 15 minutes (Settings › Display › **Suspend when no app is open**: 5 to 60 minutes, or never). Before it does,
Windows gives back the memory it is not using, so less is saved. Opening a Windows app resumes the VM in a few
seconds, and a suspended VM uses no CPU or memory on your Mac.

## Limits

- 3D apps and games that need DirectX acceleration do not run well: Windows' display is a 2D virtio GPU.
- VoiceOver cannot read Windows apps' windows: they are pictures of Windows' display.
- A part of a window that another window covers in Windows shows what it showed last until Windows brings the window
  forward (a click on it does): a clock or a progress bar there stands still until then.
