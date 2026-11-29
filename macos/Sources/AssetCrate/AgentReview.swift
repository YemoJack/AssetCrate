import AssetCrateCore
import SwiftUI

struct AgentReviewSheet: View {
    let index: URL
    @Environment(\.dismiss) private var dismiss
    @State private var batches: [AgentBatch] = []
    @State private var selection: String?
    @State private var pending: AgentBatch?
    @State private var error: String?
    @State private var loading = false

    private var batch: AgentBatch? { batches.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Agent 提案与撤销").font(.title2)
            HSplitView {
                List(batches, selection: $selection) { batch in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(batch.assetCount) 项素材 · \(label(batch.status))")
                        Text(Date(timeIntervalSince1970: Double(batch.createdAt) / 1000).formatted())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(batch.id)
                }
                .frame(minWidth: 185)
                if let batch {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(batch.id).font(.caption.monospaced()).textSelection(.enabled)
                        Text(batch.projects.isEmpty ? "仅素材库" : batch.projects.map(\.name).joined(separator: "、"))
                            .font(.headline)
                        ScrollView {
                            Text(batch.approvalDetails(undo: batch.status == .applied || batch.status == .undoApproved))
                                .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.leading, 10)
                    .frame(minWidth: 375)
                } else {
                    ContentUnavailableView("没有待处理的 Agent 批次", systemImage: "checklist")
                        .frame(minWidth: 375)
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("刷新") { Task { await reload() } }.disabled(loading)
                Spacer()
                if let batch, batch.status == .proposed {
                    Button("拒绝") { review(batch, approve: false) }.disabled(loading)
                    Button("审批应用…") { pending = batch }.disabled(loading)
                } else if let batch, batch.status == .applied {
                    Button("审批撤销…") { pending = batch }.disabled(loading)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(minWidth: 680, minHeight: 390)
        .task { await reload() }
        .alert(pending?.status == .applied ? "批准撤销？" : "批准应用？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { batch in
            Button("批准") { review(batch, approve: true) }
            Button("取消", role: .cancel) {}
        } message: { batch in
            Text("此批次涉及 \(batch.assetCount) 项素材。批准后，该 Agent 批次可以提交所显示的修改。")
        }
    }

    private func label(_ status: AgentBatch.Status) -> String {
        switch status {
        case .proposed: "待审批"
        case .approved: "已批准应用"
        case .applied: "已应用"
        case .undoApproved: "已批准撤销"
        case .undone: "已撤销"
        case .rejected: "已拒绝"
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let index = index
            batches = try await Task.detached { try LibraryStore.reviewableAgentBatches(in: index) }.value
            if !batches.contains(where: { $0.id == selection }) { selection = batches.first?.id }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func review(_ batch: AgentBatch, approve: Bool) {
        let index = index
        error = nil
        loading = true
        Task {
            do {
                try await Task.detached { try LibraryStore.reviewAgentBatch(batch, approve: approve, in: index) }.value
                await reload()
            } catch {
                self.error = error.localizedDescription
                loading = false
            }
        }
    }
}
