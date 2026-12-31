import Foundation

/// Finds a copy of a local file already on a location, under its own name or a
/// keep-both name ("IMG_0001 (2).HEIC"), so a copy-style backup whose record
/// was lost (app reinstalled, run interrupted before it saved) does not send it
/// again. A copy counts only when its size and SHA-256 match the local file:
/// another file that happens to share the name and size is still sent, and an
/// unfinished upload never counts because uploads are published under their
/// final name only after verification.
public actor ExistingCopyFinder {
    private let provider: any StorageProvider
    private let maxVariants: Int
    private var listings: [RemotePath: [String: Int64]] = [:]

    /// - Parameter provider: a connected provider for the location.
    public init(provider: any StorageProvider, maxVariants: Int = 20) {
        self.provider = provider
        self.maxVariants = maxVariants
    }

    /// The remote path of an identical copy of `localURL` in `folder`, if any.
    public func existingCopy(of localURL: URL, named name: String, in folder: RemotePath) async throws -> RemotePath? {
        let size = Int64(try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let files = try await listing(folder)
        let candidates = (1...maxVariants).map { CollisionNaming.candidate(for: name, attempt: $0) }.filter { files[$0] == size }
        guard !candidates.isEmpty else { return nil }
        let localHash = try SHA256Stream.hex(ofFileAt: localURL)
        for candidate in candidates {
            let path = try folder.appending(candidate)
            if try await remoteHash(path, size: size) == localHash { return path }
        }
        return nil
    }

    /// File names and sizes in `folder`, read once; a missing folder is empty.
    private func listing(_ folder: RemotePath) async throws -> [String: Int64] {
        if let cached = listings[folder] { return cached }
        var files: [String: Int64] = [:]
        do {
            for item in try await provider.list(folder) where !item.isDirectory { files[item.name] = item.size }
        } catch FileCoreError.notFound {}
        listings[folder] = files
        return files
    }

    /// SHA-256 of a remote file, read back in chunks; nil if it disappeared.
    private func remoteHash(_ path: RemotePath, size: Int64, chunk: Int = 4 << 20) async throws -> String? {
        let stream = SHA256Stream()
        var offset: Int64 = 0
        do {
            while offset < size {
                let data = try await provider.read(path, offset: offset, length: Int(min(Int64(chunk), size - offset)))
                guard !data.isEmpty else { return nil }
                stream.update(data)
                offset += Int64(data.count)
            }
        } catch FileCoreError.notFound {
            return nil
        }
        return stream.finalizeHex()
    }
}
