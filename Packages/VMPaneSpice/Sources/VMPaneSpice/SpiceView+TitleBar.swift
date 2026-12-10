import AppKit

/// Seamless mode's window moves: a press on a guest window's title bar moves its Mac window locally, as any Mac window
/// moves, and the guest window follows once the drag ends (`window.move`). Asking the guest whether a press is on the
/// title bar takes a round trip: the press and what follows are held until the answer, then either start the move
/// or go to the guest as they came.
enum TitleBarPress {
    case none
    /// The question is out; these events (the press first) wait for the answer.
    case asking([NSEvent])
    /// Moving the window: where the pointer and the window were when the move began (screen points).
    case moving(pointer: NSPoint, origin: NSPoint)
}

extension SpiceView {
    /// A left press: held while the guest says whether it is on the title bar. A double click is the guest's
    /// (maximize), never a move.
    func titleBarPressed(_ event: NSEvent) -> Bool {
        guard let isTitleBar, event.clickCount == 1, let point = guestPointMapper?(convert(event.locationInWindow, from: nil))
        else { return false }
        titleBarPress = .asking([event])
        Task { @MainActor [weak self] in
            let onTitleBar = await isTitleBar(point)
            self?.titleBarAnswered(onTitleBar)
        }
        return true
    }

    private func titleBarAnswered(_ onTitleBar: Bool) {
        guard case .asking(let held) = titleBarPress, let window else { return }
        if onTitleBar, let press = held.first {
            let start = window.convertPoint(toScreen: press.locationInWindow)
            titleBarPress = .moving(pointer: start, origin: window.frame.origin)
            // The pointer may have moved meanwhile: catch up.
            moveWindow(to: NSEvent.mouseLocation)
        } else {
            titleBarPress = .none
            for (index, event) in held.enumerated() {
                if index == 0 { leftDown(event) } else { mouseDragged(with: event) }
            }
        }
    }

    func titleBarDragged(_ event: NSEvent) -> Bool {
        switch titleBarPress {
        case .none: return false
        case .asking(let held):
            titleBarPress = .asking(held + [event])
        case .moving:
            moveWindow(to: NSEvent.mouseLocation)
        }
        return true
    }

    /// The release: the move ends (the guest is told where), or a press still waiting for its answer becomes a
    /// click in the guest.
    func titleBarReleased(_ event: NSEvent) -> Bool {
        switch titleBarPress {
        case .none: return false
        case .asking(let held):
            titleBarPress = .none
            for (index, held) in held.enumerated() {
                if index == 0 { leftDown(held) } else { mouseDragged(with: held) }
            }
            leftUp(event)
        case .moving:
            titleBarPress = .none
            windowMoved?()
        }
        return true
    }

    private func moveWindow(to pointer: NSPoint) {
        guard case .moving(let start, let origin) = titleBarPress, let window else { return }
        window.setFrameOrigin(NSPoint(x: origin.x + pointer.x - start.x, y: origin.y + pointer.y - start.y))
    }
}
