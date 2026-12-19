import Darwin
import Foundation

enum SharedContainer {
  static let tunnelIPv4Address = "172.19.0.1"
  static let defaultAppGroup = "group.com.keqdroid.keqdroid"
  static let tunnelExtensionSuffix = ".PacketTunnel"

  static var isExtensionProcess: Bool {
    Bundle.main.bundleURL.pathExtension == "appex"
  }

  static var mainAppBundleURL: URL {
    if isExtensionProcess {
      // Runner.app/PlugIns/PacketTunnelExtension.appex -> Runner.app
      return Bundle.main.bundleURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    }
    return Bundle.main.bundleURL
  }

  static var mainBundleIdentifier: String {
    let raw = Bundle.main.bundleIdentifier ?? "com.keqdroid.keqdroid"
    if raw.hasSuffix(tunnelExtensionSuffix) {
      return String(raw.dropLast(tunnelExtensionSuffix.count))
    }
    return raw
  }

  static var tunnelBundleIdentifier: String {
    return mainBundleIdentifier + tunnelExtensionSuffix
  }

  /// Resolves a usable App Group container in priority order:
  /// 1. `KeqdroidAppGroup` in Info.plist (if accessible)
  /// 2. `group.<mainBundleIdentifier>` (automatic after re-signing with matching group)
  /// 3. Any App Group declared in `embedded.mobileprovision` (custom/resigner group)
  private static let resolvedAppGroup: (id: String, url: URL?) = {
    let fm = FileManager.default
    var candidates: [String] = []

    if let configured = Bundle.main.object(forInfoDictionaryKey: "KeqdroidAppGroup") as? String,
       !configured.isEmpty,
       !configured.contains("$(") {
      candidates.append(configured)
    }
    candidates.append("group.\(mainBundleIdentifier)")
    candidates.append(contentsOf: provisioningAppGroups())
    candidates.append(defaultAppGroup)

    var seen = Set<String>()
    for group in candidates where seen.insert(group).inserted {
      if let url = fm.containerURL(forSecurityApplicationGroupIdentifier: group) {
        return (group, url)
      }
    }
    return (defaultAppGroup, nil)
  }()

  static var appGroupIdentifier: String {
    resolvedAppGroup.id
  }

  static var hasSharedAppGroup: Bool {
    resolvedAppGroup.url != nil
  }

  static var containerURL: URL {
    let fm = FileManager.default
    if let url = resolvedAppGroup.url {
      let dataDir = url.appendingPathComponent("keqdroid", isDirectory: true)
      try? fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
      return dataDir
    }
    let fallback = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
      .appendingPathComponent("keqdroid", isDirectory: true)
    try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
    return fallback
  }

  static var geoipURL: URL {
    containerURL.appendingPathComponent("geoip.dat")
  }

  static var geositeURL: URL {
    containerURL.appendingPathComponent("geosite.dat")
  }

  static var coreLogURL: URL {
    containerURL.appendingPathComponent("core_logs.txt")
  }

  static var nativeLogURL: URL {
    containerURL.appendingPathComponent("ios_native.log")
  }

  static var sessionMetaURL: URL {
    containerURL.appendingPathComponent("session_meta.json")
  }

  static var lastErrorURL: URL {
    containerURL.appendingPathComponent("last_error.txt")
  }

  static func writeLastError(_ message: String?) {
    let fm = FileManager.default
    guard let message = message, !message.isEmpty else {
      try? fm.removeItem(at: lastErrorURL)
      return
    }
    try? message.data(using: .utf8)?.write(to: lastErrorURL, options: .atomic)
  }

  static func readLastError() -> String? {
    guard let data = try? Data(contentsOf: lastErrorURL),
          let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
          !text.isEmpty else {
      return nil
    }
    return text
  }

  static func configURL(for engine: String) -> URL {
    let name = engine.lowercased() == "mihomo" ? "mihomo_config.yaml" : "xray_config.json"
    return containerURL.appendingPathComponent(name)
  }

  static func fileSize(at url: URL) -> Int {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
  }

  /// Copies bundled `geoip-lite.dat` and `geosite.dat` from `Runner.app` into
  /// `containerURL`. Works in both `Runner` and `PacketTunnelExtension` even
  /// without an App Group, while never overwriting a larger user-downloaded
  /// full `geoip.dat`.
  static func ensureBundledGeoAssets() {
    let fm = FileManager.default
    let bundleGeo = mainAppBundleURL.appendingPathComponent("geo", isDirectory: true)
    let flutterAssets = mainAppBundleURL
      .appendingPathComponent("Frameworks", isDirectory: true)
      .appendingPathComponent("App.framework", isDirectory: true)
      .appendingPathComponent("flutter_assets", isDirectory: true)

    let items: [(name: String, candidates: [URL], dst: URL, keepLarger: Bool)] = [
      (
        "geoip.dat",
        [
          bundleGeo.appendingPathComponent("geoip-lite.dat"),
          flutterAssets.appendingPathComponent("assets/geo/geoip-lite.dat"),
        ],
        geoipURL,
        true
      ),
      (
        "geosite.dat",
        [
          bundleGeo.appendingPathComponent("geosite.dat"),
          flutterAssets.appendingPathComponent("assets/bin/windows/geosite.dat"),
        ],
        geositeURL,
        false
      ),
    ]

    for item in items {
      guard let srcURL = item.candidates.first(where: { fm.fileExists(atPath: $0.path) }) else {
        appendNativeLog("SharedContainer: bundled \(item.name) missing from app bundle")
        continue
      }
      let srcSize = fileSize(at: srcURL)
      guard srcSize > 0 else { continue }
      let dstSize = fileSize(at: item.dst)
      if fm.fileExists(atPath: item.dst.path) {
        if item.keepLarger ? (dstSize >= srcSize && dstSize > 0) : (dstSize == srcSize) {
          continue
        }
        try? fm.removeItem(at: item.dst)
      }
      do {
        try fm.copyItem(at: srcURL, to: item.dst)
      } catch {
        appendNativeLog("SharedContainer: failed to copy \(item.name): \(error)")
      }
    }
  }

  static func readTailText(url: URL, maxBytes: Int) -> String {
    guard let data = try? Data(contentsOf: url), !data.isEmpty else {
      return ""
    }
    if data.count <= maxBytes {
      return String(decoding: data, as: UTF8.self)
    }
    return String(decoding: data.suffix(maxBytes), as: UTF8.self)
  }

  static func appendNativeLog(_ message: String) {
    let url = nativeLogURL
    let df = DateFormatter()
    df.dateFormat = "yyyy/MM/dd HH:mm:ss"
    let line = "\(df.string(from: Date())) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }

    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      try? data.write(to: url, options: .atomic)
      return
    }
    if let attrs = try? fm.attributesOfItem(atPath: url.path),
       let size = attrs[.size] as? Int,
       size > 256 * 1024,
       let existing = try? Data(contentsOf: url) {
      let tail = existing.suffix(128 * 1024)
      var trimmed = Data(tail)
      trimmed.append(data)
      try? trimmed.write(to: url, options: .atomic)
      return
    }
    if let handle = try? FileHandle(forWritingTo: url) {
      defer { try? handle.close() }
      _ = try? handle.seekToEnd()
      try? handle.write(contentsOf: data)
    }
  }

  static func readSessionMeta() -> [String: Any] {
    guard let data = try? Data(contentsOf: sessionMetaURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      return [:]
    }
    return obj
  }

  static func writeSessionMeta(_ meta: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys]) else {
      return
    }
    try? data.write(to: sessionMetaURL, options: .atomic)
  }

  /// Bridges Swift String to cgo's non-const `char*` parameters safely.
  static func withCString<R>(_ value: String, _ body: (UnsafeMutablePointer<CChar>) -> R) -> R {
    let dup = strdup(value)!
    defer { free(dup) }
    return body(dup)
  }

  /// Extracts `com.apple.security.application-groups` from `embedded.mobileprovision`
  /// so certificates with a custom resigner App Group still share storage seamlessly.
  private static func provisioningAppGroups() -> [String] {
    let candidates = [
      Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision"),
      mainAppBundleURL.appendingPathComponent("embedded.mobileprovision"),
    ]
    for url in candidates {
      guard let raw = try? Data(contentsOf: url),
            let text = String(data: raw, encoding: .isoLatin1),
            let start = text.range(of: "<?xml"),
            let end = text.range(of: "</plist>") else {
        continue
      }
      let plistStr = String(text[start.lowerBound..<end.upperBound])
      guard let plistData = plistStr.data(using: .utf8),
            let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
            let entitlements = plist["Entitlements"] as? [String: Any],
            let groups = entitlements["com.apple.security.application-groups"] as? [String],
            !groups.isEmpty else {
        continue
      }
      return groups
    }
    return []
  }
}

/// Tracks 64-bit cumulative rx/tx bytes on the active `utun` interface via
/// `getifaddrs()` (`if_data.ifi_ibytes` / `ifi_obytes`), safely handling
/// 32-bit wrap-around on Darwin.
final class TunnelTrafficCounter {
  private var trackedName: String?
  private var prevRawRx: UInt32 = 0
  private var prevRawTx: UInt32 = 0
  private var totalRx: Int64 = 0
  private var totalTx: Int64 = 0

  func reset() {
    trackedName = nil
    prevRawRx = 0
    prevRawTx = 0
    totalRx = 0
    totalTx = 0
  }

  /// Samples the utun interface either by explicit `interfaceName` or by
  /// matching our tunnel IPv4 address (`172.19.0.1`).
  /// On Darwin `utun`, `ifi_ibytes` is packets delivered into the OS (download)
  /// and `ifi_obytes` is packets sent out of the OS into the tunnel (upload).
  func sample(
    interfaceName: String? = nil,
    matchingIPv4: String = SharedContainer.tunnelIPv4Address
  ) -> (rx: Int64, tx: Int64)? {
    guard let raw = Self.readRawCounters(interfaceName: interfaceName, matchingIPv4: matchingIPv4) else {
      return nil
    }
    if trackedName != raw.name {
      trackedName = raw.name
      prevRawRx = raw.rx
      prevRawTx = raw.tx
      // Fresh utun interfaces start at 0; preserve initial bytes already transferred.
      totalRx = Int64(raw.rx)
      totalTx = Int64(raw.tx)
      return (totalRx, totalTx)
    }
    totalRx += Int64(raw.rx &- prevRawRx)
    totalTx += Int64(raw.tx &- prevRawTx)
    prevRawRx = raw.rx
    prevRawTx = raw.tx
    return (totalRx, totalTx)
  }

  private static func readRawCounters(
    interfaceName: String?,
    matchingIPv4: String
  ) -> (name: String, rx: UInt32, tx: UInt32)? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(first) }

    var resolvedName = interfaceName
    var linkStats: [String: (UInt32, UInt32)] = [:]
    var ptr: UnsafeMutablePointer<ifaddrs>? = first

    while let cur = ptr {
      let name = String(cString: cur.pointee.ifa_name)
      if let addr = cur.pointee.ifa_addr {
        if resolvedName == nil && addr.pointee.sa_family == UInt8(AF_INET) {
          var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
          let rc = getnameinfo(
            addr,
            socklen_t(addr.pointee.sa_len),
            &host,
            socklen_t(host.count),
            nil,
            0,
            NI_NUMERICHOST
          )
          if rc == 0 && String(cString: host) == matchingIPv4 {
            resolvedName = name
          }
        } else if addr.pointee.sa_family == UInt8(AF_LINK), let data = cur.pointee.ifa_data {
          let ifd = data.assumingMemoryBound(to: if_data.self).pointee
          linkStats[name] = (ifd.ifi_ibytes, ifd.ifi_obytes)
        }
      }
      ptr = cur.pointee.ifa_next
    }

    guard let target = resolvedName, let stats = linkStats[target] else {
      return nil
    }
    return (target, stats.0, stats.1)
  }
}
