import AVFoundation
import Flutter
import OSLog

private let fairPlayLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "media_downloads", category: "FairPlay")

/// The host owns the license exchange. Save a persistable key before notifying the transfer.
public protocol FairPlayDownloadSession: AnyObject {
  var session: AVContentKeySession { get }
  var onSavedKey: (() -> Void)? { get set }
  var onKeyFailure: ((String) -> Void)? { get set }
  var cancelled: Bool { get set }
}

/// При загрузке сначала запрашиваем сохраняемый ключ. При воспроизведении
/// локального пакета ключ остаётся на устройстве. AirPlay запрашивает свой.
public final class FairPlayDownloads: NSObject, AVAssetDownloadDelegate {
  private let channel: FlutterMethodChannel
  private let base: URL
  private let makeSession: (URL, URL, FairPlayPackage) -> FairPlayDownloadSession
  // Один объект знает все ключи, выданные за время этой загрузки.
  private var activePackage: FairPlayPackage?

  public func package(video: String) -> FairPlayPackage {
    FairPlayPackage(base: base, video: video)
  }
  private var download: AVAssetDownloadTask?
  private var asset: AVURLAsset?
  private var keys: FairPlayDownloadSession?
  private var transfer: AVAssetDownloadURLSession?
  private var reply: FlutterResult?
  private var pending: URL?
  private var video = ""
  private var job = 0
  private var generation = 0
  private var preparation: Task<Void, Never>?
  private var observation: NSKeyValueObservation?

  public init(messenger: FlutterBinaryMessenger, directoryName: String = "FairPlay",
              makeSession: @escaping (URL, URL, FairPlayPackage) -> FairPlayDownloadSession) {
    precondition(directoryName.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil)
    self.makeSession = makeSession
    base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(directoryName, isDirectory: true)
    channel = FlutterMethodChannel(name: "media_downloads/drm", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  /// Ссылки выдаёт тот же репозиторий, что при сетевом воспроизведении.
  /// Не пишем их в метаданные загрузки: у них ограниченный срок действия.
  @MainActor
  public func streamingConfiguration(video: String) async throws -> (URL, URL) {
    try await withCheckedThrowingContinuation { continuation in
      channel.invokeMethod("streamingFairPlay", arguments: video) { response in
        guard let config = response as? [String: String],
              let certificate = config["certificate"].flatMap(URL.init(string:)),
              let license = config["license"].flatMap(URL.init(string:)) else {
          continuation.resume(throwing: FairPlayPackage.Failure.unavailable)
          return
        }
        continuation.resume(returning: (certificate, license))
      }
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "check":
      let supported = FairPlayCapabilities.shared.supported
      if supported {
        fairPlayLog.info("[MediaDownloads] FairPlay download device check passed")
      } else {
        fairPlayLog.error("[MediaDownloads] FairPlay download unsupported on simulator or codec unavailable")
      }
      result(supported)
    case "status":
      guard let id = call.arguments as? String else { result(nil); return }
      result(package(video: id).size(video: id))
    case "inspect":
      guard let id = call.arguments as? String else { result(nil); return }
      result(package(video: id).status(video: id).rawValue)
    case "remove", "removeAll":
      let id = call.arguments as? String
      let all = call.method == "removeAll"
      let waiting = DispatchGroup()
      let cancel = all || id == video
      let location = cancel ? pending : nil
      if cancel { finish(FlutterError(code: "cancelled", message: nil, details: nil)) }
      do {
        if all {
          if let location, FileManager.default.fileExists(atPath: location.path) {
            try? FileManager.default.removeItem(at: location)
          }
          try FairPlayPackage.removeAll(base: base, waiting: waiting)
        } else if let id {
          try package(video: id).remove(pending: location, waiting: waiting)
        }
        waiting.notify(queue: .main) { result(nil) }
      } catch {
        result(FlutterError(code: "remove_\((error as NSError).code)", message: nil, details: nil))
      }
    case "download":
      guard reply == nil, let args = call.arguments as? [String: Any],
            let video = args["video"] as? String, let id = args["id"] as? Int,
            let manifest = (args["manifest"] as? String).flatMap(URL.init(string:)),
            let certificate = (args["certificate"] as? String).flatMap(URL.init(string:)),
            let license = (args["license"] as? String).flatMap(URL.init(string:)),
            FairPlayCapabilities.shared.supported else {
        result(FlutterError(code: "unavailable", message: nil, details: nil))
        return
      }
      self.video = video
      job = id
      reply = result
      generation += 1
      let ticket = generation
      let store = package(video: video)
      activePackage = store
      do {
        try store.remove()
        try store.prepare()
        let asset = AVURLAsset(url: manifest)
        self.asset = asset
        let keys = makeSession(certificate, license, store)
        self.keys = keys
        keys.onKeyFailure = { [weak self] reason in self?.fail(reason, ticket: ticket) }
        // iOS показывает название в Live Activity и в настройках хранилища.
        // Захватываем его для этой задачи, пока ожидаем сохранения ключа.
        let title = args["title"] as? String
          ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
          ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
          ?? "Video"
        keys.onSavedKey = { [weak self] in self?.startTransfer(ticket: ticket, title: title) }
        keys.session.addContentKeyRecipient(asset)
        preparation = Task { @MainActor [weak self] in
          do {
            let identifier = try await Self.keyIdentifier(manifest)
            guard self?.generation == ticket, self?.download == nil else { return }
            keys.session.processContentKeyRequest(withIdentifier: identifier, initializationData: nil, options: nil)
          } catch {
            self?.fail("playlist_\((error as NSError).code)", ticket: ticket)
          }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
          if self?.download == nil { self?.fail("key_timeout", ticket: ticket) }
        }
      } catch {
        fail("prepare_\((error as NSError).code)", ticket: ticket)
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Первый вариант HLS. Остальные ключи запрашивает сама AVFoundation.
  private static func keyIdentifier(_ url: URL) async throws -> String {
    var next = url
    for _ in 0..<2 {
      let (data, response) = try await URLSession.shared.data(for: URLRequest(url: next, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
      guard (response as? HTTPURLResponse)?.statusCode == 200,
            let text = String(data: data, encoding: .utf8) else { throw FairPlayPackage.Failure.invalidPlaylist }
      let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
      for line in lines where line.contains("com.apple.streamingkeydelivery") {
        if let start = line.range(of: "URI=\"skd://"),
           let end = line[start.upperBound...].firstIndex(of: "\"") {
          return "skd://" + line[start.upperBound..<end]
        }
      }
      guard let variant = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
            let child = URL(string: variant, relativeTo: response.url)?.absoluteURL,
            child.scheme == "https" else { break }
      next = child
    }
    throw FairPlayPackage.Failure.invalidPlaylist
  }

  private func startTransfer(ticket: Int, title: String) {
    guard generation == ticket, let asset, download == nil else { return }
    let config = URLSessionConfiguration.background(withIdentifier: "\(Bundle.main.bundleIdentifier ?? "media_downloads").fairplay.\(UUID().uuidString)")
    let session = AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: self, delegateQueue: .main)
    transfer = session
    let settings = AVAssetDownloadConfiguration(asset: asset, title: title)
    let task = session.makeAssetDownloadTask(downloadConfiguration: settings)
    download = task
    observation = task.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
      let fraction = progress.fractionCompleted
      DispatchQueue.main.async {
        guard let self, self.generation == ticket, fraction.isFinite else { return }
        self.channel.invokeMethod("progress", arguments: ["id": self.job, "progress": fraction])
      }
    }
    task.resume()
  }

  public func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
    if download === assetDownloadTask { pending = location }
  }

  public func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
    if download === assetDownloadTask { pending = location }
  }

  public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard task === download, let store = activePackage else { return }
    if let error = error as NSError? {
      // Отмена с Live Activity имеет отдельный код. Сбои URLSession
      // (включая прерванные сетевые запросы) остаются ошибками загрузки.
      if error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
        let cleanup = DispatchGroup()
        do {
          try store.remove(pending: pending, waiting: cleanup)
        } catch {
          fairPlayLog.error("[MediaDownloads] Cancellation cleanup failed: \((error as NSError).code)")
        }
        finish(FlutterError(code: "user_cancelled", message: nil, details: nil), after: cleanup)
      } else {
        fail("transfer_\(error.code)", ticket: generation)
      }
      return
    }
    guard let location = pending else { fail("missing_package", ticket: generation); return }
    do {
      let bytes = try store.complete(video: video, location: location)
      fairPlayLog.info("[MediaDownloads] HLS package and offline key saved")
      finish(bytes)
    } catch {
      fail("finalize_\((error as NSError).code)", ticket: generation)
    }
  }

  private func fail(_ reason: String, ticket: Int) {
    guard generation == ticket, reply != nil else { return }
    fairPlayLog.error("[MediaDownloads] FairPlay download failed at \(reason, privacy: .public)")
    let location = pending
    let store = activePackage
    finish(FlutterError(code: reason, message: nil, details: nil))
    try? store?.remove(pending: location)
  }

  private func finish(_ value: Any?, after cleanup: DispatchGroup? = nil) {
    generation += 1
    preparation?.cancel()
    preparation = nil
    keys?.cancelled = true
    keys = nil
    observation = nil
    transfer?.invalidateAndCancel()
    transfer = nil
    download = nil
    asset = nil
    activePackage = nil
    pending = nil
    let callback = reply
    reply = nil
    if let cleanup {
      // Очередь может сразу повторно запустить этот же урок.
      cleanup.notify(queue: .main) { callback?(value) }
    } else {
      callback?(value)
    }
  }
}

/// Проверяем только возможности устройства. Не переводим запрос самого
/// плеера в офлайн-режим и не запрашиваем вторую лицензию у сервера.
public final class FairPlayCapabilities: NSObject, AVContentKeySessionDelegate {
  public static let shared = FairPlayCapabilities()
  private let queue = DispatchQueue(label: "media_downloads.fairplay.capabilities")
  private var probe: AVContentKeySession?
  private var checked = false
  private var canRequestPersistableKey = false

  public var supported: Bool {
    #if targetEnvironment(simulator)
    return false
    #else
    return AVURLAsset.isPlayableExtendedMIMEType("video/mp4; codecs=\"avc1.4D401F,mp4a.40.2\"")
    #endif
  }

  public func check() {
    queue.async {
      guard !self.checked else { return }
      self.checked = true
      if self.supported {
        fairPlayLog.info("[MediaDownloads] Device supports AVC/AAC, FairPlay pending")
      } else {
        fairPlayLog.error("[MediaDownloads] FairPlay unavailable on simulator or codec unsupported")
      }
    }
  }

  public func checkPersistableRequest(_ identifier: String) {
    #if !targetEnvironment(simulator)
    queue.async {
      guard self.probe == nil, !self.canRequestPersistableKey else { return }
      let session = AVContentKeySession(keySystem: .fairPlayStreaming)
      self.probe = session
      session.setDelegate(self, queue: self.queue)
      session.processContentKeyRequest(withIdentifier: identifier, initializationData: nil, options: nil)
      self.queue.asyncAfter(deadline: .now() + 10) { [weak session] in
        if let session { self.finish(session, supported: false) }
      }
    }
    #endif
  }

  public func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVContentKeyRequest) {
    guard session === probe else { return }
    do {
      try keyRequest.respondByRequestingPersistableContentKeyRequestAndReturnError()
    } catch {
      finish(session, supported: false)
    }
  }

  public func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVPersistableContentKeyRequest) {
    finish(session, supported: keyRequest.canProvidePersistableContentKey)
  }

  private func finish(_ session: AVContentKeySession, supported: Bool) {
    guard session === probe else { return }
    canRequestPersistableKey = supported
    if supported {
      fairPlayLog.info("[MediaDownloads] Persistable request available")
    } else {
      fairPlayLog.error("[MediaDownloads] Persistable request unavailable")
    }
    probe = nil
    session.expire()
  }
}
