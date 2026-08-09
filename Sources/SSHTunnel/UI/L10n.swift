import Foundation

/// 本地化辅助：从 SPM 资源 bundle（Bundle.module）解析字符串。
/// 所有用户可见文案统一经此取值，保证 en / zh-Hans 双语覆盖。
func L(_ key: String) -> String {
    Bundle.module.localizedString(forKey: key, value: key, table: nil)
}

/// 带格式参数版本（如 "state.reconnecting" = "重连中（第 %d 次）"）
func L(_ key: String, _ args: CVarArg...) -> String {
    String(format: L(key), arguments: args)
}
