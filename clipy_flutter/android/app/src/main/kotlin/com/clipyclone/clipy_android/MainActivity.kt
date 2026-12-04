package com.clipyclone.clipy_android

import android.Manifest
import android.app.NotificationManager
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.PowerManager
import android.provider.DocumentsContract
import android.provider.Settings
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity: FlutterActivity() {
    private val CHANNEL = "com.clipyclone.clipy_android/open_folder"
    private val PERMISSIONS_CHANNEL = "com.clipyclone.clipy_android/permissions"
    private val NOTIFICATIONS_CHANNEL = ClipyApplication.NOTIFICATIONS_CHANNEL
    private val CLIPBOARD_CHANNEL = ClipyApplication.CLIPBOARD_CHANNEL
    private val STORAGE_PERMISSION_REQUEST_CODE = 1001
    private val NOTIFICATION_PERMISSION_REQUEST_CODE = 1002
    private val SYNC_CHANNEL_ID = "clipy_sync_foreground"
    private var clipboardChangeListener: ClipboardChangeListener? = null
    private var openFolderChannel: MethodChannel? = null
    private var permissionsChannel: MethodChannel? = null
    private var clipboardMethodChannel: MethodChannel? = null
    private var notificationsMethodChannel: MethodChannel? = null
    private var shareChannel: MethodChannel? = null
    private var attachedEngine: FlutterEngine? = null
    private var notificationFilePath: String? = null
    private val uiAttachHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private var engineEvicted = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        notificationFilePath = TransferNotifications.takePath(this, intent)
        if (savedInstanceState == null) receiveShare(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        notificationFilePath = TransferNotifications.takePath(this, intent)
        receiveShare(intent)
    }

    override fun onPostResume() {
        super.onPostResume()
        val path = notificationFilePath ?: return
        notificationFilePath = null
        openFolder(path, object : MethodChannel.Result {
            override fun success(result: Any?) {}
            override fun error(code: String, message: String?, details: Any?) {
                android.widget.Toast.makeText(this@MainActivity,
                    if (resources.configuration.locales[0].language == "zh")
                        "文件已移动或没有可用的打开方式" else "File moved or no viewer available",
                    android.widget.Toast.LENGTH_LONG).show()
            }
            override fun notImplemented() {}
        })
    }

    private fun receiveShare(intent: Intent) {
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) return
        SharedFileInbox.enqueue(applicationContext, Intent(intent))
        // Recreation must not import the same launch intent a second time.
        setIntent(Intent(this, MainActivity::class.java).setAction(Intent.ACTION_MAIN))
    }

    companion object {
        private const val REBIND_THROTTLE_MS = 30_000L
        @Volatile private var lastRebindTimeMs: Long = 0
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // When Application skipped warm-start (sync off), cache this engine so
        // a later FGS start shares one isolate / :5566 bind.
        attachedEngine = flutterEngine
        (application as? ClipyApplication)?.adoptEngineIfNeeded(flutterEngine)
        shareChannel = SharedFileInbox.attach(applicationContext, flutterEngine)

        openFolderChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                if (call.method == "openFolder") {
                    val path = call.argument<String>("path")
                    if (path != null) {
                        openFolder(path, result)
                    } else {
                        result.error("INVALID_ARGUMENT", "Path is null", null)
                    }
                } else {
                    result.notImplemented()
                }
            }
        }

        permissionsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PERMISSIONS_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestStoragePermission" -> {
                        requestStoragePermission()
                        result.success(true)
                    }
                    "checkStoragePermission" -> {
                        val hasPermission = checkStoragePermission()
                        result.success(hasPermission)
                    }
                    "isBatteryOptimizationExempt" -> {
                        result.success(isBatteryOptimizationExempt())
                    }
                    "requestBatteryOptimizationExemption" -> {
                        requestBatteryOptimizationExemption()
                        result.success(null)
                    }
                    "areNotificationsEnabled" -> {
                        result.success(areNotificationsEnabled())
                    }
                    "requestNotificationPermission" -> {
                        requestNotificationPermission()
                        result.success(null)
                    }
                    else -> {
                        result.notImplemented()
                    }
                }
            }
        }

        // storage / NLS core / sync_service already registered by PlatformChannels
        // on the Application engine. Only attach UI-only notification methods.
        PlatformChannels.attachActivityHandlers(this, flutterEngine)
        notificationsMethodChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NOTIFICATIONS_CHANNEL)

        val clipboardChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CLIPBOARD_CHANNEL)
        clipboardMethodChannel = clipboardChannel
        clipboardChangeListener = ClipboardChangeListener(applicationContext)
        clipboardChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startMonitoring" -> {
                    clipboardChangeListener?.attach(clipboardChannel)
                    result.success(null)
                }
                "stopMonitoring" -> {
                    clipboardChangeListener?.detach()
                    result.success(null)
                }
                "setText" -> {
                    val text = call.argument<String>("text") ?: ""
                    val ok = (application as? ClipyApplication)?.setClipboardText(text) == true
                    result.success(ok)
                }
                else -> result.notImplemented()
            }
        }

        maybeNudgeUiAttach(flutterEngine)
    }

    /**
     * The Application-warmed engine runs the `headlessMain` entrypoint (data
     * layer only, no widgets) to keep the background footprint small. When
     * this Activity attaches to that cached engine, nudge Dart to start the
     * UI via `ui.attach`. An Activity-created engine (sync off) already ran
     * `main()` with runApp, so there is nothing to nudge.
     */
    private fun maybeNudgeUiAttach(flutterEngine: FlutterEngine) {
        val cached = FlutterEngineCache.getInstance().get(ClipyApplication.ENGINE_ID) ?: return
        if (flutterEngine !== cached) return
        nudgeUiAttach(0)
    }

    // Retry until the Dart handler is registered — the entrypoint may still
    // be a few hundred ms from its setMethodCallHandler when a cold Activity
    // attaches right after process start.
    private fun nudgeUiAttach(attempt: Int) {
        if (engineEvicted || isFinishing || isDestroyed) return
        val engine = FlutterEngineCache.getInstance().get(ClipyApplication.ENGINE_ID) ?: return
        MethodChannel(engine.dartExecutor.binaryMessenger, ClipyApplication.SYNC_CONTROL_CHANNEL)
            .invokeMethod("ui.attach", null, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    Log.i("ClipyMain", "UI attached to headless engine (attempt=$attempt)")
                }
                override fun error(code: String, msg: String?, details: Any?) = retryUiAttach(attempt)
                override fun notImplemented() = retryUiAttach(attempt)
            })
    }

    private fun retryUiAttach(attempt: Int) {
        if (attempt >= 20) {
            Log.w("ClipyMain", "ui.attach not handled after ${attempt + 1} attempts; UI may stay blank")
            return
        }
        uiAttachHandler.postDelayed({
            nudgeUiAttach(attempt + 1)
        }, 250L)
    }

    /**
     * Reuse the Application-cached engine when ready so UI and sync share one
     * isolate / one ServerSocket. If the cache is not ready yet, return null and
     * let FlutterActivity create a normal engine (user can still open the app).
     */
    override fun getCachedEngineId(): String? {
        val app = application as? ClipyApplication ?: return null
        return if (app.engineReady) ClipyApplication.ENGINE_ID else null
    }

    /** Keep the sole cached engine alive after Activity teardown (FGS / reuse). */
    override fun shouldDestroyEngineWithHost(): Boolean {
        return FlutterEngineCache.getInstance().get(ClipyApplication.ENGINE_ID) == null
    }

    // A restored legacy task (or an OEM-created duplicate) must not survive
    // after another Activity takes the sole engine: Flutter cannot resume its
    // detached view. Keep the engine alive, but retire this unusable window.
    override fun detachFromFlutterEngine() {
        engineEvicted = true
        uiAttachHandler.removeCallbacksAndMessages(null)
        super.detachFromFlutterEngine()
        finish()
    }

    override fun onDestroy() {
        uiAttachHandler.removeCallbacksAndMessages(null)
        shareChannel?.let { SharedFileInbox.detach(it) }
        shareChannel = null
        openFolderChannel?.setMethodCallHandler(null)
        openFolderChannel = null
        permissionsChannel?.setMethodCallHandler(null)
        permissionsChannel = null
        clipboardChangeListener?.detach()
        clipboardChangeListener = null
        clipboardMethodChannel = null
        // Restore headless handlers on the surviving cached engine so this
        // destroyed Activity is never retained while NLS stays connected.
        val app = application as? ClipyApplication
        val engine = attachedEngine
        attachedEngine = null
        if (app != null && engine != null && !shouldDestroyEngineWithHost()) {
            PlatformChannels.detachActivityHandlers(app, engine)
        }
        notificationsMethodChannel = null
        super.onDestroy()
        // Do not destroy the cached engine — FGS keeps sync alive.
    }

    fun isNotificationListenerEnabledPublic(): Boolean =
        PlatformChannels.isNotificationListenerEnabled(application as ClipyApplication)

    fun requestNotificationListenerRebindPublic() {
        val now = System.currentTimeMillis()
        val elapsed = now - lastRebindTimeMs
        if (elapsed < REBIND_THROTTLE_MS) {
            Log.d("ClipyMain", "Skipping soft rebind (throttled, ${elapsed}ms since last call)")
            return
        }
        lastRebindTimeMs = now
        ClipyNotificationListenerService.softRebind(this, reason = "activity")
    }

    /** Try Xiaomi/HyperOS autostart page; returns true if an activity was launched. */
    fun openOemAutostartSettingsPublic(): Boolean {
        val candidates = listOf(
            Intent("miui.intent.action.OP_AUTO_START").setPackage("com.miui.securitycenter"),
            Intent().setComponent(
                ComponentName(
                    "com.miui.securitycenter",
                    "com.miui.permcenter.autostart.AutoStartManagementActivity",
                ),
            ),
            Intent().setComponent(
                ComponentName(
                    "com.miui.securitycenter",
                    "com.miui.permcenter.permissions.PermissionsEditorActivity",
                ),
            ).putExtra("extra_pkgname", packageName),
        )
        for (intent in candidates) {
            try {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                if (intent.resolveActivity(packageManager) != null) {
                    startActivity(intent)
                    Log.i("ClipyMain", "Opened OEM autostart settings: $intent")
                    return true
                }
            } catch (e: Exception) {
                Log.w("ClipyMain", "OEM autostart intent failed: $intent", e)
            }
        }
        return false
    }

    private fun isBatteryOptimizationExempt(): Boolean {
        val pm = getSystemService(POWER_SERVICE) as? PowerManager ?: return true
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    /**
     * True only when the FGS notification can actually surface: the app-level
     * notification switch is on AND the sync channel (if already created) was
     * not disabled by the user. On Android 13+ POST_NOTIFICATIONS defaults to
     * denied, and a denied app hides even foreground-service notifications —
     * making a running sync look dead in the shade.
     */
    private fun areNotificationsEnabled(): Boolean {
        if (!NotificationManagerCompat.from(this).areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
            val channel = nm.getNotificationChannel(SYNC_CHANNEL_ID)
            if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
                return false
            }
        }
        return true
    }

    /**
     * POST_NOTIFICATIONS dialog on Android 13+; falls back to the app's
     * notification settings page when the OS toggle itself is off (pre-13 or
     * OEM app-level switch, e.g. MIUI).
     */
    private fun requestNotificationPermission() {
        if (areNotificationsEnabled()) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST_CODE,
            )
        } else {
            try {
                val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(intent)
            } catch (e: Exception) {
                Log.e("ClipyMain", "Cannot open notification settings", e)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun requestBatteryOptimizationExemption() {
        try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
            intent.data = Uri.parse("package:$packageName")
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            startActivity(intent)
        } catch (e: Exception) {
            // Fallback: open general battery optimization settings
            try {
                val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(intent)
            } catch (e2: Exception) {
                Log.e("ClipyMain", "Cannot open battery optimization settings", e2)
            }
        }
    }

    fun getInstalledAppsListPublic(): List<Map<String, Any>> {
        val pm = packageManager
        val apps = mutableListOf<Map<String, Any>>()
        @Suppress("DEPRECATION")
        val appInfos = pm.getInstalledApplications(0)

        for (appInfo in appInfos) {
            val packageName = appInfo.packageName ?: continue
            val appName = pm.getApplicationLabel(appInfo).toString().ifBlank { packageName }
            val isSystem = (appInfo.flags and android.content.pm.ApplicationInfo.FLAG_SYSTEM) != 0 ||
                (appInfo.flags and android.content.pm.ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0
            apps.add(mapOf(
                "packageName" to packageName,
                "appName" to appName,
                "isSystem" to isSystem,
            ))
        }

        return apps
            .distinctBy { it["packageName"] as String }
            .sortedWith(compareBy<Map<String, Any>> { it["isSystem"] as Boolean }.thenBy { it["appName"] as String })
    }

    private fun checkStoragePermission(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Android 11+ uses scoped storage, no need for explicit permission for Downloads
            true
        } else {
            ContextCompat.checkSelfPermission(this, Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        }
    }

    private fun requestStoragePermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Android 11+ doesn't need explicit permission for Downloads directory
            return
        }
        
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE, Manifest.permission.READ_EXTERNAL_STORAGE),
                STORAGE_PERMISSION_REQUEST_CODE
            )
        }
    }

    /**
     * Open the system file manager at [path]'s containing folder. Received
     * files live in the public Download/Clipy/ directory, so the folder is
     * browsable by any file manager; legacy app-private entries fall back to
     * opening the file itself through FileProvider.
     */
    private fun openFolder(path: String, result: MethodChannel.Result) {
        val file = File(path)
        val dir = file.parentFile
        if (dir == null || !dir.exists()) {
            result.error("FILE_NOT_FOUND", "File or folder does not exist: $path", null)
            return
        }
        try {
            if (openDirectoryInFileManager(dir)) {
                result.success(null)
                return
            }
            if (file.exists() && openFileInViewer(file)) {
                result.success(null)
                return
            }
            result.error("NO_ACTIVITY", "No file manager or viewer available for $path", null)
        } catch (e: Exception) {
            result.error("OPEN_FAILED", e.message ?: "Failed to open folder", null)
        }
    }

    /**
     * ACTION_VIEW on a DocumentsContract directory URI — the standard way to
     * ask the system file manager (DocumentsUI / OEM explorer) to open a
     * specific folder. Only meaningful for shared external storage; app-internal
     * paths are not browsable by other apps, so they return false immediately.
     *
     * Launches a known file-manager package directly when one matches: the
     * resolver chooser on several ROMs is polluted by apps that greedily
     * register for arbitrary VIEW mime types.
     */
    private fun openDirectoryInFileManager(dir: File): Boolean {
        @Suppress("DEPRECATION")
        val storageRoot = Environment.getExternalStorageDirectory()?.absolutePath ?: return false
        val absolute = dir.absolutePath
        if (!absolute.startsWith(storageRoot)) return false
        val relative = absolute.removePrefix(storageRoot).trim('/')
        if (relative.isEmpty()) return false
        val uri = DocumentsContract.buildDocumentUri(
            "com.android.externalstorage.documents",
            "primary:$relative",
        )
        for (mime in arrayOf(DocumentsContract.Document.MIME_TYPE_DIR, "resource/folder")) {
            val intent = Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime)
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            val handlers = try {
                packageManager.queryIntentActivities(intent, 0)
            } catch (e: Exception) {
                emptyList()
            }
            if (handlers.isEmpty()) continue
            val knownFileManagers = setOf(
                "com.google.android.documentsui",
                "com.android.documentsui",
                "com.android.fileexplorer",
                "com.mi.android.globalFileexplorer",
                "com.sec.android.app.myfiles",
                "com.huawei.hidisk",
                "com.heytap.filemanager",
                "com.baidu.motor.filemanager",
            )
            val target = handlers
                .map { it.activityInfo.packageName }
                .firstOrNull { it in knownFileManagers }
            if (target != null) {
                intent.setPackage(target)
            }
            try {
                startActivity(intent)
                return true
            } catch (e: Exception) {
                Log.w("ClipyMain", "Directory view failed for $uri ($mime)", e)
            }
        }
        return false
    }

    /** Last resort: hand the file itself to a viewer app via FileProvider. */
    private fun openFileInViewer(file: File): Boolean {
        return try {
            val uri = FileProvider.getUriForFile(
                this,
                "${packageName}.fileprovider",
                file,
            )
            val mime = MimeTypeMap.getSingleton()
                .getMimeTypeFromExtension(file.extension.lowercase()) ?: "*/*"
            val intent = Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime)
            intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (intent.resolveActivity(packageManager) != null) {
                startActivity(intent)
                true
            } else {
                false
            }
        } catch (e: Exception) {
            Log.w("ClipyMain", "Cannot open file ${file.path}", e)
            false
        }
    }
}
