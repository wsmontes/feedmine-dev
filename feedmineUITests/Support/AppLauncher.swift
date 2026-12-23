import SQLite3
import Foundation
import XCTest

// MARK: - App Launcher

/// Centralized app launch configuration for UI tests.
/// Uses the typed `TestConfiguration` launch arguments.
enum AppLauncher {
    /// Standard UI test launch with filters reset and onboarding skipped.
    static func launch(
        app: XCUIApplication,
        fixtureProfile: String? = nil,
        fixtureSeed: Int? = nil,
        networkProfile: String? = nil,
        fixedTheme: String? = nil,
        showOnboarding: Bool = false,
        locale: String? = "en"
    ) {
        app.launchArguments = buildArguments(
            fixtureProfile: fixtureProfile,
            fixtureSeed: fixtureSeed,
            networkProfile: networkProfile,
            fixedTheme: fixedTheme,
            showOnboarding: showOnboarding,
            locale: locale
        )
        app.launch()
    }

    /// Performance-test launch arguments, *without* launching.
    ///
    /// A launch measured with `XCTApplicationLaunchMetric` must call `app.launch()` itself inside the
    /// `measure` block, so the arguments have to be obtainable separately from the launch. Passing a
    /// nil `fixtureProfile` is the clean-install lane; `networkProfile: "offline"` is the only profile
    /// `OfflineNetworkGuard` implements.
    static func performanceArguments(
        fixtureProfile: String? = "heavy",
        fixtureSeed: Int = 42001,
        fixedTheme: String = "afternoon",
        networkProfile: String? = nil
    ) -> [String] {
        var args: [String] = [
            "-performance-testing",
            "-fixed-theme", fixedTheme,
            "-UITestSkipOnboarding",
            "-UITestResetFilters",
            "-AppleLanguages", "(en)",
        ]
        if let profile = fixtureProfile {
            args.append(contentsOf: ["-fixture-profile", profile, "-fixture-seed", "\(fixtureSeed)"])
        }
        if let net = networkProfile {
            args.append(contentsOf: ["-network-profile", net])
        }
        return args
    }

    /// Performance test launch — always skips onboarding, uses fixed data.
    static func launchPerformance(
        app: XCUIApplication,
        fixtureProfile: String = "heavy",
        fixtureSeed: Int = 42001,
        fixedTheme: String = "afternoon"
    ) {
        app.launchArguments = performanceArguments(
            fixtureProfile: fixtureProfile,
            fixtureSeed: fixtureSeed,
            fixedTheme: fixedTheme
        )
        app.launch()
    }

    /// Accessibility-audit launch arguments, *without* launching.
    ///
    /// `networkProfile` is how a test reaches a deterministic terminal state without connectivity
    /// (`offline` is the only profile `OfflineNetworkGuard` implements); passing nil keeps the old
    /// behaviour of a normal networked launch.
    static func accessibilityArguments(
        locale: String = "en",
        showOnboarding: Bool = false,
        networkProfile: String? = nil,
        largestText: Bool = false,
        debugBar: Bool = false
    ) -> [String] {
        var args: [String] = [
            "-ui-testing",
            "-AppleLanguages", "(\(locale))",
            showOnboarding ? "-UITestShowOnboarding" : "-UITestSkipOnboarding",
            "-UITestResetFilters",
        ]
        if let net = networkProfile {
            args.append(contentsOf: ["-network-profile", net])
        }
        // The debug bar outlives a launch, and it is not part of the product being audited.
        args += ["-showDebugBar", debugBar ? "YES" : "NO"]
        if largestText {
            args += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        return args
    }

    /// Launch for accessibility audit — respects locale and Dynamic Type.
    static func launchAccessibility(
        app: XCUIApplication,
        locale: String = "en",
        showOnboarding: Bool = false,
        networkProfile: String? = nil,
        largestText: Bool = false,
        debugBar: Bool = false
    ) {
        app.launchArguments = accessibilityArguments(
            locale: locale,
            showOnboarding: showOnboarding,
            networkProfile: networkProfile,
            largestText: largestText,
            debugBar: debugBar
        )
        app.launch()
    }

    // MARK: - Helpers

    private static func buildArguments(
        fixtureProfile: String?,
        fixtureSeed: Int?,
        networkProfile: String?,
        fixedTheme: String?,
        showOnboarding: Bool,
        locale: String?
    ) -> [String] {
        var args: [String] = ["-ui-testing", "-UITestResetFilters"]

        if showOnboarding {
            args.append("-UITestShowOnboarding")
        } else {
            args.append("-UITestSkipOnboarding")
        }

        if let profile = fixtureProfile {
            args.append(contentsOf: ["-fixture-profile", profile])
        }
        if let seed = fixtureSeed {
            args.append(contentsOf: ["-fixture-seed", "\(seed)"])
        }
        if let net = networkProfile {
            args.append(contentsOf: ["-network-profile", net])
        }
        if let theme = fixedTheme {
            args.append(contentsOf: ["-fixed-theme", theme])
        }
        if let loc = locale {
            args.append(contentsOf: ["-AppleLanguages", "(\(loc))"])
        }

        return args
    }
}

// MARK: - The page on disk

/// Whether the app's own container holds a published page, read from the test runner.
///
/// A start may only be called warm if the page reached disk, so this proves it from the store the app
/// opens on: the active editions of `runtime-v2.sqlite` and the cards each one published. The container is
/// found without a device UDID: the runner's `NSHomeDirectory()` is
/// `<device>/data/Containers/Data/Application/<runner-uuid>`, and the app's is the sibling whose metadata
/// names `com.feedmine.app`. Only the simulator lets the runner read it; elsewhere it is "unreadable".
struct StoredPageEvidence {
    /// False when the store could not be read at all — unverified, not proven absent.
    var containerFound: Bool
    /// `edition:cards` for each active edition that published something.
    var editions: [String]
    var evidence: String
    var usable: Bool { !editions.isEmpty }

    static func read() -> StoredPageEvidence {
        let applications = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let candidates = (try? FileManager.default.contentsOfDirectory(
            at: applications, includingPropertiesForKeys: nil
        )) ?? []
        let container = candidates.first { candidate in
            let metadata = candidate.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let data = try? Data(contentsOf: metadata),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                  let fields = plist as? [String: Any] else { return false }
            return fields["MCMMetadataIdentifier"] as? String == "com.feedmine.app"
        }
        guard let container else {
            return unread("container=unreadable candidates=\(candidates.count)")
        }
        let store = container.appendingPathComponent(
            "Library/Application Support/Feedmine/RuntimeV2/runtime-v2.sqlite"
        )
        guard FileManager.default.fileExists(atPath: store.path) else {
            return StoredPageEvidence(containerFound: true, editions: [], evidence: "container=found store=absent")
        }
        var database: OpaquePointer?
        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(database)
        }
        let query = """
        SELECT e.edition_id, count(*) FROM feed_edition e JOIN published_card USING (edition_id)
        WHERE e.state = 'active' GROUP BY e.edition_id ORDER BY e.edition_id
        """
        guard sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_busy_timeout(database, 2_000) == SQLITE_OK,
              sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else {
            return unread("container=found store=unreadable code=\(sqlite3_errcode(database))")
        }
        var editions: [String] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            editions.append("\(sqlite3_column_int64(statement, 0)):\(sqlite3_column_int64(statement, 1))")
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { return unread("container=found store=unreadable code=\(step)") }
        return StoredPageEvidence(
            containerFound: true,
            editions: editions,
            evidence: "container=found active_editions=\(editions.joined(separator: ","))"
        )
    }

    private static func unread(_ evidence: String) -> StoredPageEvidence {
        StoredPageEvidence(containerFound: false, editions: [], evidence: evidence)
    }
}
