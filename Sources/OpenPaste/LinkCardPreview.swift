import SwiftUI

struct LinkCardPreview: View {
    let text: String
    @State private var preview: LinkPreview?

    var body: some View {
        GeometryReader { area in
            if let preview {
                VStack(alignment: .leading, spacing: 0) {
                    if let image = preview.image {
                        Image(decorative: image, scale: 2)
                            .resizable()
                            .scaledToFill()
                            .frame(
                                width: area.size.width,
                                height: area.size.height - (preview.title == nil ? 8 : 30)
                            )
                            .clipped()
                    }
                    if let title = preview.title {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(preview.image == nil ? 4 : 1)
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                    }
                }
                .frame(width: area.size.width, height: area.size.height, alignment: .topLeading)
                .clipped()
            } else {
                Image(systemName: "safari")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: text) {
            preview = nil
            let result = await LinkPreviewLoader.shared.preview(for: text)
            guard !Task.isCancelled else { return }
            preview = result
        }
    }
}
