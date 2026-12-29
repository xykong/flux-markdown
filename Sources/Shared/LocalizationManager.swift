import Foundation

/// Runtime-switchable localization for `NSLocalizedString`.
///
/// macOS normally resolves `NSLocalizedString` against the bundle's preferred
/// localization, picked once at launch from the system language list. To let
/// the in-app Settings picker change the UI language without restarting the
/// process, we swap `Bundle.main`'s class to a subclass that consults a
/// per-language sub-bundle stored in `SwizzleBundleStorage`.
///
/// Call `LocalizationManager.bootstrap(initialPreference:)` once at app launch
/// (before any UI is built), and `LocalizationManager.apply(languageCode:)`
/// whenever the user changes the language. Existing `NSLocalizedString(...)`
/// call sites continue to work unchanged.
public enum LocalizationManager {
    /// Maps the picker's preference value (e.g. `"de"`, `"zh"`, `"system"`) to
    /// the directory name of the matching `.lproj` resource.
    private static func lprojName(for preference: String) -> String? {
        switch preference {
        case "system": return nil          // fall back to OS resolution
        case "zh":     return "zh-Hans"    // picker value vs. bundle dir
        default:       return preference   // "en", "de", "fr", ...
        }
    }

    /// The preference that was active when `bootstrap` first ran. Used by the
    /// Settings UI to detect "needs restart for system menus" situations,
    /// because `AppleLanguages` is only honored at process start by AppKit,
    /// SwiftUI's `Settings` scene, and Sparkle.
    public private(set) static var launchPreference: String = "system"
    private static var didBootstrap = false
    public static var activeLanguage: String? {
        SwizzleBundleStorage.activeLanguage
    }

    public static var isRightToLeft: Bool {
        let code = activeLanguage ?? Locale.preferredLanguages.first ?? "en"
        return Locale.characterDirection(forLanguage: code) == .rightToLeft
    }

    private final class LaunchPrefReadFlight {
        let lock = NSLock()
        var completed = false
        var result: String = "system"
        var semWaiters: [DispatchSemaphore] = []
        var asyncWaiters: [(String) -> Void] = []
    }

    private static let persistedLaunchPrefLock = NSLock()
    private static var cachedPersistedLaunchPrefByStore: [ObjectIdentifier: String] = [:]
    /// R59 H-F15: Captures the pre-bootstrap raw `AppleLanguages` diagnostic value per store before
    /// `LocalizationManager.bootstrap` writes any new `AppleLanguages` override, keeping `"unknown"`
    /// if the bounded pre-bootstrap read was unavailable.
    private static var preBootstrapRawAppleLanguagesByStore: [ObjectIdentifier: String] = [:]
    private static var explicitWriteStores: Set<ObjectIdentifier> = []
    private static var inFlightLaunchPrefReads: [ObjectIdentifier: LaunchPrefReadFlight] = [:]
    private static let maxInFlightLaunchPrefReads = 4
    private static let persistedLaunchPrefIOQueue = DispatchQueue(
        label: "com.xykong.Markdown.LaunchLanguagePref",
        qos: .utility,
        attributes: .concurrent
    )

    /// Injectable defaults backing store so tests can verify `bootstrap` / `bootstrapInProcess`
    /// without mutating `UserDefaults.standard` (B7-35).
    static var defaultsStore: UserDefaults = .standard
    /// Optional test seam for reading `AppleLanguages` off-main during deferred cold launch (R55 Q-04).
    static var appleLanguagesReaderForTesting: ((UserDefaults) -> [String]?)?
    /// Injectable resource bundle provider so standalone unit-test bundles (where `Bundle.main` is `xctest`)
    /// can test live non-English `.lproj` resolution cleanly (Q11-19).
    static var resourceBundleProvider: () -> Bundle = { .main }

    /// Resets bootstrap state in tests so isolated suites can exercise both `bootstrap` and
    /// `bootstrapInProcess` deterministically without polluting process state (B7-35).
    static func resetForTesting(defaults: UserDefaults = .standard) {
        didBootstrap = false
        launchPreference = "system"
        defaultsStore = defaults
        appleLanguagesReaderForTesting = nil
        resourceBundleProvider = { .main }
        persistedLaunchPrefLock.lock()
        cachedPersistedLaunchPrefByStore.removeAll()
        preBootstrapRawAppleLanguagesByStore.removeAll()
        explicitWriteStores.removeAll()
        inFlightLaunchPrefReads.removeAll()
        persistedLaunchPrefLock.unlock()
        SwizzleBundleStorage.set(bundle: nil, language: nil)
    }

    static func normalizeAppleLanguages(_ langs: [String]?) -> String {
        guard let first = langs?.first else { return "system" }
        switch first {
        case "zh-Hans", "zh": return "zh"
        case "en", "de", "fr", "es", "ar": return first
        default: return "system"
        }
    }

    static func recordHydratedPersistedLaunchPreference(_ preference: String, defaults: UserDefaults? = nil) {
        let storeID = ObjectIdentifier(defaults ?? defaultsStore)
        persistedLaunchPrefLock.lock()
        if !explicitWriteStores.contains(storeID) {
            cachedPersistedLaunchPrefByStore[storeID] = preference
        }
        persistedLaunchPrefLock.unlock()
    }

    /// Reconciles the process launch preference and runtime sub-bundle after off-main
    /// `AppleLanguages` hydration completes during cold deferred startup without mutating
    /// persisted `AppleLanguages` (R55 Q-04).
    static func reconcileDeferredLaunchPreference(_ preference: String, defaults: UserDefaults? = nil) {
        let storeID = ObjectIdentifier(defaults ?? defaultsStore)
        persistedLaunchPrefLock.lock()
        let hadExplicitWrite = explicitWriteStores.contains(storeID)
        persistedLaunchPrefLock.unlock()
        guard !hadExplicitWrite else { return }
        launchPreference = preference
        if didBootstrap {
            apply(languageCode: preference)
        }
    }

    private static func startOrJoinLaunchPrefRead(
        for targetDefaults: UserDefaults,
        semWaiter: DispatchSemaphore? = nil,
        asyncWaiter: ((String) -> Void)? = nil
    ) -> (cached: String?, flight: LaunchPrefReadFlight?) {
        let storeID = ObjectIdentifier(targetDefaults)
        persistedLaunchPrefLock.lock()
        if let cached = cachedPersistedLaunchPrefByStore[storeID] {
            persistedLaunchPrefLock.unlock()
            return (cached, nil)
        }
        if let existing = inFlightLaunchPrefReads[storeID] {
            existing.lock.lock()
            if existing.completed {
                let value = existing.result
                existing.lock.unlock()
                persistedLaunchPrefLock.unlock()
                return (value, nil)
            }
            if let semWaiter { existing.semWaiters.append(semWaiter) }
            if let asyncWaiter { existing.asyncWaiters.append(asyncWaiter) }
            existing.lock.unlock()
            persistedLaunchPrefLock.unlock()
            return (nil, existing)
        }
        if inFlightLaunchPrefReads.count >= maxInFlightLaunchPrefReads {
            persistedLaunchPrefLock.unlock()
            return (nil, nil)
        }
        let flight = LaunchPrefReadFlight()
        if let semWaiter { flight.semWaiters.append(semWaiter) }
        if let asyncWaiter { flight.asyncWaiters.append(asyncWaiter) }
        inFlightLaunchPrefReads[storeID] = flight
        persistedLaunchPrefLock.unlock()

        let reader = appleLanguagesReaderForTesting
        persistedLaunchPrefIOQueue.async {
            let langs = reader?(targetDefaults) ?? targetDefaults.stringArray(forKey: "AppleLanguages")
            let normalized = normalizeAppleLanguages(langs)
            let preBootstrapRaw = formatRawAppleLanguagesDiagnostic(langs)
            persistedLaunchPrefLock.lock()
            if preBootstrapRawAppleLanguagesByStore[storeID] == nil {
                preBootstrapRawAppleLanguagesByStore[storeID] = preBootstrapRaw
            }
            persistedLaunchPrefLock.unlock()
            recordHydratedPersistedLaunchPreference(normalized, defaults: targetDefaults)

            persistedLaunchPrefLock.lock()
            if inFlightLaunchPrefReads[storeID] === flight {
                inFlightLaunchPrefReads.removeValue(forKey: storeID)
            }
            persistedLaunchPrefLock.unlock()

            flight.lock.lock()
            flight.result = normalized
            flight.completed = true
            let sems = flight.semWaiters
            let callbacks = flight.asyncWaiters
            flight.semWaiters.removeAll()
            flight.asyncWaiters.removeAll()
            flight.lock.unlock()

            for sem in sems { sem.signal() }
            for cb in callbacks { cb(normalized) }
        }
        return (nil, flight)
    }

    /// Reads `AppleLanguages` once off the main thread under a bounded monotonic deadline,
    /// caching the validated result per store so cold GUI startup and bootstrap retries never
    /// perform synchronous main-thread `UserDefaults` I/O (R55 Q-04, R57 F-01/F-04).
    public static func hydratePersistedLaunchPreferenceAsync(
        defaults: UserDefaults? = nil,
        timeout: TimeInterval = 0.25,
        completion: ((String) -> Void)? = nil
    ) {
        let targetDefaults = defaults ?? defaultsStore
        let settleLock = NSLock()
        var settled = false
        var watchdog: DispatchWorkItem?
        func claim() -> Bool {
            settleLock.lock()
            defer { settleLock.unlock() }
            guard !settled else { return false }
            settled = true
            let item = watchdog
            watchdog = nil
            item?.cancel()
            return true
        }
        let deliver: (String) -> Void = { value in
            guard claim() else { return }
            if let completion {
                DispatchQueue.main.async { completion(value) }
            }
        }

        let joined = startOrJoinLaunchPrefRead(for: targetDefaults, asyncWaiter: deliver)
        if let cached = joined.cached {
            deliver(cached)
            return
        }
        guard joined.flight != nil else {
            deliver(cachedPersistedLaunchPreference(defaults: targetDefaults))
            return
        }

        let timer = DispatchWorkItem {
            deliver(cachedPersistedLaunchPreference(defaults: targetDefaults))
        }
        settleLock.lock()
        watchdog = timer
        settleLock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.02, timeout), execute: timer)
    }

    /// Awaits ONE bounded off-main `AppleLanguages` read for `defaults` (single-flight per store)
    /// so cold GUI launch and explicit-store callers observe the saved language override before
    /// AppKit/SwiftUI menus are constructed while remaining bounded if `cfprefsd` stalls (R57 F-01/F-04).
    public static func hydratePersistedLaunchPreferenceSync(
        defaults: UserDefaults? = nil,
        timeout: TimeInterval = 0.2
    ) -> String {
        let targetDefaults = defaults ?? defaultsStore
        let sem = DispatchSemaphore(value: 0)
        let joined = startOrJoinLaunchPrefRead(for: targetDefaults, semWaiter: sem)
        if let cached = joined.cached {
            return cached
        }
        guard let flight = joined.flight else {
            return cachedPersistedLaunchPreference(defaults: targetDefaults)
        }
        let waitResult = sem.wait(timeout: .now() + max(0.02, timeout))
        if waitResult == .success {
            flight.lock.lock()
            let value = flight.result
            flight.lock.unlock()
            return value
        }
        flight.lock.lock()
        flight.semWaiters.removeAll { $0 === sem }
        flight.lock.unlock()
        return cachedPersistedLaunchPreference(defaults: targetDefaults)
    }

    private static func formatRawAppleLanguagesDiagnostic(_ langs: [String]?) -> String {
        guard let langs, !langs.isEmpty else { return "default" }
        let cleaned = langs.prefix(5).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return cleaned.isEmpty ? "default" : cleaned.joined(separator: ",")
    }

    /// Returns the pre-bootstrap `AppleLanguages` diagnostic value captured BEFORE `bootstrap`
    /// wrote any new override, or `"unknown"` when no bounded pre-bootstrap read completed (R59 H-F15).
    static func preBootstrapApplicationLanguagesDiagnosticValue(defaults: UserDefaults? = nil) -> String {
        let storeID = ObjectIdentifier(defaults ?? defaultsStore)
        persistedLaunchPrefLock.lock()
        let val = preBootstrapRawAppleLanguagesByStore[storeID]
        persistedLaunchPrefLock.unlock()
        return val ?? "unknown"
    }

    /// Purely in-memory cache lookup for `defaults` (never blocks or dispatches I/O).
    static func cachedPersistedLaunchPreference(defaults: UserDefaults? = nil) -> String {
        let storeID = ObjectIdentifier(defaults ?? defaultsStore)
        persistedLaunchPrefLock.lock()
        let cached = cachedPersistedLaunchPrefByStore[storeID]
        persistedLaunchPrefLock.unlock()
        return cached ?? "system"
    }

    /// True once `defaults` has either completed an off-main `AppleLanguages` hydration read
    /// or received an explicit `applyAppleLanguages` write in this process (R58 Q-02).
    static func hasHydratedPersistedLaunchPreference(defaults: UserDefaults? = nil) -> Bool {
        let storeID = ObjectIdentifier(defaults ?? defaultsStore)
        persistedLaunchPrefLock.lock()
        let hydrated = cachedPersistedLaunchPrefByStore[storeID] != nil
        persistedLaunchPrefLock.unlock()
        return hydrated
    }

    /// Joins any in-flight off-main `AppleLanguages` read (or starts one if not yet hydrated)
    /// and notifies `completion` on the main queue once the persisted launch language is known,
    /// without blocking the caller or dropping late results after a cold-launch timeout (R58 Q-02).
    static func observeHydratedPersistedLaunchPreference(
        defaults: UserDefaults? = nil,
        completion: @escaping (String) -> Void
    ) {
        let targetDefaults = defaults ?? defaultsStore
        let started = startOrJoinLaunchPrefRead(for: targetDefaults, asyncWaiter: { resolved in
            DispatchQueue.main.async {
                completion(resolved)
            }
        })
        if let cached = started.cached {
            DispatchQueue.main.async {
                completion(cached)
            }
        } else if started.flight == nil {
            DispatchQueue.main.async {
                completion(cachedPersistedLaunchPreference(defaults: targetDefaults))
            }
        }
    }

    /// Resolves the cold GUI launch bootstrap language before `MarkdownApp.main()` constructs
    /// menus: uses the authoritative shared preference when ready, otherwise waits boundedly
    /// off-main for the persisted `AppleLanguages` override (R57 F-01).
    static func resolveColdLaunchBootstrapLanguage(
        preference: AppearancePreference,
        defaults: UserDefaults? = nil,
        timeout: TimeInterval = 0.2
    ) -> String {
        let targetDefaults = defaults ?? defaultsStore
        // R59 H-F15: Perform the bounded pre-bootstrap `AppleLanguages` read BEFORE `bootstrap`
        // writes any new override so `preBootstrapApplicationLanguagesDiagnosticValue` captures
        // the true pre-launch app domain (or `"unknown"` if the read times out).
        let hydrated = hydratePersistedLaunchPreferenceSync(defaults: targetDefaults, timeout: timeout)
        if preference.hasAuthoritativeDiskSnapshot {
            return preference.bootstrapUILanguage
        }
        return hydrated
    }

    /// Returns the persisted `AppleLanguages` launch override for `defaults`.
    /// When `defaults` is `nil`, returns the process-global cached value without blocking.
    /// When an explicit `UserDefaults` store is supplied and not yet cached, performs one bounded
    /// off-main single-flight read so isolated suites are honored instead of ignored (R55 Q-04, R57 F-04).
    public static func persistedLaunchPreference(defaults: UserDefaults? = nil) -> String {
        guard let explicitDefaults = defaults else {
            return cachedPersistedLaunchPreference(defaults: nil)
        }
        let storeID = ObjectIdentifier(explicitDefaults)
        persistedLaunchPrefLock.lock()
        let cached = cachedPersistedLaunchPrefByStore[storeID]
        persistedLaunchPrefLock.unlock()
        if let cached {
            return cached
        }
        return hydratePersistedLaunchPreferenceSync(defaults: explicitDefaults, timeout: 0.15)
    }

    /// Install the bundle subclass, persist `AppleLanguages` so AppKit /
    /// SwiftUI / Sparkle pick up the chosen language on this process run, and
    /// apply the initial preference to our own `NSLocalizedString` lookups.
    /// Safe to call multiple times — only the first call seeds the AppKit
    /// language and the launch preference.
    /// When `preservePersistedOverride` is true (cold launch while the shared preference store is
    /// still uninitialized), seeds `launchPreference` from the cached `AppleLanguages` override
    /// without clearing it or performing synchronous `UserDefaults` I/O so subsequent async
    /// bootstrap can reconcile cleanly (R46 F-11, R55 Q-04).
    public static func bootstrap(initialPreference: String, preservePersistedOverride: Bool = false) {
        let effectiveInitial = preservePersistedOverride ? cachedPersistedLaunchPreference() : initialPreference
        if !didBootstrap {
            didBootstrap = true
            launchPreference = effectiveInitial
            if !preservePersistedOverride {
                applyAppleLanguages(for: effectiveInitial)
            }
        }
        object_setClass(Bundle.main, LocalizationBundle.self)
        apply(languageCode: effectiveInitial)
    }

    /// Install the runtime localization swizzle for the current process ONLY without
    /// modifying `AppleLanguages` in `UserDefaults.standard` (H6-13).
    /// Used by non-interactive CLI/headless modes (`--export-pdf`, `--quicklook-self-test`, `--register-only`).
    public static func bootstrapInProcess(initialPreference: String) {
        if !didBootstrap {
            didBootstrap = true
            launchPreference = initialPreference
        }
        object_setClass(Bundle.main, LocalizationBundle.self)
        apply(languageCode: initialPreference)
    }

    /// Pin AppleLanguages for this app's domain so AppKit / SwiftUI / Sparkle
    /// honor the picker on next launch. Pass `"system"` to clear the override
    /// and fall back to the OS-level setting.
    public static func applyAppleLanguages(for preference: String, defaults: UserDefaults? = nil) {
        let key = "AppleLanguages"
        let targetDefaults = defaults ?? defaultsStore
        let storeID = ObjectIdentifier(targetDefaults)
        persistedLaunchPrefLock.lock()
        cachedPersistedLaunchPrefByStore[storeID] = preference
        explicitWriteStores.insert(storeID)
        persistedLaunchPrefLock.unlock()
        if let dir = lprojName(for: preference) {
            targetDefaults.set([dir], forKey: key)
        } else {
            targetDefaults.removeObject(forKey: key)
        }
    }

    /// Activate the given preference value. Pass `"system"` to revert to the
    /// OS-resolved localization.
    public static func apply(languageCode preference: String) {
        guard let dir = lprojName(for: preference),
              let path = resourceBundleProvider().path(forResource: dir, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            SwizzleBundleStorage.set(bundle: nil, language: nil)
            return
        }
        SwizzleBundleStorage.set(bundle: bundle, language: dir)
    }

    /// Resolves a localized string for an explicit language preference without mutating global
    /// `Bundle.main` or `UserDefaults.standard` (H9-44). When `fastInMemory` is true (watchdog path),
    /// avoids disk bundle lookups and reuses only an already-active in-memory sub-bundle.
    public static func localizedString(
        _ key: String,
        languagePreference: String? = nil,
        bundle: Bundle? = nil,
        fastInMemory: Bool = false
    ) -> String {
        if fastInMemory {
            if let active = SwizzleBundleStorage.activeBundle {
                return active.localizedString(forKey: key, value: key, table: nil)
            }
            return key
        }
        let targetBundle = bundle ?? resourceBundleProvider()
        if let pref = languagePreference, !pref.isEmpty, pref != "unknown" {
            if let dir = lprojName(for: pref) {
                if let path = targetBundle.path(forResource: dir, ofType: "lproj"),
                   let subBundle = Bundle(path: path) {
                    return subBundle.localizedString(forKey: key, value: key, table: nil)
                }
            } else {
                return targetBundle.localizedString(forKey: key, value: key, table: nil)
            }
        }
        if let active = SwizzleBundleStorage.activeBundle {
            return active.localizedString(forKey: key, value: key, table: nil)
        }
        return targetBundle.localizedString(forKey: key, value: key, table: nil)
    }
}

/// Thread-safe holder for the currently-selected sub-bundle.
fileprivate enum SwizzleBundleStorage {
    private static let lock = NSLock()
    private static var _activeBundle: Bundle?
    private static var _activeLanguage: String?

    static var activeBundle: Bundle? {
        lock.lock(); defer { lock.unlock() }
        return _activeBundle
    }

    static var activeLanguage: String? {
        lock.lock(); defer { lock.unlock() }
        return _activeLanguage
    }

    static func set(bundle: Bundle?, language: String?) {
        lock.lock()
        _activeBundle = bundle
        _activeLanguage = language
        lock.unlock()
    }
}

/// Subclass installed on `Bundle.main` so every `NSLocalizedString` lookup
/// is routed through `localizedString(forKey:value:table:)` here first.
private final class LocalizationBundle: Bundle, @unchecked Sendable {
    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        if let active = SwizzleBundleStorage.activeBundle {
            return active.localizedString(forKey: key, value: value, table: tableName)
        }
        return super.localizedString(forKey: key, value: value, table: tableName)
    }
}
