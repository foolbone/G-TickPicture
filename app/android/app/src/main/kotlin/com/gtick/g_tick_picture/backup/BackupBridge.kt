package com.gtick.g_tick_picture.backup

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Environment
import android.util.Log
import androidx.documentfile.provider.DocumentFile
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

/**
 * 备份桥（2026-10-25「卸载后数据要还在」）。
 *
 * ── 为什么必须走 SAF ───────────────────────────────────────
 * App 私有外置目录 `/Android/data/<包名>/` 由系统托管，**卸载即整树删除**
 * （Android 10 起的行为，App 无法声明豁免）。想让数据活过卸载，唯一出路是
 * 写进用户可见的公共目录 —— 而普通 App 在 Android 11+ 不能直接写公共目录
 * 里的非媒体文件，只能经 SAF（ACTION_OPEN_DOCUMENT_TREE）拿一个目录的
 * 持久读写授权。这条路径不需要任何危险权限，国内 ROM 也不会拦。
 *
 * 代价：SAF 不支持随机写，sqlite 库跑不在上面 —— 所以运行时数据仍在
 * App 私有目录，本桥只负责把「快照 zip」拷进/拷出授权目录（一次大文件
 * 流式复制，带进度）。
 *
 * 线程约定：MethodChannel 进出都在主线程；拷贝在后台线程做，
 * `MethodChannel.Result` 的完成回主线程，进度走 EventChannel。
 */
class BackupBridge(
    private val activity: Activity,
    private val messenger: BinaryMessenger,
) {

    companion object {
        private const val TAG = "BackupBridge"
        const val CHANNEL = "gtick/backup"
        const val PROGRESS_CHANNEL = "gtick/backup_progress"
        const val REQUEST_CODE = 0xBAC1
        const val PREFS = "gtick_backup"
        const val KEY_URI = "tree_uri"

        /** 进度推送节流：至少间隔 120ms 才推一次。 */
        private const val PROGRESS_INTERVAL_MS = 120L

        /** 数据库主库名前缀（drift_flutter 的 driftDatabase(name:)）。 */
        const val DB_NAME_PREFIX = "g_tick_picture"
    }

    private val prefs = activity.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private var pendingResult: MethodChannel.Result? = null
    private var progressSink: EventChannel.EventSink? = null

    init {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "pickDir" -> pickDir(result)
                "savedDir" -> savedDir(result)
                "forgetDir" -> forgetDir(result)
                "writeFile" -> {
                    val rel = call.argument<String>("rel")
                    val bytes = call.argument<ByteArray>("bytes")
                    if (rel.isNullOrEmpty() || bytes == null) {
                        result.error("BAD_ARGS", "rel and bytes are required", null)
                    } else {
                        writeFile(rel, bytes, result)
                    }
                }
                "readFile" -> {
                    val rel = call.argument<String>("rel")
                    if (rel.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "rel is required", null)
                    } else {
                        readFile(rel, result)
                    }
                }
                "fileExists" -> {
                    val rel = call.argument<String>("rel")
                    if (rel.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "rel is required", null)
                    } else {
                        fileExists(rel, result)
                    }
                }
                "fileSize" -> {
                    val rel = call.argument<String>("rel")
                    if (rel.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "rel is required", null)
                    } else {
                        fileSize(rel, result)
                    }
                }
                "deleteFile" -> {
                    val rel = call.argument<String>("rel")
                    if (rel.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "rel is required", null)
                    } else {
                        deleteFile(rel, result)
                    }
                }
                "listDir" -> {
                    val rel = call.argument<String>("rel") ?: ""
                    listDir(rel, result)
                }
                "copyIn" -> {
                    val rel = call.argument<String>("rel")
                    val src = call.argument<String>("srcPath")
                    if (rel.isNullOrEmpty() || src.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "rel and srcPath are required", null)
                    } else {
                        copyIn(rel, src, result)
                    }
                }
                "copyOut" -> {
                    val rel = call.argument<String>("rel")
                    val dst = call.argument<String>("dstPath")
                    if (rel.isNullOrEmpty() || dst.isNullOrEmpty()) {
                        result.error("BAD_ARGS", "rel and dstPath are required", null)
                    } else {
                        copyOut(rel, dst, result)
                    }
                }
                "databaseFiles" -> databaseFiles(result)
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, PROGRESS_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    progressSink = events
                }

                override fun onCancel(arguments: Any?) {
                    progressSink = null
                }
            },
        )
    }

    // ── 目录授权 ────────────────────────────────────────────

    /** 打开系统目录选择器。返回 displayPath（人类可读路径名）。 */
    private fun pickDir(result: MethodChannel.Result) {
        if (pendingResult != null) {
            result.error("ALREADY_RUNNING", "directory picker is already open", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            // 允许在选择器里新建目录（Android 8+；老系统忽略这个 extra）
            putExtra("android.content.extra.SHOW_ADVANCED", true)
        }
        pendingResult = result
        try {
            activity.startActivityForResult(intent, REQUEST_CODE)
        } catch (e: ActivityNotFoundException) {
            pendingResult = null
            result.error("NO_PICKER", "no app can handle directory picker", null)
        }
    }

    /** 已保存且仍然有效的授权目录；没有返回 null。 */
    private fun savedDir(result: MethodChannel.Result) {
        val root = usableRoot()
        result.success(if (root == null) null else dirInfoMap(root))
    }

    private fun forgetDir(result: MethodChannel.Result) {
        val uri = storedUri()
        if (uri != null) {
            // 主动释放持久授权（失败也无所谓：用户卸载 App 时系统会回收）
            try {
                activity.contentResolver.releasePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            } catch (e: Exception) {
                Log.w(TAG, "releasePersistableUriPermission failed", e)
            }
        }
        prefs.edit().remove(KEY_URI).apply()
        result.success(true)
    }

    // ── 小文件读写（manifest / 索引）─────────────────────────

    private fun writeFile(rel: String, bytes: ByteArray, result: MethodChannel.Result) {
        Thread {
            val ok = try {
                val root = usableRoot() ?: return@Thread false
                val dir = ensureDir(root, parentOf(rel)) ?: return@Thread false
                findFile(dir, nameOf(rel))?.delete()
                val doc = dir.createFile("application/octet-stream", nameOf(rel))
                    ?: return@Thread false
                activity.contentResolver.openOutputStream(doc.uri)?.use { it.write(bytes) }
                    ?: return@Thread false
                true
            } catch (e: Exception) {
                Log.e(TAG, "writeFile $rel failed", e)
                false
            }
            reply(result) { success(ok) }
        }.start()
    }

    private fun readFile(rel: String, result: MethodChannel.Result) {
        Thread {
            val bytes: ByteArray? = try {
                val root = usableRoot() ?: return@Thread null
                val doc = resolve(root, rel) ?: return@Thread null
                activity.contentResolver.openInputStream(doc.uri)?.use { it.readBytes() }
            } catch (e: Exception) {
                Log.w(TAG, "readFile $rel failed", e)
                null
            }
            reply(result) { success(bytes) }
        }.start()
    }

    private fun fileExists(rel: String, result: MethodChannel.Result) {
        val root = usableRoot()
        result.success(root != null && resolve(root, rel) != null)
    }

    private fun fileSize(rel: String, result: MethodChannel.Result) {
        val root = usableRoot()
        val doc = root?.let { resolve(it, rel) }
        result.success(doc?.length() ?: -1L)
    }

    private fun deleteFile(rel: String, result: MethodChannel.Result) {
        val root = usableRoot()
        val doc = root?.let { resolve(it, rel) }
        result.success(doc?.delete() ?: false)
    }

    private fun listDir(rel: String, result: MethodChannel.Result) {
        val root = usableRoot()
        val dir = if (rel.isEmpty()) root else root?.let { resolve(it, rel) }
        val names = dir?.listFiles()?.mapNotNull { it.name } ?: emptyList()
        result.success(names)
    }

    // ── 大文件流式拷贝（备份 zip）───────────────────────────

    /** 本地文件 → 授权目录。流式，带进度。 */
    private fun copyIn(rel: String, srcPath: String, result: MethodChannel.Result) {
        Thread {
            try {
                val root = usableRoot() ?: run {
                    reply(result) { error("NO_DIR", "backup directory not authorized", null) }
                    return@Thread
                }
                val src = File(srcPath)
                if (!src.exists()) {
                    reply(result) { error("SRC_MISSING", "source file not found: $srcPath", null) }
                    return@Thread
                }
                val dir = ensureDir(root, parentOf(rel)) ?: run {
                    reply(result) { error("MKDIR", "cannot create directory for $rel", null) }
                    return@Thread
                }
                // createFile 遇同名会退化成 "name (1)"，先删同名再建
                findFile(dir, nameOf(rel))?.delete()
                val doc = dir.createFile("application/zip", nameOf(rel) ?: run {
                    reply(result) { error("BAD_REL", "rel has no name", null) }
                    return@Thread
                })
                val total = src.length()
                var copied = 0L
                var lastPush = 0L
                FileInputStream(src).use { input ->
                    activity.contentResolver.openOutputStream(doc.uri)?.use { output ->
                        val buf = ByteArray(256 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            output.write(buf, 0, n)
                            copied += n
                            val now = System.currentTimeMillis()
                            if (now - lastPush >= PROGRESS_INTERVAL_MS || copied == total) {
                                pushProgress(rel, copied, total)
                                lastPush = now
                            }
                        }
                    } ?: run {
                        reply(result) { error("OPEN_OUT", "cannot open output stream", null) }
                        return@Thread
                    }
                }
                pushProgress(rel, copied, total)
                reply(result) { success(copied) }
            } catch (e: Exception) {
                Log.e(TAG, "copyIn $rel failed", e)
                reply(result) { error("COPY_IN", e.message ?: "copy failed", null) }
            }
        }.start()
    }

    /** 授权目录 → 本地文件。流式，带进度。 */
    private fun copyOut(rel: String, dstPath: String, result: MethodChannel.Result) {
        Thread {
            try {
                val root = usableRoot() ?: run {
                    reply(result) { error("NO_DIR", "backup directory not authorized", null) }
                    return@Thread
                }
                val doc = resolve(root, rel) ?: run {
                    reply(result) { error("MISSING", "backup file not found: $rel", null) }
                    return@Thread
                }
                val dst = File(dstPath)
                dst.parentFile?.mkdirs()
                val total = doc.length()
                var copied = 0L
                var lastPush = 0L
                activity.contentResolver.openInputStream(doc.uri)?.use { input ->
                    FileOutputStream(dst).use { output ->
                        val buf = ByteArray(256 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n < 0) break
                            output.write(buf, 0, n)
                            copied += n
                            val now = System.currentTimeMillis()
                            if (now - lastPush >= PROGRESS_INTERVAL_MS || copied == total) {
                                pushProgress(rel, copied, total)
                                lastPush = now
                            }
                        }
                    }
                } ?: run {
                    reply(result) { error("OPEN_IN", "cannot open input stream", null) }
                    return@Thread
                }
                pushProgress(rel, copied, total)
                reply(result) { success(copied) }
            } catch (e: Exception) {
                Log.e(TAG, "copyOut $rel failed", e)
                reply(result) { error("COPY_OUT", e.message ?: "copy failed", null) }
            }
        }.start()
    }

    // ── 数据库文件位置 ──────────────────────────────────────

    /**
     * 列出 App 私有 databases 目录下的文件（drift 主库 + WAL/SHM）。
     *
     * 为什么让原生侧报而不是 Dart 猜：drift_flutter 的路径随版本漂过
     * （ApplicationSupport / Documents / databases 都见过），Dart 侧
     * path_provider 拿不到 databases 目录，猜路径迟早踩空。
     *
     * `path` 是绝对路径 —— 恢复时要直接覆盖主库（连带删 -wal/-shm）。
     */
    private fun databaseFiles(result: MethodChannel.Result) {
        val dir = activity.getDatabasePath("$DB_NAME_PREFIX.sqlite").parentFile
        val files = dir?.listFiles()?.map {
            mapOf(
                "name" to it.name,
                "path" to it.absolutePath,
                "size" to it.length(),
                "mtimeMs" to it.lastModified(),
            )
        } ?: emptyList()
        result.success(files)
    }

    // ── Activity 结果 ───────────────────────────────────────

    /**
     * MainActivity.onActivityResult 转发。
     *
     * ⚠️ pendingResult 必须在这里清掉（SystemCameraBridge 的真机教训）：
     * 不清的话用户取消一次选择器，之后所有 pickDir 都 ALREADY_RUNNING。
     */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQUEST_CODE) return
        val result = pendingResult ?: return
        pendingResult = null
        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            result.success(null) // 用户取消 = 空，不是错误
            return
        }
        val uri = data.data!!
        try {
            activity.contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        } catch (e: SecurityException) {
            Log.e(TAG, "takePersistableUriPermission failed", e)
            result.error("PERM", "cannot persist directory access", null)
            return
        }
        prefs.edit().putString(KEY_URI, uri.toString()).apply()
        result.success(dirInfoMap(usableRoot() ?: uri))
    }

    // ── 内部工具 ────────────────────────────────────────────

    private fun storedUri(): Uri? = prefs.getString(KEY_URI, null)?.let(Uri::parse)

    /** 保存的授权且仍然可写的目录；否则 null（App 重装 / 用户手动撤销都会走到这）。 */
    private fun usableRoot(): DocumentFile? {
        val uri = storedUri() ?: return null
        val persisted = activity.contentResolver.persistedUriPermissions.any {
            it.uri == uri && it.isWritePermission
        }
        if (!persisted) return null
        return try {
            DocumentFile.fromTreeUri(activity, uri)?.takeIf { it.canWrite() }
        } catch (e: Exception) {
            Log.w(TAG, "fromTreeUri failed", e)
            null
        }
    }

    private fun dirInfoMap(root: DocumentFile): Map<String, Any> {
        val free = try {
            Environment.getExternalStorageDirectory().usableSpace
        } catch (e: Exception) {
            -1L
        }
        return mapOf(
            "displayPath" to (root.name ?: "已选目录"),
            "uri" to root.uri.toString(),
            "freeBytes" to free,
        )
    }

    /** 按相对路径解析到文件；不存在返回 null。 */
    private fun resolve(root: DocumentFile, rel: String): DocumentFile? {
        var cur: DocumentFile = root
        for (seg in splitRel(rel)) {
            cur = cur.findFile(seg) ?: return null
        }
        return cur
    }

    /** 逐级建目录（不存在就 createDirectory）。 */
    private fun ensureDir(root: DocumentFile, rel: String): DocumentFile? {
        var cur: DocumentFile = root
        for (seg in splitRel(rel)) {
            cur = cur.findFile(seg) ?: cur.createDirectory(seg) ?: return null
        }
        return cur
    }

    private fun findFile(dir: DocumentFile, name: String): DocumentFile? =
        dir.listFiles().firstOrNull { it.name == name }

    private fun splitRel(rel: String): List<String> =
        rel.split('/').filter { it.isNotEmpty() && it != "." }

    private fun parentOf(rel: String): String =
        rel.split('/').dropLast(1).joinToString("/")

    private fun nameOf(rel: String): String = rel.split('/').last()

    private fun pushProgress(rel: String, copied: Long, total: Long) {
        progressSink?.success(mapOf("rel" to rel, "copied" to copied, "total" to total))
    }

    /** 后台线程的结果回主线程（FlutterJNI 的 ensureRunningOnMainThread 硬断言）。 */
    private fun reply(result: MethodChannel.Result, block: () -> Unit) {
        activity.runOnUiThread { block() }
    }
}
