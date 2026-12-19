import Foundation
import CoreGraphics

/// Входные координаты и размер — в points, в системе координат AppKit.
enum ShelfGeometry {
    struct Placement: Equatable {
        let frame: CGRect
        let requiresScroll: Bool
    }

    static func placement(visibleFrame: CGRect, screenFrame: CGRect, hasNotch: Bool,
                          sourceX: CGFloat, desiredSize: CGSize = CGSize(width: 360, height: 180),
                          margin: CGFloat = 8) -> Placement? {
        let numbers = [visibleFrame.minX, visibleFrame.minY, visibleFrame.width, visibleFrame.height,
                       screenFrame.minX, screenFrame.minY, screenFrame.width, screenFrame.height,
                       sourceX, desiredSize.width, desiredSize.height, margin]
        guard numbers.allSatisfy(\.isFinite), margin >= 0,
              desiredSize.width > 0, desiredSize.height > 0,
              visibleFrame.width > margin * 2, visibleFrame.height > margin * 2 else { return nil }
        let bounds = visibleFrame.insetBy(dx: margin, dy: margin)
        let size = CGSize(width: min(desiredSize.width, bounds.width), height: min(desiredSize.height, bounds.height))
        let centerX = hasNotch ? screenFrame.midX : sourceX
        let x = min(max(centerX - size.width / 2, bounds.minX), bounds.maxX - size.width)
        return Placement(frame: CGRect(x: x, y: bounds.maxY - size.height, width: size.width, height: size.height),
                         requiresScroll: size.height < desiredSize.height || size.width < desiredSize.width)
    }
}

/// The trigger is exactly the camera housing. It must not extend below the menu bar:
/// the trigger window swallows clicks, and the strip under the notch belongs to other apps
/// (tab bars, toolbars). The top screen edge already makes the notch an infinite-height target.
enum HoverGeometry {
    static func trigger(screen: CGRect, safeTop: CGFloat, notchLeft: CGFloat?, notchRight: CGFloat?) -> CGRect? {
        guard [screen.minX, screen.minY, screen.width, screen.height, safeTop].allSatisfy(\.isFinite),
              screen.width >= 120, screen.height >= 40, safeTop >= 0, safeTop < screen.height else { return nil }
        if safeTop > 0, let left = notchLeft, let right = notchRight,
           left.isFinite, right.isFinite, left >= screen.minX, right <= screen.maxX, right > left {
            return CGRect(x: left, y: screen.maxY - safeTop, width: right - left, height: safeTop)
        }
        let width = min(180, screen.width)
        return CGRect(x: screen.midX - width / 2, y: screen.maxY - 24, width: width, height: 24)
    }
}

/// A detached bubble `gap` below the notch (or the menu bar) and an invisible bridge over the gap,
/// so a pointer moving from the notch trigger down to the bubble never leaves the shelf.
enum NotchShelfGeometry {
    static let gap: CGFloat = 8

    struct Layout {
        /// The notch or the virtual notch the bubble hangs from.
        let collapsed: CGRect
        /// The bubble itself.
        let body: CGRect
        /// Anchor-wide strip between the anchor's bottom and the bubble's top.
        let bridge: CGRect
        /// `body ∪ bridge`: where the pointer counts as inside the shelf.
        let expanded: CGRect
    }

    /// `bodySize` replaces the icon-grid body (search mode); it is clamped to the screen.
    static func layout(screen: CGRect, cutout: CGRect?, itemCount: Int, menuBarHeight: CGFloat = 24,
                       bodySize: CGSize? = nil) -> Layout? {
        guard [screen.minX, screen.minY, screen.width, screen.height].allSatisfy(\.isFinite),
              screen.width >= 240, screen.height >= 160, menuBarHeight.isFinite,
              menuBarHeight >= 0, menuBarHeight <= screen.height - 100, (0...4096).contains(itemCount) else { return nil }
        let anchor: CGRect
        if let cutout, [cutout.minX, cutout.minY, cutout.width, cutout.height].allSatisfy(\.isFinite),
           screen.contains(cutout), cutout.width >= 40, cutout.height >= 1, cutout.height <= screen.height - 120,
           abs(cutout.maxY - screen.maxY) < 1 {
            anchor = cutout
        } else {
            anchor = CGRect(x: screen.midX - 90, y: screen.maxY - 24, width: 180, height: 24)
        }
        let count = max(1, itemCount)
        let maximumColumns = min(6, max(1, Int((screen.width - 56) / 44)))
        let totalRows = (count + maximumColumns - 1) / maximumColumns
        let columns = (count + totalRows - 1) / totalRows
        let top = screen.maxY - max(anchor.height, menuBarHeight)
        let available = top - gap - screen.minY - 24
        let bodyWidth: CGFloat
        let bodyHeight: CGFloat
        if let bodySize, bodySize.width.isFinite, bodySize.height.isFinite, bodySize.width > 0, bodySize.height > 0 {
            bodyWidth = min(bodySize.width, screen.width - 24)
            bodyHeight = min(bodySize.height, available)
        } else {
            bodyWidth = CGFloat(columns * 44) + 32
            bodyHeight = min(CGFloat(min(3, totalRows) * 44) + 20, available)
        }
        let x = min(max(anchor.midX - bodyWidth / 2, screen.minX), screen.maxX - bodyWidth)
        let body = CGRect(x: x, y: top - gap - bodyHeight, width: bodyWidth, height: bodyHeight)
        // Up to the trigger itself: a menu bar taller than the anchor would otherwise leave an uncovered strip.
        let bridge = CGRect(x: anchor.minX, y: body.maxY, width: anchor.width, height: max(gap, anchor.minY - body.maxY))
        return Layout(collapsed: anchor, body: body, bridge: bridge, expanded: body.union(bridge))
    }
}


/// Balance row lengths and center each row rather than leaving a short row left-aligned.
enum BubbleIconGrid {
    static func frames(itemCount: Int, width: CGFloat) -> [CGRect] {
        guard (1...4096).contains(itemCount), width.isFinite, width >= 44 else { return [] }
        let columns = min(6, itemCount, max(1, Int(width / 44)))
        let rows = (itemCount + columns - 1) / columns
        let baseCount = itemCount / rows
        let extra = itemCount % rows
        var frames: [CGRect] = []
        frames.reserveCapacity(itemCount)
        for row in 0..<rows {
            let count = baseCount + (row < extra ? 1 : 0)
            let left = (width - CGFloat(count * 44)) / 2
            for column in 0..<count {
                frames.append(CGRect(x: left + CGFloat(column * 44) + 2,
                    y: CGFloat((rows - 1 - row) * 44) + 2, width: 40, height: 40))
            }
        }
        return frames
    }
}


/// Command-drag changes membership only after a real move across the manager's sides.
enum MenuBarDragPolicy {
    static func membership(source: CGPoint, before: CGRect, after: CGRect, anchor: CGRect) -> Bool? {
        let values = [source.x, source.y, before.minX, before.minY, before.width, before.height,
                      after.minX, after.minY, after.width, after.height,
                      anchor.minX, anchor.minY, anchor.width, anchor.height]
        guard values.allSatisfy(\.isFinite), before.width > 0, before.height > 0,
              after.width > 0, after.height > 0, anchor.width > 0, anchor.height > 0,
              before.contains(source), abs(before.midX - after.midX) > 2 || abs(before.midY - after.midY) > 2,
              after.minY < anchor.maxY, after.maxY > anchor.minY else { return nil }
        if after.midX < anchor.minX { return true }
        if after.midX > anchor.maxX { return false }
        return nil
    }
}

/// What the shelf does when the hover-exit grace period ends. The bridge has no tracking area of its
/// own, so a pointer resting on it is checked again instead of keeping the shelf open forever.
enum ShelfHoverExitPolicy {
    enum Decision: Equatable, Sendable { case keep, recheck, close }

    static func decide(pointer: CGPoint, opening: Bool, expanded: CGRect?, bridge: CGRect?,
                       insideBubble: Bool, insideTrigger: Bool) -> Decision {
        if insideBubble || insideTrigger { return .keep }
        if opening, expanded?.contains(pointer) == true { return .keep }
        if bridge?.contains(pointer) == true { return .recheck }
        return .close
    }
}
