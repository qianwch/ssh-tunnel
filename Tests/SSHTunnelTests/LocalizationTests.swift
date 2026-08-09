import XCTest

@testable import SSHTunnel

/// 验证 UI 文案确实能从 Bundle.module 解析，且 en / zh-Hans 两份键集合一致
final class LocalizationTests: XCTestCase {
    private func stringsDict(locale: String) throws -> [String: String] {
        let url = try XCTUnwrap(
            Bundle.module.url(
                forResource: "Localizable", withExtension: "strings",
                subdirectory: nil, localization: locale),
            "缺少 \(locale) 的 Localizable.strings")
        let data = try Data(contentsOf: url)
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try XCTUnwrap(plist as? [String: String])
    }

    func testKeySetsMatchBetweenLocales() throws {
        let en = try stringsDict(locale: "en")
        let zh = try stringsDict(locale: "zh-Hans")
        XCTAssertEqual(
            Set(en.keys), Set(zh.keys),
            "en 与 zh-Hans 键不一致：只在 en \(Set(en.keys).subtracting(zh.keys))，只在 zh-Hans \(Set(zh.keys).subtracting(en.keys))")
        XCTAssertFalse(en.isEmpty)
    }

    func testLHelperResolvesFromModuleBundle() {
        // L() 未命中时原样返回 key；命中则返回对应语言文案
        XCTAssertNotEqual(L("menu.quit"), "menu.quit")
        XCTAssertNotEqual(L("form.save"), "form.save")
        XCTAssertNotEqual(L("general.launchAtLogin"), "general.launchAtLogin")
        // 带格式参数
        XCTAssertTrue(L("state.reconnecting", 3).contains("3"))
    }
}
