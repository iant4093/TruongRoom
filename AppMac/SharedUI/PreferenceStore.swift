import Foundation

/// The small key-value surface the app's UI preferences use. `UserDefaults` provides it in
/// the app; integration tests pass ``InMemoryPreferenceStore`` so they never write
/// preference files into the app container.
protocol PreferenceStore: AnyObject {
    func object(forKey key: String) -> Any?
    /// UserDefaults semantics: also reads "YES"/"NO" strings from argument-domain values.
    func bool(forKey key: String) -> Bool
    func string(forKey key: String) -> String?
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

extension UserDefaults: PreferenceStore {}

/// A process-local, non-persistent ``PreferenceStore`` for tests.
final class InMemoryPreferenceStore: PreferenceStore {
    private var values: [String: Any] = [:]

    func object(forKey key: String) -> Any? { values[key] }
    func bool(forKey key: String) -> Bool {
        switch values[key] {
        case let value as Bool: value
        case let value as String: ["yes", "true", "1"].contains(value.lowercased())
        default: false
        }
    }
    func string(forKey key: String) -> String? { values[key] as? String }
    func data(forKey key: String) -> Data? { values[key] as? Data }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
    func removeObject(forKey key: String) { values[key] = nil }
}
