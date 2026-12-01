import Foundation

/// The three primary workspaces (ADR-017). Map, Book, Slideshow, Print, Web and
/// AI-assisted culling are excluded by user decision and must never be added here.
///
/// Cases are declared in their stable left-to-right switcher order.
public enum Workspace: String, CaseIterable, Codable, Sendable, Hashable {
    case library
    case develop
    case export

    /// Stable persisted identifier. Never localize or rename; stored values must keep loading.
    public var identifier: String { rawValue }

    /// Zero-based position in the workspace switcher (Library | Develop | Export).
    public var position: Int {
        switch self {
        case .library: 0
        case .develop: 1
        case .export: 2
        }
    }

    /// Workspace at a switcher position, or nil when out of range.
    public init?(position: Int) {
        guard let match = Workspace.allCases.first(where: { $0.position == position }) else { return nil }
        self = match
    }
}
