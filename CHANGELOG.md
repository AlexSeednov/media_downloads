## 0.0.5

- Add FairPlayLicenseSession with a provider-supplied license exchange, revision-aware key recovery, and a separate streaming request for external playback.

## 0.0.4

- Upgrade legacy iOS bookmarks on first successful resolution, refresh stale bookmarks and recover HLS downloads by their container-relative path.
- Validate offline media at download completion and before playback. Distinguish missing media, confirmed damage, missing keys and inconclusive checks through `inspectPackage`. Reserve a zero `packageSize` for confirmed absence.
- Allow a host to request a new FairPlay key for the same local asset. Add `save(key:for:ifRevisionMatches:)` to discard late license responses and system key updates after deletion or replacement.

## 0.0.3

- Handle cancellation from an iOS Live Activity through `onCanceled`. Clean up the partial FairPlay download and its key before allowing a retry.

## 0.0.2

- Add an optional `displayTitle` to `ProtectedDownload` for iOS Live Activities and storage settings. Missing or blank titles default to the app name. Existing package IDs and offline licenses remain valid.

## 0.0.1

- Release the plugin under the MIT License.
- Manage file transfers and encrypted media with a shared queue interface, progress callbacks, cancellation and per-item storage.
- Add cache-only Widevine playback sources, persistent FairPlay storage and host-provided license sessions.
- Add configurable offline deadlines, server time synchronization and monotonic clock checks.
