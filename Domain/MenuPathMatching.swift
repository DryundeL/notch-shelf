import Foundation

struct LiveStatusItem: Equatable, Sendable {
    let candidateID: UUID
    let identity: MenuItemIdentity
}

struct LiveMenuNode: Equatable, Sendable {
    let title: String
    let enabled: Bool
    let isMenuItem: Bool
}

/// Strict matching of a stored index entry against the live UI. Any ambiguity means refusal:
/// the caller must never press an item it could not identify unambiguously.
enum MenuPathMatching {
    static func resolve(_ stored: MenuItemIdentity, among live: [LiveStatusItem]) -> UUID? {
        if let identifier = stored.axIdentifier {
            // No fallback to position: an item with a different/absent identifier may be a replacement.
            let matches = live.filter { $0.identity.axIdentifier == identifier }
            return matches.count == 1 ? matches[0].candidateID : nil
        }
        guard live.count == stored.ownerItemCount else { return nil }
        let matches = live.filter { $0.identity.position == stored.position }
        return matches.count == 1 ? matches[0].candidateID : nil
    }

    enum Step: Equatable {
        case descend(index: Int)
        case refuse
    }

    /// `index` refers to `children`; a child's position is its index. Titles are compared after
    /// `MenuBarScanner.safe`, as stored paths are already sanitised.
    /// `requireExactPosition`: the title was duplicated among siblings at index time, so a single remaining
    /// match may be the other duplicate; descend only if exactly one match sits at `expectedPosition`.
    static func step(expectedTitle: String, expectedPosition: Int, isLeaf: Bool, requireExactPosition: Bool,
                     children: [LiveMenuNode]) -> Step {
        let matches = children.indices.filter {
            children[$0].isMenuItem && MenuBarScanner.safe(children[$0].title) == expectedTitle
        }
        let chosen: Int
        if requireExactPosition {
            guard matches.count == 1, matches[0] == expectedPosition else { return .refuse }
            chosen = matches[0]
        } else {
            switch matches.count {
            case 0: return .refuse
            case 1: chosen = matches[0]
            default:
                let atPosition = matches.filter { $0 == expectedPosition }
                guard atPosition.count == 1 else { return .refuse }
                chosen = atPosition[0]
            }
        }
        if isLeaf && !children[chosen].enabled { return .refuse }
        return .descend(index: chosen)
    }
}

/// Where the owner of a status item is hidden by Notch Shelf right now.
enum HiddenPlace: Equatable, Sendable {
    case visible
    /// In the notch shelf: can be revealed temporarily for one operation.
    case shelf
    /// In the collapsed menu bar section: not expanded from search in the first version.
    case section
}

/// Result of executing an indexed menu item. Messages never contain menu titles.
enum MenuExecutionOutcome: Equatable, Sendable {
    case performed
    /// The live path did not match; nothing was pressed, the menu was closed. Entries are re-read
    /// from the menu that was actually open.
    case refused(refreshed: [MenuIndexEntry])
    case itemNotFound
    case menuDidNotOpen
    /// The path matched but the leaf is disabled now; nothing was pressed, the menu was closed.
    case disabled(refreshed: [MenuIndexEntry])
    case unavailable(String)
}

/// Pure decision table for executing an item / opening an owner's menu.
enum MenuExecutionPolicy {
    enum Action: Equatable, Sendable {
        case refuseChanged
        case refuseSection
        case reveal
        case press
        case forwardClick
        /// The owner's menu is open: walk the path.
        case perform
        case giveUp
    }

    /// - Parameters:
    ///   - resolved: the stored item maps unambiguously to a live status item of a running owner.
    ///   - hiddenIn: current state; after a successful reveal the caller passes `.visible`.
    ///   - hasIndexedMenu: a menu of this item was observed before (gates the synthetic-click fallback).
    ///   - menuOpened: the owner's menu is confirmed open.
    ///   - triggerDelivered: an earlier attempt reached the app (AXPress returned `.success`/`.cannotComplete`,
    ///     or a click was posted). The app may already have run the icon's primary action, so no second
    ///     trigger is sent: the fallback click is only for a press that was never delivered.
    ///   - attempt: number of open attempts (press, forwarded click) already made.
    static func nextAction(resolved: Bool, hiddenIn: HiddenPlace, hasIndexedMenu: Bool, menuOpened: Bool,
                           triggerDelivered: Bool, attempt: Int) -> Action {
        guard resolved else { return .refuseChanged }
        if hiddenIn == .section { return .refuseSection }
        if menuOpened { return .perform }
        if hiddenIn == .shelf { return attempt <= 0 ? .reveal : .giveUp }
        if attempt <= 0 { return .press }
        if attempt == 1 && hasIndexedMenu && !triggerDelivered { return .forwardClick }
        return .giveUp
    }
}
