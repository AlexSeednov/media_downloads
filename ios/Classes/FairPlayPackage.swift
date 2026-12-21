import AVFoundation
import CryptoKit
import OSLog

private let fairPlayLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "media_downloads", category: "FairPlay")

/// Отдельный пакет для каждого урока. Системный .movpkg нельзя перемещать.
/// Сохраняем закладку и защищённые ключи, но не адреса с токенами.
public final class FairPlayPackage {
  private let files = FileManager.default
  private let root: URL
  private var savedKeys = Set<String>()

  init(base: URL, video: String) {
    let digest = SHA256.hash(data: Data(video.utf8)).map { String(format: "%02x", $0) }.joined()
    root = base.appendingPathComponent(digest, isDirectory: true)
  }

  private init(directory: URL) { root = directory }

  static func removeAll(base: URL, waiting: DispatchGroup) throws {
    let files = FileManager.default
    guard files.fileExists(atPath: base.path) else { return }
    let children = try files.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey])
    var failure: Error?
    for child in children where child.hasDirectoryPath {
      do { try FairPlayPackage(directory: child).remove(waiting: waiting) }
      catch { failure = error }
    }
    if let failure { throw failure }
    // В прототипе закладка единственного ролика лежала в корневой папке.
    try FairPlayPackage(directory: base).remove(waiting: waiting)
  }

  private var metadata: URL { root.appendingPathComponent("package.plist") }
  private let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    .resolvingSymlinksInPath().standardizedFileURL
  public var missingAsset: URL { root.appendingPathComponent("unavailable.movpkg") }

  private struct Record: Codable {
    let video: String
    var bookmark: Data
    var bytes: Int64
    // У ранее загруженных материалов есть только три поля выше.
    var relativePath: String?
    var keyFiles: [String]?
    var revision: UUID?
  }

  private func readRecord() throws -> Record {
    try PropertyListDecoder().decode(Record.self, from: Data(contentsOf: metadata))
  }

  /// Идентификатор конкретной загрузки. Старый ответ сервера не должен
  /// перезаписать ключ после удаления и повторного скачивания того же урока.
  public var revision: UUID? { try? readRecord().revision }

  private func writeRecord(_ value: Record) throws {
    try PropertyListEncoder().encode(value).write(to: metadata,
      options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  func prepare() throws {
    var directory = root
    try files.createDirectory(at: directory, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try directory.setResourceValues(values)
  }

  private func path(for identifier: Data) -> URL {
    let digest = SHA256.hash(data: identifier).map { String(format: "%02x", $0) }.joined()
    return root.appendingPathComponent(digest).appendingPathExtension("fps")
  }

  public func save(key: Data, for identifier: Data) throws {
    guard !key.isEmpty, !identifier.isEmpty else { throw Failure.missingKey }
    let url = path(for: identifier)
    try key.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    savedKeys.insert(url.lastPathComponent)
  }

  /// Ответ системы или сервера относится к конкретной завершённой загрузке.
  /// Отсутствие метаданных после удаления не должно создавать пакет заново.
  public func save(key: Data, for identifier: Data, ifRevisionMatches expected: UUID) throws -> Bool {
    guard revision == expected else { return false }
    try save(key: key, for: identifier)
    return true
  }

  public func key(for identifier: Data) throws -> Data {
    try Data(contentsOf: path(for: identifier))
  }

  private func keyFiles() throws -> [String] {
    try files.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".fps") }.sorted()
  }

  private func readableKeys(_ names: [String]) throws -> Bool {
    guard !names.isEmpty else { return false }
    for name in names {
      guard name.range(of: "^[0-9a-f]{64}\\.fps$", options: .regularExpression) != nil else {
        throw Failure.unavailable
      }
      do {
        if try Data(contentsOf: root.appendingPathComponent(name)).isEmpty { return false }
      } catch where Self.missing(error) { return false }
    }
    return true
  }

  private static func missing(_ error: Error) -> Bool {
    let failure = error as NSError
    return failure.domain == NSCocoaErrorDomain &&
      [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code)
  }

  // Используем только файловые адреса пакетов внутри текущего контейнера.
  // То же ограничение действует при очистке загрузки и переходах по ссылкам.
  private func relativePath(_ url: URL) -> String? {
    guard url.isFileURL else { return nil }
    let local = url.resolvingSymlinksInPath().standardizedFileURL
    let prefix = home.path + "/"
    guard local.pathExtension == "movpkg", local.path.hasPrefix(prefix) else { return nil }
    return String(local.path.dropFirst(prefix.count))
  }

  private func bookmark(_ url: URL) throws -> Data {
    try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
  }

  private func resolve(_ record: Record, refresh: Bool = true) throws -> URL {
    var stale = false
    var selected: URL?
    if let url = try? URL(resolvingBookmarkData: record.bookmark, options: .withoutUI,
                          relativeTo: nil, bookmarkDataIsStale: &stale),
       relativePath(url) != nil, (try? url.checkResourceIsReachable()) == true {
      selected = url
    } else if let path = record.relativePath {
      let url = home.appendingPathComponent(path, isDirectory: true)
      guard relativePath(url) == path else { throw Failure.unavailable }
      do {
        guard try url.checkResourceIsReachable() else { throw Failure.unavailable }
      } catch where Self.missing(error) { throw Failure.missingAsset }
      selected = url
      stale = true
    }
    guard let url = selected else { throw Failure.unavailable }
    let path = relativePath(url)
    if refresh && (stale || record.relativePath != path || record.revision == nil) {
      do {
        var updated = record
        updated.bookmark = try bookmark(url)
        updated.relativePath = path
        updated.revision = record.revision ?? UUID()
        try writeRecord(updated)
      } catch {
        // Адрес уже восстановлен. Следующее открытие повторит обновление.
        fairPlayLog.error("[MediaDownloads] Bookmark refresh failed: \((error as NSError).code)")
      }
    }
    return url
  }

  enum Status: String { case ready, missing, damaged, keyMissing, unavailable }

  /// При запуске не создаём AVURLAsset для всей библиотеки.
  private func inspect(video: String, playback: Bool) -> (status: Status, url: URL?, bytes: Int64?) {
    do {
      do { _ = try files.attributesOfItem(atPath: root.path) }
      catch where Self.missing(error) { throw Failure.missingAsset }
      let value = try readRecord()
      guard value.video == video, value.bytes > 0 else { throw Failure.unavailable }
      let url = try resolve(value)
      if playback {
        let asset = AVURLAsset(url: url)
        guard asset.assetCache?.isPlayableOffline == true else {
          // Сам по себе отказ AVFoundation не доказывает порчу файла.
          if try files.contentsOfDirectory(atPath: url.path).isEmpty { return (.damaged, nil, nil) }
          throw Failure.unavailable
        }
      }
      let names = try value.keyFiles ?? keyFiles()
      guard try readableKeys(names) else { return (.keyMissing, url, nil) }
      return (.ready, url, value.bytes)
    } catch Failure.missingAsset {
      return (.missing, nil, 0)
    } catch {
      fairPlayLog.error("[MediaDownloads] Package unavailable: \((error as NSError).code)")
      return (.unavailable, nil, nil)
    }
  }

  public func location(video: String, allowKeyRecovery: Bool = false) -> URL? {
    let result = inspect(video: video, playback: true)
    return result.status == .ready || allowKeyRecovery ? result.url : nil
  }

  func size(video: String) -> Int64? { inspect(video: video, playback: false).bytes }

  func status(video: String) -> Status { inspect(video: video, playback: true).status }

  func complete(video: String, location: URL) throws -> Int64 {
    let names = savedKeys.sorted()
    guard try readableKeys(names) else { throw Failure.missingKey }
    // URL от AVAssetDownloadTask может содержать служебный префикс iOS.
    // Относительный путь строим по адресу, который увидит следующий запуск.
    var value = Record(video: video, bookmark: try bookmark(location), bytes: 0,
                       keyFiles: names, revision: UUID())
    let local = try resolve(value, refresh: false)
    value.relativePath = relativePath(local)
    guard AVURLAsset(url: local).assetCache?.isPlayableOffline == true else { throw Failure.incomplete }
    let attributes: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
    let entries = files.enumerator(at: local, includingPropertiesForKeys: attributes)
    var bytes: Int64 = 0
    while let url = entries?.nextObject() as? URL {
      let values = try url.resourceValues(forKeys: Set(attributes))
      if values.isRegularFile == true { bytes += Int64(values.fileSize ?? 0) }
    }
    guard bytes > 0 else { throw Failure.incomplete }
    value.bytes = bytes
    try writeRecord(value)
    return bytes
  }

  func remove(pending: URL? = nil, waiting: DispatchGroup? = nil) throws {
    let local = try? resolve(readRecord(), refresh: false)
    let entries = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
    for url in entries where url.pathExtension == "fps" {
      if let key = try? Data(contentsOf: url) {
        // Аннулируем именно этот ключ, даже если у пользователя есть другие уроки.
        let session = AVContentKeySession(keySystem: .fairPlayStreaming)
        waiting?.enter()
        session.invalidatePersistableContentKey(key, options: nil) { _, error in
          if let error {
            fairPlayLog.error("[MediaDownloads] Invalidation failed: \((error as NSError).code)")
          }
          session.expire()
          waiting?.leave()
        }
      }
      try? files.removeItem(at: url)
    }
    var failure: Error?
    for url in [local, pending, root].compactMap({ $0 }) where files.fileExists(atPath: url.path) {
      do { try files.removeItem(at: url) } catch { failure = error }
    }
    if let failure { throw failure }
  }

  enum Failure: Error { case missingKey, missingAsset, incomplete, invalidPlaylist, unsupported, unavailable }
}
