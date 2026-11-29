import Foundation
import GRDB

enum LibraryWriteLease {
    // All writers lock this file independently of the index. The lock survives
    // index replacement and the OS releases it after a crash.
    static let filename = ".assetcrate-writer.sqlite"

    static func withExclusiveAccess<T>(to index: URL, perform: () throws -> T) throws -> T {
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let lockPath = index.deletingLastPathComponent().appendingPathComponent(filename)
        let queue: DatabaseQueue
        do {
            queue = try DatabaseQueue(path: lockPath.path, configuration: configuration)
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "BEGIN EXCLUSIVE")
            }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_BUSY || error.resultCode == .SQLITE_LOCKED {
            throw ImportError.libraryInUse
        }
        defer { try? queue.close() }
        return try perform()
    }
}
