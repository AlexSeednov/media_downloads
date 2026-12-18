package dev.alexseednov.media_downloads

import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import androidx.media3.common.util.UnstableApi
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel

/// One cache owner per foreground engine. Background engines only need a clock.
@UnstableApi
class MediaDownloadsPlugin : FlutterPlugin {
    private lateinit var binding: FlutterPlugin.FlutterPluginBinding
    private lateinit var clock: MethodChannel
    private var downloads: WidevineDownloads? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        this.binding = binding
        clock = MethodChannel(binding.binaryMessenger, "media_downloads/clock")
        clock.setMethodCallHandler { call, result ->
            if (call.method != "clock") return@setMethodCallHandler result.notImplemented()
            val boot = if (Build.VERSION.SDK_INT >= 24) runCatching {
                Settings.Global.getInt(binding.applicationContext.contentResolver, Settings.Global.BOOT_COUNT)
            }.getOrNull() else null
            result.success(mapOf("elapsed" to SystemClock.elapsedRealtime(), "boot" to boot))
        }
    }

    fun enableWidevine(directoryName: String = "widevine"): WidevineDownloads {
        require(directoryName.matches(Regex("[A-Za-z0-9_-]+")))
        return downloads ?: WidevineDownloads(
            binding.applicationContext, binding.binaryMessenger, directoryName,
        ).also { downloads = it }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        clock.setMethodCallHandler(null)
        downloads?.close()
        downloads = null
    }
}
