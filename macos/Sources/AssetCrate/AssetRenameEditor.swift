import AssetCrateCore
import SwiftUI

struct AssetRenameEditor: View {
    private let fileExtension: String
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @State private var name: String
    @State private var saving = false
    @State private var error: String?

    init(asset: LibraryAsset, save: @escaping (String) async throws -> Void) {
        self.save = save
        let ext = (asset.path as NSString).pathExtension
        fileExtension = ext
        let displayName = asset.name as NSString
        _name = State(initialValue: displayName.pathExtension.caseInsensitiveCompare(ext) == .orderedSame
                      ? displayName.deletingPathExtension : asset.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("重命名素材").font(.headline)
            HStack(spacing: 6) {
                TextField("文件名", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .disabled(saving)
                if !fileExtension.isEmpty {
                    Text("." + fileExtension).foregroundStyle(.secondary)
                }
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("保存", action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 370)
        .onAppear { nameFocused = true }
        .interactiveDismissDisabled(saving)
    }

    private func submit() {
        let proposedName = name
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await save(proposedName)
                dismiss()
            } catch {
                self.error = error.localizedDescription
                nameFocused = true
            }
        }
    }
}
