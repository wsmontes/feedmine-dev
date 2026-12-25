import Foundation

// MARK: - UserDefaults Key Registry
// Every key used anywhere in the app is defined here.
// Views use @AppStorage(Keys.x) for reactive reads.
// Services use Settings.x for typed get/set.

enum Keys {
    // Filters
    static let filterRegion = "filterRegion"
    static let filterTaxonomyNodes = "filterTaxonomyNodes"
    static let filterContentType = "filterContentType"
    static let filterSetAt = "filterSetAt"
    static let usedFilters = "usedFilters"
    static let filterAutoExpire = "filterAutoExpire"
    static let filterLanguages = "filterLanguages"
    static let hasInitializedLanguageDefault = "hasInitializedLanguageDefault"

    // Appearance
    static let circadianPaletteOn = "circadianPaletteOn"
    static let paletteFamily = "paletteFamily"
    static let circadianTypographyOn = "circadianTypographyOn"
    static let fontStyle = "fontStyle"
    static let fontSize = "fontSize"
    static let nightMode = "nightMode"

    // Behavior
    static let showDebugBar = "showDebugBar"
    static let hasSeenOnboarding = "hasSeenOnboarding"
    static let contentFiltersEnabled = "contentFiltersEnabled"

    // What a tap opens outside FeedMine
    static let opensPodcastsOutside = "opensPodcastsOutside"
    static let opensVideosOutside = "opensVideosOutside"
    static let opensArticlesOutside = "opensArticlesOutside"

    // Session & Streaks
    static let sessionStreak = "sessionStreak"
    static let sessionMinutesToday = "sessionMinutesToday"
    static let daysWithAppTotal = "daysWithAppTotal"
    static let lastOpenDate = "lastOpenDate"

    // Feed preset
    static let activePreset = "activePreset.2"
    static let earlierPreset = "activePreset"
    static let preferredBookmarkListID = "preferredBookmarkListID"

    // Source registry
    static let toggleDisabled = "toggleDisabled"
    static let toggleEnabledOverrides = "toggleEnabledOverrides"
    static let hasInitializedSourceDefaults = "hasInitializedSourceDefaults"


    // Maintenance
    static let lastHeavyMaintenance = "lastHeavyMaintenance"

    // Audio
    static let lastPodcastItemID = "lastPodcastItemID"
    static let lastPodcastPosition = "lastPodcastPosition"
}

// MARK: - Typed Settings Accessor
// Convenience for non-view code. Reads/writes UserDefaults with type safety.

enum Settings {
    private static nonisolated(unsafe) let d = UserDefaults.standard

    /// The box a tap on the bookmark saves to; without one, the default box.
    static var preferredBookmarkListID: Int64? {
        get { d.object(forKey: Keys.preferredBookmarkListID) as? Int64 }
        set { d.set(newValue, forKey: Keys.preferredBookmarkListID) }
    }

    // MARK: Filters
    static var filterRegion: String? {
        get { d.string(forKey: Keys.filterRegion) }
        set { d.set(newValue, forKey: Keys.filterRegion) }
    }
    static var filterTaxonomyNodes: [String] {
        get { d.stringArray(forKey: Keys.filterTaxonomyNodes) ?? [] }
        set { d.set(newValue, forKey: Keys.filterTaxonomyNodes) }
    }
    static var filterContentType: String {
        get { d.string(forKey: Keys.filterContentType) ?? "All" }
        set { d.set(newValue, forKey: Keys.filterContentType) }
    }
    static var filterAutoExpire: Bool {
        get { d.bool(forKey: Keys.filterAutoExpire) }
        set { d.set(newValue, forKey: Keys.filterAutoExpire) }
    }
    static var filterSetAt: TimeInterval {
        get { d.double(forKey: Keys.filterSetAt) }
        set { d.set(newValue, forKey: Keys.filterSetAt) }
    }
    static var usedFilters: [UsedFilter] {
        get { d.data(forKey: Keys.usedFilters).flatMap { try? JSONDecoder().decode([UsedFilter].self, from: $0) } ?? [] }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: Keys.usedFilters) }
    }
    static var filterLanguages: [String] {
        get { d.stringArray(forKey: Keys.filterLanguages) ?? [] }
        set { d.set(newValue, forKey: Keys.filterLanguages) }
    }
    static var hasInitializedLanguageDefault: Bool {
        get { d.bool(forKey: Keys.hasInitializedLanguageDefault) }
        set { d.set(newValue, forKey: Keys.hasInitializedLanguageDefault) }
    }
    // MARK: Appearance
    static var circadianPaletteOn: Bool {
        get { d.object(forKey: Keys.circadianPaletteOn) as? Bool ?? true }
        set { d.set(newValue, forKey: Keys.circadianPaletteOn) }
    }
    static var paletteFamily: String {
        get { d.string(forKey: Keys.paletteFamily) ?? "warmEarth" }
        set { d.set(newValue, forKey: Keys.paletteFamily) }
    }
    static var showDebugBar: Bool {
        get { d.bool(forKey: Keys.showDebugBar) }
        set { d.set(newValue, forKey: Keys.showDebugBar) }
    }

    // MARK: Session
    static var sessionStreak: Int {
        get { d.integer(forKey: Keys.sessionStreak) }
        set { d.set(newValue, forKey: Keys.sessionStreak) }
    }
    static var sessionMinutesToday: Int {
        get { d.integer(forKey: Keys.sessionMinutesToday) }
        set { d.set(newValue, forKey: Keys.sessionMinutesToday) }
    }
    static var daysWithAppTotal: Int {
        get { d.integer(forKey: Keys.daysWithAppTotal) }
        set { d.set(newValue, forKey: Keys.daysWithAppTotal) }
    }
    static var lastOpenDate: TimeInterval {
        get { d.double(forKey: Keys.lastOpenDate) }
        set { d.set(newValue, forKey: Keys.lastOpenDate) }
    }

    // MARK: Feed Preset
    static var activePreset: PresetSelector {
        get {
            func stored(_ key: String) -> PresetSelector? {
                d.data(forKey: key).flatMap { try? JSONDecoder().decode(PresetSelector.self, from: $0) }
            }
            if let chosen = stored(Keys.activePreset) { return chosen }
            // Everything was what the feed opened with, not a choice; any other preset was one.
            if let earlier = stored(Keys.earlierPreset), earlier != .everything { return earlier }
            return .opening
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                d.set(data, forKey: Keys.activePreset)
            }
        }
    }

    // MARK: Sources
    static var hasInitializedSourceDefaults: Bool {
        get { d.bool(forKey: Keys.hasInitializedSourceDefaults) }
        set { d.set(newValue, forKey: Keys.hasInitializedSourceDefaults) }
    }

    /// Languages whose countries were turned on for the reader. Done once each: their switches come after.
    static var languagesWithCountriesOn: [String] {
        get { d.stringArray(forKey: "languagesWithCountriesOn") ?? [] }
        set { d.set(newValue, forKey: "languagesWithCountriesOn") }
    }

    // MARK: Maintenance
    static var lastHeavyMaintenance: TimeInterval {
        get { d.double(forKey: Keys.lastHeavyMaintenance) }
        set { d.set(newValue, forKey: Keys.lastHeavyMaintenance) }
    }

    // MARK: Content Filters
    static var contentFiltersEnabled: Bool {
        get { d.object(forKey: Keys.contentFiltersEnabled) as? Bool ?? true }
        set { d.set(newValue, forKey: Keys.contentFiltersEnabled) }
    }
}
