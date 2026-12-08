import Foundation

/// The running app's version, read from the bundle's Info.plist (written by `build-app.sh`).
/// Under `swift build` / `swift test` there is no Info.plist, so `short` is nil.
struct AppVersion: Equatable {
    /// `CFBundleShortVersionString`, e.g. "0.3.1". Nil when missing or blank.
    let short: String?
    /// `CFBundleVersion`, e.g. "7". Nil when missing or blank.
    let build: String?

    static let current = AppVersion(infoDictionary: Bundle.main.infoDictionary)

    init(short: String?, build: String?) {
        self.short = Self.clean(short)
        self.build = Self.clean(build)
    }

    init(infoDictionary: [String: Any]?) {
        self.init(
            short: infoDictionary?["CFBundleShortVersionString"] as? String,
            build: infoDictionary?["CFBundleVersion"] as? String
        )
    }

    /// Popover footer text, e.g. "v0.3.1". Nil without a bundle version, so the footer shows nothing.
    var footerLabel: String? {
        short.map { "v\($0)" }
    }

    /// Tooltip, e.g. "Ponder 0.3.1 (build 7)".
    var tooltip: String? {
        guard let short else { return nil }
        guard let build else { return "Ponder \(short)" }
        return "Ponder \(short) (build \(build))"
    }

    /// Value for the Settings sidebar's Ponder line. "dev" for an unbundled build.
    var displayValue: String {
        short ?? "dev"
    }

    var accessibilityLabel: String {
        short.map { "Ponder version \($0)" } ?? "Ponder development build"
    }

    private static func clean(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Numeric comparison of dotted version strings ("0.3.10" > "0.3.9"). A leading "v" is ignored.
/// Anything else that isn't plain digits and dots (e.g. "0.3.1-beta") cannot be compared.
enum VersionNumber {
    /// Components of a version, or nil when it can't be parsed.
    static func components(_ version: String) -> [Int]? {
        var text = Substring(version.trimmingCharacters(in: .whitespacesAndNewlines))
        if text.first == "v" || text.first == "V" { text = text.dropFirst() }
        guard !text.isEmpty else { return nil }
        var result: [Int] = []
        for part in text.split(separator: ".", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part) else {
                return nil
            }
            result.append(n)
        }
        return result
    }

    /// Orders two versions, padding the shorter with zeros ("0.3" == "0.3.0").
    /// Nil when either side can't be parsed.
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let a = components(lhs), let b = components(rhs) else { return nil }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x < y { return .orderedAscending }
            if x > y { return .orderedDescending }
        }
        return .orderedSame
    }

    /// True only when both parse and the server is strictly older than the app.
    static func isServer(_ server: String, olderThan app: String?) -> Bool {
        guard let app else { return false }
        return compare(server, app) == .orderedAscending
    }
}
