import CoreGraphics
import Foundation
import Testing
import VMPaneControl

@testable import VMPaneHost

private func window(_ id: UInt64, _ rect: [Int32] = [10, 20, 300, 200], state: AgentGuestWindow.State = .normal) -> AgentGuestWindow {
    AgentGuestWindow(id: id, app: "notepad.exe", title: "W\(id)", rect: rect, state: state)
}

@Test func aListShowsItsWindowsTopToBottomWithoutMinimizedOrEmptyOnes() {
    var model = SeamlessModel()
    model.reset(
        AgentWindowsList(
            seq: 4, windows: [window(1), window(2, state: .minimized), window(3, [0, 0, 0, 10]), window(4), window(5, [1, 2])],
            foreground: 4))
    #expect(model.shown.map(\.id) == [1, 4])
    #expect(model.foreground == 4)
    #expect(model.seq == 4)
}

@Test func changesApplyInOrderAndAGapAsksForAList() {
    var model = SeamlessModel()
    #expect(model.apply(AgentWindowsChanged(seq: 1)) == .needsList)
    model.reset(AgentWindowsList(seq: 1, windows: [window(1), window(2)], foreground: 1))

    let moved = window(2, [50, 60, 300, 200])
    #expect(model.apply(AgentWindowsChanged(seq: 2, upserts: [moved], foreground: 1)) == .applied)
    #expect(model.windows[2]?.rect == [50, 60, 300, 200])
    #expect(model.shown.map(\.id) == [1, 2])

    #expect(model.apply(AgentWindowsChanged(seq: 3, upserts: [window(3)], removed: [1], order: [3, 2], foreground: 3)) == .applied)
    #expect(model.shown.map(\.id) == [3, 2])
    #expect(model.foreground == 3)

    // seq 4 never came: nothing of seq 5 is applied.
    #expect(model.apply(AgentWindowsChanged(seq: 5, removed: [3], foreground: nil)) == .needsList)
    #expect(model.shown.map(\.id) == [3, 2])
}

@Test func theGuestCannotMakeTheModelNameWindowsItDoesNotHave() {
    var model = SeamlessModel()
    model.reset(AgentWindowsList(seq: 1, windows: [window(1), window(1), window(2)], foreground: 99))
    #expect(model.order == [1, 2])
    #expect(model.foreground == nil)
    // An order with unknown and repeated ids, and a new window it forgot: the model keeps only what it has.
    #expect(model.apply(AgentWindowsChanged(seq: 2, upserts: [window(3)], order: [2, 77, 2, 1], foreground: 77)) == .applied)
    #expect(model.order == [3, 2, 1])
    #expect(model.foreground == nil)
}

@Test func onRetinaOneGuestPixelIsOneBackingPixel() {
    // A 3024×1964 guest on a 1512×982-point Retina screen.
    let geometry = SeamlessGeometry(
        guestSize: CGSize(width: 3024, height: 1964), screen: CGRect(x: 0, y: 0, width: 1512, height: 982), backingScale: 2)
    let rect = CGRect(x: 100, y: 200, width: 800, height: 600)
    #expect(geometry.viewportScale == 1)
    let frame = geometry.windowFrame(for: rect)
    #expect(frame == CGRect(x: 50, y: 982 - 400, width: 400, height: 300))
    #expect(geometry.guestRect(for: frame) == rect)
    // The window's top-left point is the guest rectangle's top-left pixel, its bottom-right the last one.
    #expect(geometry.guestPoint(CGPoint(x: 0, y: 300), inViewOfHeight: 300, showing: rect) == CGPoint(x: 100, y: 200))
    #expect(geometry.guestPoint(CGPoint(x: 400, y: 0), inViewOfHeight: 300, showing: rect) == CGPoint(x: 900, y: 800))
}

@Test func theViewportOriginPutsTheRectanglesCornerAtTheViewsCorner() {
    let geometry = SeamlessGeometry(
        guestSize: CGSize(width: 2000, height: 1000), screen: CGRect(x: 0, y: 0, width: 1000, height: 500), backingScale: 2)
    let rect = CGRect(x: 300, y: 100, width: 400, height: 200)
    let origin = geometry.viewportOrigin(for: rect)
    // CocoaSpice: guest pixel (gx, gy) lands at drawable position ((gx - W/2)·k + ox, (H/2 - gy)·k - oy) around the
    // view's centre (y up); the view is the rectangle's size in drawable pixels.
    let drawn = geometry.viewportScale
    let drawable = CGSize(width: rect.width * drawn, height: rect.height * drawn)
    let topLeftX = (rect.minX - geometry.guestSize.width / 2) * drawn + origin.x
    let topLeftY = (geometry.guestSize.height / 2 - rect.minY) * drawn - origin.y
    #expect(topLeftX == -drawable.width / 2)
    #expect(topLeftY == drawable.height / 2)
    // The whole display shown in a view of its size needs no offset (what the VM window does).
    #expect(geometry.viewportOrigin(for: CGRect(origin: .zero, size: geometry.guestSize)) == .zero)
}

@Test func aScreenThatIsNotTheFirstOffsetsTheWindows() {
    let geometry = SeamlessGeometry(
        guestSize: CGSize(width: 1920, height: 1080), screen: CGRect(x: -1920, y: 200, width: 1920, height: 1080), backingScale: 1)
    #expect(geometry.windowFrame(for: CGRect(x: 0, y: 0, width: 100, height: 100)) == CGRect(x: -1920, y: 1180, width: 100, height: 100))
}

@Test func windowsDecodeLeniently() throws {
    let json = Data(
        #"{"seq":3,"upserts":[{"id":12,"rect":[1,2,3,4],"kind":"sheet","state":"fullscreen","extra":true}],"foreground":12}"#.utf8)
    let changed = try JSONDecoder().decode(AgentWindowsChanged.self, from: json)
    #expect(changed.upserts.first?.kind == .unknown)
    #expect(changed.upserts.first?.state == .unknown)
    #expect(changed.upserts.first?.frame == CGRect(x: 1, y: 2, width: 3, height: 4))
    #expect(changed.removed.isEmpty && changed.order == nil)
}
