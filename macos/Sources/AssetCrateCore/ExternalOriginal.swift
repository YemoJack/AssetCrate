import Darwin
import Foundation

public struct ManagedOriginalObservation: Sendable, Equatable {
    public let fingerprint: String?
    public let requiresConfirmation: Bool
    public let problem: String?
}

extension LibraryStore {
    public static func shouldRetryOriginalCheck(after error: Error) -> Bool {
        if case ImportError.libraryInUse = error { return true }
        if case OriginalUpdateError.changed = error { return true }
        if case ImportError.sourceChanged = error { return true }
        return false
    }

    public static func observeManagedOriginal(_ asset: LibraryAsset, in library: LibrarySnapshot) -> ManagedOriginalObservation {
        do {
            let state: FileState
            if library.assetsIsCanonical {
                guard safeChild(asset.id), asset.path.hasPrefix("/"), !asset.path.contains("\0") else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let assetDirPath = library.assetsPath + "/" + asset.id
                let dirLen = assetDirPath.utf8.count
                guard asset.path.utf8.count > dirLen + 1, asset.path.hasPrefix(assetDirPath),
                      asset.path.utf8[asset.path.utf8.index(asset.path.utf8.startIndex, offsetBy: dirLen)] == 0x2F else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let fileStart = asset.path.utf8.index(asset.path.utf8.startIndex, offsetBy: dirLen + 1)
                let filename = asset.path[fileStart...]
                guard !filename.isEmpty, filename != ".", filename != "..", !filename.utf8.contains(0x2F),
                      let assetsInfo = try statIfPresentPath(library.assetsPath), isType(assetsInfo, S_IFDIR),
                      let dirInfo = try statIfPresentPath(assetDirPath), isType(dirInfo, S_IFDIR),
                      let fileInfo = try statIfPresentPath(asset.path) else { throw CocoaError(.fileNoSuchFile) }
                guard isType(fileInfo, S_IFREG) else { throw OriginalUpdateError.changed }
                state = FileState(fileInfo)
            } else {
                guard let storage = VersionStorage(asset: asset, assets: library.assetsURL),
                      canonicalFileURL(storage.original)?.path == storage.original.path,
                      let resolvedState = try originalFileState(storage.original) else { throw CocoaError(.fileNoSuchFile) }
                state = resolvedState
            }
            return .init(fingerprint: state.originalFingerprint,
                         requiresConfirmation: asset.hasUnconfirmedOriginal || state.size != asset.size
                            || asset.fileIdentity.map { $0 != state.identity } == true
                            || asset.fileModified.map { $0 != state.modification } == true
                            || asset.fileChanged.map { $0 != state.change } == true,
                         problem: nil)
        } catch {
            return .init(fingerprint: nil, requiresConfirmation: true, problem: error.localizedDescription)
        }
    }

    public static func confirmExternalOriginal(_ id: String, observed: ManagedOriginalObservation,
                                               in location: URL) async throws -> OriginalUpdateResult {
        guard let fingerprint = observed.fingerprint else { throw OriginalUpdateError.changed }
        return try await updateOriginal(id, input: nil, in: location, sourceKind: .external,
                                        expectedFingerprint: fingerprint, trash: trashOriginal)
    }
}

extension FileState {
    var originalFingerprint: String { "\(identity):\(size):\(modification):\(change)" }
}
