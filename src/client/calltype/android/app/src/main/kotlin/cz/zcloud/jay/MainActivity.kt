package cz.zcloud.jay

import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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
    }
}
