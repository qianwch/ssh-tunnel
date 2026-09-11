import XCTest

@testable import SSHTunnel

/// Verifies that UI strings resolve from Bundle.module and that the en / zh-Hans key sets match
final class LocalizationTests: XCTestCase {
    private func stringsDict(locale: String) throws -> [String: String] {
        let url = try XCTUnwrap(
            Bundle.module.url(
                forResource: "Localizable", withExtension: "strings",
                subdirectory: nil, localization: locale),
            "missing Localizable.strings for \(locale)")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: String])
    }

    func testKeySetsMatchBetweenLocales() throws {
        let en = try stringsDict(locale: "en")
        let zh = try stringsDict(locale: "zh-Hans")
        XCTAssertEqual(
            Set(en.keys), Set(zh.keys),
            "en and zh-Hans keys differ: only in en \(Set(en.keys).subtracting(zh.keys)), only in zh-Hans \(Set(zh.keys).subtracting(en.keys))")
        XCTAssertFalse(en.isEmpty)
    }

    func testLHelperResolvesFromModuleBundle() {
        // L() returns the key unchanged on a miss; on a hit it returns the localized string
        XCTAssertNotEqual(L("menu.quit"), "menu.quit")
        XCTAssertNotEqual(L("form.save"), "form.save")
        XCTAssertNotEqual(L("general.launchAtLogin"), "general.launchAtLogin")
        // With format arguments
        XCTAssertTrue(L("state.reconnecting", 3).contains("3"))
    }
}
