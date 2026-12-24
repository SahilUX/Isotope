import IsotopeCore
import SwiftUI

/// PRD F87: a drive's own name inside Isotope, in both settings sheets.
struct DriveNameField: View {
    @Environment(AppStore.self) private var store
    let drive: ManagedDrive
    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(alignment: .top, spacing: Space.l) {
            Text("Name")
                .font(.meta)
                .foregroundStyle(Brand.muted)
                .frame(width: 120, alignment: .leading)
                .padding(.top, 8)
            VStack(alignment: .leading, spacing: Space.xs) {
                TextField(drive.volumeName, text: $draft)
                    .textFieldStyle(.brand)
                    .focused($isFocused)
                    .onSubmit(save)
                    .accessibilityLabel("Name in Isotope")
                HelpText("Only inside Isotope; the drive itself is not renamed. Empty uses the drive's own name.")
            }
        }
        .onAppear { draft = drive.customName ?? "" }
        .onChange(of: isFocused) { _, focused in if !focused { save() } }
        .onDisappear(perform: save)
    }

    private func save() {
        guard draft != drive.customName ?? "" else { return }
        store.setCustomName(draft, for: drive.id)
        draft = store.drive(id: drive.id)?.customName ?? ""
    }
}
