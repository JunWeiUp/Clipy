package com.clipyclone.clipy_android

import android.app.ActivityOptions
import android.app.Notification
import android.app.PendingIntent
import android.content.ComponentName
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import android.util.LruCache
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.util.concurrent.ConcurrentLinkedQueue

class ClipyNotificationListenerService : NotificationListenerService() {

    companion object {
        private const val TAG = "ClipyNLS"
        private const val MAX_PENDING_POSTED = 64
        private const val REBIND_RETRY_MS = 5_000L

        @Volatile
        var instance: ClipyNotificationListenerService? = null
        @Volatile
        var listenerConnected: Boolean = false
            private set
        @Volatile
        private var methodChannel: MethodChannel? = null
        private val mainHandler = Handler(Looper.getMainLooper())
        private val pendingPostedNotifications = ConcurrentLinkedQueue<Map<String, Any?>>()
        private val appNameCache = LruCache<String, String>(128)

        /// Application context captured in onCreate so companion-object methods
        /// (which can't access the instance `applicationContext` directly) can
        /// persist to [NativePendingPostStore].
        @Volatile
        private var appContext: android.content.Context? = null

        fun setMethodChannel(channel: MethodChannel?) {
            methodChannel = channel
            if (channel != null) {
                // Only flush events that arrived before the channel was ready.
                // Do NOT dump all active notifications here — Flutter refreshes
                // under suppressBroadcast via refreshActiveNotifications.
                flushPendingPostedNotifications()
            }
        }

        /** Clear only if [channel] is still the active one (avoids Activity recreate race). */
        fun clearMethodChannelIf(channel: MethodChannel?) {
            if (channel != null && methodChannel === channel) {
                methodChannel = null
                Log.i(TAG, "MethodChannel cleared (Activity destroyed)")
            }
        }

        private fun enqueuePending(data: Map<String, Any?>) {
            pendingPostedNotifications.add(data)
            while (pendingPostedNotifications.size > MAX_PENDING_POSTED) {
                pendingPostedNotifications.poll()
            }
        }

    private fun emitNotificationPosted(data: Map<String, Any?>) {
        runOnMainThread {
            val channel = methodChannel
            if (channel == null) {
                // Flutter 引擎不可用（锁屏 / 进程被回收 / Activity 重建期间）。
                // 优先落盘到独立 SQLite 缓冲库（不重复入内存队列，避免双重投递）；
                // 仅在 appContext 尚未就绪时降级使用内存队列。
                if (appContext != null) {
                    persistToNativeStore(data)
                } else {
                    enqueuePending(data)
                }
                Log.w(
                    TAG,
                    "MethodChannel null; buffered pkg=${data["packageName"]}",
                )
                return@runOnMainThread
            }
            // 热路径：channel 可用，带 Result 回调投递给 Dart；若 Dart 侧尚未就绪
            // 或处理失败，自动落盘到 NativePendingPostStore，确保不丢通知。
            try {
                channel.invokeMethod(
                    "onNotificationPosted",
                    data,
                    object : MethodChannel.Result {
                        override fun success(result: Any?) {}
                        override fun error(code: String, message: String?, details: Any?) {
                            Log.w(TAG, "onNotificationPosted Dart error ($code: $message); persisting")
                            persistToNativeStore(data)
                        }
                        override fun notImplemented() {
                            Log.w(TAG, "onNotificationPosted notImplemented; persisting")
                            persistToNativeStore(data)
                        }
                    },
                )
            } catch (e: Exception) {
                Log.w(TAG, "invokeMethod failed; persisting", e)
                persistToNativeStore(data)
            }
        }
    }

    /**
     * 把通知序列化为 JSON 存入 [NativePendingPostStore]，供 Dart 启动后消费。
     * 仅在 channel 不可用时调用（冷路径）。
     */
    private fun persistToNativeStore(data: Map<String, Any?>) {
        val ctx = appContext ?: return
        try {
            val json = JSONObject(data).toString()
            NativePendingPostStore.insert(ctx, json)
        } catch (e: Exception) {
            Log.e(TAG, "persistToNativeStore failed", e)
        }
    }

        private fun flushPendingPostedNotifications() {
            runOnMainThread {
                val channel = methodChannel ?: return@runOnMainThread
                while (true) {
                    val data = pendingPostedNotifications.poll() ?: return@runOnMainThread
                    try {
                        channel.invokeMethod("onNotificationPosted", data)
                    } catch (e: Exception) {
                        enqueuePending(data)
                        return@runOnMainThread
                    }
                }
            }
        }

        private fun notifyListenerConnection(connected: Boolean) {
            runOnMainThread {
                try {
                    methodChannel?.invokeMethod(
                        "onListenerConnected",
                        mapOf("connected" to connected),
                    )
                } catch (e: Exception) {
                    // Flutter engine may not be ready
                }
            }
        }

        private fun runOnMainThread(block: () -> Unit) {
            if (Looper.myLooper() == Looper.getMainLooper()) {
                block()
            } else {
                mainHandler.post(block)
            }
        }

        /** Soft rebind — often ignored on Xiaomi/MIUI/HyperOS. */
        fun softRebind(context: android.content.Context, reason: String = "soft") {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return
            try {
                val cn = ComponentName(context, ClipyNotificationListenerService::class.java)
                requestRebind(cn)
                Log.i(TAG, "softRebind($reason) issued")
            } catch (e: Exception) {
                Log.e(TAG, "softRebind($reason) failed", e)
            }
        }

        /**
         * Force reconnect by toggling the service component.
         * This is the reliable recovery path on Xiaomi when soft requestRebind is ignored.
         */
        fun forceReconnect(context: android.content.Context, reason: String = "force") {
            val cn = ComponentName(context, ClipyNotificationListenerService::class.java)
            val pm = context.packageManager
            try {
                pm.setComponentEnabledSetting(
                    cn,
                    android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                    android.content.pm.PackageManager.DONT_KILL_APP,
                )
                pm.setComponentEnabledSetting(
                    cn,
                    android.content.pm.PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                    android.content.pm.PackageManager.DONT_KILL_APP,
                )
                Log.i(TAG, "forceReconnect($reason): component toggled")
            } catch (e: Exception) {
                Log.e(TAG, "forceReconnect($reason): component toggle failed", e)
            }
            softRebind(context, reason = "after-force-$reason")
        }
    }

    private val rebindRetryRunnable = Runnable {
        if (!listenerConnected) {
            Log.w(TAG, "Still disconnected after soft rebind; forcing component reconnect")
            forceReconnect(applicationContext, reason = "retry")
        }
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        appContext = applicationContext
        Log.i(TAG, "Service created")
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(rebindRetryRunnable)
        super.onDestroy()
        if (instance == this) {
            instance = null
        }
        listenerConnected = false
        Log.w(TAG, "Service destroyed")
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        mainHandler.removeCallbacks(rebindRetryRunnable)
        listenerConnected = true
        Log.i(TAG, "Listener connected")
        // Notify Flutter; Dart will refresh active notifications under
        // suppressBroadcast. Emitting here would race and re-broadcast to Mac.
        notifyListenerConnection(true)
    }

    override fun onListenerDisconnected() {
        listenerConnected = false
        Log.w(TAG, "Listener disconnected — soft rebind (MIUI often ignores this)")
        notifyListenerConnection(false)
        // OEM ROMs (esp. Xiaomi/MIUI/HyperOS) often unbind NLS while the process
        // stays alive. Soft requestRebind alone is unreliable — retry escalates
        // to component disable/enable force reconnect.
        softRebind(applicationContext, reason = "disconnect")
        mainHandler.removeCallbacks(rebindRetryRunnable)
        mainHandler.postDelayed(rebindRetryRunnable, REBIND_RETRY_MS)
        super.onListenerDisconnected()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        emitStatusBarNotification(sbn)
    }

    fun emitActiveNotifications() {
        try {
            for (sbn in activeNotifications) {
                emitStatusBarNotification(sbn)
            }
        } catch (e: Exception) {
            // Permission can be revoked while the listener is running.
        }
    }

    /** Snapshot of currently active notifications for a synchronous Flutter refresh. */
    fun collectActiveNotifications(): List<Map<String, Any?>> {
        return try {
            activeNotifications.mapNotNull { statusBarNotificationToMap(it) }
        } catch (e: Exception) {
            emptyList()
        }
    }

    private fun emitStatusBarNotification(sbn: StatusBarNotification?) {
        val data = statusBarNotificationToMap(sbn) ?: return
        Log.d(TAG, "Forwarding notification: pkg=${data["packageName"]} title=${data["title"]}")
        emitNotificationPosted(data)
    }

    private fun statusBarNotificationToMap(sbn: StatusBarNotification?): Map<String, Any?>? {
        if (sbn == null) return null

        try {
            val notification = sbn.notification ?: return null
            val extras = notification.extras ?: Bundle.EMPTY
            val packageName = sbn.packageName ?: return null
            val appName = getAppName(packageName)
            val allExtras = extrasToMap(extras)
            val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()
                ?: allExtras[Notification.EXTRA_TITLE]
                ?: ""
            val subtitle = extras.getCharSequence(Notification.EXTRA_SUB_TEXT)?.toString()
                ?: allExtras[Notification.EXTRA_SUB_TEXT]
            // Folded/stacked notifications (InboxStyle / MessagingStyle) often keep
            // EXTRA_TEXT as a summary ("2条新消息") while the real newest line lives
            // in EXTRA_TEXT_LINES or EXTRA_MESSAGES — prefer those for sync.
            val body = extractNotificationBody(extras, allExtras)
            if (title.isBlank() && subtitle.isNullOrBlank() && body.isBlank() && allExtras.values.none { it.isNotBlank() }) {
                Log.d(TAG, "Skipping blank notification from $packageName")
                return null
            }

            val isGroupSummary =
                (notification.flags and Notification.FLAG_GROUP_SUMMARY) != 0

            return mapOf(
                "key" to sbn.key,
                "packageName" to packageName,
                "appName" to appName,
                "title" to title,
                "subtitle" to subtitle,
                "body" to body,
                "postTime" to sbn.postTime,
                "groupKey" to sbn.groupKey,
                "isGroupSummary" to isGroupSummary,
                "isClearable" to ((notification.flags and Notification.FLAG_NO_CLEAR) == 0),
                "extras" to allExtras,
            )
        } catch (e: Exception) {
            Log.e(TAG, "Error processing notification from ${sbn.packageName}", e)
            return null
        }
    }

    /**
     * Prefer the newest line from InboxStyle / MessagingStyle folded stacks.
     * Falls back to BIG_TEXT / TEXT.
     */
    private fun extractNotificationBody(
        extras: Bundle,
        allExtras: Map<String, String>,
    ): String {
        try {
            val lines = extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
            if (lines != null) {
                for (i in lines.indices.reversed()) {
                    val line = lines[i]?.toString()?.trim()
                    if (!line.isNullOrEmpty()) return line
                }
            }
        } catch (_: Exception) {
        }

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                @Suppress("DEPRECATION")
                val parcels = extras.getParcelableArray(Notification.EXTRA_MESSAGES)
                if (parcels != null && parcels.isNotEmpty()) {
                    val messages =
                        Notification.MessagingStyle.Message.getMessagesFromBundleArray(parcels)
                    for (i in messages.indices.reversed()) {
                        val text = messages[i]?.text?.toString()?.trim()
                        if (!text.isNullOrEmpty()) return text
                    }
                }
            }
        } catch (_: Exception) {
        }

        val joinedLines = allExtras[Notification.EXTRA_TEXT_LINES]
        if (!joinedLines.isNullOrBlank()) {
            val parts = joinedLines.split('\n').map { it.trim() }.filter { it.isNotEmpty() }
            if (parts.isNotEmpty()) return parts.last()
        }

        return extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
            ?: extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()
            ?: allExtras[Notification.EXTRA_BIG_TEXT]
            ?: allExtras[Notification.EXTRA_TEXT]
            ?: ""
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        if (sbn == null) return
        val data = mapOf(
            "key" to sbn.key,
            "packageName" to (sbn.packageName ?: ""),
        )
        runOnMainThread {
            try {
                methodChannel?.invokeMethod("onNotificationRemoved", data)
            } catch (e: Exception) {
                // Flutter engine may not be ready
            }
        }
    }

    private fun getAppName(packageName: String): String {
        appNameCache.get(packageName)?.let { return it }
        val appName = try {
            val pm = applicationContext.packageManager
            val appInfo = pm.getApplicationInfo(packageName, 0)
            pm.getApplicationLabel(appInfo).toString()
        } catch (e: Exception) {
            packageName
        }
        appNameCache.put(packageName, appName)
        return appName
    }

    private fun extrasToMap(extras: Bundle): Map<String, String> {
        val result = mutableMapOf<String, String>()
        for (key in extras.keySet()) {
            val text = try {
                val value = extras.get(key) ?: continue
                when (value) {
                    is CharSequence -> value.toString()
                    is Number -> value.toString()
                    is Boolean -> value.toString()
                    is Array<*> -> value.mapNotNull { item -> safeExtraValue(item) }.joinToString("\n")
                    is Iterable<*> -> value.mapNotNull { item -> safeExtraValue(item) }.joinToString("\n")
                    else -> null
                }
            } catch (e: Exception) {
                null
            }?.trim()

            if (!text.isNullOrEmpty()) {
                result[key] = text
            }
        }
        return result
    }

    private fun safeExtraValue(value: Any?): String? {
        return when (value) {
            null -> null
            is CharSequence -> value.toString()
            is Number -> value.toString()
            is Boolean -> value.toString()
            else -> null
        }
    }

    fun openNotification(packageName: String, notificationKey: String?) {
        try {
            val sbn = activeNotifications.firstOrNull { item ->
                item.packageName == packageName && (notificationKey == null || item.key == notificationKey)
            }
            val pendingIntent: PendingIntent? = sbn?.notification?.contentIntent
            if (pendingIntent != null) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                    @Suppress("DEPRECATION")
                    val opts = ActivityOptions.makeBasic()
                        .setPendingIntentBackgroundActivityStartMode(
                            ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED,
                        )
                        .toBundle()
                    pendingIntent.send(applicationContext, 0, null, null, null, null, opts)
                } else {
                    pendingIntent.send()
                }
                return
            }

            val launchIntent = packageManager.getLaunchIntentForPackage(packageName) ?: return
            launchIntent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(launchIntent)
        } catch (e: Exception) {
            // Notification may be gone or the target app may reject the PendingIntent.
        }
    }

    fun dismissNotification(packageName: String, notificationKey: String?) {
        try {
            if (notificationKey != null) {
                cancelNotification(notificationKey)
            } else {
                val notifications = activeNotifications
                for (sbn in notifications) {
                    if (sbn.packageName == packageName) {
                        cancelNotification(sbn.key)
                    }
                }
            }
        } catch (e: Exception) {
            // May fail if permission revoked
        }
    }

    fun clearAllNotifications() {
        try {
            cancelAllNotifications()
        } catch (e: Exception) {
            // May fail if permission revoked
        }
    }
}
