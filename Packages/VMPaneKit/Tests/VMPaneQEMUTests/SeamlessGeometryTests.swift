import CoreGraphics
import Testing

@testable import VMPaneQEMU

@Test func onRetinaOneGuestPixelIsOneBackingPixel() {
    // A 3024×1964 guest on a 1512×982-point Retina screen.
    let geometry = SeamlessGeometry(
        guestSize: CGSize(width: 3024, height: 1964), screen: CGRect(x: 0, y: 0, width: 1512, height: 982), backingScale: 2)
    let rect = CGRect(x: 100, y: 200, width: 800, height: 600)
    #expect(geometry.viewportScale() == 1)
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
    let drawn = geometry.viewportScale()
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

@Test func aWindowPartlyOffTheDisplayShowsItsVisiblePart() {
    let geometry = SeamlessGeometry(
        guestSize: CGSize(width: 2000, height: 1000), screen: CGRect(x: 0, y: 0, width: 1000, height: 500), backingScale: 2)
    #expect(geometry.visiblePart(of: CGRect(x: -100, y: 900, width: 400, height: 300)) == CGRect(x: 0, y: 900, width: 300, height: 100))
    #expect(geometry.visiblePart(of: CGRect(x: 2100, y: 0, width: 50, height: 50)) == nil)
    #expect(geometry.visiblePart(of: CGRect(x: 10, y: 10, width: 20, height: 20)) == CGRect(x: 10, y: 10, width: 20, height: 20))
}

/// A window dropped mostly on another Mac display stays there, offset from where the guest has it; dropped mostly on
/// the guest's screen, the guest window follows it. A window on a display of another backing scale draws at its pixels.
@Test func aWindowMovedToAnotherDisplayStaysThereAndTheGuestWindowStays() {
    let geometry = SeamlessGeometry(
        guestSize: CGSize(width: 2000, height: 1000), screen: CGRect(x: 0, y: 0, width: 1000, height: 500), backingScale: 2)
    let rect = CGRect(x: 200, y: 100, width: 400, height: 200)  // Mac frame (100, 350, 200, 100)
    let moved = geometry.placement(of: CGRect(x: 150, y: 250, width: 200, height: 100), showing: rect)
    #expect(moved.guest == CGRect(x: 300, y: 300, width: 400, height: 200))
    #expect(moved.offset == nil)
    let parked = geometry.placement(of: CGRect(x: 1100, y: 350, width: 200, height: 100), showing: rect)
    #expect(parked.guest == nil)
    #expect(parked.offset == CGPoint(x: 1000, y: 0))
    let straddling = geometry.placement(of: CGRect(x: 950, y: 300, width: 200, height: 100), showing: rect)
    #expect(straddling.guest == nil, "a quarter on the guest's screen: parked")
    #expect(geometry.viewportScale(backing: 1) == geometry.viewportScale() / 2)
}

/// Two displays side by side: the guest display spans both, at the main display's scale; too many pixels, or a guest
/// that did not take that size, and it covers the main display alone.
@Test func theGuestDisplaySpansEveryDisplayWhenItCan() throws {
    let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let external = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
    let span = try #require(SeamlessGeometry.span(screens: [laptop, external], backingScale: 2))
    #expect(span.area == CGRect(x: 0, y: 0, width: 3432, height: 1080))
    #expect(span.pixels == CGSize(width: 6864, height: 2160))

    // A window on the external display is in the guest's right part, and maps back to that display.
    let geometry = SeamlessGeometry.forGuest(span.pixels, span: span, mainScreen: laptop)
    let onExternal = CGRect(x: 4000, y: 100, width: 800, height: 600)
    #expect(external.contains(geometry.windowFrame(for: onExternal)))
    #expect(geometry.placement(of: geometry.windowFrame(for: onExternal), showing: onExternal).guest == onExternal)

    // The guest kept the laptop's size: the laptop alone.
    #expect(SeamlessGeometry.forGuest(CGSize(width: 3024, height: 1964), span: span, mainScreen: laptop).screen == laptop)

    // Two 5K displays at 2x: past the limit, the main one alone.
    let fiveK = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let big = try #require(SeamlessGeometry.span(screens: [fiveK, fiveK.offsetBy(dx: 2560, dy: 0)], backingScale: 2))
    #expect(big.area == fiveK)
    #expect(SeamlessGeometry.span(screens: [], backingScale: 2) == nil)
}

@Test func theUncoveredPartLeavesOutEveryCover() {
    let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
    // Nothing on top: all of it; all of it under one window: none.
    #expect(SeamlessGeometry.uncovered(rect, by: []) == [rect])
    #expect(SeamlessGeometry.uncovered(rect, by: [CGRect(x: -10, y: -10, width: 200, height: 200)]).isEmpty)
    // A cover in the middle and one over the right edge: the pieces add up to what is left, and none overlap.
    let covers = [CGRect(x: 40, y: 40, width: 20, height: 20), CGRect(x: 90, y: -5, width: 30, height: 50)]
    let pieces = SeamlessGeometry.uncovered(rect, by: covers)
    let area: CGFloat = pieces.reduce(0) { $0 + $1.width * $1.height }
    let expected: CGFloat = 10_000 - 400 - 450
    #expect(area == expected)
    for (index, piece) in pieces.enumerated() {
        #expect(rect.contains(piece))
        #expect(covers.allSatisfy { !$0.intersects(piece) })
        #expect(pieces[(index + 1)...].allSatisfy { !$0.intersects(piece) })
    }
}

@Test func aGuestPartMapsToTheDrawablePixelsOfItsView() {
    let geometry = SeamlessGeometry(
        guestSize: CGSize(width: 2000, height: 1000), screen: CGRect(x: 0, y: 0, width: 1000, height: 500), backingScale: 2)
    let rect = CGRect(x: 300, y: 100, width: 400, height: 200)
    #expect(geometry.drawableRect(of: rect, showing: rect) == CGRect(x: 0, y: 0, width: 400, height: 200))
    let part = CGRect(x: 350, y: 150, width: 10, height: 20)
    #expect(geometry.drawableRect(of: part, showing: rect) == CGRect(x: 50, y: 50, width: 10, height: 20))
    // On a 1x display the view has half the pixels.
    #expect(geometry.drawableRect(of: part, showing: rect, backing: 1) == CGRect(x: 25, y: 25, width: 5, height: 10))
}
