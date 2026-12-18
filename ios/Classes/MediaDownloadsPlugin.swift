import Flutter
import flutter_downloader

public final class MediaDownloadsPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    FlutterDownloaderPlugin.setPluginRegistrantCallback { registry in
      guard !registry.hasPlugin("FlutterDownloaderPlugin"),
            let plugin = registry.registrar(forPlugin: "FlutterDownloaderPlugin") else { return }
      FlutterDownloaderPlugin.register(with: plugin)
    }
    let clock = FlutterMethodChannel(name: "media_downloads/clock", binaryMessenger: registrar.messenger())
    clock.setMethodCallHandler { call, result in
      guard call.method == "clock" else { result(FlutterMethodNotImplemented); return }
      // Монотонное время с учётом сна. Проверка выполняется только на устройстве.
      var scale = mach_timebase_info_data_t()
      guard mach_timebase_info(&scale) == KERN_SUCCESS, scale.denom > 0 else {
        result(nil)
        return
      }
      let milliseconds = Double(mach_continuous_time()) * Double(scale.numer) / Double(scale.denom) / 1_000_000
      result(["elapsed": Int64(milliseconds)])
    }
  }
}
