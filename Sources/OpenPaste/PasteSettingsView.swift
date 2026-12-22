import SwiftUI

struct PasteSettingsView: View {
    @AppStorage(PasteMode.preference) private var mode: PasteMode = .activeApplication
    @AppStorage(PasteMode.plainTextKey) private var plainText = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Вставка")
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, SettingsLayout.cardInset)
                .accessibilityAddTraits(.isHeader)

            SettingsCard {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        option(.activeApplication, "В активное приложение",
                               "Вставлять выбранные элементы сразу в приложение, в котором вы работаете.")
                        option(.clipboard, "В буфер обмена",
                               "Копировать выбранные элементы в буфер обмена, чтобы вставить их позже вручную.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    PasteIllustration(mode: mode)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 10)
                Divider()
                Toggle("Всегда вставлять без форматирования", isOn: $plainText)
                    .toggleStyle(.checkbox)
                    .padding(.vertical, 10)
            }
        }
    }

    private func option(_ value: PasteMode, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            PasteRadio(title: title, detail: detail, value: value, selection: $mode)
                .fixedSize()
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 21)
                .accessibilityHidden(true)
        }
        .contentShape(.rect)
        .onTapGesture { mode = value }
    }
}

private struct PasteRadio: NSViewRepresentable {
    let title: String
    let detail: String
    let value: PasteMode
    @Binding var selection: PasteMode

    func makeCoordinator() -> Coordinator { Coordinator { selection = value } }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(radioButtonWithTitle: title, target: context.coordinator,
                              action: #selector(Coordinator.choose))
        button.setAccessibilityHelp(detail)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.state = selection == value ? .on : .off
    }

    final class Coordinator: NSObject {
        let select: () -> Void
        init(select: @escaping () -> Void) { self.select = select }
        @objc func choose() { select() }
    }
}
