import SwiftUI

struct LinkCardPreview: View {
    let text: String
    @AppStorage(LinkPreview.preference) private var enabled = false
    @State private var preview: LinkPreview?

    var body: some View {
        GeometryReader { area in
            if enabled, let preview {
                VStack(alignment: .leading, spacing: 0) {
                    if let image = preview.image {
                        Image(decorative: image, scale: 2)
                            .resizable()
                            .scaledToFill()
                            .frame(
                                width: area.size.width,
                                height: coverHeight(preview, area.size.height)
                            )
                            .clipped()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if let title = preview.metadata.title {
                            Text(title)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(preview.image == nil ? 3 : 2)
                                .layoutPriority(1)
                        }
                        if let description = preview.metadata.description {
                            Text(description)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(preview.image == nil ? 5 : 2)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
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
        .task(id: enabled ? text : nil) {
            preview = nil
            guard enabled else { return }
            let result = await LinkPreviewLoader.shared.preview(for: text)
            guard !Task.isCancelled else { return }
            preview = result
        }
    }

    private func coverHeight(_ preview: LinkPreview, _ height: CGFloat) -> CGFloat {
        let title = preview.metadata.title != nil
        let description = preview.metadata.description != nil
        if title && description { return height * 0.47 }
        return title || description ? height * 0.64 : height - 8
    }
}
