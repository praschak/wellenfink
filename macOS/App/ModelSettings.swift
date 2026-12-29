import SwiftUI

struct ModelOptions: View {
    static let manage = "manage-models"
    @EnvironmentObject private var store: StationStore

    var body: some View {
        ForEach(store.models.installed) { model in
            Text(model.name).tag(model.id)
        }
        Divider()
        Text(L10n.settings("Manage Models…")).tag(Self.manage)
    }
}

struct ModelSheet: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n.settings("Models")).font(.title2.bold()).padding([.horizontal, .top], 20)
            Form { ModelSettings() }.formStyle(.grouped).scrollBounceBehavior(.basedOnSize)
            HStack {
                Spacer()
                Button(L10n.common("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding([.horizontal, .bottom], 20)
        }
        .frame(width: 490, height: 328)
    }
}

struct ModelSettings: View {
    @EnvironmentObject private var store: StationStore
    @State private var removing: RestorationModel?
    @State private var failedRemoval = false

    var body: some View {
        Section {
            ForEach(ModelCatalog.all) { model in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.name).fontWeight(.medium)
                        Text(verbatim: "\(model.byteCount.formatted(.byteCount(style: .file))) · \(model.license)")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    controls(model)
                }
                .padding(.vertical, 4)
            }
        } footer: {
            Text(L10n.settings("Downloads come from GitHub. Once installed, models work offline."))
        }
        .alert(L10n.settings("Remove %@?", removing?.name ?? ""), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { model in
            Button(L10n.common("Cancel"), role: .cancel) {}
            Button(L10n.settings("Remove"), role: .destructive) {
                do { try store.removeModel(model) } catch { failedRemoval = true }
            }.accessibilityIdentifier("confirmRemoval")
        } message: { _ in
            Text(L10n.settings("Affected stations will use MPASCNet until you reinstall the model. The default and file selections will switch to MPASCNet if needed."))
        }
        .alert(L10n.settings("Couldn’t remove the model."), isPresented: $failedRemoval) { Button(L10n.common("OK")) {} }
    }

    @ViewBuilder private func controls(_ model: RestorationModel) -> some View {
        let status = store.models.status(model)
        switch status {
        case .available, .failed:
            if status == .failed {
                Text(L10n.settings("Download failed")).foregroundStyle(.secondary).font(.callout)
            }
            Button(L10n.settings(status == .failed ? "Retry" : "Download"), systemImage: "arrow.down.circle") {
                store.models.download(model)
            }
            .accessibilityIdentifier("download-" + model.id)
        case .downloading(let value):
            ProgressView(value: value).progressViewStyle(.linear).frame(width: 108)
                .accessibilityLabel(L10n.settings("Downloading %@", model.name))
            Button(L10n.common("Cancel")) { store.models.cancel(model) }
                .accessibilityIdentifier("cancel-" + model.id)
        case .verifying:
            ProgressView().controlSize(.small)
            Text(L10n.settings("Verifying…")).foregroundStyle(.secondary)
        case .installed:
            if model.downloadURL == nil {
                Text(L10n.settings("Included")).foregroundStyle(.secondary)
            } else if store.modelBusy(model) {
                Text(L10n.settings("In use")).foregroundStyle(.secondary)
            } else {
                Text(L10n.settings("Installed")).foregroundStyle(.secondary)
                Button(L10n.settings("Remove…")) { removing = model }
                    .accessibilityIdentifier("remove-" + model.id)
            }
        }
    }
}
