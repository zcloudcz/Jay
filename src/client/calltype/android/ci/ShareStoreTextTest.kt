// Host-only Intent/ClipData shapes: no Android runtime or file/URI coercion.
// The runner inserts the actual sharedContent method from ShareStore.kt.
data class Uri(private val value: String) {
    val scheme: String? get() = value.substringBefore(':').takeIf { ':' in value }
    override fun toString() = value
}
class ClipData(private val items: List<Item>) {
    data class Item(val text: CharSequence? = null, val uri: Uri? = null)
    val itemCount get() = items.size
    fun getItemAt(index: Int) = items[index]
}
class Intent(
    val action: String = ACTION_SEND_MULTIPLE,
    val extras: Map<String, Any?>? = null,
    val clipData: ClipData? = null,
) {
    companion object {
        const val ACTION_SEND = "android.intent.action.SEND"
        const val ACTION_SEND_MULTIPLE = "android.intent.action.SEND_MULTIPLE"
        const val EXTRA_TEXT = "android.intent.extra.TEXT"
        const val EXTRA_SUBJECT = "android.intent.extra.SUBJECT"
        const val EXTRA_STREAM = "android.intent.extra.STREAM"
    }
    fun getStringExtra(key: String) = extras?.get(key) as? String
    @Suppress("UNCHECKED_CAST")
    fun <T> getParcelableArrayListExtra(key: String) = extras?.get(key) as? ArrayList<T>
    @Suppress("UNCHECKED_CAST")
    fun <T> getParcelableExtra(key: String) = extras?.get(key) as? T
}

fun main() {
    var passed = 0
    fun test(name: String, body: () -> Unit) {
        body()
        passed++
        println("PASS $name")
    }
    fun content(extra: Any?, clips: List<ClipData.Item> = emptyList(), subject: String? = null) =
        ShareStore.sharedContent(Intent(extras = mapOf(Intent.EXTRA_TEXT to extra,
            Intent.EXTRA_SUBJECT to subject), clipData = ClipData(clips)))
    fun expectText(expected: String, extra: Any?, clips: List<ClipData.Item> = emptyList(), subject: String? = null) {
        check(content(extra, clips, subject).first == expected)
    }
    fun rejects(body: () -> Unit) {
        check(runCatching(body).exceptionOrNull() is IllegalArgumentException)
    }
    test("scalar SEND retains subject and styled CharSequence") {
        val result = ShareStore.sharedContent(Intent(Intent.ACTION_SEND, mapOf(
            Intent.EXTRA_SUBJECT to "Subject", Intent.EXTRA_TEXT to StringBuilder("caption"))))
        check(result.first == "Subject\ncaption" && result.second.isEmpty())
    }
    test("SEND_MULTIPLE ordered CharSequence list") {
        expectText("Subject\nhttps://one.test\nhttps://two.test", arrayListOf<CharSequence>(
            StringBuilder("https://one.test"), "https://two.test"), subject = "Subject")
    }
    test("CharSequence array") {
        expectText("first\nsecond", arrayOf<CharSequence>(StringBuilder("first"), "second"))
    }
    test("text-only ClipData and empty extras") {
        expectText("first\nsecond", null, listOf(ClipData.Item(StringBuilder("first")),
            ClipData.Item("second")))
        check(ShareStore.sharedContent(Intent()).first.isEmpty())
    }
    test("equivalent CharSequences dedupe across every text source") {
        expectText("first\nsecond\nthird", arrayListOf<CharSequence>("first", StringBuilder("second"),
            "second", " "), listOf(ClipData.Item(StringBuilder("second")),
            ClipData.Item("third"), ClipData.Item("\n")), subject = "first")
    }
    test("mixed ClipData preserves text and web URI order and dedupes files") {
        val file = Uri("content://sender/photo")
        val next = Uri("content://sender/document")
        val result = ShareStore.sharedContent(Intent(extras = mapOf(
            Intent.EXTRA_TEXT to arrayListOf("caption"), Intent.EXTRA_STREAM to arrayListOf(file)),
            clipData = ClipData(listOf(ClipData.Item("first"),
                ClipData.Item(uri = Uri("https://one.test")), ClipData.Item("second", file),
                ClipData.Item(uri = next), ClipData.Item("https://one.test"),
                ClipData.Item(uri = Uri("https://two.test"))))))
        check(result.first == "caption\nfirst\nhttps://one.test\nsecond\nhttps://two.test")
        check(result.second == listOf(file, next))
    }
    test("web URI already embedded in earlier or later caption is not repeated") {
        expectText("see https://one.test\nsee https://two.test", "see https://one.test", listOf(
            ClipData.Item(uri = Uri("https://one.test")),
            ClipData.Item(uri = Uri("https://two.test")), ClipData.Item("see https://two.test")))
    }
    test("single SEND stream still stages a file and web streams stay text") {
        val file = Uri("content://sender/file")
        check(ShareStore.sharedContent(Intent(Intent.ACTION_SEND,
            mapOf(Intent.EXTRA_STREAM to file))).second == listOf(file))
        val result = ShareStore.sharedContent(Intent(Intent.ACTION_SEND,
            mapOf(Intent.EXTRA_STREAM to Uri("HTTPS://one.test"))))
        check(result.first == "HTTPS://one.test" && result.second.isEmpty())
    }
    test("duplicate large values are removed before the 64 KiB cap") {
        val text = "x".repeat(65536)
        expectText(text, arrayListOf<CharSequence>(text, StringBuilder(text)),
            listOf(ClipData.Item(text)), subject = text)
    }
    test("unique text and join separators count toward the cap") {
        rejects { content(arrayListOf("x".repeat(65536), "y")) }
        expectText("x".repeat(65534) + "\ny", arrayOf("x".repeat(65534), "y"))
        rejects { content(null, listOf(ClipData.Item("x".repeat(65537)))) }
    }
    test("UTF-8 bytes rather than character count determine the cap") {
        expectText("é".repeat(32768), arrayOf("é".repeat(32768)))
        rejects { content(arrayListOf("é".repeat(32769))) }
    }
    println("$passed tests passed")
}
