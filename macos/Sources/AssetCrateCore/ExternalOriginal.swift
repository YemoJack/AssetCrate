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
            guard let storage = VersionStorage(asset: asset, assets: library.assetsURL),
                  canonicalFileURL(storage.original)?.path == storage.original.path,
                  let state = try originalFileState(storage.original) else { throw CocoaError(.fileNoSuchFile) }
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
