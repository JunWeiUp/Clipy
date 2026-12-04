package com.clipyclone.clipy_android

import android.appwidget.AppWidgetManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import io.flutter.embedding.engine.FlutterEngine
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.lang.ref.WeakReference

/**
 * Single registry for sync-critical MethodChannels.
 *
 * Hard rules (headless / force-kill):
 * - Register [storage], [clipboard], [notifications], [sync_service] on the
 *   Application-cached engine — never only in [MainActivity].
 * - Do **not** clear the NLS MethodChannel in Activity.onDestroy while the
 *   engine stays alive (posts would only hit NativePendingPostStore).
 * - [MainActivity] may attach UI-only handlers (settings, installed apps) via
 *   [attachActivityHandlers]; it must not steal storage/NLS ownership away
 *   from this registry without re-binding NLS to the same live channel.
 *
 * See docs/PROTOCOL.md § Headless Android.
 */
object PlatformChannels {
    private const val TAG = "PlatformChannels"

    const val STORAGE = ClipyApplication.STORAGE_CHANNEL
    const val CLIPBOARD = ClipyApplication.CLIPBOARD_CHANNEL
    const val NOTIFICATIONS = ClipyApplication.NOTIFICATIONS_CHANNEL
    const val SYNC_SERVICE = ClipyApplication.SYNC_SERVICE_CHANNEL
    const val SYNC_CRYPTO = ClipyApplication.SYNC_CRYPTO_CHANNEL
    const val WIDGET = ClipyApplication.WIDGET_CHANNEL

    @Volatile
    private var notificationsChannel: MethodChannel? = null

    @Volatile
    private var lastSoftRebindMs: Long = 0L
    private const val SOFT_REBIND_THROTTLE_MS = 30_000L

    private val mainHandler = Handler(Looper.getMainLooper())

    fun registerAll(app: ClipyApplication, engine: FlutterEngine) {
        TransferNotifications.register(app, engine)
        registerStorage(app, engine)
        registerClipboard(app, engine)
        registerNotifications(app, engine)
        registerSyncService(app, engine)
        registerSyncCrypto(engine)
        registerWidget(app, engine)
        Log.i(TAG, "registerAll: storage/clipboard/notifications/sync_service/sync_crypto/widget")
    }

    /**
     * Merge Activity-only notification methods into the existing channel handler
     * without clearing NLS ownership or strongly retaining a destroyed Activity.
     */
    fun attachActivityHandlers(activity: MainActivity, engine: FlutterEngine) {
        val app = activity.application as ClipyApplication
        val activityRef = WeakReference(activity)
        val notif = notificationsChannel
            ?: MethodChannel(engine.dartExecutor.binaryMessenger, NOTIFICATIONS).also {
                notificationsChannel = it
                ClipyNotificationListenerService.setMethodChannel(it)
            }
        notif.setMethodCallHandler { call, result ->
            if (handleNotificationCore(app, call, result)) {
                return@setMethodCallHandler
            }
            when (call.method) {
                "openListenerSettings" -> {
                    val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    val ctx: Context = activityRef.get()?.takeUnless { it.isDestroyed } ?: app
                    ctx.startActivity(intent)
                    result.success(null)
                }
                "openNotification" -> {
                    val packageName = call.argument<String>("packageName")
                    val notificationKey = call.argument<String>("notificationKey")
                    val listener = ClipyNotificationListenerService.instance
                    if (listener != null && packageName != null) {
                        try {
                            listener.openNotification(packageName, notificationKey)
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("OPEN_FAILED", e.message, null)
                        }
                    } else {
                        result.error("NO_LISTENER", "NotificationListenerService not running", null)
                    }
                }
                "getInstalledApps" -> {
                    val act = activityRef.get()?.takeUnless { it.isDestroyed }
                    if (act == null) {
                        result.error("NO_ACTIVITY", "Activity not available", null)
                        return@setMethodCallHandler
                    }
                    Thread {
                        try {
                            val apps = act.getInstalledAppsListPublic()
                            mainHandler.post { result.success(apps) }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("GET_APPS_FAILED", e.message, null)
                            }
                        }
                    }.start()
                }
                "requestListenerRebind" -> {
                    val force = call.argument<Boolean>("force") ?: false
                    if (isNotificationListenerEnabled(app)) {
                        if (force) {
                            ClipyNotificationListenerService.forceReconnect(app, reason = "flutter")
                        } else {
                            requestSoftRebindThrottled(app, reason = "activity")
                        }
                    }
                    result.success(null)
                }
                "openOemAutostartSettings" -> {
                    val act = activityRef.get()?.takeUnless { it.isDestroyed }
                    result.success(act?.openOemAutostartSettingsPublic() ?: false)
                }
                else -> result.notImplemented()
            }
        }

        // Keep NLS pointed at this channel (same instance as Application when possible).
        ClipyNotificationListenerService.setMethodChannel(notif)
    }

    /**
     * Restores headless Application-scoped handlers when [MainActivity] is
     * destroyed so the surviving engine never leaks or invokes a dead Activity.
     */
    fun detachActivityHandlers(app: ClipyApplication, engine: FlutterEngine) {
        registerClipboard(app, engine)
        val notif = notificationsChannel
            ?: MethodChannel(engine.dartExecutor.binaryMessenger, NOTIFICATIONS).also {
                notificationsChannel = it
            }
        notif.setMethodCallHandler { call, result ->
            if (!handleNotificationCore(app, call, result)) {
                result.notImplemented()
            }
        }
        ClipyNotificationListenerService.setMethodChannel(notif)
    }

    private fun requestSoftRebindThrottled(app: ClipyApplication, reason: String) {
        val now = System.currentTimeMillis()
        if (now - lastSoftRebindMs < SOFT_REBIND_THROTTLE_MS) return
        lastSoftRebindMs = now
        ClipyNotificationListenerService.softRebind(app, reason = reason)
    }

    private fun registerStorage(app: ClipyApplication, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, STORAGE)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getAppVersion" -> {
                        @Suppress("DEPRECATION")
                        val info = app.packageManager.getPackageInfo(app.packageName, 0)
                        @Suppress("DEPRECATION")
                        val build = if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()
                        result.success(mapOf("version" to (info.versionName ?: ""), "build" to build.toString()))
                    }
                    "getAppStorageDirectory" -> result.success(app.filesDir.absolutePath)
                    "getDownloadsDirectory" -> {
                        val downloads = Environment.getExternalStoragePublicDirectory(
                            Environment.DIRECTORY_DOWNLOADS,
                        )
                        if (downloads != null) {
                            result.success(downloads.absolutePath)
                        } else {
                            result.error("NOT_FOUND", "Downloads directory not found", null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun registerClipboard(app: ClipyApplication, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, CLIPBOARD)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setText" -> {
                        val text = call.argument<String>("text") ?: ""
                        mainHandler.post {
                            result.success(app.setClipboardText(text))
                        }
                    }
                    "startMonitoring", "stopMonitoring" -> result.success(null)
                    else -> result.notImplemented()
                }
            }
    }

    private fun registerNotifications(app: ClipyApplication, engine: FlutterEngine) {
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, NOTIFICATIONS)
        notificationsChannel = channel
        ClipyNotificationListenerService.setMethodChannel(channel)
        channel.setMethodCallHandler { call, result ->
            if (!handleNotificationCore(app, call, result)) {
                result.notImplemented()
            }
        }
    }

    /** @return true if handled */
    private fun handleNotificationCore(
        app: ClipyApplication,
        call: MethodCall,
        result: MethodChannel.Result,
    ): Boolean {
        when (call.method) {
            "drainNativePendingPosts" -> {
                try {
                    result.success(NativePendingPostStore.drainAll(app))
                } catch (e: Exception) {
                    result.error("DRAIN_FAILED", e.message, null)
                }
                return true
            }
            "dismissNotification" -> {
                val packageName = call.argument<String>("packageName")
                val notificationKey = call.argument<String>("notificationKey")
                val listener = ClipyNotificationListenerService.instance
                if (listener != null && packageName != null) {
                    try {
                        listener.dismissNotification(packageName, notificationKey)
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("DISMISS_FAILED", e.message, null)
                    }
                } else {
                    result.error("NO_LISTENER", "NotificationListenerService not running", null)
                }
                return true
            }
            "clearAllNotifications" -> {
                val listener = ClipyNotificationListenerService.instance
                if (listener != null) {
                    try {
                        listener.clearAllNotifications()
                        result.success(null)
                    } catch (e: Exception) {
                        result.error("CLEAR_FAILED", e.message, null)
                    }
                } else {
                    result.error("NO_LISTENER", "NotificationListenerService not running", null)
                }
                return true
            }
            "refreshActiveNotifications" -> {
                val listener = ClipyNotificationListenerService.instance
                if (listener != null) {
                    try {
                        result.success(listener.collectActiveNotifications())
                    } catch (e: Exception) {
                        result.error("REFRESH_FAILED", e.message, null)
                    }
                } else {
                    if (isNotificationListenerEnabled(app)) {
                        requestSoftRebindThrottled(app, reason = "refresh")
                    }
                    result.success(emptyList<Map<String, Any?>>())
                }
                return true
            }
            "getListenerStatus" -> {
                val listener = ClipyNotificationListenerService.instance
                val actuallyConnected = ClipyNotificationListenerService.listenerConnected
                val activeCount = try {
                    listener?.activeNotifications?.size ?: 0
                } catch (_: Exception) {
                    0
                }
                result.success(
                    mapOf(
                        "permissionGranted" to isNotificationListenerEnabled(app),
                        "serviceBound" to (listener != null),
                        "listenerConnected" to actuallyConnected,
                        "serviceConnected" to (listener != null && actuallyConnected),
                        "activeNotificationCount" to activeCount,
                    ),
                )
                return true
            }
            "isListenerPermissionGranted" -> {
                result.success(isNotificationListenerEnabled(app))
                return true
            }
            else -> return false
        }
    }

    private fun registerSyncService(app: ClipyApplication, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, SYNC_SERVICE)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "startForegroundSync" -> result.success(app.startForegroundSyncService())
                    "stopForegroundSync" -> result.success(app.stopForegroundSyncService())
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Hardware-accelerated AES-GCM for file chunks. Pure-Dart pointycastle
     * manages only tens of MB/s on a phone and is the transfer bottleneck;
     * javax.crypto uses ARMv8 crypto extensions. Wire format stays
     * nonce12 ‖ ciphertext ‖ tag16 — byte-identical to the Dart fallback and
     * to the macOS CryptoKit implementation.
     */
    private fun registerSyncCrypto(engine: FlutterEngine) {
        val messenger = engine.dartExecutor.binaryMessenger
        val backgroundQueue = messenger.makeBackgroundTaskQueue()
        MethodChannel(messenger, SYNC_CRYPTO, StandardMethodCodec.INSTANCE, backgroundQueue)
            .setMethodCallHandler { call, result ->
                val key = call.argument<ByteArray>("key")
                val nonce = call.argument<ByteArray>("nonce")
                if (key == null || nonce == null || key.size != 32 || nonce.size != 12) {
                    result.error("BAD_ARGS", null, null)
                    return@setMethodCallHandler
                }
                try {
                    val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                    when (call.method) {
                        "seal" -> {
                            val plain = call.argument<ByteArray>("plain")
                                ?: return@setMethodCallHandler result.error("BAD_ARGS", null, null)
                            cipher.init(
                                Cipher.ENCRYPT_MODE,
                                SecretKeySpec(key, "AES"),
                                GCMParameterSpec(128, nonce),
                            )
                            val sealed = cipher.doFinal(plain)
                            result.success(nonce + sealed)
                        }
                        "open" -> {
                            val sealed = call.argument<ByteArray>("sealed")
                                ?: return@setMethodCallHandler result.error("BAD_ARGS", null, null)
                            cipher.init(
                                Cipher.DECRYPT_MODE,
                                SecretKeySpec(key, "AES"),
                                GCMParameterSpec(128, nonce),
                            )
                            result.success(cipher.doFinal(sealed))
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    // AEADBadTagException lands here (tampered/wrong key).
                    result.error("CRYPTO_FAILED", e.message, null)
                }
            }
    }

    /** Timer home-screen widget: pin request from the settings page. */
    private fun registerWidget(app: ClipyApplication, engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, WIDGET)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestPinTimerWidget" -> {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            val manager = AppWidgetManager.getInstance(app)
                            val ok = try {
                                manager.requestPinAppWidget(
                                    ComponentName(app, TimerWidgetProvider::class.java),
                                    null,
                                    null,
                                )
                            } catch (e: Exception) {
                                Log.w(TAG, "requestPinAppWidget failed", e)
                                false
                            }
                            result.success(ok)
                        } else {
                            result.success(false)
                        }
                    }
                    "isTimerWidgetPinned" -> result.success(TimerWidgetProvider.isPinned(app))
                    else -> result.notImplemented()
                }
            }
    }

    fun isNotificationListenerEnabled(app: ClipyApplication): Boolean {
        val flat = Settings.Secure.getString(
            app.contentResolver,
            "enabled_notification_listeners",
        )
        if (flat.isNullOrEmpty()) return false
        val cn = ComponentName(app, ClipyNotificationListenerService::class.java)
        return flat.contains(cn.flattenToString()) || flat.contains(cn.flattenToShortString())
    }
}
