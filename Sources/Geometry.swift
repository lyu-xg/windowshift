import CoreGraphics

enum Layout: String, CaseIterable {
    case left = "Left half", right = "Right half"
    case top = "Top half", bottom = "Bottom half"
    case topLeft = "Top left", topRight = "Top right"
    case bottomLeft = "Bottom left", bottomRight = "Bottom right"
    case firstThird = "Left third", middleThird = "Middle third", lastThird = "Right third"
    case centerHalf = "Center half", maximizeHeight = "Maximize height"
    case almostMaximize = "Almost maximize", larger = "Larger", smaller = "Smaller"
    case maximize = "Maximize", center = "Center", restore = "Restore"
    case nextDisplay = "Next display", previousDisplay = "Previous display"

    static let defaultResizeStep: CGFloat = 30

    func frame(in screen: CGRect, window: CGRect, cycle: Int = 0, gap: CGFloat = 0,
               resizeStep: CGFloat = defaultResizeStep) -> CGRect {
        let g = max(0, gap)
        let fraction: CGFloat = [0.5, 1.0 / 3, 2.0 / 3][cycle % 3]
        func region(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            let leftInset = x <= 0.001 ? g : g / 2
            let topInset = y <= 0.001 ? g : g / 2
            let rightInset = (x + w) >= 0.999 ? g : g / 2
            let bottomInset = (y + h) >= 0.999 ? g : g / 2
            let left = (screen.minX + screen.width * x + leftInset).rounded()
            let top = (screen.minY + screen.height * y + topInset).rounded()
            let right = (screen.minX + screen.width * (x + w) - rightInset).rounded()
            let bottom = (screen.minY + screen.height * (y + h) - bottomInset).rounded()
            return CGRect(x: left, y: top, width: max(64, right - left), height: max(48, bottom - top))
        }
        switch self {
        case .left: return region(0, 0, fraction, 1)
        case .right: return region(1 - fraction, 0, fraction, 1)
        case .top: return region(0, 0, 1, fraction)
        case .bottom: return region(0, 1 - fraction, 1, fraction)
        case .topLeft: return region(0, 0, 0.5, 0.5)
        case .topRight: return region(0.5, 0, 0.5, 0.5)
        case .bottomLeft: return region(0, 0.5, 0.5, 0.5)
        case .bottomRight: return region(0.5, 0.5, 0.5, 0.5)
        case .firstThird: return region(0, 0, 1.0 / 3, 1)
        case .middleThird: return region(1.0 / 3, 0, 1.0 / 3, 1)
        case .lastThird: return region(2.0 / 3, 0, 1.0 / 3, 1)
        case .center:
            return CGRect(x: screen.midX - window.width / 2, y: screen.midY - window.height / 2,
                          width: window.width, height: window.height)
        case .centerHalf: return region(0.25, 0, 0.5, 1)
        case .maximizeHeight:
            let width = min(window.width, max(64, screen.width - 2 * g))
            let height = max(48, screen.height - 2 * g)
            return CGRect(x: min(max(window.minX, screen.minX + g), max(screen.minX + g, screen.maxX - g - width)),
                          y: screen.minY + g, width: width, height: height)
        case .almostMaximize:
            let dx = max(screen.width * 0.05, g)
            let dy = max(screen.height * 0.05, g)
            let left = (screen.minX + dx).rounded()
            let top = (screen.minY + dy).rounded()
            let right = (screen.maxX - dx).rounded()
            let bottom = (screen.maxY - dy).rounded()
            return CGRect(x: left, y: top, width: max(64, right - left), height: max(48, bottom - top))
        case .larger, .smaller:
            let step = max(8, resizeStep)
            let delta: CGFloat = self == .larger ? step : -step
            let maxWidth = max(64, screen.width - 2 * g)
            let maxHeight = max(48, screen.height - 2 * g)
            let width = min(maxWidth, max(64, (window.width + delta).rounded()))
            let height = min(maxHeight, max(48, (window.height + delta).rounded()))
            let x = min(max((window.midX - width / 2).rounded(), screen.minX + g), max(screen.minX + g, screen.maxX - g - width))
            let y = min(max((window.midY - height / 2).rounded(), screen.minY + g), max(screen.minY + g, screen.maxY - g - height))
            return CGRect(x: x, y: y, width: width, height: height)
        case .maximize: return region(0, 0, 1, 1)
        case .restore, .nextDisplay, .previousDisplay: return window
        }
    }

    static func clamp(_ actual: CGRect, target: CGRect, within bounds: CGRect, layout: Layout? = nil) -> CGPoint {
        var x = layout == .larger || layout == .smaller ? target.midX - actual.width / 2 : target.minX
        var y = layout == .larger || layout == .smaller ? target.midY - actual.height / 2 : target.minY
        if actual.width > target.width {
            x = min(x, bounds.maxX - actual.width)
        }
        if actual.height > target.height {
            y = min(y, bounds.maxY - actual.height)
        }
        x = max(bounds.minX, min(x, max(bounds.minX, bounds.maxX - actual.width)))
        y = max(bounds.minY, min(y, max(bounds.minY, bounds.maxY - actual.height)))
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    var cycles: Bool {
        [.left, .right, .top, .bottom].contains(self)
    }

    static func snap(at point: CGPoint, in screen: CGRect, inset: CGFloat = 10) -> Layout? {
        let nearTop = point.y <= screen.minY + inset
        let nearBottom = point.y >= screen.maxY - inset
        if point.x <= screen.minX + inset {
            if nearTop { return .topLeft }
            if nearBottom { return .bottomLeft }
            return .left
        }
        if point.x >= screen.maxX - inset {
            if nearTop { return .topRight }
            if nearBottom { return .bottomRight }
            return .right
        }
        if nearTop { return .maximize }
        if nearBottom {
            let x = (point.x - screen.minX) / screen.width
            if x < 1.0 / 3 { return .firstThird }
            if x < 2.0 / 3 { return .middleThird }
            return .lastThird
        }
        return nil
    }

    static func resize(_ window: CGRect, from point: CGPoint, by delta: CGPoint, smart: Bool) -> CGRect {
        let left = smart && point.x < window.midX
        let top = smart && point.y < window.midY
        let width = max(64, window.width + (left ? -delta.x : delta.x))
        let height = max(48, window.height + (top ? -delta.y : delta.y))
        return CGRect(x: left ? window.maxX - width : window.minX,
                      y: top ? window.maxY - height : window.minY,
                      width: width, height: height)
    }

    static func align(_ frame: CGRect, to neighbors: [CGRect], threshold: CGFloat = 8) -> CGPoint {
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        var closestX = threshold
        var closestY = threshold
        for neighbor in neighbors {
            if frame.minY <= neighbor.maxY + threshold && frame.maxY >= neighbor.minY - threshold {
                for x in [frame.minX, frame.maxX] {
                    for edge in [neighbor.minX, neighbor.maxX] where abs(edge - x) < closestX {
                        dx = edge - x
                        closestX = abs(dx)
                    }
                }
            }
            if frame.minX <= neighbor.maxX + threshold && frame.maxX >= neighbor.minX - threshold {
                for y in [frame.minY, frame.maxY] {
                    for edge in [neighbor.minY, neighbor.maxY] where abs(edge - y) < closestY {
                        dy = edge - y
                        closestY = abs(dy)
                    }
                }
            }
        }
        return CGPoint(x: frame.minX + dx, y: frame.minY + dy)
    }
}
