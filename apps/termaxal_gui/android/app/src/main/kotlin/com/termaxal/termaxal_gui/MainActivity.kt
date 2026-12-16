package com.termaxal.termaxal_gui

import android.accessibilityservice.AccessibilityServiceInfo
import android.app.Activity
import android.app.KeyguardManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInstaller
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityManager
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Hosts:
 * - "termaxal/updater": hands verified APKs to the system package installer.
 * - "termaxal/vault_auth": wraps/unwraps the vault backup passphrase in AndroidKeyStore
 *   gated by the device lock (Biometric / PIN / Pattern / Password).
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val PREFS_NAME = "termaxal_vault_auth"
        private const val KEY_WRAPPED = "wrapped_passphrase"
        private const val KEY_IV = "wrapped_iv"
        private const val KEYSTORE_ALIAS = "termaxal_vault_key"
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val REQUEST_DEVICE_LOCK = 9401
        private const val ACTION_INSTALL_STATUS = "com.termaxal.termaxal_gui.INSTALL_STATUS"
    }

    private var pendingLockCallback: ((Boolean, String?) -> Unit)? = null
    private var installReceiver: BroadcastReceiver? = null
    private var screenSecureEnabled: Boolean = true
    private val clipboardHandler = Handler(Looper.getMainLooper())
    private var pendingClipClear: Runnable? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        applyScreenSecurity(true)
        applyTouchFiltering()
    }

    override fun onPostResume() {
        super.onPostResume()
        applyTouchFiltering()
    }

    private fun applyScreenSecurity(enabled: Boolean) {
        screenSecureEnabled = enabled
        try {
            if (enabled) {
                window.setFlags(
                    WindowManager.LayoutParams.FLAG_SECURE,
                    WindowManager.LayoutParams.FLAG_SECURE,
                )
            } else {
                window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
            }
        } catch (_: Throwable) {
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                window.setHideOverlayWindows(enabled)
            } catch (_: Throwable) {
            }
        }
    }

    private fun applyTouchFiltering() {
        try {
            window?.decorView?.filterTouchesWhenObscured = true
            findViewById<View>(android.R.id.content)?.filterTouchesWhenObscured = true
        } catch (_: Throwable) {
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "termaxal/updater")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "updatesDir" -> {
                        val dir = File(cacheDir, "updates").apply { mkdirs() }
                        result.success(dir.absolutePath)
                    }
                    "abi" -> result.success(Build.SUPPORTED_ABIS.firstOrNull() ?: "")
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        if (path == null) {
                            result.error("args", "path missing", null)
                        } else {
                            installApkAsync(File(path), result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "termaxal/vault_auth")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isDeviceLockAvailable" -> result.success(isDeviceLockAvailable())
                    "hasEnrolledPassphrase" -> result.success(hasEnrolledPassphrase())
                    "clearDeviceLock" -> {
                        clearEnrolledPassphrase()
                        result.success(true)
                    }
                    "enrollWithDeviceLock" -> {
                        val passphrase = call.argument<String>("passphrase")
                        if (passphrase.isNullOrEmpty()) {
                            result.error("args", "passphrase cannot be empty", null)
                            return@setMethodCallHandler
                        }
                        if (!isDeviceLockAvailable()) {
                            result.error("unavailable", "Device lock is not configured on this device", null)
                            return@setMethodCallHandler
                        }
                        authenticateDeviceLock(
                            title = "Enable Device Lock for Vault",
                            subtitle = "Confirm your device lock to protect your vault",
                        ) { ok, err ->
                            if (!ok) {
                                if (err != null) {
                                    result.error("auth_failed", err, null)
                                } else {
                                    result.success(false)
                                }
                                return@authenticateDeviceLock
                            }
                            try {
                                storeWrappedPassphrase(passphrase)
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("keystore", "Failed to store wrapped key: ${e.message}", null)
                            }
                        }
                    }
                    "unlockWithDeviceLock" -> {
                        if (!hasEnrolledPassphrase()) {
                            result.error("not_enrolled", "Device lock is not enrolled for this vault", null)
                            return@setMethodCallHandler
                        }
                        if (!isDeviceLockAvailable()) {
                            result.error("unavailable", "Device lock is not configured on this device", null)
                            return@setMethodCallHandler
                        }
                        authenticateDeviceLock(
                            title = "Unlock Termaxal Vault",
                            subtitle = "Verify your identity to unlock the vault",
                        ) { ok, err ->
                            if (!ok) {
                                if (err != null) {
                                    result.error("auth_failed", err, null)
                                } else {
                                    result.success(null)
                                }
                                return@authenticateDeviceLock
                            }
                            try {
                                val unwrapped = loadWrappedPassphrase()
                                result.success(unwrapped)
                            } catch (e: Exception) {
                                clearEnrolledPassphrase()
                                result.error(
                                    "keystore",
                                    "Device lock key invalidated; use your backup passphrase (${e.message})",
                                    null,
                                )
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "termaxal/security")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setScreenSecure" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: true
                        runOnUiThread {
                            applyScreenSecurity(enabled)
                            result.success(screenSecureEnabled)
                        }
                    }
                    "copySensitive" -> {
                        val text = call.argument<String>("text") ?: ""
                        val clearAfterSeconds = call.argument<Int>("clearAfterSeconds") ?: 20
                        copySensitiveToClipboard(text, clearAfterSeconds)
                        result.success(true)
                    }
                    "getDeviceSecurityPosture" -> {
                        result.success(getDeviceSecurityPosture())
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun copySensitiveToClipboard(text: String, clearAfterSeconds: Int) {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        val clip = ClipData.newPlainText("Termaxal Secret", text)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            clip.description.extras = PersistableBundle().apply {
                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
        }
        cm.setPrimaryClip(clip)

        pendingClipClear?.let { clipboardHandler.removeCallbacks(it) }
        if (clearAfterSeconds > 0) {
            val task = Runnable {
                val current = cm.primaryClip?.getItemAt(0)?.text?.toString()
                if (current == text) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                        cm.clearPrimaryClip()
                    } else {
                        cm.setPrimaryClip(ClipData.newPlainText("", ""))
                    }
                }
            }
            pendingClipClear = task
            clipboardHandler.postDelayed(task, clearAfterSeconds.toLong() * 1000L)
        }
    }

    private fun isSystemPackage(pkg: String): Boolean {
        return try {
            val info = packageManager.getApplicationInfo(pkg, 0)
            (info.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP)) != 0
        } catch (_: Exception) {
            false
        }
    }

    private fun getDeviceSecurityPosture(): Map<String, Any?> {
        val imeId = Settings.Secure.getString(contentResolver, Settings.Secure.DEFAULT_INPUT_METHOD)
        val imePkg = imeId?.let { ComponentName.unflattenFromString(it)?.packageName }
        val thirdPartyIme = if (imePkg != null && !isSystemPackage(imePkg)) imePkg else null

        val am = getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
        val enabledA11y = am?.getEnabledAccessibilityServiceList(AccessibilityServiceInfo.FEEDBACK_ALL_MASK)
            ?: emptyList()
        val nonSystemA11y = enabledA11y.mapNotNull { info ->
            val pkg = info.resolveInfo?.serviceInfo?.packageName
            if (pkg != null && !isSystemPackage(pkg)) pkg else null
        }.distinct()

        val adbEnabled = try {
            Settings.Global.getInt(contentResolver, Settings.Global.ADB_ENABLED, 0) == 1
        } catch (_: Exception) {
            false
        }

        return mapOf(
            "screenSecure" to screenSecureEnabled,
            "hideOverlaysSupported" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S),
            "thirdPartyIme" to thirdPartyIme,
            "accessibilityServices" to nonSystemA11y,
            "adbEnabled" to adbEnabled,
        )
    }

    private fun isDeviceLockAvailable(): Boolean {
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            km.isDeviceSecure
        } else {
            @Suppress("DEPRECATION")
            km.isKeyguardSecure
        }
    }

    private fun hasEnrolledPassphrase(): Boolean {
        val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.contains(KEY_WRAPPED) && prefs.contains(KEY_IV)
    }

    private fun clearEnrolledPassphrase() {
        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .remove(KEY_WRAPPED)
            .remove(KEY_IV)
            .apply()
    }

    private fun getOrCreateKeystoreKey(): SecretKey {
        val ks = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        val existing = ks.getKey(KEYSTORE_ALIAS, null) as? SecretKey
        if (existing != null) return existing

        val spec = KeyGenParameterSpec.Builder(
            KEYSTORE_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()

        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        gen.init(spec)
        return gen.generateKey()
    }

    private fun storeWrappedPassphrase(passphrase: String) {
        val key = getOrCreateKeystoreKey()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        val ciphertext = cipher.doFinal(passphrase.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv

        getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_WRAPPED, Base64.encodeToString(ciphertext, Base64.NO_WRAP))
            .putString(KEY_IV, Base64.encodeToString(iv, Base64.NO_WRAP))
            .apply()
    }

    private fun loadWrappedPassphrase(): String {
        val prefs = getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val wrappedB64 = prefs.getString(KEY_WRAPPED, null)
            ?: throw IllegalStateException("No wrapped passphrase stored")
        val ivB64 = prefs.getString(KEY_IV, null)
            ?: throw IllegalStateException("No IV stored")

        val ks = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        val key = ks.getKey(KEYSTORE_ALIAS, null) as? SecretKey
            ?: throw IllegalStateException("Keystore key missing")

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        val spec = GCMParameterSpec(128, Base64.decode(ivB64, Base64.NO_WRAP))
        cipher.init(Cipher.DECRYPT_MODE, key, spec)
        val plain = cipher.doFinal(Base64.decode(wrappedB64, Base64.NO_WRAP))
        return String(plain, Charsets.UTF_8)
    }

    private fun authenticateDeviceLock(
        title: String,
        subtitle: String,
        callback: (Boolean, String?) -> Unit,
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val builder = BiometricPrompt.Builder(this)
                .setTitle(title)
                .setSubtitle(subtitle)

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                builder.setAllowedAuthenticators(
                    BiometricManager.Authenticators.BIOMETRIC_STRONG or
                        BiometricManager.Authenticators.DEVICE_CREDENTIAL,
                )
            } else {
                @Suppress("DEPRECATION")
                builder.setDeviceCredentialAllowed(true)
            }

            val prompt = builder.build()
            prompt.authenticate(
                CancellationSignal(),
                mainExecutor,
                object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult?) {
                        callback(true, null)
                    }

                    override fun onAuthenticationError(errorCode: Int, errString: CharSequence?) {
                        val cancelled = errorCode == BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED ||
                            errorCode == BiometricPrompt.BIOMETRIC_ERROR_CANCELED
                        if (cancelled) {
                            callback(false, null)
                        } else {
                            callback(false, errString?.toString() ?: "Authentication error ($errorCode)")
                        }
                    }

                    override fun onAuthenticationFailed() {
                        // System prompt stays open and allows retry; no-op here.
                    }
                },
            )
            return
        }

        // API 21-28 fallback via KeyguardManager
        val km = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        @Suppress("DEPRECATION")
        val intent = km?.createConfirmDeviceCredentialIntent(title, subtitle)
        if (intent == null) {
            callback(false, "Device lock prompt unavailable")
            return
        }
        pendingLockCallback = callback
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQUEST_DEVICE_LOCK)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_DEVICE_LOCK) {
            val cb = pendingLockCallback
            pendingLockCallback = null
            cb?.invoke(resultCode == Activity.RESULT_OK, null)
        }
    }

    override fun onDestroy() {
        installReceiver?.let {
            try {
                unregisterReceiver(it)
            } catch (_: Exception) {
            }
            installReceiver = null
        }
        super.onDestroy()
    }

    private fun ensureInstallReceiver() {
        if (installReceiver != null) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action != ACTION_INSTALL_STATUS) return
                val status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)
                if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
                    val confirmIntent: Intent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(Intent.EXTRA_INTENT)
                    }
                    if (confirmIntent != null) {
                        confirmIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        startActivity(confirmIntent)
                    }
                }
            }
        }
        val filter = IntentFilter(ACTION_INSTALL_STATUS)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(receiver, filter)
        }
        installReceiver = receiver
    }

    private fun installApkAsync(apk: File, result: MethodChannel.Result) {
        try {
            val updates = File(cacheDir, "updates").canonicalFile
            if (apk.canonicalFile.parentFile != updates || !apk.isFile) {
                throw IllegalArgumentException("APK must be a file in the updates cache dir")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                // One-time user grant: "Install unknown apps" for Termaxal.
                startActivity(
                    Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
                result.success("needs-permission")
                return
            }
            ensureInstallReceiver()
        } catch (e: Exception) {
            result.error("install", e.message, null)
            return
        }

        Thread {
            try {
                installViaPackageInstaller(apk)
                runOnUiThread { result.success("started") }
            } catch (_: Exception) {
                // Fallback to FileProvider ACTION_VIEW if PackageInstaller session fails
                try {
                    val uri = FileProvider.getUriForFile(this, "$packageName.updates", apk)
                    startActivity(
                        Intent(Intent.ACTION_VIEW)
                            .setDataAndType(uri, "application/vnd.android.package-archive")
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                    )
                    runOnUiThread { result.success("started") }
                } catch (fallbackErr: Exception) {
                    runOnUiThread { result.error("install", fallbackErr.message, null) }
                }
            }
        }.start()
    }

    private fun installViaPackageInstaller(apk: File) {
        val installer = packageManager.packageInstaller
        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL).apply {
            setAppPackageName(packageName)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                setRequestUpdateOwnership(true)
            }
        }
        val sessionId = installer.createSession(params)
        installer.openSession(sessionId).use { session ->
            session.openWrite("termaxal.apk", 0, apk.length()).use { out ->
                apk.inputStream().use { input ->
                    input.copyTo(out, bufferSize = 64 * 1024)
                }
                session.fsync(out)
            }
            val intent = Intent(ACTION_INSTALL_STATUS).setPackage(packageName)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
            val pending = PendingIntent.getBroadcast(this, sessionId, intent, flags)
            session.commit(pending.intentSender)
        }
    }
}
