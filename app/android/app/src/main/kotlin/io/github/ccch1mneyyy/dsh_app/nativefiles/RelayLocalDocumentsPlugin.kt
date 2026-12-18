package io.github.ccch1mneyyy.dsh_app.nativefiles

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.github.ccch1mneyyy.dsh_app.MainActivity
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.util.concurrent.Executors

/** A separate, local-only Android document channel. No broad storage permission. */
class RelayLocalDocumentsPlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {
    private lateinit var context: Context
    private lateinit var channel: MethodChannel
    private var binding: ActivityPluginBinding? = null
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var busy = false
    private var picker: Pick? = null

    private val resolver get() = context.contentResolver
    private val preferences get() = context.getSharedPreferences("relay_local_history_v1", Context.MODE_PRIVATE)
    private data class Pick(val request: Int, val result: MethodChannel.Result, val data: ByteArray? = null)
    private data class Document(val uri: Uri, val name: String)

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "dsh/relay-local-documents").also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel.setMethodCallHandler(null)
        picker?.result?.success(null)
        picker = null
        worker.shutdown()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        this.binding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        binding?.removeActivityResultListener(this)
        binding = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        onDetachedFromActivityForConfigChanges()
        picker?.result?.success(null)
        picker = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (busy || picker != null) {
            result.error("busy", "A document operation is already open.", null)
            return
        }
        when (call.method) {
            "folderStatus" -> io(result) { folderStatus() }
            "chooseFolder" -> launch(result, CHOOSE, Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                addFlags(RW or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
            })
            "listArchives" -> io(result) { list(folder()).map(Document::name) }
            "readArchive" -> io(result) {
                val name = archiveName(call)
                val doc = list(folder()).firstOrNull { it.name == name } ?: throw IOException()
                read(doc.uri, MAX_ARCHIVE)
            }
            "writeArchive" -> io(result) {
                val name = archiveName(call)
                val data = bounded(call.argument<ByteArray>("bytes"), MAX_ARCHIVE)
                writeArchive(folder(), name, data)
                true
            }
            "readSelectedArchive" -> launch(result, READ, Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                type = "*/*"
                addCategory(Intent.CATEGORY_OPENABLE)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            })
            "saveRoleDocument" -> {
                val name = call.argument<String>("name") ?: ""
                val data = call.argument<ByteArray>("bytes")
                if (name.length !in 6..108 || !name.endsWith(".json") ||
                    name.any { it < ' ' || it in "/\\:*?\"<>|" } || data == null || data.isEmpty() || data.size > MAX_ROLE
                ) {
                    result.error("invalid", "Invalid role document.", null)
                    return
                }
                launch(result, SAVE_ROLE, Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    type = "application/json"
                    putExtra(Intent.EXTRA_TITLE, name)
                    addCategory(Intent.CATEGORY_OPENABLE)
                    addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                }, data)
            }
            else -> result.notImplemented()
        }
    }

    private fun launch(result: MethodChannel.Result, request: Int, intent: Intent, data: ByteArray? = null) {
        val activity = binding?.activity
        if (activity == null || !MainActivity.inForeground) {
            result.error("unavailable", "Choose a document from the foreground app.", null)
            return
        }
        intent.putExtra(Intent.EXTRA_LOCAL_ONLY, true)
        picker = Pick(request, result, data)
        try {
            activity.startActivityForResult(intent, request)
        } catch (_: Exception) {
            picker = null
            result.error("unavailable", "System document picker unavailable.", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        val pending = picker ?: return false
        if (pending.request != requestCode) return false
        picker = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            pending.result.success(null)
            return true
        }
        val grantFlags = data?.flags ?: 0
        io(pending.result) {
            demandLocal(uri)
            when (requestCode) {
                CHOOSE -> {
                    if ((grantFlags and RW) != RW || !DocumentsContract.isTreeUri(uri)) throw SecurityException()
                    val before = preferences.getString("tree", null)?.let(Uri::parse)
                    resolver.takePersistableUriPermission(uri, RW)
                    try {
                        // Validate the newly chosen local grant before replacing the old one.
                        list(uri)
                        if (!preferences.edit().putString("tree", uri.toString()).commit()) throw IOException()
                    } catch (e: Exception) {
                        if (before != uri) release(uri)
                        throw e
                    }
                    if (before != null && before != uri) release(before)
                    true
                }
                READ -> read(uri, MAX_ARCHIVE)
                SAVE_ROLE -> {
                    write(uri, pending.data ?: throw IOException())
                    true
                }
                else -> throw IOException()
            }
        }
        return true
    }

    private fun io(result: MethodChannel.Result, operation: () -> Any?) {
        busy = true
        worker.execute {
            try {
                val value = operation()
                main.post { busy = false; result.success(value) }
            } catch (_: LocalOnly) {
                main.post { busy = false; result.error("local-only", "Select storage on this phone.", null) }
            } catch (_: SecurityException) {
                main.post { busy = false; result.error("permission", "Local folder permission not available.", null) }
            } catch (_: Exception) {
                main.post { busy = false; result.error("document", "Local document operation failed.", null) }
            }
        }
    }

    private fun demandLocal(uri: Uri) {
        if (uri.scheme != "content" || uri.authority != LOCAL) throw LocalOnly()
        val provider = context.packageManager.resolveContentProvider(LOCAL, 0) ?: throw LocalOnly()
        if ((provider.applicationInfo.flags and ApplicationInfo.FLAG_SYSTEM) == 0) throw LocalOnly()
    }

    private fun folderStatus(): String {
        if (!preferences.contains("tree")) return "missing"
        return try {
            list(folder())
            "ready"
        } catch (_: Exception) {
            "lost"
        }
    }

    private fun folder(): Uri {
        val uri = preferences.getString("tree", null)?.let(Uri::parse) ?: throw SecurityException()
        demandLocal(uri)
        if (!DocumentsContract.isTreeUri(uri) ||
            resolver.persistedUriPermissions.none { it.uri == uri && it.isReadPermission && it.isWritePermission }
        ) throw SecurityException()
        return uri
    }

    private fun release(uri: Uri) {
        try { resolver.releasePersistableUriPermission(uri, RW) } catch (_: Exception) { }
    }

    private fun list(tree: Uri): List<Document> {
        val parent = DocumentsContract.getTreeDocumentId(tree)
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent)
        val docs = mutableListOf<Document>()
        val cols = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE)
        resolver.query(children, cols, null, null, null)?.use { cursor ->
            var scanned = 0
            while (cursor.moveToNext()) {
                if (++scanned > 4000) throw IOException()
                val name = cursor.getString(1) ?: continue
                if (archiveName.matches(name) && cursor.getString(2) != DocumentsContract.Document.MIME_TYPE_DIR) {
                    val id = cursor.getString(0) ?: continue
                    docs.add(Document(DocumentsContract.buildDocumentUriUsingTree(tree, id), name))
                }
            }
        } ?: throw IOException()
        return docs.sortedByDescending(Document::name)
    }

    private fun archiveName(call: MethodCall): String {
        val name = call.argument<String>("name") ?: throw IOException()
        if (!archiveName.matches(name)) throw IOException()
        return name
    }

    private fun bounded(bytes: ByteArray?, limit: Int): ByteArray {
        if (bytes == null || bytes.isEmpty() || bytes.size > limit) throw IOException()
        return bytes
    }

    private fun read(uri: Uri, limit: Int): ByteArray {
        demandLocal(uri)
        val out = ByteArrayOutputStream()
        resolver.openInputStream(uri)?.use { input ->
            val buffer = ByteArray(65536)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                if (count > limit - out.size()) throw IOException()
                out.write(buffer, 0, count)
            }
        } ?: throw IOException()
        return bounded(out.toByteArray(), limit)
    }

    private fun write(uri: Uri, data: ByteArray) {
        demandLocal(uri)
        val fd = resolver.openFileDescriptor(uri, "wt") ?: throw IOException()
        ParcelFileDescriptor.AutoCloseOutputStream(fd).use { stream ->
            stream.write(data)
            stream.flush()
            fd.fileDescriptor.sync()
        }
    }

    private fun writeArchive(tree: Uri, name: String, data: ByteArray) {
        if (list(tree).any { it.name == name }) throw IOException()
        val parent = DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
        val partial = DocumentsContract.createDocument(resolver, parent, "application/octet-stream", "$name.partial")
            ?: throw IOException()
        try {
            write(partial, data)
            // Same local directory; new versions become visible only after the write.
            if (DocumentsContract.renameDocument(resolver, partial, name) == null) throw IOException()
        } catch (e: Exception) {
            try { DocumentsContract.deleteDocument(resolver, partial) } catch (_: Exception) { }
            throw e
        }
    }

    private class LocalOnly : IOException()

    private companion object {
        const val LOCAL = "com.android.externalstorage.documents"
        const val CHOOSE = 7411
        const val READ = 7412
        const val SAVE_ROLE = 7413
        const val MAX_ARCHIVE = 16 * 1024 * 1024
        const val MAX_ROLE = 2 * 1024 * 1024
        val RW = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        val archiveName = Regex("^dsh-tavern-history-v1-[0-9]{17}-[a-f0-9]{8}\\.json$")
    }
}
