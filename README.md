**English** | [Русский](README.ru.md)

# media_downloads

A Flutter plugin for ordinary files, encrypted DASH with Widevine on Android and HLS with FairPlay on iOS. The host supplies the storage schema, account, access rules, license provider and player. It can use any dependency injection or logging framework.

## Native setup

- Android API 24+, Media3 1.9.1. Obtain `MediaDownloadsPlugin` from the foreground Flutter engine and call `enableWidevine(directoryName)` once. Keep the returned store. Its `offlineSource(id)` provides a manifest and a cache-only Media3 source factory for a secure player surface.
- iOS 15+, CocoaPods. Retain one `FairPlayDownloads(messenger:directoryName:makeSession:)` per foreground engine. Implement `FairPlayDownloadSession` using your license protocol. Save each persistable key to the provided package before calling `onSavedKey`. Load the local asset with `package(video:).location(video:)`. For external playback request separate streaming credentials through `streamingConfiguration(video:)`. Test on a physical device.

For FairPlay, `FairPlayLicenseSession` implements this protocol. Pass the server-specific exchange as an async closure accepting the license URL and SPC and returning the CKC. Share one `FairPlayRecovery` across playback retries. Check `needsRecovery(revision:)` before reopening the same download.
- The plugin registers the iOS background callback for `flutter_downloader`. Keep directory names stable between versions. Use a dedicated root for downloads. Removing all files deletes this directory recursively.

## Transfers

Create one `MediaDownloads<K, M>` per engine. Use a stable key K and metadata M identifying the owner and revision. Supply a dedicated directory per key, an ownership check, progress and result handlers, and database callbacks. Keep credentials out of metadata.

1. Call `prepare(pending: ...)` with stored pending file entries. Persist these with `savePending` and delete them with `clearPending`. The plugin reconciles background tasks on startup. For completed protected entries check `packageSize`. Only zero confirms absence. Keep the download if the result is null.
2. Call `start` with `FileDownload` or `ProtectedDownload`. The former returns after enqueue. Protected transfers run sequentially and return after saving. Only `onComplete` indicates success for both. An offline package ID must be unique and match `[A-Za-z0-9_-]{1,128}`. Resolve fresh HTTPS credentials in the queue. A failed license never starts an ordinary download.
3. In `save`, verify the supplied current-job callback just before committing. Use `cancel` for a pending item, `remove` with the saved package ID for a protected item and `removeAll` before switching accounts. Clear the corresponding host records. Call `dispose` on shutdown.

For protected downloads, pass a localized title with `ProtectedDownload(packageId, resolve, displayTitle: title)`. iOS can show it on the Lock Screen and in storage settings. A missing or blank title defaults to the app name. Keep sensitive data out of the title. Changing the title does not change the package ID or rename existing downloads.

## Local package validation

Call `inspectPackage(id)` before playback. A `ready` result confirms local data and readable key files. The DRM session must still accept the key. For `missing` or `damaged`, clean up the affected download and its license. Keep media on `keyMissing` or `unavailable`. A failed check never authorizes streaming.

On iOS the plugin checks `AVAssetCache.isPlayableOffline`, upgrades old bookmarks after successful resolution and stores a fallback path inside the app container. For key recovery, use `location(video:allowKeyRecovery: true)` to open the same local asset. Have the host verify current access and request a persistable key for the exact identifier provided by AVFoundation. Before saving, check that the original non-null `revision` still matches and that FairPlay accepted the replacement.

When FairPlay calls `contentKeySession(_:didUpdatePersistableContentKey:forContentKeyIdentifier:)`, save the updated key for the same identifier. For a completed download, pass the revision captured when opening the asset to `save(key:for:ifRevisionMatches:)`. A false result means that the original revision could not be verified. Discard that update. It does not renew the host’s access deadline.

## Offline access

```dart
final policy = OfflineAccessPolicy(
  lifetime: const Duration(days: 7),
  tolerance: const Duration(minutes: 5),
);
final clock = OfflineClock();
await clock.synchronize(serverUtc);
final approved = await clock.confirm();
final next = policy.advance(approved, await clock.read());
final remaining = policy.remaining(next);
```

Synchronize from the host's trusted server time. Call `confirm` only after download or successful online authorization. Persist the checkpoint separately for each item. On offline access persist the advanced checkpoint without renewing. If the elapsed clock is temporarily unavailable, require a connection and keep the previous checkpoint. Android reports the boot counter when available. On iOS a decrease in elapsed time can indicate a reboot.

A zero remaining duration requires verification. A null duration means the application deadline is disabled with `Duration.zero`. This setting still requires a confirmed checkpoint, valid ownership and a usable native license. The clock policy is a local safeguard. It cannot guarantee trusted time on a modified device.

## Checks

```bash
fvm flutter pub get
fvm flutter analyze
fvm flutter test
```

## License

The plugin is distributed under the [MIT License](LICENSE).
