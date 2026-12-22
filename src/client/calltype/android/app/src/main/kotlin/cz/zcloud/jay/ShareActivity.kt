package cz.zcloud.jay

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/** No Flutter engine in the sharing app's task. URI grants are consumed here
 * before this trampoline finishes; only private staged files reach Dart. */
class ShareActivity : Activity() {
    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        // A recreated trampoline must not stage the same intent twice.
        if (state?.getBoolean("staged") == true) { finish(); return }
        ShareStore.stage(this, intent) {
            packageManager.getLaunchIntentForPackage(packageName)?.let {
                it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                startActivity(it)
            }
            finish()
        }
    }

    override fun onSaveInstanceState(out: Bundle) {
        out.putBoolean("staged", true)
        super.onSaveInstanceState(out)
    }
}
