package dev.artha.artha

import android.app.KeyguardManager
import android.app.admin.DevicePolicyManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import java.util.concurrent.Executors
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Hands artha:// links to Dart (lib/app/links.dart): the camera app opens
 * them when it scans a pairing QR code. Also tells Dart the device's name
 * for the pairing request, and what Sentinel asks about the device. A
 * fragment activity, which local_auth needs for the app lock's fingerprint
 * and face prompt.
 *
 * "Share to Artha": shared statements are read straight into memory and
 * handed to Dart (lib/modules/finance/ui/share_intake.dart). Nothing is
 * written to disk, and the sender's file name is only a label: a crafted
 * name such as "../shared_prefs/x" cannot reach Artha's own files.
 */
class MainActivity : FlutterFragmentActivity() {
    private var channel: MethodChannel? = null
    private var pending: String? = null
    private var shareChannel: MethodChannel? = null
    private var pendingShare: List<Uri> = emptyList()
    private var restored = false

    /** One share is read at a time, however many arrive. */
    private val reader = Executors.newSingleThreadExecutor()

    override fun onCreate(savedInstanceState: Bundle?) {
        // Set before super.onCreate, which configures the engine. A restored
        // activity (after the system freed it) gets its old intent again;
        // that share was already handled.
        restored = savedInstanceState != null
        super.onCreate(savedInstanceState)
    }

    override fun onDestroy() {
        reader.shutdown()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pending = linkOf(intent)
        val fromHistory = intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        pendingShare = if (restored || fromHistory) emptyList() else sharedUris(intent)
        if (pendingShare.isNotEmpty()) setIntent(Intent(Intent.ACTION_MAIN))
        shareChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.artha.artha/share").apply {
            setMethodCallHandler { call, result ->
                if (call.method != "takeShared") return@setMethodCallHandler result.notImplemented()
                val uris = pendingShare
                pendingShare = emptyList()
                // Reading can take a moment (a cloud file); keep it off the UI thread.
                reader.execute {
                    val files = try {
                        readShared(uris)
                    } catch (e: Throwable) {
                        // Even running out of memory refuses the share, not the app.
                        listOf(mapOf("name" to "Shared files", "error" to "too big"))
                    }
                    runOnUiThread {
                        // Encoding tens of MB for Dart needs memory too.
                        try {
                            result.success(files)
                        } catch (e: Throwable) {
                            result.success(listOf(mapOf("name" to "Shared files", "error" to "too big")))
                        }
                    }
                }
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.artha.artha/device").setMethodCallHandler { call, result ->
            if (call.method == "security") result.success(securityFacts()) else result.notImplemented()
        }
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.artha.artha/links").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "takeLink" -> {
                        result.success(pending)
                        pending = null
                    }
                    "deviceName" -> result.success(deviceName())
                    else -> result.notImplemented()
                }
            }
        }
    }

    /**
     * What Sentinel reads about the device (core's device_checks.dart): whether
     * a screen lock is set, storage is encrypted, and the newest security patch.
     */
    private fun securityFacts(): Map<String, Any?> {
        val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        val policy = getSystemService(Context.DEVICE_POLICY_SERVICE) as DevicePolicyManager
        val status = policy.storageEncryptionStatus
        return mapOf(
            "screenLock" to keyguard.isDeviceSecure,
            "encrypted" to (status == DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE ||
                status == DevicePolicyManager.ENCRYPTION_STATUS_ACTIVE_PER_USER),
            "patched" to Build.VERSION.SECURITY_PATCH.takeIf { it.isNotEmpty() },
        )
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        linkOf(intent)?.let { channel?.invokeMethod("link", it) }
        val uris = sharedUris(intent)
        if (uris.isNotEmpty()) {
            pendingShare = uris
            setIntent(Intent(Intent.ACTION_MAIN))
            shareChannel?.invokeMethod("shared", null)
        }
    }

    /**
     * The content:// files another app shared. file:// paths and Artha's own
     * providers are refused: a sender must not get Artha to read its own
     * private files.
     */
    private fun sharedUris(intent: Intent?): List<Uri> = try {
        @Suppress("DEPRECATION")
        val stream: List<Any?> = when (intent?.action) {
            Intent.ACTION_SEND -> listOf(intent.getParcelableExtra<android.os.Parcelable>(Intent.EXTRA_STREAM))
            Intent.ACTION_SEND_MULTIPLE ->
                intent.getParcelableArrayListExtra<android.os.Parcelable>(Intent.EXTRA_STREAM) ?: emptyList()
            else -> emptyList()
        }
        // Another app built this intent: anything that is not a plain
        // content:// address of another app's provider is dropped.
        stream.filterIsInstance<Uri>().filter(::foreignContent).take(MAX_SHARED)
    } catch (e: Exception) {
        emptyList()
    }

    /**
     * A content:// address served by another app. "0@authority" (another
     * user's provider) is refused outright, and the provider is looked up so
     * none of Artha's own, whatever its name, can be named. Artha always
     * resolves its own providers; another app's may be hidden from it
     * (package visibility), which is fine: it is not Artha's.
     */
    private fun foreignContent(uri: Uri): Boolean {
        val authority = uri.authority ?: return false
        if (uri.scheme != "content" || '@' in authority) return false
        val owner = try {
            packageManager.resolveContentProvider(authority, 0)?.packageName
        } catch (e: Exception) {
            null
        }
        return owner != packageName
    }

    /**
     * Each file as {name, bytes}, or {name, error}; read into memory only.
     * Past [MAX_SHARED_TOTAL] in all, the rest are refused as too big.
     */
    private fun readShared(uris: List<Uri>): List<Map<String, Any>> {
        var budget = MAX_SHARED_TOTAL.toLong()
        return uris.map { uri ->
            val name = displayName(uri)
            val stated = declaredSize(uri)
            if (stated != null && (stated > MAX_SHARED_BYTES || stated > budget)) {
                return@map mapOf("name" to name, "error" to "too big")
            }
            val limit = minOf(MAX_SHARED_BYTES.toLong(), budget)
            try {
                val bytes = contentResolver.openInputStream(uri)?.use { input ->
                    val out = java.io.ByteArrayOutputStream()
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        out.write(buf, 0, n)
                        if (out.size() > limit) return@map mapOf("name" to name, "error" to "too big")
                    }
                    out.toByteArray()
                } ?: return@map mapOf("name" to name, "error" to "unreadable")
                budget -= bytes.size
                mapOf("name" to name, "bytes" to bytes)
            } catch (e: Exception) {
                mapOf("name" to name, "error" to "unreadable")
            }
        }
    }

    /** The size the sender states, when it states one; checked again while reading. */
    private fun declaredSize(uri: Uri): Long? = try {
        contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use {
            if (it.moveToFirst() && !it.isNull(0)) it.getLong(0) else null
        }
    } catch (e: Exception) {
        null
    }

    /** The sender's name for the file, cut to a plain file name for display. */
    private fun displayName(uri: Uri): String {
        val raw = try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        } catch (e: Exception) {
            null
        }
        val clean = (raw ?: "").substringAfterLast('/').substringAfterLast('\\')
            .filter { it >= ' ' }.trim().take(120)
        return if (clean.isEmpty() || clean == "." || clean == "..") "Shared file" else clean
    }

    private fun linkOf(intent: Intent?): String? =
        intent?.takeIf { it.action == Intent.ACTION_VIEW }?.data?.takeIf { it.scheme == "artha" }?.toString()

    companion object {
        /** As many files as a person shares at once: a year of monthly statements, or a statement's photos. */
        const val MAX_SHARED = 24

        /** Matches the import screen's limit: larger files are not statements. */
        const val MAX_SHARED_BYTES = 20 * 1024 * 1024

        /** All the files of one share together: a year of PDFs or a dozen photos fit. */
        const val MAX_SHARED_TOTAL = 50 * 1024 * 1024
    }

    private fun deviceName(): String {
        val maker = Build.MANUFACTURER.replaceFirstChar { it.uppercase() }
        val model = Build.MODEL
        return if (model.startsWith(maker, ignoreCase = true)) model else "$maker $model"
    }
}
