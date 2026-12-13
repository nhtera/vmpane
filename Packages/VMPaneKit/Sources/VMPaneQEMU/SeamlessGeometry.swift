import CoreGraphics

/// Where a guest window goes on the Mac and how its picture is cut from the guest display, in seamless mode. The guest
/// display covers a Mac area (`span`: every display's bounding box, or the main display): guest pixel (0, 0) is the
/// area's top-left corner, and the guest's width spans its width (one guest pixel is one backing pixel of the main
/// display).
///
/// Three spaces: guest pixels (origin top left, y down), Mac screen points (Cocoa, y up), and the crop view's drawable
/// pixels, where CocoaSpice draws the whole guest display centred on the view plus `viewportOrigin`, scaled by
/// `viewportScale` (its vertices are in pixels around the centre, y up).
public struct SeamlessGeometry: Equatable, Sendable {
    /// The guest display, in pixels.
    public var guestSize: CGSize
    /// The Mac area the guest display covers (a screen's `NSScreen.frame`, or all screens' bounding box), in points.
    public var screen: CGRect
    /// The screen's backing scale (2 on Retina).
    public var backingScale: CGFloat

    public init(guestSize: CGSize, screen: CGRect, backingScale: CGFloat) {
        self.guestSize = guestSize
        self.screen = screen
        self.backingScale = backingScale
    }

    /// The part of guest rectangle `rect` on the guest display, or nil when none is: what a window's Mac window shows.
    /// A window partly off the display shows its visible part (the texture has no pixels beyond it), and the size
    /// comes from the display the host has, never from what the guest says.
    public func visiblePart(of rect: CGRect) -> CGRect? {
        let part = rect.intersection(CGRect(origin: .zero, size: guestSize))
        return part.isNull || part.isEmpty ? nil : part
    }

    /// Mac points per guest pixel.
    public var pointsPerPixel: CGFloat {
        guestSize.width > 0 ? screen.width / guestSize.width : 0
    }

    /// The Mac window frame (screen points, Cocoa coordinates) showing the guest rectangle `rect`.
    public func windowFrame(for rect: CGRect) -> CGRect {
        let scale = pointsPerPixel
        return CGRect(
            x: screen.minX + rect.minX * scale, y: screen.maxY - rect.maxY * scale, width: rect.width * scale, height: rect.height * scale)
    }

    /// The guest rectangle a Mac window frame shows (the inverse of `windowFrame`).
    public func guestRect(for frame: CGRect) -> CGRect {
        let scale = pointsPerPixel
        guard scale > 0 else { return .zero }
        return CGRect(
            x: (frame.minX - screen.minX) / scale, y: (screen.maxY - frame.maxY) / scale, width: frame.width / scale,
            height: frame.height / scale)
    }

    /// Drawable pixels per guest pixel (CocoaSpice's `viewportScale`) in a window on a screen of backing scale
    /// `backing` (the guest's screen's when nil): a window moved to another display draws at that display's pixels.
    public func viewportScale(backing: CGFloat? = nil) -> CGFloat { pointsPerPixel * (backing ?? backingScale) }

    /// CocoaSpice's `viewportOrigin` for a view showing the guest rectangle `rect`: the offset that puts the
    /// rectangle's top-left corner at the view's top-left corner.
    public func viewportOrigin(for rect: CGRect, backing: CGFloat? = nil) -> CGPoint {
        let drawn = viewportScale(backing: backing)
        return CGPoint(
            x: drawn * (guestSize.width / 2 - rect.minX - rect.width / 2),
            y: drawn * (guestSize.height / 2 - rect.minY - rect.height / 2))
    }

    /// Guest rectangle `part` in the drawable pixels (origin top left) of the view showing `rect`.
    public func drawableRect(of part: CGRect, showing rect: CGRect, backing: CGFloat? = nil) -> CGRect {
        let drawn = viewportScale(backing: backing)
        return CGRect(
            x: (part.minX - rect.minX) * drawn, y: (part.minY - rect.minY) * drawn, width: part.width * drawn,
            height: part.height * drawn)
    }

    /// What of `rect` none of `covers` covers, as rectangles that do not overlap (empty when all of it is covered).
    public static func uncovered(_ rect: CGRect, by covers: [CGRect]) -> [CGRect] {
        var pieces = rect.isEmpty ? [] : [rect]
        for cover in covers where !cover.isEmpty {
            pieces = pieces.flatMap { piece -> [CGRect] in
                let cut = piece.intersection(cover)
                guard !cut.isNull, !cut.isEmpty else { return [piece] }
                // Above and below the cut (full width), then left and right of it (its height).
                return [
                    CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: cut.minY - piece.minY),
                    CGRect(x: piece.minX, y: cut.maxY, width: piece.width, height: piece.maxY - cut.maxY),
                    CGRect(x: piece.minX, y: cut.minY, width: cut.minX - piece.minX, height: cut.height),
                    CGRect(x: cut.maxX, y: cut.minY, width: piece.maxX - cut.maxX, height: cut.height),
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
        return pieces
    }

    /// The guest pixel under `point`, a point in the view (y up) of the window showing `rect`.
    public func guestPoint(_ point: CGPoint, inViewOfHeight height: CGFloat, showing rect: CGRect) -> CGPoint {
        let scale = pointsPerPixel
        guard scale > 0 else { return rect.origin }
        return CGPoint(x: rect.minX + point.x / scale, y: rect.minY + (height - point.y) / scale)
    }

    /// Where the Mac window of a guest window at `rect` goes once a move left it at `frame`. On the guest's screen the
    /// guest window follows it (`guestRect(for:)`, offset nil). Dropped mostly on another Mac display it stays there,
    /// shown away from where the guest has it: the offset (Mac points) from `windowFrame(for:)` keeps it there while
    /// the guest window changes. Windows' one display covers only the guest's screen.
    public func placement(of frame: CGRect, showing rect: CGRect) -> (guest: CGRect?, offset: CGPoint?) {
        let onScreen = frame.intersection(screen)
        if !onScreen.isNull, onScreen.width * onScreen.height * 2 >= frame.width * frame.height {
            return (guestRect(for: frame).integral, nil)
        }
        let home = windowFrame(for: rect)
        return (nil, CGPoint(x: frame.minX - home.minX, y: frame.minY - home.minY))
    }

    /// The Mac area seamless mode's guest display covers: every display at once (their bounding box, in points, at
    /// the main display's backing scale, so windows move between displays in Windows too), or the main display alone
    /// when that would be more pixels than a guest display takes (`maxPixels`, at most `maxSide` a side).
    public struct Span: Equatable, Sendable {
        /// The area, in Mac points (Cocoa coordinates).
        public var area: CGRect
        public var backingScale: CGFloat
        /// The guest display's size for it, in pixels (even).
        public var pixels: CGSize

        public init(area: CGRect, backingScale: CGFloat) {
            self.area = area
            self.backingScale = backingScale
            func even(_ value: CGFloat) -> CGFloat { (value * backingScale / 2).rounded(.down) * 2 }
            pixels = CGSize(width: even(area.width), height: even(area.height))
        }
    }

    public static let maxSide: CGFloat = 8192
    public static let maxPixels: CGFloat = 7680 * 4320

    /// The span for `screens` (`NSScreen.frame`s), the main one (the menu bar's) first, at its `backingScale`.
    public static func span(screens: [CGRect], backingScale: CGFloat) -> Span? {
        guard let main = screens.first else { return nil }
        let all = Span(area: screens.dropFirst().reduce(main) { $0.union($1) }, backingScale: backingScale)
        let fits = all.pixels.width <= maxSide && all.pixels.height <= maxSide && all.pixels.width * all.pixels.height <= maxPixels
        return fits ? all : Span(area: main, backingScale: backingScale)
    }

    /// The geometry for a guest display of `guestSize` under `span`, or under the main display alone (`mainScreen`)
    /// when the guest did not take the span's size (a driver that refused it, a VM started before a display came).
    public static func forGuest(_ guestSize: CGSize, span: Span, mainScreen: CGRect) -> SeamlessGeometry {
        let matches = abs(guestSize.width - span.pixels.width) <= 2 && abs(guestSize.height - span.pixels.height) <= 2
        return SeamlessGeometry(guestSize: guestSize, screen: matches ? span.area : mainScreen, backingScale: span.backingScale)
    }
}
