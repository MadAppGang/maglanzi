import Foundation

/// Formats the app's English text. Every string in the app is written in English at its call site.
public struct AppLocalizer: Sendable {
    public let locale = Locale(identifier: "en")

    public init() {}

    public func text(_ source: String) -> String { source }

    public func format(_ source: String, _ args: CVarArg...) -> String {
        format(source, arguments: args)
    }

    public func format(_ source: String, arguments: [CVarArg]) -> String {
        String(format: source, locale: locale, arguments: arguments)
    }

    public func diagnostic(_ raw: String) -> String { raw }
}
