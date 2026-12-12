import Foundation
import Observation
import SwiftUI

/// Each key is observed independently across the main scene and detached Tune window.
@MainActor
final class AppearancePreferences {
    static let shared = AppearancePreferences(defaults: .standard)

    @MainActor @Observable final class Entry {
        var value: Any?
        init(_ value: Any?) { self.value = value }
        func update(_ next: Any?) {
            guard !(value == nil && next == nil), (value as? NSObject)?.isEqual(next) != true else { return }
            value = next
        }
    }

    private let defaults: UserDefaults
    private var entries: [String: Entry] = [:]
    private var observer: NSObjectProtocol?
    private var reloadPending = false

    init(defaults: UserDefaults) {
        self.defaults = defaults
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification,
            object: defaults, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.scheduleReload() }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    private func scheduleReload() {
        guard !reloadPending else { return }
        reloadPending = true
        Task { @MainActor [weak self] in
            self?.reloadPending = false
            self?.invalidate()
        }
    }

    func value<Value>(for key: String, fallback: Value) -> Value {
        if let entry = entries[key] { return entry.value as? Value ?? fallback }
        let entry = Entry(defaults.object(forKey: key))
        entries[key] = entry
        return entry.value as? Value ?? fallback
    }

    func invalidate() {
        for (key, entry) in entries { entry.update(defaults.object(forKey: key)) }
    }

    func resetToDefaults() {
        for (key, value) in GlassAppearanceDefaults.effective { defaults.set(value, forKey: key) }
        invalidate()
    }

    func set<Value>(_ value: Value, for key: String) {
        defaults.set(value, forKey: key)
        entries[key]?.update(defaults.object(forKey: key))
    }
}

@MainActor @propertyWrapper
struct AppearanceStorage<Value> {
    private let key: String
    private let fallback: Value
    init(wrappedValue: Value, _ key: String) {
        self.key = key
        self.fallback = wrappedValue
    }
    var wrappedValue: Value {
        get { AppearancePreferences.shared.value(for: key, fallback: fallback) }
        nonmutating set { AppearancePreferences.shared.set(newValue, for: key) }
    }
    var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}
