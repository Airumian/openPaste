import SwiftUI

struct HistorySettingsView: View {
    let store: ClipStore
    @AppStorage(ClipStore.retentionKey) private var retention = ClipStore.defaultRetention
    @AppStorage(LinkPreview.preference) private var linkPreviews = false
    @Environment(\.controlActiveState) private var activeState
    @State private var diskUsage: String?
    @State private var confirmClear = false

    @State private var importing = false
    @State private var report: String?

    private let options = ClipStore.retentionOptions

    private var retentionSelection: Binding<Double> {
        Binding(get: { Double(retention) }, set: { retention = Int($0.rounded()) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Сохранять историю")
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, SettingsLayout.cardInset)
                .accessibilityAddTraits(.isHeader)

            SettingsCard {
                VStack(spacing: 4) {
                    // Keep the continuous slider's accent fill and round knob; round the stored value instead.
                    Slider(value: retentionSelection, in: 0...Double(options.count - 1)) {
                        Text("Сохранять историю")
                    }
                    .labelsHidden()
                    .accessibilityValue(options[min(max(retention, 0), options.count - 1)].title)

                    HStack(spacing: 0) {
                        ForEach(options.indices, id: \.self) { i in
                            if i > 0 { Spacer(minLength: 0) }
                            Circle().fill(.tertiary).frame(width: 3, height: 3)
                        }
                    }
                    .padding(.horizontal, 9)
                    .accessibilityHidden(true)

                    HStack(spacing: 0) {
                        ForEach(options.indices, id: \.self) { i in
                            if i > 0 { Spacer(minLength: 4) }
                            Text(options[i].title)
                        }
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)

                Divider()

                HStack(spacing: 12) {
                    Text("В истории: \(store.filtered("").count) · \(diskUsage ?? "…")")
                        .monospacedDigit()
                        .help("Оценка размера истории на диске с изображениями, миниатюрами и текстами. Пинборды не учитываются.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button {
                        confirmClear = true
                    } label: {
                        Text("Стереть историю…")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(
                                Color(nsColor: .quaternaryLabelColor),
                                in: .rect(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .confirmationDialog("Стереть всю историю?", isPresented: $confirmClear) {
                        Button("Стереть", role: .destructive, action: store.clear)
                        Button("Отмена", role: .cancel) {}
                    } message: {
                        Text(
                            "Закреплённые в пинбордах карточки останутся. Это действие нельзя отменить."
                        )
                    }
                }
                .padding(.vertical, 10)
                Divider()
                Toggle(isOn: $linkPreviews) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Загружать превью ссылок")
                        Text("При показе карточки OpenPaste обращается к сайту и загружает обложку. Только HTTPS.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
                .padding(.vertical, 10)
                Divider()
                HStack {
                    Button("Импортировать из Paste", action: importPaste)
                        .disabled(importing)
                    if importing { ProgressView().controlSize(.small) }
                    Spacer()
                    Text("С учётом срока хранения")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 10)
            }
        }
        .alert(
            "Импорт из Paste",
            isPresented: Binding(
                get: { report != nil }, set: { if !$0 { report = nil } }
            )
        ) {
            Button("Закрыть") { report = nil }
        } message: {
            Text(report ?? "")
        }
        .task(id: activeState == .inactive ? nil : store.storageRevision) {
            guard activeState != .inactive || diskUsage == nil else { return }
            do {
                let bytes = try await store.historyDiskUsage()
                try Task.checkCancellation()
                let size = bytes.formatted(
                    .byteCount(style: .file, spellsOutZero: false).locale(Locale(identifier: "ru_RU")))
                diskUsage = bytes == 0 ? size : "≈ " + size
            } catch {
                if !Task.isCancelled { diskUsage = "—" }
            }
        }
        .onChange(of: retention) { store.pruneExpired() }
    }

    private func importPaste() {
        importing = true
        Task { @MainActor in
            defer { importing = false }
            do {
                do {
                    report = try await store.importPaste()
                } catch PasteImport.Failure.denied {
                    guard let folder = try await PasteImport.confirmFolder() else { return }
                    let scoped = folder.startAccessingSecurityScopedResource()
                    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                    report = try await store.importPaste(from: folder)
                }
            } catch {
                report = error.localizedDescription
            }
        }
    }
}
