import XCTest
@testable import MemeDock

@MainActor
final class PreferencesTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "MemeDockTests.Preferences.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        if let suiteName {
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testHideRegionUnavailableDefaultsToTrueAndPersists() {
        let initial = Preferences(defaults: defaults)
        XCTAssertTrue(initial.hideRegionUnavailable)

        initial.hideRegionUnavailable = false
        let reloadedOff = Preferences(defaults: defaults)
        XCTAssertFalse(reloadedOff.hideRegionUnavailable)

        reloadedOff.hideRegionUnavailable = true
        let reloadedOn = Preferences(defaults: defaults)
        XCTAssertTrue(reloadedOn.hideRegionUnavailable)
    }

    func testVisibleSettingsTabsRespectHideRegionUnavailable() {
        let hidden = SettingsTab.visibleTabs(hidingRegionUnavailable: true)
        XCTAssertFalse(hidden.contains(.importing))
        XCTAssertTrue(hidden.contains(.general))

        let shown = SettingsTab.visibleTabs(hidingRegionUnavailable: false)
        XCTAssertTrue(shown.contains(.importing))
        XCTAssertEqual(shown, SettingsTab.allCases)
    }

    func testVisibleMenuBarImportSourcesRespectHideRegionUnavailable() {
        let hidden = MenuBarImportSources.Source.visibleSources(hidingRegionUnavailable: true)
        XCTAssertEqual(hidden, [.files, .clipboard])

        let shown = MenuBarImportSources.Source.visibleSources(hidingRegionUnavailable: false)
        XCTAssertEqual(shown, [.files, .clipboard, .telegram])
    }

    func testRestrictedRegionDemoModeDefaultsToFalseAndPersists() {
        let initial = Preferences(defaults: defaults)
        XCTAssertFalse(initial.restrictedRegionDemoMode)

        initial.restrictedRegionDemoMode = true
        let reloadedOn = Preferences(defaults: defaults)
        XCTAssertTrue(reloadedOn.restrictedRegionDemoMode)

        reloadedOn.restrictedRegionDemoMode = false
        let reloadedOff = Preferences(defaults: defaults)
        XCTAssertFalse(reloadedOff.restrictedRegionDemoMode)
    }

    func testDisplayCollectionNameStripsTelegramPrefixOnlyInDemoMode() {
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫", demoMode: false), "Telegram-猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("telegram-CatPack", demoMode: true), "CatPack")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram - 猫猫", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram 猫猫", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-", demoMode: true), "Telegram-")
        XCTAssertEqual(Preferences.displayCollectionName("Telegrammer", demoMode: true), "Telegrammer")
        XCTAssertEqual(Preferences.displayCollectionName("猫猫", demoMode: true), "猫猫")
    }

    func testDisplayCollectionNameStripsTelegramHandlesOnlyInDemoMode() {
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫 @my_bot", demoMode: false), "Telegram-猫猫 @my_bot")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫 @my_bot", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫 (@my_bot)", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫（@my_bot）", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫 [by @my_bot]", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫 by @my_bot", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-猫猫 | @my_bot", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-@my_bot 猫猫", demoMode: true), "猫猫")
        XCTAssertEqual(Preferences.displayCollectionName("Telegram-@only_handle", demoMode: true), "@only_handle")
        XCTAssertEqual(Preferences.displayCollectionName("联系 foo@bar.com", demoMode: true), "联系 foo@bar.com")
    }
}
