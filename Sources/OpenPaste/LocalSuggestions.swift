import AppKit
import Vision

enum LocalSuggestions {
    static func appKind(_ bundle: String?) -> String {
        let id = (bundle ?? "").lowercased()
        if [
            "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
            "dev.warp.warp-stable", "org.alacritty",
        ].contains(id) {
            return "terminal"
        }
        if id.hasPrefix("com.jetbrains.")
            || [
                "com.microsoft.vscode", "com.apple.dt.xcode",
                "com.todesktop.230313mzl4w4u92", "dev.zed.zed", "com.sublimetext.4",
            ].contains(id)
        {
            return "code"
        }
        if [
            "ru.keepcoder.telegram", "org.telegram.desktop", "com.tdesktop.telegram",
            "com.apple.mobilesms", "com.tinyspeck.slackmacgap", "net.whatsapp.whatsapp",
            "com.hnc.discord", "com.openai.chat", "com.openai.codex", "com.apple.mail",
            "com.microsoft.teams2", "com.anthropic.claudefordesktop",
        ].contains(id) {
            return "message"
        }
        if ["com.figma.desktop", "com.adobe.photoshop", "com.apple.preview"].contains(id) {
            return "image"
        }
        if id == "com.apple.finder" { return "file" }
        return "document"
    }

    static func protected(_ hint: String) -> Bool {
        hint.range(
            of:
                #"парол|код подтверждения|одноразов|секретн|номер карты|password|passcode|one.time code|verification code|card number|\b(otp|cvv|cvc|pin)\b"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let labels: [(String, [String])] = [
        (
            "email",
            [
                "email", "e-mail", "электронн", "эл. почт", "почта", "адрес почты", "получатель",
                "recipient",
            ]
        ),
        ("phone", ["телефон", "мобильн", "phone", "mobile number"]),
        (
            "url",
            [
                "url", "ссылк", "адрес сайта", "веб-адрес", "адресная строка", "website",
                "web address", "search or enter", "omnibox",
            ]
        ),
        ("color", ["цвет", "hex color", "colour", "color"]),
        ("file", ["выберите файл", "путь к файлу", "file path", "choose file"]),
        ("image", ["изображени", "фотограф", "upload image", "paste image"]),
        ("message", ["сообщени", "комментар", "message", "send a reply", "comment"]),
        ("terminal", ["командная строка", "shell command"]),
    ]

    static func fieldKind(_ hint: String) -> String? {
        let hint = hint.lowercased()
        return labels.first { $0.1.contains(where: hint.contains) }?.0
    }

    static func classify(app: String?, hint: String, lines: [String]) -> SuggestionContext {
        let fallback = appKind(app)
        let explicit = fieldKind(hint)
        if protected(hint) || (explicit == nil && lines.first.map(protected) == true) {
            return SuggestionContext(kind: "unknown", topic: "", app: app)
        }
        let inferred =
            ["terminal", "code"].contains(fallback)
            ? nil : lines.prefix(3).compactMap(fieldKind).first
        let kind = explicit ?? inferred ?? fallback
        let topic = lines.prefix(6).flatMap { line -> [Substring] in
            line.lowercased().split { !$0.isLetter }.filter { $0.count >= 4 }
        }.prefix(5).joined(separator: " ")
        return SuggestionContext(kind: kind, topic: topic, app: app)
    }

    // AX and SCWindow use global points starting at the top left. Vision uses a bottom-left origin.
    static func region(field: CGRect?, window: CGRect) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let field, !field.isEmpty, field.intersects(window) else { return full }
        let r = field.insetBy(dx: -150, dy: -54).intersection(window)
        return CGRect(
            x: (r.minX - window.minX) / window.width,
            y: (window.maxY - r.maxY) / window.height,
            width: r.width / window.width, height: r.height / window.height
        ).intersection(full)
    }

    // A cold Vision request can spend seconds preparing the system recognizer.
    // The panel must not wait for a synchronous Vision call to finish after cancellation.
    static func withinBudget(
        _ budget: Duration = .seconds(1),
        recognize: @escaping @Sendable () async throws -> [String]
    ) async -> [String] {
        let (results, continuation) = AsyncStream<[String]>.makeStream(
            bufferingPolicy: .bufferingOldest(1))
        let worker = Task {
            let lines = (try? await recognize()) ?? []
            continuation.yield(lines)
            continuation.finish()
        }
        let deadline = Task {
            try await Task.sleep(for: budget)
            continuation.finish()
        }
        defer {
            deadline.cancel()
            worker.cancel()
        }
        for await lines in results { return lines }
        return []
    }

    static func recognize(_ image: CGImage, region: CGRect) async throws -> [String] {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ru-RU", "en-US"]
        request.usesLanguageCorrection = true
        request.regionOfInterest = region
        let handler = VNImageRequestHandler(cgImage: image)
        try await withTaskCancellationHandler {
            try handler.perform([request])
        } onCancel: {
            request.cancel()
        }
        try Task.checkCancellation()
        return (request.results ?? []).sorted {
            abs($0.boundingBox.midY - region.midY) < abs($1.boundingBox.midY - region.midY)
        }.prefix(8).compactMap { observation in
            guard let text = observation.topCandidates(1).first, text.confidence >= 0.3 else {
                return nil
            }
            return text.string
        }
    }
}
