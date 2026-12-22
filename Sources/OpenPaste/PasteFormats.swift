import AppKit
import libxml2

extension PasteImport {
    // Parse locally. Never render clipboard HTML in a web view or fetch linked resources.
    static func htmlText(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= 16 * 1024 * 1024 else { return nil }
        let options =
            HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue
            | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_RECOVER.rawValue
        let encoding = String(data: data, encoding: .utf8) == nil ? nil : "UTF-8"
        let doc = data.withUnsafeBytes { bytes in
            htmlReadMemory(
                bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                Int32(bytes.count), nil, encoding, Int32(options))
        }
        guard let doc else { return nil }
        defer { xmlFreeDoc(doc) }
        let blocks: Set<String> = [
            "p", "div", "li", "tr", "h1", "h2", "h3", "h4", "h5", "h6",
            "blockquote", "pre", "section", "article", "ul", "ol",
        ]
        let ignored: Set<String> = ["head", "script", "style", "template", "noscript"]
        var result = ""
        func lineBreak() {
            if !result.isEmpty && !result.hasSuffix("\n") { result.append("\n") }
        }
        func visit(_ first: xmlNodePtr?, pre: Bool = false) {
            var next = first
            while let node = next?.pointee {
                next = node.next
                if node.type == XML_TEXT_NODE, let content = node.content {
                    let text = String(cString: content)
                    if pre {
                        result += text
                    } else {
                        for char in text {
                            if char.isWhitespace {
                                if result.last?.isWhitespace == false { result.append(" ") }
                            } else {
                                result.append(char)
                            }
                        }
                    }
                } else if node.type == XML_ELEMENT_NODE {
                    let name = String(cString: node.name).lowercased()
                    guard !ignored.contains(name) else { continue }
                    if name == "br" {
                        result.append("\n")
                        continue
                    }
                    if blocks.contains(name) { lineBreak() }
                    visit(node.children, pre: pre || name == "pre")
                    if blocks.contains(name) { lineBreak() }
                    if name == "td" || name == "th" { result.append("\t") }
                }
            }
        }
        visit(xmlDocGetRootElement(doc))
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// Read only rectangle geometry and colors. Do not instantiate private AnnotationKit classes.
final class PasteRectangle: NSObject, NSSecureCoding {
    static var supportsSecureCoding: Bool { true }
    let width: CGFloat
    let height: CGFloat
    let strokeWidth: CGFloat
    let stroke: CGColor
    let fill: CGColor

    required init?(coder: NSCoder) {
        guard
            let rect = coder.decodeObject(
                of: [NSDictionary.self, NSString.self, NSNumber.self],
                forKey: "rectangle") as? [String: NSNumber],
            let w = rect["Width"]?.doubleValue, let h = rect["Height"]?.doubleValue,
            (1...8192).contains(w), (1...8192).contains(h),
            coder.decodeDouble(forKey: "rotationAngle") == 0,
            !coder.decodeBool(forKey: "dashed"), !coder.decodeBool(forKey: "hasShadow"),
            coder.decodeDouble(forKey: "cornerRadius") == 0,
            !coder.containsValue(forKey: "attributedText"),
            let border = Self.color(coder, "strokeColorString"),
            let inside = Self.color(coder, "fillColorString")
        else { return nil }
        width = w
        height = h
        strokeWidth = coder.decodeDouble(forKey: "strokeWidth")
        guard (0...512).contains(strokeWidth) else { return nil }
        stroke = border
        fill = inside
    }

    func encode(with coder: NSCoder) { coder.failWithError(CocoaError(.coderInvalidValue)) }

    private static func color(_ coder: NSCoder, _ key: String) -> CGColor? {
        guard let value = coder.decodeObject(of: NSString.self, forKey: key) as? String else {
            return nil
        }
        let fields = value.split(separator: " ")
        guard let space = fields.firstIndex(where: { $0.hasPrefix("kCGColorSpace") }) else {
            return nil
        }
        let values = fields.prefix(space).compactMap { Double($0) }
        guard values.count == space, values.allSatisfy({ (0...1).contains($0) }) else { return nil }
        if space == 2, fields[space].contains("Gray") {
            return CGColor(gray: values[0], alpha: values[1])
        }
        guard space == 4, fields[space] == "kCGColorSpaceSRGB" else { return nil }
        return CGColor(srgbRed: values[0], green: values[1], blue: values[2], alpha: values[3])
    }

    static func png(_ data: Data) -> Data? {
        guard data.count <= 4 * 1024 * 1024,
            let decoder = try? NSKeyedUnarchiver(forReadingFrom: data)
        else { return nil }
        decoder.requiresSecureCoding = true
        decoder.decodingFailurePolicy = .setErrorAndReturn
        decoder.setClass(PasteRectangle.self, forClassName: "AKRectAnnotation")
        defer { decoder.finishDecoding() }
        guard
            let shape = decoder.decodeObject(
                of: PasteRectangle.self,
                forKey: NSKeyedArchiveRootObjectKey), decoder.error == nil
        else { return nil }
        let w = Int(ceil(shape.width + shape.strokeWidth))
        let h = Int(ceil(shape.height + shape.strokeWidth))
        guard w * h <= 16_000_000,
            let context = CGContext(
                data: nil, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let inset = shape.strokeWidth / 2
        let rect = CGRect(x: inset, y: inset, width: shape.width, height: shape.height)
        context.setFillColor(shape.fill)
        context.fill(rect)
        if shape.strokeWidth > 0 {
            context.setStrokeColor(shape.stroke)
            context.stroke(rect, width: shape.strokeWidth)
        }
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
