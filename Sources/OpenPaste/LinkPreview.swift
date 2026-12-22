import Foundation
import ImageIO
import LinkPresentation
import UniformTypeIdentifiers

struct LinkPreview {
    let title: String?
    let image: CGImage?

    init?(_ metadata: LPLinkMetadata) async {
        let text = metadata.title?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        title = text.isEmpty ? nil : String(text.prefix(200))
        image = await Self.thumbnail(from: metadata.imageProvider)
        guard title != nil || image != nil else { return nil }
    }

    private static func thumbnail(from provider: NSItemProvider?) async -> CGImage? {
        guard let provider, let type = provider.registeredTypeIdentifiers.first(where: {
            UTType($0)?.conforms(to: .image) == true
        }) else { return nil }
        let data: Data? = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                continuation.resume(returning: data)
            }
        }
        guard !Task.isCancelled, let data, data.count <= 4_000_000,
            let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: ClipStore.thumbnailPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

actor LinkPreviewLoader {
    static let shared = LinkPreviewLoader()

    private struct Entry {
        let preview: LinkPreview?
        let expires: Date
    }

    private var cache = [URL: Entry]()

    func preview(for text: String) async -> LinkPreview? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            Self.allowed(url)
        else { return nil }
        if let entry = cache[url], entry.expires > Date() { return entry.preview }
        // Avoid visiting cards that only fly past during scrolling.
        do { try await Task.sleep(for: .milliseconds(200)) } catch { return nil }
        let result = await fetch(url)
        guard !Task.isCancelled else { return nil }
        if cache.count >= 80, let oldest = cache.min(by: { $0.value.expires < $1.value.expires }) {
            cache.removeValue(forKey: oldest.key)
        }
        cache[url] = Entry(
            preview: result, expires: Date().addingTimeInterval(result == nil ? 300 : 3600))
        return result
    }

    private func fetch(_ url: URL) async -> LinkPreview? {
        guard let host = url.host, await Self.publicHost(host), !Task.isCancelled else { return nil }
        let provider = LPMetadataProvider()
        provider.timeout = 10
        let metadata = await withTaskCancellationHandler {
            try? await provider.startFetchingMetadata(for: url)
        } onCancel: {
            provider.cancel()
        }
        guard !Task.isCancelled, let metadata else { return nil }
        return await LinkPreview(metadata)
    }

    static func allowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
            url.port == nil || url.port == 443,
            let host = url.host?.lowercased(), let suffix = host.split(separator: ".").last,
            host.contains("."), !host.hasSuffix("."), suffix.allSatisfy(\.isLetter),
            !["localhost", "local", "lan", "internal", "home", "arpa"].contains(String(suffix))
        else { return false }
        let sensitive = [
            "token", "secret", "password", "signature", "api_key", "apikey", "code", "auth", "key",
        ]
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return !query.contains { item in sensitive.contains { item.name.lowercased().contains($0) }
        }
    }

    // Check the initial destination. LinkPresentation handles redirects and subresources.
    private static func publicHost(_ host: String) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var info: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, nil, &info) == 0, let head = info else {
                    continuation.resume(returning: false)
                    return
                }
                defer { freeaddrinfo(head) }
                var current = info
                while let entry = current?.pointee {
                    let address = UnsafeRawPointer(entry.ai_addr)!
                    if entry.ai_family == AF_INET {
                        let ip = address.load(as: sockaddr_in.self).sin_addr.s_addr.bigEndian
                        if !publicIPv4(ip) {
                            continuation.resume(returning: false)
                            return
                        }
                    } else if entry.ai_family == AF_INET6 {
                        let ip = address.load(as: sockaddr_in6.self).sin6_addr
                        if ip.__u6_addr.__u6_addr8.0 & 0xe0 != 0x20 {
                            continuation.resume(returning: false)
                            return
                        }
                    } else {
                        continuation.resume(returning: false)
                        return
                    }
                    current = entry.ai_next
                }
                continuation.resume(returning: true)
            }
        }
    }

    static func publicIPv4(_ ip: UInt32) -> Bool {
        switch (ip >> 24, (ip >> 16) & 255) {
        case (0, _), (10, _), (127, _), (169, 254), (172, 16...31), (192, 168),
            (100, 64...127), (198, 18...19), (224..., _):
            return false
        default: return true
        }
    }
}
