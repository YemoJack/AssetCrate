import Foundation
import GRDB

extension LibraryStore {
    public static func backfillModelThumbnails(in location: URL) async throws -> Int {
        let library = try open(location)
        let candidates = library.assets.filter { $0.mediaKind == .model && $0.thumbnailPath.isEmpty }
        var updated = 0
        for asset in candidates {
            try Task.checkCancellation()
            guard let original = library.originalURL(for: asset),
                  let info = try? statIfPresent(original), isType(info, S_IFREG),
                  let prepared = try? await prepareFile(original, mime: asset.mimeType, state: FileState(info)),
                  prepared.media.thumbnail != nil else { continue }
            try Task.checkCancellation()

            let saved = try withWritableIndex(location, mirror: false) { index, queue in
                guard try prepared.state.revalidateSource(original, hash: prepared.hash) != nil else { return false }
                let thumbnails = index.deletingLastPathComponent().appendingPathComponent("thumbnails", isDirectory: true)
                try requireDirectory(thumbnails, create: true)
                let destination = thumbnails.appendingPathComponent(newIdentifier()).appendingPathExtension("png")
                var committed = false
                defer { if !committed { try? removeStagedFile(destination) } }
                let path = try AssetMedia.writeThumbnail(prepared.media, to: destination)
                guard !path.isEmpty else { return false }
                committed = try queue.write { db in
                    try db.execute(sql: """
                        UPDATE assets SET thumbnail_path = ?
                        WHERE id = ? AND file_path = ? AND mime_type = ? AND thumbnail_path = ''
                        """, arguments: [path, asset.id, asset.path, asset.mimeType])
                    return db.changesCount == 1
                }
                return committed
            }
            if saved { updated += 1 }
        }
        return updated
    }
}
