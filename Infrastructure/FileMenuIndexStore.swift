import Foundation

/// Stores the menu index as a single JSON file readable only by the current user.
/// The file is treated as untrusted input on load: type, owner, mode, size, schema and limits are checked.
final class FileMenuIndexStore: MenuIndexStore {
    private static let fileName = "menu-index.json"
    private static let maximumFileSize = 8 * 1024 * 1024

    private let directory: URL
    private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    init(directory: URL) { self.directory = directory }

    static func production() throws -> FileMenuIndexStore {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty,
              let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: false) else {
            throw MenuIndexStoreError.writeFailed
        }
        return FileMenuIndexStore(directory: base.appendingPathComponent(bundleID, isDirectory: true))
    }

    private struct Version: Decodable { let schemaVersion: Int }

    func load() throws -> MenuIndex {
        guard let data = try readVerifiedFile() else { return .empty }
        return try Self.decode(data)
    }

    func save(_ index: MenuIndex) throws {
        guard index.isValid else { throw MenuIndexStoreError.writeFailed }
        let payload: Data
        do { payload = try JSONEncoder().encode(index) } catch { throw MenuIndexStoreError.writeFailed }
        guard payload.count <= Self.maximumFileSize else { throw MenuIndexStoreError.writeFailed }

        // Never replace a file written by a newer version of the app.
        if let existing = try? readVerifiedFile(), (try? Self.decode(existing)) == nil,
           let version = try? JSONDecoder().decode(Version.self, from: existing),
           version.schemaVersion != MenuIndex.schemaVersion {
            throw MenuIndexStoreError.unsupportedVersion
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw MenuIndexStoreError.writeFailed }

        let temp = directory.appendingPathComponent(".\(Self.fileName).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MenuIndexStoreError.writeFailed }
        var committed = false
        defer { if !committed { unlink(temp.path) } }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: payload)
            try handle.synchronize()
            try handle.close()
        } catch { throw MenuIndexStoreError.writeFailed }

        // rename(2) is atomic and replaces a destination symlink itself rather than following it.
        guard rename(temp.path, fileURL.path) == 0 else { throw MenuIndexStoreError.writeFailed }
        committed = true
    }

    func delete() throws {
        guard unlink(fileURL.path) == 0 || errno == ENOENT else { throw MenuIndexStoreError.writeFailed }
    }

    private static func decode(_ data: Data) throws -> MenuIndex {
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else {
            throw MenuIndexStoreError.unreadable
        }
        guard version.schemaVersion == MenuIndex.schemaVersion else { throw MenuIndexStoreError.unsupportedVersion }
        guard let index = try? JSONDecoder().decode(MenuIndex.self, from: data), index.isValid else {
            throw MenuIndexStoreError.unreadable
        }
        return index
    }

    /// Returns nil when the file does not exist. The file is opened with O_NOFOLLOW and all checks
    /// run on the open descriptor, so they cannot be raced by swapping the path afterwards.
    /// O_NONBLOCK keeps `open` from hanging on a FIFO planted at the path; it is cleared once the
    /// descriptor is known to be a regular file.
    private func readVerifiedFile() throws -> Data? {
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            switch errno {
            case ENOENT: return nil
            case ELOOP, EACCES: throw MenuIndexStoreError.insecurePermissions
            default: throw MenuIndexStoreError.unreadable
            }
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw MenuIndexStoreError.unreadable }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            throw MenuIndexStoreError.insecurePermissions
        }
        guard info.st_size <= Self.maximumFileSize else { throw MenuIndexStoreError.unreadable }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0 else { throw MenuIndexStoreError.unreadable }
        guard let data = try? handle.read(upToCount: Self.maximumFileSize + 1),
              data.count <= Self.maximumFileSize else { throw MenuIndexStoreError.unreadable }
        return data
    }
}
