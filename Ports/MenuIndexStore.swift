import Foundation

enum MenuIndexStoreError: Error, Equatable {
    case unreadable, unsupportedVersion, insecurePermissions, writeFailed
}

protocol MenuIndexStore: Sendable {
    /// No file yields `.empty`. A file that fails any check is never modified or removed.
    func load() throws -> MenuIndex
    /// Persists only valid indexes, atomically, with owner-only permissions.
    func save(_ index: MenuIndex) throws
    /// A missing file is not an error.
    func delete() throws
}
