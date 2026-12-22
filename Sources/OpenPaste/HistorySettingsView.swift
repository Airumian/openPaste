import SwiftUI

struct HistorySettingsView: View {
    let store: ClipStore
    @AppStorage(ClipStore.retentionKey) private var retention = ClipStore.defaultRetention
    @AppStorage(LinkPreview.preference) private var linkPreviews = false
    @Environment(\.controlActiveState) private var activeState
    @State private var diskUsage: String?
    @State private var confirmClear = false
    @State private var pendingRetention: ClipStore.RetentionChange?

    @State private var importing = false
    @State private var report: String?

    private let options = ClipStore.retentionOptions

    private var retentionSelection: Binding<Int> {
        Binding(
            get: { pendingRetention?.index ?? retention },
            set: { index in
                guard index != retention else { return }
                pendingRetention = store.changeRetention(to: index)
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Сохранять историю")
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, SettingsLayout.cardInset)
                .accessibilityAddTraits(.isHeader)

            SettingsCard {
                VStack(spacing: 4) {
                    RetentionSlider(selection: retentionSelection, titles: options.map(\.title))
                        .alert(
                            "Удалить \(Format.items(pendingRetention?.expiredIDs.count ?? 0)) из истории?",
                            isPresented: Binding(
                                get: { pendingRetention != nil },
                                set: { if !$0 { pendingRetention = nil } }
                            ),
                            presenting: pendingRetention
                        ) { change in
                            Button("Удалить", role: .destructive) {
                                if let updated = store.changeRetention(to: change.index, confirmed: change) {
                                    // Present the revised count after the current alert has closed.
                                    DispatchQueue.main.async { pendingRetention = updated }
                                }
                            }
                            Button("Отмена", role: .cancel) {}
                        } message: { change in
                            Text("Новый срок хранения — «\(options[change.index].title)». Закреплённые карточки останутся. Отменить удаление нельзя.")
                        }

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
                    Text("У вас \(Format.items(store.filtered("").count)) (\(diskUsage ?? "…"))")
                        .monospacedDigit()
                        .help("Оценка размера истории на диске с изображениями, миниатюрами и текстами. Пинборды не учитываются.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Стереть историю…") { confirmClear = true }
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
