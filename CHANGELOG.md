## 0.0.3

- Handle cancellation from an iOS Live Activity through `onCanceled`. Clean up the partial FairPlay download and its key before allowing a retry.

## 0.0.2

- Add an optional `displayTitle` to `ProtectedDownload` for iOS Live Activities and storage settings. Missing or blank titles default to the app name. Existing package IDs and offline licenses remain valid.

## 0.0.1

- Release the plugin under the MIT License.
- Manage file transfers and encrypted media with a shared queue interface, progress callbacks, cancellation and per-item storage.
- Add cache-only Widevine playback sources, persistent FairPlay storage and host-provided license sessions.
- Add configurable offline deadlines, server time synchronization and monotonic clock checks.
