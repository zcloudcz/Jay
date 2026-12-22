package cz.zcloud.jay

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

/** Private, bounded, backup-excluded FIFO; a ready manifest is published LAST.
 * Nothing in this layer reads a chat, a key, or the user's clipboard. */
object ShareStore {
    private const val CAP = 512L * 1024 * 1024
    private const val TTL = 24L * 60 * 60 * 1000
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private fun root(context: Context) = File(context.noBackupFilesDir, "shares").apply { mkdirs() }
    private fun sweep(root: File) {
        root.listFiles()?.filter { System.currentTimeMillis() - it.lastModified() > TTL }
            ?.forEach { it.deleteRecursively() }
    }
    private fun used(root: File): Long = root.walkTopDown().filter { it.isFile }.sumOf { it.length() }
    private fun validId(id: String) = runCatching { UUID.fromString(id).toString() == id }.getOrDefault(false)
    private fun name(raw: String?): String {
        val clean = (raw ?: "shared-file").map {
            if (it.code < 32 || it.code == 127 || it in "\\/:<>\"|?*") '_' else it
        }.joinToString("")
            .trim().trimEnd('.', ' ').take(200)
        return clean.ifEmpty { "shared-file" }
    }

    fun register(context: Context, messenger: BinaryMessenger): MethodChannel {
        val channel = MethodChannel(messenger, "jay/share")
        channel.setMethodCallHandler { call, result ->
            if (call.method != "pending" && call.method != "clear") { result.notImplemented(); return@setMethodCallHandler }
            worker.execute {
                try {
                    val root = root(context)
                    sweep(root)
                    if (call.method == "clear") {
                        val id = call.arguments as? String ?: ""
                        require(validId(id))
                        File(root, id).deleteRecursively()
                        main.post { result.success(null) }
                    } else {
                        val manifests = root.listFiles()?.filter { File(it, "manifest.json").isFile }
                            ?.map { JSONObject(File(it, "manifest.json").readText()) }
                            ?.sortedBy { it.getLong("createdAt") } ?: emptyList()
                        val rows = manifests.map { json ->
                            mapOf("v" to 1, "id" to json.getString("id"), "createdAt" to json.getLong("createdAt"),
                                "text" to json.getString("text"), "error" to json.optString("error").ifEmpty { null },
                                "items" to (0 until json.getJSONArray("items").length()).map { i ->
                                    val item = json.getJSONArray("items").getJSONObject(i)
                                    val file = File(File(root, json.getString("id")), item.getString("file"))
                                    require(file.canonicalFile.parentFile == File(root, json.getString("id")).canonicalFile)
                                    require(file.isFile && file.length() == item.getLong("size"))
                                    mapOf("path" to file.path, "name" to item.getString("name"),
                                        "mime" to item.getString("mime"), "size" to file.length())
                                })
                        }
                        main.post { result.success(rows) }
                    }
                } catch (_: Exception) { main.post { result.error("share_failed", null, null) } }
            }
        }
        return channel
    }

    @Suppress("DEPRECATION")
    private fun sharedContent(intent: Intent): Pair<String, List<Uri>> {
        val texts = linkedSetOf<String>()
        val uris = linkedSetOf<Uri>()
        val webLinks = linkedSetOf<String>()
        fun addText(text: CharSequence?) {
            text?.toString()?.takeIf { it.isNotBlank() }?.let { texts.add(it) }
        }
        fun addUri(uri: Uri?) {
            if (uri == null) return
            if (uri.scheme.equals("http", true) || uri.scheme.equals("https", true)) {
                val link = uri.toString()
                webLinks.add(link)
                texts.add(link)
            } else uris.add(uri)
        }
        addText(intent.getStringExtra(Intent.EXTRA_SUBJECT))
        // SEND_MULTIPLE senders use lists or arrays; a scalar getter drops
        // these values (including styled CharSequences) instead of reading them.
        when (val extra = intent.extras?.get(Intent.EXTRA_TEXT)) {
            is CharSequence -> addText(extra)
            is Array<*> -> extra.filterIsInstance<CharSequence>().forEach { addText(it) }
            is ArrayList<*> -> extra.filterIsInstance<CharSequence>().forEach { addText(it) }
        }
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.forEach { addUri(it) }
        } else addUri(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
        intent.clipData?.let { clip ->
            for (i in 0 until clip.itemCount) {
                val item = clip.getItemAt(i)
                // Read only supplied text, never coerce a URI by opening it.
                addText(item.text)
                addUri(item.uri)
            }
        }
        // Keep source order, but omit a web URI already embedded in any caption,
        // even one supplied later in ClipData. Deduplicate before the byte cap.
        val embeddedLinks = texts.asSequence().filter { it !in webLinks }
            .flatMap { it.split(Regex("\\s+")).asSequence() }.toSet()
        val combined = texts.filter { it !in webLinks || it !in embeddedLinks }.joinToString("\n")
        require(combined.toByteArray(Charsets.UTF_8).size <= 65536)
        return combined to uris.toList()
    }

    fun stage(context: Context, intent: Intent, done: () -> Unit) {
        worker.execute {
            val root = root(context)
            sweep(root)
            val id = UUID.randomUUID().toString()
            val dir = File(root, id).apply { mkdirs() }
            val json = JSONObject().put("v", 1).put("id", id).put("createdAt", System.currentTimeMillis())
                .put("text", "").put("items", JSONArray())
            try {
                require(intent.action == Intent.ACTION_SEND || intent.action == Intent.ACTION_SEND_MULTIPLE)
                require((root.listFiles()?.size ?: 0) <= 20)
                val (combined, files) = sharedContent(intent)
                json.put("text", combined)
                require(files.size <= 20)
                var total = used(root)
                val items = JSONArray()
                for ((index, uri) in files.withIndex()) {
                    require(uri.scheme == "content" && !uri.authority.orEmpty().startsWith(context.packageName))
                    var display: String? = null
                    context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                        if (it.moveToFirst()) display = it.getString(0)
                    }
                    val file = File(dir, index.toString())
                    var count = 0L
                    context.contentResolver.openInputStream(uri).use { input ->
                        require(input != null)
                        file.outputStream().use { out ->
                            val buffer = ByteArray(65536)
                            while (true) {
                                val n = input.read(buffer)
                                if (n < 0) break
                                count += n; total += n
                                require(total <= CAP && dir.usableSpace > 2L * n + 1024 * 1024)
                                out.write(buffer, 0, n)
                            }
                        }
                    }
                    val mime = context.contentResolver.getType(uri)?.takeIf {
                        it.length <= 128 && Regex("^[a-zA-Z0-9.+-]+/[a-zA-Z0-9.+-]+$").matches(it)
                    } ?: "application/octet-stream"
                    items.put(JSONObject().put("file", index.toString()).put("name", name(display))
                        .put("mime", mime).put("size", count))
                }
                require(items.length() > 0 || combined.isNotBlank())
                json.put("items", items)
            } catch (_: Exception) {
                // Reject the whole batch visibly, never send a silent subset.
                dir.listFiles()?.forEach { it.delete() }
                json.put("text", "").put("items", JSONArray()).put("error", "share_failed")
            }
            try {
                val temp = File(dir, "manifest.tmp")
                temp.writeText(json.toString())
                check(temp.renameTo(File(dir, "manifest.json")))
                main.post(done)
            } catch (_: Exception) {
                dir.deleteRecursively()
                // Low storage can even prevent the error manifest. Still
                // release the trampoline and report failure, never hang it.
                main.post {
                    android.widget.Toast.makeText(context, "Could not save this share", android.widget.Toast.LENGTH_LONG).show()
                    done()
                }
            }
        }
    }
}
