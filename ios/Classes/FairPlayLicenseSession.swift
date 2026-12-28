import AVFoundation
import OSLog

private let fairPlayLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "media_downloads", category: "FairPlay")

public final class FairPlayLicenseSession: NSObject, AVContentKeySessionDelegate, FairPlayDownloadSession {
  public enum Mode {
    case stream(URL, URL, URL)
    case download(URL, URL, FairPlayPackage)
    case offline(String, FairPlayDownloads)
  }

  private enum LicenseError: Error {
    case invalidIdentifier, invalidResponse, rejected, unavailable
  }

  public let session = AVContentKeySession(keySystem: .fairPlayStreaming)
  private var mode: Mode
  private let recovery: FairPlayRecovery?
  private let revision: UUID?
  /// Только идентификаторы сохраняемых ключей, переданных именно этому сеансу.
  private var persistableIdentifiers = Set<Data>()
  private var localRequests: [ObjectIdentifier: FairPlayRecovery.Key] = [:]
  /// AVPlayerItem может отклонить ключ уже после contentKeyRequestDidSucceed.
  private var submittedLocalKeys = Set<FairPlayRecovery.Key>()
  private var replacements: [ObjectIdentifier: (FairPlayRecovery.Key, Data)] = [:]
  private var observation: NSKeyValueObservation?
  public var onKeyFailure: ((String) -> Void)?
  public var onSavedKey: (() -> Void)?
  public var cancelled = false
  private let network = URLSession(configuration: .ephemeral)

  /// The application supplies only the provider-specific SPC/CKC representation.
  public typealias Exchange = (URL, Data) async throws -> Data
  private let exchange: Exchange

  public init(mode: Mode, recovery: FairPlayRecovery? = nil, exchange: @escaping Exchange) {
    self.exchange = exchange
    self.mode = mode
    self.recovery = recovery
    if case .offline(let video, let downloads) = mode {
      revision = downloads.package(video: video).revision
    } else {
      revision = nil
    }
    super.init()
    session.setDelegate(self, queue: .main)
  }

  /// AVPlayer уже прочитал мастер-плейлист. Следующий запрос ключа получит
  /// оба новых адреса одним обновлением на очереди делегата.
  public func renew(expected: String, manifest: URL, certificate: URL, license: URL) -> Bool {
    guard case .stream(let current, _, _) = mode, current.absoluteString == expected else {
      return false
    }
    mode = .stream(manifest, certificate, license)
    return true
  }

  public func observe(_ item: AVPlayerItem) {
    observation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
      guard item.status == .failed else { return }
      let error = item.error as NSError?
      let cause = error?.userInfo[NSUnderlyingErrorKey] as? NSError
      fairPlayLog.error("[FairPlay] AVPlayerItem failed \(error?.code ?? 0), underlying \(cause?.code ?? 0)")
      guard let self, case .offline = self.mode, let error else { return }
      // KVO вызывается и с фоновых очередей. Состояние лицензий принадлежит
      // главной очереди, как и делегат AVContentKeySession.
      DispatchQueue.main.async {
        guard !self.cancelled, self.recovery?.rejectIfNeeded(error, keys: self.submittedLocalKeys) == true
        else { return }
        fairPlayLog.info("[FairPlay] AVPlayer rejected saved key, recovery required")
      }
    }
  }

  public func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVContentKeyRequest) {
    if case .stream = mode {
      if let identifier = keyRequest.identifier as? String, identifier.hasPrefix("skd://") {
        FairPlayCapabilities.shared.checkPersistableRequest(identifier)
      }
      requestLicense(for: keyRequest)
      return
    }
    do {
      try keyRequest.respondByRequestingPersistableContentKeyRequestAndReturnError()
    } catch {
      // Внешний маршрут (AirPlay) не принимает ключ, привязанный к iPhone.
      // Отвечаем на исходный запрос онлайн, не заменяя ключ локального пакета.
      if case .offline = mode {
        fairPlayLog.info("[FairPlay] External playback requires a streaming key")
        requestLicense(for: keyRequest, streaming: true)
      } else {
        fail(keyRequest, stage: "persistable", error: error)
      }
    }
  }

  public func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVPersistableContentKeyRequest) {
    requestLicense(for: keyRequest)
  }

  public func contentKeySession(_ session: AVContentKeySession, didProvideRenewingContentKeyRequest keyRequest: AVContentKeyRequest) {
    contentKeySession(session, didProvide: keyRequest)
  }

  /// FairPlay уже заменил прежний ключ. Запрос лицензии и запуск загрузки
  /// здесь не нужны. Срок доступа к уроку по-прежнему подтверждает бэкенд.
  public func contentKeySession(_ session: AVContentKeySession, didUpdatePersistableContentKey data: Data,
                         forContentKeyIdentifier keyIdentifier: Any) {
    guard session === self.session, !cancelled else { return }
    do {
      let id = try identifier(keyIdentifier)
      guard persistableIdentifiers.contains(id) else { return }
      switch mode {
      case .stream:
        return
      case .download(_, _, let store):
        try store.save(key: data, for: id)
      case .offline(let video, let downloads):
        guard let revision else { return }
        let store = downloads.package(video: video)
        guard try store.save(key: data, for: id, ifRevisionMatches: revision) else { return }
        let key = FairPlayRecovery.Key(revision: revision, identifier: id)
        // Запоздалое подтверждение восстановления не должно вернуть старый ключ.
        replacements = replacements.filter { $0.value.0 != key }
        localRequests = localRequests.filter { $0.value != key }
        submittedLocalKeys.remove(key)
        recovery?.rejected.remove(key)
      }
      fairPlayLog.info("[FairPlay] Saved updated FairPlay key")
    } catch {
      let code = (error as NSError).code
      fairPlayLog.error("[FairPlay] FairPlay key update failed: \(code)")
      onKeyFailure?("update_key_\(code)")
    }
  }

  public func contentKeySession(_ session: AVContentKeySession, contentKeyRequest request: AVContentKeyRequest,
                         didFailWithError error: Error) {
    let id = ObjectIdentifier(request)
    if let key = localRequests.removeValue(forKey: id) {
      recovery?.rejected.insert(key)
    }
    replacements.removeValue(forKey: id)
    let code = (error as NSError).code
    fairPlayLog.error("[FairPlay] Key request failed, code=\(code)")
    onKeyFailure?("key_\(code)")
  }

  /// Сохраняем замену только после подтверждения FairPlay. Удаление загрузки
  /// или смена её версии во время запроса отменяют запись.
  public func contentKeySession(_ session: AVContentKeySession, contentKeyRequestDidSucceed request: AVContentKeyRequest) {
    let id = ObjectIdentifier(request)
    localRequests.removeValue(forKey: id)
    guard let (key, data) = replacements.removeValue(forKey: id),
          case .offline(let video, let downloads) = mode else { return }
    let store = downloads.package(video: video)
    guard !cancelled else { return }
    do {
      guard try store.save(key: data, for: key.identifier, ifRevisionMatches: key.revision) else { return }
      recovery?.rejected.remove(key)
      fairPlayLog.info("[FairPlay] Saved replacement offline key")
    } catch {
      fairPlayLog.error("[FairPlay] Replacement key write failed: \((error as NSError).code)")
    }
  }

  private func fail(_ request: AVContentKeyRequest, stage: String, error: Error) {
    let code = (error as NSError).code
    fairPlayLog.error("[FairPlay] FairPlay failed at \(stage, privacy: .public), code=\(code)")
    request.processContentKeyResponseError(error)
    onKeyFailure?("\(stage)_\(code)")
  }

  private func identifier(_ raw: Any?) throws -> Data {
    if let data = raw as? Data, !data.isEmpty { return data }
    guard let value = (raw as? URL)?.absoluteString ?? raw as? String else {
      throw LicenseError.invalidIdentifier
    }
    let id = value.hasPrefix("skd://") ? String(value.dropFirst(6)) : value
    guard !id.isEmpty else { throw LicenseError.invalidIdentifier }
    return Data(id.utf8)
  }

  private func providePersistableKey(_ key: Data, identifier: Data, to request: AVContentKeyRequest) {
    persistableIdentifiers.insert(identifier)
    request.processContentKeyResponse(AVContentKeyResponse(fairPlayStreamingKeyResponseData: key))
  }

  private func requestLicense(for keyRequest: AVContentKeyRequest, streaming: Bool = false) {
    Task { @MainActor in
      var stage = "identifier"
      do {
        let contentId = try identifier(keyRequest.identifier)
        var replacement: FairPlayRecovery.Key?
        let certificate: URL
        let license: URL
        switch mode {
        case .stream(_, let cert, let server), .download(let cert, let server, _):
          certificate = cert
          license = server
        case .offline(let video, let downloads) where streaming:
          stage = "streaming_config"
          (certificate, license) = try await downloads.streamingConfiguration(video: video)
        case .offline(let video, let downloads):
          stage = "offline_key"
          let store = downloads.package(video: video)
          let identity = revision.map { FairPlayRecovery.Key(revision: $0, identifier: contentId) }
          if identity.map({ recovery?.rejected.contains($0) == true }) != true {
            do {
              let key = try store.key(for: contentId)
              if !key.isEmpty {
                if let identity { submittedLocalKeys.insert(identity) }
                localRequests[ObjectIdentifier(keyRequest)] = identity
                providePersistableKey(key, identifier: contentId, to: keyRequest)
                return
              }
            } catch CocoaError.fileReadNoSuchFile {
              // Повторно запрашиваем только отсутствующий ключ. Ошибку чтения
              // защищённого хранилища пробрасываем без замены файла.
            }
          }
          stage = "offline_recovery"
          guard let identity, store.revision == identity.revision,
                keyRequest is AVPersistableContentKeyRequest,
                recovery?.begin(identity) == true else { throw LicenseError.unavailable }
          replacement = identity
          (certificate, license) = try await downloads.streamingConfiguration(video: video)
        }

        stage = "certificate"
        let certificateData = try await fetch(URLRequest(url: certificate))
        stage = "spc"
        let spc = try await keyRequest.makeStreamingContentKeyRequestData(
          forApp: certificateData, contentIdentifier: contentId,
          options: [AVContentKeyRequestProtocolVersionsKey: [1]]
        )
        stage = "license"
        let ckc = try await exchange(license, spc)
        guard !ckc.isEmpty else { throw LicenseError.invalidResponse }
        guard !cancelled else { throw CancellationError() }
        if let replacement, case .offline(let video, let downloads) = mode {
          stage = "restore_key"
          guard let persistent = keyRequest as? AVPersistableContentKeyRequest,
                downloads.package(video: video).revision == replacement.revision else {
            throw LicenseError.unavailable
          }
          let key = try persistent.persistableContentKey(fromKeyVendorResponse: ckc, options: nil)
          replacements[ObjectIdentifier(keyRequest)] = (replacement, key)
          providePersistableKey(key, identifier: contentId, to: keyRequest)
        } else if case .download(_, _, let store) = mode {
          stage = "save_key"
          guard let persistent = keyRequest as? AVPersistableContentKeyRequest else {
            throw LicenseError.invalidResponse
          }
          let key = try persistent.persistableContentKey(fromKeyVendorResponse: ckc, options: nil)
          try store.save(key: key, for: contentId)
          providePersistableKey(key, identifier: contentId, to: keyRequest)
          onSavedKey?()
        } else {
          keyRequest.processContentKeyResponse(AVContentKeyResponse(fairPlayStreamingKeyResponseData: ckc))
        }
      } catch {
        fail(keyRequest, stage: stage, error: error)
      }
    }
  }

  private func fetch(_ originalRequest: URLRequest) async throws -> Data {
    var request = originalRequest
    request.timeoutInterval = 15
    let (data, response) = try await network.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
      if let status = (response as? HTTPURLResponse)?.statusCode {
        fairPlayLog.error("[FairPlay] FairPlay server HTTP \(status)")
      }
      throw LicenseError.rejected
    }
    return data
  }
}
