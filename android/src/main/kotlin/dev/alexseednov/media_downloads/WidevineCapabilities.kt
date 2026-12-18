package dev.alexseednov.media_downloads

import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaCrypto
import android.media.MediaDrm
import android.media.MediaFormat
import android.media.NotProvisionedException
import android.os.Build
import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import kotlin.concurrent.thread

/// Предварительная проверка поддержки AVC/AAC. Право на офлайн
/// подтверждает только выдача сохраняемой лицензии при скачивании.
object WidevineCapabilities {
    @Volatile private var checked = false

    @Synchronized
    fun checkOnce() {
        if (checked) return
        checked = true
        thread(name = "WidevineCheck") {
            if (!supportsDownload()) checked = false
        }
    }

    /// Подготовку устройства при первом запуске может выполнить сама Media3.
    fun supportsDownload(): Boolean = try {
        inspect()
    } catch (_: NotProvisionedException) {
        Log.i("MediaDownloads", "Widevine provisioning pending")
        checked = false
        true
    } catch (error: Exception) {
        Log.e("MediaDownloads", "Device check failed: ${error.javaClass.simpleName}")
        false
    }

    private fun inspect(): Boolean {
        if (!MediaDrm.isCryptoSchemeSupported(C.WIDEVINE_UUID, MimeTypes.VIDEO_MP4)) {
            Log.e("MediaDownloads", "Device: Widevine MP4 unsupported")
            return false
        }
        val drm = MediaDrm(C.WIDEVINE_UUID)
        try {
            val session = drm.openSession()
            try {
                val level = drm.getPropertyString("securityLevel")
                val crypto = MediaCrypto(C.WIDEVINE_UUID, session)
                try {
                    val codecs = MediaCodecList(MediaCodecList.ALL_CODECS)
                    val video = MediaFormat.createVideoFormat(MimeTypes.VIDEO_H264, 854, 480)
                    val audio = MediaFormat.createAudioFormat(MimeTypes.AUDIO_AAC, 48000, 2)
                    fun supports(format: MediaFormat, type: String): Boolean {
                        if (crypto.requiresSecureDecoderComponent(type)) {
                            format.setFeatureEnabled(MediaCodecInfo.CodecCapabilities.FEATURE_SecurePlayback, true)
                        }
                        return codecs.findDecoderForFormat(format) != null
                    }
                    val avc = supports(video, MimeTypes.VIDEO_H264)
                    val aac = supports(audio, MimeTypes.AUDIO_AAC)
                    val info = "Device: Widevine=$level session=open AVC480=$avc AAC=$aac"
                    if (avc && aac) Log.i("MediaDownloads", info) else Log.e("MediaDownloads", info)
                    return avc && aac
                } finally {
                    crypto.release()
                }
            } finally {
                drm.closeSession(session)
            }
        } finally {
            @Suppress("DEPRECATION")
            if (Build.VERSION.SDK_INT >= 28) drm.close() else drm.release()
        }
    }
}
