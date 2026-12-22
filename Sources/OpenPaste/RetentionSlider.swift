import SwiftUI

struct RetentionSlider: View {
    @Binding var selection: Int
    let titles: [String]
    @State private var draft: Int?

    private var index: Int { min(max(draft ?? selection, 0), titles.count - 1) }

    private var value: Binding<Double> {
        Binding(get: { Double(index) }, set: { newValue in
            let next = Int(newValue.rounded())
            if draft != nil { draft = next } else { selection = next }
        })
    }

    var body: some View {
        Slider(value: value, in: 0...Double(titles.count - 1), step: 1) {
            Text("Сохранять историю")
        } onEditingChanged: { editing in
            // Only propose the final stop when dragging across several retention options.
            if editing {
                draft = index
            } else if let final = draft {
                draft = nil
                selection = final
            }
        }
        .labelsHidden()
        .accessibilityValue(titles[index])
    }
}
