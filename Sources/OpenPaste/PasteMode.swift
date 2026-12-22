import Foundation

enum PasteMode: String {
    case activeApplication, clipboard

    static let preference = "pasteMode"
    static let plainTextKey = "pasteWithoutFormatting"

    static func current(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preference).flatMap(Self.init(rawValue:)) ?? .activeApplication
    }
}
