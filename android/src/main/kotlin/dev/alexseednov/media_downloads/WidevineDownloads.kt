package dev.alexseednov.media_downloads

import android.content.Context
import android.media.MediaDrm
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.util.Log
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.NoOpCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import androidx.media3.exoplayer.dash.DashMediaSource
import androidx.media3.exoplayer.dash.DashUtil
import androidx.media3.exoplayer.dash.offline.DashDownloader
import androidx.media3.exoplayer.drm.DefaultDrmSessionManager
import androidx.media3.exoplayer.drm.DrmSessionEventListener
import androidx.media3.exoplayer.drm.FrameworkMediaDrm
import androidx.media3.exoplayer.drm.LocalMediaDrmCallback
import androidx.media3.exoplayer.drm.OfflineLicenseHelper
import androidx.media3.exoplayer.source.MediaSource
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Executors

/// Раздельные каталоги не дают отмене одного урока удалить соседний.
@UnstableApi
class WidevineDownloads internal constructor(
    private val context: Context, messenger: BinaryMessenger, directoryName: String,
) {
    private val channel = MethodChannel(messenger, "media_downloads/drm")
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    // Проверка открываемого урока не должна ждать загрузки соседнего.
    private val reader = Executors.newSingleThreadExecutor()
    private val base = File(context.noBackupFilesDir, directoryName)
    private val packages = java.util.concurrent.ConcurrentHashMap<String, Package>()
    private val validId = Regex("[A-Za-z0-9_-]{1,128}")
    @Volatile private var active: Pair<String, DashDownloader>? = null
    @Volatile private var generation = 0
    @Volatile private var loading: String? = null

    private fun storage(id: String): Package {
        require(validId.matches(id))
        return synchronized(packages) { packages.getOrPut(id) { Package(File(base, id)) } }
    }

    private fun erase(id: String) = synchronized(packages) {
        val item = storage(id)
        packages.remove(id)
        item.remove()
    }

    private fun eraseAll() = synchronized(packages) {
        for (dir in base.listFiles().orEmpty()) {
            if (dir.isDirectory && validId.matches(dir.name)) erase(dir.name)
        }
        // Совместимость с хранилищем одной лицензии в корне.
        Package(base).remove()
    }

    init {
        channel.setMethodCallHandler { call, result ->
            val id = call.arguments as? String
            if (call.method == "removeAll" || (call.method == "remove" && id == loading)) {
                generation++
                active?.second?.cancel()
            }
            if (call.method == "download") loading = call.argument<String>("video")
            val ticket = generation
            val executor = if (call.method == "inspect") reader else worker
            executor.execute {
                try {
                    val value: Any? = when (call.method) {
                        "status" -> storage(requireNotNull(id)).inspect(id).second
                        "inspect" -> synchronized(packages) {
                            if (loading == id || ticket != generation) "unavailable"
                            else storage(requireNotNull(id)).inspect(id, playback = true).first
                        }
                        "check" -> WidevineCapabilities.supportsDownload()
                        "download" -> {
                            val video = requireNotNull(call.argument<String>("video"))
                            check(ticket == generation)
                            erase(video)
                            storage(video).download(call, ticket)
                        }
                        "remove" -> { erase(requireNotNull(id)); null }
                        "removeAll" -> { eraseAll(); null }
                        else -> { result.notImplemented(); return@execute }
                    }
                    result.success(value)
                } catch (error: Exception) {
                    val reason = generateSequence<Throwable>(error) { it.cause }
                        .take(4).joinToString("/") { it.javaClass.simpleName }
                    if (ticket == generation) Log.e("MediaDownloads", "${call.method} failed: $reason")
                    result.error(reason, null, null)
                } finally {
                    if (call.method == "download") loading = null
                }
            }
        }
    }

    class OfflineSource(
        val manifest: String,
        val mediaSourceFactory: MediaSource.Factory,
    )

    fun offlineSource(id: String): OfflineSource = storage(id).offlineSource(id)

    internal fun close() {
        channel.setMethodCallHandler(null)
        generation++
        active?.second?.cancel()
        reader.shutdown()
        worker.execute {
            synchronized(packages) {
                packages.values.forEach { it.close() }
                packages.clear()
            }
        }
        worker.shutdown()
    }

    private inner class Package(private val root: File) {
        private val marker = File(root, "complete")
        private val keyFile = File(root, "license")
        private val http = DefaultHttpDataSource.Factory()
        private val cacheDelegate = lazy {
            SimpleCache(File(root, "dash"), NoOpCacheEvictor(), StandaloneDatabaseProvider(context))
        }
        private val cache by cacheDelegate

        /// Для загрузки и чтения манифеста используем одинаковый ключ без токена.
        private fun source(online: Boolean) = CacheDataSource.Factory()
            .setCache(cache)
            .setCacheKeyFactory { spec ->
                val uri = spec.uri
                val key = if (uri.path?.endsWith(".mpd") == true) {
                    uri.buildUpon().clearQuery().build().toString()
                } else uri.toString()
                android.util.Base64.encodeToString(
                    MessageDigest.getInstance("SHA-256").digest(key.toByteArray()),
                    android.util.Base64.NO_WRAP,
                )
            }
            .setUpstreamDataSourceFactory(if (online) http else null)

        // File.exists() не отличает удаление от отказа в доступе.
        private fun absent(file: File): Boolean = try {
            Os.stat(file.absolutePath)
            false
        } catch (error: ErrnoException) {
            if (error.errno != OsConstants.ENOENT) throw error
            true
        }

        fun inspect(video: String, playback: Boolean = false): Pair<String, Long?> {
            if (absent(root)) return "missing" to 0L
            if (absent(marker)) return "unavailable" to null
            val record = marker.readLines()
            if (record.size != 3 || record[0] != video) return "unavailable" to null
            val expected = record[2].toLongOrNull() ?: return "unavailable" to null
            if (expected <= 0) return "unavailable" to null
            if (absent(File(root, "dash"))) return "missing" to 0L
            cache.checkInitialization()
            val bytes = cache.cacheSpace
            if (bytes < expected) return "damaged" to null
            if (absent(keyFile) || keyFile.readBytes().isEmpty()) return "keyMissing" to null
            if (playback) {
                DashUtil.loadManifest(source(false).createDataSource(), Uri.parse(record[1]))
            }
            return "ready" to bytes
        }

        fun download(call: MethodCall, ticket: Int): Long {
            val video = requireNotNull(call.argument<String>("video"))
            val id = requireNotNull(call.argument<Number>("id"))
            val manifest = Uri.parse(requireNotNull(call.argument<String>("manifest")))
            val license = requireNotNull(call.argument<String>("license"))
            check(ticket == generation)
            root.mkdirs()
            try {
                val data = source(true)
                val mpd = DashUtil.loadManifest(data.createDataSource(), manifest)
                val format = requireNotNull(
                    DashUtil.loadFormatWithDrmInitData(data.createDataSource(), mpd.getPeriod(0)),
                )
                check(ticket == generation)
                val helper = OfflineLicenseHelper.newWidevineInstance(
                    license, true, http, DrmSessionEventListener.EventDispatcher(),
                )
                try {
                    val key = helper.downloadLicense(format)
                    check(key.isNotEmpty())
                    keyFile.writeBytes(key)
                    val remaining = helper.getLicenseDurationRemainingSec(key)
                    check(remaining.first > 0 && remaining.second > 0)
                    Log.i("MediaDownloads", "Offline license accepted and restored")
                } finally {
                    helper.release()
                }
                val item = MediaItem.Builder().setUri(manifest).setMimeType(MimeTypes.APPLICATION_MPD).build()
                val downloader = DashDownloader(item, data)
                active = video to downloader
                check(ticket == generation)
                var lastPercent = -1
                downloader.download { _, _, percent ->
                    if (percent.isFinite() && percent >= 0 && percent.toInt() > lastPercent) {
                        lastPercent = percent.toInt()
                        main.post {
                            if (ticket == generation) channel.invokeMethod(
                                "progress", mapOf("id" to id, "progress" to percent / 100.0),
                            )
                        }
                    }
                }
                check(ticket == generation && cache.cacheSpace > 0)
                val base = manifest.buildUpon().clearQuery().build()
                marker.writeText("$video\n$base\n${cache.cacheSpace}")
                check(inspect(video, playback = true).first == "ready")
                return cache.cacheSpace
            } catch (error: Exception) {
                remove()
                throw error
            } finally {
                active = null
            }
        }

        fun remove() {
            if (!root.exists()) return
            marker.delete()
            if (keyFile.isFile) {
                try {
                    val key = keyFile.readBytes()
                    if (Build.VERSION.SDK_INT >= 29) {
                        MediaDrm(C.WIDEVINE_UUID).use { it.removeOfflineLicense(key) }
                    } else {
                        @Suppress("DEPRECATION")
                        val drm = MediaDrm(C.WIDEVINE_UUID)
                        try {
                            // На старых API запрос освобождения делает лицензию непригодной.
                            drm.getKeyRequest(key, null, null, MediaDrm.KEY_TYPE_RELEASE, null)
                        } finally {
                            @Suppress("DEPRECATION")
                            drm.release()
                        }
                    }
                } catch (error: Exception) {
                    Log.e("MediaDownloads", "License removal: ${error.javaClass.simpleName}")
                } finally {
                    // Приложение не должно сохранять локальный доступ даже
                    // при отказе системного модуля Widevine.
                    if (!keyFile.delete()) Log.e("MediaDownloads", "Cannot remove license handle")
                }
            }
            close()
            if (!File(root, "dash").deleteRecursively()) Log.e("MediaDownloads", "Cannot remove cache")
            if (!keyFile.exists()) root.delete()
        }

        /// Локальному источнику не передаём ни HTTP-загрузчик, ни сервер
        /// лицензий. Пропуск в кеше не должен маскироваться запросом в сеть.
        fun offlineSource(id: String): OfflineSource {
            val record = marker.readLines()
            require(record.size == 3 && id == record[0])
            val manager = DefaultDrmSessionManager.Builder()
                .setUuidAndExoMediaDrmProvider(C.WIDEVINE_UUID, FrameworkMediaDrm.DEFAULT_PROVIDER)
                .build(LocalMediaDrmCallback(byteArrayOf()))
            manager.setMode(DefaultDrmSessionManager.MODE_PLAYBACK, keyFile.readBytes())
            val factory = DashMediaSource.Factory(source(false)).setDrmSessionManagerProvider { manager }
            return OfflineSource(record[1], factory)
        }

        fun close() {
            if (cacheDelegate.isInitialized()) cache.release()
        }
    }
}
