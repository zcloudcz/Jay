package cz.zcloud.jay

import android.Manifest
import android.app.KeyguardManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    // The answer to the one Bluetooth permission prompt that may be open.
    private var bluetoothResult: MethodChannel.Result? = null
    private var shareChannel: MethodChannel? = null

    // Asked at most once per app start: a "no" must not come back as a
    // dialog before every call. Android itself stops showing the dialog
    // after the second "no".
    private var bluetoothAsked = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        shareChannel = ShareStore.register(this, flutterEngine.dartExecutor.binaryMessenger)
        // Spec 2026-12-08-bot-forms section 4: while a form that asks for a
        // secret is open, the window is excluded from screenshots, screen
        // recording and the recent-apps thumbnail (FLAG_SECURE). The Dart
        // side turns it on when the form opens and off when it closes.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jay/secure_screen")
            .setMethodCallHandler { call, result ->
                if (call.method == "set") {
                    val on = call.arguments as? Boolean ?: false
                    if (on) {
                        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    } else {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    }
                    result.success(null)
                } else {
                    result.notImplemented()
                }
            }
        // Settings only checks access. The call flow owns permission prompts.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jay/call_settings")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "needsBluetoothPermission" -> result.success(
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                            checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) !=
                            PackageManager.PERMISSION_GRANTED
                    )
                    "openAppSettings" -> {
                        try {
                            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.fromParts("package", packageName, null)))
                            result.success(null)
                        } catch (_: ActivityNotFoundException) {
                            result.error("unavailable", null, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        // Spec 2026-12-21-call-ring-fix-and-bug-report, E1: before a call
        // opens its microphone the Dart side (CallAudioRouter.prepare)
        // makes sure a connected Bluetooth headset may be used.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "jay/call_audio")
            .setMethodCallHandler { call, result ->
                if (call.method == "ensureBluetooth") {
                    ensureBluetooth(result)
                } else {
                    result.notImplemented()
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        shareChannel?.invokeMethod("changed", null)
    }

    // Answers "granted", "not_needed" (no headset connected, nothing was
    // asked) or "denied".
    private fun ensureBluetooth(result: MethodChannel.Result) {
        // Up to Android 11 the install-time BLUETOOTH permission is enough.
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            result.success("granted")
            return
        }
        if (checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success("granted")
            return
        }
        // Nobody without a headset is asked for "Nearby devices".
        if (!bluetoothAudioConnected()) {
            result.success("not_needed")
            return
        }
        // A call answered on the lock screen: the dialog could not be seen
        // there and the call would wait for it.
        val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        if (bluetoothAsked || bluetoothResult != null || keyguard.isKeyguardLocked) {
            result.success("denied")
            return
        }
        bluetoothAsked = true
        bluetoothResult = result
        requestPermissions(
            arrayOf(Manifest.permission.BLUETOOTH_CONNECT),
            REQUEST_BLUETOOTH,
        )
    }

    // Listing audio devices needs no permission (only their names do).
    private fun bluetoothAudioConnected(): Boolean {
        val audio = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        return audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS).any {
            it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    it.type == AudioDeviceInfo.TYPE_BLE_HEADSET)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        // The plugins (camera, microphone, notifications) get theirs first.
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQUEST_BLUETOOTH) return
        val result = bluetoothResult ?: return
        bluetoothResult = null
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        result.success(if (granted) "granted" else "denied")
    }

    private companion object {
        // FragmentActivity allows only the lower 16 bits.
        const val REQUEST_BLUETOOTH = 0x4a59
    }
}
