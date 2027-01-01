import SwiftUI

/// Pause/Resume and Cancel for one running operation, shared by Activity, the
/// assignment's sheet and its row's context menu so they offer the same actions
/// in the same states (PRD F79). The container supplies layout and button style.
struct OperationActions: View {
    @Environment(AppStore.self) private var store
    let operation: UpdateOperationState

    var body: some View {
        if operation.canPause, !operation.isCancelling {
            Button(operation.isPaused ? "Resume" : "Pause") {
                if operation.isPaused {
                    store.resumeOperation(id: operation.id)
                } else {
                    store.pauseOperation(id: operation.id)
                }
            }
            .accessibilityLabel("\(operation.isPaused ? "Resume" : "Pause") \(operation.title)")
        }
        Button("Cancel") { store.cancelOperation(id: operation.id) }
            .disabled(operation.isCancelling || operation.isMakingRoom)
            .help(operation.isMakingRoom ? "The old ISO was deleted to make room, so this copy has to finish." : "")
            .accessibilityLabel("Cancel \(operation.title)")
    }
}
