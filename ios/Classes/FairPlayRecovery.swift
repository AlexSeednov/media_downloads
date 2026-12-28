import Foundation

/// Переживает пересоздание AVPlayerItem при повторе. Повторное скачивание
/// того же урока создаёт другую ревизию со своим ключом.
public final class FairPlayRecovery {
  public init() {}

  public func needsRecovery(revision: UUID?) -> Bool {
    guard !rejected.isEmpty, let revision else { return false }
    return rejected.contains { $0.revision == revision }
  }

  struct Key: Hashable {
    let revision: UUID
    let identifier: Data
  }

  var rejected = Set<Key>()
  private var attempts: [Key: TimeInterval] = [:]

  /// Если ключей несколько,
  /// по ошибке AVPlayerItem нельзя определить, какой из них требуется заменить.
  func rejectIfNeeded(_ error: NSError, keys: Set<Key>) -> Bool {
    guard keys.count == 1, let key = keys.first else { return false }
    let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
    guard [error, cause].contains(where: {
      $0?.domain == "CoreMediaErrorDomain" && $0?.code == -42650
    }) else { return false }
    return rejected.insert(key).inserted
  }

  func begin(_ key: Key) -> Bool {
    let now = ProcessInfo.processInfo.systemUptime
    attempts = attempts.filter { now - $0.value < 30 }
    guard attempts[key] == nil else { return false }
    attempts[key] = now
    return true
  }
}
