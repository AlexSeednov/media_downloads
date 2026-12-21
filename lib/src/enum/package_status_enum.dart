/// Local media readiness. Only the platform DRM session can accept a key.
enum PackageStatusEnum {
  /// The package and locally stored license data are readable.
  ready,

  /// The package is confirmed absent.
  missing,

  /// The media data is incomplete.
  damaged,

  /// Keep the media for license recovery.
  keyMissing,

  /// Inconclusive. Preserve both media and license.
  unavailable,
}
