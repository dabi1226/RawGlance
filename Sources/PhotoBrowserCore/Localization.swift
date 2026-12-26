import Foundation

/// The source text is also the fallback for standalone tools without a resource bundle.
public func L(_ key: String, _ arguments: String...) -> String {
    #if SWIFT_PACKAGE
    let bundle = Bundle.module
    #else
    let bundle = Bundle.main
    #endif
    let format = bundle.localizedString(forKey: key, value: key, table: nil)
    return arguments.isEmpty ? format : String(format: format, arguments: arguments)
}
