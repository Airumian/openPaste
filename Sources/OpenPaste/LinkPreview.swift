import Foundation
import ImageIO

struct LinkMetadata {
    let title: String?
    let description: String?
    let imageURL: URL?

    static func parse(_ html: Data, base: URL) -> LinkMetadata? {
        // Parse inert HTML. Never run scripts or load resources through the document.
        let source = String(decoding: html, as: UTF8.self)
        guard !source.localizedCaseInsensitiveContains("<!ENTITY"),
            let document = try? XMLDocument(
                xmlString: source,
                options: [
                    .documentTidyHTML, .nodeLoadExternalEntitiesNever,
                ]),
            let tags = try? document.nodes(forXPath: "//head/meta") as? [XMLElement]
        else { return nil }

        var values = [String: String]()
        for tag in tags {
            guard
                let name = (tag.attribute(forName: "property") ?? tag.attribute(forName: "name"))?
                    .stringValue?.lowercased(),
                let content = tag.attribute(forName: "content")?.stringValue?.trimmingCharacters(
                    in: .whitespacesAndNewlines),
                !content.isEmpty, values[name] == nil
            else { continue }
            values[name] = content
        }
        let fallback = try? document.nodes(forXPath: "//head/title").first?.stringValue
        func clean(_ value: String?, limit: Int) -> String? {
            guard let value else { return nil }
            let text = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return text.isEmpty ? nil : String(text.prefix(limit))
        }
        let title = clean(values["og:title"] ?? values["twitter:title"] ?? fallback, limit: 200)
        let description = clean(
            values["og:description"] ?? values["twitter:description"] ?? values["description"],
            limit: 400)
        let image =
            values["og:image:secure_url"] ?? values["og:image"] ?? values["og:image:url"]
            ?? values["twitter:image"]
        let imageURL = image.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
        guard title != nil || description != nil || imageURL != nil else { return nil }
        return LinkMetadata(title: title, description: description, imageURL: imageURL)
    }
}

struct LinkPreview {
    static let preference = "loadLinkPreviews"
    let metadata: LinkMetadata
    let image: CGImage?
}

actor LinkPreviewLoader {
    static let shared = LinkPreviewLoader()

    private struct Entry {
        let preview: LinkPreview?
        let expires: Date
    }

    private var cache = [URL: Entry]()
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 10
        config.httpMaximumConnectionsPerHost = 2
        session = URLSession(configuration: config)
    }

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
        guard let (html, finalURL) = try? await download(url, image: false),
            let metadata = LinkMetadata.parse(html, base: finalURL)
        else { return nil }
        var image: CGImage?
        if let cover = metadata.imageURL,
            let (data, _) = try? await download(cover, image: true),
            let source = CGImageSourceCreateWithData(data as CFData, nil)
        {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: ClipStore.thumbnailPixels,
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        guard image != nil || metadata.title != nil || metadata.description != nil else {
            return nil
        }
        return LinkPreview(metadata: metadata, image: image)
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

    // Check resolved addresses as well as hostnames before contacting a page or its CDN.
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

    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private func download(_ initial: URL, image: Bool) async throws -> (Data, URL) {
        var url = initial
        for _ in 0...3 {
            try Task.checkCancellation()
            guard Self.allowed(url), let host = url.host, await Self.publicHost(host)
            else { throw URLError(.badURL) }
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(
                for: URLRequest(url: url), delegate: RedirectPolicy())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            if (300...399).contains(http.statusCode),
                let location = http.value(forHTTPHeaderField: "Location"),
                let next = URL(string: location, relativeTo: url)?.absoluteURL
            {
                url = next
                continue
            }
            guard http.statusCode == 200, let mime = response.mimeType,
                image
                    ? mime.hasPrefix("image/")
                    : ["text/html", "application/xhtml+xml"].contains(mime)
            else { throw URLError(.badServerResponse) }
            let limit = image ? 4_000_000 : 262_144
            if image && response.expectedContentLength > limit {
                throw URLError(.dataLengthExceedsMaximum)
            }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count.isMultiple(of: 4096) {
                    try Task.checkCancellation()
                    if !image
                        && data.range(
                            of: Data("</head>".utf8), in: max(0, data.count - 4102)..<data.count)
                            != nil
                    {
                        break
                    }
                }
                if data.count >= limit {
                    if image { throw URLError(.dataLengthExceedsMaximum) }
                    break
                }
            }
            return (data, url)
        }
        throw URLError(.httpTooManyRedirects)
    }
}
