import Foundation

/// The UI-test switches of this launch (`-TR… <value>` arguments), read from the **launch-argument
/// domain only** (B1-A review item 9). `UserDefaults.standard` would also answer from the app's
/// persistent preferences, so a stale `TRPreferencesSuite` (or any other switch) written there could
/// arm the UI-test guard or a test-only behaviour in a normal launch; arguments exist only for the
/// launch that was given them.
struct LaunchArguments {
    private let values: [String: Any]

    init(_ values: [String: Any]) {
        self.values = values
    }

    /// Tests: the values a given defaults object answers (its whole search list).
    init(defaults: UserDefaults) {
        self.init(defaults.dictionaryRepresentation())
    }

    /// This process's launch arguments.
    static var current: LaunchArguments {
        LaunchArguments(UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain))
    }

    /// `defaults` when a caller (a test) gives one, else this launch's arguments.
    static func of(_ defaults: UserDefaults?) -> LaunchArguments {
        defaults.map(LaunchArguments.init(defaults:)) ?? .current
    }

    func object(forKey key: String) -> Any? { values[key] }

    func string(forKey key: String) -> String? {
        switch values[key] {
        case let text as String: text
        case let number as NSNumber: number.stringValue
        default: nil
        }
    }

    /// `YES`/`true`/`1` (as `UserDefaults.bool(forKey:)` reads them); false when absent.
    func bool(forKey key: String) -> Bool {
        switch values[key] {
        case let text as String: (text as NSString).boolValue
        case let number as NSNumber: number.boolValue
        default: false
        }
    }

    /// 0 when absent or not a number (as `UserDefaults.double(forKey:)`).
    func double(forKey key: String) -> Double {
        switch values[key] {
        case let text as String: (text as NSString).doubleValue
        case let number as NSNumber: number.doubleValue
        default: 0
        }
    }

    /// 0 when absent or not a number (as `UserDefaults.integer(forKey:)`).
    func integer(forKey key: String) -> Int {
        switch values[key] {
        case let text as String: (text as NSString).integerValue
        case let number as NSNumber: number.intValue
        default: 0
        }
    }
}
