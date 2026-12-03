import AssetCrateCore
import Foundation

struct CommandError: LocalizedError {
    var errorDescription: String? {
        "Usage: assetcrate-library <propose|propose-import|propose-update-original|apply|undo|sync|sync-status-batch|mirror|rebuild> <index-path> [batch-id or vault-path]"
    }
}

func readRequest<T: Decodable>(_ type: T.Type) throws -> T {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    return try JSONDecoder().decode(type, from: input)
}

func output(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    FileHandle.standardOutput.write(try encoder.encode(value))
    FileHandle.standardOutput.write(Data("\n".utf8))
}

func run() async throws {
    let args = CommandLine.arguments
    guard args.count >= 3, args[2].hasPrefix("/") else { throw CommandError() }
    let index = URL(fileURLWithPath: args[2])
    switch (args[1], args.count) {
    case ("propose", 3):
        try output(LibraryStore.proposeAgentChanges(readRequest(AgentChangeRequest.self), in: index))
    case ("propose-import", 3):
        try await output(LibraryStore.proposeAgentImport(readRequest(AgentImportRequest.self), in: index))
    case ("propose-update-original", 3):
        try await output(LibraryStore.proposeAgentOriginalUpdate(readRequest(AgentOriginalUpdateRequest.self), in: index))
    case ("apply", 4), ("undo", 4):
        try await output(LibraryStore.executeAgentBatch(args[3], undo: args[1] == "undo", in: index))
    case ("sync", 3):
        let request = try readRequest(ProjectSyncRequest.self)
        switch request.mode {
        case .preview:
            try output(LibraryStore.previewProjectSync(request, in: index))
        case .incremental:
            try output(LibraryStore.syncProjectIncrementally(request, in: index))
        case nil:
            try output(LibraryStore.syncProject(request, in: index))
        }
    case ("sync-status-batch", 3):
        let requests = try readRequest([ProjectSyncRequest].self)
        try output(LibraryStore.previewProjectSyncBatch(requests, in: index))
    case ("mirror", 3):
        try output(LibraryStore.refreshPortableMetadata(in: index))
    case ("rebuild", 4) where args[3].hasPrefix("/"):
        try await output(LibraryStore.rebuildIndex(from: URL(fileURLWithPath: args[3]), to: index))
    default:
        throw CommandError()
    }
}

do {
    try await run()
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
