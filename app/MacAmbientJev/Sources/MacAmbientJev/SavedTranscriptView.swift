import SwiftUI

/// The selected recording's transcript inside the saved-recordings detail. Selecting a recording loads its
/// transcript into the view model that the main window shows too, and processing keeps updating it.
struct SavedTranscriptView: View {
    @ObservedObject var viewModel: LiveTranscriptViewModel
    let isQueued: Bool
    let modelHoldText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(spacing: AppSpacing.sm) {
                Text("文字起こし")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if viewModel.isProcessingRemaining {
                    Label("残りを処理中", systemImage: "hourglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if viewModel.rows.isEmpty {
                Text(emptyText)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                TranscriptRowsView(rows: viewModel.rows)
            }
        }
    }

    /// Why there are no rows. Loading reports its own result, including a read failure, in the view model's status.
    var emptyText: String {
        if let modelHoldText { return modelHoldText }
        if isQueued { return EmptyTranscriptMessage.queuedText }
        return viewModel.statusText
    }
}
