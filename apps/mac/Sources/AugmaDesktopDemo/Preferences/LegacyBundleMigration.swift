import Foundation

enum AppBundleIdentity {
  static let official = "fun.yunle.augma"
  static let legacy = "cn.yunyoujun.augma.desktop-demo"
  static let primaryIdentifiers: Set<String> = [official, legacy]
}

enum LegacyBundleMigration {
  static let completedKey = "augma.defaults.migrated-from-desktop-demo.v1"
  static let ownedPrefixes = [
    "augma.",
    "assistant",
    "craftHub.",
    "systemMonitor",
    "deepSeek",
    "demoWindow",
  ]

  static func shouldMigrateKey(_ key: String) -> Bool {
    guard key != completedKey else { return false }
    return ownedPrefixes.contains { key.hasPrefix($0) }
  }

  @discardableResult
  static func migrate(legacyDomain: [String: Any], to target: UserDefaults) -> Int {
    guard !target.bool(forKey: completedKey) else { return 0 }
    var migratedCount = 0
    for (key, value) in legacyDomain where shouldMigrateKey(key) {
      guard target.object(forKey: key) == nil else { continue }
      target.set(value, forKey: key)
      migratedCount += 1
    }
    target.set(true, forKey: completedKey)
    return migratedCount
  }

  @discardableResult
  static func migrate(from source: UserDefaults, to target: UserDefaults) -> Int {
    migrate(legacyDomain: source.dictionaryRepresentation(), to: target)
  }

  static func migrateStandardDefaultsIfNeeded(bundleIdentifier: String? = Bundle.main.bundleIdentifier) {
    guard bundleIdentifier == AppBundleIdentity.official else { return }
    let target = UserDefaults.standard
    guard !target.bool(forKey: completedKey) else { return }
    let legacyDomain = target.persistentDomain(forName: AppBundleIdentity.legacy) ?? [:]
    _ = migrate(legacyDomain: legacyDomain, to: target)
  }
}
