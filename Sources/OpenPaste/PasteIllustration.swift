import SwiftUI

struct PasteIllustration: View {
    let mode: PasteMode

    var body: some View {
        ZStack {
            LinearGradient(colors: [.orange, Color(red: 0.82, green: 0.25, blue: 0)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Ellipse().fill(.yellow.opacity(0.25))
                .frame(width: 126, height: 22).rotationEffect(.degrees(-40))
            if mode == .activeApplication {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 1) {
                        ForEach(0..<3) { _ in Circle().frame(width: 2, height: 2) }
                    }
                    ForEach(0..<3) { i in
                        Capsule().frame(width: i == 2 ? 22 : 32, height: 1)
                    }
                    Spacer()
                }
                .foregroundStyle(.black.opacity(0.8))
                .padding(4)
                .frame(width: 40, height: 38)
                .background(.black.opacity(0.56), in: .rect(cornerRadius: 3))
                .offset(y: -5)
            } else {
                Image(systemName: "clipboard.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.black.opacity(0.64))
                    .offset(y: -9)
            }
            HStack(spacing: 2) {
                ForEach(0..<5) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(.white.opacity(i == 0 ? 1 : 0.22))
                        .frame(width: 14, height: 14)
                        .offset(x: i == 0 && mode == .activeApplication ? -2 : 0,
                                y: i == 0 && mode == .activeApplication ? -7 : 0)
                }
            }
            .padding(4)
            .background(.black.opacity(0.35), in: .rect(cornerRadius: 6))
            .offset(y: 17)
            if mode == .activeApplication {
                Image(systemName: "arrow.turn.right.up")
                    .font(.system(size: 14, weight: .medium))
                    .rotationEffect(.degrees(40))
                    .foregroundStyle(.white)
                    .offset(x: -28, y: -3)
            }
        }
        .frame(width: 96, height: 64)
        .clipShape(.rect(cornerRadius: 9))
    }
}
