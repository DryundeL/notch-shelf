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
    static func step(expectedTitle: String, expectedPosition: Int, isLeaf: Bool, children: [LiveMenuNode]) -> Step {
        let matches = children.indices.filter {
            children[$0].isMenuItem && MenuBarScanner.safe(children[$0].title) == expectedTitle
        }
        let chosen: Int
        switch matches.count {
        case 0: return .refuse
        case 1: chosen = matches[0]
        default:
            let atPosition = matches.filter { $0 == expectedPosition }
            guard atPosition.count == 1 else { return .refuse }
            chosen = atPosition[0]
        }
        if isLeaf && !children[chosen].enabled { return .refuse }
        return .descend(index: chosen)
    }
}
